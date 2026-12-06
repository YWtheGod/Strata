<#
build_activate.ps1 -- one command for a person: build both engines, deploy both, ACTIVATE both, and put serving
back on the result.

  .\build_activate.ps1 -DryRun                 # the whole plan, one screen: touches nothing, builds nothing
  .\build_activate.ps1                         # build x2 per engine -> deploy -> pin both -> restart serving
  .\build_activate.ps1 -NoServe                # activate both, leave serving stopped (you start it later)
  .\build_activate.ps1 -Preset qw4u            # what to serve afterwards (default: whatever was serving)
  .\build_activate.ps1 -BuildNumber 38         # next arm
  .\build_activate.ps1 -From collect           # resume: stage 1 is built and packaged
  .\build_activate.ps1 -From activate         # build nothing: pin the packages already installed, then serve
  .\build_activate.ps1 -Shape ''               # the Strata engine only
  .\build_activate.ps1 -Lto                    # stage 2 with ThinLTO (unmeasured)

What this adds over pgo_full_build.ps1 -Shape q4_lite.  That script builds and deploys both engines, but by design
it leaves the STRATA engine's pin as it found it ("Nothing is activated by this script"), so the new engine sits in
its slot unused until somebody runs `strata components use`.  This script is the same pass with that last step done,
and serving restarted on the result:

  Strata engine   components\engine\<version>-windows-x86_64-hip-local      activated by  strata components use <pkg>
  q4_lite engine  components\shapes\q4_lite\engine\<version>-...-local      activated by  the shape's pin (-Use)

Both are activated; they are separate pins in separate components, so activating one never undoes the other.

WHAT IT COSTS.  Serving stops at the first collection (one RX 7800 XT, 16 GB: one engine fits) and comes back at
the end unless -NoServe.  Measured on this machine: the Strata engine's pass alone was 14 minutes (12-04, 0.1.73.37);
the shape engine's adds its own two collections, and a collection loads the model.  Both are slow steps, so run it
when nothing needs the local model.

-From activate is the way back in after a run that stopped late: the packages are installed, so it skips the build
pass, checks both are on disk, and does only the part that was left - the two pins and serving.

IF IT STOPS:  the script says at which step, and the last line it prints is how to bring serving back, and how to
put both pins back where they were.
#>
param(
    [int]$BuildNumber = 37,
    [string]$Preset = '',            # what to serve afterwards; '' = whatever is serving now, else paths.ps1's
    [ValidateSet('all', 'version', 'stage1', 'package1', 'collect', 'merge', 'stage2', 'install', 'shape', 'activate')]
    [string]$From = 'all',
    [ValidateSet('q4_lite', '')][string]$Shape = 'q4_lite',
    [int]$MaxNew = 2000,
    [string]$PromptFile = '',       # the collection's single prompt; '' = the four built-in prompts
    [switch]$Lto,
    [switch]$IgnoreSourceDrift,
    [switch]$NoServe,                # activate both, do not start serving
    [switch]$DryRun,
    [string]$EnginePkg = ''          # default: <version in engine/CMakeLists.txt>-windows-x86_64-hip-local
)

# Trap: paths.ps1 below also sets $Preset (the profile IT serves with, qw38 here).  The -Preset a person passed has
# to be read before the dot-source or it is silently replaced by that one.
$WantPreset = $Preset

. (Join-Path $PSScriptRoot 'paths.ps1')

$ErrorActionPreference = 'Continue'
$Stamp = Get-Date -Format 'yyyyMMdd-HHmmss'
$Log   = Join-Path $Work "build-activate-$Stamp.log"
$EngDir   = Join-Path $StrataRoot 'components\engine'
$ShapeName = if ($Shape) { $Shape } else { '' }
$ShapeDir = if ($ShapeName) { Join-Path $StrataRoot "components\shapes\$ShapeName\engine" } else { '' }
$ShapeState = if ($ShapeName) { Join-Path $StrataRoot "components\shapes\$ShapeName\.updates\state.json" } else { '' }
# -From activate: the packages are already installed (a run that stopped late), so skip the build pass.
$fromActivate = ($From -eq 'activate')

