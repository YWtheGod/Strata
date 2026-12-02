# clean_local_engine_dlls.ps1 -- remove the top-level rocBLAS / hipBLASLt DLL copies a local engine
# package picked up, and drop them from the manifest.
#
#   Why (measured 2026-12-02, RX 7800 XT gfx1101, engine 0.1.70.37 = our HIP build + PGO):
#   A package that carries the GEMM DLLs BOTH at the package root (next to strata.exe) and in the
#   complete rocm\bin tree that add_local_engine_data.ps1 copies crashes in prefill:
#       rocBLAS error from hip error code: 'hipErrorInvalidDeviceFunction':98
#       prefill gemm: cublasGemEx: cuBLAS status 6
#   and the engine exits, on any prompt of a few hundred tokens or more. Byte-identical copies
#   (same sha256) are enough to trigger it, so it is the duplication/placement, not the build.
#   Measured matrix, same exe, same prompt (654 tokens):
#       official package content + our exe                  -> OK (388 rocBLAS calls)
#       ... + the 6 top-level DLLs + rocblas\ hipblaslt\   -> crash at the 9th GEMM (m=10240 k=2560)
#       ... + rocblas\ hipblaslt\ only (no top-level DLLs)  -> OK
#   The rocm\ tree is complete and byte-identical to the released package, so nothing is lost:
#   the engine loads rocblas.dll / hipblas.dll / libhipblaslt.dll from rocm\bin, as the released
#   engine does, and rocBLAS reads its Tensile data from rocm\bin\rocblas\library.
#
#   pwsh -NoProfile -File clean_local_engine_dlls.ps1 -Pkg 0.1.70.37-windows-x86_64-hip-local
#   pwsh ... -DryRun
#
# exit 0 nothing left to remove; 1 a removal would leave the package unable to start (no rocm\bin DLL)

[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)][string]$Pkg,
    [string]$EngineLib = (Join-Path $env:LOCALAPPDATA 'Strata\components\engine'),
    [switch]$DryRun
)
. (Join-Path $PSScriptRoot 'paths.ps1')


$ErrorActionPreference = 'Stop'
$dst = if (Test-Path $Pkg) { (Resolve-Path $Pkg).Path } else { Join-Path $EngineLib $Pkg }
if (-not (Test-Path $dst)) { Write-Output "no such engine package: $dst"; exit 2 }

$dlls = @('rocblas.dll', 'hipblas.dll', 'libhipblaslt.dll', 'libtensilelite-host.dll', 'origami.dll', 'rocsolver.dll')

# never remove the last copy: the engine needs the one in rocm\bin
$rocmBin = Join-Path $dst 'rocm\bin'
$haveInRocm = @($dlls | Where-Object { Test-Path (Join-Path $rocmBin $_) })
Write-Output "package   : $dst"
Write-Output "rocm\bin  : $($haveInRocm.Count) of the 6 GEMM DLLs present ($($haveInRocm -join ', '))"
Write-Output "rocm\bin\rocblas\library: $(if (Test-Path (Join-Path $rocmBin 'rocblas\library')) { 'present' } else { 'MISSING' })"
if (-not (Test-Path (Join-Path $rocmBin 'rocblas.dll')) -or -not (Test-Path (Join-Path $rocmBin 'rocblas\library'))) {
    Write-Output "REFUSING: rocm\bin does not carry rocblas.dll + its Tensile library, so the top-level copies are what the engine loads"
    exit 1
}

$present = @($dlls | Where-Object { Test-Path (Join-Path $dst $_) })
if (-not $present) { Write-Output "nothing to do: no top-level GEMM DLLs"; exit 0 }
Write-Output "top-level copies to remove: $($present -join ', ')"

if ($DryRun) {
    foreach ($n in $present) { Write-Output ("  would delete {0,-26} {1,12} bytes" -f $n, (Get-Item (Join-Path $dst $n)).Length) }
    Write-Output "dry run: nothing changed"
    exit 0
}

# 1. the manifest has to forget them first (verify() fails on a listed file that is gone)
$man = Join-Path $dst 'engine-component.json'
if (Test-Path $man) {
    $json = Get-Content $man -Raw | ConvertFrom-Json
    $before = @($json.files).Count
    $drop = @{}
    foreach ($n in $present) { $drop[$n.ToLower()] = $true }
    $kept = @($json.files | Where-Object { -not $drop.ContainsKey(([string]$_.path).ToLower()) })
    Write-Output "manifest  : $before entries, dropping $($before - $kept.Count)"
    if ($kept.Count -ne $before) {
        $bak = "$man.bak-$(Get-Date -Format 'yyyyMMdd-HHmmss')"
        Copy-Item $man $bak -Force
        $json.files = $kept
        $json | ConvertTo-Json -Depth 12 | Set-Content $man -Encoding utf8NoBOM
        Write-Output "            wrote $man (backup: $(Split-Path $bak -Leaf))"
    }
} else {
    Write-Output "manifest  : none at $man"
}

# 2. now the files
foreach ($n in $present) {
    Remove-Item (Join-Path $dst $n) -Force
    Write-Output "  deleted $n"
}

# 3. re-hash anything else the manifest lists (e.g. BUILD.json), so verify() passes
$sync = Join-Path (Split-Path $PSCommandPath) 'sync_local_engine_manifest.ps1'
if (Test-Path $sync) {
    Write-Output "---- manifest sync"
    # the sync script resolves a folder NAME against the engine library; hand it that, not an absolute path
    $name = Split-Path $dst -Leaf
    & pwsh -NoProfile -File $sync -Pkg $name
}
Write-Output "done: the package now loads its GEMM DLLs from rocm\bin, like the released package"
