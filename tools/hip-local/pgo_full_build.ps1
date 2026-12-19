<#
pgo_full_build.ps1 -- one pass of the profile-guided engine build, end to end, on this machine.

  .\pgo_full_build.ps1                        # the whole thing, build number .37 (pinned)
  .\pgo_full_build.ps1 -BuildNumber 38        # next arm
  .\pgo_full_build.ps1 -From collect          # resume: stage 1 is already built and packaged
  .\pgo_full_build.ps1 -Lto                   # stage 2 with ThinLTO on top of the profile (unmeasured)
  .\pgo_full_build.ps1 -DryRun                # preflight and the plan only: writes nothing, builds nothing,
                                              # stops nothing - run this first to check the version and paths
  .\pgo_full_build.ps1 -Shape q4_lite         # also build the Qwen4-35B-A3B engine (its own program and its own
                                              # PGO pass: pgo_q4lite.ps1, run after the stages above)
  .\pgo_full_build.ps1 -PromptFile '' -MaxNew 512   # the older load: four short story prompts

What it does, in order:
  version   engine/CMakeLists.txt keeps its first three version numbers, the fourth becomes -BuildNumber
  stage1    build_hip_pgo1.ps1: instrumented build (-fprofile-generate), host flags -march=znver4, gfx1101
  package1  add_local_build.ps1: that build goes into Strata's engine library as a -local package, so the
            sample is collected from the SAME instance folder you would activate, not from a build folder
  collect   pgo_agent_probe.py: starts the packaged engine the way serve/server.py does (args from
            the launch profile), sends ONE GEN whose prompt is the whole tools/hip-local/test_novel.md, 2000 new
            tokens, reads to DONE, then QUITs and waits for the exit - the exit is what writes the .profraw.
            That is the load a real long-document turn puts on the engine: long prefill, long decode.
            -PromptFile '' uses the older four short story prompts instead; -MaxNew changes the 2000.
  merge     pgo_merge.ps1: the .profraw files -> one combined.profdata
  stage2    build_hip_pgo2.ps1: the optimized build, -fprofile-use, same hardware flags
  install   the stage-1 package of that version is removed and the stage-2 build added in its place

Nothing is activated by this script: it leaves the engine pin as it found it and prints how to switch.
Serving IS stopped (this IQ3_S model alone does not leave room for a second engine on one RX 7800 XT)
and only restarted with -RestartServe.
Hardware targeting is fixed by the build scripts: -march=znver4 -mtune=znver4 -O3 -funroll-loops,
gfx1101 only, STRATA_NATIVE_EXPERTS=ON, STRATA_PORTABLE=OFF.
#>
param(
    [int]$BuildNumber = 37,
    [string]$Config = '',
    [string]$PromptFile = '',        # the collection is ONE request whose prompt is this whole file
    [string[]]$Prompts = @('请创作一个爱情故事','请创作一个鬼故事','请创作一个武侠故事','请写一段产品介绍文案'),
    [int]$MaxNew = 2000,
    [ValidateSet('all','version','stage1','package1','collect','merge','stage2','install','shape')]
    [string]$From = 'all',
    [switch]$Lto,
    [switch]$IgnoreSourceDrift,      # build stage 2 even if engine sources are newer than the profile
    [switch]$DryRun,                 # preflight + the plan, touch nothing (no version write, no build, no serving change)
    [switch]$RestartServe,
    [switch]$KeepStage1Package,     # keep the instrumented package installed instead of replacing it
    # The q4_lite shape engine (Qwen4-35B-A3B) is a different program (engine/src/q4lite) with a different profile, so
    # it cannot share these stages: -Shape q4_lite runs its whole pass (build, package, collect, merge, stage 2,
    # install - pgo_q4lite.ps1) after the Strata engine's. -ShapeFrom / -ShapeConfig are handed to that script.
    [ValidateSet('', 'q4_lite')][string]$Shape = '',
    [string]$ShapeFrom = '',
    [string]$ShapeConfig = '',        # strata.exe arm 1: the launch profile for the entrypoint (qw4q2 here)
    [string]$ShapeSoloConfig = ''     # strata.exe arm 2: the second launch profile for the entrypoint (qw4u here)
)
. (Join-Path $PSScriptRoot 'paths.ps1')
# The Strata engine is built flash_next (STRATA_GEOMETRY unset), so ITS collection profile must be a flash_next
# one: paths.ps1's $CollectCfg, the first of qw38 / qw4q2 / qw4u whose model fits (qw38 here - the DSH-tuned
# Qwen3.8-Flash-Next IQ3_S setup).  A q4_lite-geometry profile (qw4u, arch qwen4exp_q4_lite) names a model the
# flash_next engine refuses at load (strata::geometry_unsupported, engine/include/strata/core/geometry.hpp).
# The q4_lite engine collects with qw4q2 and qw4u in pgo_q4lite.ps1: the two engines never share a collection profile.
# -Config names another profile; $RunCfg (what this machine serves) is only what -RestartServe brings back.
if (-not $Config) { $Config = $CollectCfg }
$Preset = [System.IO.Path]::GetFileNameWithoutExtension($Config)                  # collected with
$ServePreset = [System.IO.Path]::GetFileNameWithoutExtension($RunCfg)             # served again
if ($PSBoundParameters.ContainsKey('Config')) { $ServePreset = $Preset }

