local wezterm = require("wezterm")
local icons = require("modules.icons")
local activity = require("modules.activity")
local git = require("modules.git")
local agent = require("modules.agent")
local process = require("modules.process")
local timing = require("modules.timing")

local M = {}

-- How often the CPU/memory sample is taken. Sampling costs a process launch,
-- so it is deliberately much slower than the status tick.
--
-- It costs much more than a launch. Measured on this machine: the pwsh spawn is
-- 373ms and the Win32_Processor query another 1158ms, because LoadPercentage is
-- defined as an average over a sampling window and the WMI provider sleeps out
-- that window before answering. There is no cheap instantaneous CPU percent on
-- Windows -- Win32_PerfFormattedData_PerfOS_Processor measured worse still, at
-- 6.1s for the first call -- so the fix is to ask less often rather than to ask
-- differently. At 10s this segment alone was holding ~15% of a core to render
-- two numbers; 30s is well inside how fast a glanceable load readout has to be.
local SYSINFO_POLL_SECONDS = 30

-- agent-deck reads each pane's scrollback to tell working from waiting, so it
-- runs far slower than the status tick as well. It is not cheap: update_pane
-- pulls a hundred lines out of the pane, strips ANSI from them and runs the
-- pattern set over the result, per pane, on the GUI thread. Half a second of
-- that against a pane streaming output is felt as input lag.
-- The cost is per pane, so it is a workspace full of agents that feels it, not
-- one busy pane: a window of eight Claude panes was running eight of those
-- scans every 2s on the GUI thread. The states this drives are "working",
-- "waiting" and "idle", which a human reads at a glance and none of which turn
-- over in under a second, so the poll can be slower than the eye without the
-- segment ever looking stale. agent-deck's own transitions still arrive
-- promptly through the OSC user var, which is not on this clock.
local AGENT_POLL_SECONDS = 5.0
local agent_polled_at = -math.huge

-- How often a sample file is re-read. The samples themselves are written by
-- background processes on much slower intervals, so opening them on every tick
-- only ever re-read the same bytes.
local READ_SECONDS = 1.0

-- The sysinfo poll is a single global reading, not per-pane state, so it lives
-- here rather than in the `state` table bar.apply is handed. Both are rebuilt
-- from scratch on every config reload.
local function new_sysinfo()
  return {
    polled_at = -math.huge, read_at = -math.huge, text = nil, path = nil, cpu = nil, ram = nil,
    worker_started_at = -math.huge, worker_attempts = 0, worker_failed = false,
  }
end
local sysinfo = new_sysinfo()

-- For the specs: the sample state is module-wide, like the real one.
function M.reset_samples()
  sysinfo = new_sysinfo()
end

-- The load sample's own process. Starting pwsh for every sample cost 373ms of
-- CPU each time; platform.sysinfo_worker is instead one pwsh that stays up,
-- samples every SYSINFO_POLL_SECONDS and exits by itself once wezterm-gui is
-- gone. Each sample it writes ends with a line holding the time it was taken,
-- which is how this side knows a worker is alive -- including one started by
-- an earlier load of this config, which a reload simply goes on reading.
--
-- A worker is (re)started when no sample is fresher than WORKER_STALE_SECONDS,
-- at most once per WORKER_RETRY_SECONDS. After WORKER_MAX_ATTEMPTS starts
-- that never produced a fresh sample, the worker is given up on for this load
-- of the config and the old one-process-per-sample path takes over, so a
-- worker that cannot run costs a few minutes of an empty segment, not the
-- segment.
local WORKER_STALE_SECONDS = 3 * SYSINFO_POLL_SECONDS
local WORKER_RETRY_SECONDS = 120
local WORKER_MAX_ATTEMPTS = 3

local function own_pid()
  local ok, pid = pcall(function() return wezterm.procinfo.pid() end)
  return ok and pid or nil
end

