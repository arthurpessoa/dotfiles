local wezterm = require("wezterm")

local M = {}

local function env(name, fallback)
  return os.getenv(name) or fallback
end

-- One sample of the machine's load: line 1 is CPU percent, line 2 is used RAM
-- in GiB. bar.lua runs it through a background process and reads the result
-- from a file, so its latency never reaches the status callback.
--
-- Only Windows has one. tabline.wez ships cpu and ram components, but they call
-- `wmic`, which Windows 11 no longer installs, and they call it synchronously
-- on the status callback. Linux and macOS are left without a command on
-- purpose: an unverified one would print a wrong number instead of nothing.
-- The script block matters: PowerShell attaches a redirection to the last
-- statement only, so without it the caller's `> file` would capture the memory
-- line and drop the CPU one. The numbers are formatted with the invariant
-- culture: '{0:N1}' -f used the user's, and pt-BR writes 23,4, whose decimals
-- the parser -- digits and dots -- silently dropped.
local WINDOWS_SYSINFO = table.concat({
  "&{",
  "$p = Get-CimInstance Win32_Processor | Measure-Object -Property LoadPercentage -Average;",
  "$o = Get-CimInstance Win32_OperatingSystem;",
  "$c = [cultureinfo]::InvariantCulture;",
  "([double]$p.Average).ToString('F0', $c);",
  "(($o.TotalVisibleMemorySize - $o.FreePhysicalMemory) / 1048576).ToString('F1', $c)",
  "}",
}, " ")

-- `program` is the absolute path find_pwsh settled on; the bare name is only
-- the fallback for a caller that has none.
function M.shell_cmd(os_name, command, program)
  if os_name == "windows" then
    return { program or "pwsh", "-NoProfile", "-NonInteractive", "-Command", command }
  end
  return { "sh", "-c", command }
end

local function file_exists(path)
  local handle = io.open(path, "rb")
  if not handle then return false end
  handle:close()
  return true
end

-- The first of `candidates` that exists, then `<name>.exe` in each PATH
-- directory, then the bare name. Installer locations come before PATH because
-- they do not depend on it at all.
local function find_program(name, candidates, exists, getenv)
  for dir in (getenv("PATH") or ""):gmatch("[^;]+") do
    table.insert(candidates, (dir:gsub("[\\/]+$", "")) .. "\\" .. name .. ".exe")
  end
  for _, path in ipairs(candidates) do
    if exists(path) then return path end
  end
  return name
end

-- PowerShell 7, by absolute path. A bare "pwsh" is resolved against the PATH
-- wezterm-gui inherited, and that is whatever Explorer had when the shortcut
-- was clicked: on this machine it does not include PowerShell 7, and every
-- background_child_process call failed with "program not found" -- 18,879
-- times in one five-day log, with the git and load segments never drawn. The
-- interactive shell had the same fault, which is what local.lua's absolute
-- default_prog was papering over.
--
-- PATH is still walked after the installer locations, since it is what a
-- non-standard install relies on. Windows PowerShell 5.1 is deliberately not a
-- fallback: its `>` writes UTF-16, which the sample parsers would read as noise.
function M.find_pwsh(exists, getenv)
  exists = exists or file_exists
  getenv = getenv or os.getenv

  local candidates = {}
  local program_files = getenv("ProgramFiles")
  if program_files then
    table.insert(candidates, program_files .. "\\PowerShell\\7\\pwsh.exe")
    table.insert(candidates, program_files .. "\\PowerShell\\7-preview\\pwsh.exe")
  end
  local home = getenv("USERPROFILE")
  if home then
    table.insert(candidates, home .. "\\scoop\\apps\\pwsh\\current\\pwsh.exe")
  end
  return find_program("pwsh", candidates, exists, getenv)
end

-- git, by absolute path, for the same reason as pwsh: the PATH wezterm-gui
-- inherited cannot be trusted to have it.
function M.find_git(exists, getenv)
  exists = exists or file_exists
  getenv = getenv or os.getenv

  local candidates = {}
  local program_files = getenv("ProgramFiles")
  if program_files then
    table.insert(candidates, program_files .. "\\Git\\cmd\\git.exe")
  end
  local local_app_data = getenv("LOCALAPPDATA")
  if local_app_data then
    table.insert(candidates, local_app_data .. "\\Programs\\Git\\cmd\\git.exe")
  end
  local home = getenv("USERPROFILE")
  if home then
    table.insert(candidates, home .. "\\scoop\\apps\\git\\current\\cmd\\git.exe")
  end
  return find_program("git", candidates, exists, getenv)
end

