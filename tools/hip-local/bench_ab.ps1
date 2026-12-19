# One cell of the A/B: a single `strata generate` run, production arguments, greedy,
# fixed prompt ids, fixed --max-new, one fresh engine process.  Methodology follows
# docs/COMMUNITY_BENCHMARKS.md / the AMD cells: serial cells, never two at once.
#   .\bench_ab.ps1 -Exe <path>\strata.exe -Label baseline
#   .\bench_ab.ps1 -Exe <shape package>\strata.exe -Label solo -Config <qw4q2.json>   # a q4_lite cell: its own model's args
param(
    [Parameter(Mandatory = $true)][string]$Exe,
    [Parameter(Mandatory = $true)][string]$Label,
    [int]$MaxNew = 256,
    [string]$Config = '',        # the launch profile whose engine args this cell runs with; '' = the running service's (q38 here).  A q4_lite cell passes the preset that model is served on (qw4q2.json or qw4u.json), since 0.2.34 both run the same program
    [switch]$DryRun
)
. (Join-Path $PSScriptRoot 'paths.ps1')

$ErrorActionPreference = 'Continue'
# ROCM_ROOT is set by paths.ps1
$ROCM = $env:ROCM_ROOT
$env:PATH = "$ROCM/bin;$ROCM/lib/llvm/bin;$env:PATH"

$B    = (Join-Path $Work 'bench')

# The engine arguments this cell runs with: the launch profile's "args" (-Config, else the running service's
# $RunCfg).  Named $genArgs, not $args: $args is a PowerShell automatic variable.
$cfg = if ($Config) { $Config } else { $RunCfg }
$srcArgs = @()
if (Test-Path $cfg) {
    try { $srcArgs = @((Get-Content $cfg -Raw | ConvertFrom-Json).args) } catch { Write-Warning "bench_ab: cannot read $cfg ($_)" }
}
$genArgs = @()
$skip = $false
foreach ($a in $srcArgs) {
    if ($skip) { $skip = $false; continue }
    if ($a -eq '--vision') { $skip = $true; continue }   # a one-shot generate never calls the vision subprocess
    if ($a -like '--vision=*') { continue }
    $genArgs += $a
}
$genArgs += @('--greedy', '--stats', '--tokens-file', (Join-Path $B 'prompt_medium.tokens'), '--max-new', "$MaxNew")

$log = Join-Path $B "cell-$Label.log"
$cmdline = $Exe + ' ' + ($genArgs -join ' ')
Write-Output "=== cell $Label : $Exe (max-new $MaxNew) start $(Get-Date -Format s) ==="

if ($DryRun) {
    Write-Output "DRY RUN, nothing launched. $((Get-Item (Join-Path $B 'prompt_medium.tokens')).Length) byte token file, $(@($genArgs).Count) argument tokens."
    Write-Output "  would run: $cmdline"
    foreach ($p in (@($genArgs) + @($Exe)) | Where-Object { $_ -match '^[A-Za-z]:[\\/]' } | Sort-Object -Unique) {
        Write-Output ("  {0}  {1}" -f (Test-Path $p), $p)
    }
    exit 0
}

# Provenance first line inside the log, then the engine's own output.
"cell $Label  $(Get-Date -Format s)  $cmdline" | Out-File -FilePath $log -Encoding utf8
& $Exe @genArgs *>&1 | Tee-Object -FilePath $log -Append
$code = $LASTEXITCODE
Write-Output "=== cell $Label exit $code ==="
# The engine prints, on stdout (--stats):
#   decode    <n> tokens in <ms> ms  ->  <x> tok/s
#   prefill   <n> tokens in <ms> ms  ->  <x> tok/s  (time to first token <ms> ms)
Select-String -Path $log -Pattern '^\s*(decode|prefill)\b|strata generate: prefill|drafts accepted' |
    ForEach-Object { $_.Line.Trim() }
exit $code
