<#
pgo_q4lite.ps1 -- one pass of the profile-guided build of the q4_lite shape engine (Qwen4-35B-A3B), end to end.

  .\pgo_q4lite.ps1                        # the whole thing, build number .37 (pinned): the shape's one program
  .\pgo_q4lite.ps1 -BuildNumber 38        # next arm
  .\pgo_q4lite.ps1 -From collect          # resume: stage 1 is built and packaged
  .\pgo_q4lite.ps1 -Standalone            # also build the retired strata-q4-lite.exe (no 0.2.34 package holds it)
  .\pgo_q4lite.ps1 -DryRun                # preflight and the plan only: builds nothing, stops nothing

Why a script of its own.  The q4_lite engine is not the same code as the Strata engine: it is the Strata engine
compiled at the q4_lite geometry (-DSTRATA_GEOMETRY=q4_lite), and a profile collected from the Flash-Next geometry
says nothing about it.  Its profile therefore needs its own collection run, on a model of that shape.

ONE PROGRAM since 0.2.34.  A Qwen4 model of the q4_lite shape has a component of its own, `strata-q4-lite`
(terminal/strata_control/shape_engine.py), and since the one-engine decision that component holds ONE program - the
AMD cards included (owner 2026-12-16, release 0.2.34: "remove the lite engine, transition all from lite engine to the
main one"):

  <package>\strata.exe   the Strata engine at the q4_lite geometry: the manifest's entrypoint, and the program every
                         Qwen4 build runs on.  "exe": "component:strata-q4-lite" resolves to it (qwen4_family.
                         GGUF_PROGRAM = "strata"), which is what this machine's Qwen4 profiles name: qw4q2
                         (GSQ-RCO IQ2_S GGUF pack) and qw4u (UD-Q8_K_XL).  Its process is
                         …\0.1.84.37-…-hip-local\strata.exe and its log carries the Strata engine's lines.
  strata-q4-lite.exe     was the package's second program (engine/src/q4lite, a standalone executable).  No 0.2.34
                         package carries it: package_engine.Q4LITE_PACKAGE_BACKENDS is empty and a q4_lite package
                         that holds it is refused ("every Qwen4 .strata tier runs on `strata`"); a saved run config
                         that still names it is moved to the entrypoint before the start (qwen4_family).  So this
                         script builds, collects for and installs the ENTRYPOINT ONLY.  -Standalone brings the retired
                         program back - its own build folder, its own collection arm, its own entry in the package -
                         for a run against an older package.

TWO collection arms.  Both arms sample strata.exe - qw4q2 and qw4u both resolve to the entrypoint, and only the
entrypoint accepts their --pack args - and their merged profiles are combined into the one -ProfData the strata.exe
build reads.  -Config / -SoloConfig name the two arms; their defaults come from paths.ps1's $CollectShapeCfgs, i.e.
the user's order qw38 / qw4q2 / qw4u with the profiles that do not fit this geometry dropped (qw38 is a flash_next
model), so qw4q2 collects first and qw4u second, and a collection never silently follows a newer profile.
-StandaloneConfig with -Standalone adds the retired program's own arm.

