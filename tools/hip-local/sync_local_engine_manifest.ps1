# sync_local_engine_manifest.ps1 -- make a local engine package's manifest match what is on its disk.
#
#   Why: `strata components add-build` hashes the files it copies (strata.exe + top-level *.dll + BUILD.json).
#   add_local_engine_data.ps1 later replaces some of those top-level DLLs with the released package's builds
#   (a locally built engine needs the released rocBLAS / hipBLASLt that its Tensile data was made for). The
#   manifest still carries the old bytes + sha256, so engine_component.verify() raises
#   "<file> is N bytes, the manifest says M" -> `strata components engines` calls the package unsafe and
#   `strata components use <pkg>` refuses it. This re-hashes every entry the manifest already lists.
#   It never adds or removes entries: the set of verified files stays exactly as it was.
#
#   pwsh -NoProfile -File sync_local_engine_manifest.ps1 -Pkg 0.1.70.37-windows-x86_64-hip-local
#   pwsh -NoProfile -File sync_local_engine_manifest.ps1 -Pkg <pkg> -DryRun
#   pwsh -NoProfile -File sync_local_engine_manifest.ps1 -All         # every *-local package in the library

[CmdletBinding()]
param(
    [string]$Pkg,
    [switch]$All,
    [switch]$DryRun
)
. (Join-Path $PSScriptRoot 'paths.ps1')


$ErrorActionPreference = 'Stop'
$lib = Join-Path $env:LOCALAPPDATA 'Strata\components\engine'

if (-not $Pkg -and -not $All) { Write-Output "give -Pkg <folder> or -All"; exit 2 }
$pkgs = if ($All) { @(Get-ChildItem $lib -Directory -Filter '*-local' | ForEach-Object { $_.Name }) } else { @($Pkg) }

foreach ($p in $pkgs) {
    $dir = Join-Path $lib $p
    $man = Join-Path $dir 'engine-component.json'
    Write-Output "=== $p"
    if (-not (Test-Path $man)) { Write-Output "  no manifest at $man -- skipped"; continue }

    $raw = Get-Content $man -Raw
    $json = $raw | ConvertFrom-Json
    $fixed = 0; $same = 0; $gone = 0

    for ($i = 0; $i -lt $json.files.Count; $i++) {
        $e = $json.files[$i]
        $fp = Join-Path $dir ($e.path -replace '/', '\')
        if (-not (Test-Path $fp)) { Write-Output ("  MISSING {0,-30} manifest says {1} bytes" -f $e.path, $e.bytes); $gone++; continue }
        $item = Get-Item $fp
        $sha = (Get-FileHash $fp -Algorithm SHA256).Hash.ToLower()
        if ($item.Length -eq [int]$e.bytes -and $sha -eq ([string]$e.sha256).ToLower()) { $same++; continue }
        Write-Output ("  fix   {0,-30} disk {1,12} {2}  <-  manifest {3,12} {4}" -f $e.path, $item.Length, $sha.Substring(0, 12), $e.bytes, ([string]$e.sha256).Substring(0, 12))
        $json.files[$i].bytes = [int]$item.Length
        $json.files[$i].sha256 = $sha
        $fixed++
    }

    # Files the package carries that no entry covers: reported, not added (the verified set is left as it was).
    $listed = @($json.files | ForEach-Object { $_.path.ToLower().Replace('\', '/') })
    $walked = Get-ChildItem $dir -File -Recurse | ForEach-Object { $_.FullName.Substring($dir.Length + 1).Replace('\', '/').ToLower() }
    $unlisted = @($walked | Where-Object { $listed -notcontains $_ -and $_ -ne 'engine-component.json' -and $_ -notlike 'engine-component.json.*' })
    Write-Output ("  entries: {0} unchanged, {1} rewritten, {2} missing; {3} file(s) on disk are not in the manifest ({4:N1} MB)" -f $same, $fixed, $gone, $unlisted.Count, ( ($walked | Where-Object { $unlisted -contains $_ } | ForEach-Object { (Get-Item (Join-Path $dir $_)).Length } | Measure-Object -Sum ).Sum / 1MB ))

    if ($DryRun) { Write-Output "  dry run: manifest untouched"; continue }
    if ($fixed -eq 0) { Write-Output "  nothing to rewrite"; continue }

    $bak = "$man.bak-$(Get-Date -Format 'yyyyMMdd-HHmmss')"
    Copy-Item $man $bak -Force
    $json | ConvertTo-Json -Depth 12 | Set-Content $man -Encoding utf8NoBOM
    Write-Output "  wrote $man (backup: $bak)"
}
