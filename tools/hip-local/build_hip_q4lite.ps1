<#
build_hip_q4lite.ps1 -- the q4_lite shape engine (Qwen4-35B-A3B) built on this machine: HIP, gfx1101.

  .\build_hip_q4lite.ps1                                   # the optimized build: the one to package and serve
  .\build_hip_q4lite.ps1 -Stage 1                          # PGO stage 1 (instrumented): for collecting the profiles
  .\build_hip_q4lite.ps1 -Stage 2 -ProfData <main>          # PGO stage 2 (profile-guided)
  .\build_hip_q4lite.ps1 -Stage 2 -Standalone -ProfData <main> -SoloProfData <solo>   # + the retired second program
  .\build_hip_q4lite.ps1 -DryRun                           # the configure lines and the paths, builds nothing

ONE PROGRAM since 0.2.34.  A Qwen4 model of the q4_lite shape is served by a component of its own, `strata-q4-lite`
(terminal/strata_control/shape_engine.py), and that component carries one program:

  strata   engine/CMakeLists.txt  -DSTRATA_GEOMETRY=q4_lite   the manifest's entrypoint: the program `--geometry`
                                                          must answer q4_lite, and the program every Qwen4 build
                                                          runs on - "exe": "component:strata-q4-lite" resolves to it
                                                          (qwen4_family.GGUF_PROGRAM = "strata")

It used to carry a second program, built from engine/src/q4lite with -DQ4LITE_HIP=ON, which a run config could name
directly ("exe": "component:strata-q4-lite/strata-q4-lite").  Since the 0.2.34 one-engine decision - the AMD cards
included (owner 2026-12-16: "remove the lite engine, transition all from lite engine to the main one") - no package
holds it: package_engine.Q4LITE_PACKAGE_BACKENDS is empty, a q4_lite package that names it is refused, and a saved
run config that still names it is moved to the entrypoint before the start (qwen4_family).  -Standalone builds it
anyway, in its own build folder with its own profile, for a run against an older package; nothing else changes.

Both read their version from engine/CMakeLists.txt (`project(strata VERSION x.y.z.n)`), so they always agree and
pgo_full_build.ps1's -BuildNumber names them.  The official 0.1.84 rdna3 shape package is `strata` plus the picture
readers and the ROCm runtime; the 0.1.83 one still had strata-q4-lite beside it.

Flags are the hardware-tuned set of the Strata engine's arms (build_hip_pgo{1,2}.ps1): the same clang from the pip
ROCm SDK, -march=znver4 -mtune=znver4 -O3 -DNDEBUG -funroll-loops, gfx1101, STRATA_NATIVE_EXPERTS=ON.  Device code is
never instrumented: only the host C/C++ flags carry the profile flag, so the fatbin stays byte-identical.

Profile data.  Each program is profiled on its own (-ProfileDir / -SoloProfileDir and -ProfData / -SoloProfData):
the entrypoint by "exe": "component:strata-q4-lite" (qw4q2, qw4u), the retired one by
"exe": "component:strata-q4-lite/strata-q4-lite" (qw4b).  pgo_q4lite.ps1's two collection arms both sample the
entrypoint (qw4q2 first, qw4u second), combine the two profiles and pass one -ProfData; -SoloProfData is left out
unless -Standalone was asked for - and there, a program with no profile is built without PGO.
  -Stage 1 -ProfileDir <main> [-Standalone -SoloProfileDir <solo>]                              instrumented
  -Stage 2 -ProfData <main>/combined.profdata [-Standalone -SoloProfData <solo>/combined.profdata]
A profile collected from the Flash-Next engine describes neither program, and one program's profile does not describe
the other - do not point either at another tree's combined.profdata.

Build folders (stable names, so add_local_shape_build.ps1 and -From resumes find them):
  <Work>\build-hip-q4lite-main  engine (STRATA_GEOMETRY=q4_lite) -> strata.exe
  <Work>\build-hip-q4lite       engine/src/q4lite              -> strata-q4-lite.exe   (-Standalone only)
