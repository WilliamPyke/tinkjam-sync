# Installs Tinkjam Sync for the current user, with no administrator and no questions:
#   powershell -ExecutionPolicy Bypass -c "irm https://tinkjam.com/downloads/install.ps1 | iex"
# Reads windows.json, checks that Tinkjam's release key signed it (the same check and keys as src\ReleaseSignature.cs),
# downloads the installer, checks its SHA-256 against the signed one, and runs it silently.
# Safe to run again: when the same version is installed it only makes sure Tinkjam Sync is running.
# Arguments after the script name go to the installer (when run as a file, not through iex), except:
#   --dev                                     reads windows.json from $env:TINKJAM_SYNC_DOWNLOADS; still verified
#   --verify-only <windows.json> [installer]  only checks a manifest (and an installer against it)
$ErrorActionPreference = 'Stop'
$extra = @($args)
$dev = $extra -contains '--dev'
$extra = @($extra | Where-Object { $_ -ne '--dev' })
$downloads = 'https://tinkjam.com/downloads'
if ($dev -and $env:TINKJAM_SYNC_DOWNLOADS) {
  $downloads = $env:TINKJAM_SYNC_DOWNLOADS.TrimEnd('/')
  Write-Host "Development mode: reading windows.json from $downloads (its signature is still checked)."
} elseif ($env:TINKJAM_SYNC_DOWNLOADS) {
  Write-Host 'Ignoring TINKJAM_SYNC_DOWNLOADS (it is only used with --dev).'
}
[Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12

# Tinkjam's release keys by keyId, as CNG ECCPUBLICBLOBs: the same as src\ReleaseSignature.cs. The second is held back for rotation.
$releaseKeys = New-Object 'System.Collections.Generic.Dictionary[string,string]'
$releaseKeys['ef314cdf2274b761'] = 'RUNTMSAAAAA5aFaGlpERe+lpSUGPRsIz0lnTCa5qs2zUPUsIolcpv7KsIz2RJedQYeQTMpWPm5J6uvfyvxKLjzyXTeW3OXvC'
$releaseKeys['abba1fb4c21713ca'] = 'RUNTMSAAAABSAaQjgDiG5lDObGBd9xFcsDcqwgHz/mSiMxA4lGNXBUDhFCMeTyVAPsq9VlyUSg92MzWhQPZ9PLtzBb7XOaHf'

# Why windows.json is not a release Tinkjam signed, or $null when it is.
function Get-TinkjamReleaseProblem($manifest) {
  if ($manifest -isnot [Management.Automation.PSCustomObject]) { return 'it is not readable' }
  # A missing field reads as $null, also under a profile's Set-StrictMode.
  $read = { param($name) $property = $manifest.PSObject.Properties[$name]; if ($property) { $property.Value } }
  # The exact text the signature covers, as ReleaseSignature.Canonical builds it.
  $lines = @('tinkjam-release-v1', 'kind=windows')
  foreach ($field in 'version', 'build', 'url', 'sha256', 'minimumSystemVersion') {
    $value = & $read $field
    if ($null -eq $value) { $value = '' }
    elseif ($value -isnot [string] -or $value.IndexOf("`n") -ge 0 -or $value.IndexOf("`r") -ge 0) { return 'it is not readable' }
    $lines += "$field=$value"
  }
  $keyId = & $read 'keyId'
  $signature = & $read 'signature'
  if ($keyId -isnot [string] -or $signature -isnot [string]) { return 'it is not signed' }
  if (-not $releaseKeys.ContainsKey($keyId)) { return 'it is signed by a key Tinkjam does not use' }
  try { $raw = [Convert]::FromBase64String($signature) } catch { return 'its signature is not readable' }
  if ($raw.Length -ne 64) { return 'its signature is not readable' }
  $key = $null; $ecdsa = $null
  try {
    $key = [Security.Cryptography.CngKey]::Import([Convert]::FromBase64String($releaseKeys[$keyId]), [Security.Cryptography.CngKeyBlobFormat]::EccPublicBlob)
    $ecdsa = New-Object Security.Cryptography.ECDsaCng $key
    $ecdsa.HashAlgorithm = [Security.Cryptography.CngAlgorithm]::Sha256
    $valid = $ecdsa.VerifyData([Text.Encoding]::UTF8.GetBytes($lines -join "`n"), $raw)
  } catch { $valid = $false } finally {
    if ($ecdsa) { $ecdsa.Dispose() }
    if ($key) { $key.Dispose() }
  }
  if (-not $valid) { return 'its signature does not match' }
  if ("$(& $read 'sha256')" -notmatch '^[0-9a-fA-F]{64}$') { return 'its checksum is not readable' }
  if (-not (& $read 'version')) { return 'its version is not readable' }
  return $null
}

function Read-TinkjamRelease([string]$text, [string]$from) {
  try { $manifest = $text | ConvertFrom-Json } catch { $manifest = $null }
  $problem = Get-TinkjamReleaseProblem $manifest
  if ($problem) { throw "The release information at $from is not signed by Tinkjam ($problem). Nothing was installed." }
  $manifest
}

function Assert-TinkjamDownload([string]$file, [string]$expected) {
  $expected = $expected.ToLowerInvariant()
  $actual = (Get-FileHash -Algorithm SHA256 $file).Hash.ToLowerInvariant()
  if ($actual -ne $expected) { throw "The download does not match the checksum Tinkjam signed (SHA-256 $actual, expected $expected). Nothing was installed." }
}

if ($extra.Count -gt 0 -and $extra[0] -eq '--verify-only') {
  if ($extra.Count -lt 2) { throw 'Usage: install.ps1 --verify-only <windows.json> [installer]' }
  $file = (Resolve-Path $extra[1]).Path
  $manifest = Read-TinkjamRelease ([IO.File]::ReadAllText($file)) $file
  if ($extra.Count -ge 3) { Assert-TinkjamDownload (Resolve-Path $extra[2]).Path $manifest.sha256 }
  Write-Host "$file is signed by Tinkjam (version $($manifest.version))$(if ($extra.Count -ge 3) { ', and the installer matches it' })."
  return
}

$installDir = Join-Path $env:LOCALAPPDATA 'Programs\Tinkjam Sync'
for ($i = 0; $i -lt $extra.Count - 1; $i++) {
  if ($extra[$i] -eq '--install-dir') { $installDir = $extra[$i + 1] }
}
$installed = Join-Path $installDir 'TinkjamSync.exe'
# Windows PowerShell joins -ArgumentList items without quoting them.
function Join-Arguments($list) { ($list | ForEach-Object { if ($_ -match '[\s"]') { '"' + ($_ -replace '"', '\"') + '"' } else { $_ } }) -join ' ' }

$web = New-Object Net.WebClient
$web.Encoding = [Text.Encoding]::UTF8
# windows.json names the version and its hash together, so a cache can never pair an old file with a new hash.
$manifest = Read-TinkjamRelease $web.DownloadString("$downloads/windows.json") "$downloads/windows.json"
$expected = $manifest.sha256.ToLowerInvariant()

if ((Test-Path $installed) -and (Get-FileHash -Algorithm SHA256 $installed).Hash.ToLowerInvariant() -eq $expected) {
  # Already this version. Starting it again only shows the running copy, or starts it if it stopped.
  if ($extra.Count -gt 0) { Start-Process -FilePath $installed -ArgumentList (Join-Arguments $extra) } else { Start-Process -FilePath $installed }
  Write-Host 'Tinkjam Sync is already installed and up to date. Its icon is near the clock (click the ^ arrow if it is not showing).'
  return
}

$setup = Join-Path ([IO.Path]::GetTempPath()) ('TinkjamSyncSetup-' + [Guid]::NewGuid().ToString('N') + '.exe')
try {
  Write-Host "Downloading Tinkjam Sync $(("$($manifest.version)" -split '\+')[0])..."
  $web.DownloadFile("$downloads/TinkjamSyncSetup.exe?v=" + [Uri]::EscapeDataString("$($manifest.version)"), $setup)
  Assert-TinkjamDownload $setup $expected
  # Once the installer is code-signed, also require Get-AuthenticodeSignature $setup to be Valid and Tinkjam's here.
  # Not -Wait: in Windows PowerShell that also waits for the app the installer starts, which keeps running.
  $process = Start-Process -FilePath $setup -ArgumentList (Join-Arguments (@('/install', '/silent') + $extra)) -PassThru
  $null = $process.Handle
  $process.WaitForExit()
  if ($process.ExitCode -ne 0) { throw "The installer failed (exit code $($process.ExitCode)). Its log: $env:USERPROFILE\.tinkjam\logs\sync.log" }
} finally {
  Remove-Item -Force -ErrorAction SilentlyContinue $setup
}
Write-Host 'Tinkjam Sync is installed and running. Its icon is near the clock (click the ^ arrow if it is not showing).'
Write-Host 'If this computer is not connected yet, a page opens in the browser: the person at this computer signs in and presses Connect.'
