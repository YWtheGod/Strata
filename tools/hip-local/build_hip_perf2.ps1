# Arm C: the perf build with host ThinLTO actually reaching the LINK step.
# Why a third configure: build-hip-perf passed -flto=thin only in CMAKE_{C,CXX}_FLAGS.
# The strata.exe link rule is HIP_EXECUTABLE_LINKER, whose command line carries
# CMAKE_HIP_FLAGS (no -flto) - so no cross-TU inlining happened there (verified: the
# link FLAGS line in build-hip-perf/build.ninja has no flto, and the .obj sizes match
# build-hip).  CMAKE_EXE_LINKER_FLAGS puts -flto=thin on the link line, where the
# clang++ driver runs ThinLTO over the host bitcode of the C/C++ TUs.  HIP TUs keep
# their own flags (no -flto) so the device fatbin + dlink path stays as in build-hip.
param([switch]$NoLto)
. (Join-Path $PSScriptRoot 'paths.ps1')

$ErrorActionPreference = 'Continue'
$VS   = 'C:\Program Files\Microsoft Visual Studio\18\Community'
# ROCM_ROOT is set by paths.ps1
$ROCM = $env:ROCM_ROOT
$SRC  = (Join-Path $RepoRoot 'engine')
$BIN  = (Join-Path $Work 'build-hip-perf2')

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

Write-Output "CXX flags  : $hostF"
Write-Output "HIP flags  : $hipF"
Write-Output "EXE linker : $lto"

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
    "-DCMAKE_HIP_FLAGS=$hipF" `
    "-DCMAKE_EXE_LINKER_FLAGS=$lto"
if ($LASTEXITCODE -ne 0) { exit $LASTEXITCODE }

# The link FLAGS line is the proof that LTO reached the link step.
$flags = Select-String -Path (Join-Path $BIN 'build.ninja') -Pattern 'build strata\.exe:' -Context 0,4 |
    ForEach-Object { $_.Context.PostContext } | Where-Object { $_ -match '^\s+FLAGS =' }
Write-Output "link FLAGS has -flto: $([bool]($flags -match 'flto'))"
Write-Output "building ..."
& cmake --build $BIN --parallel
if ($LASTEXITCODE -ne 0) { exit $LASTEXITCODE }
# Same ROCm runtime DLLs as build-hip so the two arms load identical libraries by directory.
foreach ($f in Get-ChildItem (Join-Path $Work 'build-hip') -Filter '*.dll') {
    Copy-Item $f.FullName $BIN -Force
}
Get-ChildItem (Join-Path $BIN 'strata.exe') | ForEach-Object { "built {0}  {1:N0} bytes  {2}" -f $_.FullName, $_.Length, $_.LastWriteTime }
exit 0
