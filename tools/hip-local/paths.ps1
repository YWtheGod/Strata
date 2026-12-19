# paths.ps1 - the one place a script in this folder learns where things live.
#
#   . (Join-Path $PSScriptRoot 'paths.ps1')
#
# Nothing here points at one PC. Every root can be overridden with an environment variable, and
# the default is derived from this checkout, so a clone of the repo plus a scratch tree next to it
# works with no edits.  Read the values, do not re-derive them in a script.
#
#   $RepoRoot     this checkout (two levels up from tools/hip-local)
#   $Work         scratch tree: build-hip*, pgo-profiles, bench, whl, rocmenv, run logs
#                 $env:STRATA_WORK, else <folder holding the checkout>/strata-hip-build
#   $Rocm         the ROCm devel SDK (HIP headers, libs, and the clang that compiles for the GPU)
#                 $env:ROCM_ROOT, else $Work/rocmenv/Lib/site-packages/_rocm_sdk_devel
#                 Also exported as $env:ROCM_ROOT: the HIP CMake toolchain reads the variable.
#   $LocalPython  the CPython this machine builds with (clang-built; see README)
#                 $env:STRATA_PY312, else `python` on the PATH
#   $StrataRoot   %LOCALAPPDATA%\Strata
#   $EngLib       $StrataRoot\components\engine   (the engine library)
#   $CtrlLib      $StrataRoot\components\control  (installed Control components)
#   $ControlDir   the Control component in use: components/control/active.json -> "folder",
#                 else the newest folder that has serve\server.py
#   $ControlPy    $ControlDir\python\python.exe   (the Control interpreter)
#   $ServerPy     $ControlDir\serve\server.py     (the OpenAI- and Anthropic-compatible server)
#   $RunCfg       the launch profile this machine serves with
#                 $env:STRATA_RUN_CONFIG, else $StrataRoot\launch\q38.json
#   $Preset       that profile's name (its file name), which is what `strata launch --preset` takes
#   $EngineLog    the engine log of that profile ($RunCfg's folder, <name>.engine.log)
#   $RunArgs      the engine argv recorded in $RunCfg ("args"), as a string array
#   $CollectCfg   the launch profile a PGO collection runs with: the first of qw38 / qw4q2 / qw4u whose model fits
#                 the engine the pass builds ($CollectCfgList keeps all of them; $CollectShapeCfgs the q4_lite ones)
#   $Bench        $Work\bench          (the prompt corpus and the per-cell benchmark logs)
#   $ProfileRoot $Work\pgo-profiles
#
# Start-LocalServe restarts serving the way this machine's own launcher shortcut does.
# Dot-sourcing twice in one session is fine: the second pass recomputes the same values.

$RepoRoot = Split-Path -Parent (Split-Path -Parent $PSScriptRoot)

$Work = if ($env:STRATA_WORK) { $env:STRATA_WORK } else { Join-Path (Split-Path -Parent $RepoRoot) 'strata-hip-build' }

if (-not (Test-Path (Join-Path $RepoRoot 'engine\CMakeLists.txt'))) {
    Write-Warning "paths.ps1: no engine/CMakeLists.txt under $RepoRoot - this folder is not inside a Strata checkout. Set STRATA_WORK to the scratch tree and run the scripts from the checkout."
}

$Rocm = if ($env:ROCM_ROOT) { $env:ROCM_ROOT } else { Join-Path $Work 'rocmenv\Lib\site-packages\_rocm_sdk_devel' }
# The CMake HIP toolchain looks for ROCM_ROOT, so export it for the child processes too.
$env:ROCM_ROOT = $Rocm

$LocalPython = if ($env:STRATA_PY312) { $env:STRATA_PY312 }
               elseif ($cmd = Get-Command python -ErrorAction SilentlyContinue) { $cmd.Source }
               else { $null }

$StrataRoot = Join-Path $env:LOCALAPPDATA 'Strata'
$EngLib     = Join-Path $StrataRoot 'components\engine'
$CtrlLib    = Join-Path $StrataRoot 'components\control'

# Which Control is in use.  The Terminal (handover.py) and the app (control-runtime.mjs) both read
# components/control/active.json; a missing pointer means the official single-version install.
$ControlDir = $null
$activeFile = Join-Path $CtrlLib 'active.json'
if (Test-Path $activeFile) {
    try {
        $folder = (Get-Content $activeFile -Raw | ConvertFrom-Json).folder
        if ($folder -and (Test-Path (Join-Path (Join-Path $CtrlLib $folder) 'serve\server.py'))) {
            $ControlDir = Join-Path $CtrlLib $folder
        }
    } catch { Write-Warning "paths.ps1: cannot read $activeFile ($_)" }
}
if (-not $ControlDir) {
    # Newest folder that can actually serve: 0.1.70.37 ranks above 0.1.70 once the name parses as a version.
    $ControlDir = Get-ChildItem $CtrlLib -Directory -ErrorAction SilentlyContinue |
        Where-Object { Test-Path (Join-Path $_.FullName 'serve\server.py') } |
        Sort-Object { $v = $null; if ([version]::TryParse($_.Name, [ref]$v)) { $v } else { [version]'0.0' } } -Descending |
        Select-Object -First 1 -ExpandProperty FullName
}
if (-not $ControlDir) { Write-Warning "paths.ps1: no Control component with serve\server.py under $CtrlLib" }
$ControlPy = if ($ControlDir) { Join-Path $ControlDir 'python\python.exe' } else { $null }
$ServerPy  = if ($ControlDir) { Join-Path $ControlDir 'serve\server.py' } else { $null }

