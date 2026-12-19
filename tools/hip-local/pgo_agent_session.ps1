<#
pgo_agent_session.ps1 -- run real agent work on the PGO stage-1 (instrumented) engine, then turn what it
exercised into the profile that stage 2 builds from.

Stage 1 was built with -fprofile-generate: every host function carries counters, and the engine writes a
.profraw when it EXITS NORMALLY. The engine is the server's child process, so the sample is written when the
model is unloaded / the service is stopped. Killing it loses the sample.

  .\pgo_agent_session.ps1 -Phase status                      # what is in use, what is armed, what samples exist
  .\pgo_agent_session.ps1 -Phase activate -Yes               # stop -> use the stage-1 package -> start -> verify
  (drive your agents at it for a while: tools, long prompts, whatever you actually do)
  .\pgo_agent_session.ps1 -Phase harvest -Yes                # stop -> gather .profraw -> merge -> combined.profdata
  .\build_hip_pgo2.ps1                                       # stage 2 reads pgo-profiles/combined.profdata
  .\add_local_build.ps1 -BuildDir ...\build-hip-pgo2         # put stage 2 in the library as a -local engine

Where the sample goes
  The stage-1 binary has $Work/pgo-profiles baked in as its profile folder
  (-fprofile-generate=<dir>), so it writes there even if nothing is configured. -Phase arm adds
  LLVM_PROFILE_FILE to the launch config's "env" block (server.py child_env passes that straight to the
  engine) pointing at <pgo-profiles>\agent\, which keeps the agent session's samples apart from the
  throwaway samples that `strata components add-build`'s own --version check writes.
  harvest looks in both, plus the engine's working folder and the package folder, so a mis-aimed sample is
  still found.

Careful: -Phase activate and -Phase harvest both STOP the serving model (the model takes ~17 minutes to load
again). That is why they need -Yes. The stage-1 engine is also slower than the perf arm - instrumentation
costs something - so it is a data-collection engine, not a daily driver.
#>
param(
    [Parameter(Mandatory = $true)][ValidateSet('status', 'arm', 'disarm', 'activate', 'harvest')][string]$Phase,
    [string]$Pkg = '0.1.70.1-windows-x86_64-hip-local',
    [string]$Root = '',
    [string]$ProfileDir = '',
    [string]$Cfg = '',
    [datetime]$Since = [datetime]::MinValue,
    [switch]$Yes
)
. (Join-Path $PSScriptRoot 'paths.ps1')
if (-not $Root) { $Root = $Work }
# The profile this arm serves and collects with: paths.ps1's $CollectCfg (qw38 first of qw38 / qw4q2 / qw4u, and only
# the ones whose model the Strata engine can load).  $RunCfg is what the machine happens to serve; a collection takes
# the fitting one, and $CollectCfg falls back to $RunCfg when nothing fits.
if (-not $Cfg) { $Cfg = $CollectCfg }

$ErrorActionPreference = 'Continue'

$ProfileDir = if ($ProfileDir) { $ProfileDir } else { Join-Path $Root 'pgo-profiles' }
$AgentDir   = Join-Path $ProfileDir 'agent'
$StampFile  = Join-Path $AgentDir 'session-start.txt'
$Log        = Join-Path $Root 'pgo-agent-session.log'
$Ctrl       = $ControlDir
$Py         = Join-Path $Ctrl 'python\python.exe'
$Server     = Join-Path $Ctrl 'serve\server.py'
$EnginePkg  = Join-Path $env:LOCALAPPDATA "Strata\components\engine\$Pkg"
$ROCM = $Rocm
$ProfTool   = Join-Path $ROCM 'lib/llvm/bin/llvm-profdata.exe'

function Say([string]$m) {
    $line = "{0}  {1}" -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $m
    Add-Content -Path $Log -Value $line
    Write-Output $line
}

function Serving {
    try {
        $j = & strata launch --status --output json 2>$null | Out-String | ConvertFrom-Json
        if ($j.running) { @($j.running) } else { @() }
    } catch { @() }
}

