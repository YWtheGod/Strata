# Configure Strata engine (HIP, gfx1101) with VS2026 clang-cl host toolset + pip ROCm SDK.

. (Join-Path $PSScriptRoot 'paths.ps1')

# Configure Strata engine (HIP, gfx1101) with VS2026 clang-cl host toolset + pip ROCm SDK.
$ErrorActionPreference = 'Continue'
$VS   = 'C:\Program Files\Microsoft Visual Studio\18\Community'
# ROCM_ROOT is set by paths.ps1
$ROCM = $env:ROCM_ROOT
$SRC  = (Join-Path $RepoRoot 'engine')
$BIN  = (Join-Path $Work 'build-hip')

# 1. Import the MSVC environment from vcvars64.bat (for the Windows SDK / cl support files).
$vcvars = Join-Path $VS 'VC\Auxiliary\Build\vcvars64.bat'
if (-not (Test-Path $vcvars)) { Write-Error "vcvars not found: $vcvars"; exit 1 }
cmd /c "`"$vcvars`" >nul 2>&1 && set" | ForEach-Object {
    if ($_ -match '^([^=]+)=(.*)$') { Set-Item -Path "env:$($matches[1])" -Value $matches[2] }
}

# 2. ROCm environment (HIP_PLATFORM=amd).
$env:HIP_PLATFORM = 'amd'
$env:HIP_PATH     = $ROCM
$env:ROCM_PATH    = $ROCM
$env:PATH         = "$ROCM/bin;$ROCM/lib/llvm/bin;$env:PATH"

# 3. Configure: ROCm clang/clang++ for C/C++/HIP (CMake rejects VS clang-cl host mixed with
#    ROCm HIP: MSVC-style /machine:x64 leaks into the HIP link line and the GNU-driver clang++
#    fails. vcvars64 still supplies the VS2026 MSVC toolset environment: Windows SDK, ucrt,
#    INCLUDE/LIB for linking). gfx1101 only (RX 7800 XT), local-optimized (PORTABLE=OFF), tests OFF.
& cmake -G Ninja -S $SRC -B $BIN `
    -DCMAKE_BUILD_TYPE=Release `
    -DCMAKE_C_COMPILER="$ROCM/lib/llvm/bin/clang.exe" `
    -DCMAKE_CXX_COMPILER="$ROCM/lib/llvm/bin/clang++.exe" `
    -DCMAKE_HIP_COMPILER="$ROCM/lib/llvm/bin/clang++.exe" `
    -DCMAKE_HIP_COMPILER_ROCM_ROOT="$ROCM" `
    -DCMAKE_PREFIX_PATH="$ROCM" `
    -DCMAKE_HIP_ARCHITECTURES=gfx1101 `
    -DSTRATA_ENABLE_HIP=ON `
    -DSTRATA_ENABLE_CUDA=OFF `
    -DSTRATA_BUILD_TESTS=OFF `
    -DSTRATA_BUILD_SPLIT=ON `
    -DSTRATA_NATIVE_EXPERTS=ON `
    -DSTRATA_PORTABLE=OFF `
    "-DCMAKE_HIP_FLAGS=--rocm-path=$ROCM --rocm-device-lib-path=$ROCM/lib/llvm/amdgcn/bitcode"
exit $LASTEXITCODE
