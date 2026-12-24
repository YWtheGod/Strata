<#
build_glimmer_hip.ps1 -- build the Meta Muse-Glimmer 1.5 30B engine (`strata-glimmer`, shape `glimmer`)
for this PC's AMD card, package it, and install it into components\shapes\glimmer\engine as a "-local"
package.  Non-PGO by design: the PGO collection load needs a model file to run, and no Muse-Glimmer GGUF
is on this PC yet; when one arrives, the collection profile can be added the way nemochonk/q4_lite got theirs.

  .\build_glimmer_hip.ps1 -DryRun        # the plan (cmake line, version, target folder); nothing is run
  .\build_glimmer_hip.ps1                # configure + build + package + install (not pinned)
  .\build_glimmer_hip.ps1 -Use           # ... and pin it as the glimmer shape's engine
  .\build_glimmer_hip.ps1 -From package  # skip the build steps; package the exe already in the build dir
  .\build_glimmer_hip.ps1 -Archs "gfx1100;gfx1101"   # more than one card (semicolon list)

Where it lands: %LOCALAPPDATA%\Strata\components\shapes\glimmer\engine\<version>-windows-x86_64-hip-local\
(terminal/strata_control/shape_engine.py: a shape's engine is its own component, beside the Strata engine's
components\engine and never inside it).  There is no add-build for shapes - `strata components add-build`
writes the Strata engine's library only - so this script is the shape's equivalent, in the same from-scratch
shape as build_nemochonk_hip.ps1.  The package holds the engine exe (the component entrypoint
`strata-glimmer.exe`), the DLLs it imports, BUILD.json, the licences, and a manifest with local:true, no
signature, the archs this build carries.