-- Tab titles are not redrawn on the status tick. WezTerm calls
-- format-tab-title often enough, but it repaints the tab bar only every few
-- seconds, so a rotating frame there reads as a glyph stuck at a random angle.
-- Measured on wezterm 20260731-083202-9554bdd0 by putting the frame index in
-- the tab as a digit: it changed twice in six seconds. The busy marker in a tab
-- is therefore static, and the animated spinner survives only in the right-hand
-- agent segment, which does ride the status tick.
local BUSY_GLYPH = require("glyph").u(0x25cf) -- black circle

-- Fractional seconds. activity.frame advances eight times a second, so whole
-- seconds would pin the spinner to a single frame forever; chrono's %.3f adds
-- the milliseconds. Everything else here only ever takes differences, so the
-- extra precision is free.
local function now_seconds()
  return tonumber(wezterm.time.now():format("%s%.3f"))
end

local function read_file(path)
  if not path then return nil end
  local handle = io.open(path, "r")
  if not handle then return nil end
  local text = handle:read("*a")
  handle:close()
  return text
end

-- Every sample in this module goes through here: a background process writes
-- to a file and the status callback only ever opens that file. Nothing on the
-- callback waits for a child process.
--
-- The read is on its own, faster clock rather than on the poll's. Reading only
-- when the poll fires would land on the file at the moment the redirection has
-- just truncated it, so the segment would always be showing the reading before
-- last; reading on every tick opened the same unchanged file eight times a
-- second. READ_SECONDS sits between the two.
--
-- The spawn is guarded. Raised out of here, its error would leave through a
-- tabline component and abort tabline's whole update-status handler, and
-- WezTerm stops at the first handler that fails -- so the config's own handler,
-- the one that raises the activity notifications, would be skipped with it.
-- A failure is logged once per sample rather than on every poll: unguarded,
-- one unresolvable program name filled a 16MB log in five days.
--
-- `argv` is the full command line, redirection to entry.path included. With
-- `may_spawn` false the poll only reads what is already on disk.
local function poll(entry, interval, argv, may_spawn)
  local now = now_seconds()
  if may_spawn ~= false and now - entry.polled_at >= interval then
    entry.polled_at = now
    local ok, err = pcall(wezterm.background_child_process, argv)
    if not ok and not entry.spawn_failed then
      entry.spawn_failed = true
      wezterm.log_error(string.format("bar: could not start a sample (%s): %s",
        table.concat(argv, " "), tostring(err)))
    end
  end
  if now - (entry.read_at or -math.huge) >= READ_SECONDS then
    entry.read_at = now
    entry.text = read_file(entry.path)
  end
  return entry.text
end

-- A pane's working directory arrives as a URL, and on Windows its file_path
-- keeps the URL's leading slash: "/C:/Projects/x". git rejects that outright,
-- so drop the slash when a drive letter follows it. The pattern cannot match a
-- POSIX path, so this is not an OS branch.
--
-- The call is guarded: tabline can still hand over a pane that has just
-- closed, and get_current_working_dir then raises "pane id N not found in
-- mux", which used to abort the whole status update.
local function pane_cwd(pane)
  if not pane then return nil end
  local ok, url = pcall(function() return pane:get_current_working_dir() end)
  local path = ok and url and url.file_path or nil
  if not path then return nil end
  return (path:gsub("^/(%a:)", "%1"))
end

-- Which repository a directory belongs to does not change from one tick to
-- the next, so the walk up to .git is remembered for a while rather than
-- repeated eight times a second.
local ROOT_SECONDS = 30

local function repo_root(state, cwd, now)
  state.git_roots = state.git_roots or {}
  local known = state.git_roots[cwd]
  if known and now - known.at < ROOT_SECONDS then return known.root end
  local root = git.find_root(cwd)
  state.git_roots[cwd] = { root = root, at = now }
  return root
end

