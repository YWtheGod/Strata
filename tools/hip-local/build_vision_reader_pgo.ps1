# build_vision_reader_pgo.ps1 - PGO two-stage build of the Strata picture readers (strata-vision CPU, strata-vision-hip gfx1101).
#
# The readers are NOT built by the engine PGO chain (pgo_full_build / build_hip_pgo1/2 build only the `strata` target);
# the shape packages reused a reader copied from the official 0.1.76 base.  This builds both from the current source
# (terminal/tools/vision) for THIS machine, with the same PGO method as the engine:
#
#   cpu1         strata-vision      stage 1: -fprofile-generate, host flags -march=znver4 (Zen 4)
#   cpucollect   drive that reader on the collection picture (both mmprojs) -> .profraw -> combined.profdata
#   cpu2         strata-vision      stage 2: -fprofile-use=combined.profdata, same hardware flags
#   hip1         strata-vision-hip  stage 1: -fprofile-generate on host C/C++ only (vit_gpu.cu stays clean), gfx1101
#   hipcollect   drive that reader with --gpu on the collection picture -> .profraw -> combined.profdata
#   hip2         strata-vision-hip  stage 2: -fprofile-use=combined.profdata, same hardware flags
#
# Collection material: the 4096x4096 ComfyUI character sheet scaled to 768x768, the native image side of both
# mmprojs (clip.vision.image_size=768, patch 16, merge 2 -> align 32 -> 24x24 = 576 image tokens).
# Every run writes logs under <Work>\vision-pgo\ and the python driver prints one summary line per mmproj.
#
#   .\build_vision_reader_pgo.ps1                 # all steps
#   .\build_vision_reader_pgo.ps1 -Step cpu1      # one step (cpu1 | cpucollect | cpu2 | hip1 | hipcollect | hip2)
#   .\build_vision_reader_pgo.ps1 -Step all -DryRun
#
# Non-PGO lane (-NoPgo, added 2026-12-31 for the owner's standing update policy: non-PGO everywhere, vision included):
# no instrumentation, no profile collection/merge, no -fprofile-use.  Same sources, compiler, machine flags and
# outputs as the stage-2 readers, just without profiles; build folders <Work>\vision-pgo\{cpu-nopgo,hip-nopgo}.
#   .\build_vision_reader_pgo.ps1 -NoPgo              # both readers, non-PGO
#   .\build_vision_reader_pgo.ps1 -NoPgo -Step cpu    # only strata-vision.exe
#   .\build_vision_reader_pgo.ps1 -NoPgo -Step hip    # only strata-vision-hip.exe
#   .\build_vision_reader_pgo.ps1 -NoPgo -DryRun
param(
    [string]$Step = 'all',
    [int]$Repeat = 3,
    [int]$Threads = 6,
    [int]$MaxTokens = 1024,
    [switch]$NoPgo,
    [switch]$DryRun
)
. (Join-Path $PSScriptRoot 'paths.ps1')

$ErrorActionPreference = 'Continue'
$VS = 'C:\Program Files\Microsoft Visual Studio\18\Community'
$ROCM = $env:ROCM_ROOT
$ROCMF = $ROCM -replace '\\', '/'
$SRC = Join-Path $RepoRoot 'terminal\tools\vision'
$VRoot = Join-Path $Work 'vision-pgo'
$CollectDir = Join-Path $VRoot 'collect'
$Image = Join-Path $CollectDir 'dsh_char_sheet_768.png'
$RunDir = Join-Path $VRoot 'run'
$ProfCpu = Join-Path $VRoot 'profiles\cpu'
$ProfHip = Join-Path $VRoot 'profiles\hip'
$Cpu1 = Join-Path $VRoot 'cpu1'
$Cpu2 = Join-Path $VRoot 'cpu2'
$Hip1 = Join-Path $VRoot 'hip1'
$Hip2 = Join-Path $VRoot 'hip2'
$CpuNp = Join-Path $VRoot 'cpu-nopgo'
$HipNp = Join-Path $VRoot 'hip-nopgo'
$ProfTool = Join-Path $ROCM 'lib\llvm\bin\llvm-profdata.exe'
$CollectPy = Join-Path $PSScriptRoot 'vision_collect.py'
$MmFlash = 'D:\Models\Strata-data\models\mmproj-Qwen3.8-Flash-Next-BF16.gguf'
$MmQwen4 = 'D:\Models\Strata-data\models\qwen4-35b-a3b\mmproj-BF16.gguf'
$base = '-O3 -DNDEBUG -march=znver4 -mtune=znver4 -funroll-loops -fno-math-errno'