$ErrorActionPreference = 'Continue'
$Root  = $Work
$Src   = (Join-Path $RepoRoot 'engine')
$EngDir= Join-Path $env:LOCALAPPDATA 'Strata\components\engine'
$Stamp = Get-Date -Format 'yyyyMMdd-HHmmss'
$Log   = Join-Path $Root "pgo-full-$Stamp.log"
# Write-Host on purpose: Write-Output here would land in the success stream, and a function that
# calls Say would then return its own log lines to the caller - a "$code" that is an array of text,
# which makes every "$code -ne 0" check true and aborts a run that actually succeeded.
function Say([string]$m) { $l = "{0}  {1}" -f (Get-Date -Format 'HH:mm:ss'), $m; Add-Content -Path $Log -Value $l; Write-Host $l }
function Fail([string]$m) { Say "STOP: $m"; Say "log: $Log"; exit 1 }

# The collection profile must match the engine this pass builds: the Strata engine is flash_next geometry, so a
# q4_lite-geometry profile (qw4q2 / qw4u, arch qwen4exp_q4_lite) names a model the flash_next engine refuses at load
# (strata::geometry_unsupported, engine/include/strata/core/geometry.hpp).  Caught here, before the 40-minute
# stage 1, not in the middle of the collection.  The q4_lite engine collects with qw4q2 and qw4u in pgo_q4lite.ps1,
# which selects those profiles itself - the two engines never share a collection profile.
if ($Config -and (Test-Path $Config)) {
    try {
        $cfgArch = [string](Get-Content $Config -Raw | ConvertFrom-Json).arch
        if ($cfgArch -like 'qwen4exp_q4*') {
            Fail "collection profile '$Config' is a q4_lite-geometry profile ($cfgArch) but this pass builds the flash_next Strata engine, which refuses that model at load. Collect the Strata engine with a flash_next profile (qw38); the q4_lite engine collects with qw4q2 (first arm) and qw4u (second), which pgo_q4lite.ps1 pins itself)"
        }
    } catch { }
}

# ---------- the collection load: ONE request with the whole test_novel.md, 2000 new tokens ----------
# One long document is a better sample than four short stories: it covers a long prefill and a long decode,
# which is what a real session does. -PromptFile '' goes back to the built-in -Prompts.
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

$stages = 'version','stage1','package1','collect','merge','stage2','install','shape'
$startIdx = if ($From -eq 'all') { 0 } else { [Array]::IndexOf($stages, $From) }
function Want([string]$s) { return ([Array]::IndexOf($stages, $s) -ge $startIdx) }

Say "================ pgo_full_build ($($stages -join ' > ')) from: $From"
Say "engine source  : $Src"
Say "engine library : $EngDir"
Say "launch profile : $Config"
Say "collect load   : $LoadText, max-new $MaxNew"

