<#
add_local_engine_data.ps1 - the GEMM data a HIP engine package needs and `add-build` does not copy.

`strata components add-build` copies strata.exe, the top-level *.dll and BUILD.json and nothing
else (terminal/strata_control/local_engine.py::_files skips subfolders). A HIP engine also needs
the rocBLAS / hipBLASLt Tensile libraries and the rocm/bin tree, and rocBLAS looks for them next
to the exe. Without them the engine dies during GPU init, ~50 s in, and writes nothing useful:
    rocBLAS error: Cannot read <pkg>/rocblas/library/TensileLibrary.dat: No such file or directory
That is why 0.1.70-windows-x86_64-hip-local, which works, has four folders add-build never made:
rocblas, hipblaslt, rocm, tuning - copied in afterwards from the installed HIP package.
This script does that copy, and checks the arch folders afterwards.

  pwsh -NoProfile -File add_local_engine_data.ps1 -Pkg 0.1.70.37-windows-x86_64-hip-local
  pwsh ... -DataFrom <package folder name or path>    reference to copy from
                                                     (default: newest installed official hip package)
  pwsh ... -DryRun                                    say what would be copied, copy nothing

exit 0 the package has everything; 1 the reference or a needed folder is missing; 2 no such package.
#>
param(
    [Parameter(Mandatory = $true)][string]$Pkg,
    [string]$DataFrom = '',
    [string]$EngineLib = (Join-Path $env:LOCALAPPDATA 'Strata\components\engine'),
    [switch]$DryRun
)
. (Join-Path $PSScriptRoot 'paths.ps1')

$ErrorActionPreference = 'Stop'

$dst = if (Test-Path $Pkg) { (Resolve-Path $Pkg).Path } else { Join-Path $EngineLib $Pkg }
if (-not (Test-Path $dst)) { Write-Output "no such engine package: $dst"; exit 2 }

# the reference: an installed HIP package that was shipped complete (not one we added ourselves)
$ref = $null
if ($DataFrom) {
    $ref = if (Test-Path $DataFrom) { (Resolve-Path $DataFrom).Path } else { Join-Path $EngineLib $DataFrom }
    if (-not (Test-Path $ref)) { Write-Output "-DataFrom points at nothing: $ref"; exit 1 }
} else {
    # Only a package that carries the GEMM folders can be a reference: not every installed HIP
    # package does (0.1.70f-windows-x86_64-hip-rdna3 has a rocm/ with 25 files and no rocblas at all).
    # Then prefer the NEWEST package, official ones first: Tensile data has to suit the rocBLAS that
    # reads it, and a self-built package got its data from somewhere else. Sorting by file count
    # instead picks the oldest (they all carry ~1035 files) - 0.1.55 data with a ROCm 10.2 rocBLAS
    # is a mismatch waiting to bite.
    $cand = @(Get-ChildItem $EngineLib -Directory | Where-Object { $_.Name -like '*-hip-*' } |
              Where-Object { Test-Path (Join-Path $_.FullName 'rocm\bin\rocblas\library') })
    if (-not $cand) { Write-Output "no installed hip package in $EngineLib carries rocm/bin/rocblas/library - pass -DataFrom"; exit 1 }
    $cand = @($cand | Sort-Object -Property @{ Expression = { $_.Name -notlike '*-local' }; Descending = $true },
                                          @{ Expression = { $v = [regex]::Match($_.Name, '^(\d+(?:\.\d+)*)').Groups[1].Value
                                                            [version]$v }; Descending = $true })
    $ref = $cand[0].FullName
    Write-Output ("candidates    : {0}" -f (($cand | ForEach-Object { $_.Name }) -join ', '))
    Write-Output "              (newest official first: the data has to suit the rocBLAS that reads it)"
}
Write-Output "package    : $dst"
Write-Output "reference  : $ref"

# what to copy: <source under the reference> = <destination under the package>
$plan = [ordered]@{
    'rocm'                              = 'rocm'
    'rocm\bin\rocblas\library'          = 'rocblas\library'
    'rocm\bin\hipblaslt\library'        = 'hipblaslt\library'
    'tuning'                            = 'tuning'
    'licenses'                          = 'licenses'
}
function Stat([string]$path) {
    $f = @(Get-ChildItem $path -Recurse -File -ErrorAction SilentlyContinue)
    return @{ n = $f.Count; mb = (($f | Measure-Object Length -Sum).Sum / 1MB) }
}

$copied = 0; $skipped = 0; $missing = 0
foreach ($k in $plan.Keys) {
    $s = Join-Path $ref $k
    $d = Join-Path $dst $plan[$k]
    if (-not (Test-Path $s)) {
        # licenses and tuning are nice to have, the GEMM folders are not
        if ($k -in 'licenses', 'tuning') { Write-Output ("  skip  {0,-28} (the reference has none)" -f $k); $skipped++; continue }
        Write-Output ("  MISS  {0,-28} the reference has no $k - pick another -DataFrom" -f $k); $missing++; continue
    }
    $ss = Stat $s
    if (Test-Path $d) {
        $ds = Stat $d
        if ($ds.n -eq $ss.n) { Write-Output ("  keep  {0,-28} already there ({1} files, {2:N1} MB)" -f $plan[$k], $ds.n, $ds.mb); $skipped++; continue }
        Write-Output ("  redo  {0,-28} there with {1} files, reference has {2} - recopying" -f $plan[$k], $ds.n, $ss.n)
    }
    Write-Output ("  copy  {0,-28} {1} files, {2:N1} MB" -f $plan[$k], $ss.n, $ss.mb)
    if (-not $DryRun) {
        New-Item -ItemType Directory -Force -Path (Split-Path $d) | Out-Null
        if (Test-Path $d) { Remove-Item $d -Recurse -Force }
        Copy-Item $s $d -Recurse -Force
    }
    $copied++
}