function Say([string]$m) { $l = "{0}  {1}" -f (Get-Date -Format 'HH:mm:ss'), $m; Add-Content -Path $Log -Value $l; Write-Host $l }
function VersionLine {
    # The `project(strata VERSION x.y.z.n)` line as the source has it right now; '' when there is none.
    $m = [regex]::Match((Get-Content (Join-Path $RepoRoot 'engine\CMakeLists.txt') -Raw),
                        '(?m)^project\(strata VERSION \d+\.\d+\.\d+(?:\.\d+)?')
    if ($m.Success) { return $m.Value.TrimEnd() }
    return ''
}
function Fail([string]$m) {
    Say "STOP: $m"
    if ($SourceBefore -and (VersionLine) -ne $SourceBefore) {
        Say ("source version : the build's number is in engine/CMakeLists.txt ('{0}') for this run's package name - " +
             "'git checkout -- engine/CMakeLists.txt' before you commit or run tools/check" -f (VersionLine))
    }
    Say "log: $Log"; exit 1
}
# Write-Host in every helper on purpose: Write-Output would put log text into the success stream and a function
# that called it would return lines where the caller expects a value (see powershell-traps-local).

function Json1 {
    # `strata ... --output json` prints the JSON on ONE line and may print a human summary after it, so
    # `| ConvertFrom-Json` on the whole output fails with "Additional text encountered ... : q".  Take the
    # first non-empty line; '' when there is nothing parseable.
    $txt = & strata @args 2>$null | Out-String
    $first = ($txt -split "`r?`n" | Where-Object { $_.Trim() } | Select-Object -First 1)
    if (-not $first) { return $null }
    try { return ($first | ConvertFrom-Json) } catch { return $null }
}
function ActiveEngine {
    $j = Json1 'components' 'engines' '--output' 'json'
    if ($j) {
        $act = $j.families | ForEach-Object { $_.engines } | Where-Object { $_.active } | Select-Object -First 1
        if ($act) { return [string]$act.folder }
    }
    return ''
}
function ServingList {
    # The launcher's own answer; the process check below is the fallback for a server that is up but unregistered.
    $j = Json1 'launch' '--status' '--output' 'json'
    if ($j -and $j.running) { return @($j.running) }
    return @()
}
function ServingCount { return [Math]::Max(@(ServingList).Count, @(Get-Process strata,strata-q4-lite -ErrorAction SilentlyContinue).Count) }
function ShapePin {
    if (-not $ShapeState -or -not (Test-Path $ShapeState)) { return '' }
    try { return [string](Get-Content $ShapeState -Raw | ConvertFrom-Json).engine.pinned } catch { return '' }
}
function VersionIn {
    $m = [regex]::Match((Get-Content (Join-Path $RepoRoot 'engine\CMakeLists.txt') -Raw),
                        '(?m)^project\(strata VERSION (\d+\.\d+\.\d+(?:\.\d+)?)')
    if (-not $m.Success) { return '' }
    return $m.Groups[1].Value
}
function RunStep([string]$name, [string]$file, [array]$argv) {
    $stepLog = Join-Path $Work ("build-activate-{0}-{1}.log" -f $Stamp, $name)
    Say "--- $name : pwsh -File $file $($argv -join ' ')"
    & pwsh -NoProfile -File $file @argv 2>&1 | Tee-Object -FilePath $stepLog | ForEach-Object { Write-Host "    $_" }
    $code = $LASTEXITCODE
    Say "--- $name exit $code (step log: $stepLog)"
    return [int]$code
}
function PutVersionBack {
    # pgo_full_build.ps1 writes `project(strata VERSION 0.1.75.37)` so the built exe reports the package number;
    # that line is a local change which `tools/check` (release manifest) then flags.  A FINISHED run puts the
    # source back - the number lives on in the package name.  A run that stopped early leaves it alone: the
    # resume stages (`-From collect`, `-From activate`) derive the package name from that line.
    if (-not $SourceBefore) { return }
    $now = VersionLine
    if (-not $now -or $now -eq $SourceBefore) { return }
    $path = Join-Path $RepoRoot 'engine\CMakeLists.txt'
    $new = [regex]::Replace((Get-Content $path -Raw), '(?m)^project\(strata VERSION \d+\.\d+\.\d+(?:\.\d+)?', $SourceBefore)
    [IO.File]::WriteAllText($path, $new, (New-Object Text.UTF8Encoding($false)))
    Say "source version : '$now' -> '$SourceBefore'  (the build's number is in the package name, not in the source)"
}

# ---------- what is in use now: both pins, and what is serving ----------
$SourceBefore = VersionLine      # what a finished run puts engine/CMakeLists.txt back to (see PutVersionBack)
$PrevEngine = ActiveEngine
$PrevShape  = ShapePin
$running    = ServingList
$ServingNow = if ($running.Count -gt 0) { [string]$running[0].name } else { '' }

