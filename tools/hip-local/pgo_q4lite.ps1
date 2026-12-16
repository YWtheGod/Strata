<#
pgo_q4lite.ps1 -- one pass of the profile-guided build of the q4_lite shape engine (Qwen4-35B-A3B), end to end.

  .\pgo_q4lite.ps1                        # the whole thing, build number .37 (pinned), both programs
  .\pgo_q4lite.ps1 -BuildNumber 38        # next arm
  .\pgo_q4lite.ps1 -From collect          # resume: stage 1 is built and packaged
  .\pgo_q4lite.ps1 -DryRun                # preflight and the plan only: builds nothing, stops nothing

Why a script of its own.  The q4_lite engine is not built from the same program as the Strata engine
(engine/src/q4lite, a standalone executable) and it is not the same code: a profile collected from the Flash-Next
engine says nothing about it.  Its profile therefore needs its own collection run, on a model of that shape.

TWO programs, TWO profiles.  A q4_lite shape package carries two programs, and each is started by a different run
config - measured on this machine 12-06:

  <package>\strata.exe          the engine at the q4_lite geometry - the manifest's entrypoint.  "exe":
                               "component:strata-q4-lite" resolves to it, and that is the profile this machine
                               serves Qwen4 with: qw4u (Qwen4-35B-A3B UD-Q8_K_XL GGUF pack, --vision, 128K).
                               Its process is …\0.1.74-…-hip-rdna3\strata.exe and its log carries the Strata engine's
                               lines ("strata serve: checkpoint pool: …").
  <package>\strata-q4-lite.exe  the standalone program.  "exe": "component:strata-q4-lite/strata-q4-lite" names it -
                               qw4b here (Qwen4-35B-A3B Balanced .strata model, --max-ctx 131072 --kv int8).

THREE collection arms: main (qw4u) and solo (qw4q2) both sample strata.exe (the entrypoint) - qw4u/qw4q2/qw4unc all
resolve to the entrypoint, and only the entrypoint accepts their --pack args - and their merged profiles are
combined into one -ProfData for strata.exe.  The standalone arm (qw4b) samples strata-q4-lite.exe and becomes
-SoloProfData.  -Config / -SoloConfig / -StandaloneConfig set them; the defaults are PINNED to qw4u.json
(UD-Q8_K_XL), qw4q2.json (IQ2_S) and qw4b.json (Balanced), so a collection never silently follows a newer profile.

