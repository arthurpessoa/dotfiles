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

describe("platform.find_git", function()
  local function env(values)
    return function(name) return values[name] end
  end

  local function only(path)
    return function(candidate) return candidate == path end
  end

  it("finds Git for Windows under Program Files", function()
    local path = "C:\\Program Files\\Git\\cmd\\git.exe"
    assert_eq(platform.find_git(only(path), env({ ProgramFiles = "C:\\Program Files" })), path)
  end)

  it("finds a scoop install under the home directory", function()
    local path = "C:\\Users\\a\\scoop\\apps\\git\\current\\cmd\\git.exe"
    assert_eq(platform.find_git(only(path), env({ USERPROFILE = "C:\\Users\\a" })), path)
  end)

  it("falls back to the bare name when nothing is found", function()
    assert_eq(platform.find_git(function() return false end, env({})), "git")
  end)
end)

describe("platform git_status_cmd", function()
  local function windows()
    return platform.detect("x86_64-pc-windows-msvc",
      function(candidate)
        return candidate == "C:\\Program Files\\Git\\cmd\\git.exe"
      end,
      function(name)
        if name == "ProgramFiles" then return "C:\\Program Files" end
        if name == "ComSpec" then return "C:\\Windows\\system32\\cmd.exe" end
        return nil
      end)
  end

  local function index_of(list, value)
    for i, item in ipairs(list) do
      if item == value then return i end
    end
  end

  -- cmd.exe starts in a few milliseconds where pwsh took 373ms, and the git
  -- poll is the one sample that runs every few seconds.
  it("runs git through cmd.exe on windows, not through pwsh", function()
    local argv = windows().git_status_cmd("C:\\Projects\\x", "C:\\Temp\\out")
    assert_eq(argv[1], "C:\\Windows\\system32\\cmd.exe")
    assert_eq(argv[2], "/d")
    assert_eq(argv[3], "/c")
  end)

  -- cmd strips the first and last quote of the line when it starts with one,
  -- which would tear apart a quoted git path; `call` keeps the line from
  -- starting with a quote.
  it("never lets the cmd line start with a quote", function()
    local argv = windows().git_status_cmd("C:\\Projects\\x", "C:\\Temp\\out")
    assert_eq(argv[4], "call")
    assert_eq(argv[5], "C:\\Program Files\\Git\\cmd\\git.exe")
  end)

  -- Each token is its own argument, so a path with spaces is quoted plainly by
  -- the spawner instead of arriving inside one string as \" escapes, which
  -- cmd does not understand.
  it("keeps paths with spaces as single arguments", function()
    local argv = windows().git_status_cmd("C:\\My Projects\\x", "C:\\Temp Dir\\out")
    local dash_c = index_of(argv, "-C")
    assert_eq(argv[dash_c + 1], "C:\\My Projects\\x")
    local redirect = index_of(argv, ">")
    assert_eq(argv[redirect + 1], "C:\\Temp Dir\\out")
    assert_eq(argv[#argv], "2>&1")
  end)

  -- A background `git status` refreshes the index and takes index.lock to do
  -- it, which can make the user's own commit fail on a lock it did not take.
  it("asks git not to take optional locks", function()
    local argv = windows().git_status_cmd("C:\\x", "C:\\out")
    assert_true(index_of(argv, "--no-optional-locks") ~= nil)
  end)

  it("quotes for sh elsewhere, single quotes included", function()
    local argv = platform.detect("x86_64-unknown-linux-gnu").git_status_cmd("/tmp/it's here", "/tmp/out")
    assert_eq(argv[1], "sh")
    assert_eq(argv[2], "-c")
    assert_true(argv[3]:find("--no-optional-locks", 1, true) ~= nil, argv[3])
    assert_true(argv[3]:find([['/tmp/it'\''s here']], 1, true) ~= nil, argv[3])
  end)
end)

describe("platform sysinfo worker", function()
  local script = "C:/dotfiles/wezterm/scripts/sysinfo.ps1"

  local function windows(script_exists)
    stub.config_dir = "C:/dotfiles/wezterm"
    local p = platform.detect("x86_64-pc-windows-msvc",
      function(candidate)
        return candidate == "C:\\Program Files\\PowerShell\\7\\pwsh.exe"
          or (script_exists and candidate == script)
      end,
      function(name) return name == "ProgramFiles" and "C:\\Program Files" or nil end)
    stub.config_dir = nil
    return p
  end

  local function after(list, flag)
    for i, item in ipairs(list) do
      if item == flag then return list[i + 1] end
    end
  end

  it("runs the script from the config directory with the output and parent pid", function()
    local argv = windows(true).sysinfo_worker("C:\\Temp\\wezterm-sysinfo", 4242)
    assert_eq(argv[1], "C:\\Program Files\\PowerShell\\7\\pwsh.exe")
    assert_eq(after(argv, "-File"), script)
    assert_eq(after(argv, "-Out"), "C:\\Temp\\wezterm-sysinfo")
    assert_eq(after(argv, "-Parent"), "4242")
  end)

  it("offers no worker when the script is not there", function()
    assert_nil(windows(false).sysinfo_worker)
  end)

  it("offers no worker off windows", function()
    assert_nil(platform.detect("x86_64-unknown-linux-gnu").sysinfo_worker)
  end)

  -- '{0:N1}' -f formats with the user's culture, and pt-BR writes 23,4: the
  -- parser reads digits and dots, so the decimals were being dropped.
  it("formats the per-process sample culture-independently", function()
    local command = platform.detect("x86_64-pc-windows-msvc").sysinfo_command
    assert_true(command:find("InvariantCulture", 1, true) ~= nil, command)
  end)
end)

describe("platform default shell", function()
  local pwsh = "C:\\Program Files\\PowerShell\\7\\pwsh.exe"
  local integration = "C:\\Users\\a\\.dotfiles\\shell\\wezterm.ps1"

  local function windows(present)
    return platform.detect("x86_64-pc-windows-msvc",
      function(candidate) return candidate == pwsh or (present and candidate == integration) end,
      function(name)
        if name == "ProgramFiles" then return "C:\\Program Files" end
        if name == "USERPROFILE" then return "C:\\Users\\a" end
        return nil
      end)
  end

  -- The shell integration is loaded by WezTerm itself, after the profile (and
  -- whatever prompt it sets up) has run, so nobody has to edit their profile
  -- and the integration only ever runs inside WezTerm.
  it("loads the shell integration after the profile", function()
    local argv = windows(true).default_prog
    assert_eq(argv[1], pwsh)
    assert_eq(table.concat(argv, " ", 2, 4), "-NoLogo -NoExit -Command")
    assert_eq(argv[5], ". 'C:\\Users\\a\\.dotfiles\\shell\\wezterm.ps1'")
  end)

  it("starts a plain shell when the script is not there", function()
    local argv = windows(false).default_prog
    assert_eq(#argv, 2)
    assert_eq(argv[2], "-NoLogo")
  end)
end)
