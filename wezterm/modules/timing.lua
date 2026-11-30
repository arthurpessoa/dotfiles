local wezterm = require("wezterm")

local M = {}

-- Everything this config does on a status tick runs on the GUI thread, so a
-- slow call there is a window that stops repainting and stops taking input.
-- The freezes after long sessions left nothing in the log that said which call
-- it was, so the expensive ones are measured, and anything over SLOW_MS is
-- written out with wezterm.log_warn -- to the same wezterm-gui log file, under
-- ~/.local/share/wezterm, that the next freeze can be read from.
--
-- 50ms is three frames at 60Hz: below it nothing is felt, above it the window
-- visibly hitches. A label reports at most once per REPORT_SECONDS and carries
-- how many slow calls it held back meanwhile, so a call that is slow on every
-- tick says so once a minute instead of filling the log.
M.SLOW_MS = 50
M.REPORT_SECONDS = 60

local reports = {}

local function now_seconds()
  return tonumber(wezterm.time.now():format("%s%.3f"))
end

function M.reset()
  reports = {}
end

function M.note(label, elapsed_ms, at)
  if elapsed_ms < M.SLOW_MS then return end

  local entry = reports[label]
  if not entry then
    entry = { at = -math.huge, count = 0, worst = 0 }
    reports[label] = entry
  end
  entry.count = entry.count + 1
  entry.worst = math.max(entry.worst, elapsed_ms)

  if at - entry.at < M.REPORT_SECONDS then return end

  wezterm.log_warn(string.format(
    "slow: %s took %.0fms (%d slow calls since the last report, worst %.0fms)",
    label, elapsed_ms, entry.count, entry.worst))
  entry.at, entry.count, entry.worst = at, 0, 0
end

-- Calls fn with the remaining arguments and returns what it returns. An error
-- is still timed and then raised again unchanged.
function M.measure(label, fn, ...)
  local started = now_seconds()
  local results = table.pack(pcall(fn, ...))
  local finished = now_seconds()
  M.note(label, (finished - started) * 1000, finished)
  if not results[1] then error(results[2], 0) end
  return table.unpack(results, 2, results.n)
end

return M
