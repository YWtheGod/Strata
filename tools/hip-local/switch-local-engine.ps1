# switch-local-engine.ps1 -- make the locally built HIP engine the engine in use, then bring serving back up.
#
#   stop serving -> strata components use <local pkg> -> start serving again -> poll until ready -> verify the engine binary
#   if that fails: roll the pin back to the released package, start serving again, and say so in the log.
#
# Run it detached:  Start-Process pwsh -ArgumentList '-NoProfile','-File',"$PSScriptRoot\switch-local-engine.ps1" -WindowStyle Hidden
# Log: <scratch tree>\switch-local-engine.log -- see paths.ps1 for $Work

#   pwsh -NoProfile -File switch-local-engine.ps1                      # the default local package
#   pwsh -NoProfile -File switch-local-engine.ps1 -LocalPkg 0.1.70.37-windows-x86_64-hip-local
# A local package whose files were changed after `add-build` must have its manifest re-synced first
# (sync_local_engine_manifest.ps1 in this folder), or `components use` refuses it as unsafe.

param(
    [string]$LocalPkg    = '0.1.70-windows-x86_64-hip-local',
    [string]$OfficialPkg = '0.1.70-windows-x86_64-hip-rdna3',
    [string]$Bind        = '0.0.0.0'   # what this machine's launcher shortcut binds
)
. (Join-Path $PSScriptRoot 'paths.ps1')

$ErrorActionPreference = 'Continue'

$Ctrl        = $ControlDir
$Py          = $ControlPy
$Server      = $ServerPy
$Cfg         = $RunCfg
$Port        = 8080
try { $Port = [int](Get-Content $Cfg -Raw | ConvertFrom-Json).port } catch { }
$Stamp       = Get-Date -Format 'yyyyMMdd-HHmmss'
$Log         = Join-Path $Work 'switch-local-engine.log'
$ServeOut    = Join-Path $Work "serve-restart-$Stamp.out.log"
$ServeErr    = Join-Path $Work "serve-restart-$Stamp.err.log"
$CfgLeaf     = Split-Path -Leaf $Cfg

$script:Strata = $null
function StrataCmd {
    if (-not $script:Strata) {
        $found = Get-Command strata -ErrorAction SilentlyContinue
        if ($found) { $script:Strata = $found.Source }
    }
    return $script:Strata
}

function Say([string]$m) {
    $line = "{0}  {1}" -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $m
    Add-Content -Path $Log -Value $line
    Write-Output $line
}

function Serving {
    $cmd = StrataCmd
    if (-not $cmd) { return @() }
    try {
        $json = & $cmd launch --status --output json 2>$null | Out-String
        $parsed = $json | ConvertFrom-Json
        if ($parsed.running) { @($parsed.running) } else { @() }
    } catch { @() }
}

function StopServe([string]$why) {
    Say "stop serving ($why)"
    $cmd = StrataCmd
    if ($cmd) {
        $out = & $cmd launch --stop --output json 2>&1 | Out-String
        Say "  launch --stop said: $($out.Trim())"
    }
    for ($i = 0; $i -lt 40; $i++) {
        if ((Serving).Count -eq 0) { Say "  nothing serving after $(3 * $i)s"; return $true }
        Start-Sleep -Seconds 3
    }
    Say "  still serving: ending the server process by its command line"
    Get-CimInstance Win32_Process -Filter "Name='python.exe'" | Where-Object { $_.CommandLine -like "*$CfgLeaf*" } | ForEach-Object {
        Say "  stop-processed pid $($_.ProcessId)"
        Stop-Process -Id $_.ProcessId -Force -ErrorAction SilentlyContinue
    }
    for ($i = 0; $i -lt 20; $i++) {
        if ((Serving).Count -eq 0) { Say "  nothing serving"; return $true }
        Start-Sleep -Seconds 3
    }
    Get-CimInstance Win32_Process -Filter "Name='strata.exe'" | ForEach-Object {
        Say "  ending engine pid $($_.ProcessId)"
        Stop-Process -Id $_.ProcessId -Force -ErrorAction SilentlyContinue
    }
    Start-Sleep -Seconds 5
    $left = (Serving).Count
    Say "  serving afterwards: $left"
    return $left -eq 0
}

function UseEngine([string]$folder) {
    $cmd = StrataCmd
    if (-not $cmd) { Say "use $folder refused: no strata command"; return $false }
    $out = & $cmd components use $folder --family qwen --output json 2>&1 | Out-String
    Say "components use $folder --family qwen => $($out.Trim())"
    try { [bool]($out | ConvertFrom-Json).ok } catch { $false }
}