What it does, in order:
  version   engine/CMakeLists.txt keeps its first three version numbers, the fourth becomes -BuildNumber (both
            programs read that one line, so the pair always agrees)
  shape1    build_hip_q4lite.ps1 -Stage 1: both programs instrumented (-fprofile-generate, one directory each),
            host flags -march=znver4, gfx1101
  shapepkg1 add_local_shape_build.ps1: that build goes into the shape's engine folder as a -local package, so the
            samples are collected from an instance that has the ROCm runtime and the Tensile data beside it (a build
            folder has neither, and a HIP engine without them dies at GPU init)
  collect   pgo_agent_probe.py drives each packaged program with its own launch profile: ONE GEN whose prompt is the
            whole tools/hip-local/test_novel.md (2000 new tokens - a long prefill and a long decode, like a real
            long-document turn), read to DONE, then QUIT - the exit is what writes the .profraw.
            -PromptFile '' uses the older four short story prompts; -MaxNew changes the 2000
  merge     pgo_merge.ps1, once per program: the .profraw files -> that program's combined.profdata
  shape2    build_hip_q4lite.ps1 -Stage 2 -ProfData <entrypoint combined> -SoloProfData <standalone>: the optimized pair
  install   the stage-1 package of that version is removed and the stage-2 build added in its place, AS THE SHAPE'S
            PINNED ENGINE (add_local_shape_build.ps1 -Use): a local package is never picked by itself
            (engine_component.resolve, #5114), so without that pin the optimized pair would sit there unused

Note what PGO can and cannot cover here: a profile describes the prompts that were collected, on that model and this
card.  Collect with the setup you actually serve - the defaults do, because they read the served run configs.

Serving IS stopped before the collections (one RX 7800 XT, 16 GB: only one engine fits) and only restarted with
-RestartServe -Preset <preset> (default: the name of the profile that arm collected with, qw4u here).  Nothing else
about the running system is changed; the pin that install writes is what makes the stage-2 package the one every
later start of that model picks up, and -Unpin on add_local_shape_build.ps1 puts the official package back.

So this one script is build (both programs, instrumented then optimized) + deploy (packaged into the shape's engine
folder) + activate (pinned, and serving restarted with -RestartServe).  The only step it cannot do is the first
measurement: the optimization only pays off after you have checked it on your own prompts.
#>
param(
    [int]$BuildNumber = 37,
    [string]$Config = '',        # strata.exe: the launch profile that starts the entrypoint (pinned default: qw4u.json, the UD-Q8_K_XL model)
    [string]$SoloConfig = '',    # second strata.exe arm: launch profile for the entrypoint (pinned default: qw4q2.json, the IQ2_S model; its exe resolves to the entrypoint)
    [string]$StandaloneConfig = '', # strata-q4-lite.exe: the launch profile that names the standalone program (pinned default: qw4b.json)
    [string]$PromptFile = '',    # the collection is ONE request whose prompt is this whole file
    [string[]]$Prompts = @('请创作一个爱情故事','请创作一个鬼故事','请创作一个武侠故事','请写一段产品介绍文案'),
    [int]$MaxNew = 2000,
    [ValidateSet('all', 'version', 'shape1', 'shapepkg1', 'collect', 'merge', 'shape2', 'install')]
    [string]$From = 'all',
    [switch]$IgnoreSourceDrift,
    [switch]$DryRun,
    [switch]$RestartServe,
    [string]$Preset = '',
    [switch]$KeepStage1Package
)
. (Join-Path $PSScriptRoot 'paths.ps1')

$ErrorActionPreference = 'Continue'
$Stamp = Get-Date -Format 'yyyyMMdd-HHmmss'
$Src   = Join-Path $RepoRoot 'engine'
$Shape = 'q4_lite'
$ShapeLib = Join-Path $StrataRoot "components\shapes\$Shape\engine"
$ProfileRootQ = Join-Path $ProfileRoot $Shape
$MainProfileDir = Join-Path $ProfileRootQ 'main'      # arm main: strata.exe with qw4u
$SoloProfileDir = Join-Path $ProfileRootQ 'solo'      # arm solo: strata.exe with qw4q2
$StandaloneProfileDir = Join-Path $ProfileRootQ 'standalone'  # arm standalone: strata-q4-lite.exe with qw4b
$Log   = Join-Path $Work "pgo-$Shape-$Stamp.log"

function Say([string]$m) { $l = "{0}  {1}" -f (Get-Date -Format 'HH:mm:ss'), $m; Add-Content -Path $Log -Value $l; Write-Host $l }
function Fail([string]$m) { Say "STOP: $m"; Say "log: $Log"; exit 1 }

# ---------- the collection load: ONE request with the whole test_novel.md, 2000 new tokens ----------
# Same load as pgo_full_build.ps1: one long document covers a long prefill and a long decode. -PromptFile ''
# goes back to the built-in -Prompts. Both programs of the shape get it, each with its own launch profile.
$PromptGiven = $PSBoundParameters.ContainsKey('PromptFile')
if (-not $PromptGiven) { $PromptFile = Join-Path $PSScriptRoot 'test_novel.md' }
if ($PromptFile) {
    if (-not (Test-Path $PromptFile)) {
        Fail "no prompt file at '$PromptFile' - fix the path, or pass -PromptFile '' to use the built-in prompts"
    }
    $LoadArgs = @('--prompt-file', $PromptFile)
    $LoadText = "{0} ({1:N0} bytes) as one prompt" -f (Split-Path $PromptFile -Leaf), (Get-Item $PromptFile).Length
} else {
    $LoadArgs = @('--prompts') + $Prompts
    $LoadText = "the built-in prompts: $($Prompts -join ' | ')"
}

# ---------- which launch profile runs which program ----------
# A run config's "exe" is either "component:<id>" - that component's ENTRYPOINT, which for strata-q4-lite is
# strata.exe, the Strata engine at the q4_lite geometry - or "component:<id>/<program>", the standalone program.
# Only the second kind exercises the standalone; only the first exercises the q4_lite-geometry engine.
function Find-ShapeProfile([switch]$Standalone) {
    $launch = Join-Path $StrataRoot 'launch'
    if (-not (Test-Path $launch)) { return '' }
    $all = @(Get-ChildItem $launch -Filter '*.json' -File |
             Where-Object { $_.Name -notlike '*.choices.json' -and $_.Name -notlike '*.tune.json' -and $_.Name -notlike '*.bak*' } |
             ForEach-Object {
                 $j = $null
                 try { $j = Get-Content $_.FullName -Raw | ConvertFrom-Json } catch { }
                 if ($j -and [string]$j.arch -like 'qwen4exp_*') {
                     [pscustomobject]@{ File = $_.FullName; Name = $_.Name; Exe = [string]$j.exe; Model = [string]$j.model_name; Touched = $_.LastWriteTime }
                 }
             })
    # The literal scriptblocks matter: a scriptblock held in a variable and passed to Where-Object does not receive
    # the pipeline object (its $p is $null, so every profile fell out of the list - measured 12-06).
    if ($Standalone) {
        $wanted = @($all | Where-Object { $_.Exe -match 'strata-q4-lite/' } | Sort-Object Touched -Descending)
        $other  = @($all | Where-Object { $_.Exe -notmatch 'strata-q4-lite/' })
        $kind   = 'standalone'
    } else {
        $wanted = @($all | Where-Object { $_.Exe -notmatch 'strata-q4-lite/' } | Sort-Object Touched -Descending)
        $other  = @($all | Where-Object { $_.Exe -match 'strata-q4-lite/' })
        $kind   = 'entrypoint'
    }
    if (-not $wanted) { return '' }
    if ($other) { Say "  ($kind profile: $($wanted[0].Name); other kind, not used here: $(($other | ForEach-Object { $_.Name }) -join ', '))" }
    if ($wanted.Count -gt 1) { Say "  (newer first; also ${kind}: $(($wanted | Select-Object -Skip 1 | ForEach-Object { $_.Name }) -join ', '))" }
    return $wanted[0].File
}

$stages = 'version','shape1','shapepkg1','collect','merge','shape2','install'
$startIdx = if ($From -eq 'all') { 0 } else { [Array]::IndexOf($stages, $From) }
function Want([string]$s) { return ([Array]::IndexOf($stages, $s) -ge $startIdx) }

Say "================ pgo_q4lite ($($stages -join ' > ')) from: $From"

# ---------- preflight ----------
foreach ($need in @("$Src/CMakeLists.txt", (Join-Path $Src 'src\q4lite\CMakeLists.txt'),
                    "$PSScriptRoot/build_hip_q4lite.ps1", "$PSScriptRoot/add_local_shape_build.ps1",
                    "$PSScriptRoot/pgo_merge.ps1", "$PSScriptRoot/pgo_agent_probe.py")) {
    if (-not (Test-Path $need)) { Fail "missing $need" }
}
foreach ($tool in @('cmake','ninja','git','strata')) { if (-not (Get-Command $tool -ErrorAction SilentlyContinue)) { Fail "no $tool on the PATH" } }

# Pinned presets (user decision 12-08; solo arm -> qw4q2 on 12-16; standalone arm -> qw4b on 12-16): the entrypoint
# strata.exe collects with qw4u's UD-Q8_K_XL model and qw4q2's IQ2_S model, the standalone strata-q4-lite.exe with
# qw4b's Balanced .strata model - not "whatever profile is newest", so a collection never drifts.  A missing pinned
# file falls back to the newest profile of that kind and says so.
if (-not $Config) {
    $pinned = Join-Path $StrataRoot 'launch\qw4u.json'
    if (Test-Path $pinned) { $Config = $pinned; Say "config         : pinned qw4u.json (strata.exe, the UD-Q8_K_XL model)" }
    else { $Config = Find-ShapeProfile; Say "WARN         : qw4u.json not found - using the newest entrypoint profile: $Config" }
}
if (-not $SoloConfig) {
    $pinned = Join-Path $StrataRoot 'launch\qw4q2.json'
    if (Test-Path $pinned) { $SoloConfig = $pinned; Say "solo config    : pinned qw4q2.json (strata.exe, the IQ2_S model)" }
    else { $SoloConfig = Find-ShapeProfile; Say "WARN         : qw4q2.json not found - using the newest entrypoint profile: $SoloConfig" }
}
if (-not $StandaloneConfig) {
    $pinned = Join-Path $StrataRoot 'launch\qw4b.json'
    if (Test-Path $pinned) { $StandaloneConfig = $pinned; Say "standalone cfg : pinned qw4b.json (strata-q4-lite.exe, the Balanced model)" }
    else { $StandaloneConfig = Find-ShapeProfile -Standalone; Say "WARN         : qw4b.json not found - using the newest standalone profile: $StandaloneConfig" }
}
foreach ($c in @($Config, $SoloConfig, $StandaloneConfig)) { if ($c -and -not (Test-Path $c)) { Fail "no launch profile at $c" } }
if (-not $Config -and -not $SoloConfig -and -not $StandaloneConfig) {
    Fail @"
no launch profile of a $Shape model was found under $StrataRoot\launch.
  strata.exe         is started by "exe": "component:strata-q4-lite"                 - pass -Config / -SoloConfig
  strata-q4-lite.exe is started by "exe": "component:strata-q4-lite/strata-q4-lite" - pass -StandaloneConfig
Set one up with `strata launch --family qwen --model <the model>, or name an existing profile of each kind.
"@
}

# Three arms.  main (qw4u) and solo (qw4q2) both sample the entrypoint strata.exe and are merged into one -ProfData;
# standalone (qw4b) samples strata-q4-lite.exe and becomes -SoloProfData.  A missing profile leaves that arm without
# a collection, and its program is built without PGO.
# pgo_merge.ps1 (-ProfileDir <Run>) writes combined.profdata INSIDE that folder, so the file to hand to stage 2 is
# <Run>\combined.profdata - not one level up, where nothing is written.
$mainRun = Join-Path $MainProfileDir 'agent-run'
$soloRun = Join-Path $SoloProfileDir 'agent-run'
$standaloneRun = Join-Path $StandaloneProfileDir 'agent-run'
$arms = @(
    [pscustomobject]@{ Name = 'main'; Program = 'strata.exe';         Config = $Config;
                       Dir = $MainProfileDir; Run = $mainRun; ProfData = (Join-Path $mainRun 'combined.profdata') },
    [pscustomobject]@{ Name = 'solo'; Program = 'strata.exe'; Config = $SoloConfig;
                       Dir = $SoloProfileDir; Run = $soloRun; ProfData = (Join-Path $soloRun 'combined.profdata') },
    [pscustomobject]@{ Name = 'standalone'; Program = 'strata-q4-lite.exe'; Config = $StandaloneConfig;
                       Dir = $StandaloneProfileDir; Run = $standaloneRun; ProfData = (Join-Path $standaloneRun 'combined.profdata') }
)

$ctrl = $ControlDir
$Py = if ($ctrl -and (Test-Path (Join-Path $ctrl 'python\python.exe'))) { Join-Path $ctrl 'python\python.exe' } else { 'python' }
Say "engine source   : $Src"
Say "shape           : $Shape  (components\shapes\$Shape\engine)"
foreach ($a in $arms) {
    Say ("{0,-7} profile : {1}" -f $a.Program, $(if ($a.Config) { $a.Config } else { '(none - built without PGO)' }))
}
Say "profile trees   : $MainProfileDir  /  $SoloProfileDir"
Say "python          : $Py"

# ---------- 1. version ----------
$Version = ''
if (Want 'version') {
    $raw = Get-Content (Join-Path $Src 'CMakeLists.txt') -Raw
    $m = [regex]::Match($raw, '(?m)^project\(strata VERSION (\d+\.\d+\.\d+)(?:\.(\d+))?')
    if (-not $m.Success) { Fail "no 'project(strata VERSION x.y.z.n)' in engine/CMakeLists.txt" }
    $Version = "{0}.{1}" -f $m.Groups[1].Value, $BuildNumber
    if ($m.Value.TrimEnd() -ne "project(strata VERSION $Version") {
        if ($DryRun) { Say "version         : DRY RUN - would rewrite to project(strata VERSION $Version)" }
        else {
            $new = [regex]::Replace($raw, '(?m)^project\(strata VERSION \d+\.\d+\.\d+(?:\.\d+)?', "project(strata VERSION $Version")
            [IO.File]::WriteAllText((Join-Path $Src 'CMakeLists.txt'), $new, (New-Object Text.UTF8Encoding($false)))
            Say "version         : $($m.Value.TrimEnd()) -> project(strata VERSION $Version (engine/CMakeLists.txt rewritten))"
        }
    } else { Say "version         : already $Version" }
} else {
    $m = [regex]::Match((Get-Content (Join-Path $Src 'CMakeLists.txt') -Raw), '(?m)^project\(strata VERSION (\d+\.\d+\.\d+(?:\.\d+)?)')
    if (-not $m.Success) { Fail "no version line in engine/CMakeLists.txt" }
    $Version = $m.Groups[1].Value
    Say "version         : skipped, assuming $Version"
}
$Pkg = "$Version-windows-x86_64-hip-local"
$PkgDir = Join-Path $ShapeLib $Pkg
Say "package         : $Pkg"

if ($DryRun) {
    Say "================ dry run: nothing was built, packaged, stopped or started"
    foreach ($a in $arms) {
        Say ("{0,-18}: {1}  (installed: {2})" -f $a.Program, $PkgDir, (Test-Path (Join-Path $PkgDir $a.Program)))
        Say ("{0,-18}: {1} profraw in {2}" -f '', @(Get-ChildItem $a.Run -Filter '*.profraw' -ErrorAction SilentlyContinue).Count, $a.Run)
    }
    Say ("serving now     : {0} engine process(es)" -f @(Get-Process strata,strata-q4-lite -ErrorAction SilentlyContinue).Count)
    Say "would run, in order:"
    foreach ($s in $stages) { Say ("  {0}{1}" -f $s, $(if (Want $s) { '' } else { "  (skipped, -From $From)" })) }
    Say "collect would send: $LoadText at max-new $MaxNew"
    foreach ($a in $arms) { if ($a.Config) { Say ("  {0,-18} <- {1}" -f $a.Program, $a.Config) } }
    exit 0
}

function RunStep([string]$name, [string]$file, [array]$argv) {
    $stepLog = Join-Path $Work ("pgo-{0}-{1}-{2}.log" -f $Shape, $Stamp, $name)
    Say "--- $name : pwsh -File $file $($argv -join ' ')"
    & pwsh -NoProfile -File $file @argv 2>&1 | Tee-Object -FilePath $stepLog | ForEach-Object { Write-Host "    $_" }
    $code = $LASTEXITCODE
    Say "--- $name exit $code (step log: $stepLog)"
    return [int]$code
}

# ---------- 2. stage 1: both programs instrumented, one profile directory each ----------
if (Want 'shape1') {
    $code = RunStep 'shape1' "$PSScriptRoot/build_hip_q4lite.ps1" @('-Stage', '1', '-ProfileDir', $MainProfileDir, '-SoloProfileDir', $StandaloneProfileDir)
    if ($code -ne 0) { Fail "stage 1 failed (exit $code)" }
}

# ---------- 3. package stage 1, so the samples come from instances that can load the model ----------
if (Want 'shapepkg1') {
    $code = RunStep 'shapepkg1' "$PSScriptRoot/add_local_shape_build.ps1" @('-Shape', $Shape, '-Force')
    if ($code -ne 0) { Fail "packaging stage 1 failed (exit $code)" }
    if (-not (Test-Path (Join-Path $PkgDir 'strata-q4-lite.exe'))) { Fail "expected $PkgDir\strata-q4-lite.exe after packaging" }
}

# ---------- 4. the collector loads the model itself: the card must be free ----------
function ServingCount {
    $n = 0
    try { $j = & strata launch --status --output json 2>$null | Out-String | ConvertFrom-Json; $n = @($j.running).Count } catch { }
    return [Math]::Max($n, @(Get-Process strata,strata-q4-lite -ErrorAction SilentlyContinue).Count)
}
if (Want 'collect') {
    if (ServingCount) {
        Say "stopping serving: the collector loads the model by itself and this card (RX 7800 XT, 16 GB) holds one engine"
        & strata launch --stop --output json 2>&1 | ForEach-Object { Write-Host "    $_" }
        for ($i = 0; $i -lt 20; $i++) {
            if (-not (ServingCount)) { Say "  nothing serving after $($i*3)s"; break }
            Start-Sleep -Seconds 3
        }
        if (ServingCount) { Fail "still serving after 60 s - stop it by hand (strata launch --stop) and re-run with -From collect" }
    } else { Say "serving         : nothing is serving" }

    # The engine loads rocblas.dll from rocm\bin beside the package (the top-level folder holds only the three HIP
    # DLLs, as every released HIP package does): put the package's library folders on the path, the way a start does
    # (engine_component.package_lib_dirs -> BUILD.json's lib_dirs).
    $wasPath = $env:PATH
    $env:PATH = (Join-Path $PkgDir 'rocm\bin') + ';' + $PkgDir + ';' + $env:PATH
    foreach ($a in $arms) {
        if (-not $a.Config) { Say "  $($a.Program): no launch profile - no collection for it"; continue }
        New-Item -ItemType Directory -Force -Path $a.Run | Out-Null
        $collectLog = Join-Path $Work ("pgo-{0}-{1}-collect-{2}.log" -f $Shape, $Stamp, $a.Name)
        $probeArgs = @((Join-Path $PSScriptRoot 'pgo_agent_probe.py'), '--exe', (Join-Path $PkgDir $a.Program),
                       '--config', $a.Config, '--profile-dir', $a.Run, '--max-new', "$MaxNew",
                       '--ready-timeout', '2700', '--request-timeout', '1800') + $LoadArgs
        Say "--- collect $($a.Program): $Py $($probeArgs -join ' ')"
        & $Py @probeArgs 2>&1 | Tee-Object -FilePath $collectLog | ForEach-Object { Write-Host "    $_" }
        $code = $LASTEXITCODE
        Say "--- collect $($a.Program) exit $code (log: $collectLog)"
        if ($code -ne 0) {
            $env:PATH = $wasPath
            Fail "collection of $($a.Program) failed (exit $code): no profile for it. The stage-1 package stays installed: fix the reason and re-run with -From collect."
        }
        Get-ChildItem $a.Run -Filter '*.profraw' | ForEach-Object { Say ("  profraw {0}  {1:N0} bytes" -f $_.Name, $_.Length) }
    }
    $env:PATH = $wasPath
}

# ---------- 5. merge each program's own profile, then build the optimized pair ----------
if (Want 'merge') {
    foreach ($a in $arms) {
        if (-not $a.Config) { continue }
        $code = RunStep "merge-$($a.Name)" "$PSScriptRoot/pgo_merge.ps1" @('-ProfileDir', $a.Run, '-Top', '12')
        if ($code -ne 0) { Fail "merge of $($a.Program) failed (exit $code)" }
        if (-not (Test-Path $a.ProfData)) { Fail "merge wrote no $($a.ProfData)" }
    }
    # The entrypoint arms (main qw4u + solo qw4q2) both sample strata.exe: combine their merged profiles into the one
    # -ProfData the strata.exe build reads.  The standalone arm (qw4b) keeps its own profile for -SoloProfData.
    $entryPds = @($arms | Where-Object { $_.Config -and $_.Program -eq 'strata.exe' -and (Test-Path $_.ProfData) } | ForEach-Object { $_.ProfData })
    if ($entryPds.Count -gt 1) {
        $combined = Join-Path $MainProfileDir 'agent-run\strata-combined.profdata'
        $tool = Join-Path $env:ROCM_ROOT 'lib/llvm/bin/llvm-profdata.exe'
        & $tool merge -sparse "-output=$combined" @entryPds 2>&1 | ForEach-Object { Write-Host "    $_" }
        if ($LASTEXITCODE -ne 0 -or -not (Test-Path $combined)) { Fail "merging the arms' profiles for strata.exe failed" }
        Say "combined profile for strata.exe : $combined"
    }
}
if (Want 'shape2') {
    if (-not $IgnoreSourceDrift) {
        # The oldest profile is one DateTime, not a list: @(... | Select-Object -First 1) around a pipeline hands back an
        # array of one, and every "newer than $ref" test then failed with "cannot compare Object[] with DateTime" - so the
        # guard never ran (seen on 2026-12-06).
        $stamps = @($arms | Where-Object { $_.Config -and (Test-Path $_.ProfData) } | ForEach-Object { (Get-Item $_.ProfData).LastWriteTime } | Sort-Object)
        $ref = if ($stamps.Count) { [datetime]$stamps[0] } else { $null }
        if ($ref) {
            $newer = @(Get-ChildItem (Join-Path $Src 'src\q4lite'), (Join-Path $Src 'src\ling32'), (Join-Path $Src 'include') -Recurse -File `
                         -Include '*.cpp','*.hpp','*.cu','*.cuh','*.h','*.c' -ErrorAction SilentlyContinue |
                       Where-Object { $_.LastWriteTime -gt $ref })
            if ($newer.Count) {
                Say "WARN            : $($newer.Count) source file(s) are newer than the oldest profile - it does not describe them"
                $newer | Sort-Object LastWriteTime -Descending | Select-Object -First 5 | ForEach-Object { Say "  $($_.LastWriteTime)  $($_.FullName)" }
                Fail "collect fresh profiles (.\pgo_q4lite.ps1 -From collect) or, when the change cannot matter to the hot paths, re-run with -IgnoreSourceDrift"
            }
        }
    }
    $argv = @('-Stage', '2', '-ProfileDir', $MainProfileDir, '-SoloProfileDir', $StandaloneProfileDir)
    $mainPd = @($arms | Where-Object { $_.Name -eq 'main' })[0].ProfData
    $strataPd = Join-Path $MainProfileDir 'agent-run\strata-combined.profdata'
    $usePd = if (Test-Path $strataPd) { $strataPd } elseif ($Config -and (Test-Path $mainPd)) { $mainPd } else { $null }
    if ($usePd) { $argv += @('-ProfData', $usePd) }
    $standaloneArm = @($arms | Where-Object { $_.Name -eq 'standalone' })[0]
    if ($standaloneArm.Config -and (Test-Path $standaloneArm.ProfData)) { $argv += @('-SoloProfData', $standaloneArm.ProfData) }
    $code = RunStep 'shape2' "$PSScriptRoot/build_hip_q4lite.ps1" $argv
    if ($code -ne 0) { Fail "stage 2 failed (exit $code) - the stage-1 package is still installed" }
}

