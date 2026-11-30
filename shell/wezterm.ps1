# Tells WezTerm which directory this PowerShell session is in, so a new pane or
# tab opens there (see wezterm/modules/keys.lua). PowerShell's location is not
# the process's working directory -- Set-Location does not change it -- so
# without this WezTerm only ever sees the directory pwsh was started in.
#
# WezTerm loads it by itself (see default_prog in wezterm/modules/platform.lua),
# dot-sourced after the profile, so after oh-my-posh or starship have set the
# prompt this wraps. Nothing needs to go in $PROFILE.
#
# The directory goes out as an OSC 7 sequence in front of the prompt. Only the
# three characters a URL path cannot carry as-is are escaped: % (it would read
# as an escape), # and ? (they would end the path). WezTerm's URL parser
# encodes spaces and non-ASCII on its own.

if ($env:TERM_PROGRAM -ne 'WezTerm') { return }
if ($global:__WezTermOsc7Installed) { return }
$global:__WezTermOsc7Installed = $true

$global:__WezTermInnerPrompt = $function:prompt

function global:prompt {
    $text = & $global:__WezTermInnerPrompt
    $location = $ExecutionContext.SessionState.Path.CurrentLocation
    if ($location.Provider.Name -ne 'FileSystem') { return $text }

    $path = $location.ProviderPath -replace '\\', '/'
    $path = $path -replace '%', '%25' -replace '#', '%23' -replace '\?', '%3F'

    # A share path (\\wsl.localhost\Ubuntu\...) already starts with its host;
    # a drive path gets this machine's name in front of it.
    if ($path.StartsWith('//')) {
        $url = "file:$path"
    } else {
        $url = "file://$env:COMPUTERNAME/$path"
    }

    $esc = [char]27
    return "$esc]7;$url$esc\" + $text
}