What it does, in order:
  version   engine/CMakeLists.txt keeps its first three version numbers, the fourth becomes -BuildNumber (the shape
            build reads that one line)
  shape1    build_hip_q4lite.ps1 -Stage 1: the entrypoint instrumented (-fprofile-generate), host flags -march=znver4,
            gfx1101.  -Standalone instruments the retired second program in its own build folder too.
  shapepkg1 add_local_shape_build.ps1: that build goes into the shape's engine folder as a -local package, so the
            samples are collected from an instance that has the ROCm runtime and the Tensile data beside it (a build
            folder has neither, and a HIP engine without them dies at GPU init)
  collect   pgo_agent_probe.py drives the packaged program once per arm: ONE GEN whose prompt is the
            whole tools/hip-local/test_novel.md (2000 new tokens - a long prefill and a long decode, like a real
            long-document turn), read to DONE, then QUIT - the exit is what writes the .profraw.
            -PromptFile '' uses the older four short story prompts; -MaxNew changes the 2000
  merge     pgo_merge.ps1 per arm: the .profraw files -> that arm's combined.profdata; the two entrypoint arms are
            then merged again into the one profile the strata.exe build reads
  shape2    build_hip_q4lite.ps1 -Stage 2 -ProfData <the entrypoint's combined profile>: the optimized program
  install   the stage-1 package of that version is removed and the stage-2 build added in its place, AS THE SHAPE'S
            PINNED ENGINE (add_local_shape_build.ps1 -Use): a local package is never picked by itself
            (engine_component.resolve, #5114), so without that pin the optimized program would sit there unused

Note what PGO can and cannot cover here: a profile describes the prompts that were collected, on that model and this
card.  Collect with the setup you actually serve - the defaults do, because they read the served run configs.

Serving IS stopped before the collections (one RX 7800 XT, 16 GB: only one engine fits) and only restarted with
-RestartServe -Preset <preset> (default: the name of the first arm's profile, qw4q2 here).  Nothing else
about the running system is changed; the pin that install writes is what makes the stage-2 package the one every
later start of that model picks up, and -Unpin on add_local_shape_build.ps1 puts the official package back.

So this one script is build (instrumented, then optimized) + deploy (packaged into the shape's engine folder) +
activate (pinned, and serving restarted with -RestartServe).  The only step it cannot do is the first
measurement: the optimization only pays off after you have checked it on your own prompts.
#>
param(
    [int]$BuildNumber = 37,
    [string]$Config = '',        # strata.exe arm 1 (default: paths.ps1's first q4_lite profile - qw4q2.json, the IQ2_S model)
    [string]$SoloConfig = '',    # strata.exe arm 2 (default: the next one in that list - qw4u.json, the UD-Q8_K_XL model)
    [string]$StandaloneConfig = '', # the retired strata-q4-lite.exe: its own arm (used with -Standalone)
    [switch]$Standalone,         # also build / collect / install the retired second program (no 0.2.34 package holds it)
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
$MainProfileDir = Join-Path $ProfileRootQ 'main'      # arm 1: strata.exe with the first fitting profile (qw4q2)
# arm 2: strata.exe with the next one in the order (qw4u).  The folder keeps its old name - a -From collect resume,
# a measure- folder from an earlier pass, and the merge lines below all look for it there.
$SoloProfileDir = Join-Path $ProfileRootQ 'solo'
$StandaloneProfileDir = Join-Path $ProfileRootQ 'standalone'  # -Standalone only: the retired program
$Log   = Join-Path $Work "pgo-$Shape-$Stamp.log"

function Say([string]$m) { $l = "{0}  {1}" -f (Get-Date -Format 'HH:mm:ss'), $m; Add-Content -Path $Log -Value $l; Write-Host $l }
function Fail([string]$m) { Say "STOP: $m"; Say "log: $Log"; exit 1 }

# ---------- the collection load: ONE request with the whole test_novel.md, 2000 new tokens ----------
# Same load as pgo_full_build.ps1: one long document covers a long prefill and a long decode. -PromptFile ''
# goes back to the built-in -Prompts. Every collection arm gets it, each with its own launch profile.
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

# The collection profiles: paths.ps1's order (user decision 2026-12-19: qw38, then qw4q2, then qw4u), here the q4_lite
# end of it - qw4q2's IQ2_S model collects first, qw4u's UD-Q8_K_XL second.  Not "whatever profile is newest", so a
# collection never drifts.  qw38 is not used here: its model is flash_next, and this engine refuses it at load.
# The retired standalone is collected for only when -Standalone is asked for - no 0.2.34 package holds that program
# (package_engine.Q4LITE_PACKAGE_BACKENDS is empty) and its .strata tier runs on the entrypoint now.
if ($StandaloneConfig -and -not $Standalone) { $Standalone = $true }
if (-not $Config) {
    if ($CollectShapeCfgs.Count -ge 1) {
        $Config = $CollectShapeCfgs[0]
        Say "config         : $(Split-Path $Config -Leaf) (strata.exe, first q4_lite profile of the collect order)"
    } else {
        $Config = Find-ShapeProfile
        Say "WARN         : no profile of the collect order - using the newest entrypoint profile: $Config"
    }
}
if (-not $SoloConfig) {
    if ($CollectShapeCfgs.Count -ge 2) {
        $SoloConfig = $CollectShapeCfgs[1]
        Say "solo config    : $(Split-Path $SoloConfig -Leaf) (strata.exe, second q4_lite profile of the collect order)"
    } else {
        $SoloConfig = ''
        Say "solo config    : none - this pass collects with one arm only"
    }
}
if ($Standalone) {
    if (-not $StandaloneConfig) {
        $pinned = Join-Path $StrataRoot 'launch\qw4b.json'
        if (Test-Path $pinned) { $StandaloneConfig = $pinned; Say "standalone cfg : pinned qw4b.json (the retired strata-q4-lite.exe, the Balanced model)" }
        else { $StandaloneConfig = Find-ShapeProfile -Standalone; Say "WARN         : no profile names the standalone program - using the newest one that does: $StandaloneConfig" }
    }
    if (-not $StandaloneConfig) { Say "standalone cfg : none found - -Standalone builds that program without PGO" }
}
foreach ($c in @($Config, $SoloConfig, $StandaloneConfig)) { if ($c -and -not (Test-Path $c)) { Fail "no launch profile at $c" } }
if (-not $Config -and -not $StandaloneConfig) {
    Fail @"
no launch profile of a $Shape model was found under $StrataRoot\launch.
  strata.exe         is started by "exe": "component:strata-q4-lite"                 - pass -Config / -SoloConfig
  strata-q4-lite.exe is started by "exe": "component:strata-q4-lite/strata-q4-lite" - pass -Standalone with -StandaloneConfig
Set one up with `strata launch --family qwen --model <the model>, or name an existing profile of each kind.
"@
}

# The arms.  Both entrypoint arms sample strata.exe and their merged profiles are combined into the one -ProfData the
# strata.exe build reads; -Standalone adds the retired program's own arm and its own -SoloProfData.  An arm without a
# profile collects nothing, and that program is built without PGO.
# pgo_merge.ps1 (-ProfileDir <Run>) writes combined.profdata INSIDE that folder, so the file to hand to stage 2 is
# <Run>\combined.profdata - not one level up, where nothing is written.
$mainRun = Join-Path $MainProfileDir 'agent-run'
$soloRun = Join-Path $SoloProfileDir 'agent-run'
$standaloneRun = Join-Path $StandaloneProfileDir 'agent-run'
$arms = @(
    [pscustomobject]@{ Name = 'main'; Program = 'strata.exe'; Config = $Config;
                       Dir = $MainProfileDir; Run = $mainRun; ProfData = (Join-Path $mainRun 'combined.profdata') }
)
if ($SoloConfig) {
    $arms += [pscustomobject]@{ Name = 'solo'; Program = 'strata.exe'; Config = $SoloConfig;
                                Dir = $SoloProfileDir; Run = $soloRun; ProfData = (Join-Path $soloRun 'combined.profdata') }
}
if ($Standalone) {
    $arms += [pscustomobject]@{ Name = 'standalone'; Program = 'strata-q4-lite.exe'; Config = $StandaloneConfig;
                                Dir = $StandaloneProfileDir; Run = $standaloneRun; ProfData = (Join-Path $standaloneRun 'combined.profdata') }
}

$ctrl = $ControlDir
$Py = if ($ctrl -and (Test-Path (Join-Path $ctrl 'python\python.exe'))) { Join-Path $ctrl 'python\python.exe' } else { 'python' }
Say "engine source   : $Src"
Say "shape           : $Shape  (components\shapes\$Shape\engine)"
foreach ($a in $arms) {
    Say ("{0,-7} profile : {1}" -f $a.Program, $(if ($a.Config) { $a.Config } else { '(none - built without PGO)' }))
}
Say "profile trees   : $((@($arms | ForEach-Object { $_.Dir })) -join '  /  ')"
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

# ---------- 2. stage 1: the entrypoint instrumented (-Standalone adds the retired program, its own folder) ----------
if (Want 'shape1') {
    $argv = @('-Stage', '1', '-ProfileDir', $MainProfileDir)
    if ($Standalone) { $argv += @('-Standalone', '-SoloProfileDir', $StandaloneProfileDir) }
    $code = RunStep 'shape1' "$PSScriptRoot/build_hip_q4lite.ps1" $argv
    if ($code -ne 0) { Fail "stage 1 failed (exit $code)" }
}

# ---------- 3. package stage 1, so the samples come from an instance that can load the model ----------
if (Want 'shapepkg1') {
    $argv = @('-Shape', $Shape, '-Force')
    if ($Standalone) { $argv += '-Standalone' }
    $code = RunStep 'shapepkg1' "$PSScriptRoot/add_local_shape_build.ps1" $argv
    if ($code -ne 0) { Fail "packaging stage 1 failed (exit $code)" }
    if (-not (Test-Path (Join-Path $PkgDir 'strata.exe'))) { Fail "expected $PkgDir\strata.exe after packaging" }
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
        # A sample left in this arm's folder from an earlier pass enters this arm's merge: on 12-17 the solo folder
        # held a retired program's .profraw, and a merge with it describes a program this build does not contain.
        # Each arm is re-collected in a -From collect resume anyway, so the folder is emptied before it runs.
        $old = @(Get-ChildItem $a.Run -File -ErrorAction SilentlyContinue | Where-Object { $_.Extension -in '.profraw', '.profdata' })
        if ($old.Count) {
            $old | Remove-Item -Force
            Say ("  clearing {0} sample file(s) from {1}" -f $old.Count, $a.Run)
        }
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

# ---------- 5. merge each arm's profile, then build the optimized program ----------
if (Want 'merge') {
    foreach ($a in $arms) {
        if (-not $a.Config) { continue }
        $code = RunStep "merge-$($a.Name)" "$PSScriptRoot/pgo_merge.ps1" @('-ProfileDir', $a.Run, '-Top', '12')
        if ($code -ne 0) { Fail "merge of $($a.Program) failed (exit $code)" }
        if (-not (Test-Path $a.ProfData)) { Fail "merge wrote no $($a.ProfData)" }
    }
    # Both entrypoint arms sample strata.exe: combine their merged profiles into the one -ProfData the strata.exe
    # build reads.  A -Standalone arm keeps its own profile for that program's -SoloProfData.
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
    $argv = @('-Stage', '2', '-ProfileDir', $MainProfileDir)
    $mainPd = @($arms | Where-Object { $_.Name -eq 'main' })[0].ProfData
    $strataPd = Join-Path $MainProfileDir 'agent-run\strata-combined.profdata'
    $usePd = if (Test-Path $strataPd) { $strataPd } elseif ($Config -and (Test-Path $mainPd)) { $mainPd } else { $null }
    if ($usePd) { $argv += @('-ProfData', $usePd) }
    if ($Standalone) {
        $argv += @('-Standalone', '-SoloProfileDir', $StandaloneProfileDir)
        $standaloneArm = @($arms | Where-Object { $_.Name -eq 'standalone' })
        if ($standaloneArm.Count -and $standaloneArm[0].Config -and (Test-Path $standaloneArm[0].ProfData)) {
            $argv += @('-SoloProfData', $standaloneArm[0].ProfData)
        }
    }
    $code = RunStep 'shape2' "$PSScriptRoot/build_hip_q4lite.ps1" $argv
    if ($code -ne 0) { Fail "stage 2 failed (exit $code) - the stage-1 package is still installed" }
}

# ---------- 6. the version slot now holds the optimized program ----------
if (Want 'install') {
    if (-not (Test-Path "$Work\build-hip-q4lite-main\strata.exe")) {
        Fail "no stage-2 program to install (build it first: .\build_hip_q4lite.ps1 -Stage 2)"
    }
    if ($Standalone -and -not (Test-Path "$Work\build-hip-q4lite\strata-q4-lite.exe")) {
        Fail "-Standalone: no stage-2 strata-q4-lite.exe to install (build it: .\build_hip_q4lite.ps1 -Stage 2 -Standalone)"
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
        $argv = @('-Shape', $Shape, '-Force', '-Use')
        if ($Standalone) { $argv += '-Standalone' }
        $code = RunStep 'install' "$PSScriptRoot/add_local_shape_build.ps1" $argv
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
Say "stage-1 (instrumented): $Work\build-hip-q4lite-main\strata.exe$(if ($Standalone) { '  +  ' + $Work + '\build-hip-q4lite\strata-q4-lite.exe' })"
foreach ($a in $arms) { Say ("profile {0,-15}: {1}" -f $a.Program, $(if (Test-Path $a.ProfData) { $a.ProfData } else { '(none)' })) }
Say "stage-2 (optimized)   : $Work\build-hip-q4lite-main\strata.exe$(if ($Standalone) { '  +  ' + $Work + '\build-hip-q4lite\strata-q4-lite.exe' })"
Say "shape engine slot     : $PkgDir"
Say "use it                : strata launch --preset $(if ($Preset) { $Preset } else { '<the model''s preset>' }) --yes --no-tui --restart   (stops serving first)"
Say "measure it            : $Py $Work\pgo_agent_probe.py --exe $PkgDir\strata.exe --config $Config --expect-no-profiles --profile-dir $MainProfileDir\measure"
Say "log                   : $Log"
exit 0
