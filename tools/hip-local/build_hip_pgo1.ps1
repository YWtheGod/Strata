# PGO arm, stage 1 of 2: instrumented build.
# Goal: measure the effect of Profile-Guided Optimization on the HIP engine, using the
# ROCm clang that ships in rocmenv (verified: clang_rt.profile-x86_64.lib exists in the
# clang resource dir, and a -fprofile-generate smoke build links and writes .profraw).
#
# Base flags are the hardware-tuned set of the perf arm, so stage 2 differs from the
# known-good perf arm by PGO only:
#   stage 1 -> build_hip_pgo1.ps1  (this file,  -fprofile-generate)
#   run it  -> collect .profraw in -ProfileDir
#   merge   -> llvm-profdata merge -output=combined.profdata *.profraw
#   stage 2 -> build_hip_pgo2.ps1  (            -fprofile-use=combined.profdata)
#
# Host tuning for THIS machine (Ryzen 5 7500F = AMD znver4, AVX2 + AVX-512, 6 cores):
# -march=native resolves to znver4 there; it is spelled -march=znver4 explicitly so the
# binary cannot silently change if it is ever built on another CPU.
# Device side stays exactly the validated gfx1101 (RX 7800 XT) configuration: no
# -munsafe-fp-atomics / flush-denormals style flags, because those change kernel numerics
# and the engine's parity tests are byte-equality against the CUDA path.
#
# HIP/.cu translation units are NOT instrumented: only the host C/C++ flags carry the
# profile flag, so the device fatbin + dlink path stays byte-identical to build-hip.
param(
    [string]$ProfileDir = '',
    [switch]$KeepProfiles
)
. (Join-Path $PSScriptRoot 'paths.ps1')
if (-not $ProfileDir) { $ProfileDir = $ProfileRoot }

$ErrorActionPreference = 'Continue'
$VS   = 'C:\Program Files\Microsoft Visual Studio\18\Community'
# ROCM_ROOT is set by paths.ps1
$ROCM = $env:ROCM_ROOT
# CMake writes the HIP toolchain paths into CMakeHIPCompiler.cmake as CMake string literals;
# a Windows backslash path there is parsed by CMake escapes (e.g. C:\Users -> invalid \U) when the
# build tree is configured fresh. Hand CMake forward-slash paths.
$ROCMF = $ROCM -replace '\\', '/'
$SRC  = (Join-Path $RepoRoot 'engine')
$BIN  = (Join-Path $Work 'build-hip-pgo1')