# ---------- preflight: fail before a 40-minute build, not in the middle of it ----------
foreach ($need in @("$Src/CMakeLists.txt", $Config, "$PSScriptRoot/build_hip_pgo1.ps1", "$PSScriptRoot/build_hip_pgo2.ps1",
                    "$PSScriptRoot/add_local_build.ps1", "$PSScriptRoot/pgo_merge.ps1", "$PSScriptRoot/pgo_agent_probe.py")) {
    if (-not (Test-Path $need)) { Fail "missing $need" }
}
foreach ($tool in @('cmake','ninja','git','strata')) {
    if (-not (Get-Command $tool -ErrorAction SilentlyContinue)) { Fail "no $tool on the PATH" }
}
$Ctrl = $ControlDir
$Py = if (Test-Path (Join-Path $Ctrl 'python\python.exe')) { Join-Path $Ctrl 'python\python.exe' } else { 'python' }
Say "python         : $Py"
Say "host tuning    : -march=znver4 -mtune=znver4 -O3 -DNDEBUG -funroll-loops; gfx1101; NATIVE_EXPERTS=ON; PORTABLE=OFF"

# ---------- which engine is in use now, so the pin can be put back ----------
function ActiveEngine {
    # The FIRST family only (Qwen): `components engines` also lists the shape engines (shapes/q4_lite),
    # and their pin is a different file with a different value.  Taking the first active row across
    # ALL families made this read the shape pin after a successful switch of the regular engine and
    # report "the pin did not move" (measured 12-08: use 0.1.72-rdna3 ok, status switched, yet this
    # function still answered 0.1.75.37 because the shape family's active row is that same folder).
    try {
        $j = & strata components engines --output json 2>$null | Out-String | ConvertFrom-Json
        $act = @($j.families)[0].engines | Where-Object { $_.active } | Select-Object -First 1
        if ($act) { return $act.folder }
    } catch { }
    return ''
}
function ServingCount {
    # Both signals: a profile the launcher knows about, and a strata.exe that is simply running.
    # The max, because failing to notice a serving engine means two model loads on one card and a
    # collection that dies in the middle of the model load.
    $n = 0
    try { $j = & strata launch --status --output json 2>$null | Out-String | ConvertFrom-Json; $n = @($j.running).Count } catch { }
    return [Math]::Max($n, @(Get-Process strata -ErrorAction SilentlyContinue).Count)
}
$PrevPin = ActiveEngine
Say "engine in use   : $(if ($PrevPin) { $PrevPin } else { '(none pinned: following updates)' })"

function RunStep([string]$name, [string]$file, [array]$argv) {
    $stepLog = Join-Path $Root ("pgo-full-{0}-{1}.log" -f $Stamp, $name)
    Say "--- $name : pwsh -File $file $($argv -join ' ')"
    # Write-Host, and [int] on the return: nothing else may reach the success stream of this function.
    & pwsh -NoProfile -File $file @argv 2>&1 | Tee-Object -FilePath $stepLog | ForEach-Object { Write-Host "    $_" }
    $code = $LASTEXITCODE
    Say "--- $name exit $code (step log: $stepLog)"
    return [int]$code
}

# The stage-1 exe is instrumented, so even `--version` writes a .profraw. Send those to their own
# folder: the merge only reads pgo-profiles/agent-run, and a stray profraw next to the repo would
# be collected by hand later and drag argument-parsing-only samples into the profile.
function VersionProbe([string]$exe) {
    $ignore = Join-Path $Root 'pgo-profiles/probe-ignore'
    New-Item -ItemType Directory -Force -Path $ignore | Out-Null
    $was = $env:LLVM_PROFILE_FILE
    $env:LLVM_PROFILE_FILE = Join-Path $ignore 'version-probe-%p.profraw'
    $txt = try { (& $exe --version 2>&1 | Out-String) } catch { "run failed: $($_.Exception.Message)" }
    if ($null -eq $was) { Remove-Item Env:LLVM_PROFILE_FILE -ErrorAction SilentlyContinue } else { $env:LLVM_PROFILE_FILE = $was }
    return ($txt -replace '\s+', ' ').Trim()
}

