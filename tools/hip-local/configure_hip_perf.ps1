# Configure Strata engine (HIP, gfx1101) - LOCAL EXTREME-PERFORMANCE build.
# Same sources/options as configure_hip.ps1 (build-hip), only the compiler flags differ:
#   -march=native        : this machine's ISA (znver4: AVX-512 VNNI/VBMI, BMI2, ...) for the
#                          host code.  The per-file ISA rungs in cmake/backends/cpu.cmake keep
#                          their own flags; the AVX1 rungs are guarded upstream with
#                          -mno-avx2/-mno-fma/-mno-f16c exactly so a native build host is safe.
#   -funroll-loops       : unroll the hot scalar/SIMD loops (sampling, PLE, spec-draft control)
#   -fno-math-errno      : no errno domain checks around sqrt/exp (pure speed, no NaN change)
#   -flto=thin (host only, unless -NoLto): cross-TU inlining across strata_core / engine /
#                          kernels_cpu / prefill.  HIP TUs are left out of LTO on purpose so the
#                          device fatbin + dlink path stays byte-identical to build-hip.
# No PGO in this pass (user choice): a profile run needs a small model first.
param([switch]$NoLto)
. (Join-Path $PSScriptRoot 'paths.ps1')

$ErrorActionPreference = 'Continue'
$VS   = 'C:\Program Files\Microsoft Visual Studio\18\Community'
# ROCM_ROOT is set by paths.ps1
$ROCM = $env:ROCM_ROOT
$SRC  = (Join-Path $RepoRoot 'engine')
$BIN  = (Join-Path $Work 'build-hip-perf')

$vcvars = Join-Path $VS 'VC\Auxiliary\Build\vcvars64.bat'
if (-not (Test-Path $vcvars)) { Write-Error "vcvars not found: $vcvars"; exit 1 }
cmd /c "`"$vcvars`" >nul 2>&1 && set" | ForEach-Object {
    if ($_ -match '^([^=]+)=(.*)$') { Set-Item -Path "env:$($matches[1])" -Value $matches[2] }
}

$env:HIP_PLATFORM = 'amd'
$env:HIP_PATH     = $ROCM
$env:ROCM_PATH    = $ROCM
$env:PATH         = "$ROCM/bin;$ROCM/lib/llvm/bin;$env:PATH"

$perf   = '-O3 -DNDEBUG -march=native -funroll-loops -fno-math-errno'
$lto    = if ($NoLto) { '' } else { ' -flto=thin' }
$hostF  = "$perf$lto"
$hipF   = "--rocm-path=$ROCM --rocm-device-lib-path=$ROCM/lib/llvm/amdgcn/bitcode $perf"

Write-Output "CXX flags : $hostF"
Write-Output "HIP flags : $hipF"

& cmake -G Ninja -S $SRC -B $BIN `
    -DCMAKE_BUILD_TYPE=Release `
    "-DCMAKE_C_COMPILER=$ROCM/lib/llvm/bin/clang.exe" `
    "-DCMAKE_CXX_COMPILER=$ROCM/lib/llvm/bin/clang++.exe" `
    "-DCMAKE_HIP_COMPILER=$ROCM/lib/llvm/bin/clang++.exe" `
    "-DCMAKE_HIP_COMPILER_ROCM_ROOT=$ROCM" `
    "-DCMAKE_PREFIX_PATH=$ROCM" `
    "-DCMAKE_HIP_ARCHITECTURES=gfx1101" `
    -DSTRATA_ENABLE_HIP=ON `
    -DSTRATA_ENABLE_CUDA=OFF `
    -DSTRATA_BUILD_TESTS=OFF `
    -DSTRATA_BUILD_SPLIT=ON `
    -DSTRATA_NATIVE_EXPERTS=ON `
    -DSTRATA_PORTABLE=OFF `
    "-DCMAKE_C_FLAGS=$hostF" `
    "-DCMAKE_CXX_FLAGS=$hostF" `
    "-DCMAKE_HIP_FLAGS=$hipF"
exit $LASTEXITCODE
