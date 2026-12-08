<#
build_activate.ps1 -- one command for a person: build both engines, deploy both, ACTIVATE both, and put serving
back on the result.

  .\build_activate.ps1 -DryRun                 # the whole plan, one screen: touches nothing, builds nothing
  .\build_activate.ps1                         # build x2 per engine -> deploy -> pin both -> restart serving
  .\build_activate.ps1 -NoServe                # activate both, leave serving stopped (you start it later)
  .\build_activate.ps1 -Preset qw4u            # what to serve afterwards (default: whatever was serving)
  .\build_activate.ps1 -BuildNumber 37         # the build number is pinned at 37 (no further increments)
  .\build_activate.ps1 -From collect           # resume: stage 1 is built and packaged
  .\build_activate.ps1 -From activate         # build nothing: pin the packages already installed, then serve
  .\build_activate.ps1 -Shape ''               # the Strata engine only
  .\build_activate.ps1 -Lto                    # stage 2 with ThinLTO (unmeasured)
  .\build_activate.ps1 -Control                # and: build, install and activate the local Control (this checkout)
  .\build_activate.ps1 -Control -NoServe -Shape ''   # Control only: no engine built, nothing restarted

What this adds over pgo_full_build.ps1 -Shape q4_lite.  That script builds and deploys both engines, but by design
it leaves the STRATA engine's pin as it found it ("Nothing is activated by this script"), so the new engine sits in
its slot unused until somebody runs `strata components use`.  This script is the same pass with that last step done,
and serving restarted on the result:

  Strata engine   components\engine\<version>-windows-x86_64-hip-local      activated by  strata components use <pkg>
  q4_lite engine  components\shapes\q4_lite\engine\<version>-...-local      activated by  the shape's pin (-Use)

Both are activated; they are separate pins in separate components, so activating one never undoes the other.

-CONTROL.  With -Control the same pass also rebuilds the Control component: tools/packaging/package_control_local.py
takes the newest installed OFFICIAL Control as its base, swaps in this machine's CPython, lays THIS CHECKOUT's
terminal/ (strata.py, strata_control/, strata_cli/, serve/, tools/, setup.py) over the payload and compiles every .pyc,
so the Terminal and the server run the code in the working tree - the /NC endpoint, a launcher fix, a server change -
instead of the release.  The version is <official Control base>.<BuildNumber> (today 0.1.76.37 on base 0.1.76), and it
is written by the script, unlike the engines' pin, into components\control\active.json - the one file the Terminal's
hand-over and the app both read.  The build number (the fourth digit) is pinned at 37 for every pass, so a rerun of
the same source keeps the same version instead of inventing a new one.  The old pointer is copied to active.json.bak-<stamp> first.  This stage runs BEFORE
the build pass, so a Control that will not build costs a few minutes, not a stopped model; and because serving is
restarted at the end, the server that comes back up is the new Control's serve/server.py, not the release's.