function ActiveFolder {
    $cmd = StrataCmd
    if (-not $cmd) { return '(unknown)' }
    try {
        $j = & $cmd components engines --output json 2>$null | Out-String | ConvertFrom-Json
        $act = $j.families[0].engines | Where-Object { $_.active } | Select-Object -First 1
        if ($act) { "$($act.folder) pinned=$($act.pinned)" } else { '(none)' }
    } catch { '(unknown)' }
}

function StartServe {
    Say "start serving: $Py $Server --engine strata --config $Cfg --host $Bind --port $Port"
    $p = Start-Process -FilePath $Py -ArgumentList @($Server, '--engine', 'strata', '--config', $Cfg, '--host', $Bind, '--port', "$Port") `
        -WorkingDirectory $Ctrl -WindowStyle Hidden -PassThru `
        -RedirectStandardOutput $ServeOut -RedirectStandardError $ServeErr
    Say "  server pid $($p.Id); console log $ServeOut / $ServeErr"
    return $p
}

function EngineBinary {
    $p = Get-CimInstance Win32_Process -Filter "Name='strata.exe'" | Select-Object -First 1
    if ($p) { "$($p.ExecutablePath) (pid $($p.ProcessId))" } else { '(no strata.exe process yet)' }
}

# Waits for the profile to report ready. A model load here takes ~17 minutes (engine_ready_s 1008), so 45 minutes is the ceiling.
function WaitReady([int]$ceilingSeconds, $serverProcess) {
    $start = Get-Date
    for ($elapsed = 0; $elapsed -lt $ceilingSeconds; $elapsed += 20) {
        Start-Sleep -Seconds 20
        $rows = Serving
        if ($rows | Where-Object { $_.state -eq 'ready' }) {
            Say "  ready after $([int](((Get-Date) - $start).TotalSeconds))s"
            return $true
        }
        if ($serverProcess -and -not (Get-Process -Id $serverProcess.Id -ErrorAction SilentlyContinue)) {
            Say "  the server process $($serverProcess.Id) exited after $elapsed s -- see $ServeErr"
            return $false
        }
        if (($elapsed % 120) -eq 0) {
            $state = if ($rows) { ($rows | ForEach-Object { "$($_.profile):$($_.state)" }) -join ',' } else { 'nothing serving' }
            Say "  still waiting at ${elapsed}s: $state; engine = $(EngineBinary)"
        }
    }
    Say "  not ready within $ceilingSeconds s"
    return $false
}

Say "================ switch to the local engine ($LocalPkg)"
Say "grace period: serving keeps running for 120 s before the stop, so the person driving this can finish what they are reading."
Start-Sleep -Seconds 120
Say "grace over: stopping now."
Say "engine in use before: $(ActiveFolder)"
if (-not (StopServe 'the switch needs nothing serving')) {
    Say "FAILED to stop serving: the engine was not switched, nothing else was changed."
    return
}
if (-not (UseEngine $LocalPkg)) {
    Say "the switch to $LocalPkg failed: starting serving again with the engine that was in use."
    UseEngine $OfficialPkg | Out-Null
    $srv = StartServe
    WaitReady 2700 $srv | Out-Null
    Say "back on: $(ActiveFolder)"
    return
}
Say "engine in use now: $(ActiveFolder)"
$srv = StartServe
$ok = WaitReady 2700 $srv
Say "engine binary serving: $(EngineBinary)"
if (Test-Path $EngineLog) {
    $tail = (Get-Content $EngineLog -Tail 6 -ErrorAction SilentlyContinue) -join ' | '
    Say "engine log tail: $tail"
}
if ($ok) {
    Say "DONE: serving on the local engine (verify: strata launch --status)."
    return
}

Say "the local engine did not come up: rolling back to $OfficialPkg"
StopServe 'rolling back' | Out-Null
if (-not (UseEngine $OfficialPkg)) {
    Say "ROLLBACK ALSO FAILED: nothing is serving and the pin may be wrong. Fix by hand: `strata components use $OfficialPkg --family qwen` then the launcher shortcut (Start-LocalServe from paths.ps1)"
    return
}
$back = StartServe
$again = WaitReady 2700 $back
Say "rolled back, serving again: $(ActiveFolder); ready=$again; engine = $(EngineBinary)"
Say "the local package is still installed; its failure log is $ServeErr and $EngineLog"
