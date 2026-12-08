<#
add_local_build.ps1 -- put an engine built on this PC into Strata's engine library as a "-local" package.

  .\add_local_build.ps1 -BuildDir $Work\build-hip-pgo1
  .\add_local_build.ps1 -BuildDir $Work\build-hip-pgo2 -Use

What it does
  1. asks <BuildDir>\strata.exe what version it is (`--version`, no GPU work, ~1 s), and writes BUILD.json
     into the build folder: a hand-run cmake folder has no build record, so without it the package would
     not say which backend / which card architectures / which flags and toolchain made it;
  2. runs `strata components add-build <BuildDir> --backend hip`: strata.exe + every *.dll + BUILD.json
     are copied into <components>\engine\<version>-windows-x86_64-hip-local\ with a SHA-256 manifest
     and local:true (Strata never picks such a package by itself - it runs only because you chose it);
  3. reads the engine library back, shows the new package, and copies in the GEMM data a HIP engine
     needs but add-build never carries (rocblas / hipblaslt / rocm / tuning, see
     add_local_engine_data.ps1) - without it the package installs fine and then dies at GPU init;
  4. prints the command that activates it.

Nothing is stopped and nothing is switched here unless -Use is given. While an engine is serving, add-build
finishes the copy and then answers "busy" (exit 7) because it also wants to switch - that is expected: the
package IS installed. Activate it with pgo_agent_session.ps1 -Phase activate (stop -> use -> start -> verify,
with rollback), or by hand: stop serving, `strata components use <folder> --family qwen`, start serving again.
#>
param(
    [Parameter(Mandatory = $true)][string]$BuildDir,
    [string]$Backend = 'hip',
    [string]$Root = '',
    [string]$Archs = 'gfx1101',
    [switch]$Use
)
. (Join-Path $PSScriptRoot 'paths.ps1')
if (-not $Root) { $Root = $Work }

$ErrorActionPreference = 'Continue'

if (-not (Test-Path $BuildDir)) { Write-Error "no such build folder: $BuildDir"; exit 2 }
$BuildDir = (Resolve-Path $BuildDir).Path
$exe      = Join-Path $BuildDir 'strata.exe'
if (-not (Test-Path $exe)) { Write-Error "$BuildDir has no strata.exe"; exit 2 }
if (-not (Get-Command strata -ErrorAction SilentlyContinue)) { Write-Error "no strata command on the PATH"; exit 2 }

# An instrumented (PGO stage-1) strata.exe writes a .profraw wherever its cwd is. Route the profiles this
# script's own `--version` probes write into the profile tree, so the build folder and the component folder
# stay clean and the samples are kept where pgo_merge.ps1 can find them.
$probeDir = Join-Path $Root 'pgo-profiles\packaging'
New-Item -ItemType Directory -Force -Path $probeDir | Out-Null
$env:LLVM_PROFILE_FILE = ((Join-Path $probeDir 'add-build-check-%p.profraw') -replace '\\', '/')

