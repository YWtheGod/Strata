# Build Strata HIP targets (same env as configure_hip.ps1: vcvars64 + pip ROCm on PATH).

. (Join-Path $PSScriptRoot 'paths.ps1')

# Build Strata HIP targets (same env as configure_hip.ps1: vcvars64 + pip ROCm on PATH).
$ErrorActionPreference = 'Continue'
$VS   = 'C:\Program Files\Microsoft Visual Studio\18\Community'
# ROCM_ROOT is set by paths.ps1
$ROCM = $env:ROCM_ROOT
$BIN  = (Join-Path $Work 'build-hip')

$vcvars = Join-Path $VS 'VC\Auxiliary\Build\vcvars64.bat'
cmd /c "`"$vcvars`" >nul 2>&1 && set" | ForEach-Object {
    if ($_ -match '^([^=]+)=(.*)$') { Set-Item -Path "env:$($matches[1])" -Value $matches[2] }
}
$env:HIP_PLATFORM = 'amd'
$env:HIP_PATH     = $ROCM
$env:ROCM_PATH    = $ROCM
$env:PATH         = "$ROCM/bin;$ROCM/lib/llvm/bin;$env:PATH"

& cmake --build $BIN --target strata strata-device -j 12
exit $LASTEXITCODE