#>
param(
    [ValidateSet(0, 1, 2)][int]$Stage = 0,
    [string]$ProfData = '',
    [string]$SoloProfData = '',
    [string]$ProfileDir = '',
    [string]$SoloProfileDir = '',
    [string]$Archs = 'gfx1101',
    [int]$Jobs = 8,
    [switch]$KeepProfiles,
    [switch]$Standalone,          # also build the retired strata-q4-lite.exe: no 0.2.34 package holds that program
    [switch]$DryRun
)
. (Join-Path $PSScriptRoot 'paths.ps1')
if (-not $ProfileDir) { $ProfileDir = Join-Path $ProfileRoot 'q4lite\main' }
if ($Standalone -and -not $SoloProfileDir) { $SoloProfileDir = $ProfileDir }

$ErrorActionPreference = 'Continue'
$VS   = 'C:\Program Files\Microsoft Visual Studio\18\Community'
# ROCM_ROOT is set by paths.ps1
$ROCM = $env:ROCM_ROOT
$SRC  = (Join-Path $RepoRoot 'engine')
$SRCQ = Join-Path $SRC 'src\q4lite'
$BIN  = (Join-Path $Work 'build-hip-q4lite')          # the standalone program (engine/src/q4lite)
$BINM = (Join-Path $Work 'build-hip-q4lite-main')     # the main engine at the q4_lite geometry

if ($Stage -eq 2 -and -not $ProfData) { $ProfData = Join-Path $ProfileDir 'combined.profdata' }

# The version both programs will report, read the way src/q4lite/CMakeLists.txt reads it (one version, one place).
$cmakeTop = Get-Content (Join-Path $SRC 'CMakeLists.txt') -Raw
$vm = [regex]::Match($cmakeTop, '(?m)^project\(strata VERSION (\d+\.\d+\.\d+(?:\.\d+)?)')
if (-not $vm.Success) { Write-Error "no 'project(strata VERSION ...)' in engine/CMakeLists.txt"; exit 1 }
$Version = $vm.Groups[1].Value

Write-Output "q4_lite shape engine, stage $Stage"
Write-Output "  version   : $Version   (engine/CMakeLists.txt; every program built here reports it)"
Write-Output "  device    : $Archs"
Write-Output "  entrypoint: $SRC  -> $BINM\strata.exe"
if ($Standalone) { Write-Output "  retired   : $SRCQ -> $BIN\strata-q4-lite.exe (-Standalone)" }
if ($Stage -eq 1) {
    Write-Output "  profiles  : $ProfileDir  (entrypoint, -fprofile-generate)"
    if ($Standalone) { Write-Output "              $SoloProfileDir  (the retired program)" }
}
if ($Stage -eq 2) {
    Write-Output "  profile   : $ProfData  (entrypoint, -fprofile-use)"
    if ($Standalone) { Write-Output "              $SoloProfData  (the retired program)" }
}

if ($Stage -eq 2) {
    if (-not $ProfData -and -not $SoloProfData) {
        Write-Error "no profile for either program - collect them first: .\pgo_q4lite.ps1 -From collect"
        exit 1
    }
    $pairs = @(,@($ProfData, 'entrypoint'))
    if ($Standalone) { $pairs += ,@($SoloProfData, 'retired') }
    foreach ($pair in $pairs) {
        if (-not $pair[0]) { Write-Output ("  {0,-11} : none - that program is built without PGO" -f $pair[1]); continue }
        if (-not (Test-Path $pair[0])) {
            Write-Error "no profile at $($pair[0]) for the $($pair[1]) program - each is profiled against the launch profile that runs it (.\pgo_q4lite.ps1 -From collect)"
            exit 1
        }
        if (-not $DryRun) { Get-Item $pair[0] | ForEach-Object { Write-Output ("  {0,-11} : {1} {2:N0} bytes {3}" -f $pair[1], $_.FullName, $_.Length, $_.LastWriteTime) } }
    }
}