-- The poll is keyed on the repository root, so every subdirectory of one
-- repository shares one poll, and it only spawns for the focused window: an
-- unfocused window keeps showing its last reading, and the segment catches up
-- within one interval of the window being focused again. Outside a repository
-- there is nothing to poll and nothing is spawned.
local function refresh_git(state, platform, cwd, focused)
  if not cwd then return nil end
  local root = repo_root(state, cwd, now_seconds())
  if not root then return nil end
  local key = git.repo_key(root)
  local entry = state.git[key]

  if not entry then
    entry = {
      info = nil,
      polled_at = -math.huge,
      read_at = -math.huge,
      text = nil,
      path = git.cache_path(platform.temp_dir, key),
    }
    state.git[key] = entry
  end

  -- `git -C` rather than `cd <dir> && git`: one command and no shell chaining.
  -- The command line itself, cmd.exe on Windows, is platform.lua's.
  local text = poll(entry, git.POLL_SECONDS, platform.git_status_cmd(root, entry.path), focused)

  -- Only a reading that carries a branch header counts. The file is truncated
  -- the instant the poll starts, so a read can land on an empty or half-written
  -- one, and git's own failures land in it too; parsing either would render a
  -- confident, wrong segment. Anything unrecognised leaves the last reading in
  -- place, and only a definite "no repository here" clears it.
  if text and text:find("# branch.head", 1, true) then
    entry.info = git.parse(text)
  elseif text and text:find("not a git repository", 1, true) then
    entry.info = nil
  end

  return entry.info
end

local function refresh_sysinfo(platform)
  -- Only the platforms platform.lua has a verified sample command for show a
  -- reading; elsewhere the section is simply absent.
  if not platform.sysinfo_command then return nil end
  sysinfo.path = sysinfo.path or (platform.temp_dir .. "/wezterm-sysinfo")

  local now = now_seconds()
  local parent = platform.sysinfo_worker and not sysinfo.worker_failed and own_pid()

  if parent then
    -- Read-only poll: the file is the worker's.
    local text = poll(sysinfo, SYSINFO_POLL_SECONDS, nil, false)
    local cpu, ram, stamp = (text or ""):match("([%d%.]+)%s*\r?\n%s*([%d%.]+)%s*\r?\n%s*(%d+)")
    if stamp and now - tonumber(stamp) < WORKER_STALE_SECONDS then
      sysinfo.cpu, sysinfo.ram, sysinfo.worker_attempts = cpu, ram, 0
      return sysinfo.cpu, sysinfo.ram
    end

    -- No live worker. Whatever is on screen is as old as the dead one, so
    -- clear it rather than present it as current.
    sysinfo.cpu, sysinfo.ram = nil, nil
    if now - sysinfo.worker_started_at >= WORKER_RETRY_SECONDS then
      if sysinfo.worker_attempts >= WORKER_MAX_ATTEMPTS then
        sysinfo.worker_failed = true
        wezterm.log_error("bar: the load sample worker never produced a sample; sampling per process instead")
      else
        sysinfo.worker_attempts = sysinfo.worker_attempts + 1
        sysinfo.worker_started_at = now
        local ok, err = pcall(wezterm.background_child_process, platform.sysinfo_worker(sysinfo.path, parent, SYSINFO_POLL_SECONDS))
        if not ok then
          wezterm.log_error("bar: could not start the load sample worker: " .. tostring(err))
        end
      end
    end
    if not sysinfo.worker_failed then return nil end
  end

  local text = poll(sysinfo, SYSINFO_POLL_SECONDS,
    platform.shell_cmd(string.format('%s > "%s" 2>&1', platform.sysinfo_command, sysinfo.path)))
  -- The file is empty for as long as the sample takes to run, which is most of
  -- a second; keep the last reading rather than blinking the section out.
  local cpu, ram = (text or ""):match("([%d%.]+)%s*\r?\n%s*([%d%.]+)")
  if cpu then
    sysinfo.cpu, sysinfo.ram = cpu, ram
  end
  return sysinfo.cpu, sysinfo.ram