function ActiveEngine {
    try {
        $j = & strata components engines --output json 2>$null | Out-String | ConvertFrom-Json
        $a = $j.families | ForEach-Object { $_.engines } | Where-Object { $_.active } | Select-Object -First 1
        if ($a) { $a.folder } else { '(none)' }
    } catch { '(unknown)' }
}

function EngineProcess { Get-CimInstance Win32_Process -Filter "Name='strata.exe'" | Select-Object -First 1 }

function EngineOfProcess {
    $p = EngineProcess
    if ($p) { "$($p.ExecutablePath) (pid $($p.ProcessId), started $((Get-Date $p.CreationDate).ToString('MM-dd HH:mm')))" } else { '(no strata.exe running)' }
}

function StopServe([string]$why) {
    Say "stop serving ($why)"
    $out = & strata launch --stop --output json 2>&1 | Out-String
    Say "  launch --stop: $($out.Trim())"
    for ($i = 0; $i -lt 30; $i++) {
        if ((Serving).Count -eq 0 -and -not (EngineProcess)) { Say "  stopped after $(2 * $i)s"; return $true }
        Start-Sleep -Seconds 2
    }
    # launch --stop asks nicely; if something is wedged, ending the engine child is what flushes or loses the
    # profile, so say which one happened rather than pretend it was clean.
    $p = EngineProcess
    if ($p) {
        Say "  the engine is still up after 60s - ending pid $($p.ProcessId); WITHOUT a clean exit its .profraw is NOT written"
        Stop-Process -Id $p.ProcessId -Force -ErrorAction SilentlyContinue
    }
    Get-CimInstance Win32_Process -Filter "Name='python.exe'" | Where-Object { $_.CommandLine -like "*$(Split-Path $Cfg -Leaf)*" } | ForEach-Object {
        Say "  ending the server pid $($_.ProcessId)"
        Stop-Process -Id $_.ProcessId -Force -ErrorAction SilentlyContinue
    }
    Start-Sleep -Seconds 4
    return (Serving).Count -eq 0
}

