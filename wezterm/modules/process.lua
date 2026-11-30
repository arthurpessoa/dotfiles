local wezterm = require("wezterm")
local icons = require("modules.icons")
local timing = require("modules.timing")

local M = {}

-- WezTerm's own foreground process is the deepest one it can find in the pane's
-- process tree, which is the wrong end of it for anything that spawns helpers.
-- A Claude Code pane is pwsh -> claude -> {bash, python -m some_mcp_server}, and
-- the tab ends up named after whichever MCP server happens to sit deepest. What
-- the tab should name is the thing the user started, so the tree is walked back
-- up to the pane's root and the first process that is not a shell wins.

-- Only ever hosts something else, so it is never the answer unless it is all
-- there is. bash is here twice over: it is a shell in its own right and it is
-- also what Claude Code runs every command through.
M.SHELLS = {
  pwsh = true, powershell = true, cmd = true, conhost = true,
  bash = true, sh = true, dash = true, zsh = true, fish = true,
  wsl = true, wslhost = true, login = true, env = true,
}

-- Walking up stops here: above the pane's root process is WezTerm itself.
M.ROOTS = {
  ["wezterm-gui"] = true, wezterm = true, ["wezterm-mux-server"] = true,
}

-- A pane's tree is a handful of processes deep; the cap is only there so a
-- surprise cycle in the parent chain cannot spin.
M.MAX_DEPTH = 16

-- How long a resolved name stands before the tree is walked again.
--
-- Every lookup() is a wezterm.procinfo call, and on Windows that is a snapshot
-- of the whole system process table, not a read of one pid. A resolve is up to
-- MAX_DEPTH of them. The callers are worse than they look: update-status walks
-- one per tab, the agent segment walks one more, and format-tab-title walks two
-- per tab (the name and the busy marker) on every tab-bar repaint -- so a
-- three-tab window was taking around a hundred and sixty snapshots per 120ms
-- tick, on the GUI thread, which is what stalls the window while a pane is
-- spawning children.
--
-- One second was still too fast for what this feeds. The snapshot is over the
-- whole system, so its cost tracks the machine's process count and not the
-- window's: measured at 345 live processes, with sixteen of them Claude's, and
-- a Claude pane's tree is pwsh -> claude -> {bash, node} deep, so a resolve is
-- three or four of those. Against a 250ms status tick that is thirty-odd
-- full-table snapshots a second across a workspace. What they produce is a tab
-- title and a busy dot, neither of which is wrong for being three seconds late,
-- and both of which change on a scale of minutes.
M.CACHE_SECONDS = 3.0

-- Panes come and go; the table is wiped rather than swept, since it is rebuilt
-- from one walk each and is only ever a few dozen entries.
local MAX_ENTRIES = 64

local cache = {}
local cache_count = 0

-- pane_id -> pid of the shell at the top of that pane, learned from the first
-- full walk. Wiped together with the name cache.
local roots = {}

-- lookup(pid) answers `{ name = <basename>, ppid = <number> }`, or nil where
-- the process is gone. Returned root first, so the caller reads it the same
-- direction the user built it: shell, then what they typed, then its children.
--
-- stop_pid is wezterm's own pid, and the walk ends on reaching it without
-- looking it up. ROOTS alone only recognised wezterm-gui after the lookup had
-- already been paid for, and on Windows that one lookup was the most expensive
-- call in the config: get_info_for_pid builds the whole subtree of the pid it
-- is given, opening every process in it to read its path, argv and cwd, and
-- wezterm-gui's subtree is every process in every pane. That is the one cost
-- in here that grows for as long as the window stays open -- each Claude
-- session leaves its MCP servers and shells under it -- and it ran on the GUI
-- thread once per tab every few seconds. ROOTS stays for a pane whose shell is
-- not wezterm's own child, such as one served by wezterm-mux-server.
--
-- Alongside the names come their pids, in the same order, and whether the walk
-- reached the top -- wezterm's pid or a ROOTS process -- rather than stopping
-- on a process that vanished mid-walk. Only a walk that reached the top has the
-- pane's shell at pids[1].
function M.chain(pid, lookup, stop_pid)
  local names, pids, seen = {}, {}, {}
  local current = pid
  local complete = false

  for _ = 1, M.MAX_DEPTH do
    if not current or seen[current] then break end
    if stop_pid and current == stop_pid then complete = true break end
    seen[current] = true

    local info = lookup(current)
    if not info or not info.name or info.name == "" then break end
    if M.ROOTS[info.name] then complete = true break end

    table.insert(names, 1, info.name)
    table.insert(pids, 1, current)
    current = info.ppid
  end

  return names, pids, complete
end

-- The names down a process tree, from its root, following at each level the
-- child that started last -- the one the user most recently ran. A tree is
-- what get_info_for_pid answers: { executable, name, start_time, children },
-- with children keyed by pid.
function M.descend(tree)
  local names = {}
  local node = tree
  for _ = 1, M.MAX_DEPTH do
    if not node then break end
    local name = icons.basename(node.executable or node.name)
    if name == "" then break end
    table.insert(names, name)

    -- Latest start wins; pid only breaks ties, so the choice does not depend
    -- on the order pairs() happens to visit the children in.
    local next_node, next_start, next_pid
    for pid, child in pairs(node.children or {}) do
      local start, id = child.start_time or 0, tonumber(pid) or 0
      if not next_node or start > next_start or (start == next_start and id > next_pid) then
        next_node, next_start, next_pid = child, start, id
      end
    end
    node = next_node
  end
  return names