$vcvars = Join-Path $VS 'VC\Auxiliary\Build\vcvars64.bat'
if (-not (Test-Path $vcvars)) { Write-Error "vcvars not found: $vcvars"; exit 1 }
cmd /c "`"$vcvars`" >nul 2>&1 && set" | ForEach-Object {
    if ($_ -match '^([^=]+)=(.*)$') { Set-Item -Path "env:$($matches[1])" -Value $matches[2] }
}

$env:HIP_PLATFORM = 'amd'
$env:HIP_PATH     = $ROCM
$env:ROCM_PATH    = $ROCM
$env:PATH         = "$ROCM/bin;$ROCM/lib/llvm/bin;$env:PATH"

New-Item -ItemType Directory -Force -Path $ProfileDir | Out-Null
if (-not $KeepProfiles) {
    Get-ChildItem $ProfileDir -Filter '*.profraw' -ErrorAction SilentlyContinue | Remove-Item -Force
}

# Toolchain check: the clang from the pip ROCm SDK is the only supported host compiler
# here (CMake rejects the VS clang-cl host mixed with the ROCm HIP driver).
$clang = Join-Path $ROCM 'lib/llvm/bin/clang++.exe'
Write-Output "host/HIP compiler: $clang"
Write-Output "  $((& $clang --version | Select-Object -First 1))"
# -march=znver4 must be accepted by this clang; if it is not, fall back to -march=native
# (which resolves to znver4 on the 7500F).
$probe = Join-Path $env:TEMP 'strata_arch_probe.c'
Set-Content -Path $probe -Value 'int main(void){return 0;}' -Encoding ascii
$zn = & $clang -march=znver4 -c -o (Join-Path $env:TEMP 'strata_arch_probe.obj') $probe 2>&1
if ($LASTEXITCODE -ne 0) {
    Write-Output "  -march=znver4 rejected, falling back to -march=native : $zn"
    $archFlag = '-march=native'
} else {
    Write-Output "  -march=znver4 accepted (Ryzen 5 7500F = Zen 4: AVX2 + AVX-512)"
    $archFlag = '-march=znver4 -mtune=znver4'
}
Remove-Item $probe, (Join-Path $env:TEMP 'strata_arch_probe.obj') -Force -ErrorAction SilentlyContinue

$base  = "-O3 -DNDEBUG $archFlag -funroll-loops -fno-math-errno"
# atomic: the engine runs several host threads, plain counter updates would race.
$pgGen = "-fprofile-generate=$ProfileDir -fprofile-update=atomic"
$hostF = "$base $pgGen"
$hipF  = "--rocm-path=$ROCMF --rocm-device-lib-path=$ROCMF/lib/llvm/amdgcn/bitcode $base"

Write-Output "CXX flags  : $hostF"
Write-Output "HIP flags  : $hipF"
Write-Output "profiles to: $ProfileDir"

& cmake -G Ninja -S $SRC -B $BIN `
    -DCMAKE_BUILD_TYPE=Release `
    "-DCMAKE_C_COMPILER=$ROCMF/lib/llvm/bin/clang.exe" `
    "-DCMAKE_CXX_COMPILER=$ROCMF/lib/llvm/bin/clang++.exe" `
    "-DCMAKE_HIP_COMPILER=$ROCMF/lib/llvm/bin/clang++.exe" `
    "-DCMAKE_HIP_COMPILER_ROCM_ROOT=$ROCMF" `
    "-DCMAKE_PREFIX_PATH=$ROCMF" `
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
if ($LASTEXITCODE -ne 0) { exit $LASTEXITCODE }

# Proof that instrumentation reached the compile lines, and that HIP lines stayed clean.
$ninja = Join-Path $BIN 'build.ninja'
$inst  = (Select-String -Path $ninja -Pattern 'fprofile-generate').Count
$hipLn = (Select-String -Path $ninja -Pattern '\.cu\.obj' | Where-Object { $_.Line -match 'fprofile-generate' }).Count
Write-Output "ninja lines carrying -fprofile-generate : $inst"
Write-Output ".cu.obj rules wrongly instrumented     : $hipLn"
Write-Output "building engine targets only (strata, strata-device) ..."
& cmake --build $BIN --target strata strata-device -j 12
if ($LASTEXITCODE -ne 0) { exit $LASTEXITCODE }

# Same ROCm runtime DLLs as build-hip so the arms load identical libraries by directory.
foreach ($f in Get-ChildItem (Join-Path $Work 'build-hip') -Filter '*.dll') {
    Copy-Item $f.FullName $BIN -Force
}
Get-ChildItem (Join-Path $BIN 'strata.exe') -ErrorAction SilentlyContinue | ForEach-Object { "built {0}  {1:N0} bytes  {2}" -f $_.FullName, $_.Length, $_.LastWriteTime }
# Version stamp, read out of the binary so no GPU work is started.
$exe = Join-Path $BIN 'strata.exe'
if (-not (Test-Path $exe)) { Write-Error "build reported success but there is no $exe"; exit 1 }
$txt = [Text.Encoding]::ASCII.GetString([IO.File]::ReadAllBytes($exe))
Write-Output "version string in exe: $(([regex]::Matches($txt,'0\.1\.\d+[\d.]*') | ForEach-Object { $_.Value } | Select-Object -Unique) -join ',')"
$proflib = Join-Path $ROCM 'lib/llvm/lib/clang/24/lib/windows/clang_rt.profile-x86_64.lib'
Write-Output "profile runtime linked from: $proflib (exists: $([bool](Test-Path $proflib)))"
Write-Output ""
Write-Output "Next: run this strata.exe on the real workload, then merge and build stage 2."
Write-Output "  profraw so far: $((Get-ChildItem $ProfileDir -Filter '*.profraw' -ErrorAction SilentlyContinue).Count)"
exit 0