end

-- agent-deck holds no timer of its own unless apply_to_config installs one, and
-- that also brings its tab titles, its right status and its own notifications.
-- Only the detection is wanted here, so the panes are walked from this module's
-- update-status handler instead and the plugin is left to do nothing else.
local function refresh_agents(plugins, window, now)
  if now - agent_polled_at < AGENT_POLL_SECONDS then return end
  agent_polled_at = now
  timing.measure("agent-deck poll", function()
    -- Only panes whose process is an agent are handed to agent-deck. For any
    -- other pane update_pane would ask for the process tree up to three ways
    -- (foreground info, foreground name, title) to conclude there is nothing
    -- there; the name it needs is already in process.lua's cache, which the
    -- tab bar keeps warm anyway. A pane that has stopped being an agent is
    -- dropped from agent-deck's table right away, so its last state does not
    -- linger on the segment.
    local states
    pcall(function() states = plugins.agent_deck.get_all_agent_states() end)
    for _, tab in ipairs(window:mux_window():tabs()) do
      for _, pane in ipairs(tab:panes()) do
        if agent.is_agent(process.resolve(pane)) then
          pcall(function() plugins.agent_deck.update_pane(pane) end)
        elseif states then
          pcall(function() states[pane:pane_id()] = nil end)
        end
      end
    end

    -- Live panes are taken from every window, not only this one: the states
    -- table is shared, and another window's panes are not stale.
    pcall(function()
      local live = {}
      for _, mux_window in ipairs(wezterm.mux.all_windows()) do
        for _, tab in ipairs(mux_window:tabs()) do
          for _, pane in ipairs(tab:panes()) do
            live[pane:pane_id()] = true
          end
        end
      end
      agent.prune(plugins.agent_deck.get_all_agent_states(), live)
    end)
  end)
end

local function agent_states(plugins)
  local entries
  pcall(function() entries = plugins.agent_deck.get_all_agent_states() end)
  return entries
end

-- tabline derives its own theme from a colour scheme table. Handed the Kanagawa
-- scheme as-is it would take the tab-bar grey for the section background, so
-- point that key at the real background first. get() returns a fresh clone, so
-- this cannot disturb the scheme theme.lua applies to the terminal.
local function tabline_theme(plugins)
  local scheme = plugins.kanagawa.get("wave")
  scheme.tab_bar.inactive_tab.bg_color = scheme.background
  return scheme
end

-- Neovim publishes the file it has open as an OSC 1337 user var (see
-- nvim/lua/config/autocmds.lua) and WezTerm keeps user vars per pane, so the
-- tab can name the file rather than repeat the process. Neovim writes an empty
-- value on exit, which is what puts the tab title back. tabline's own "tab"
-- component renders the literal string "default" for an untitled tab, so the
-- fallback is handled here too.
local function tab_title(tab)
  local pane = tab.active_pane
  local file = pane and pane.user_vars and pane.user_vars["nvim-file"]
  if file and file ~= "" then return file end
  return tab.tab_title or ""
end

-- Read-only on purpose. activity.update advances the store and consumes the
-- busy -> idle transition that raises the notification, and format-tab-title
-- runs on its own schedule as well as on the status tick, so calling update
-- from here would sometimes swallow a notification. The store is advanced in
-- exactly one place: the update-status handler at the bottom of this file.
local function tab_busy_marker(tab)
  local pane = tab.active_pane
  if not pane then return "" end
  if icons.lookup(process.for_pane_info(pane)).kind ~= "busy" then return "" end
  return " " .. BUSY_GLYPH
end

