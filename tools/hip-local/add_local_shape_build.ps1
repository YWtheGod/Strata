<#
add_local_shape_build.ps1 -- put a shape engine built on this PC (q4_lite / Qwen4-35B-A3B) into that model shape's engine
folder as a "-local" package.

  .\add_local_shape_build.ps1                      # from <Work>\build-hip-q4lite-main (the shape's one program)
  .\add_local_shape_build.ps1 -DryRun              # what would be written, nothing copied
  .\add_local_shape_build.ps1 -RestartServe -Preset qw4q2    # ... and restart the model on it (stops serving first)
  .\add_local_shape_build.ps1 -Standalone          # also carry the retired strata-q4-lite.exe; no 0.2.34 package does

Where it lands: %LOCALAPPDATA%\Strata\components\shapes\<shape>\engine\<version>-windows-x86_64-hip-local\
(terminal/strata_control/shape_engine.py: a shape's engine is its own component, beside the Strata engine's
components\engine and never inside it).  There is no add-build for shapes - `strata components add-build` writes the
Strata engine's library only - so this script is the shape's equivalent.

What it does
  1. reads the program build_hip_q4lite.ps1 built - strata.exe, the Strata engine at the q4_lite geometry: the
     manifest's entrypoint, the one `--geometry` has to answer, and (since 0.2.34) the program EVERY Qwen4 build
     runs on - and refuses unless it reports the version and names its geometry.  -Standalone adds the retired
     strata-q4-lite.exe (engine/src/q4lite) beside it;
  2. copies an installed OFFICIAL package of the same shape as the base.  That is not a shortcut around the build: the
     ROCm runtime, the rocBLAS / hipBLASLt Tensile data, the picture readers, the licences and the hipBLASLt tuning
     tables in it are exactly what a HIP engine needs, and hand-assembling them is where a local package breaks
     (add_local_engine_data.ps1 and clean_local_engine_dlls.ps1 exist for the Strata engine's package for that reason);
  3. replaces the program and BUILD.json, and rewrites the manifest: the new version, local:true, no signature, the
     archs this build carries, and the bytes + SHA-256 of every file it names.  A base of 0.1.83 or older still
     carries strata-q4-lite.exe: without -Standalone that file and its manifest entry are taken out, because a
     0.2.34 q4_lite package must not hold it (package_engine.Q4LITE_PACKAGE_BACKENDS is empty and a package that
     names it is refused);
  4. checks the result the way a start does, from the Control's own python: engine_component.verify(full=True) hashes
     every file, and shape_engine.check_geometry / check_program go the steps the start takes;
  5. with -Use, pins the package as the shape's engine.  That step is not optional cosmetics: engine_component.resolve
     never picks a local package by itself (#5114 - "a local build is only ever the chosen engine (the pin above)"), so
     without the pin the official package stays the one a start uses.  The pin is the same one
     `strata components use` writes for the Strata engine, in the shape's own state file:
     components\shapes\<shape>\.updates\state.json -> {"engine": {"pinned": "<folder>"}}.  -Unpin removes it.

Nothing starts or stops a model: a pin decides what the next start resolves, so -RestartServe does the restart for you
(and stops serving first).  Run that from a normal console, not from an assistant session whose own model is the one
being served.
#>
param(
    [string]$Shape = 'q4_lite',
    [string]$MainBuild = '',
    [string]$SoloBuild = '',
    [string]$From = '',
    [string]$Archs = 'gfx1101',
    [switch]$Force,
    [switch]$Standalone,      # also install the retired strata-q4-lite.exe: since 0.2.34 no q4_lite package holds it
    [switch]$Use,             # pin this package as the shape's engine (a local build is never picked by itself)
    [switch]$Unpin,           # drop that pin: the newest official package is used again
    [switch]$RestartServe,
    [string]$Preset = '',
    [switch]$DryRun
)
. (Join-Path $PSScriptRoot 'paths.ps1')

$ErrorActionPreference = 'Continue'
if (-not $MainBuild) { $MainBuild = Join-Path $Work 'build-hip-q4lite-main' }
if (-not $SoloBuild) { $SoloBuild = Join-Path $Work 'build-hip-q4lite' }
$ShapeLib = Join-Path $StrataRoot "components\shapes\$Shape\engine"

function Stop2([string]$m) { Write-Output "STOP: $m"; exit 1 }

# The pin lives in the COMPONENT's state file, one level above engine\ (resolve(root) reads root/.updates/state.json,
# and for a shape root is components\shapes\<shape>).  Measured 12-06: writing it under engine\ is silently ignored.
$stateFile = Join-Path (Split-Path $ShapeLib -Parent) (Join-Path '.updates' 'state.json')

# -Unpin on its own changes no package, so it runs before the build-input checks below.
if ($Unpin) {
    if (-not (Test-Path $stateFile)) { Write-Output "pin        : none to remove ($stateFile does not exist)"; exit 0 }
    $state = $null
    try { $state = Get-Content $stateFile -Raw | ConvertFrom-Json -AsHashtable } catch { Stop2 "cannot read $stateFile ($_)" }
    if ($state['engine'] -and $state['engine'].ContainsKey('pinned')) {
        $was = $state['engine']['pinned']
        $state['engine'].Remove('pinned')
        $state | ConvertTo-Json -Depth 8 | Set-Content -Path $stateFile -Encoding utf8NoBOM
        Write-Output "pin        : removed '$was' from $stateFile - the newest official package is what a start uses again"
    } else {
        Write-Output "pin        : nothing was pinned in $stateFile"
    }
    exit 0
}

# ---------- 1. the program ----------
$exeM = Join-Path $MainBuild 'strata.exe'
$exeS = Join-Path $SoloBuild 'strata-q4-lite.exe'
if (-not (Test-Path $exeM)) { Stop2 "no $exeM - build it first: .\build_hip_q4lite.ps1" }
if ($Standalone -and -not (Test-Path $exeS)) { Stop2 "-Standalone: no $exeS - build it too: .\build_hip_q4lite.ps1 -Standalone" }

# An instrumented (stage-1) program writes a .profraw for every run: keep those out of the component folders.
$ignore = Join-Path $Work 'pgo-profiles\probe-ignore'
New-Item -ItemType Directory -Force -Path $ignore | Out-Null
$env:LLVM_PROFILE_FILE = ((Join-Path $ignore 'shape-package-%p.profraw') -replace '\\', '/')

Push-Location $MainBuild
$verM = (& $exeM --version 2>&1 | Select-Object -First 1)
$geoM = (& $exeM --geometry 2>&1 | Select-Object -First 1)
Pop-Location
$verS = ''
if ($Standalone) {
    Push-Location $SoloBuild
    $verS = (& $exeS --version 2>&1 | Select-Object -First 1)
    Pop-Location
}
Remove-Item Env:LLVM_PROFILE_FILE -ErrorAction SilentlyContinue

$vm = [regex]::Match([string]$verM, '(\d+\.\d+\.\d+(?:\.\d+)?)')
if (-not $vm.Success) { Stop2 "strata.exe answered no version: '$verM'" }
$Version = $vm.Groups[1].Value
if ($geoM -ne $Shape) { Stop2 "strata.exe says --geometry '$geoM', not '$Shape' - build it with .\build_hip_q4lite.ps1 (which passes -DSTRATA_GEOMETRY=$Shape)" }
if ($Standalone -and ([string]$verS -notmatch [regex]::Escape($Version) -or [string]$verS -notmatch 'strata-q4-lite')) {
    Stop2 "strata-q4-lite.exe says '$verS' - expected 'strata-q4-lite $Version' (the two programs must be the same build)"
}
$Target = Join-Path $ShapeLib "$Version-windows-x86_64-hip-local"

Write-Output "shape engine (local): $Shape $Version"
Write-Output "  strata        : $exeM  [$verM, --geometry $geoM]"
if ($Standalone) { Write-Output "  strata-q4-lite: $exeS  [$verS]  (the retired program, -Standalone)" }
Write-Output "  target        : $Target"

# ---------- 2. the official package to derive from ----------
function FolderVersion([string]$name) { $m = [regex]::Match($name, '^(\d+(?:\.\d+)*)'); if ($m.Success) { [version]$m.Groups[1].Value } else { [version]'0.0' } }
$ref = $null
if ($From) {
    $ref = if (Test-Path $From) { (Resolve-Path $From).Path } else { Stop2 "-From points at nothing: $From" }
    if (-not (Test-Path (Join-Path $ref 'engine-component.json'))) { Stop2 "-From $ref holds no engine-component.json" }
} else {
    if (-not (Test-Path $ShapeLib)) { Stop2 "no shape engine folder at $ShapeLib - install the official $Shape package once (the app's Download, or `strata launch` with a $Shape model), or pass -From <package folder>" }
    $cand = @(Get-ChildItem $ShapeLib -Directory |
              Where-Object { $_.Name -notlike '*-local' } |
              Where-Object { Test-Path (Join-Path $_.FullName 'rocm\bin\rocblas\library') } |
              Sort-Object { FolderVersion $_.Name } -Descending)
    if (-not $cand) { Stop2 "$ShapeLib holds no complete official package (one with rocm\bin\rocblas\library) - pass -From <package folder>" }
    $ref = $cand[0].FullName
    if ($cand.Count -gt 1) { Write-Output "  (also installed: $(($cand | Select-Object -Skip 1 | ForEach-Object { $_.Name }) -join ', '))" }
}
$refMan = Get-Content (Join-Path $ref 'engine-component.json') -Raw | ConvertFrom-Json -AsHashtable
$refShape = [string]$refMan['shape']
if ($refShape -ne $Shape) { Stop2 "$ref is the '$refShape' shape, not '$Shape'" }
Write-Output "  base          : $ref ($($refMan['version']), $($refMan['id']), variant '$($refMan['variant'])')"

# The base is the newest COMPLETE official package installed, and it supplies the ROCm runtime, the Tensile libraries,
# the hipBLASLt tables and the licences.  Deriving a new engine from an older base has worked on this machine every
# time so far (0.1.75 through 0.1.83 all came off the 0.1.76 package), but say it out loud when the two differ: the
# release carries a shape package of the same version (strata-q4-lite-<version>-windows-x86_64-hip-<variant>.tar.gz),
# and installing it - the app's Download, or `strata launch` with a $Shape model - makes the base match the build.
$baseTrip  = (($refMan['version'] -split '\.') | Select-Object -First 3) -join '.'
$buildTrip = (($Version -split '\.') | Select-Object -First 3) -join '.'
if ($baseTrip -ne $buildTrip) {
    Write-Output "  NOTE base     : the newest official $Shape package installed is $baseTrip, this build is $buildTrip (0.1.76 has been the base here since 0.1.75 and every one of those engines served fine)"
}

if ((Test-Path $Target) -and -not $Force -and -not $DryRun) { Stop2 "$Target already exists - delete it first (or pass -Force to overwrite it in place)" }

if ($DryRun) {
    Write-Output "dry run: nothing was copied or written"
    if ((Test-Path $Target) -and -not $Force) { Write-Output "NOTE         : $Target already exists - a real run needs -Force (or remove it first)" }
    Write-Output "would copy   : $ref -> $Target"
    Write-Output ("would replace: {0}{1}, BUILD.json" -f 'strata.exe', $(if ($Standalone) { ', strata-q4-lite.exe' } else { '' }))
    if (-not $Standalone) { Write-Output "would remove : strata-q4-lite.exe and its manifest entry when the base still has them (0.2.34: no q4_lite package holds that program)" }
    Write-Output "would rewrite: engine-component.json  version=$Version local=true signature=null archs=$Archs"
    exit 0
}

# ---------- 3. copy the base, then the two programs ----------
if (Test-Path $Target) {
    Write-Output "  -Force: removing the existing $Target"
    Remove-Item $Target -Recurse -Force
}
New-Item -ItemType Directory -Force -Path $ShapeLib | Out-Null
$t0 = Get-Date
Write-Output "copying the base package ($(@(Get-ChildItem $ref -Recurse -File).Count) files, ~600 MB) ..."
$rc = 0
if (Get-Command robocopy -ErrorAction SilentlyContinue) {
    & robocopy $ref $Target /E /NFL /NDL /NJH /NJS /NP /R:1 /W:1 | Out-Null
    $rc = $LASTEXITCODE                       # robocopy: 0-7 are success, 8 and up are failures
    if ($rc -ge 8) { Stop2 "robocopy failed (exit $rc)" }
} else {
    Copy-Item $ref $Target -Recurse -Force
}
Write-Output ("  copied in {0:N0} s; {1} files, {2:N1} MB" -f ((Get-Date) - $t0).TotalSeconds,
              @(Get-ChildItem $Target -Recurse -File).Count,
              ((Get-ChildItem $Target -Recurse -File | Measure-Object Length -Sum).Sum / 1MB))

# A path beyond MAX_PATH would fail the hashing below and the engine's own library path: say it here, not there.
$long = @(Get-ChildItem $Target -Recurse -File | Where-Object { $_.FullName.Length -ge 250 })
if ($long) { Write-Output ("  WARN path length: {0} file(s) at 250+ characters, longest {1}: {2}" -f $long.Count, ($long | Measure-Object { $_.FullName.Length } -Maximum).Maximum, ($long | Sort-Object { $_.FullName.Length } -Descending | Select-Object -First 1).FullName.Substring($Target.Length + 1)) }

Copy-Item $exeM (Join-Path $Target 'strata.exe') -Force
Write-Output "  replaced: strata.exe"
if ($Standalone) {
    Copy-Item $exeS (Join-Path $Target 'strata-q4-lite.exe') -Force
    Write-Output "  replaced: strata-q4-lite.exe too (-Standalone)"
} else {
    # Since 0.2.34 no q4_lite package holds the standalone program (package_engine.Q4LITE_PACKAGE_BACKENDS is empty
    # and a package that names it is refused).  A base of 0.1.83 or older still carries it: take it out of the copy,
    # and take its manifest entry out below, or verify() looks for a file this package does not have.
    $stale = @(Get-ChildItem $Target -File -ErrorAction SilentlyContinue | Where-Object { $_.Name -like 'strata-q4-lite*' })
    foreach ($f in $stale) { Remove-Item $f.FullName -Force; Write-Output "  removed : $($f.Name)  (the retired program; -Standalone keeps it)" }
}

# ---------- 4. BUILD.json: the base's fields (lib_dirs, the picture readers, rocm, hipblaslt) plus what is local ----------
function PgoNote([string]$buildDir) {
    $cache = Join-Path $buildDir 'CMakeCache.txt'
    if (-not (Test-Path $cache)) { return 'unknown (no CMakeCache.txt)' }
    $f = [regex]::Match((Get-Content $cache -Raw), '(?m)^CMAKE_CXX_FLAGS:STRING=(.*)$').Groups[1].Value.Trim()
    if ($f -match 'fprofile-generate') { return 'stage-1: instrumented (-fprofile-generate), writes .profraw on exit' }
    $u = [regex]::Match($f, '-fprofile-use=(\S+)').Groups[1].Value
    if ($u) { return "stage-2: profile-guided from $u" }
    return 'no PGO'
}
$commit = ''
$top = (& git -C $RepoRoot rev-parse --show-toplevel 2>$null)
if ($LASTEXITCODE -eq 0 -and $top) { $commit = ((& git -C $top rev-parse --short HEAD 2>$null) | Out-String).Trim() }
$clang = Join-Path $Rocm 'lib/llvm/bin/clang++.exe'
$toolchain = if (Test-Path $clang) { ((& $clang --version 2>&1) | Select-Object -First 1) } else { '(clang not found)' }
$build = Get-Content (Join-Path $ref 'BUILD.json') -Raw | ConvertFrom-Json -AsHashtable
$build['source']   = "local build: $MainBuild"
$build['backend']  = 'hip'
$build['platform'] = 'windows-x64'
$build['version']  = $Version
$build['archs']    = @(($Archs -split '[;,\s]+') | Where-Object { $_ })
$build['commit']   = $commit
$build['toolchain'] = $toolchain
$build['pgo']      = (PgoNote $MainBuild)
$build['built_at'] = (Get-Item (Join-Path $Target 'strata.exe')).LastWriteTime.ToString('yyyy-MM-dd HH:mm:ss')
$progs = @('strata.exe')
if ($Standalone) { $progs += 'strata-q4-lite.exe' }
$build['programs'] = $progs
$build['shape']    = $Shape
$build | ConvertTo-Json -Depth 5 | Set-Content -Path (Join-Path $Target 'BUILD.json') -Encoding utf8NoBOM
Write-Output "  BUILD.json: source=local, version=$Version, archs=$Archs, pgo=$(PgoNote $MainBuild), lib_dirs=$($build['lib_dirs'] -join ',')"

# ---------- 5. the manifest: version, local marker, no signature, every hash ----------
$man = Get-Content (Join-Path $ref 'engine-component.json') -Raw | ConvertFrom-Json -AsHashtable
$man['version']     = $Version
$man['local']       = $true
$man['signature']   = $null                       # a local build is not signed; the signature of the base covers the base's bytes
$man['build_id']    = "local:$MainBuild"
$man['archs']       = @(($Archs -split '[;,\s]+') | Where-Object { $_ })
$man['min_runtime'] = $null                          # no floor: a local package is pinned by hand. An OFFICIAL hip q4_lite package must name one (0.1.84, the first Control that routes every AMD tier to strata; build_hip_linux.sh refuses a SHAPE=q4_lite package without MIN_RUNTIME), because an older Control has to keep its older package.
$man['variant']     = ''                          # the folder name says -local, as every local package in the engine library does
$man['notes']       = "built on this computer (tools/hip-local/build_hip_q4lite.ps1); not signed by Strata"

$keep = @($man['files'])
if (-not $Standalone) {
    $keep = @($man['files'] | Where-Object { ([string]$_['path']) -notmatch '^strata-q4-lite(\.exe)?$' })
    if ($keep.Count -lt $man['files'].Count) { Write-Output "  manifest: dropped $($man['files'].Count - $keep.Count) entry naming strata-q4-lite (the retired program)" }
}
$man['files'] = $keep

$listed = @{}
foreach ($e in $man['files']) { $listed[([string]$e['path']).ToLower()] = $e }
# The program(s) and BUILD.json are in the base manifest; add an entry for anything the base did not list, so the
# verify() covers what this package actually runs.
$wanted = @('strata.exe', 'BUILD.json')
if ($Standalone) { $wanted += 'strata-q4-lite.exe' }
foreach ($rel in $wanted) {
    if (-not $listed.ContainsKey($rel)) {
        $man['files'] += @{ path = $rel; sha256 = ''; bytes = 0 }
        Write-Output "  manifest: added an entry for $rel (the base did not list it)"
    }
}

$fixed = 0; $gone = 0
foreach ($e in $man['files']) {
    $p = Join-Path $Target ([string]$e['path'] -replace '/', '\')
    if (-not (Test-Path $p)) { Write-Output ("  MISSING {0}" -f $e['path']); $gone++; continue }
    $item = Get-Item $p
    $sha = (Get-FileHash $p -Algorithm SHA256).Hash.ToLower()
    if ([int64]$e['bytes'] -ne $item.Length -or ([string]$e['sha256']).ToLower() -ne $sha) {
        Write-Output ("  hash  {0,-24} {1,12} bytes  {2}" -f $e['path'], $item.Length, $sha.Substring(0, 12))
        $e['bytes'] = [int64]$item.Length
        $e['sha256'] = $sha
        $fixed++
    }
}
Write-Output ("  manifest: $($man['files'].Count) entries, $fixed rewritten, $gone missing")
if ($gone) { Stop2 "$gone file(s) the manifest names are not in $Target - the copy is incomplete" }

$man | ConvertTo-Json -Depth 8 | Set-Content -Path (Join-Path $Target 'engine-component.json') -Encoding utf8NoBOM

# ---------- 6. the pin: a local build is only ever the chosen engine (engine_component.resolve, #5114) ----------
if ($Use) {
    $state = @{}
    if (Test-Path $stateFile) {
        try { $state = Get-Content $stateFile -Raw | ConvertFrom-Json -AsHashtable } catch { Write-Output "  (unreadable state file, writing a fresh one: $_)" }
    }
    if (-not $state) { $state = @{} }
    if (-not $state['engine'] -or $state['engine'] -isnot [hashtable]) { $state['engine'] = @{} }
    $state['engine']['pinned'] = (Split-Path $Target -Leaf)
    if (-not $state['schema_version']) { $state['schema_version'] = 1 }
    New-Item -ItemType Directory -Force -Path (Split-Path $stateFile -Parent) | Out-Null
    $state | ConvertTo-Json -Depth 8 | Set-Content -Path $stateFile -Encoding utf8NoBOM
    Write-Output "pin        : $(Split-Path $Target -Leaf) in $stateFile"
} else {
    Write-Output "pin        : not written (-Use pins it; without a pin a start keeps using the newest official package)"
}

# ---------- 7. check it the way a start does ----------
if (-not $ControlPy -or -not (Test-Path $ControlPy)) { Stop2 "no Control interpreter at $ControlPy - cannot run the start check" }
$check = Join-Path $env:TEMP 'strata-shape-check.py'
@'
import os
import sys
from pathlib import Path
from strata_control import engine_component as ec, shape_engine as se
shape, comp, folder, use = sys.argv[1], Path(sys.argv[2]), Path(sys.argv[3]), sys.argv[4] == "1"
want_solo = sys.argv[5] == "1"                      # -Standalone: the retired program is expected in the package
root = se.root(shape, comp)
cid = se.component_id(shape)
try:
    c = ec.read_manifest(folder, cid)      # the package as written: id, shape, entrypoint, files
    ec.verify(c, full=True)                # every file's size and SHA-256; unsigned is fine (no STRATA_REQUIRE_SIGNED_COMPONENTS)
except Exception as exc:
    print(f"FAIL verify: {type(exc).__name__}: {exc}")
    raise SystemExit(1)
print(f"verify ok  : {c.version} local={bool(c.local)} signed={bool(c.signature)} variant='{c.variant or ''}' archs={','.join(c.archs)} files={len(c.files)}")
print(f"entrypoint : {c.exe}")
# The library folders a start puts on the path (engine_component.package_lib_dirs): rocm\bin holds the ROCm DLLs.
var = "PATH" if sys.platform == "win32" else "LD_LIBRARY_PATH"
dirs = [str(d) for d in ec.package_lib_dirs(c.root)]
env = dict(os.environ)
env[var] = os.pathsep.join(dirs + ([env[var]] if env.get(var) else []))
print(f"lib dirs   : {';'.join(dirs)}")
ok, why = se.check_geometry(Path(c.exe), shape, env=env)
print(f"geometry   : {'ok' if ok else 'FAIL'} {why}")
ok2 = True
if want_solo:
    solo = ec.program_path(Path(c.exe), 'strata-q4-lite')
    ok2, why2 = se.check_program(solo, 'strata-q4-lite', env=env)
    print(f"extra prog : {solo} {'ok' if ok2 else 'FAIL'} {why2}")
else:
    held = [f[0] for f in c.files if str(f[0]).lower().startswith("strata-q4-lite")]   # c.files items are (rel_path, sha256, bytes) tuples
    print(f"extra prog : none (0.2.34: every Qwen4 build runs on the entrypoint){'  FAIL still in the package: ' + ', '.join(held) if held else ''}")
    ok2 = not held
# What a start would actually pick: the pin (a local build) or the newest official package.
try:
    chosen = ec.resolve(root, component_id=cid)
    print(f"resolve    : {chosen.root.name}{'  <- this package' if chosen.root == folder else '  (this package is not chosen)'}")
    if use and chosen.root != folder:
        print(f"FAIL the pin did not take effect: {root / ec.UPDATE_STATE} -> engine.pinned must be {folder.name}")
        raise SystemExit(1)
except Exception as exc:
    print(f"resolve    : FAIL {type(exc).__name__}: {exc}")
    raise SystemExit(1)
raise SystemExit(0 if (ok and ok2) else 1)
'@ | Set-Content -Path $check -Encoding utf8NoBOM
# The Control's modules (strata_control, serve, ...) sit at the component's root, not in its python\ folder: the
# interpreter finds them from that folder, which is how the launcher runs it (and where strata_tokenizer.py lives).
$wasPyPath = $env:PYTHONPATH
$env:PYTHONPATH = if ($wasPyPath) { $ControlDir + ';' + $wasPyPath } else { $ControlDir }
Push-Location $ControlDir
& $ControlPy $check $Shape (Join-Path $StrataRoot 'components') $Target $(if ($Use) { '1' } else { '0' }) $(if ($Standalone) { '1' } else { '0' }) 2>&1 | ForEach-Object { Write-Output "  $_" }
$code = $LASTEXITCODE
Pop-Location
if ($wasPyPath) { $env:PYTHONPATH = $wasPyPath } else { Remove-Item Env:PYTHONPATH -ErrorAction SilentlyContinue }
Remove-Item $check -Force -ErrorAction SilentlyContinue
if ($code -ne 0) { Stop2 "the package does not pass the start check (see above) - delete $Target (and -Unpin if it was pinned)" }

Write-Output ""
if ($Use) {
    Write-Output "RESULT: installed and pinned $Target"
    Write-Output "  a start of a $Shape model resolves it (a local build is chosen only by the pin); nothing restarted now"
} else {
    Write-Output "RESULT: installed $Target (not pinned)"
    Write-Output "  a start of a $Shape model keeps using the newest official package - run this with -Use to make it the shape's engine"
}
Write-Output "  restart it : strata launch --preset $(if ($Preset) { $Preset } else { '<the model''s preset>' }) --yes --no-tui --restart"
Write-Output "               (stops serving first; the model load takes minutes; the official package stays installed)"
Write-Output "  back out   : .\add_local_shape_build.ps1 -Unpin     (the official package is used again)"
Write-Output "               then delete $Target"

if ($RestartServe) {
    if (-not $Preset) { Stop2 "-RestartServe needs -Preset <name> (the launch profile to restart)" }
    Write-Output "restarting preset '$Preset' on the new package: this stops the model that is serving now"
    & strata launch --preset $Preset --yes --no-tui --restart 2>&1 | ForEach-Object { Write-Output "  $_" }
    if ($LASTEXITCODE -ne 0) { Stop2 "the restart failed (exit $LASTEXITCODE) - the engine log says why (components\..\launch\<preset>.engine.log)" }
}
exit 0