function Say([string]$m) { Write-Host $m }
function Fail([string]$m) { Write-Host "STOP: $m"; exit 1 }

if (-not (Test-Path $Image)) { Fail "collection picture missing: $Image (copy the ComfyUI PNG and scale it to 768x768 there)" }
foreach ($m in @($MmFlash, $MmQwen4)) { if (-not (Test-Path $m)) { Fail "mmproj missing: $m" } }
$vcvars = Join-Path $VS 'VC\Auxiliary\Build\vcvars64.bat'
if (-not (Test-Path $vcvars)) { Fail "vcvars not found: $vcvars" }
$Python = if ($ControlPy -and (Test-Path $ControlPy)) { $ControlPy } else { $LocalPython }
if (-not $Python) { Fail 'no python found (Control python or python on PATH)' }

# The one rocm\bin the HIP reader needs at run time (amdhip64_7.dll / libhipblaslt.dll are load-time imports,
# hipblas.dll is delay-loaded): the pinned local shape package's.  A package folder is never modified here.
$RocmBin = Get-ChildItem (Join-Path $StrataRoot 'components\shapes\q4_lite\engine') -Directory -ErrorAction SilentlyContinue |
    Sort-Object Name -Descending |
    ForEach-Object { Join-Path $_.FullName 'rocm\bin' } |
    Where-Object { Test-Path (Join-Path $_ 'hipblas.dll') } |
    Select-Object -First 1
if (-not $RocmBin) { $RocmBin = Get-ChildItem (Join-Path $StrataRoot 'components\engine') -Directory -ErrorAction SilentlyContinue |
    Sort-Object Name -Descending | ForEach-Object { Join-Path $_.FullName 'rocm\bin' } |
    Where-Object { Test-Path (Join-Path $_ 'hipblas.dll') } | Select-Object -First 1 }
if (-not $RocmBin) { Fail 'no rocm\bin with hipblas.dll found in the installed engine packages' }

if ($NoPgo) {
    $plan = @(
        ('cpu        configure + build strata-vision (non-PGO, -march=znver4) -> ' + (Join-Path $CpuNp 'bin\strata-vision.exe')),
        ('hip        configure + build strata-vision-hip (non-PGO, gfx1101) -> ' + (Join-Path $HipNp 'bin\strata-vision-hip.exe'))
    )
} else {
    $plan = @(
        ('cpu1       configure + build strata-vision (stage 1: -fprofile-generate, -march=znver4) -> ' + (Join-Path $Cpu1 'bin\strata-vision.exe')),
        ('cpucollect encode ' + $Image + ' with both mmprojs (' + $Repeat + ' repeats, threads ' + $Threads + ', max-tokens ' + $MaxTokens + ') -> ' + $ProfCpu + '\combined.profdata'),
        ('cpu2       configure + build strata-vision (stage 2: -fprofile-use) -> ' + (Join-Path $Cpu2 'bin\strata-vision.exe')),
        ('hip1       configure + build strata-vision-hip (stage 1: -fprofile-generate host, gfx1101) -> ' + (Join-Path $Hip1 'bin\strata-vision-hip.exe')),
        ('hipcollect encode ' + $Image + ' on the GPU with both mmprojs (' + $Repeat + ' repeats, threads ' + $Threads + ', max-tokens ' + $MaxTokens + ') -> ' + $ProfHip + '\combined.profdata'),
        ('hip2       configure + build strata-vision-hip (stage 2: -fprofile-use) -> ' + (Join-Path $Hip2 'bin\strata-vision-hip.exe'))
    )
}
if ($DryRun) {
    Say ("DRY RUN - plan (Step=$Step" + $(if ($NoPgo) { ', non-PGO' } else { ', PGO two-stage' }) + "):")
    $plan | ForEach-Object { Say ('  ' + $_) }
    Say ('  rocm\bin for the GPU reader runs : ' + $RocmBin)
    if (-not $NoPgo) { Say ('  llvm-profdata                     : ' + $ProfTool + ' (' + (Test-Path $ProfTool) + ')') }
    exit 0
}