-- The git poll's command line, as an argv. On Windows it goes through cmd.exe
-- rather than pwsh: the poll is the one sample that runs every few seconds,
-- and pwsh took 373ms of CPU just to start, against a few milliseconds for
-- cmd. Two things about cmd shape the argv:
--
--   * Every token is its own argument. The spawner then quotes a path with
--     spaces plainly; one string holding the whole line would have its inner
--     quotes escaped as \", which cmd does not understand.
--   * The line starts with `call`. cmd /c strips the first and the last quote
--     of a line that begins with one, which would tear a quoted git path
--     apart; `call` runs the same program without the line starting there.
--
-- cmd still expands %NAME% inside quotes, so a directory whose name holds a
-- matching pair of percent signs would be mangled; no repository here does.
--
-- --no-optional-locks keeps the background status from refreshing the index,
-- which takes index.lock and can make the user's own commit fail on a lock it
-- did not take.
local function sh_quote(text)
  return "'" .. text:gsub("'", "'\\''") .. "'"
end

function M.git_status_cmd(os_name, dir, out_path, programs)
  if os_name == "windows" then
    return {
      programs.cmd, "/d", "/c", "call", programs.git,
      "--no-optional-locks", "-C", dir, "status", "--porcelain=v2", "--branch",
      ">", out_path, "2>&1",
    }
  end
  return { "sh", "-c", string.format("git --no-optional-locks -C %s status --porcelain=v2 --branch > %s 2>&1",
    sh_quote(dir), sh_quote(out_path)) }
end

-- `exists` and `getenv` are only ever passed by the specs; the real config
-- probes the disk and its own environment.
function M.detect(triple, exists, getenv)
  local home = env("HOME", env("USERPROFILE", "."))

  if triple:find("windows", 1, true) then
    local pwsh = M.find_pwsh(exists, getenv)
    -- The long-lived load sampler bar.lua prefers over one pwsh per sample.
    -- Offered only when its script is actually in the config directory.
    local script = wezterm.config_dir and (wezterm.config_dir .. "/scripts/sysinfo.ps1")
    local has_script = script ~= nil and (exists or file_exists)(script)
    -- The shell integration (shell/wezterm.ps1) is dot-sourced by the shell
    -- WezTerm starts, after the profile has run -- so after oh-my-posh or
    -- starship have set their prompt, which the integration wraps -- rather
    -- than from the profile itself. Nobody has to edit their profile, and the
    -- integration only ever runs inside WezTerm. The repository is found where
    -- install.ps1 puts it, as in wezterm.lua.
    local user_home = (getenv or os.getenv)("USERPROFILE")
    local integration = user_home and (user_home .. "\\.dotfiles\\shell\\wezterm.ps1")
    local default_prog = { pwsh, "-NoLogo" }
    if integration and (exists or file_exists)(integration) then
      default_prog = { pwsh, "-NoLogo", "-NoExit", "-Command",
        ". '" .. integration:gsub("'", "''") .. "'" }
    end
    local programs = {
      git = M.find_git(exists, getenv),
      cmd = (getenv or os.getenv)("ComSpec") or (env("SystemRoot", "C:\\Windows") .. "\\System32\\cmd.exe"),
    }
    return {
      os = "windows",
      default_prog = default_prog,
      mod_primary = "CTRL|SHIFT",
      temp_dir = env("TEMP", home),
      nvim_config_dir = env("LOCALAPPDATA", home) .. "\\nvim",
      shell_cmd = function(command) return M.shell_cmd("windows", command, pwsh) end,
      git_status_cmd = function(dir, out_path) return M.git_status_cmd("windows", dir, out_path, programs) end,
      -- No backdrop on Windows. win32_system_backdrop = "Acrylic" hands the
      -- window to DWM, which then blurs everything behind it on every frame --
      -- and the effect only shows through a transparent window background, so
      -- it was being paid for in full and then hidden behind an opacity of
      -- 0.97. Opaque is both the faster answer and the one that looks like what
      -- was actually on screen. macOS keeps its blur below: that path is a much
      -- cheaper compositor primitive and is not what this machine runs.
      backdrop = nil,
      sysinfo_command = WINDOWS_SYSINFO,
      sysinfo_worker = has_script and function(out_path, parent_pid, interval)
        return {
          pwsh, "-NoProfile", "-NonInteractive", "-ExecutionPolicy", "Bypass",
          "-File", script, "-Out", out_path, "-Parent", tostring(parent_pid),
          "-Interval", tostring(interval or 30),
        }
      end or nil,
    }
  end

  local os_name = triple:find("darwin", 1, true) and "macos" or "linux"
  return {
    os = os_name,
    default_prog = { env("SHELL", "/bin/sh"), "-l" },
    mod_primary = os_name == "macos" and "CMD" or "CTRL|SHIFT",
    temp_dir = env("TMPDIR", "/tmp"),
    nvim_config_dir = home .. "/.config/nvim",
    shell_cmd = function(command) return M.shell_cmd(os_name, command) end,
    git_status_cmd = function(dir, out_path) return M.git_status_cmd(os_name, dir, out_path) end,
    backdrop = os_name == "macos" and { key = "macos_window_background_blur", value = 30 } or nil,
    sysinfo_command = nil,
  }
end

local cached
function M.current()
  cached = cached or M.detect(wezterm.target_triple)
  return cached
end

return M
