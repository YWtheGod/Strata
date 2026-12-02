# Full A/B across the three engine arms built from the same sources (engine 0.1.70,
# --offload-arch=gfx1101, so every GPU kernel is identical; only host codegen differs):
#   baseline  build-hip         -O3 -DNDEBUG                                  (what serves today)
#   perf      build-hip-perf    + -march=native -funroll-loops -fno-math-errno, NO link LTO
#   perf2     build-hip-perf2   same + -flto=thin on the LINK line (ThinLTO really runs there)
#
# RUN THIS FROM A NORMAL PowerShell WINDOW, NOT FROM THE AGENT SESSION:
# the agent you are talking to is served by this machine's Strata service, so this
# script stops that service (and with it the assistant) for the length of the run.
# It restarts the service at the end.  Expect ~15-20 min per cell (engine load is the
# bulk of it).
#
#   .\run_ab.ps1            # baseline, perf2          ~40 min
#   .\run_ab.ps1 -Pairs     # baseline, perf2, perf2, baseline  ~80 min
#   .\run_ab.ps1 -Full      # baseline, perf, perf2    ~60 min
#   .\run_ab.ps1 -Full -Pairs                          ~120 min
param([switch]$Pairs, [switch]$Full, [switch]$DryRun, [int]$MaxNew = 256)
. (Join-Path $PSScriptRoot 'paths.ps1')

$ErrorActionPreference = 'Continue'
$B    = (Join-Path $Work 'bench')
$ARMS = [ordered]@{
    baseline = (Join-Path $Work 'build-hip/strata.exe')
    perf     = (Join-Path $Work 'build-hip-perf/strata.exe')
    perf2    = (Join-Path $Work 'build-hip-perf2/strata.exe')
}
$chain = if ($Full) { @('baseline','perf','perf2') } else { @('baseline','perf2') }
$rev   = @($chain); [array]::Reverse($rev)
$order = if ($Pairs) { @($chain) + @($rev) } else { @($chain) }

$out = Join-Path $B $(if ($DryRun) { 'ab-results-dry.txt' } else { 'ab-results.txt' })
if (-not (Test-Path (Join-Path $B 'prompt_medium.tokens'))) { Write-Error "missing $B/prompt_medium.tokens"; exit 1 }
foreach ($a in $chain) { if (-not (Test-Path $ARMS[$a])) { Write-Error "missing engine: $($ARMS[$a])"; exit 1 } }
# An arm only runs if its directory carries the ROCm runtime DLLs (bench_ab.ps1 puts the
# exe directory first on PATH, so a missing dll there falls back to nothing).
foreach ($a in $chain) {
    $dir = Split-Path $ARMS[$a] -Parent
    if (-not (Test-Path (Join-Path $dir 'amdhip64_7.dll'))) { Write-Error "arm $a has no amdhip64_7.dll next to its exe: $dir"; exit 1 }
}

if ($DryRun) {
    Write-Output "Dry run: the service stays up, nothing is launched. $($order.Count) cells would run: $($order -join ', ')"
} else {
    Write-Output "This stops the Strata service on 127.0.0.1:8080 (the local model, and the"
    Write-Output "assistant session that runs on it) for the duration of the run, then starts"
    Write-Output "it again with the launcher shortcut.  $($order.Count) cells, in order: $($order -join ', ')"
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
}

# Provenance, so the file says which binaries were actually measured.
"arms measured $(Get-Date -Format s), max-new $MaxNew, prompt_medium.tokens 2593 ids, greedy + --stats" |
    Out-File -FilePath $out -Encoding utf8
foreach ($a in $chain) {
    $i = Get-Item $ARMS[$a]
    ("  {0,-9} {1}  {2:N0} bytes  built {3}" -f $a, $i.FullName, $i.Length, $i.LastWriteTime) | Out-File -Append -FilePath $out -Encoding utf8
}

$rows = @()
$i = 0
foreach ($label in $order) {
    $i++
    $cell = if ($Pairs) { "$label#$i" } else { $label }
    $log = Join-Path $B "cell-$cell.log"
    & (Join-Path $PSScriptRoot 'bench_ab.ps1') -Exe $ARMS[$label] -Label $cell -MaxNew $MaxNew -DryRun:$DryRun
    $txt = if (Test-Path $log) { Get-Content $log } else { @() }
    $dec = $txt | Select-String -Pattern '^\s*decode\b.*->\s*([0-9.]+) tok/s' | Select-Object -Last 1
    $pre = $txt | Select-String -Pattern '^\s*prefill\b.*->\s*([0-9.]+) tok/s' | Select-Object -Last 1
    $acc = $txt | Select-String -Pattern 'drafts accepted ([0-9]+ of [0-9]+)' | Select-Object -Last 1
    $rows += [pscustomobject]@{
        Cell      = $cell
        Exit      = if ($DryRun) { 'no launch' } else { $LASTEXITCODE }
        Decode    = if ($dec) { [double]$dec.Matches[0].Groups[1].Value } else { $null }
        Prefill   = if ($pre) { [double]$pre.Matches[0].Groups[1].Value } else { $null }
        Drafts    = if ($acc) { $acc.Matches[0].Groups[1].Value } else { '?' }
    }
}

$rows | Format-Table -AutoSize | Out-String -Width 120 | Tee-Object -Append -FilePath $out
$base = @($rows | Where-Object Cell -like 'baseline*' | ForEach-Object { $_.Decode })
foreach ($a in $chain) {
    $d = @($rows | Where-Object Cell -like "$a*" | ForEach-Object { $_.Decode } | Where-Object { $_ })
    $p = @($rows | Where-Object Cell -like "$a*" | ForEach-Object { $_.Prefill } | Where-Object { $_ })
    $bmax = @($base | Where-Object { $_ } | Measure-Object -Maximum).Maximum
    $dmax = @($d | Measure-Object -Maximum).Maximum
    ("{0,-9} decode max {1} min {2} | prefill max {3} | vs baseline decode {4}" -f `
        $a, $dmax, (@($d | Measure-Object -Minimum).Minimum), (@($p | Measure-Object -Maximum).Maximum),
        $(if ($bmax -and $dmax) { '{0:P1}' -f (($dmax / $bmax) - 1) } else { 'n/a' })) | Tee-Object -Append -FilePath $out
}
"greedy drafts accepted per cell (identical counts = every arm took the same decode trajectory): " +
    (($rows | ForEach-Object { "$($_.Cell):$($_.Drafts)" }) -join '  ') | Tee-Object -Append -FilePath $out
"per-cell logs: cell-*.log in $B" | Tee-Object -Append -FilePath $out

if ($DryRun) {
    Write-Output "Dry run finished: service was never touched, results went to ab-results-dry.txt."
    exit 0
}
Write-Output "Restarting the service (the launcher) ..."
Start-Process -FilePath $(Start-LocalServe) -WindowStyle Normal
Write-Output "Started. It needs ~15-20 min to be ready again: strata launch --status"