# ---------- 1. version: keep x.y.z, force the fourth number ----------
$Version = ''
if (Want 'version') {
    $raw = Get-Content (Join-Path $Src 'CMakeLists.txt') -Raw
    $m = [regex]::Match($raw, '(?m)^project\(strata VERSION (\d+\.\d+\.\d+)(?:\.(\d+))?')
    if (-not $m.Success) { Fail "no 'project(strata VERSION x.y.z.n)' in engine/CMakeLists.txt" }
    $Version = "{0}.{1}" -f $m.Groups[1].Value, $BuildNumber
    $had = $m.Groups[2].Value
    Say "version        : $($m.Value.TrimEnd()) -> project(strata VERSION $Version (was $(if ($had) { $had } else { 'no fourth number' })))"
    if ($m.Value.TrimEnd() -ne "project(strata VERSION $Version") {
        if ($DryRun) {
            Say "               : DRY RUN - would rewrite to project(strata VERSION $Version)"
        } else {
            $new = [regex]::Replace($raw, '(?m)^project\(strata VERSION \d+\.\d+\.\d+(?:\.\d+)?', "project(strata VERSION $Version")
            [IO.File]::WriteAllText((Join-Path $Src 'CMakeLists.txt'), $new, (New-Object Text.UTF8Encoding($false)))
            Say "               : engine/CMakeLists.txt rewritten"
        }
    } else { Say "               : already at $Version, left alone" }
} else {
    $raw = Get-Content (Join-Path $Src 'CMakeLists.txt') -Raw
    $m = [regex]::Match($raw, '(?m)^project\(strata VERSION (\d+\.\d+\.\d+)(?:\.(\d+))?')
    if (-not $m.Success) { Fail "no version line in engine/CMakeLists.txt" }
    $Version = "{0}.{1}" -f $m.Groups[1].Value, $BuildNumber
    Say "version        : skipped, assuming $Version (engine/CMakeLists.txt says $($m.Value.TrimEnd()))"
}
$Pkg = "$Version-windows-x86_64-hip-local"
Say "package name   : $Pkg"

if ($DryRun) {
    Say "================ dry run: nothing was built, packaged, stopped or started"
    Say ("stage-1 build dir exists   : {0}  ({1})" -f (Test-Path "$Root/build-hip-pgo1/strata.exe"), "$Root/build-hip-pgo1")
    Say ("stage-2 build dir exists   : {0}  ({1})" -f (Test-Path "$Root/build-hip-pgo2/strata.exe"), "$Root/build-hip-pgo2")
    Say ("engine package this run    : {0} -> installed: {1}" -f $Pkg, (Test-Path (Join-Path $EngDir "$Pkg\strata.exe")))
    Say ("profiles already collected : $((@(Get-ChildItem (Join-Path $Root 'pgo-profiles/agent-run') -Filter '*.profraw' -ErrorAction SilentlyContinue)).Count) in pgo-profiles/agent-run"  )
    Say ("currently serving          : $(ServingCount) engine process(es)")
    Say "would run, in order:"
    foreach ($s in $stages) { if (Want $s) { Say "  $s" } else { Say "  $s  (skipped, -From $From)" } }
    if ($Shape) {
        Say "then the $Shape shape engine's own pass (its own program and profile): pwsh -File $PSScriptRoot/pgo_q4lite.ps1 -BuildNumber $BuildNumber$(if ($ShapeFrom) { " -From $ShapeFrom" })$(if ($ShapeConfig) { " -Config $ShapeConfig" })"
    } else {
        Say "shape engine   : none (-Shape q4_lite adds the Qwen4-35B-A3B engine: build_hip_q4lite.ps1 + its own PGO, pgo_q4lite.ps1)"
    }
    Say "collect would send: $($LoadText) at max-new $MaxNew, engine args from $Config"
    Say "then: switch to the new arm with   strata components use $Pkg --family qwen"
    exit 0
}

# ---------- 2. stage 1: the instrumented build ----------
if (Want 'stage1') {
    $code = RunStep 'stage1' "$PSScriptRoot/build_hip_pgo1.ps1" @()
    if ($code -ne 0) { Fail "stage 1 failed (exit $code)" }
    $exe1 = "$Root/build-hip-pgo1/strata.exe"
    if (-not (Test-Path $exe1)) { Fail "stage 1 reported success but there is no $exe1" }
    Get-Item $exe1 | ForEach-Object { Say "stage-1 binary : {0:N0} bytes  {1}" -f $_.Length, $_.LastWriteTime }
    $vtxt = VersionProbe $exe1
    if ($vtxt -notmatch [regex]::Escape($Version)) {
        Say "WARN         : stage-1 exe --version says '$($vtxt.Substring(0,[Math]::Min(120,$vtxt.Length)))', expected $Version - not a stop: the build script already scanned the version string inside the binary, and the package name comes from engine/CMakeLists.txt. Check it by hand before serving."
    } else {
        Say "stage-1 reports: $($vtxt.Substring(0,[Math]::Min(60,$vtxt.Length)))"
    }
}