if ($DryRun) {
    Write-Output "dry run: nothing was configured or built"
    Write-Output ("would configure: cmake -G Ninja -S engine -B {0} -DSTRATA_GEOMETRY=q4_lite -DSTRATA_ENABLE_HIP=ON ..." -f $BINM)
    if ($Standalone) { Write-Output ("would configure: cmake -G Ninja -S engine/src/q4lite -B {0} -DQ4LITE_HIP=ON -DQ4LITE_HIP_ARCH={1} ..." -f $BIN, $Archs) }
    $andSolo = if ($Standalone) { " and strata-q4-lite (in $BIN)" } else { '' }
    Write-Output ("would build    : strata (in {0}){1} with -j {2}" -f $BINM, $andSolo, $Jobs)
    exit 0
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

# Forward slashes on every -D path: CMake writes some of them into a .cmake file verbatim, and a Windows path there
# is a syntax error ("Invalid character escape '\U'") on a current CMake (hit 12-06 while adding this script).
$R = $ROCM -replace '\\', '/'

if ($Stage -eq 1) {
    $dirs = @($ProfileDir)
    if ($Standalone) { $dirs += $SoloProfileDir }
    foreach ($dir in $dirs) {
        New-Item -ItemType Directory -Force -Path $dir | Out-Null
        if (-not $KeepProfiles) { Get-ChildItem $dir -Filter '*.profraw' -ErrorAction SilentlyContinue | Remove-Item -Force }
    }
}

$clang = Join-Path $ROCM 'lib/llvm/bin/clang++.exe'
if (-not (Test-Path $clang)) { Write-Error "no clang++ at $clang (ROCm SDK missing: run fetch_rocm.ps1)"; exit 1 }
Write-Output "compiler  : $clang"
Write-Output "            $((& $clang --version | Select-Object -First 1))"

# -march=znver4 is this machine's core (Ryzen 5 7500F, Zen 4); another CPU falls back to -march=native.
$probe = Join-Path $env:TEMP 'strata_q4lite_arch_probe.c'
Set-Content -Path $probe -Value 'int main(void){return 0;}' -Encoding ascii
& $clang -march=znver4 -c -o (Join-Path $env:TEMP 'strata_q4lite_arch_probe.obj') $probe 2>&1 | Out-Null
if ($LASTEXITCODE -ne 0) { $archFlag = '-march=native' } else { $archFlag = '-march=znver4 -mtune=znver4' }
Remove-Item $probe, (Join-Path $env:TEMP 'strata_q4lite_arch_probe.obj') -Force -ErrorAction SilentlyContinue

$base = "-O3 -DNDEBUG $archFlag -funroll-loops -fno-math-errno"
# One host-flag set per program: each is profiled against the launch profile that actually runs it.  The entrypoint -
# the Strata engine at the q4_lite geometry - is what "component:strata-q4-lite" starts; the retired program is what
# "component:strata-q4-lite/strata-q4-lite" started, so their profiles stay separate files.
$hostFMain = $base
$hostFSolo = $base
if ($Stage -eq 1) {
    $hostFMain = "$base -fprofile-generate=$($ProfileDir -replace '\\','/') -fprofile-update=atomic"
    if ($Standalone) { $hostFSolo = "$base -fprofile-generate=$($SoloProfileDir -replace '\\','/') -fprofile-update=atomic" }
}
if ($Stage -eq 2) {
    if ($ProfData) { $hostFMain = "$base -fprofile-use=$($ProfData -replace '\\','/') -Wno-profile-instr-unprofiled -Wno-profile-instr-out-of-date" }
    if ($SoloProfData) { $hostFSolo = "$base -fprofile-use=$($SoloProfData -replace '\\','/') -Wno-profile-instr-unprofiled -Wno-profile-instr-out-of-date" }
}
$hipF = "--rocm-path=$R --rocm-device-lib-path=$R/lib/llvm/amdgcn/bitcode $base"

Write-Output "CXX flags (entrypoint) : $hostFMain"
if ($Standalone) { Write-Output "CXX flags (retired)      : $hostFSolo" }
Write-Output "HIP flags              : $hipF"

function Configure([string]$src, [string]$bin, [string[]]$extra, [string]$flags) {
    $argv = @(
        '-G', 'Ninja', '-S', $src, '-B', $bin,
        '-DCMAKE_BUILD_TYPE=Release',
        "-DCMAKE_C_COMPILER=$R/lib/llvm/bin/clang.exe",
        "-DCMAKE_CXX_COMPILER=$R/lib/llvm/bin/clang++.exe",
        "-DCMAKE_HIP_COMPILER=$R/lib/llvm/bin/clang++.exe",
        "-DCMAKE_HIP_COMPILER_ROCM_ROOT=$R",
        "-DCMAKE_PREFIX_PATH=$R",
        "-DCMAKE_HIP_ARCHITECTURES=$Archs",
        "-DCMAKE_C_FLAGS=$flags",
        "-DCMAKE_CXX_FLAGS=$flags",
        "-DCMAKE_HIP_FLAGS=$hipF"
    ) + $extra
    # Write-Host on purpose: Write-Output would land in the success stream and this function would then return its
    # own log lines to the caller - a "$code" that is an array, and every "$code -ne 0" check true (the trap
    # pgo_full_build.ps1's Say() documents).
    Write-Host "--- configure $bin"
    Write-Host "    cmake $($argv -join ' ')"
    & cmake @argv 2>&1 | ForEach-Object { Write-Host "    $_" }
    return [int]$LASTEXITCODE
}

# The main engine at the q4_lite geometry: what shape_build.sh does for the release (SHAPE=q4_lite -> -DSTRATA_GEOMETRY).
# The geometry also switches on the looped-core adapter (STRATA_WITH_LOOP) and __kv fp8 - cmake/strata_geometry.cmake.
$mainExtra = @(
    '-DSTRATA_GEOMETRY=q4_lite',
    '-DSTRATA_ENABLE_HIP=ON',
    '-DSTRATA_ENABLE_CUDA=OFF',
    '-DSTRATA_BUILD_TESTS=OFF',
    '-DSTRATA_BUILD_SPLIT=OFF',      # the shape package carries no strata-device.exe: the standalone program has its own decode
    '-DSTRATA_NATIVE_EXPERTS=ON',
    '-DSTRATA_PORTABLE=OFF'
)
$code = Configure $SRC $BINM $mainExtra $hostFMain
if ($code -ne 0) { Write-Error "configure of the main engine (q4_lite geometry) failed (exit $code)"; exit $code }

# The retired second program, and only with -Standalone.  Q4LITE_VENDORED_ZSTD: the package ships no libzstd, and
# the reader must not need one.
if ($Standalone) {
    $soloExtra = @(
        '-DQ4LITE_HIP=ON',
        "-DQ4LITE_HIP_ARCH=$Archs",
        '-DQ4LITE_VENDORED_ZSTD=ON'
    )
    $code = Configure $SRCQ $BIN $soloExtra $hostFSolo
    if ($code -ne 0) { Write-Error "configure of the standalone q4_lite engine failed (exit $code)"; exit $code }
}

function NinjaCount([string]$path, [string]$pattern) {
    if (-not $path -or -not (Test-Path $path)) { return '(not configured)' }
    return @(Select-String -Path $path -Pattern $pattern).Count
}
$ninjaM = Join-Path $BINM 'build.ninja'
$ninjaS = if ($Standalone) { Join-Path $BIN 'build.ninja' } else { '' }
if ($Stage -eq 1) {
    Write-Output "ninja lines carrying -fprofile-generate : entrypoint $(NinjaCount $ninjaM 'fprofile-generate'), retired $(NinjaCount $ninjaS 'fprofile-generate')"
    $badM = @(Select-String -Path $ninjaM -Pattern '\.cu\.obj' | Where-Object { $_.Line -match 'fprofile-generate' }).Count
    $badS = if ($ninjaS -and (Test-Path $ninjaS)) { @(Select-String -Path $ninjaS -Pattern '\.cu\.obj' | Where-Object { $_.Line -match 'fprofile-generate' }).Count } else { '(not configured)' }
    Write-Output ".cu.obj rules wrongly instrumented     : entrypoint $badM, retired $badS"
}
if ($Stage -eq 2) {
    # A stage-1 leftover in a cache dir would poison this arm: say it out loud rather than trusting it.
    Write-Output "ninja lines carrying -fprofile-use      : entrypoint $(NinjaCount $ninjaM 'fprofile-use'), retired $(NinjaCount $ninjaS 'fprofile-use')"
    Write-Output "ninja lines carrying -fprofile-generate : entrypoint $(NinjaCount $ninjaM 'fprofile-generate') (expected 0)"
}

Write-Output "--- building strata (main engine, q4_lite geometry)"
& cmake --build $BINM --target strata -j $Jobs
if ($LASTEXITCODE -ne 0) { Write-Error "build of strata failed (exit $LASTEXITCODE)"; exit $LASTEXITCODE }

if ($Standalone) {
    Write-Output "--- building strata-q4-lite (the retired program)"
    & cmake --build $BIN --target strata-q4-lite -j $Jobs
    if ($LASTEXITCODE -ne 0) { Write-Error "build of strata-q4-lite failed (exit $LASTEXITCODE)"; exit $LASTEXITCODE }
}

# The ROCm runtime DLLs, as every other arm does: the programs have to run outside the SDK tree (the package puts
# them beside the exe, the probe runs them from the build folder).
foreach ($dir in @($BINM, $BIN)) {
    if (-not (Test-Path $dir)) { continue }
    foreach ($f in Get-ChildItem (Join-Path $Work 'build-hip') -Filter '*.dll' -ErrorAction SilentlyContinue) {
        Copy-Item $f.FullName $dir -Force
    }
}

# An instrumented build writes a .profraw even for --version: route those away from the profile directory, exactly
# like pgo_full_build.ps1's VersionProbe, so argument-parsing samples never reach the merge.
$ignore = Join-Path $Work 'pgo-profiles\probe-ignore'
New-Item -ItemType Directory -Force -Path $ignore | Out-Null
if ($Stage -eq 1) { $env:LLVM_PROFILE_FILE = ((Join-Path $ignore 'q4lite-version-%p.profraw') -replace '\\','/') }

$exeM = Join-Path $BINM 'strata.exe'
$exeS = Join-Path $BIN 'strata-q4-lite.exe'
if (-not (Test-Path $exeM)) { Write-Error "no $exeM after a successful build"; exit 1 }
if ($Standalone -and -not (Test-Path $exeS)) { Write-Error "no $exeS after a successful build"; exit 1 }

# The entrypoint has to answer the shape (`strata --geometry` = q4_lite - the check shape_build.sh makes for the
# release) and the retired program has to say its own name.
Push-Location $BINM
$geo = (& $exeM --geometry 2>&1 | Select-Object -First 1)
$verM = (& $exeM --version 2>&1 | Select-Object -First 1)
Pop-Location
$verS = ''
if ($Standalone) {
    Push-Location $BIN
    $verS = (& $exeS --version 2>&1 | Select-Object -First 1)
    Pop-Location
}
if ($Stage -eq 1) { Remove-Item Env:LLVM_PROFILE_FILE -ErrorAction SilentlyContinue }

$built = @(,@('strata', $exeM))
if ($Standalone) { $built += ,@('strata-q4-lite', $exeS) }
foreach ($pair in $built) {
    Get-Item $pair[1] | ForEach-Object { Write-Output ("built {0,-15} {1:N0} bytes  {2}" -f $pair[0], $_.Length, $_.LastWriteTime) }
}
Write-Output "strata --geometry : $geo"
Write-Output "strata --version  : $verM"
if ($Standalone) { Write-Output "strata-q4-lite    : $verS" }

if ($geo -ne 'q4_lite') { Write-Error "the entrypoint answers --geometry '$geo', not q4_lite - the package's entrypoint would be refused by shape_engine's start check"; exit 1 }
if ($verM -notmatch [regex]::Escape($Version)) { Write-Error "strata.exe says '$verM', expected $Version"; exit 1 }
if ($Standalone -and ($verS -notmatch [regex]::Escape($Version) -or $verS -notmatch 'strata-q4-lite')) { Write-Error "strata-q4-lite.exe says '$verS', expected 'strata-q4-lite $Version'"; exit 1 }

if ($Stage -eq 1) {
    $n = @(Get-ChildItem $ProfileDir -Filter '*.profraw' -ErrorAction SilentlyContinue).Count
    Write-Output "profraw so far: entrypoint $n in $ProfileDir"
    if ($Standalone) {
        $n2 = @(Get-ChildItem $SoloProfileDir -Filter '*.profraw' -ErrorAction SilentlyContinue).Count
        Write-Output "               retired    $n2 in $SoloProfileDir"
    }
}
Write-Output ""
Write-Output "Next: -Stage 0 (or -Stage 2 with a q4_lite profile) then .\add_local_shape_build.ps1"
exit 0
