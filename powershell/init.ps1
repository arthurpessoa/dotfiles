# The PowerShell profile. install.ps1 makes $PROFILE a one-line stub that
# dot-sources this file, so the profile travels with the repository like the
# WezTerm and Neovim configs do. Anything that belongs to one machine only goes
# in local.ps1 beside this file, which is gitignored.

if (Get-Command oh-my-posh -ErrorAction SilentlyContinue) {
    oh-my-posh init pwsh | Invoke-Expression
}

$__dotfilesLocal = Join-Path $PSScriptRoot 'local.ps1'
if (Test-Path -LiteralPath $__dotfilesLocal) { . $__dotfilesLocal }
Remove-Variable __dotfilesLocal

# Last, so it wraps whatever prompt the lines above set up. WezTerm also loads
# it by itself (see default_prog in wezterm/modules/platform.lua); it does
# nothing the second time, and nothing outside WezTerm.
. (Join-Path $PSScriptRoot '..\shell\wezterm.ps1')