The Control build needs no GPU and no stopped model.  It is opt-in on purpose: the engines' default path stays exactly
what it was, and a pass that only rebuilt engines leaves `strata` on whatever Control it was on.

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
    [switch]$Control,                # also build + install + activate the local Control (this checkout's terminal/)
    [string]$ControlVersion = '',    # default <official Control base>.<BuildNumber>, e.g. 0.1.76.37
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
# -Control: the local Control is built by tools/packaging/package_control_local.py; these are the paths it needs, and
# the pointer both the Terminal's hand-over and the app read.
$ControlScript = Join-Path $RepoRoot 'tools\packaging\package_control_local.py'
$CtrlActive    = Join-Path $CtrlLib 'active.json'
$PrevCtrl      = ''
if (Test-Path $CtrlActive) { try { $PrevCtrl = [string](Get-Content $CtrlActive -Raw | ConvertFrom-Json).folder } catch { $PrevCtrl = '' } }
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
    # The FIRST family only (Qwen), as in pgo_full_build.ps1: `components engines` also lists the shape
    # engines (shapes/q4_lite), whose active row is a different pin in a different file.  Reading the
    # first active row across ALL families reports the shape pin where the Qwen pin was expected.
    $j = Json1 'components' 'engines' '--output' 'json'
    if ($j) {
        $act = @($j.families)[0].engines | Where-Object { $_.active } | Select-Object -First 1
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
function ControlOfficial {
    # The newest installed OFFICIAL Control: a BUNDLE.json without a `local` block. The version number cannot tell the
    # two apart - an official Control carries four parts now (0.1.75.0) and so does a local build (0.1.75.37).
    $dirs = @(Get-ChildItem $CtrlLib -Directory -ErrorAction SilentlyContinue |
              Where-Object { $_.Name -match '^\d+(\.\d+){1,3}$' })
    $official = @($dirs | Where-Object {
        $b = Join-Path $_.FullName 'BUNDLE.json'
        if (-not (Test-Path $b)) { return $false }
        try { return -not (Get-Content $b -Raw | ConvertFrom-Json).local } catch { return $false }
    } | Sort-Object { [version]$_.Name } -Descending)
    if ($official.Count -eq 0) { return $null }
    return $official[0]
}
function ControlNumber([string]$baseName, [int]$build) {
    # 0.1.75.0 + build 37 -> 0.1.75.37: the official base's first three numbers and this pass's build number
    $p = @($baseName.Split('.'))
    while ($p.Count -lt 3) { $p += '0' }
    return ('{0}.{1}.{2}.{3}' -f $p[0], $p[1], $p[2], $build)
}
function ProcessesUnder([string]$folder) {
    # '' when nothing runs from this folder, else the executables that do.  Files under a Control folder that a running
    # process has mapped cannot be deleted - the serve process runs <control>\python\python.exe - so `--force` would
    # rmtree that folder, half-delete it and take the Control that is in use with it.  Checked before the build starts.
    $hits = @(Get-Process python, pythonw -ErrorAction SilentlyContinue | Where-Object {
        try { $_.Path -and $_.Path.StartsWith($folder, [StringComparison]::OrdinalIgnoreCase) } catch { $false }
    })
    return (@($hits | ForEach-Object { $_.Path }) -join '; ')
}
function BuildControl {
    # tools/packaging/package_control_local.py: the official payload + this machine's CPython + this checkout's terminal/,
    # then active.json -> the new folder.  Returns the version it activated.
    if (-not (Test-Path $ControlScript)) { Fail "missing $ControlScript" }
    if (-not $LocalPython -or -not (Test-Path $LocalPython)) {
        Fail "no local CPython for the Control build ('$LocalPython') - set STRATA_PY312, or put python on the PATH"
    }
    $official = ControlOfficial
    if (-not $official) { Fail "no installed official Control under $CtrlLib - a local build takes one over as its base" }
    $cv = if ($ControlVersion) { $ControlVersion } else { ControlNumber $official.Name $BuildNumber }
    # A rebuild replaces components\control\<cv> outright (--force). If something still runs from that folder the delete
    # would fail halfway through and take the Control in use with it, so stop here while it is still whole.
    $target = Join-Path $CtrlLib $cv
    if (Test-Path $target) {
        $inUse = ProcessesUnder $target
        if ($inUse) {
            Fail ("Control $cv is installed and a process runs from that folder ($inUse); a rebuild would delete it" +
                  " underneath the running process. Stop it (strata launch --stop, and quit the app's jobs), re-run," +
                  " or name a different build (-BuildNumber N / -ControlVersion X)")
        }
    }
    $stepLog = Join-Path $Work ("build-activate-{0}-control.log" -f $Stamp)
    Say ("control        : {0}  (base {1} + this machine's CPython + this checkout's terminal/)" -f $cv, $official.Name)
    Say ("--- control    : $LocalPython $ControlScript --version $cv --install --repo-terminal --force")
    & $LocalPython $ControlScript --version $cv --install --repo-terminal --force 2>&1 |
        Tee-Object -FilePath $stepLog | ForEach-Object { Write-Host "    $_" }
    $code = $LASTEXITCODE
    Say "--- control exit $code (step log: $stepLog)"
    if ($code -ne 0) {
        Fail "the Control build failed (exit $code) - nothing was switched; the pointer still names $(if ($PrevCtrl) { $PrevCtrl } else { 'the official Control' })"
    }
    $ownPy    = Join-Path $target 'python\python.exe'
    $ownEntry = Join-Path $target 'strata.py'
    if (-not (Test-Path $ownPy) -or -not (Test-Path $ownEntry)) {
        Fail "the build reported success but $target has no python\python.exe / strata.py - nothing was switched"
    }
    # the folder's own answer, run directly (not through the PATH), before the pointer moves
    $own = (& $ownPy $ownEntry --version 2>&1) -join "`n"
    Say "  the build's own answer: $($own.Trim())"
    if ($own -notmatch [regex]::Escape($cv)) {
        Fail "$target\strata.py --version does not report $cv - the folder is not whole; nothing was switched"
    }
    # switch over: active.json is the one file the Terminal's hand-over and the app both read
    $activeFile = Join-Path $CtrlLib 'active.json'
    $before = if (Test-Path $activeFile) { Get-Content $activeFile -Raw } else { '' }
    if ($before) {
        $bak = Join-Path $CtrlLib ("active.json.bak-{0}" -f $Stamp)
        [IO.File]::WriteAllText($bak, $before, (New-Object Text.UTF8Encoding($false)))
        Say "  pointer saved to $bak"
    }
    $pointer = '{"schema_version": 1, "folder": "' + $cv + '", "version": "' + $cv + '"}'
    [IO.File]::WriteAllText($activeFile, $pointer + "`r`n", (New-Object Text.UTF8Encoding($false)))
    Say "activating     : components\control\active.json -> $cv"
    # prove the PATH follows; `strata` hands over only to a NEWER Control, so a newer Terminal legitimately keeps its own
    $v = (& strata --version 2>&1) -join "`n"
    if ($v -match [regex]::Escape($cv)) { Say "  strata --version: $($v.Trim())" }
    else {
        Say "  strata --version: $($v.Trim())"
        Say "  WARN: the Terminal on the PATH did not hand over - it switches only to a NEWER Control, so a Terminal newer"
        Say "        than $cv keeps its own build. The pointer is written and the app reads it; this folder runs directly:"
        Say "        $ownPy $ownEntry"
    }
    return $cv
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
$CtrlNowText = if (-not $Control) {
                   if ($PrevCtrl) { "not included (-Control) - $PrevCtrl stays" } else { 'not included (-Control) - the official install stays' }
               } elseif ($PrevCtrl) { "$PrevCtrl (the active pointer) - rebuilt and replaced" }
               else { 'no active.json (the official install) - a local build is made and pointed at' }
Say ("control        : {0}" -f $CtrlNowText)

# ---------- preflight: everything this script will call, before anything is stopped ----------
foreach ($need in @((Join-Path $PSScriptRoot 'pgo_full_build.ps1'), (Join-Path $PSScriptRoot 'add_local_shape_build.ps1'))) {
    if (-not (Test-Path $need)) { Fail "missing $need" }
}
if (-not (Get-Command strata -ErrorAction SilentlyContinue)) { Fail "no strata on the PATH" }
if (-not $ControlDir) { Fail "no Control component found under $CtrlLib" }
if ($Control) {
    if (-not (Test-Path $ControlScript)) { Fail "missing $ControlScript (-Control builds the Control with it)" }
    if (-not (ControlOfficial)) { Fail "no installed official Control under $CtrlLib - a local build takes one over as its base" }
}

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
    if ($Control) {
        $co = ControlOfficial
        $cvPlan = if ($ControlVersion) { $ControlVersion } elseif ($co) { ControlNumber $co.Name $BuildNumber } else { '(no official base)' }
        Say ("  {0}. python package_control_local.py --version {1} --install --repo-terminal --force" -f (++$n), $cvPlan)
        Say ("     builds and installs Control {0} (base {1} + this machine's CPython + this checkout's terminal/), then" -f $cvPlan, $(if ($co) { $co.Name } else { '?' }))
        Say ("     components\control\active.json -> {0}          <- activates the Control (old pointer kept as active.json.bak-<stamp>)" -f $cvPlan)
        Say "     (before the build pass, so a Control that will not build costs no stopped model)"
    }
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
    if ($Control) { Say ("  control: {0}" -f $(if ($PrevCtrl) { "components\control\active.json -> folder '$PrevCtrl'" } else { "delete components\control\active.json (back to the official install)" })) }
    Say "log            : $Log"
    exit 0
}

# ---------- 0. the Control (opt-in): build, install, switch the pointer - before anything is stopped ----------
$CtrlVer = ''
if ($Control) {
    $CtrlVer = BuildControl
} elseif ($PrevCtrl) {
    Say "control        : left as it is ('$PrevCtrl') - pass -Control to rebuild it from this checkout"
} else {
    Say "control        : left as it is (the official install) - pass -Control to build one from this checkout"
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
if ($Control) { Say "Control        : $CtrlVer  (active - built from this checkout's terminal/; serving runs its server.py)" }
Say "measure it     : pwsh -File $(Join-Path $PSScriptRoot 'bench_ab.ps1')     (same-day, same build)"
Say "put back       : strata components use $(if ($PrevEngine) { $PrevEngine } else { 'newest' }) --family qwen"
if ($ShapeDir) { Say "                 pwsh -File $(Join-Path $PSScriptRoot 'add_local_shape_build.ps1') -Shape $ShapeName -Unpin" }
if ($Control) { Say "                 $(if ($PrevCtrl) { "components\control\active.json -> folder '$PrevCtrl'" } else { 'delete components\control\active.json' })" }
Say "log            : $Log"
exit 0