-- Neovim publishes its diagnostic counts as "E:2 W:5" (see
-- nvim/lua/config/autocmds.lua). Anything unrecognised returns nil rather than
-- a zeroed table, so the tab shows nothing instead of a confident "0 errors".
function M.parse_diag(text)
  if not text or text == "" then return nil end
  local errors = tonumber(text:match("E:(%d+)"))
  local warnings = tonumber(text:match("W:(%d+)"))
  if not errors and not warnings then return nil end
  return { errors = errors or 0, warnings = warnings or 0 }
end

-- The counts ride the tab title rather than the right-hand status, because
-- they belong to one pane and the status is per window.
local DIAG_ERROR_GLYPH = require("glyph").u(0xf0159) -- md-close_circle_outline
local DIAG_WARN_GLYPH = require("glyph").u(0xf0026) -- md-alert_outline

local function tab_diag_marker(tab)
  local pane = tab.active_pane
  local vars = pane and pane.user_vars
  if not vars then return "" end

  if vars["nvim-busy"] == "1" then
    return " " .. BUSY_GLYPH
  end

  local diag = M.parse_diag(vars["nvim-diag"])
  if not diag then return "" end

  local out = {}
  if diag.errors > 0 then
    table.insert(out, DIAG_ERROR_GLYPH .. diag.errors)
  end
  if diag.warnings > 0 then
    table.insert(out, DIAG_WARN_GLYPH .. diag.warnings)
  end
  return " " .. table.concat(out, " ")
end

-- tabline's own "process" component names the tab after WezTerm's foreground
-- process, extension and all, and picks its icon from the same string; both are
-- wrong for a pane running an agent (see modules/process.lua). Drawing the
-- segment here keeps one name and one icon, from one resolved process.
--
-- The colour after the glyph has to be restored by hand, since a function
-- component is inlined into the tab as pre-formatted text and tabline only
-- re-applies its own attributes around components it built itself. These are
-- the two it would have used -- config.lua's tab.active.fg and tab.inactive.fg.
-- Hovering an inactive tab shifts that colour again, which a component cannot
-- see, so the name stays the unhovered colour for as long as the pointer is on
-- it.
--
-- tabline builds both the active and the inactive component lists for every
-- tab on every tab-bar repaint, so this runs twice per tab per repaint while
-- its output only changes with the process name. The formatted text is kept
-- per pane and per active/inactive colour and rebuilt only when the name moves.
-- Closed panes leave entries behind; the table is wiped rather than swept once
-- it grows past what any window holds.
local MAX_RENDERED = 128

local function tab_process(theme)
  local active_fg, inactive_fg = theme.ansi[5], theme.foreground
  local rendered, count = {}, 0
  return function(tab)
    local name = process.for_pane_info(tab.active_pane)
    if name == "" then return "" end

    local pane_id = tab.active_pane and tab.active_pane.pane_id
    local key = pane_id and (tostring(pane_id) .. (tab.is_active and ":a" or ":i"))
    local hit = key and rendered[key]
    if hit and hit.name == name then return hit.text end

    local entry = icons.lookup(name)
    local text = wezterm.format({
      { Foreground = { Color = entry.color } },
      { Text = entry.glyph },
      { Foreground = { Color = tab.is_active and active_fg or inactive_fg } },
      { Text = " " .. name .. " " },
    })
    if key then
      if not hit then
        if count >= MAX_RENDERED then rendered, count = {}, 0 end
        count = count + 1
      end
      rendered[key] = { name = name, text = text }
    end
    return text
  end
end

