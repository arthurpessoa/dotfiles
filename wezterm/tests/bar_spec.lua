local wezterm = require("wezterm")
local bar = require("modules.bar")
local git = require("modules.git")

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