# ---------- 6. the version slot now holds the optimized pair ----------
if (Want 'install') {
    if (-not (Test-Path "$Work\build-hip-q4lite-main\strata.exe") -or -not (Test-Path "$Work\build-hip-q4lite\strata-q4-lite.exe")) {
        Fail "no stage-2 programs to install (build them first: .\build_hip_q4lite.ps1 -Stage 2)"
    }
    if (Test-Path $PkgDir) {
        if ($KeepStage1Package) {
            Say "keeping the stage-1 package $Pkg; the stage-2 build is therefore NOT installed (two packages cannot share a version). Remove it by hand, then -From install."
        } else {
            Say "removing the stage-1 package of this version so the slot is free: $PkgDir"
            Remove-Item $PkgDir -Recurse -Force
            if (Test-Path $PkgDir) { Fail "$PkgDir is still on disk after remove (a file is locked?)" }
        }
    }
    if (-not $KeepStage1Package) {
        # -Use: a local package is never picked by itself (engine_component.resolve, #5114), so the flow's last step
        # writes the shape's pin - otherwise the stage-2 build would sit there unused.
        $code = RunStep 'install' "$PSScriptRoot/add_local_shape_build.ps1" @('-Shape', $Shape, '-Force', '-Use')
        if ($code -ne 0) { Fail "packaging stage 2 failed (exit $code)" }
        $man = $null
        try { $man = Get-Content (Join-Path $PkgDir 'engine-component.json') -Raw | ConvertFrom-Json } catch { }
        Say "installed       : $PkgDir  (local=$($man.local), archs=$($man.archs -join ','), pinned as the shape's engine)"
    }
}

