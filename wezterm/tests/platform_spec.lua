local platform = require("modules.platform")
local stub = require("stub_wezterm")

describe("platform.detect", function()
  it("recognises windows", function()
    local p = platform.detect("x86_64-pc-windows-msvc")
    assert_eq(p.os, "windows")
    assert_eq(p.default_prog[1], "pwsh")
    assert_eq(p.mod_primary, "CTRL|SHIFT")
  end)

  it("recognises macos and uses CMD", function()
    local p = platform.detect("aarch64-apple-darwin")
    assert_eq(p.os, "macos")
    assert_eq(p.mod_primary, "CMD")
  end)

  it("recognises linux", function()
    local p = platform.detect("x86_64-unknown-linux-gnu")
    assert_eq(p.os, "linux")
    assert_eq(p.mod_primary, "CTRL|SHIFT")
  end)

  it("points at the platform neovim config directory", function()
    assert_true(platform.detect("x86_64-pc-windows-msvc").nvim_config_dir:find("nvim", 1, true) ~= nil)
    assert_true(platform.detect("x86_64-unknown-linux-gnu").nvim_config_dir:find(".config", 1, true) ~= nil)
  end)

  it("gives windows no backdrop, so DWM never blurs behind the window", function()
    local p = platform.detect("x86_64-pc-windows-msvc")
    assert_nil(p.backdrop)
  end)

  it("gives macos a background blur backdrop", function()
    local p = platform.detect("aarch64-apple-darwin")
    assert_eq(p.backdrop.key, "macos_window_background_blur")
    assert_eq(p.backdrop.value, 30)
  end)

  it("gives linux no backdrop", function()
    local p = platform.detect("x86_64-unknown-linux-gnu")
    assert_nil(p.backdrop)
  end)

  it("gives windows a two-line cpu and memory sample command", function()
    local command = platform.detect("x86_64-pc-windows-msvc").sysinfo_command
    assert_true(command:find("Win32_Processor", 1, true) ~= nil)
    assert_true(command:find("Win32_OperatingSystem", 1, true) ~= nil)
  end)

  it("leaves the other platforms without a sample command", function()
    assert_nil(platform.detect("x86_64-unknown-linux-gnu").sysinfo_command)
    assert_nil(platform.detect("aarch64-apple-darwin").sysinfo_command)
  end)
end)

describe("platform.find_pwsh", function()
  -- wezterm-gui does not necessarily see PowerShell 7 on its PATH -- launched
  -- from a shortcut it inherits whatever PATH Explorer had -- and a bare "pwsh"
  -- then fails in background_child_process with "program not found". So the
  -- shell is looked up at the places it is installed to, by absolute path.
  local function env(values)
    return function(name) return values[name] end
  end

  local function only(path)
    return function(candidate) return candidate == path end
  end

  it("finds PowerShell 7 under Program Files", function()
    local path = "C:\\Program Files\\PowerShell\\7\\pwsh.exe"
    local found = platform.find_pwsh(only(path), env({ ProgramFiles = "C:\\Program Files" }))
    assert_eq(found, path)
  end)

  it("finds a scoop install under the home directory", function()
    local path = "C:\\Users\\a\\scoop\\apps\\pwsh\\current\\pwsh.exe"
    local found = platform.find_pwsh(only(path), env({ USERPROFILE = "C:\\Users\\a" }))
    assert_eq(found, path)
  end)

  it("finds one on PATH as a last resort", function()
    local path = "D:\\tools\\ps\\pwsh.exe"
    local found = platform.find_pwsh(only(path), env({ PATH = "C:\\Windows;D:\\tools\\ps\\;C:\\bin" }))
    assert_eq(found, path)
  end)

  it("falls back to the bare name when nothing is found", function()
    assert_eq(platform.find_pwsh(function() return false end, env({})), "pwsh")
  end)
end)

describe("platform.detect with a resolved shell", function()
  it("gives the default shell and the background polls the same absolute path", function()
    local path = "C:\\Program Files\\PowerShell\\7\\pwsh.exe"
    local p = platform.detect("x86_64-pc-windows-msvc",
      function(candidate) return candidate == path end,
      function(name) return name == "ProgramFiles" and "C:\\Program Files" or nil end)
    assert_eq(p.default_prog[1], path)
    assert_eq(p.shell_cmd("git status")[1], path)
  end)
end)

describe("platform.shell_cmd", function()
  it("runs the program it is handed on windows", function()
    local argv = platform.shell_cmd("windows", "git status", "C:\\pwsh.exe")
    assert_eq(argv[1], "C:\\pwsh.exe")
    assert_eq(argv[#argv], "git status")
  end)

  it("wraps a command for powershell on windows", function()
    local argv = platform.shell_cmd("windows", "git status")
    assert_eq(argv[1], "pwsh")
    assert_eq(argv[2], "-NoProfile")
    assert_eq(argv[#argv], "git status")
  end)

  it("wraps a command for sh elsewhere", function()
    local argv = platform.shell_cmd("linux", "git status")
    assert_eq(argv[1], "sh")
    assert_eq(argv[2], "-c")
    assert_eq(argv[3], "git status")
  end)
end)

describe("platform.current", function()
  -- current() memoises into a module-local upvalue that this file's own
  -- describe blocks above never touch (they call detect() directly), so
  -- entering this block is guaranteed to be the first call to current()
  -- in the whole suite: nothing else requires modules.platform.
  it("detects the triple in effect on its first call", function()
    stub.__set_triple("aarch64-apple-darwin")
    local p = platform.current()
    assert_eq(p.os, "macos")
  end)

  it("keeps returning the first result after the triple changes", function()
    stub.__set_triple("x86_64-unknown-linux-gnu")
    local p = platform.current()
    -- Still macos: memoised from the previous case, not re-detected.
    assert_eq(p.os, "macos")
  end)
end)
