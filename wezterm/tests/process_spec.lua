local wezterm = require("wezterm")
local process = require("modules.process")

-- chain() and pick() are the pure half of the module and are exercised through
-- a fake lookup table. cached() is the other thing worth asserting: every call
-- it lets through is a wezterm.procinfo walk on the GUI thread, so what matters
-- is how many of them it does not let through.

local function tree(entries)
  return function(pid) return entries[pid] end
end

describe("process.chain", function()
  it("reads root first and stops below wezterm", function()
    local lookup = tree({
      [4] = { name = "bash", ppid = 3 },
      [3] = { name = "claude", ppid = 2 },
      [2] = { name = "pwsh", ppid = 1 },
      [1] = { name = "wezterm-gui", ppid = 0 },
    })
    local chain = process.chain(4, lookup)
    assert_eq(table.concat(chain, " "), "pwsh claude bash")
  end)

  it("stops rather than spinning on a cycle in the parent chain", function()
    local lookup = tree({
      [2] = { name = "a", ppid = 1 },
      [1] = { name = "b", ppid = 2 },
    })
    assert_eq(#process.chain(2, lookup), 2)
  end)
end)

describe("process.chain against wezterm's own pid", function()
  -- On Windows every lookup is a snapshot of the system process table plus a
  -- build of the looked-up process's entire subtree, each node opened to read
  -- its path, argv and cwd. Looking up wezterm-gui itself therefore walks every
  -- process in every pane, and that subtree only grows over a long session.
  -- The walk has to stop before it, not after it.
  it("never looks up the pid it is told to stop at", function()
    local asked = {}
    local entries = {
      [4] = { name = "bash", ppid = 3 },
      [3] = { name = "claude", ppid = 2 },
      [2] = { name = "pwsh", ppid = 1 },
      [1] = { name = "wezterm-gui", ppid = 0 },
    }
    local chain = process.chain(4, function(pid)
      table.insert(asked, pid)
      return entries[pid]
    end, 1)
    assert_eq(table.concat(chain, " "), "pwsh claude bash")
    assert_eq(table.concat(asked, " "), "4 3 2")
  end)
end)

describe("process.resolve_uncached", function()
  local function with_procinfo(entries, fn)
    local asked = {}
    local saved = wezterm.procinfo
    wezterm.procinfo = {
      pid = function() return 1 end,
      get_info_for_pid = function(pid)
        table.insert(asked, pid)
        return entries[pid]
      end,
    }
    local ok, result = pcall(fn)
    wezterm.procinfo = saved
    if not ok then error(result, 0) end
    return result, asked
  end

  it("reuses the foreground info and stops below wezterm", function()
    local pane = {
      get_foreground_process_info = function()
        return { pid = 4, ppid = 3, name = "bash.exe", executable = "C:\\Program Files\\Git\\bin\\bash.exe" }
      end,
    }
    local name, asked = with_procinfo({
      [3] = { ppid = 2, executable = "C:\\bin\\claude.exe" },
      [2] = { ppid = 1, executable = "C:\\Program Files\\PowerShell\\7\\pwsh.exe" },
      [1] = { ppid = 0, executable = "C:\\Program Files\\WezTerm\\wezterm-gui.exe" },
    }, function() return process.resolve_uncached(pane) end)
    assert_eq(name, "claude")
    assert_eq(table.concat(asked, " "), "3 2")
  end)
end)

describe("process.pick", function()
  it("takes the shallowest process that is not a shell", function()
    assert_eq(process.pick({ "pwsh", "claude", "bash" }), "claude")
  end)

  it("falls back to the innermost shell for a pane at a prompt", function()
    assert_eq(process.pick({ "pwsh", "bash" }), "bash")
  end)

  it("answers empty for an empty chain", function()
    assert_eq(process.pick({}), "")
  end)
end)

describe("process.cached", function()
  local calls

  local function counted(name)
    return function()
      calls = calls + 1
      return name
    end
  end

  local function fresh()
    wezterm.__reset()
    process.reset_cache()
    calls = 0
  end

  it("walks once for repeated asks about the same pane", function()
    fresh()
    -- The shape of a single status tick: the tick itself, the agent segment and
    -- the tab bar's two components all ask about the same pane.
    for _ = 1, 4 do
      assert_eq(process.cached(7, counted("claude")), "claude")
    end
    assert_eq(calls, 1)
  end)

  it("walks again once the entry is stale", function()
    fresh()
    process.cached(7, counted("claude"))
    wezterm.__advance(process.CACHE_SECONDS + 0.01)
    process.cached(7, counted("nvim"))
    assert_eq(calls, 2)
    assert_eq(process.cached(7, counted("nvim")), "nvim")
  end)

  it("keeps panes apart", function()
    fresh()
    assert_eq(process.cached(1, counted("claude")), "claude")
    assert_eq(process.cached(2, counted("nvim")), "nvim")
    assert_eq(process.cached(1, counted("wrong")), "claude")
    assert_eq(calls, 2)
  end)

  it("never caches a pane that has no id", function()
    fresh()
    process.cached(nil, counted("claude"))
    process.cached(nil, counted("claude"))
    assert_eq(calls, 2)
  end)
end)

describe("process.descend", function()
  local function node(executable, start_time, children)
    local map = {}
    for i, child in ipairs(children or {}) do map[100 + i] = child end
    return { executable = executable, start_time = start_time, children = map }
  end

  it("follows the tree down from the pane's shell", function()
    local tree = node("C:\\pwsh.exe", 1, {
      node("C:\\claude.exe", 2, { node("C:\\bash.exe", 3) }),
    })
    assert_eq(table.concat(process.descend(tree), " "), "pwsh claude bash")
    assert_eq(process.pick(process.descend(tree)), "claude")
  end)

  it("takes the most recently started child where there are several", function()
    local tree = node("C:\\pwsh.exe", 1, {
      node("C:\\old.exe", 2),
      node("C:\\nvim.exe", 9),
    })
    assert_eq(process.pick(process.descend(tree)), "nvim")
  end)

  it("is the shell alone for a pane at its prompt", function()
    assert_eq(process.pick(process.descend(node("C:\\pwsh.exe", 1))), "pwsh")
  end)
end)

describe("process.resolve_uncached with a known root", function()
  -- The shell at the top of a pane lives exactly as long as the pane, so once
  -- a walk has found it, one look at its tree answers every later resolve: no
  -- foreground query and no climb back up through the parents.
  local function harness(trees, flat)
    local asked, foreground = {}, 0
    local saved = wezterm.procinfo
    wezterm.procinfo = {
      pid = function() return 1 end,
      get_info_for_pid = function(pid)
        table.insert(asked, pid)
        return trees[pid] or flat[pid]
      end,
    }
    local pane = {
      pane_id = function() return 9 end,
      get_foreground_process_info = function()
        foreground = foreground + 1
        return { pid = 4, ppid = 3, executable = "C:\\bash.exe" }
      end,
    }
    local function run()
      asked = {}
      local name = process.resolve_uncached(pane)
      return name, table.concat(asked, " ")
    end
    return run, function() return foreground end, function() wezterm.procinfo = saved end
  end

  local flat = {
    [3] = { ppid = 2, executable = "C:\\claude.exe" },
    [2] = { ppid = 1, executable = "C:\\pwsh.exe" },
  }

  it("looks only at the root's tree once the root is known", function()
    process.reset_cache()
    local tree = {
      executable = "C:\\pwsh.exe", start_time = 1,
      children = { [3] = { executable = "C:\\claude.exe", start_time = 2, children = {} } },
    }
    local run, foreground, restore = harness({}, flat)
    local first, first_asked = run()
    -- From here on pid 2 answers with its whole tree, as it does in wezterm.
    flat[2] = tree
    local second, second_asked = run()
    flat[2] = { ppid = 1, executable = "C:\\pwsh.exe" }
    restore()
    assert_eq(first, "claude")
    assert_eq(first_asked, "3 2")
    assert_eq(second, "claude")
    assert_eq(second_asked, "2")
    assert_eq(foreground(), 1)
  end)

  it("walks again when the remembered root has gone", function()
    process.reset_cache()
    local run, foreground, restore = harness({}, flat)
    run()
    local saved_root = flat[2]
    flat[2] = nil
    local name = run()
    flat[2] = saved_root
    restore()
    assert_eq(foreground(), 2)
    assert_eq(name, "claude")
  end)
end)
