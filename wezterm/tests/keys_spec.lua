local keys = require("modules.keys")

local function find(list, key, mods)
  for _, entry in ipairs(list) do
    if entry.key == key and entry.mods == mods then return entry end
  end
  return nil
end

describe("keys.build", function()
  it("keeps leader pane navigation", function()
    local list = keys.build("CTRL|SHIFT")
    for _, k in ipairs({ "h", "j", "k", "l" }) do
      assert_true(find(list, k, "LEADER") ~= nil, "missing LEADER " .. k)
    end
  end)

  it("uses the primary modifier for tabs and splits", function()
    local list = keys.build("CTRL|SHIFT")
    assert_true(find(list, "t", "CTRL|SHIFT") ~= nil, "missing new tab")
    assert_true(find(list, "v", "CTRL|SHIFT") ~= nil, "missing vertical split")
  end)

  it("swaps to CMD on macos without moving the leader", function()
    local list = keys.build("CMD")
    assert_true(find(list, "t", "CMD") ~= nil, "new tab should use CMD")
    assert_true(find(list, "z", "LEADER") ~= nil, "zoom should stay on LEADER")
  end)

  it("binds the plugin actions", function()
    local list = keys.build("CTRL|SHIFT")
    assert_true(find(list, "s", "LEADER") ~= nil, "missing resurrect save")
    assert_true(find(list, "r", "LEADER") ~= nil, "missing resurrect restore")
    assert_true(find(list, "d", "LEADER") ~= nil, "missing domain picker")
  end)

  -- The split actions are built at press time inside a callback, so the only
  -- way to see which one a key performs is to run the callback.
  local function performed(entry)
    local action
    local window = { perform_action = function(_self, act) action = act end }
    local pane = { get_current_working_dir = function() return "/tmp" end }
    entry.action.fn(window, pane)
    return action.__action
  end

  it("puts the new pane where the key says it goes", function()
    local list = keys.build("CTRL|SHIFT")
    -- WezTerm reads its own names the other way round from vim and tmux:
    -- SplitHorizontal is the one that puts the new pane to the right.
    assert_eq(performed(find(list, "v", "CTRL|SHIFT")), "SplitHorizontal")
    assert_eq(performed(find(list, "h", "CTRL|SHIFT")), "SplitVertical")
  end)

  local function performed_with(entry, cwd_url)
    local action
    local window = { perform_action = function(_self, act) action = act end }
    local pane = {
      get_current_working_dir = function() return cwd_url end,
      get_domain_name = function() return "local" end,
    }
    entry.action.fn(window, pane)
    return action
  end

  it("hands a split the pane's directory as a path, never the url object", function()
    local list = keys.build("CTRL|SHIFT")
    local action = performed_with(find(list, "v", "CTRL|SHIFT"), { file_path = "/home/a/x" })
    assert_eq(action.arg.cwd, "/home/a/x")
  end)

  it("opens a new tab in the pane's directory and domain", function()
    local list = keys.build("CTRL|SHIFT")
    local action = performed_with(find(list, "t", "CTRL|SHIFT"), { file_path = "/home/a/x" })
    assert_eq(action.__action, "SpawnCommandInNewTab")
    assert_eq(action.arg.cwd, "/home/a/x")
    assert_eq(action.arg.domain, "CurrentPaneDomain")
  end)

  it("also navigates with CTRL still held after the leader", function()
    local list = keys.build("CTRL|SHIFT")
    for _, k in ipairs({ "h", "j", "k", "l" }) do
      assert_true(find(list, k, "LEADER|CTRL") ~= nil, "missing LEADER|CTRL " .. k)
    end
  end)

  -- CTRL+L has to reach the shell to clear it, and nothing else should be
  -- stolen from the pane either.
  it("leaves plain CTRL hjkl to the running program", function()
    local list = keys.build("CTRL|SHIFT")
    for _, k in ipairs({ "h", "j", "k", "l" }) do
      assert_eq(find(list, k, "CTRL"), nil)
    end
  end)

  -- The one plain CTRL key this config does take, and it is taken deliberately:
  -- the split on CTRL+SHIFT+V sits where WezTerm's own paste would be, so
  -- without this there is no binding that pastes the clipboard at all.
  it("pastes the clipboard on plain CTRL v", function()
    local list = keys.build("CTRL|SHIFT")
    local entry = find(list, "v", "CTRL")
    assert_true(entry ~= nil, "missing CTRL v paste")
    assert_eq(entry.action.__action, "PasteFrom")
    -- Not PrimarySelection: that is the one thing the surviving default
    -- bindings already did, and it is not what CTRL+V is expected to paste.
    assert_eq(entry.action.arg, "Clipboard")
  end)

  it("keeps the split on the primary modifier, not on plain CTRL", function()
    local list = keys.build("CTRL|SHIFT")
    assert_eq(performed(find(list, "v", "CTRL|SHIFT")), "SplitHorizontal")
  end)
end)

-- The plugin handles cannot be exercised for real here, so apply() is checked
-- against fakes: what matters is which surface it reaches for, since both
-- plugins changed shape after the plan was written.
local function fake_plugins(log)
  return {
    resurrect = {
      state_manager = { save_state = function() end, load_state = function() return {} end },
      workspace_state = { get_workspace_state = function() return {} end,
        restore_workspace = function() end },
      fuzzy_loader = { fuzzy_load = function() end },
    },
    domains = {
      -- The real plugin appends one entry per configured key to config.keys.
      apply_to_config = function(config, opts)
        log.domain_opts = opts
        for name, key in pairs(opts.keys) do
          table.insert(config.keys, { key = key.key, mods = key.mods, action = name })
        end
      end,
    },
  }
