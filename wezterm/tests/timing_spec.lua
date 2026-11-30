local wezterm = require("wezterm")
local timing = require("modules.timing")

-- The instrumentation exists so the next freeze leaves something in the log,
-- which means it has to say something when a call is slow and stay quiet
-- otherwise: a warning per slow tick would be the 16MB log over again.

local function capture(fn)
  local lines = {}
  local saved = wezterm.log_warn
  wezterm.log_warn = function(text) table.insert(lines, text) end
  local ok, err = pcall(fn)
  wezterm.log_warn = saved
  if not ok then error(err, 0) end
  return lines
end

local function taking(seconds, value)
  return function()
    wezterm.__advance(seconds)
    return value
  end
end

describe("timing.measure", function()
  it("passes the result through and says nothing about a fast call", function()
    wezterm.__reset()
    timing.reset()
    local result
    local lines = capture(function()
      result = timing.measure("fast", taking(0.001, "claude"))
    end)
    assert_eq(result, "claude")
    assert_eq(#lines, 0)
  end)

  it("names a slow call and how long it took", function()
    wezterm.__reset()
    timing.reset()
    local lines = capture(function()
      timing.measure("process walk", taking(0.25))
    end)
    assert_eq(#lines, 1)
    assert_true(lines[1]:find("process walk", 1, true) ~= nil, lines[1])
    assert_true(lines[1]:find("250ms", 1, true) ~= nil, lines[1])
  end)

  it("reports a label at most once a minute, with what it held back", function()
    wezterm.__reset()
    timing.reset()
    local lines = capture(function()
      for _ = 1, 5 do
        timing.measure("agent poll", taking(0.1))
      end
      wezterm.__advance(timing.REPORT_SECONDS)
      timing.measure("agent poll", taking(0.4))
    end)
    assert_eq(#lines, 2)
    assert_true(lines[2]:find("400ms", 1, true) ~= nil, lines[2])
    assert_true(lines[2]:find("5 slow", 1, true) ~= nil, lines[2])
  end)

  it("still raises what the measured call raised", function()
    wezterm.__reset()
    timing.reset()
    local ok = pcall(timing.measure, "boom", function() error("gone") end)
    assert_true(not ok)
  end)
end)