# ---------- 3. serving is stopped in section 4b, right before collect ----------
# Not here: a full run compiles stage 1 for ~40 min on the CPU first, and there is no reason to
# take the card away from the user for that. The collector needs the card, so free it just before it.

# ---------- 4. package stage 1 as a local engine, then sample from that instance ----------
$RunDir = Join-Path $Root 'pgo-profiles/agent-run'
if (Want 'package1') {
    # A rerun of the same version (the build number is pinned) meets the installed package: add_local_build.ps1
    # removes it, but only while nothing runs from that folder - stop serving here first when the serving engine IS
    # this package (the same stop the collection needs a little later; -RestartServe / build_activate brings it back)
    if ((Test-Path (Join-Path $EngDir "$Pkg\strata.exe")) -and (ActiveEngine) -eq $Pkg -and (ServingCount) -gt 0) {
        Say "stopping serving: $Pkg is installed and serving; its slot has to be freed for this build's stage-1 package"
        & strata launch --stop --output json 2>&1 | ForEach-Object { "    $_" }
        for ($i = 0; $i -lt 20; $i++) { if ((ServingCount) -eq 0) { Say "  nothing serving after $($i*3)s"; break }; Start-Sleep -Seconds 3 }
        if ((ServingCount) -gt 0) { Fail "still serving after 60 s - stop it (strata launch --stop) and re-run with -From package1" }
    }
    $code = RunStep 'package1' "$PSScriptRoot/add_local_build.ps1" @('-BuildDir', "$Root/build-hip-pgo1")
    if ($code -ne 0) { Fail "packaging stage 1 failed (exit $code)" }
    if (-not (Test-Path (Join-Path $EngDir "$Pkg\strata.exe"))) { Fail "expected $EngDir\$Pkg\strata.exe after add-build" }
    $now = ActiveEngine
    if ($now -ne $PrevPin) {
        Say "add-build moved the pin to '$now'; putting it back to '$(if($PrevPin){$PrevPin}else{'newest'})' - the instrumented engine must not become the engine you serve with by accident"
        $back = if ($PrevPin) { $PrevPin } else { 'newest' }
        & strata components use $back --family qwen --output json 2>&1 | ForEach-Object { "    $_" }
        Say "pin is now       : $(if ($a = ActiveEngine) { $a } else { '(none)' })"
    }
}

# ---------- 4b. the collector loads the model itself, so the card must be free ----------
# Gated on collect, not on package1: `-From collect` skips package1, and a resume that left the
# serving engine on the card would have the collector die part-way through the model load.
if (Want 'collect') {
    $n = ServingCount
    if ($n -gt 0) {
        $ws = if ($p = @(Get-Process strata -ErrorAction SilentlyContinue)) { '{0:N0} MB' -f (($p | Measure-Object WorkingSet64 -Sum).Sum/1MB) } else { 'unknown size' }
        Say "stopping serving: the collector has to load the model by itself, and this card (RX 7800 XT, 16 GB) has no room for a second engine ($ws of engine working set now)"
        $pinned = ActiveEngine
        Say "  engine in use before the stop: $(if ($pinned) { $pinned } else { '(none)' }) - pass -RestartServe to bring it back when the run is done"
        & strata launch --stop --output json 2>&1 | ForEach-Object { "    $_" }
        for ($i = 0; $i -lt 20; $i++) {
            if ((ServingCount) -eq 0) { Say "  nothing serving after $($i*3)s"; break }
            Start-Sleep -Seconds 3
        }
        if ((ServingCount) -gt 0) { Fail "still serving after 60 s - the card is still held by an engine, so the collector would die loading the model. Stop it by hand (strata launch --stop) and re-run with -From collect" }
    } else { Say "serving          : nothing is serving" }
}

if (Want 'collect') {
    New-Item -ItemType Directory -Force -Path $RunDir | Out-Null
    $collectLog = Join-Path $Root "pgo-full-$Stamp-collect.log"
    $probeArgs = @((Join-Path $PSScriptRoot 'pgo_agent_probe.py'), '--exe', (Join-Path $EngDir "$Pkg\strata.exe"),
                   '--config', $Config, '--profile-dir', $RunDir, '--max-new', "$MaxNew",
                   '--ready-timeout', '2700', '--request-timeout', '1800') + $LoadArgs
    Say "--- collect : $Py $($probeArgs -join ' ')"
    & $Py @probeArgs 2>&1 | Tee-Object -FilePath $collectLog | ForEach-Object { "    $_" }
    $code = $LASTEXITCODE
    Say "--- collect exit $code (log: $collectLog)"
    if ($code -ne 0) { Fail "collection failed (exit $code): no profile, so stage 2 is not built. The stage-1 package stays installed: re-run with -From collect." }
    Get-ChildItem $RunDir -Filter '*.profraw' | ForEach-Object { Say ("  profraw {0}  {1:N0} bytes" -f $_.Name, $_.Length) }
}