$RunCfg = if ($env:STRATA_RUN_CONFIG) { $env:STRATA_RUN_CONFIG } else { Join-Path $StrataRoot 'launch\q38.json' }
$Preset = [System.IO.Path]::GetFileNameWithoutExtension($RunCfg)
$EngineLog = Join-Path (Split-Path -Parent $RunCfg) "$Preset.engine.log"

# The engine argv the launcher saved.  The benchmark and profile-collecting scripts run the engine
# with these arguments, so they cannot drift away from what the service actually uses.
$RunArgs = @()
if (Test-Path $RunCfg) {
    try { $RunArgs = @((Get-Content $RunCfg -Raw | ConvertFrom-Json).args) }
    catch { Write-Warning "paths.ps1: cannot read $RunCfg ($_)" }
} else {
    Write-Warning "paths.ps1: no launch profile at $RunCfg - set STRATA_RUN_CONFIG to a profile under $StrataRoot\launch."
}

# ---------- the profile a PGO collection collects with (user choice 2026-12-19) ----------
# The order is the user's - qw38 first, then qw4q2, then qw4u - each one only where the MODEL fits the engine the pass
# builds.  The Strata engine is compiled at the flash_next geometry, so it collects with a flash_next profile (qw38:
# the DSH-tuned Qwen3.8-Flash-Next IQ3_S setup); a q4_lite profile (arch qwen4exp_q4_lite) names a model the flash_next
# engine refuses at load (strata::geometry_unsupported).  The q4_lite shape engine takes the other end of the same
# list: qw4q2 (Qwen4 IQ2_S) first, qw4u (Qwen4 UD-Q8_K_XL) second.
# $RunCfg / $Preset are NOT touched: the preset this machine serves, and the one a build brings back, stay as they are.
$CollectPref = @('qw38', 'qw4q2', 'qw4u')
function Get-CollectProfiles([string]$geometry) {
    $out = @()
    foreach ($name in $CollectPref) {
        $p = Join-Path $StrataRoot "launch\$name.json"
        if (-not (Test-Path $p)) { continue }
        $arch = ''
        try { $arch = [string](Get-Content $p -Raw | ConvertFrom-Json).arch } catch { }
        if ($geometry -eq 'q4_lite') { if ($arch -like 'qwen4exp_q4*') { $out += $p } }
        else { if ($arch -notlike 'qwen4exp_q4*') { $out += $p } }
    }
    # Plain array output, and the callers wrap it in @(): `return ,$out` looks like the trick that keeps an array
    # intact, but here it made one array holding one array, and every [0] then picked up both profiles (measured
    # 12-19 on pwsh 7).
    return $out
}
$CollectCfgList   = @(Get-CollectProfiles 'flash_next')   # the Strata engine's collection profiles
$CollectCfg       = if ($CollectCfgList.Count) { $CollectCfgList[0] } else { $RunCfg }
$CollectShapeCfgs = @(Get-CollectProfiles 'q4_lite')      # the shape engine's arms, in the same order

$Bench       = Join-Path $Work 'bench'
$ProfileRoot = Join-Path $Work 'pgo-profiles'

function Start-LocalServe {
    # Brings serving back up the way the launcher's own shortcut does: the Control interpreter runs
    # serve\server.py with the launch profile.  Host and port default to what the profile says.
    # Returns the process; its console goes to serve-restart-<stamp>.out.log in $Work.
    param([string]$Bind = '', [int]$Port = 0, [string]$Config = '')
    if (-not $Config) { $Config = $RunCfg }
    if (-not $ControlPy -or -not $ServerPy) { Write-Error 'paths.ps1: no Control component found - nothing to start'; return $null }
    if (-not $Bind -or -not $Port) {
        try {
            $j = Get-Content $Config -Raw | ConvertFrom-Json
            if (-not $Bind) { $Bind = [string]$j.host }
            if (-not $Port) { $Port = [int]$j.port }
        } catch { }
    }
    if (-not $Bind) { $Bind = '127.0.0.1' }
    if (-not $Port) { $Port = 8080 }
    $stamp = Get-Date -Format 'yyyyMMdd-HHmmss'
    $out = Join-Path $Work "serve-restart-$stamp.out.log"
    $err = Join-Path $Work "serve-restart-$stamp.err.log"
    $argv = @($ServerPy, '--engine', 'strata', '--config', $Config, '--host', $Bind, '--port', "$Port")
    $p = Start-Process -FilePath $ControlPy -ArgumentList $argv -WorkingDirectory $ControlDir `
                       -WindowStyle Hidden -PassThru -RedirectStandardOutput $out -RedirectStandardError $err
    # Write-Host on purpose: Write-Output would land in the success stream and mix with the process
    # this function returns, the same trap that broke pgo_full_build.ps1's exit-code checks.
    Write-Host "serving: pid $($p.Id), $Bind`:$Port, console $out / $err"
    return $p
}
