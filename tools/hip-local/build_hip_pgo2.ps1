# PGO arm, stage 2 of 2: the optimized build.
# Reads pgo-profiles/combined.profdata (produced by pgo_merge.ps1) and rebuilds the
# engine with -fprofile-use.  Everything else is identical to build_hip_pgo1.ps1:
# same clang from the pip ROCm SDK, same gfx1101 device configuration, same host
# tuning for the Ryzen 5 7500F (-march=znver4), so the ONLY difference versus the
# perf arm is the profile.
#
#   .\build_hip_pgo2.ps1
#   .\build_hip_pgo2.ps1 -ProfData D:/other.profdata
param(
    [string]$ProfileDir = '',
    [string]$ProfData = '',
    # Opt-in: ThinLTO on top of PGO. It reaches the host objects only (device codegen stays as
    # it is). Not measured on this machine yet, so it is off by default; -Lto builds it.
    [switch]$Lto,
    # Opt-in: build even if source files are newer than the profile (see the drift check below).
    [switch]$IgnoreSourceDrift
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
$BIN  = (Join-Path $Work 'build-hip-pgo2')
if (-not $ProfData) { $ProfData = Join-Path $ProfileDir 'combined.profdata' }

if (-not (Test-Path $ProfData)) {
    Write-Error "no profile at $ProfData - collect one first: .\pgo_full_build.ps1 -From collect   (or python .\pgo_agent_probe.py --exe <stage-1 exe> and then .\pgo_merge.ps1)"
    exit 1
}
Get-Item $ProfData | ForEach-Object { "profile    : {0}  {1:N0} bytes  {2}" -f $_.FullName, $_.Length, $_.LastWriteTime }

# ninja does not list the profdata as a dependency of the compile rules, so a profile that changed since the
# last stage-2 build would leave the old objects in place ("no work to do") and the binary stays optimized for
# the OLD profile.  When the profile is newer than the stage-2 binary already in $BIN, force a fresh build so
# -fprofile-use actually reads this profile.  (Measured 12-16: a q38 re-collect left the 11:02 qw38 stage-2
# binary in place, so the "new" stage-2 was still the old qw38 one.)
$exe2 = Join-Path $BIN 'strata.exe'
if ((Test-Path $exe2) -and ((Get-Item $ProfData).LastWriteTime -gt (Get-Item $exe2).LastWriteTime)) {
    Write-Output "profile is newer than the stage-2 build in $BIN - forcing a fresh rebuild so -fprofile-use reads the new profile"
    Remove-Item $BIN -Recurse -Force
}

# A profile only says something about the code it measured. If a source file is newer than the profile,
# clang matches those functions by name and reuses counts that were never collected for the new body:
# worse than no PGO at all. Warn instead of quietly building that.
$newer = @(Get-ChildItem $SRC -Recurse -File -Include '*.c','*.cpp','*.h','*.hpp','*.cu','*.cuh','*.mm' -ErrorAction SilentlyContinue |
           Where-Object { $_.LastWriteTime -gt (Get-Item $ProfData).LastWriteTime })
if ($newer.Count -and -not $IgnoreSourceDrift) {
    Write-Output "WARNING: $($newer.Count) source file(s) are NEWER than the profile - it does not describe them:"
    $newer | Sort-Object LastWriteTime -Descending | Select-Object -First 10 | ForEach-Object { "  $($_.LastWriteTime)  $($_.FullName)" }
    Write-Output "either collect a fresh profile (.\pgo_full_build.ps1 -From collect) or, if the change does not"
    Write-Output "matter to the hot paths, re-run with -IgnoreSourceDrift."
    exit 1
}

$vcvars = Join-Path $VS 'VC\Auxiliary\Build\vcvars64.bat'
if (-not (Test-Path $vcvars)) { Write-Error "vcvars not found: $vcvars"; exit 1 }
cmd /c "`"$vcvars`" >nul 2>&1 && set" | ForEach-Object {
    if ($_ -match '^([^=]+)=(.*)$') { Set-Item -Path "env:$($matches[1])" -Value $matches[2] }
}

$env:HIP_PLATFORM = 'amd'
$env:HIP_PATH     = $ROCM
$env:ROCM_PATH    = $ROCM
$env:PATH         = "$ROCM/bin;$ROCM/lib/llvm/bin;$env:PATH"

$clang = Join-Path $ROCM 'lib/llvm/bin/clang++.exe'
$archFlag = '-march=znver4 -mtune=znver4'
$probe = Join-Path $env:TEMP 'strata_arch_probe2.c'
Set-Content -Path $probe -Value 'int main(void){return 0;}' -Encoding ascii
& $clang -march=znver4 -c -o (Join-Path $env:TEMP 'strata_arch_probe2.obj') $probe 2>&1 | Out-Null
if ($LASTEXITCODE -ne 0) { $archFlag = '-march=native' }
Remove-Item $probe, (Join-Path $env:TEMP 'strata_arch_probe2.obj') -Force -ErrorAction SilentlyContinue

$base  = "-O3 -DNDEBUG $archFlag -funroll-loops -fno-math-errno"
# The .cu objects were never instrumented (device codegen stays untouched), so clang
# would warn about every one of them; silence that noise, keep real profile warnings.
$pgUse = "-fprofile-use=$ProfData -Wno-profile-instr-unprofiled -Wno-profile-instr-out-of-date"
$hostF = "$base $pgUse"
$hipF  = "--rocm-path=$ROCMF --rocm-device-lib-path=$ROCMF/lib/llvm/amdgcn/bitcode $base"
$linkF = ''
if ($Lto) {
    # Whole-program inlining on top of the profile. Device (.cu) rules keep $hipF: the fatbin is
    # built the same way, so a ThinLTO failure would be a host-link problem, not a kernel change.
    $hostF  = "$hostF -flto=thin"
    $linkF  = '-flto=thin'
}

Write-Output "CXX flags  : $hostF"
Write-Output "HIP flags  : $hipF"
Write-Output "link flags : $(if ($linkF) { $linkF } else { '(default, no LTO)' })"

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
    "-DCMAKE_HIP_FLAGS=$hipF" `
    "-DCMAKE_EXE_LINKER_FLAGS=$linkF"
if ($LASTEXITCODE -ne 0) { exit $LASTEXITCODE }

# Proof the profile reached the compile lines, and that no rule still carries
# -fprofile-generate (a stage-1 leftover in this cache dir would poison the arm).
$ninja = Join-Path $BIN 'build.ninja'
Write-Output "ninja lines carrying -fprofile-use      : $((Select-String -Path $ninja -Pattern 'fprofile-use').Count)"
Write-Output "ninja lines carrying -fprofile-generate : $((Select-String -Path $ninja -Pattern 'fprofile-generate').Count)"
Write-Output ".cu.obj rules wrongly profile-guided    : $((Select-String -Path $ninja -Pattern '\.cu\.obj' | Where-Object { $_.Line -match 'fprofile-use' }).Count)"
Write-Output "building engine targets only (strata, strata-device) ..."
& cmake --build $BIN --target strata strata-device -j 12
if ($LASTEXITCODE -ne 0) { exit $LASTEXITCODE }

foreach ($f in Get-ChildItem (Join-Path $Work 'build-hip') -Filter '*.dll') {
    Copy-Item $f.FullName $BIN -Force
}

$exe = Join-Path $BIN 'strata.exe'
Get-Item $exe | ForEach-Object { "built {0}  {1:N0} bytes  {2}" -f $_.FullName, $_.Length, $_.LastWriteTime }
$txt = [Text.Encoding]::ASCII.GetString([IO.File]::ReadAllBytes($exe))
Write-Output "version string in exe: $(([regex]::Matches($txt,'0\.1\.70[\d.]*') | ForEach-Object { $_.Value } | Select-Object -Unique) -join ',')"

# A stage-2 binary must NOT write profiles: run --version (no GPU work, one shot) and
# check that no new .profraw shows up in the profile directory.
$mark = Join-Path $ProfileDir 'stage2-check.txt'
Set-Content -Path $mark -Value (Get-Date -Format s) -Encoding ascii
& $exe --version 2>&1 | Select-Object -First 2 | ForEach-Object { "  run --version: $_" }
$extra = @(Get-ChildItem $ProfileDir -Filter '*.profraw' -ErrorAction SilentlyContinue | Where-Object { $_.LastWriteTime -gt (Get-Item $mark).LastWriteTime })
Write-Output "profraw written by the stage-2 binary   : $($extra.Count) (expected 0)"
Remove-Item $mark -Force -ErrorAction SilentlyContinue

# An array of hashtables, not a foreach over an ordered dictionary: foreach over an OrderedDictionary
# yields the dictionary ITSELF once (PowerShell does not unwrap its entries the way it does a Hashtable's),
# so $a.Key/$a.Value come out empty and Test-Path($null) throws a terminating parameter-binding error that
# kills the table before a line of it is printed - measured 12-08 on pwsh 7 and 5.1 alike.
foreach ($a in @(
    @{ Key = 'baseline'; Path = (Join-Path $Work 'build-hip/strata.exe') }
    @{ Key = 'perf2';    Path = (Join-Path $Work 'build-hip-perf2/strata.exe') }
    @{ Key = 'pgo1';     Path = (Join-Path $Work 'build-hip-pgo1/strata.exe') }
    @{ Key = 'pgo2';     Path = $exe }
)) {
    if (Test-Path $a.Path) {
        Get-Item $a.Path | ForEach-Object { ("  {0,-9} {1,12:N0} bytes  built {2}" -f $a.Key, $_.Length, $_.LastWriteTime.ToString('MM-dd HH:mm')) }
    }
}
Write-Output ""
Write-Output "Next: measure it against the same-day baseline - .\run_ab.ps1 style, or"
Write-Output "  .\bench_ab.ps1 -Exe $exe -Label pgo2 -MaxNew 256"
exit 0