if ($RestartServe) {
    if (-not $Preset) {
        $p = if ($Config) { $Config } elseif ($SoloConfig) { $SoloConfig } else { $StandaloneConfig }
        $Preset = [System.IO.Path]::GetFileNameWithoutExtension($p)
    }
    Say "restarting preset '$Preset' on the engine package in use"
    & strata launch --preset $Preset --yes --no-tui --restart 2>&1 | ForEach-Object { Write-Host "    $_" }
    Say "  the model load takes minutes: watch it with  strata launch --status"
}

Say "================ done"
Say "stage-1 (instrumented): $Work\build-hip-q4lite\strata-q4-lite.exe  +  $Work\build-hip-q4lite-main\strata.exe"
foreach ($a in $arms) { Say ("profile {0,-15}: {1}" -f $a.Program, $(if (Test-Path $a.ProfData) { $a.ProfData } else { '(none)' })) }
Say "stage-2 (optimized)   : $Work\build-hip-q4lite\strata-q4-lite.exe  +  $Work\build-hip-q4lite-main\strata.exe"
Say "shape engine slot     : $PkgDir"
Say "use it                : strata launch --preset $(if ($Preset) { $Preset } else { '<the model''s preset>' }) --yes --no-tui --restart   (stops serving first)"
Say "measure it            : $Py $Work\pgo_agent_probe.py --exe $PkgDir\strata-q4-lite.exe --config $StandaloneConfig --expect-no-profiles --profile-dir $StandaloneProfileDir\measure"
Say "log                   : $Log"
exit 0