function StartServe {
    Say "start serving: $Py $Server --engine strata --config $Cfg --host 0.0.0.0 --port 8080"
    $p = Start-Process -FilePath $Py -ArgumentList @($Server, '--engine', 'strata', '--config', $Cfg, '--host', '0.0.0.0', '--port', '8080') `
        -WorkingDirectory $Ctrl -WindowStyle Hidden -PassThru `
        -RedirectStandardOutput (Join-Path $Root "serve-pgo-$(Get-Date -Format 'yyyyMMdd-HHmmss').out.log") `
        -RedirectStandardError (Join-Path $Root "serve-pgo-$(Get-Date -Format 'yyyyMMdd-HHmmss').err.log")
    Say "  server pid $($p.Id)"
    return $p
}

function WaitReady([int]$ceilingSeconds, $serverProcess) {
    $start = Get-Date
    for ($elapsed = 0; $elapsed -lt $ceilingSeconds; $elapsed += 20) {
        Start-Sleep -Seconds 20
        $rows = Serving
        if ($rows | Where-Object { $_.state -eq 'ready' }) { Say "  ready after $([int](((Get-Date) - $start).TotalSeconds))s"; return $true }
        if ($serverProcess -and -not (Get-Process -Id $serverProcess.Id -ErrorAction SilentlyContinue)) { Say "  the server process exited after ${elapsed}s"; return $false }
        if (($elapsed % 180) -eq 0) { Say "  waiting ${elapsed}s; engine = $(EngineOfProcess)" }
    }
    Say "  not ready within $ceilingSeconds s"
    return $false
}

# ---- the launch config's "env" block: server.py child_env() copies it onto the engine process ----
function ReadCfg { try { Get-Content $Cfg -Raw | ConvertFrom-Json } catch { $null } }

function SetProfileEnv([bool]$on) {
    $cfg = ReadCfg
    if (-not $cfg) { Say "cannot read $Cfg - the profile env was not changed"; return $false }
    if (-not $cfg.PSObject.Properties.Name.Contains('env')) {
        $cfg | Add-Member -NotePropertyName env -NotePropertyValue ([pscustomobject]@{})
    }
    $e = $cfg.env
    if ($e.PSObject.Properties.Name.Contains('LLVM_PROFILE_FILE')) { $e.PSObject.Properties.Remove('LLVM_PROFILE_FILE') }
    if ($on) {
        New-Item -ItemType Directory -Force -Path $AgentDir | Out-Null
        $pattern = ((Join-Path $AgentDir 'agent-%p.profraw') -replace '\\', '/')
        $e | Add-Member -NotePropertyName LLVM_PROFILE_FILE -NotePropertyValue $pattern
        Say "armed: LLVM_PROFILE_FILE = $pattern"
    } else {
        Say "disarmed: LLVM_PROFILE_FILE removed from $Cfg (the engine falls back to the folder baked into it)"
    }
    $bak = "$Cfg.bak-$(Get-Date -Format 'yyyyMMdd-HHmmss')"
    Copy-Item $Cfg $bak -Force
    $json = $cfg | ConvertTo-Json -Depth 60
    Set-Content -Path $Cfg -Value $json -Encoding utf8
    $back = ReadCfg
    if (-not $back -or -not $back.exe) { Say "FAILED: $Cfg no longer parses after the edit - restored from $bak"; Copy-Item $bak $Cfg -Force; return $false }
    Say "  config written ($($e.PSObject.Properties.Name -join ', ')); previous copy: $bak"
    if ((Serving).Count -gt 0) { Say "  note: the running server already read its config - this takes effect on the next start." }
    return $true
}

function CurrentProfileEnv {
    $cfg = ReadCfg
    if (-not $cfg) { return '(config unreadable)' }
    if ($cfg.env -and $cfg.env.PSObject.Properties.Name.Contains('LLVM_PROFILE_FILE')) { $cfg.env.LLVM_PROFILE_FILE } else { '(not set: the engine uses the folder baked into the binary)' }
}

function FindProfraw([datetime]$since) {
    $dirs = @($ProfileDir, $Ctrl, $EnginePkg, $env:TEMP, (Split-Path $Root -Parent), $RepoRoot) |
            Where-Object { $_ -and (Test-Path $_) } | Select-Object -Unique
    $found = @()
    foreach ($d in $dirs) {
        $found += @(Get-ChildItem $d -Recurse -Filter '*.profraw' -File -ErrorAction SilentlyContinue)
    }
    $found = @($found | Sort-Object FullName -Unique)
    if ($since -ne [datetime]::MinValue) { $found = @($found | Where-Object { $_.LastWriteTime -ge $since }) }
    return $found
}

function ReportProfraw {
    $all = @(Get-ChildItem $ProfileDir -Recurse -Filter '*.profraw' -File -ErrorAction SilentlyContinue | Sort-Object LastWriteTime)
    if ($all.Count -eq 0) { Say "  no .profraw under $ProfileDir yet"; return }
    $sum = ($all | Measure-Object Length -Sum).Sum / 1MB
    Say ("  {0} .profraw under {1}: {2:N1} MB total; newest {3} ({4:N0} bytes, {5})" -f $all.Count, $ProfileDir, $sum, `
        $all[-1].FullName, $all[-1].Length, $all[-1].LastWriteTime.ToString('MM-dd HH:mm'))
    $stale = @($all | Where-Object { $_.LastWriteTime -lt (Get-Date).AddHours(-12) })
    if ($stale.Count) { Say "  of those, $($stale.Count) are older than 12h (earlier probes) - harvest only merges the session's own" }
}

# ================= phases =================
Say "======== pgo agent session: $Phase (pkg $Pkg)"