# ---------- 5. merge and build the optimized arm ----------
$ProfData = Join-Path $RunDir 'combined.profdata'
if (Want 'merge') {
    $code = RunStep 'merge' "$PSScriptRoot/pgo_merge.ps1" @('-ProfileDir', $RunDir, '-Top', '12')
    if ($code -ne 0) { Fail "merge failed (exit $code)" }
    if (-not (Test-Path $ProfData)) { Fail "merge wrote no $ProfData" }
}
if (Want 'stage2') {
    $argv = @('-ProfData', $ProfData, '-ProfileDir', $RunDir)
    if ($Lto) { $argv += '-Lto' }
    if ($IgnoreSourceDrift) { $argv += '-IgnoreSourceDrift' }
    $code = RunStep 'stage2' "$PSScriptRoot/build_hip_pgo2.ps1" $argv
    if ($code -ne 0) { Fail "stage 2 failed (exit $code) - the stage-1 package is still installed" }
    $vtxt = VersionProbe "$Root/build-hip-pgo2/strata.exe"
    if ($vtxt -notmatch [regex]::Escape($Version)) {
        Say "WARN         : stage-2 exe --version says '$($vtxt.Substring(0,[Math]::Min(120,$vtxt.Length)))', expected $Version - check before activating it"
    } else {
        Say "stage-2 reports: $($vtxt.Substring(0,[Math]::Min(60,$vtxt.Length)))"
    }
}

# ---------- 6. the version slot now holds the optimized build ----------
if (Want 'install') {
    if (-not (Test-Path "$Root/build-hip-pgo2/strata.exe")) { Fail "no build-hip-pgo2/strata.exe to install" }
    if (Test-Path (Join-Path $EngDir $Pkg)) {
        $now = ActiveEngine
        if ($now -eq $Pkg) {
            # `components remove` refuses the ACTIVE engine, so the pin has to move first.  The old
            # hard-coded back-out ('0.1.70-windows-x86_64-hip-rdna3') is gone from this machine, and
            # a back-out that is not installed makes `use` fail, the pin stay, and remove refuse -
            # measured 12-08.  Pick any other installed engine that fits (an official one first), and
            # let add-build move the pin back to the package it just wrote.
            $back = ''
            try {
                $rows = (& strata components engines --output json 2>$null | Out-String | ConvertFrom-Json).families |
                        ForEach-Object { $_.engines } | Where-Object { $_.folder -ne $Pkg -and $_.fits -and -not $_.active }
                $cands = @($rows | Where-Object { -not $_.local } | Select-Object -First 1)
                if (-not $cands) { $cands = @($rows | Select-Object -First 1) }
                if ($PrevPin -and $PrevPin -ne $Pkg) { $cands = @($PrevPin) + $cands }
                if ($cands) { $back = [string]$cands[0].folder }
            } catch { }
            if ($back) {
                Say "switching away from $Pkg before deleting it: strata components use $back --family qwen"
                & strata components use $back --family qwen --output json 2>&1 | ForEach-Object { "    $_" }
                # `components use` answers ok before the engine list shows the new active row; re-read a few
                # times so a short propagation delay is not mistaken for a failed switch (measured 12-16: the
                # switch to the back-out engine returned ok, yet the first ActiveEngine read still saw the old
                # pin and the run stopped here for nothing).
                $moved = $false
                for ($t = 0; $t -lt 4; $t++) {
                    if ((ActiveEngine) -ne $Pkg) { $moved = $true; break }
                    Start-Sleep -Seconds 2
                }
                if (-not $moved) {
                    Fail "the pin did not move off $Pkg (components use $back failed) - remove would refuse the active engine; fix the reason above and re-run -From install"
                }
            } else {
                Fail "$Pkg is the only installed engine, so nothing can hold the pin while it is deleted - install another engine first, then -From install"
            }
        }
        if ($KeepStage1Package) {
            Say "keeping the stage-1 package $Pkg; the stage-2 build is therefore NOT installed (two packages cannot share a version). Remove it by hand, then -From install."
        } else {
            Say "removing the stage-1 package of this version so the slot is free: strata components remove $Pkg --family qwen"
            & strata components remove $Pkg --family qwen --output json 2>&1 | ForEach-Object { "    $_" }
            if (Test-Path (Join-Path $EngDir $Pkg)) { Fail "$Pkg is still on disk after remove (in use, or a file is locked) - stop anything using it and re-run -From install" }
        }
    }
    if (-not $KeepStage1Package) {
        $code = RunStep 'install' "$PSScriptRoot/add_local_build.ps1" @('-BuildDir', "$Root/build-hip-pgo2")
        if ($code -ne 0) { Fail "packaging stage 2 failed (exit $code)" }
        $man = $null
        try { $man = Get-Content (Join-Path $EngDir "$Pkg\BUILD.json") -Raw | ConvertFrom-Json } catch { }
        Say "installed      : $Pkg  pgo=$(if($man){$man.pgo}else{'(BUILD.json unreadable)'})"
        $now = ActiveEngine
        if ($now -ne $PrevPin) {
            $back = if ($PrevPin) { $PrevPin } else { 'newest' }
            Say "add-build moved the pin to '$now'; restoring '$back'"
            & strata components use $back --family qwen --output json 2>&1 | ForEach-Object { "    $_" }
        }
    }
}