Say "================ build_activate (build x2 -> deploy -> activate both -> serve) from: $From"
Say "engine source  : $(Join-Path $RepoRoot 'engine')"
Say "Strata engine  : $EngDir"
Say ("q4_lite engine : {0}" -f $(if ($ShapeDir) { $ShapeDir } else { '(not included: -Shape '''')' }))
Say ("engine in use  : {0}" -f $(if ($PrevEngine) { $PrevEngine } else { '(none pinned: following updates)' }))
Say ("shape in use   : {0}" -f $(if (-not $ShapeName) { '(not included)' } elseif ($PrevShape) { $PrevShape } else { '(none pinned)' }))
Say ("serving now    : {0}" -f $(if ($ServingNow) { "$ServingNow ($($running[0].state) at $($running[0].url))" } else { "$(ServingCount) engine process(es), no profile registered" }))

# ---------- preflight: everything this script will call, before anything is stopped ----------
foreach ($need in @((Join-Path $PSScriptRoot 'pgo_full_build.ps1'), (Join-Path $PSScriptRoot 'add_local_shape_build.ps1'))) {
    if (-not (Test-Path $need)) { Fail "missing $need" }
}
if (-not (Get-Command strata -ErrorAction SilentlyContinue)) { Fail "no strata on the PATH" }
if (-not $ControlDir) { Fail "no Control component found under $CtrlLib" }

$ServePreset = if ($WantPreset) { $WantPreset } elseif ($ServingNow) { $ServingNow } else { $Preset }
if (-not $NoServe -and -not (Test-Path (Join-Path $StrataRoot "launch\$ServePreset.json"))) {
    Fail "no launch profile '$ServePreset' under $StrataRoot\launch - pass -Preset <name>, or -NoServe to skip serving"
}
Say ("serve after    : {0}" -f $(if ($NoServe) { '(nothing: -NoServe)' } else { "preset $ServePreset" }))
if (@($running).Count -gt 1) {
    Say ("WARN           : {0} models are served now ({1}); the run stops all of them and only one comes back" -f
         @($running).Count, (@($running | ForEach-Object { $_.name }) -join ', '))
}

# The Strata engine's package name: the version the run's `version` stage writes, which is
# <x.y.z from engine/CMakeLists.txt>.<BuildNumber>.  Anything the version stage does is idempotent, so this is
# right for a resume (-From collect/install) too - the file already holds that number.
$BaseVer = [regex]::Match((VersionIn), '^\d+\.\d+\.\d+').Value
if (-not $BaseVer) { Fail "no 'project(strata VERSION x.y.z...)' line in engine/CMakeLists.txt" }
$Version  = "{0}.{1}" -f $BaseVer, $BuildNumber
$Pkg      = if ($EnginePkg) { $EnginePkg } else { "$Version-windows-x86_64-hip-local" }
$ShapePkg = "$Version-windows-x86_64-hip-local"
Say ("package name   : {0}  (Strata engine)" -f $Pkg)
if ($ShapeDir) { Say ("                 {0}  ({1})" -f $ShapePkg, $ShapeName) }

# ---------- dry run: the plan, the exact commands, and nothing done ----------
if ($DryRun) {
    $inner = @('-BuildNumber', "$BuildNumber", '-From', $From, '-MaxNew', "$MaxNew")
    if ($Shape) { $inner += @('-Shape', $Shape) }
    if ($Lto) { $inner += '-Lto' }
    if ($IgnoreSourceDrift) { $inner += '-IgnoreSourceDrift' }
    if ($PSBoundParameters.ContainsKey('PromptFile')) { $inner += @('-PromptFile', $PromptFile) }
    Say "================ dry run: nothing was built, packaged, pinned, stopped or started"
    Say ("engine package on disk : {0} -> installed: {1}" -f $Pkg, (Test-Path (Join-Path $EngDir "$Pkg\strata.exe")))
    if ($ShapeDir) { Say ("shape package on disk  : {0} -> installed: {1}" -f $ShapePkg, (Test-Path (Join-Path $ShapeDir "$ShapePkg\strata.exe"))) }
    Say "would run, in order:"
    $n = 0
    if ($fromActivate) {
        Say "  (no build: -From activate uses the packages already installed - a missing one stops the run below)"
        $stopWhen = 'only if something is serving now'
    } else {
        $stageText = if ($From -eq 'shape') { 'shape (pgo_q4lite.ps1 only)' }
                     elseif ($From -eq 'all') { 'version > stage1 > package1 > collect > merge > stage2 > install' }
                     else { "$From onward" }
        if ($Shape -and $From -ne 'shape') { $stageText = "$stageText > $Shape" }
        Say ("  {0}. pwsh -File pgo_full_build.ps1 {1}" -f (++$n), ($inner -join ' '))
        Say ("     its own stages: {0}; it leaves serving stopped" -f $stageText)
        $stopWhen = 'only if something is serving when the build pass ends'
    }
    if ($From -ne 'shape') {
        Say ("  {0}. strata launch --stop        ({1})" -f (++$n), $stopWhen)
        Say ("  {0}. strata components use {1} --family qwen     <- activates the Strata engine" -f (++$n), $Pkg)
    } else {
        Say ("  (skipped: -From shape rebuilds only the shape engine, so the Strata engine's pin stays '{0}')" -f $(if ($PrevEngine) { $PrevEngine } else { '(none)' }))
    }
    if ($ShapeDir) {
        $shapeNote = if (-not (Test-Path (Join-Path $ShapeDir "$ShapePkg\strata.exe"))) { 'not on disk: the shape pass packages it first, so -From activate would stop here' }
                     elseif ($fromActivate) { 'already on disk; this run pins it' }
                     else { 'already on disk; the shape pass re-pins it' }
        Say ("  {0}. shape pin {1}\{2}: {3}   (add_local_shape_build.ps1 -Use)" -f (++$n), $ShapeName, $ShapePkg, $shapeNote)
    }
    if (-not $NoServe) { Say ("  {0}. strata launch --preset $ServePreset --yes --no-tui --restart" -f (++$n)) }
    else { Say ("  {0}. skipped: -NoServe - serving stays stopped, you start it with the preset" -f (++$n)) }
    Say "would put back, if you change your mind:"
    Say ("  engine: {0}" -f $(if ($PrevEngine) { "strata components use $PrevEngine --family qwen" } else { "nothing is pinned now - strata components use newest --family qwen (follows updates again)" }))
    if ($ShapeName) { Say ("  shape : pwsh -File add_local_shape_build.ps1 -Shape {0} -Unpin" -f $ShapeName) }
    Say "log            : $Log"
    exit 0
}

# ---------- 1. the build pass: both engines, instrumented then optimized ----------
if ($fromActivate) {
    Say "build pass     : skipped (-From activate: the packages are installed; this run only pins and serves)"
    if (-not (Test-Path (Join-Path $EngDir "$Pkg\strata.exe"))) {
        Fail "no installed Strata engine at $EngDir\$Pkg - build it (pgo_full_build.ps1), or drop -From activate"
    }
    if ($ShapeDir -and -not (Test-Path (Join-Path $ShapeDir "$ShapePkg\strata.exe"))) {
        Fail "no installed $ShapeName engine at $ShapeDir\$ShapePkg - build it (pgo_q4lite.ps1), or pass -From activate -Shape '' for the Strata engine only"
    }
} else {
    $inner = @('-BuildNumber', "$BuildNumber", '-From', $From, '-MaxNew', "$MaxNew")
    if ($Shape) { $inner += @('-Shape', $Shape) }
    if ($Lto) { $inner += '-Lto' }
    if ($IgnoreSourceDrift) { $inner += '-IgnoreSourceDrift' }
    if ($PSBoundParameters.ContainsKey('PromptFile')) { $inner += @('-PromptFile', $PromptFile) }
    $code = RunStep 'build' (Join-Path $PSScriptRoot 'pgo_full_build.ps1') $inner
    if ($code -ne 0) {
        Say "nothing was activated: the build pass stopped before the stage that installs, or in the shape pass."
        if ((ServingCount) -gt 0) { Say "serving        : still up - the pass stopped before the collection" }
        else { Say "serving        : stopped for the collection - start it again: strata launch --preset $ServePreset --yes --no-tui" }
        Say "resume         : -From <the step its log names>; the shape pass resumes with pgo_q4lite.ps1 -From collect -RestartServe"
        Say "pins are still what they were: engine='$(if ($PrevEngine) { $PrevEngine } else { '(none)' })' shape='$(if ($PrevShape) { $PrevShape } else { '(none)' })'"
        Fail "the build pass failed (exit $code) - see the step log above"
    }
}

# ---------- 2. nothing may be serving while a pin is written ----------
if ((ServingCount) -gt 0) {
    Say "stopping serving: 'strata components use' is refused while an engine runs (exit 7 - busy)"
    & strata launch --stop 2>&1 | ForEach-Object { Write-Host "    $_" }
    # The engine process dies after the server lets it go; give it up to ~20 s before deciding it is stuck.
    for ($i = 0; $i -lt 10 -and (ServingCount) -gt 0; $i++) { Start-Sleep -Seconds 2 }
    if ((ServingCount) -gt 0) {
        Say "still serving: $(@(ServingList | ForEach-Object { $_.name }) -join ', ') / $(@(Get-Process strata,strata-q4-lite -ErrorAction SilentlyContinue | ForEach-Object { $_.Id }) -join ', ')"
        Fail "something is still serving - stop it (strata launch --stop) and re-run with -From install"
    }
}

# ---------- 3. activate the Strata engine ----------
if ($From -eq 'shape') {
    Say "Strata engine  : not activated (-From shape: its stages were not run this time); pin stays '$(if ($PrevEngine) { $PrevEngine } else { '(none)' })'"
} else {
    if (-not (Test-Path (Join-Path $EngDir "$Pkg\strata.exe"))) {
        Fail "no installed package at $EngDir\$Pkg - the install stage did not run (see the step log), or the name is not this run's (-EnginePkg)"
    }
    if ($PrevEngine -eq $Pkg) { Say "Strata engine  : '$Pkg' is already the pinned engine" }
    else {
        # --family qwen: the q4_lite shape engine of the same version has the SAME folder name in its own root, and
        # `components use <folder>` refuses a name two installed engines share (exit 2) - the version is not unique,
        # the family is.
        Say "activating     : strata components use $Pkg --family qwen"
        $u = (& strata components use $Pkg --family qwen --output json 2>&1) -join "`n"
        Say "  exit $LASTEXITCODE -> $($u.Trim())"
        if ($LASTEXITCODE -ne 0) { Fail "strata components use $Pkg --family qwen failed (exit $LASTEXITCODE) - the package is installed and still switchable by hand" }
        $now = ActiveEngine
        if ($now -ne $Pkg) { Fail "asked for '$Pkg' but the pinned engine is '$now' - check 'strata components engines'" }
        Say "Strata engine  : $now  (active)"
    }
}

# ---------- 4. the shape engine's pin (its own file, its own component) ----------
if ($ShapeDir) {
    $now = ShapePin
    if (-not (Test-Path (Join-Path $ShapeDir "$ShapePkg\strata.exe"))) {
        Say "q4_lite engine : no package at $ShapeDir\$ShapePkg - nothing to pin (the shape pass did not run this time)"
    } elseif ($now -eq $ShapePkg) {
        Say "q4_lite engine : $now  (active - pinned by the shape pass)"
    } else {
        Say "q4_lite engine : pin is '$(if ($now) { $now } else { '(none)' })', expected '$ShapePkg' - re-pinning"
        $code = RunStep 'shapepin' (Join-Path $PSScriptRoot 'add_local_shape_build.ps1') @('-Shape', $ShapeName, '-Force', '-Use')
        if ($code -ne 0) { Fail "pinning the $ShapeName package failed (exit $code) - the package is installed, its pin is not" }
        Say "q4_lite engine : $(ShapePin)  (active)"
    }
}

# ---------- 5. serving, on the engines just activated ----------
if ($NoServe) {
    Say "serving        : left stopped (-NoServe)"
} else {
    Say "starting       : strata launch --preset $ServePreset --yes --no-tui --restart"
    & strata launch --preset $ServePreset --yes --no-tui --restart 2>&1 | ForEach-Object { Write-Host "    $_" }
    $rc = $LASTEXITCODE
    if ($rc -ne 0) { Fail "the launcher refused (exit $rc) - both engines are activated; start serving by hand: strata launch --preset $ServePreset --yes --no-tui" }
    # The model load takes minutes; this only says whether the launcher accepted the start.
    Start-Sleep -Seconds 2
    $now = ServingList
    if ($now.Count -gt 0) { Say ("serving        : {0} ({1} at {2}) - the model load is still running, watch 'strata launch --status'" -f $now[0].name, $now[0].state, $now[0].url) }
    else { Say "serving        : started, not registered yet - watch 'strata launch --status'" }
}

PutVersionBack

Say "================ done"
Say "Strata engine  : $(if ($From -eq 'shape') { "(unchanged) $(if ($PrevEngine) { $PrevEngine } else { '(none)' })" } else { "$Pkg  (active)" })"
if ($ShapeDir) { Say ("q4_lite engine : {0}" -f $(if (Test-Path (Join-Path $ShapeDir "$ShapePkg\strata.exe")) { "$(ShapePin)  (active)" } else { '(nothing installed by this run)' })) }
Say "measure it     : pwsh -File $(Join-Path $PSScriptRoot 'bench_ab.ps1')     (same-day, same build)"
Say "put back       : strata components use $(if ($PrevEngine) { $PrevEngine } else { 'newest' }) --family qwen"
if ($ShapeDir) { Say "                 pwsh -File $(Join-Path $PSScriptRoot 'add_local_shape_build.ps1') -Shape $ShapeName -Unpin" }
Say "log            : $Log"
exit 0
