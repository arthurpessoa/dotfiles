local wezterm = require("wezterm")
local bar = require("modules.bar")
local git = require("modules.git")
local process = require("modules.process")

-- bar.lua formats and nothing else, so the only thing worth asserting here is
-- the shape of the section table it hands tabline -- in particular what it does
-- on a platform the config has no machine-load sample for.
local function apply_with(platform)
  local captured
  local plugins = {
    tabline = {
      setup = function(cfg) captured = cfg end,
      apply_to_config = function() end,
    },
    -- Shaped like a real wezterm colour scheme, because bar.lua reads more of
    -- it than the background: the tab process component takes its two title
    -- colours from ansi[5] and foreground.
    kanagawa = {
      get = function()
        return {
          background = "#1F1F28",
          foreground = "#DCD7BA",
          ansi = { "#090618", "#C34043", "#76946A", "#C0A36E", "#7E9CD8", "#957FB8", "#6A9589", "#C8C093" },
          tab_bar = { inactive_tab = { bg_color = "#000000" } },
        }
      end,
    },
    agent_deck = {},
    resurrect = {},
    domains = {},
  }
  local state = { activity = {}, agent = {}, git = {} }
  bar.apply({}, plugins, platform, state)
  return captured
end

local function windows()
  return {
    os = "windows",
    temp_dir = "C:/Temp",
    sysinfo_command = "sample",
    shell_cmd = function(command) return { "pwsh", "-Command", command } end,
    git_status_cmd = function(dir, out) return { "git-status", dir, out } end,
  }
end

local function linux()
  return {
    os = "linux",
    temp_dir = "/tmp",
    sysinfo_command = nil,
    shell_cmd = function(command) return { "sh", "-c", command } end,
  }
end

