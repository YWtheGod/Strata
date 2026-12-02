# PGO step 3a: merge the .profraw files of the instrumented run into one
# .profdata that stage 2 reads.  Same llvm-profdata as the compiler (pip ROCm SDK).
#   .\pgo_merge.ps1
#   .\pgo_merge.ps1 -Top 25        # also print the hottest functions
param(
    [string]$ProfileDir = '',
    [string]$Out = '',
    [int]$Top = 0
)
. (Join-Path $PSScriptRoot 'paths.ps1')
if (-not $ProfileDir) { $ProfileDir = $ProfileRoot }

$ErrorActionPreference = 'Continue'
# ROCM_ROOT is set by paths.ps1
$ROCM = $env:ROCM_ROOT
$tool = Join-Path $ROCM 'lib/llvm/bin/llvm-profdata.exe'
if (-not (Test-Path $tool)) { Write-Error "missing $tool"; exit 1 }

$raw = @(Get-ChildItem $ProfileDir -Filter '*.profraw' -ErrorAction SilentlyContinue | Sort-Object LastWriteTime)
if ($raw.Count -eq 0) { Write-Error "no .profraw in $ProfileDir - run pgo_collect.ps1 first"; exit 1 }
if (-not $Out) { $Out = Join-Path $ProfileDir 'combined.profdata' }

Write-Output ("merging {0} profraw files ({1:N1} MB) -> {2}" -f $raw.Count, (($raw | Measure-Object Length -Sum).Sum / 1MB), $Out)
# Quote -output=: a bare `-output=$Out` token is split by PowerShell and llvm-profdata
# then exits 0 without writing anything (verified on this machine).
$paths = @($raw | ForEach-Object { $_.FullName })
& $tool merge -sparse "-output=$Out" @paths
if ($LASTEXITCODE -ne 0) { Write-Error "llvm-profdata merge failed"; exit $LASTEXITCODE }
if (-not (Test-Path $Out)) { Write-Error "merge reported success but wrote no file: $Out"; exit 1 }
Get-Item $Out | ForEach-Object { "  {0}  {1:N0} bytes  {2}" -f $_.Name, $_.Length, $_.LastWriteTime }

if ($Top -gt 0) {
    Write-Output "hottest functions in the profile (top $Top):"
    & $tool show "--topn=$Top" $Out 2>&1 | Select-Object -First ($Top + 2) | ForEach-Object { "  $_" }
}
Write-Output "Next: .\build_hip_pgo2.ps1"
exit 0