if ($NoPgo) {
    if ($Step -notin @('all', 'cpu', 'hip')) { Fail "-NoPgo takes -Step all, cpu or hip (got '$Step'; the PGO step names belong to the default lane)" }
    foreach ($d in @($VRoot)) { New-Item -ItemType Directory -Force -Path $d | Out-Null }
} else {
    foreach ($d in @($VRoot, $RunDir, $ProfCpu, $ProfHip)) { New-Item -ItemType Directory -Force -Path $d | Out-Null }
}

# --- toolchain environment (same as build_hip_pgo1.ps1) ------------------------------------------------
cmd /c "`"$vcvars`" >nul 2>&1 && set" | ForEach-Object {
    if ($_ -match '^([^=]+)=(.*)$') { Set-Item -Path "env:$($matches[1])" -Value $matches[2] }
}
$env:HIP_PLATFORM = 'amd'
$env:HIP_PATH = $ROCM
$env:ROCM_PATH = $ROCM
$env:PATH = "$ROCM\bin;$ROCM\lib\llvm\bin;$env:PATH"

function Invoke-CpuBuild([string]$Bin, [string]$ProfileFlag) {
    $hostF = ("$base $ProfileFlag").Trim()
    $cargs = @('-G', 'Ninja', '-S', $SRC, '-B', $Bin,
        '-DCMAKE_BUILD_TYPE=Release',
        "-DCMAKE_C_COMPILER=$ROCMF/lib/llvm/bin/clang.exe",
        "-DCMAKE_CXX_COMPILER=$ROCMF/lib/llvm/bin/clang++.exe",
        "-DCMAKE_PREFIX_PATH=$ROCMF",
        '-DSTRATA_PORTABLE=OFF',
        '-DSTRATA_VISION_CUDA=OFF', '-DSTRATA_VISION_HIP=OFF', '-DSTRATA_VISION_SYCL=OFF',
        "-DCMAKE_C_FLAGS=$hostF",
        "-DCMAKE_CXX_FLAGS=$hostF")
    Say "cmake configure (CPU reader) -> $Bin"
    & cmake @cargs
    if ($LASTEXITCODE -ne 0) { Fail "cmake configure failed for $Bin" }
    Say "build target strata-vision ..."
    & cmake --build $Bin --target strata-vision -j 12
    if ($LASTEXITCODE -ne 0) { Fail "cmake build failed for $Bin" }
    $exe = Join-Path $Bin 'bin\strata-vision.exe'
    if (-not (Test-Path $exe)) { Fail "build succeeded but $exe is missing" }
    Get-Item $exe | ForEach-Object { Say ("built {0}  {1:N0} bytes  {2}" -f $_.FullName, $_.Length, $_.LastWriteTime) }
}

function Invoke-HipBuild([string]$Bin, [string]$HostFlag) {
    $hostF = ("$base $HostFlag").Trim()
    $hipF = "--rocm-path=$ROCMF --rocm-device-lib-path=$ROCMF/lib/llvm/amdgcn/bitcode $base"
    $cargs = @('-G', 'Ninja', '-S', $SRC, '-B', $Bin,
        '-DCMAKE_BUILD_TYPE=Release',
        "-DCMAKE_C_COMPILER=$ROCMF/lib/llvm/bin/clang.exe",
        "-DCMAKE_CXX_COMPILER=$ROCMF/lib/llvm/bin/clang++.exe",
        "-DCMAKE_HIP_COMPILER=$ROCMF/lib/llvm/bin/clang++.exe",
        "-DCMAKE_HIP_COMPILER_ROCM_ROOT=$ROCMF",
        "-DCMAKE_PREFIX_PATH=$ROCMF",
        '-DCMAKE_HIP_ARCHITECTURES=gfx1101',
        '-DSTRATA_PORTABLE=OFF',
        '-DSTRATA_VISION_HIP=ON',
        '-DSTRATA_VISION_HIP_ARCHS=gfx1101',
        '-DSTRATA_VISION_CUDA=OFF', '-DSTRATA_VISION_SYCL=OFF',
        "-DCMAKE_C_FLAGS=$hostF",
        "-DCMAKE_CXX_FLAGS=$hostF",
        "-DCMAKE_HIP_FLAGS=$hipF")
    Say "cmake configure (HIP reader) -> $Bin"
    & cmake @cargs
    if ($LASTEXITCODE -ne 0) { Fail "cmake configure failed for $Bin" }
    Say "build target strata-vision (HIP -> strata-vision-hip.exe) ..."
    & cmake --build $Bin --target strata-vision -j 12
    if ($LASTEXITCODE -ne 0) { Fail "cmake build failed for $Bin" }
    $exe = Join-Path $Bin 'bin\strata-vision-hip.exe'
    if (-not (Test-Path $exe)) { Fail "build succeeded but $exe is missing" }
    Get-Item $exe | ForEach-Object { Say ("built {0}  {1:N0} bytes  {2}" -f $_.FullName, $_.Length, $_.LastWriteTime) }
}

function Invoke-Collect([string]$Kind, [string]$Exe, [string]$ProfileDir, [bool]$Gpu) {
    New-Item -ItemType Directory -Force -Path $ProfileDir | Out-Null
    Get-ChildItem $ProfileDir -Filter '*.profraw' -ErrorAction SilentlyContinue | Remove-Item -Force
    $mmprojs = @(@{ Name = 'flashnext'; Path = $MmFlash }, @{ Name = 'qwen4'; Path = $MmQwen4 })
    foreach ($m in $mmprojs) {
        $out = Join-Path $RunDir ("$Kind-$($m.Name).sve")
        $cargs = @($CollectPy, '--exe', $Exe, '--mmproj', $m.Path, '--image', $Image, '--out', $out,
            '--repeat', "$Repeat", '--threads', "$Threads", '--max-tokens', "$MaxTokens", '--label', "$Kind-$($m.Name)",
            '--env', ("LLVM_PROFILE_FILE={0}/{1}-{2}-%p.profraw" -f ($ProfileDir -replace '\\', '/'), $Kind, $m.Name))
        if ($Gpu) { $cargs += '--gpu' }
        if ($Gpu) { $cargs += @('--rocm-bin', $RocmBin) }
        & $Python @cargs
        if ($LASTEXITCODE -ne 0) { Fail "collection failed for $Kind / $($m.Name) (see $out.stderr.log)" }
    }
    $raw = @(Get-ChildItem $ProfileDir -Filter '*.profraw' -ErrorAction SilentlyContinue)
    if ($raw.Count -eq 0) { Fail "no .profraw was written to $ProfileDir (is the stage-1 exe the instrumented one?)" }
    $bytes = ($raw | Measure-Object Length -Sum).Sum
    Say ("profraw: {0} file(s), {1:N0} bytes" -f $raw.Count, $bytes)
    $pd = Join-Path $ProfileDir 'combined.profdata'
    & $ProfTool merge -sparse "-output=$pd" @($raw.FullName)
    if ($LASTEXITCODE -ne 0) { Fail "llvm-profdata merge failed" }
    if (-not (Test-Path $pd) -or (Get-Item $pd).Length -eq 0) { Fail "merge wrote no usable $pd" }
    Get-Item $pd | ForEach-Object { Say ("combined.profdata: {0:N0} bytes  {1}" -f $_.Length, $_.FullName) }
}

function Get-Step([string]$Name) { return ($Step -eq 'all' -or $Step -eq $Name) }

if ($NoPgo) {
    # The owner's standing lane (2026-12-31): both readers built from this checkout with no instrumentation and no profile data.
    if (Get-Step 'cpu') {
        Invoke-CpuBuild $CpuNp ''
        $ninja = Join-Path $CpuNp 'build.ninja'
        Say ("non-PGO check: -fprofile-generate lines={0}  -fprofile-use lines={1}" -f (Select-String -Path $ninja -Pattern 'fprofile-generate').Count, (Select-String -Path $ninja -Pattern 'fprofile-use').Count)
    }
    if (Get-Step 'hip') {
        Invoke-HipBuild $HipNp ''
        $ninja = Join-Path $HipNp 'build.ninja'
        Say ("non-PGO check: -fprofile-generate lines={0}  -fprofile-use lines={1}" -f (Select-String -Path $ninja -Pattern 'fprofile-generate').Count, (Select-String -Path $ninja -Pattern 'fprofile-use').Count)
    }
    Say 'DONE (non-PGO: no profile was generated, collected or used)'
    exit 0
}

if (Get-Step 'cpu1') {
    $pg = '-fprofile-generate=' + ($ProfCpu -replace '\\', '/') + ' -fprofile-update=atomic'
    Get-ChildItem $ProfCpu -Filter '*.profraw' -ErrorAction SilentlyContinue | Remove-Item -Force
    Invoke-CpuBuild $Cpu1 $pg
    $ninja = Join-Path $Cpu1 'build.ninja'
    Say ("ninja lines carrying -fprofile-generate: {0}" -f (Select-String -Path $ninja -Pattern 'fprofile-generate').Count)
}
if (Get-Step 'cpucollect') {
    Invoke-Collect 'cpu' (Join-Path $Cpu1 'bin\strata-vision.exe') $ProfCpu $false
}
if (Get-Step 'cpu2') {
    $pd = Join-Path $ProfCpu 'combined.profdata'
    if (-not (Test-Path $pd)) { Fail "no profile at $pd - run cpucollect first (Step=cpucollect)" }
    $pu = '-fprofile-use=' + ($pd -replace '\\', '/') + ' -Wno-profile-instr-unprofiled -Wno-profile-instr-out-of-date'
    Invoke-CpuBuild $Cpu2 $pu
    $ninja = Join-Path $Cpu2 'build.ninja'
    Say ("ninja lines carrying -fprofile-use: {0}  /  -fprofile-generate: {1}" -f (Select-String -Path $ninja -Pattern 'fprofile-use').Count, (Select-String -Path $ninja -Pattern 'fprofile-generate').Count)
}
if (Get-Step 'hip1') {
    $pg = '-fprofile-generate=' + ($ProfHip -replace '\\', '/') + ' -fprofile-update=atomic'
    Get-ChildItem $ProfHip -Filter '*.profraw' -ErrorAction SilentlyContinue | Remove-Item -Force
    Invoke-HipBuild $Hip1 $pg
    $ninja = Join-Path $Hip1 'build.ninja'
    Say ("ninja lines carrying -fprofile-generate: {0}  /  on .cu rules: {1}" -f (Select-String -Path $ninja -Pattern 'fprofile-generate').Count, @(Select-String -Path $ninja -Pattern 'fprofile-generate' | Where-Object { $_.Line -match 'vit_gpu' }).Count)
}
if (Get-Step 'hipcollect') {
    Invoke-Collect 'hip' (Join-Path $Hip1 'bin\strata-vision-hip.exe') $ProfHip $true
}
if (Get-Step 'hip2') {
    $pd = Join-Path $ProfHip 'combined.profdata'
    if (-not (Test-Path $pd)) { Fail "no profile at $pd - run hipcollect first (Step=hipcollect)" }
    $pu = '-fprofile-use=' + ($pd -replace '\\', '/') + ' -Wno-profile-instr-unprofiled -Wno-profile-instr-out-of-date'
    Invoke-HipBuild $Hip2 $pu
    $ninja = Join-Path $Hip2 'build.ninja'
    Say ("ninja lines carrying -fprofile-use: {0}  /  -fprofile-generate: {1}" -f (Select-String -Path $ninja -Pattern 'fprofile-use').Count, (Select-String -Path $ninja -Pattern 'fprofile-generate').Count)
}
Say 'DONE'
exit 0