What the build uses: engine/src/glimmer/CMakeLists.txt configured standalone with -DSTRATA_ENABLE_HIP=ON
(the hip/ subdirectory carries no CMakeLists of its own; the main tree's STRATA_BUILD_GLIMMER option is the
CUDA-only lane and is not used here).  The cleanroom AMD HIP backend is ZERO-BLAS: it links hip::host and
Threads only - no hipBLAS, no rocBLAS, no hipBLASLt (engine/src/glimmer/CMakeLists.txt's STRATA_ENABLE_HIP
branch) - so, unlike the nemochonk package, this one needs NO rocBLAS/hipBLASLt Tensile data beside the exe.
Since 0.2.41 (tools/packaging/binary_deps.py, #10846/#10899) a Windows HIP package MUST bundle amdhip64_*.dll,
so the package step stages the toolchain's ROCm runtime (amdhip64_*.dll, amd_comgr*.dll, rocm_kpack*.dll) from
$Rocm\bin exactly as the upstream tools/packaging/glimmer/build.py does.  amd_comgr*.dll is loaded by the HIP
runtime with LoadLibrary (not a PE import), so package_engine.py cannot discover it on its own; without it the
SDK's amdhip64_7.dll fails hipGetDeviceCount with "no ROCm-capable device is detected".
Toolchain: the pip ROCm SDK + AMD clang (the configure_hip.ps1 pattern of this folder), Ninja, Release, no PGO.

Version: the shared engine version of engine/CMakeLists.txt (0.1.90) plus this folder's build number
(-BuildNumber, default 37 as every local build here): 0.1.90.37, passed to CMake as -DGLIMMER_VERSION (the
tree's own fallback parses only three segments, so the four-segment local number must be given explicitly).
The exe must say it on its `--version` first line ("strata-glimmer 0.1.90.37 (muse-glimmer)"), as
shape_engine._test_start and the manifest check require.

Nothing here reads graphics memory: compiling produces fatbin, packaging hashes files, and the start check
runs `--version` (no GPU init, no model).  `strata launch --family glimmer` is what puts the engine on the
card - run it from a normal console, not from a session whose own model is the one being served.  A local
package is never picked by itself (engine_component.resolve #5114): -Use writes the pin
components\shapes\glimmer\.updates\state.json -> {"engine": {"pinned": "<folder>"}}.
#>
param(
    [string]$Archs = 'gfx1101',
    [int]$BuildNumber = 37,
    [string]$Version = '',
    [string]$VS = 'C:\Program Files\Microsoft Visual Studio\18\Community',
    [int]$Jobs = 0,                  # 0 = the CPU count
    [string]$From = '',              # env | configure | build | package | install - run this step and the ones after it
    [switch]$Force,                  # overwrite an existing target package folder
    [switch]$Use,                    # pin the package as the glimmer shape's engine
    [switch]$DryRun
)
. (Join-Path $PSScriptRoot 'paths.ps1')

$ErrorActionPreference = 'Continue'
$Shape = 'glimmer'
$Program = 'strata-glimmer'
$ShapeLib = Join-Path $StrataRoot "components\shapes\$Shape\engine"
$stateFile = Join-Path (Split-Path $ShapeLib -Parent) (Join-Path '.updates' 'state.json')
$BuildDir = Join-Path $Work 'build-glimmer-hip'
$OutDir   = Join-Path $Work 'out-glimmer'
$StageDir = Join-Path $Work 'stage-glimmer'
$SrcTree  = Join-Path $RepoRoot 'engine\src\glimmer'
$Log      = Join-Path $Work 'build-glimmer-hip.log'

function Stop2([string]$m, [string]$resume) {
    Write-Output "STOP: $m"
    if ($resume) { Write-Output "resume: .\build_glimmer_hip.ps1 $resume" }
    exit 1
}
$steps = @('env', 'configure', 'build', 'package', 'install')
if ($From -and ($steps -notcontains $From)) { Stop2 "-From must be one of $($steps -join ' | ')" '' }
$start = if ($From) { $steps.IndexOf($From) } else { 0 }
function Do([string]$s) { return $steps.IndexOf($s) -ge $start }

# ---------- version ----------
$shared = Select-String -Path (Join-Path $RepoRoot 'engine\CMakeLists.txt') -Pattern 'project\(strata VERSION ([0-9]+(\.[0-9]+)*)' | Select-Object -First 1
if (-not $shared) { Stop2 'no project(strata VERSION ...) line in engine/CMakeLists.txt' '' }
$trip = $shared.Matches[0].Groups[1].Value
if (-not $Version) { $Version = "$trip.$BuildNumber" }
$Target = Join-Path $ShapeLib "$Version-windows-x86_64-hip-local"
$PkgFolder = "$Version-windows-x86_64-hip"          # what package_engine.py names it; renamed to -local on install

Write-Output "glimmer HIP local build: shape $Shape, archs $Archs, version $Version"
Write-Output "  source tree : $SrcTree"
Write-Output "  build dir   : $BuildDir"
Write-Output "  target      : $Target"
if ($DryRun) {
    Write-Output "dry run: nothing was run"
    Write-Output "would configure: cmake -G Ninja -S $SrcTree -B $BuildDir -DCMAKE_BUILD_TYPE=Release -DSTRATA_ENABLE_HIP=ON -DSTRATA_ENABLE_CUDA=OFF -DCMAKE_HIP_ARCHITECTURES=$Archs -DGLIMMER_VERSION=$Version -DSTRATA_BUILD_TESTS=OFF (SDK clang compilers, CMAKE_HIP_FLAGS --rocm-path/--rocm-device-lib-path)"
    Write-Output "would build   : target strata-glimmer"
    Write-Output "would package : package_engine.py --backend hip --shape $Shape --version $Version --arch $Archs --entrypoint $Program.exe --include licenses/* --search <SDK>/bin"
    Write-Output "would install : $Target$(if ($Use) { ' and pin it' })"
    exit 0
}

# ---------- env ----------
# vcvars + the SDK on PATH are what configure and build need; package and install only hash files and run python.
if ($start -le $steps.IndexOf('build')) {
    $vcvars = Join-Path $VS 'VC\Auxiliary\Build\vcvars64.bat'
    if (-not (Test-Path $vcvars)) { Stop2 "vcvars not found: $vcvars" '' }
    cmd /c "`"$vcvars`" >nul 2>&1 && set" | ForEach-Object {
        if ($_ -match '^([^=]+)=(.*)$') { Set-Item -Path "env:$($matches[1])" -Value $matches[2] }
    }
    $env:HIP_PLATFORM = 'amd'
    $env:HIP_PATH     = $Rocm
    $env:ROCM_PATH    = $Rocm
    $env:PATH         = "$($Rocm.Replace('\','/'))/bin;$($Rocm.Replace('\','/'))/lib/llvm/bin;$env:PATH"
    if (-not (Test-Path (Join-Path $Rocm 'lib\cmake\hip')))   { Stop2 "no lib\cmake\hip under $Rocm - set ROCM_ROOT / STRATA_WORK" '' }
    Write-Output "env        : vcvars64 + ROCM_PATH=$Rocm (SDK clang on PATH)"
}

# ---------- configure ----------
if (Do 'configure') {
    $fwd = { param($p) $p.Replace('\', '/') }
    $clangC = & $fwd (Join-Path $Rocm 'lib\llvm\bin\clang.exe')
    $clangPP = & $fwd (Join-Path $Rocm 'lib\llvm\bin\clang++.exe')
    $rocmF = & $fwd $Rocm
    $srcF = & $fwd $SrcTree
    $binF = & $fwd $BuildDir
    if (-not (Test-Path $clangPP)) { Stop2 "no clang++.exe under $Rocm\lib\llvm\bin" '' }
    $cfg = @('-G', 'Ninja', '-S', $srcF, '-B', $binF,
             '-DCMAKE_BUILD_TYPE=Release',
             "-DCMAKE_C_COMPILER=$clangC",
             "-DCMAKE_CXX_COMPILER=$clangPP",
             "-DCMAKE_HIP_COMPILER=$clangPP",
             "-DCMAKE_HIP_COMPILER_ROCM_ROOT=$rocmF",
             "-DCMAKE_PREFIX_PATH=$rocmF",
             '-DSTRATA_ENABLE_HIP=ON',
             '-DSTRATA_ENABLE_CUDA=OFF',
             "-DCMAKE_HIP_ARCHITECTURES=$Archs",
             "-DGLIMMER_VERSION=$Version",
             '-DSTRATA_BUILD_TESTS=OFF',
             "-DCMAKE_HIP_FLAGS=--rocm-path=$rocmF --rocm-device-lib-path=$rocmF/lib/llvm/amdgcn/bitcode")
    Write-Output "configure  : cmake $($cfg -join ' ')"
    & cmake @cfg
    if ($LASTEXITCODE -ne 0) { Stop2 "configure failed (exit $LASTEXITCODE)" '-From configure' }
}

# ---------- build ----------
if (Do 'build') {
    $jobs = if ($Jobs -gt 0) { $Jobs } else { [Environment]::ProcessorCount }
    Write-Output "build      : cmake --build $BuildDir --target $Program -j $jobs"
    & cmake --build $BuildDir --target $Program -j $jobs
    if ($LASTEXITCODE -ne 0) { Stop2 "build failed (exit $LASTEXITCODE) - the log above says which file" '-From build' }
    $exe = Join-Path $BuildDir "$Program.exe"
    if (-not (Test-Path $exe)) { Stop2 "no $exe after the build" '-From build' }
    # the exe must name itself and the version (shape_engine._test_start checks the first line's prefix)
    Push-Location $BuildDir
    $ver = (& $exe --version 2>&1 | Select-Object -First 1)
    Pop-Location
    Write-Output "version    : $ver"
    if ([string]$ver -notmatch [regex]::Escape("$Program $Version")) { Stop2 "$Program.exe --version said '$ver', not '$Program $Version ...'" '-From build' }
}

# ---------- package ----------
if (Do 'package') {
    $exe = Join-Path $BuildDir "$Program.exe"
    if (-not (Test-Path $exe)) { Stop2 "no $exe - build it first (-From build)" '-From package' }
    if (Test-Path $StageDir) { Remove-Item $StageDir -Recurse -Force }
    New-Item -ItemType Directory -Force -Path $StageDir | Out-Null
    Copy-Item $exe (Join-Path $StageDir "$Program.exe") -Force
    # Stage the HIP runtime beside the exe (same three patterns as tools/packaging/glimmer/build.py, #10846/#10899):
    # amdhip64_*.dll + rocm_kpack*.dll are PE imports, but amd_comgr*.dll is opened by the runtime with LoadLibrary,
    # so package_engine.py's import scan never copies it; without it the SDK's amdhip64_7.dll cannot enumerate the
    # GPU ("no ROCm-capable device is detected", hipErrorNoDevice).  Remaining transitive imports (the MSVC CRT)
    # are still closed by package_engine.py below.
    $rbin = Join-Path $Rocm 'bin'
    $stageCounts = @{}
    foreach ($pat in 'amdhip64_*.dll', 'amd_comgr*.dll', 'rocm_kpack*.dll') {
        $hits = @(Get-ChildItem $rbin -Filter $pat -File -ErrorAction SilentlyContinue)
        foreach ($dll in $hits) { Copy-Item $dll.FullName (Join-Path $StageDir $dll.Name) -Force }
        $stageCounts[$pat] = $hits.Count
    }
    if ($stageCounts['amdhip64_*.dll'] -lt 1) { Stop2 "no amdhip64_*.dll under $rbin - cannot stage the HIP runtime" '-From package' }
    if ($stageCounts['amd_comgr*.dll'] -lt 1) { Stop2 "no amd_comgr*.dll under $rbin - cannot stage the HIP runtime compiler" '-From package' }
    Write-Output "runtime    : amdhip64=$($stageCounts['amdhip64_*.dll']) amd_comgr=$($stageCounts['amd_comgr*.dll']) rocm_kpack=$($stageCounts['rocm_kpack*.dll']) from $rbin"
    $commit = ''
    $top = (& git -C $RepoRoot rev-parse --show-toplevel 2>$null)
    if ($LASTEXITCODE -eq 0 -and $top) { $commit = ((& git -C $top rev-parse --short=12 HEAD 2>$null) | Out-String).Trim() }
    $dirty = (& git -C $RepoRoot status --porcelain -- engine tools/packaging terminal/strata_control 2>$null)
    if ($dirty) { $commit += '-dirty' }
    $buildJson = @{
        version = $Version; source = "local build: tools/hip-local/build_glimmer_hip.ps1"; backend = 'hip'; variant = ''
        shape = $Shape; platform = 'windows-x86_64'; archs = @(($Archs -split '[;,\s]+') | Where-Object { $_ })
        manifest_archs = @(($Archs -split '[;,\s]+') | Where-Object { $_ }); build_id = "local:$BuildDir"
        model_family = 'muse-glimmer-1.5-30b'; toolkit = 'rocm'
        commit = $commit; pgo = 'no PGO'
    }
    $buildJson | ConvertTo-Json -Depth 5 | Set-Content -Path (Join-Path $StageDir 'BUILD.json') -Encoding utf8NoBOM
    New-Item -ItemType Directory -Force -Path (Join-Path $StageDir 'licenses') | Out-Null
    foreach ($pair in @(@((Join-Path $RepoRoot 'LICENSE'), 'LICENSE-strata.txt'),
                        @((Join-Path $RepoRoot 'tools\packaging\glimmer\NOTICE-glimmer.txt'), 'NOTICE-glimmer.txt'))) {
        if (Test-Path $pair[0]) { Copy-Item $pair[0] (Join-Path $StageDir "licenses\$($pair[1])") -Force }
    }
    if (Test-Path $OutDir) { Remove-Item $OutDir -Recurse -Force }
    $search = @('--search', (Join-Path $Rocm 'bin'))
    # The MSVC runtime the exe imports (MSVCP140, VCRUNTIME140, VCRUNTIME140_1, MSVCP140_ATOMIC_WAIT):
    # the redistributable CRT folder of this VS (VC\Redist\MSVC\<ver>\x64\Microsoft.VC*.CRT - not Redist\MSVC),
    # the newest one; System32 as the fallback on a machine that has the runtime installed (it warns, and the
    # notice package_engine writes names whichever way they got in).  The zero-BLAS HIP backend links no GEMM
    # DLL of its own; its HIP runtime (amdhip64/amd_comgr/rocm_kpack) is already staged in $StageDir above.
    $vcRedist = @(Get-ChildItem (Join-Path $VS 'VC\Redist\MSVC') -Recurse -Directory -ErrorAction SilentlyContinue |
                  Where-Object { $_.Name -like 'Microsoft.VC*.CRT' -and $_.FullName -match '\\x64\\Microsoft\.VC[^\\]+$' -and $_.FullName -notmatch 'onecore' } |
                  Sort-Object Name -Descending |
                  Select-Object -First 1)
    if ($vcRedist) { $search += @('--search', $vcRedist.FullName) }
    else { Write-Output "  WARN no CRT redist folder under $VS\VC\Redist\MSVC - searching System32 for the VC runtime instead"; $search += @('--search', (Join-Path $env:SystemRoot 'System32')) }
    if (-not $LocalPython) { Stop2 'no python on PATH (STRATA_PY312) to run package_engine.py' '-From package' }
    $pkgArgs = @((Join-Path $RepoRoot 'tools\packaging\package_engine.py'),
                 '--src', $StageDir, '--backend', 'hip', '--version', $Version, '--platform', 'windows-x86_64',
                 '--out', $OutDir, '--shape', $Shape, '--entrypoint', "$Program.exe", '--include', 'licenses/*')
    foreach ($a in ($Archs -split '[;,\s]+')) { if ($a) { $pkgArgs += @('--arch', $a) } }
    $pkgArgs += $search
    Write-Output "package    : package_engine.py $($pkgArgs -join ' ')"
    & $LocalPython @pkgArgs
    if ($LASTEXITCODE -ne 0) { Stop2 "package_engine.py failed (exit $LASTEXITCODE)" '-From package' }
    $pkg = Join-Path $OutDir $PkgFolder
    if (-not (Test-Path $pkg)) { Stop2 "no $pkg after packaging" '-From package' }
}

# ---------- install ----------
if (Do 'install') {
    $pkg = Join-Path $OutDir $PkgFolder
    if (-not (Test-Path $pkg)) { Stop2 "no $pkg - package it first (-From package)" '-From install' }
    if ((Test-Path $Target) -and -not $Force) { Stop2 "$Target already exists - delete it first (or pass -Force)" '-From install -Force' }
    New-Item -ItemType Directory -Force -Path $ShapeLib | Out-Null
    if (Test-Path $Target) { Remove-Item $Target -Recurse -Force }
    Move-Item $pkg $Target                      # the folder name says -local, as every local package here does
    Write-Output "installed  : $Target"

    # manifest: local marker, no signature, no variant, no runtime floor (a local package is pinned by hand)
    $manPath = Join-Path $Target 'engine-component.json'
    $man = Get-Content $manPath -Raw | ConvertFrom-Json -AsHashtable
    $man['local']       = $true
    $man['signature']   = $null
    $man['variant']     = ''
    $man['min_runtime'] = $null
    $man['notes']       = "built on this computer (tools/hip-local/build_glimmer_hip.ps1); not signed by Strata"
    $bjPath = Join-Path $Target 'BUILD.json'
    $bj = Get-Content $bjPath -Raw | ConvertFrom-Json -AsHashtable
    $bj['source'] = "local build: tools/hip-local/build_glimmer_hip.ps1 ($BuildDir)"
    $bj['pgo'] = 'no PGO'
    $bj | ConvertTo-Json -Depth 5 | Set-Content -Path $bjPath -Encoding utf8NoBOM
    # BUILD.json changed above, so every manifest entry is re-hashed against what the package actually
    # holds (the way add_local_shape_build.ps1 does it): verify(full=True) compares bytes and SHA-256.
    $fixed = 0
    foreach ($e in $man['files']) {
        $p = Join-Path $Target ([string]$e['path'] -replace '/', '\')
        if (-not (Test-Path $p)) { Stop2 "the manifest names $($e['path']), which is not in $Target" '-From install' }
        $item = Get-Item $p
        $sha = (Get-FileHash $p -Algorithm SHA256).Hash.ToLower()
        if ([int64]$e['bytes'] -ne $item.Length -or ([string]$e['sha256']).ToLower() -ne $sha) {
            Write-Output ("  hash  {0,-34} {1,10} bytes  {2}" -f $e['path'], $item.Length, $sha.Substring(0, 12))
            $e['bytes'] = [int64]$item.Length
            $e['sha256'] = $sha
            $fixed++
        }
    }
    Write-Output "manifest  : $($man['files'].Count) entries, $fixed re-hashed"
    $man | ConvertTo-Json -Depth 8 | Set-Content -Path $manPath -Encoding utf8NoBOM

    if ($Use) {
        $state = @{}
        if (Test-Path $stateFile) { try { $state = Get-Content $stateFile -Raw | ConvertFrom-Json -AsHashtable } catch { Write-Output "  (unreadable state file, writing a fresh one: $_)" } }
        if (-not $state['engine'] -or $state['engine'] -isnot [hashtable]) { $state['engine'] = @{} }
        $state['engine']['pinned'] = (Split-Path $Target -Leaf)
        if (-not $state['schema_version']) { $state['schema_version'] = 1 }
        New-Item -ItemType Directory -Force -Path (Split-Path $stateFile -Parent) | Out-Null
        $state | ConvertTo-Json -Depth 8 | Set-Content -Path $stateFile -Encoding utf8NoBOM
        Write-Output "pin        : $(Split-Path $Target -Leaf) in $stateFile"
    } else {
        Write-Output "pin        : not written (-Use pins it; without a pin a start keeps using the newest official package)"
    }

    # No GEMM data step (unlike build_nemochonk_hip.ps1): the cleanroom HIP backend is zero-BLAS - it links
    # hip::host and Threads only, no hipBLAS/rocBLAS/hipBLASLt - so there is no Tensile library for it to read.

    # check it the way a start does, from the Control's own python (the Control must know the glimmer shape:
    # run this after the 0.1.90.37 Control is active)
    if (-not $ControlPy -or -not (Test-Path $ControlPy)) { Stop2 "no Control interpreter at $ControlPy - cannot run the start check" '-From install' }
    $check = Join-Path $env:TEMP 'strata-glimmer-check.py'
    @'
import os
import sys
from pathlib import Path
from strata_control import engine_component as ec, shape_engine as se
shape, comp, folder, use = sys.argv[1], Path(sys.argv[2]), Path(sys.argv[3]), sys.argv[4] == "1"
root = se.root(shape, comp)
cid = se.component_id(shape)
try:
    c = ec.read_manifest(folder, cid)
    ec.verify(c, full=True)
except Exception as exc:
    print(f"FAIL verify: {type(exc).__name__}: {exc}")
    raise SystemExit(1)
print(f"verify ok  : {c.version} local={bool(c.local)} signed={bool(c.signature)} variant='{c.variant or ''}' archs={','.join(c.archs)} files={len(c.files)}")
print(f"entrypoint : {c.exe}")
var = "PATH" if sys.platform == "win32" else "LD_LIBRARY_PATH"
dirs = [str(d) for d in ec.package_lib_dirs(c.root)]
env = dict(os.environ)
if dirs:
    env[var] = os.pathsep.join(dirs + ([env[var]] if env.get(var) else []))
print(f"lib dirs   : {';'.join(dirs) or '(none - the DLLs sit beside the exe)'}")
import subprocess
done = subprocess.run([str(c.exe), "--version"], capture_output=True, text=True, errors="replace", timeout=120, cwd=str(Path(c.exe).parent), env=env)
first = ((done.stdout or "").strip().splitlines() or [""])[0]
ok = done.returncode == 0 and first.startswith("strata-glimmer")
print(f"--version  : {'ok' if ok else 'FAIL'} {first[:120]}")
try:
    chosen = ec.resolve(root, component_id=cid)
    print(f"resolve    : {chosen.root.name}{'  <- this package' if chosen.root == folder else '  (this package is not chosen)'}")
    if use and chosen.root != folder:
        print(f"FAIL the pin did not take effect: {root / ec.UPDATE_STATE} -> engine.pinned must be {folder.name}")
        raise SystemExit(1)
except Exception as exc:
    print(f"resolve    : FAIL {type(exc).__name__}: {exc}")
    raise SystemExit(1)
raise SystemExit(0 if ok else 1)
'@ | Set-Content -Path $check -Encoding utf8NoBOM
    $wasPyPath = $env:PYTHONPATH
    $env:PYTHONPATH = if ($wasPyPath) { $ControlDir + ';' + $wasPyPath } else { $ControlDir }
    Push-Location $ControlDir
    & $ControlPy $check $Shape (Join-Path $StrataRoot 'components') $Target $(if ($Use) { '1' } else { '0' }) 2>&1 | ForEach-Object { Write-Output "  $_" }
    $code = $LASTEXITCODE
    Pop-Location
    if ($wasPyPath) { $env:PYTHONPATH = $wasPyPath } else { Remove-Item Env:PYTHONPATH -ErrorAction SilentlyContinue }
    Remove-Item $check -Force -ErrorAction SilentlyContinue
    if ($code -ne 0) { Stop2 "the package does not pass the start check (see above) - delete $Target$(if ($Use) { ' and -Unpin it' })" '-From install' }
}

Write-Output ""
if ($Use) {
    Write-Output "RESULT: installed and pinned $Target"
    Write-Output "  a start of a Muse-Glimmer model resolves it (a local build is chosen only by the pin); nothing restarted now"
} else {
    Write-Output "RESULT: installed $Target (not pinned)"
    Write-Output "  run this with -Use to make it the shape's engine"
}
Write-Output "  next       : strata launch --family glimmer ... (the model files download separately, tens of GB;"
Write-Output "               the real-card check - a short generation - needs the graphics card and a model file:"
Write-Output "               stop serving first, or run it from a console that is not this session's model)"
Write-Output "  back out   : remove the pin (components\shapes\glimmer\.updates\state.json engine.pinned)"
Write-Output "               then delete $Target"
"done $($Version) $($Archs) -> $Target" | Add-Content -Path $Log -Encoding utf8NoBOM
exit 0
