# PGO step 2 of 3: run the INSTRUMENTED stage-1 engine on the real workload, so the
# profile describes the code paths that actually matter on this machine:
# IQ3_S native + pack, MTP rt, --spec 4, int8 KV, 128K context - the same engine
# arguments as the running service (see bench_ab.ps1, which is what this calls).
#
# RUN THIS FROM A NORMAL PowerShell WINDOW, NOT FROM THE AGENT SESSION: the assistant
# you are talking to is served by this machine's Strata service, and this script stops
# that service for the duration of the run (it restarts it at the end).
#
#   .\pgo_collect.ps1              # 2 cells (~256 + ~1024 new tokens), ~45-60 min
#   .\pgo_collect.ps1 -Cells 1     # one cell only, ~20-25 min
#   .\pgo_collect.ps1 -DryRun      # no launch, service untouched, shows the plan
param(
    [int]$Cells = 2,
    [int]$MaxNew = 256,
    [string]$ProfileDir = '',
    [switch]$DryRun
)
. (Join-Path $PSScriptRoot 'paths.ps1')
if (-not $ProfileDir) { $ProfileDir = $ProfileRoot }

$ErrorActionPreference = 'Continue'
$exe = (Join-Path $Work 'build-hip-pgo1/strata.exe')
$B   = (Join-Path $Work 'bench')

if (-not (Test-Path $exe)) { Write-Error "missing instrumented engine: $exe (run build_hip_pgo1.ps1 first)"; exit 1 }
if (-not (Test-Path (Join-Path (Split-Path $exe -Parent) 'amdhip64_7.dll'))) {
    Write-Error "no ROCm runtime dll next to $exe (build_hip_pgo1.ps1 copies them)"; exit 1
}
if (-not (Test-Path (Join-Path $B 'prompt_medium.tokens'))) { Write-Error "missing $B/prompt_medium.tokens"; exit 1 }

# Cell shapes: one balanced (like the A/B measurement) and one decode-heavy, so PGO
# sees both the prompt kernels' host side and the long speculative decode loop.
$shape = @($MaxNew) + @(($MaxNew * 4), [math]::Max(64, $MaxNew / 2))
$order = 1..$Cells | ForEach-Object { $shape[($_ - 1) % $shape.Count] }

$before = @(Get-ChildItem $ProfileDir -Filter '*.profraw' -ErrorAction SilentlyContinue).Count
Write-Output "profraw before : $before  (in $ProfileDir)"
Write-Output "cells          : $($order -join ', ') new tokens each, engine $exe"

if ($DryRun) {
    Write-Output "DRY RUN: nothing launched, the service stays up."
    & (Join-Path $PSScriptRoot 'bench_ab.ps1') -Exe $exe -Label 'pgo-dry' -MaxNew $order[0] -DryRun
    exit 0
}

Write-Output "This stops the Strata service on 127.0.0.1:8080 (the local model, and the"
Write-Output "assistant session that runs on it) for roughly $($order.Count * 25) minutes,"
Write-Output "then starts it again with the launcher shortcut."
Read-Host 'Press Enter to stop the service and begin'

strata launch --stop 2>&1 | ForEach-Object { Write-Output $_ }
$deadline = (Get-Date).AddSeconds(180)
while ((Get-Date) -lt $deadline) {
    $left = @(Get-Process strata, strata-vision -ErrorAction SilentlyContinue)
    $free = (Get-CimInstance Win32_OperatingSystem).FreePhysicalMemory / 1MB
    if ($left.Count -eq 0 -and $free -gt 30) { break }
    Start-Sleep -Seconds 5
}
Write-Output ("service down: {0} engine processes left, {1:N1} GB RAM free" -f @(Get-Process strata, strata-vision -ErrorAction SilentlyContinue).Count, ((Get-CimInstance Win32_OperatingSystem).FreePhysicalMemory / 1MB))

# Serial cells, never two at once (docs/COMMUNITY_BENCHMARKS.md).
$n = 0
foreach ($mn in $order) {
    $n++
    & (Join-Path $PSScriptRoot 'bench_ab.ps1') -Exe $exe -Label "pgo$n" -MaxNew $mn
    $code = $LASTEXITCODE
    $now = @(Get-ChildItem $ProfileDir -Filter '*.profraw' -ErrorAction SilentlyContinue).Count
    Write-Output "cell pgo$n exit $code, profraw now $now"
    # A cell that crashed before exiting cleanly writes no profile: say so loudly,
    # because a missing profile silently weakens stage 2.
    if ($now -le $before) { Write-Warning "cell pgo$n wrote no .profraw (exit $code) - check bench\cell-pgo$n.log" }
    $before = $now
}

$all = Get-ChildItem $ProfileDir -Filter '*.profraw' -ErrorAction SilentlyContinue
Write-Output ""
Write-Output ("profraw collected: {0} files, {1:N1} MB total" -f $all.Count, (($all | Measure-Object Length -Sum).Sum / 1MB))
Write-Output "Next: .\pgo_merge.ps1   then   .\build_hip_pgo2.ps1"

Write-Output "Restarting the service (the launcher) ..."
Start-Process -FilePath $(Start-LocalServe) -WindowStyle Normal
Write-Output "Started. It needs ~15-20 min to be ready again: strata launch --status"
exit 0