end

describe("keys.apply", function()
  local function applied()
    local log = {}
    local config = {}
    keys.apply(config, fake_plugins(log), { mod_primary = "CTRL|SHIFT" })
    return config, log
  end

  it("lets quick_domains bind its own picker on the leader", function()
    local config, log = applied()
    assert_eq(log.domain_opts.keys.attach.key, "d")
    assert_eq(log.domain_opts.keys.attach.mods, "LEADER")
  end)

  it("gives the plugin's splits the same keys as this config's own", function()
    local _config, log = applied()
    -- quick_domains names its splits after WezTerm's actions, so its hsplit is
    -- the one that opens beside -- which is what V does everywhere else here.
    assert_eq(log.domain_opts.keys.hsplit.key, "V")
    assert_eq(log.domain_opts.keys.vsplit.key, "H")
  end)

  it("leaves the plugin no key that collides with an existing binding", function()
    local config, log = applied()
    for name, key in pairs(log.domain_opts.keys) do
      assert_true(key.mods == "LEADER", name .. " should sit behind the leader")
      local seen = 0
      for _, entry in ipairs(config.keys) do
        if entry.key == key.key and entry.mods == key.mods then seen = seen + 1 end
      end
      assert_eq(seen, 1, "quick_domains " .. name .. " should be bound exactly once")
    end
  end)

  it("replaces every placeholder with a real action", function()
    local config = applied()
    for _, entry in ipairs(config.keys) do
      assert_true(entry.action ~= nil, "binding left without an action")
      assert_true(type(entry.action) ~= "table" or entry.action.__action ~= "Nop",
        (entry.key or "?") .. " is still a placeholder")
    end
  end)

  it("keeps the leader on CTRL q", function()
    local config = applied()
    assert_eq(config.leader.key, "q")
    assert_eq(config.leader.mods, "CTRL")
  end)
end)

describe("keys.spawn_target", function()
  -- What a new pane or tab is started with, worked out from the pane it is
  -- opened from. The url is what pane:get_current_working_dir() returns.
  local function url(file_path, host)
    return { file_path = file_path, host = host }
  end

  local windows = { os = "windows", domain = "local" }

  local function args_of(target)
    return target.args and table.concat(target.args, " ") or nil
  end

  -- The bug this replaces: the Url object itself was handed over as cwd, which
  -- WezTerm read as the string "file:///C:/..." and rejected as unreadable, so
  -- every new pane opened in the default directory instead.
  it("hands a windows pane its directory as a plain path", function()
    local target = keys.spawn_target(url("/C:/Projects/solstice-godot/", ""), windows)
    assert_eq(target.cwd, "C:/Projects/solstice-godot/")
    assert_nil(target.args)
  end)

  it("keeps a share path as a share path", function()
    local target = keys.spawn_target(url("/Ubuntu/home/arthur", "wsl.localhost"), windows)
    assert_eq(target.cwd, "\\\\wsl.localhost\\Ubuntu\\home\\arthur")
  end)

  -- A pane running wsl.exe from a local shell: the new pane opens WSL again,
  -- in the directory the shell inside it reported.
  it("reopens WSL at the linux directory of a pane running wsl", function()
    local ctx = { os = "windows", domain = "local", wsl = { argv = { "wsl.exe" } } }
    local target = keys.spawn_target(url("/home/arthur/projects/x", "arthur-desktop"), ctx)
    assert_eq(args_of(target), "wsl.exe --cd /home/arthur/projects/x")
    assert_nil(target.cwd)
  end)

  it("keeps the distribution the pane was started with", function()
    local ctx = { os = "windows", domain = "local", wsl = { argv = { "wsl.exe", "-d", "Debian" } } }
    assert_eq(args_of(keys.spawn_target(url("/srv"), ctx)), "wsl.exe -d Debian --cd /srv")
    ctx.wsl.argv = { "C:\\Windows\\system32\\wsl.exe", "--distribution", "Ubuntu-24.04" }
    assert_eq(args_of(keys.spawn_target(url("/srv"), ctx)), "wsl.exe -d Ubuntu-24.04 --cd /srv")
  end)

  -- Without a shell inside WSL reporting its directory, WezTerm only knows the
  -- Windows directory wsl.exe was started from; wsl --cd takes that too.
  it("still reopens WSL when only the windows directory is known", function()
    local ctx = { os = "windows", domain = "local", wsl = { argv = { "wsl.exe" } } }
    assert_eq(args_of(keys.spawn_target(url("/C:/Users/arthu/"), ctx)), "wsl.exe --cd C:/Users/arthu/")
  end)

  it("passes the linux path straight through in a WSL domain", function()
    local target = keys.spawn_target(url("/home/arthur"), { os = "windows", domain = "WSL:Ubuntu" })
    assert_eq(target.cwd, "/home/arthur")
  end)

  it("passes the path straight through off windows", function()
    assert_eq(keys.spawn_target(url("/home/a/x"), { os = "linux", domain = "local" }).cwd, "/home/a/x")
  end)

  it("leaves everything to wezterm when the directory is unknown", function()
    local target = keys.spawn_target(nil, windows)
    assert_nil(target.cwd)
    assert_nil(target.args)
  end)
end)

describe("keys.wsl_distro", function()
  it("reads -d and --distribution", function()
    assert_eq(keys.wsl_distro({ "wsl", "-d", "Ubuntu" }), "Ubuntu")
    assert_eq(keys.wsl_distro({ "wsl", "--distribution", "Arch" }), "Arch")
    assert_nil(keys.wsl_distro({ "wsl", "--cd", "~" }))
    assert_nil(keys.wsl_distro(nil))
  end)
end)