# 1. the version this binary reports is what names the package
$vtxt = (& $exe --version 2>&1) -join "`n"
if ($LASTEXITCODE -ne 0) { Write-Error "the engine does not run on this CPU (exit $LASTEXITCODE): $vtxt"; exit 5 }
$version = [regex]::Match($vtxt, '(\d+\.\d+\.\d+(?:\.\d+)?)').Groups[1].Value
if (-not $version) { Write-Error "`--version` answered without a version number: $vtxt"; exit 5 }
Write-Output "engine binary : $exe"
Write-Output "reports       : $(($vtxt -split "`n")[0])"

# A rerun of the same version (the build number is pinned at 37) meets the package already there, and
# add-build refuses that ("already added ... remove it first").  Clear the slot before asking for it.
$pkg    = "$version-windows-x86_64-hip-local"
$pkgDir = Join-Path $EngLib $pkg
if (Test-Path $pkgDir) {
    if (@(Get-Process strata, strata-q4-lite -ErrorAction SilentlyContinue).Count -gt 0) {
        Write-Error "engine $pkg is installed and an engine is serving - stop it first (strata launch --stop), then re-run"
        exit 7
    }
    # `components remove` refuses the ACTIVE engine - "This is the engine in use. Switch to another one
    # first" - and the pin alone is enough to block it: nothing has to be running (engine_library.py's
    # _decorate marks active rows undelatable).  Switch the pin to any other installed engine first, and
    # let add-build move it back to the package it just wrote.  `newest` is not a safe fallback here: on a
    # rerun the package being replaced IS the newest engine, so `use newest` answers "already" and removes
    # nothing (measured 12-08).
    $away = ''
    try {
        $rows = (& strata components engines --output json 2>$null | Out-String | ConvertFrom-Json).families |
                ForEach-Object { $_.engines } | Where-Object { $_.folder -ne $pkg -and $_.fits -and -not $_.active }
        $off = @($rows | Where-Object { -not $_.local } | Select-Object -First 1)
        if (-not $off) { $off = @($rows | Select-Object -First 1) }
        if ($off) { $away = $off[0].folder }
    } catch { }
    if ($away) {
        Write-Output "switching the pin away from $pkg : strata components use $away --family qwen"
        & strata components use $away --family qwen --output json 2>&1 | ForEach-Object { "  $_" }
    }
    Write-Output "same version already installed : removing $pkg so this build can take its slot"
    & strata components remove $pkg --family qwen --output json 2>&1 | ForEach-Object { "  $_" }
    if ($LASTEXITCODE -ne 0 -or (Test-Path $pkgDir)) {
        if (-not $away) { Write-Error "$pkg is the only installed engine, so nothing can hold the pin while it is deleted - install another engine first, then re-run" }
        & strata components remove $pkg --family qwen --output json 2>&1 | ForEach-Object { "  $_" }
    }
    if (Test-Path $pkgDir) {
        Write-Error "$pkgDir is still there - remove it by hand (strata components remove $pkg --family qwen), then re-run"
        exit 1
    }
}

# 2. BUILD.json: the build record for the package (backend, cards, toolchain, flags, source commit)
$rocm = $Rocm
$clang = Join-Path $ROCM 'lib/llvm/bin/clang++.exe'
$toolchain = if (Test-Path $clang) { ((& $clang --version 2>&1) | Select-Object -First 1) } else { '(clang not found)' }
# The pip package installs the import folder as _rocm_sdk_devel but names its metadata rocm_sdk_devel-<ver>.dist-info.
$rocmVer = ''
$dist = @(Get-ChildItem (Split-Path $ROCM -Parent) -Directory -ErrorAction SilentlyContinue |
          Where-Object { $_.Name -match '^(?:_?)rocm_sdk_devel-(.+)\.dist-info$' } | Select-Object -First 1)
if ($dist) { $rocmVer = [regex]::Match($dist[0].Name, '^(?:_?)rocm_sdk_devel-(.+)\.dist-info$').Groups[1].Value }

# cmake says which source tree and which flags built this folder: read them instead of restating them.
$cache = Join-Path $BuildDir 'CMakeCache.txt'
$src = ''; $cxxFlags = ''
if (Test-Path $cache) {
    $raw = Get-Content $cache -Raw
    # CMakeCache.txt is CRLF: without Trim the values carry a trailing \r into BUILD.json.
    $src = [regex]::Match($raw, '(?m)^CMAKE_HOME_DIRECTORY:INTERNAL=(.*)$').Groups[1].Value.Trim()
    $cxxFlags = [regex]::Match($raw, '(?m)^CMAKE_CXX_FLAGS:STRING=(.*)$').Groups[1].Value.Trim()
}
$pgu = [regex]::Match($cxxFlags, '-fprofile-use=(\S+)').Groups[1].Value
$pgoNote = if ($cxxFlags -match 'fprofile-generate') { "stage-1: instrumented (-fprofile-generate), writes .profraw on exit" }
           elseif ($pgu) { "stage-2: profile-guided from $pgu" } else { 'no PGO' }
$commit = ''
if ($src -and (Test-Path $src)) {
    $top = (& git -C $src rev-parse --show-toplevel 2>$null)
    if ($LASTEXITCODE -eq 0 -and $top) { $commit = ((& git -C $top rev-parse --short HEAD 2>$null) | Out-String).Trim() }
}
$record = [ordered]@{
    source     = "local build: $BuildDir"
    backend    = $Backend
    platform   = 'windows-x64'
    version    = $version
    archs      = @(($Archs -split '[;,\s]+') | Where-Object { $_ })
    rocm       = $rocmVer
    toolchain  = $toolchain
    host_flags = $cxxFlags
    pgo        = $pgoNote
    src_tree   = $src
    commit     = $commit
    built_at   = (Get-Item $exe).LastWriteTime.ToString('yyyy-MM-dd HH:mm:ss')
}
$recordPath = Join-Path $BuildDir 'BUILD.json'
$record | ConvertTo-Json -Depth 5 | Set-Content -Path $recordPath -Encoding utf8
Write-Output "build record  : $recordPath  ($pgoNote; rocm $(if ($rocmVer) { $rocmVer } else { 'unknown' }); commit $(if ($commit) { $commit } else { 'unknown' }))"

# 3. add it. add-build runs the engine itself as a check and copies strata.exe + *.dll + BUILD.json.
$dlls = @(Get-ChildItem $BuildDir -Filter '*.dll')
$mb = ((Get-Item $exe).Length + ($dlls | Measure-Object Length -Sum).Sum) / 1MB
Write-Output ("packaging     : {0} files, {1:N1} MB (strata.exe + {2} dlls + BUILD.json)" -f ($dlls.Count + 2), $mb, $dlls.Count)
$out = (& strata components add-build $BuildDir --backend $Backend --output json 2>&1) -join "`n"
$code = $LASTEXITCODE
Write-Output "add-build exit: $code"
Write-Output ($out.Trim() -split "`n" | ForEach-Object { "  $_" })
# A failed add-build (e.g. exit 2: the package is already there) must stop here: the library check below
# would find the OLD package still listed and call this run installed - the collection then profiles the
# old engine and writes no profraw (measured 12-08, a rerun of a pinned build number).
if ($code -ne 0) {
    Write-Output "RESULT: add-build failed (exit $code) - the stage-1 package was NOT installed"
    exit 1
}