end

-- The shallowest process that is not a shell: `pwsh -> claude -> bash` is
-- claude, `pwsh -> cargo` is cargo, and a pane sitting at a prompt is its own
-- shell. A shell started from a shell falls back to the inner one rather than
-- naming the tab after the outer.
function M.pick(chain)
  for _, name in ipairs(chain) do
    if not M.SHELLS[name] then return name end
  end
  return chain[#chain] or ""
end

local function now_seconds()
  return tonumber(wezterm.time.now():format("%s%.3f"))
end

-- compute() is only called where there is no fresh answer for this pane. A nil
-- pane_id (a pane that has gone away mid-tick) is never cached.
function M.cached(pane_id, compute)
  if pane_id == nil then return compute() end

  local entry = cache[pane_id]
  local now = now_seconds()
  if entry and (now - entry.at) < M.CACHE_SECONDS then
    return entry.name
  end

  local name = compute()
  if not entry then
    if cache_count >= MAX_ENTRIES then
      cache, cache_count, roots = {}, 0, {}
    end
    cache_count = cache_count + 1
  end
  cache[pane_id] = { name = name, at = now }
  return name
end

function M.reset_cache()
  cache, cache_count, roots = {}, 0, {}
end

-- Constant for the life of the process, so asked once.
local wezterm_pid
local function own_pid()
  if wezterm_pid == nil then
    local ok, pid = pcall(function() return wezterm.procinfo.pid() end)
    wezterm_pid = ok and pid or false
  end
  return wezterm_pid or nil
end

function M.lookup(pid)
  local info = wezterm.procinfo.get_info_for_pid(pid)
  if not info then return nil end
  return { name = icons.basename(info.executable or info.name), ppid = info.ppid }
end

-- Everything below talks to WezTerm. chain() and pick() above are the pure
-- part; resolve_uncached is covered against a stubbed procinfo, for the one
-- property that matters most -- which pids it asks about.

-- Once a pane's shell is known, resolving it is one get_info_for_pid on that
-- shell: the answer is its whole tree, and the name is read off the way down.
-- That replaces the foreground query plus a lookup per ancestor -- three
-- subtree builds for a Claude pane, each with its own snapshot of the system
-- process table -- with a single one. The shell lives exactly as long as the
-- pane, so its pid stays right; if it is gone anyway the full walk runs again
-- and learns the new one.
local function from_root(pane_id)
  local root = pane_id and roots[pane_id]
  if not root then return nil end
  local ok, tree = pcall(function() return wezterm.procinfo.get_info_for_pid(root) end)
  if not ok or not tree then
    roots[pane_id] = nil
    return nil
  end
  local name = M.pick(M.descend(tree))
  if name == "" then return nil end
  return name
end

local function walk(pane)
  if not pane then return "" end

  local has_id, pane_id = pcall(function() return pane:pane_id() end)
  pane_id = has_id and pane_id or nil
  local known = from_root(pane_id)
  if known then return known end

  local ok, info = pcall(function() return pane:get_foreground_process_info() end)
  if ok and info and info.pid then
    -- The foreground process already arrived with its name and parent, so it
    -- is answered from here rather than looked up a second time.
    local leaf = { name = icons.basename(info.executable or info.name), ppid = info.ppid }
    local function lookup(pid)
      if pid == info.pid then return leaf end
      return M.lookup(pid)
    end
    local names, pids, complete = M.chain(info.pid, lookup, own_pid())
    if complete and pane_id and pids[1] then
      roots[pane_id] = pids[1]
    end
    local name = M.pick(names)
    if name ~= "" then return name end
  end

  -- No process info: a remote domain, or the process exited mid-call.
  local named, raw = pcall(function() return pane:get_foreground_process_name() end)
  return named and icons.basename(raw) or ""
end

function M.resolve_uncached(pane)
  return timing.measure("process walk", walk, pane)
end

function M.resolve(pane)
  if not pane then return "" end
  local ok, pane_id = pcall(function() return pane:pane_id() end)
  return M.cached(ok and pane_id or nil, function() return M.resolve_uncached(pane) end)
end

-- format-tab-title is handed PaneInformation, which carries the process name
-- but no pid, so the real pane is fetched to get at the tree. The plain name is
-- the fallback, minus its ".exe" -- which is the other half of why tabs read
-- "python.exe" today.
--
-- The cache is consulted from the pane id PaneInformation already carries, so a
-- hit costs neither the mux lookup nor the walk. Both callers of this end up on
-- the same cache entry as M.resolve, which is the point: the status tick and
-- the two tab-bar components ask about the same pane within milliseconds.
function M.for_pane_info(pane_info)
  if not pane_info then return "" end

  return M.cached(pane_info.pane_id, function()
    local ok, pane = pcall(wezterm.mux.get_pane, pane_info.pane_id)
    if ok and pane then
      local name = M.resolve_uncached(pane)
      if name ~= "" then return name end
    end
    return icons.basename(pane_info.foreground_process_name)
  end)
end

return M