switch ($Phase) {

'status' {
    Say "engine in use      : $(ActiveEngine)"
    Say "stage-1 package    : $EnginePkg  $(if (Test-Path (Join-Path $EnginePkg 'strata.exe')) { 'installed' } else { 'NOT INSTALLED' })"
    Say "profile env in cfg : $(CurrentProfileEnv)"
    $p = EngineOfProcess
    Say "engine process     : $p"
    $proc1 = EngineProcess
    if ($proc1 -and $proc1.ExecutablePath -like "*$Pkg*") { Say "  the running engine IS the stage-1 package: its sample is being counted right now and lands on its exit" }
    elseif ($proc1) { Say "  the running engine is NOT $Pkg - it is collecting nothing; run -Phase activate -Yes first" }
    if (Test-Path $StampFile) { Say "session opened at    : $((Get-Content $StampFile -Raw).Trim())" }
    ReportProfraw
    $combined = Join-Path $ProfileDir 'combined.profdata'
    if (Test-Path $combined) { Get-Item $combined | ForEach-Object { Say "combined profile     : $($_.FullName) $($_.Length) bytes, $($_.LastWriteTime)" } }
    else { Say "combined profile     : none yet ($combined)" }
}

'arm' {
    SetProfileEnv $true | Out-Null
    Say "next: -Phase activate -Yes (or start the service yourself) - the engine picks the env up when it is next started."
}

'disarm' {
    SetProfileEnv $false | Out-Null
    Say "next: restart the service if you want the engine to run with no profile env."
}

'activate' {
    if (-not $Yes) { Say "-Phase activate stops the serving model (and the model takes ~17 min to load again). Re-run with -Yes when you are ready."; exit 2 }
    if (-not (Test-Path (Join-Path $EnginePkg 'strata.exe'))) { Say "$Pkg is not installed - run add_local_build.ps1 first."; exit 2 }
    if (-not (Test-Path $Py)) { Say "no Control python at $Py - start the service by hand instead."; exit 2 }
    Say "engine before      : $(ActiveEngine)"
    SetProfileEnv $true | Out-Null
    Say "grace 120s: finish what you are reading, the service stops after that."
    Start-Sleep -Seconds 120
    if (-not (StopServe 'switching to the instrumented engine')) { Say "FAILED to stop serving: nothing was switched."; exit 1 }
    $u = (& strata components use $Pkg --family qwen --output json 2>&1 | Out-String).Trim()
    Say "components use $Pkg --family qwen => $u"
    if ($LASTEXITCODE -ne 0) {
        Say "the switch failed: starting serving again on what was in use."
        & strata components use newest --family qwen --output json 2>&1 | Out-Null
        $s = StartServe; WaitReady 2700 $s | Out-Null
        exit 1
    }
    New-Item -ItemType Directory -Force -Path $AgentDir | Out-Null
    $srv = StartServe
    $ok = WaitReady 2700 $srv
    $p = EngineOfProcess
    Say "engine serving now : $p"
    if ($p -and $p.ExecutablePath -notlike "*$Pkg*") {
        Say "the engine that came up is NOT the stage-1 package - the sample will not be collected. Check: strata components engines"
        exit 1
    }
    (Get-Date).AddSeconds(-60).ToString('yyyy-MM-dd HH:mm:ss') | Set-Content -Path $StampFile -Encoding ascii
    Say "session window opened: samples newer than $((Get-Content $StampFile -Raw).Trim()) belong to this run"
    if ($ok) {
        Say "RUNNING ON THE INSTRUMENTED ENGINE. Do your real agent work now (tools, long prompts, parallel requests -"
        Say "PGO only learns what the counters see). The sample is written when the engine exits, so finish with:"
        Say "  .\pgo_agent_session.ps1 -Phase harvest -Yes"
    } else {
        Say "the engine did not report ready - see the serve-pgo-*.err.log in $Root; the stage-1 engine may have failed to start."
    }
}

'harvest' {
    if (-not $Yes) { Say "-Phase harvest stops the serving model to make the engine flush its sample. Re-run with -Yes when the agent work is done."; exit 2 }
    $since = $Since
    if ($since -eq [datetime]::MinValue -and (Test-Path $StampFile)) {
        try { $since = [datetime](Get-Content $StampFile -Raw).Trim() } catch { $since = [datetime]::MinValue }
    }
    if ($since -eq [datetime]::MinValue) {
        Say "no session stamp ($StampFile): every .profraw found will be gathered. Pass -Since 'yyyy-MM-dd HH:mm:ss' to be precise."
    } else { Say "gathering samples written since $since" }
    if (-not (StopServe 'the engine has to exit to write its .profraw')) { Say "serving did not stop cleanly - look above before merging." }
    Start-Sleep -Seconds 3
    New-Item -ItemType Directory -Force -Path $AgentDir | Out-Null
    $files = FindProfraw $since
    if ($files.Count -eq 0) {
        Say "NO .profraw from this session. Causes: the engine was killed instead of stopped; the engine that served was not $Pkg; or the counters were never reached."
        Say "check: strata components engines   and   the engine binary in the last start line above."
        exit 1
    }
    foreach ($f in $files) {
        Say ("  sample: {0}  {1:N0} bytes  {2}" -f $f.FullName, $f.Length, $f.LastWriteTime.ToString('MM-dd HH:mm:ss'))
        if ($f.DirectoryName -ne $AgentDir) {
            $dst = Join-Path $AgentDir $f.Name
            if (Test-Path $dst) { $dst = Join-Path $AgentDir ("{0}-{1}" -f (Get-Date -Format 'HHmmss'), $f.Name) }
            Move-Item $f.FullName $dst -Force
            Say "    -> moved to $dst"
        }
    }
    $raw = @(Get-ChildItem $AgentDir -Filter '*.profraw' -File | Sort-Object LastWriteTime)
    Say ("merging {0} sample(s), {1:N1} MB -> combined.profdata" -f $raw.Count, (($raw | Measure-Object Length -Sum).Sum / 1MB))
    if (-not (Test-Path $ProfTool)) { Say "no llvm-profdata at $ProfTool"; exit 1 }
    $out = Join-Path $ProfileDir 'combined.profdata'
    if (Test-Path $out) { Copy-Item $out (Join-Path $ProfileDir ("combined-prev-{0}.profdata" -f (Get-Date -Format 'yyyyMMdd-HHmmss'))) -Force }
    $paths = @($raw | ForEach-Object { $_.FullName })
    & $ProfTool merge -sparse "-output=$out" @paths 2>&1 | ForEach-Object { Say "  llvm-profdata: $_" }
    if ($LASTEXITCODE -ne 0 -or -not (Test-Path $out)) { Say "merge failed (exit $LASTEXITCODE) - the raw samples are kept in $AgentDir"; exit 1 }
    Copy-Item $out (Join-Path $ProfileDir ("combined-{0}.profdata" -f (Get-Date -Format 'yyyyMMdd-HHmmss'))) -Force
    Get-Item $out | ForEach-Object { Say ("combined: {0}  {1:N0} bytes" -f $_.FullName, $_.Length) }
    Say "profile breadth (what the counters actually saw):"
    & $ProfTool show '-summary' $out 2>&1 | Select-Object -First 12 | ForEach-Object { Say "  $_" }
    Say "hottest functions (should be ggml/llama hot paths, not just startup):"
    & $ProfTool show '--topn=12' $out 2>&1 | Select-Object -First 14 | ForEach-Object { Say "  $_" }
    $el = (ReadCfg).log
    if ($el -and (Test-Path $el)) {
        Say "engine throughput recorded in ${el}:"
        Get-Content $el -Tail 400 | Select-String -Pattern 'eval|tok/s|tokens per|predict' | Select-Object -Last 6 | ForEach-Object { Say "  $($_.Line.Trim())" }
    }
    Say "next: .\build_hip_pgo2.ps1    (reads $out)"
    Say "      then: .\add_local_build.ps1 -BuildDir $Root/build-hip-pgo2"
    Say "      stage 2's source must match stage 1's: a version-string bump costs at most that one function's"
    Say "      profile match; keep the code itself identical or clang will report out-of-date functions."
}

}
exit 0
