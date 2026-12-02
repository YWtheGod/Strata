$ErrorActionPreference = 'Continue'

. (Join-Path $PSScriptRoot 'paths.ps1')

$ErrorActionPreference = 'Continue'
$b  = 'https://nightly.repo.amd.com/rocm/whl-next'
$dl = (Join-Path $Work 'whl')
New-Item -ItemType Directory -Force $dl | Out-Null
$wheels = @(
  'rocm-sdk-core/rocm_sdk_core-10.2.0a20261022-py3-none-win_amd64.whl',
  'rocm-sdk-devel/rocm_sdk_devel-10.2.0a20261022-py3-none-win_amd64.whl',
  'rocm-sdk-libraries/rocm_sdk_libraries-10.2.0a20261022-py3-none-win_amd64.whl',
  'rocm-sdk-device-gfx1101/rocm_sdk_device_gfx1101-10.2.0a20261022-py3-none-win_amd64.whl'
)
foreach ($w in $wheels) {
  $name = $w.Split('/')[-1]
  Write-Output "GET $name"
  curl.exe -L --fail --retry 5 --retry-all-errors --connect-timeout 20 -o (Join-Path $dl $name) "$b/$w"
  if ($LASTEXITCODE -ne 0) { Write-Output "DOWNLOAD FAILED $name exit=$LASTEXITCODE"; exit 1 }
}
$sp = (Join-Path $Work 'rocmenv\Lib\site-packages')
foreach ($w in $wheels) {
  $name = $w.Split('/')[-1]
  Write-Output "UNPACK $name"
  & $LocalPython -c "import zipfile,sys; zipfile.ZipFile(sys.argv[1]).extractall(sys.argv[2])" (Join-Path $dl $name) $sp
  if ($LASTEXITCODE -ne 0) { Write-Output "UNPACK FAILED $name"; exit 1 }
}
Write-Output 'ALL DONE'