if ($DryRun) { Write-Output "dry run: nothing was copied ($copied folder(s) would be written)"; exit 0 }

# ---- check the result the way the engine will ----
$arch = @()
$manPath = Join-Path $dst 'engine-component.json'
if (Test-Path $manPath) { try { $arch = @((Get-Content $manPath -Raw | ConvertFrom-Json).archs) } catch { } }
Write-Output "engine archs in the manifest: $(if ($arch) { $arch -join ', ' } else { '(unreadable)' })"
$bad = 0
foreach ($lib in 'rocblas\library', 'hipblaslt\library') {
    $p = Join-Path $dst $lib
    if (-not (Test-Path $p)) { Write-Output "  FAIL    $lib is still missing"; $bad++; continue }
    $st = Stat $p
    $archDirs = @(Get-ChildItem $p -Directory | ForEach-Object { $_.Name })
    Write-Output ("  ok      {0,-28} {1} files, {2:N1} MB; arch folders: {3}" -f $lib, $st.n, $st.mb, ($archDirs -join ' '))
    foreach ($a in $arch) {
        if ($archDirs -notcontains $a) { Write-Output "  WARN    no kernel folder for $a in $lib - the engine will fail on this card" }
    }
}
$base = Join-Path $dst 'rocblas\library\TensileLibrary.dat'
Write-Output "  rocBLAS looks for this first: $base -> $(if (Test-Path $base) { 'present' } else { 'ABSENT (rocBLAS will look elsewhere; the arch folders above are what it loads)' })"
# The DLL here and the data copied from the reference come from different builds, so check instead of
# assuming they suit each other.
function DllVer([string]$dir) {
    foreach ($rel in 'rocblas.dll', 'rocm\bin\rocblas.dll') {
        $p = Join-Path $dir $rel
        if (Test-Path $p) { $vi = (Get-Item $p).VersionInfo; return $(if ($vi.FileVersion) { $vi.FileVersion } else { '?' }) }
    }
    return '(no rocblas.dll)'
}
$mine = DllVer $dst; $theirs = DllVer $ref
Write-Output "  version check : this package reads with rocBLAS $mine ; the data came from rocBLAS $theirs"
if ($mine -ne $theirs) {
    Write-Output "  WARN        different rocBLAS builds. It normally still runs (the arch folders cover the card), but"
    Write-Output "              if a GEMM call fails, take the data from the package whose rocblas.dll matches, or from the SDK"
    Write-Output "              this build was compiled against: <rocmenv>\Lib\site-packages\_rocm_sdk_devel\bin\rocblas\library"
}
$tot = Stat $dst
Write-Output ("package now : {0} files, {1:N1} MB" -f $tot.n, $tot.mb)
if ($bad) { Write-Output "RESULT: still incomplete"; exit 1 }

# 2026-12-02, RX 7800 XT (gfx1101): GEMM DLLs beside strata.exe AND in rocm\bin crash every prefill of a few
# hundred tokens or more - "rocBLAS error from hip error code: 'hipErrorInvalidDeviceFunction':98", then
# "prefill gemm: cublasGemmEx: cuBLAS status 6" and the engine exits. Byte-identical copies are enough, so it is
# the duplication, not the build. rocm\bin has all six, so the top-level ones are never needed.
$stray = @('rocblas.dll', 'hipblas.dll', 'libhipblaslt.dll', 'libtensilelite-host.dll', 'origami.dll', 'rocsolver.dll') |
    Where-Object { (Test-Path (Join-Path $dst $_)) -and (Test-Path (Join-Path $dst "rocm\bin\$_")) }
if ($stray) {
    Write-Output ("  POISON     top-level {0}" -f ($stray -join ', '))
    $clean = Join-Path (Split-Path $PSCommandPath) 'clean_local_engine_dlls.ps1'
    if (Test-Path $clean) {
        Write-Output "             removing them (clean_local_engine_dlls.ps1) - the engine loads rocm\bin's copies"
        & pwsh -NoProfile -File $clean -Pkg (Split-Path $dst -Leaf)
    } else {
        Write-Output "             WARN delete them by hand, or prefill fails; clean_local_engine_dlls.ps1 is missing"
    }
}

# Anything this script replaced that the manifest also lists (top-level DLLs, licenses) leaves the recorded
# bytes + sha256 pointing at the old file. engine_component.verify() then calls the whole package unsafe:
# `strata components engines` says "Some of its files are missing or changed, so it is not safe to start",
# `components use` refuses it, and resolve() silently starts a different (older) engine than the pin says.
$sync = Join-Path (Split-Path $PSCommandPath) 'sync_local_engine_manifest.ps1'
if (Test-Path $sync) {
    Write-Output "---- manifest sync (so verify() matches what is on disk)"
    & pwsh -NoProfile -File $sync -Pkg (Split-Path $dst -Leaf)
} else {
    Write-Output "  WARN  $sync not found - if any listed file changed, the package will fail verification"
}
Write-Output "RESULT: the package now carries its GEMM data - the engine can start"
exit 0