# 4. read the engine library back - the exit code alone does not say the package landed
$pkg = "$version-windows-x86_64-hip-local"
$j = $null
try { $j = & strata components engines --output json 2>$null | Out-String | ConvertFrom-Json } catch { }
$entry = if ($j) { $j.families | ForEach-Object { $_.engines } | Where-Object { $_.folder -eq $pkg } | Select-Object -First 1 } else { $null }
if (-not $entry) {
    Write-Output "RESULT: the package is NOT in the engine library. Nothing was switched. Fix the reason above and run again."
    if ($code -eq 0) { Write-Output "(add-build claimed success but the library does not list $pkg - check the copy above.)" }
    exit 1
}
$pkgPath = Join-Path $env:LOCALAPPDATA "Strata\components\engine\$pkg"
$man = $null
try { $man = Get-Content (Join-Path $pkgPath 'engine-component.json') -Raw | ConvertFrom-Json } catch { }
$bytes = if ($man) { ($man.files | Measure-Object bytes -Sum).Sum / 1MB } else { $mb }
$nfile = if ($man) { $man.files.Count } else { '?' }
$archList = if ($man) { $man.archs -join ',' } else { '(unreadable manifest)' }
Write-Output ("RESULT: installed {0}  [{1} files, {2:N1} MB, local={3}, archs={4}]" -f $pkg, $nfile, $bytes, $man.local, $archList)
Write-Output "  folder      : $pkgPath"

# 5. the GEMM data add-build never copies. `add-build` takes strata.exe, the top-level *.dll and
#    BUILD.json only (local_engine.py::_files skips subfolders), but a HIP engine reads its Tensile
#    libraries from <pkg>\rocblas\library next to the exe. Without them the engine dies ~50 s into
#    GPU init, after the weights are already in, and never answers READY. This is why the working
#    0.1.70-windows-x86_64-hip-local package has rocblas/hipblaslt/rocm/tuning folders that
#    add-build did not make - they were copied in by hand. Do it for every package from now on.
$dataScript = Join-Path $PSScriptRoot 'add_local_engine_data.ps1'
if (-not (Test-Path $dataScript)) {
    Write-Output "gemm data     : STOP - $dataScript is missing, and this package cannot serve without the data."
    Write-Output "                restore the script, then: pwsh -File add_local_engine_data.ps1 -Pkg $pkg"
    exit 1
}
Write-Output "gemm data     : copying rocblas / hipblaslt / rocm / tuning into $pkg"
$dout = (& $dataScript -Pkg $pkg 2>&1 | Out-String)
$dcode = $LASTEXITCODE
foreach ($l in ($dout.Trim() -split "`n")) { Write-Output "  $l" }
if ($dcode -ne 0) {
    Write-Output "RESULT: installed, but the GEMM data copy failed (exit $dcode) - this engine cannot serve."
    Write-Output "        fix it by hand: pwsh -File $dataScript -Pkg $pkg   (then activate)"
    exit 1
}
$all = @(Get-ChildItem $pkgPath -Recurse -File)
Write-Output ("gemm data     : {0} now holds {1} files, {2:N1} MB" -f $pkg, $all.Count, (($all | Measure-Object Length -Sum).Sum / 1MB))
if ($entry.active) {
    Write-Output "  in use      : yes (it is now the engine serving the model)"
} else {
    Write-Output "  in use      : no"
    if ($Use) {
        $u = (& strata components use $pkg --family qwen --output json 2>&1) -join "`n"
        Write-Output "  use exit    : $LASTEXITCODE -> $($u.Trim())"
        if ($LASTEXITCODE -eq 7) {
            Write-Output "  busy: an engine is serving, so the switch was refused. Use pgo_agent_session.ps1 -Phase activate,"
            Write-Output "  or do it by hand (stop -> use -> start): see tools\hip-local\switch-local-engine.ps1 for the sequence."
        }
    } else {
        Write-Output "  activate it : strata components use $pkg --family qwen   (only while nothing is serving)"
        Write-Output "                or: .\pgo_agent_session.ps1 -Phase activate -Pkg $pkg"
    }
}
Write-Output "  back out    : strata components use 0.1.70-windows-x86_64-hip-rdna3 --family qwen   (switch away first)"
Write-Output "                then: strata components remove $pkg --family qwen"
if ($code -eq 7) { Write-Output "note: add-build's own switch was refused because an engine is serving (exit 7). Expected: the package is installed, you switch when you are ready." }
if (Test-Path (Join-Path $env:LOCALAPPDATA "Strata\components\engine\$version-windows-x86_64-hip-local\strata.exe")) {
    $other = @(Get-ChildItem (Join-Path $env:LOCALAPPDATA 'Strata\components\engine') -Directory -Filter '*-local' | Where-Object { $_.Name -ne $pkg })
    if ($other) { Write-Output "other local packages: $(($other | ForEach-Object { $_.Name }) -join ', ') - `strata components remove <folder> --family qwen` deletes one after switching away from it." }
}
exit 0
