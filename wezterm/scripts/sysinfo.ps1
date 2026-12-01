# The WezTerm status bar's CPU and memory sampler (see wezterm/modules/bar.lua).
#
# Started once by the config instead of one pwsh per sample: starting pwsh
# costs ~373ms of CPU, and this runs for as long as the terminal does. Every
# Interval seconds it writes three lines to $Out -- CPU percent, used RAM in
# GiB, and the Unix time the sample was taken. The config reads that last line
# to tell a live sampler from a dead one, and starts a new one when it is stale.
#
# Only one runs at a time (see the mutex below), and it exits on its own once
# the wezterm-gui process it was started for is gone.
# The name is checked as well as the pid, so a pid reused by another program
# after WezTerm exits does not keep it alive.

param(
    [Parameter(Mandatory = $true)] [string] $Out,
    [Parameter(Mandatory = $true)] [int] $Parent,
    [int] $Interval = 30
)

$culture = [System.Globalization.CultureInfo]::InvariantCulture

# One sampler per Windows session, whoever started it. The config starts a new
# one whenever the last sample on disk looks stale -- after the machine wakes
# from sleep, when a write was skipped, when the system was too loaded to
# sample in time -- and the old one is usually still alive at that point. Each
# of those used to leave one more pwsh running for as long as WezTerm did; now
# the newcomer sees the mutex held and leaves at once. The OS releases the
# mutex when its holder exits, however it exits, so the next one can take it.
$mutex = [System.Threading.Mutex]::new($false, 'Local\wezterm-sysinfo')
$owned = $false
try {
    $owned = $mutex.WaitOne(0)
} catch [System.Threading.AbandonedMutexException] {
    # The previous holder died without releasing it; the mutex is ours now.
    $owned = $true
}
if (-not $owned) { exit 0 }

function Test-Parent {
    $process = Get-Process -Id $Parent -ErrorAction SilentlyContinue
    return ($null -ne $process) -and ($process.ProcessName -eq 'wezterm-gui')
}

while (Test-Parent) {
    # A failed sample or write is skipped, not fatal: the loop's only exit is
    # the parent going away, and the config notices a sampler that stops
    # producing samples by the stamp.
    try {
        $cpu = (Get-CimInstance Win32_Processor | Measure-Object -Property LoadPercentage -Average).Average
        $os = Get-CimInstance Win32_OperatingSystem
        $used = ($os.TotalVisibleMemorySize - $os.FreePhysicalMemory) / 1048576
        $stamp = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
        $text = ([double]$cpu).ToString('F0', $culture) + "`n" +
            ([double]$used).ToString('F1', $culture) + "`n" +
            $stamp.ToString($culture) + "`n"

        # Written beside the target and moved over it, so a read never lands
        # on a half-written file.
        $tmp = "$Out.tmp"
        [System.IO.File]::WriteAllText($tmp, $text)
        Move-Item -LiteralPath $tmp -Destination $Out -Force
    } catch {
    }
    Start-Sleep -Seconds $Interval
}