function M.apply(config, plugins, platform, state)
  -- Material Design pair, the same block icons.lua draws from. tabline's own
  -- cpu component uses oct_cpu, which resolves in the font but came out blank
  -- in the bar.
  local CPU_GLYPH = wezterm.nerdfonts.md_chip
  local RAM_GLYPH = wezterm.nerdfonts.md_memory

  -- agent-deck raises its own toast the moment a pane starts waiting, and
  -- agent.update raises one for the same transition. Its own rendering is off
  -- for the same reason: this config draws the segment and the tab titles.
  pcall(function()
    plugins.agent_deck.set_config({
      notifications = { enabled = false },
      tab_title = { enabled = false },
      right_status = { enabled = false },
    })
  end)

  -- Read twice: tabline takes it as its theme, and the tab's own process
  -- component has to restore the foreground colour tabline derives from it.
  local theme = tabline_theme(plugins)

  plugins.tabline.setup({
    options = {
      icons_enabled = true,
      theme = theme,
      section_separators = {
        left = wezterm.nerdfonts.pl_left_hard_divider,
        right = wezterm.nerdfonts.pl_right_hard_divider,
      },
      component_separators = {
        left = wezterm.nerdfonts.pl_left_soft_divider,
        right = wezterm.nerdfonts.pl_right_soft_divider,
      },
      tab_separators = {
        left = wezterm.nerdfonts.pl_left_hard_divider,
        right = wezterm.nerdfonts.pl_right_hard_divider,
      },
    },
    sections = {
      tabline_a = { "mode" },
      tabline_b = { "workspace" },
      tabline_c = {
        function(window, pane)
          local cwd = pane_cwd(pane)
          local focused = window ~= nil and window:is_focused()
          local segment = git.render(refresh_git(state, platform, cwd, focused))
          if not segment then return "" end
          return wezterm.format({
            { Foreground = { Color = segment.color } },
            { Text = segment.text },
          })
        end,
      },
      tab_active = {
        "index",
        tab_process(theme),
        tab_title,
        tab_busy_marker,
        tab_diag_marker,
        "zoomed",
      },
      tab_inactive = {
        "index",
        tab_process(theme),
        tab_title,
        tab_busy_marker,
        tab_diag_marker,
        "zoomed",
      },
      tabline_x = {
        function(window, pane)
          local deck = agent.pick(agent_states(plugins), pane and pane:pane_id() or nil)
          local result = agent.update(
            state.agent, agent.classify(deck, process.resolve(pane)), now_seconds(),
            window:is_focused())
          if result.notify then
            window:toast_notification(result.notify.title, result.notify.body, nil, 6000)
          end
          if not result.segment then return "" end
          return wezterm.format({
            { Foreground = { Color = result.segment.color } },
            { Text = result.segment.text },
          })
        end,
      },
      -- Empty on the platforms platform.lua has no verified sample command
      -- for. It has to be named either way: tabline falls back to its own
      -- datetime and battery components for a section left out entirely, and
      -- its cpu and ram components shell out on every status tick.
      tabline_y = platform.sysinfo_command and {
        function()
          local cpu, ram = refresh_sysinfo(platform)
          if not cpu then return "" end
          -- Leading space on purpose: a glyph placed in the cell immediately
          -- after the section's powerline divider does not get drawn.
          return string.format(" %s %s%%  %s %s GB", CPU_GLYPH, cpu, RAM_GLYPH, ram)
        end,
      } or {},
      tabline_z = { "datetime" },
    },
    extensions = { "resurrect", "quick_domains" },
  })

  plugins.tabline.apply_to_config(config)

  wezterm.on("user-var-changed", function(_window, _pane, name, value)
    agent.on_user_var(state.agent, name, value)
  end)

  -- Timed as a whole as well as in its parts, so a slow tick shows up in the
  -- log even when the time went somewhere the parts do not cover.
  local function on_status(window)
    local focused = window:is_focused()
    refresh_agents(plugins, window, now_seconds())
    for _, tab in ipairs(window:mux_window():tabs_with_info()) do
      local pane = tab.tab:active_pane()
      local result = activity.update(
        state.activity, pane:pane_id(), process.resolve(pane),
        now_seconds(), tab.is_active and focused)
      if result.notify then
        window:toast_notification(result.notify.title, result.notify.body, nil, 6000)
      end
    end
  end

  wezterm.on("update-status", function(window)
    timing.measure("update-status", on_status, window)
  end)
end

return M