# ---------- 7. the q4_lite shape engine: its own program, its own profile, its own pass ----------
# Not a stage of this one: engine/src/q4lite is a separate executable and the Flash-Next profile says nothing about
# its code, so pgo_q4lite.ps1 runs the same two-stage cycle on it with its own collection (a Qwen4 model, that model's
# own launch profile).  Nothing above is undone by it: the shape engine lives in its own component folder
# (components\shapes\q4_lite\engine), beside the Strata engine's and never inside it.
if ($Shape) {
    if ($From -in @('all', 'shape')) {
        $argv = @('-BuildNumber', "$BuildNumber")
        if ($ShapeFrom) { $argv += @('-From', $ShapeFrom) }
        if ($ShapeConfig) { $argv += @('-Config', $ShapeConfig) }
        if ($ShapeSoloConfig) { $argv += @('-SoloConfig', $ShapeSoloConfig) }
        $code = RunStep 'shape' "$PSScriptRoot/pgo_q4lite.ps1" $argv
        if ($code -ne 0) { Fail "the $Shape shape engine's pass failed (exit $code) - the Strata engine's package above is installed and unaffected" }
    } else {
        Say "shape engine     : skipped (-From $From); run .\pgo_q4lite.ps1 on its own when you want it"
    }
} else {
    Say "shape engine     : none (-Shape q4_lite adds the Qwen4-35B-A3B engine: pgo_q4lite.ps1)"
}

if ($RestartServe) {
    # The launcher, not a hand-built server.py command line: the preset carries the host, the port,
    # the access rules and the tuning this machine was set up with, and it starts the engine that is
    # pinned. To serve the new arm, activate it first (strata components use $Pkg --family qwen) and then restart.
    Say "restarting serving on preset $ServePreset with the engine currently in use"
    & strata launch --preset $ServePreset --yes --no-tui --output json 2>&1 | ForEach-Object { "    $_" }
    Say "  the model load takes ~17 min: watch it with  strata launch --status"
}

Say "================ done"
Say "stage-1 (instrumented): $Root/build-hip-pgo1/strata.exe"
Say "profile               : $ProfData"
Say "stage-2 (optimized)   : $Root/build-hip-pgo2/strata.exe"
Say "engine library slot   : $EngDir\$Pkg"
Say "activate it           : strata components use $Pkg --family qwen    (only while nothing is serving)"
Say "                        or $PSScriptRoot/switch-local-engine.ps1 with `$LocalPkg = '$Pkg'"
Say "measure it            : python $Root/pgo_agent_probe.py --exe <that exe> --expect-no-profiles --profile-dir $Root/pgo-profiles/measure-pgo2"
Say "                        (same prompts, no instrumentation, prints tokens and tok/s per request)"
Say "log                   : $Log"
exit 0