describe("bar.apply", function()
  it("fills the load section where there is a sample command", function()
    local sections = apply_with(windows()).sections
    assert_eq(#sections.tabline_y, 1)
    assert_eq(type(sections.tabline_y[1]), "function")
  end)

  it("leaves the load section empty where there is none", function()
    -- Empty rather than absent: tabline falls back to its own datetime and
    -- battery components for a section that is not named at all, and its cpu
    -- and ram components shell out on every status tick.
    local sections = apply_with(linux()).sections
    assert_eq(#sections.tabline_y, 0)
  end)

  it("survives a sample command that cannot be spawned", function()
    -- A spawn failure raised out of a component aborts tabline's whole
    -- update-status handler, and WezTerm then skips every handler registered
    -- after it -- the config's own included. It has to stay inside the poll.
    wezterm.__reset()
    local sample = apply_with(windows()).sections.tabline_y[1]
    local original = wezterm.background_child_process
    local logged = 0
    local original_log = wezterm.log_error
    wezterm.background_child_process = function() error("program not found") end
    wezterm.log_error = function() logged = logged + 1 end
    local ok, err = pcall(sample)
    local ok_again = pcall(function()
      wezterm.__advance(3600)
      return sample()
    end)
    wezterm.background_child_process = original
    wezterm.log_error = original_log
    assert_true(ok, tostring(err))
    assert_true(ok_again, "second failing poll raised")
    assert_eq(logged, 1, "a failing command should be logged once, not on every poll")
  end)

  it("keeps the rest of the bar on every platform", function()
    local sections = apply_with(linux()).sections
    for _, name in ipairs({ "tabline_a", "tabline_b", "tabline_c", "tabline_x", "tabline_z" }) do
      assert_true(sections[name] ~= nil, "missing section " .. name)
    end
    assert_true(wezterm.__handlers["update-status"] ~= nil, "update-status never registered")
    assert_true(wezterm.__handlers["user-var-changed"] ~= nil, "user-var-changed never registered")
  end)
end)

describe("bar git segment", function()
  local function window(focused)
    return { is_focused = function() return focused end }
  end

  local function pane(path)
    return { get_current_working_dir = function() return { file_path = path } end }
  end

  local function git_spawns()
    local found = {}
    for _, argv in ipairs(wezterm.__spawned) do
      if argv[1] == "git-status" then table.insert(found, argv) end
    end
    return found
  end

  local function segment()
    wezterm.__reset()
    return apply_with(windows()).sections.tabline_c[1]
  end

  local saved_exists = git.exists
  local function repo_at(root)
    git.exists = function(path) return path == root .. "/.git/HEAD" end
  end

  it("polls the repository root, not the subdirectory the pane is in", function()
    local render = segment()
    repo_at("C:/Projects/x")
    render(window(true), pane("/C:/Projects/x/src"))
    git.exists = saved_exists
    local spawns = git_spawns()
    assert_eq(#spawns, 1)
    assert_eq(spawns[1][2], "C:/Projects/x")
  end)

  it("spawns nothing in a directory that is not a repository", function()
    local render = segment()
    git.exists = function() return false end
    render(window(true), pane("/C:/Users/a/Downloads"))
    git.exists = saved_exists
    assert_eq(#git_spawns(), 0)
  end)

  it("spawns nothing for a window that is not focused", function()
    local render = segment()
    repo_at("C:/Projects/x")
    render(window(false), pane("/C:/Projects/x"))
    git.exists = saved_exists
    assert_eq(#git_spawns(), 0)
  end)

  it("still polls once the window is focused again", function()
    local render = segment()
    repo_at("C:/Projects/x")
    render(window(false), pane("/C:/Projects/x"))
    render(window(true), pane("/C:/Projects/x"))
    git.exists = saved_exists
    assert_eq(#git_spawns(), 1)
  end)
end)

describe("bar agent poll", function()
  -- agent-deck's update_pane answers "no agent here" for a shell or an editor
  -- only after asking for the pane's process tree up to three different ways,
  -- and it was being asked about every pane every five seconds.
  local function fake_pane(id)
    return { pane_id = function() return id end }
  end

  local function fake_window(panes)
    local tab = {
      panes = function() return panes end,
      active_pane = function() return panes[1] end,
    }
    local mux = {
      tabs = function() return { tab } end,
      tabs_with_info = function() return { { tab = tab, is_active = true } } end,
    }
    return {
      is_focused = function() return true end,
      mux_window = function() return mux end,
      toast_notification = function() end,
    }
  end

  it("asks agent-deck about agent panes only, and forgets the rest", function()
    wezterm.__reset()
    process.reset_cache()
    local polled = {}
    local states = { [2] = { status = "working" } }
    local plugins_agent_deck = {
      update_pane = function(pane) table.insert(polled, pane:pane_id()) end,
      get_all_agent_states = function() return states end,
    }

    local captured
    bar.apply({}, {
      tabline = { setup = function(cfg) captured = cfg end, apply_to_config = function() end },
      kanagawa = { get = function()
        return { background = "#000", foreground = "#fff", ansi = { 1, 2, 3, 4, 5 },
          tab_bar = { inactive_tab = {} } }
      end },
      agent_deck = plugins_agent_deck,
    }, windows(), { activity = { panes = {} }, agent = {}, git = {} })

    -- Pane 1 runs claude, pane 2 used to and is back at its shell.
    process.cached(1, function() return "claude" end)
    process.cached(2, function() return "pwsh" end)

    wezterm.__handlers["update-status"](fake_window({ fake_pane(1), fake_pane(2) }))

    assert_eq(table.concat(polled, " "), "1")
    assert_nil(states[2])
  end)
end)

describe("bar tab process component", function()
  -- tabline builds both the active and the inactive component lists for every
  -- tab on every tab-bar repaint, so this component runs twice per tab per
  -- repaint. Its text only changes when the process name does.
  it("formats again only when the name changes", function()
    wezterm.__reset()
    process.reset_cache()
    local render = apply_with(windows()).sections.tab_active[2]
    local formats = 0
    local saved = wezterm.format
    wezterm.format = function(items)
      formats = formats + 1
      return saved(items)
    end

    local tab = { is_active = true, active_pane = { pane_id = 5, foreground_process_name = "claude" } }
    process.cached(5, function() return "claude" end)
    render(tab)
    render(tab)
    process.reset_cache()
    process.cached(5, function() return "nvim" end)
    render(tab)
    wezterm.format = saved

    assert_eq(formats, 2)
  end)
end)

describe("bar load sample", function()
  local dir = os.getenv("TEMP") or os.getenv("TMPDIR") or "/tmp"
  local path = dir .. "/wezterm-sysinfo"

  local function write(text)
    local handle = assert(io.open(path, "wb"))
    handle:write(text)
    handle:close()
  end

  local function with_worker()
    local p = windows()
    p.temp_dir = dir
    p.sysinfo_worker = function(out, parent) return { "worker", out, tostring(parent) } end
    return p
  end

  local function spawned(first)
    local found = {}
    for _, argv in ipairs(wezterm.__spawned) do
      if argv[1] == first then table.insert(found, argv) end
    end
    return found
  end

  local function sample_fn(platform)
    wezterm.__reset()
    bar.reset_samples()
    wezterm.procinfo = { pid = function() return 4242 end }
    return apply_with(platform).sections.tabline_y[1]
  end

  -- The worker stamps each sample with the time it took it; a stamp that is
  -- recent means a worker is alive -- possibly one started by an earlier load
  -- of this config -- and nothing has to be started.
  it("reads a fresh sample without starting anything", function()
    local sample = sample_fn(with_worker())
    write(string.format("12\n7.5\n%d\n", math.floor(wezterm.__now) - 5))
    local text = sample()
    os.remove(path)
    assert_true(text:find("12%", 1, true) ~= nil, text)
    assert_true(text:find("7.5 GB", 1, true) ~= nil, text)
    assert_eq(#spawned("worker"), 0)
    assert_eq(#spawned("pwsh"), 0)
  end)

  it("starts one worker when there is no fresh sample, and only one", function()
    local sample = sample_fn(with_worker())
    write("12\n7.5\n1000\n")
    sample()
    wezterm.__advance(5)
    sample()
    os.remove(path)
    local workers = spawned("worker")
    assert_eq(#workers, 1)
    assert_eq(workers[1][3], "4242")
    assert_eq(#spawned("pwsh"), 0)
  end)

  it("does not show a stale reading as current", function()
    local sample = sample_fn(with_worker())
    write("99\n99.9\n1000\n")
    local text = sample()
    os.remove(path)
    assert_eq(text, "")
  end)

  it("falls back to one process per sample when the worker never delivers", function()
    local sample = sample_fn(with_worker())
    os.remove(path)
    for _ = 1, 10 do
      sample()
      wezterm.__advance(130)
    end
    assert_eq(#spawned("worker"), 3)
    assert_true(#spawned("pwsh") > 0, "never fell back to the per-sample process")
  end)
end)

describe("bar git segment on a pane that has gone", function()
  -- The log had "pane id 7 not found in mux" raised from
  -- get_current_working_dir: tabline can still hold a pane that has just
  -- closed, and the error aborted the whole status update.
  it("renders nothing instead of raising", function()
    wezterm.__reset()
    local render = apply_with(windows()).sections.tabline_c[1]
    local gone = { get_current_working_dir = function() error("pane id 7 not found in mux") end }
    local ok, result = pcall(render, { is_focused = function() return true end }, gone)
    assert_true(ok, tostring(result))
    assert_eq(result, "")
  end)
end)
