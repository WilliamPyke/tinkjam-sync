# Checks install.ps1's release check without installing anything: a signed windows.json passes, and
# tampered copies of it (and of its installer) are refused. Run in Windows PowerShell after a build:
#   powershell -NoProfile -ExecutionPolicy Bypass -File windows\test-install-verify.ps1 [windows.json] [TinkjamSyncSetup.exe]
# Defaults to windows\dist\.
param([string]$Manifest = (Join-Path $PSScriptRoot 'dist\windows.json'), [string]$Installer = (Join-Path $PSScriptRoot 'dist\TinkjamSyncSetup.exe'))
$ErrorActionPreference = 'Stop'
$install = Join-Path $PSScriptRoot 'install.ps1'
if (-not (Test-Path $Manifest)) { throw "No signed windows.json at $Manifest (download https://tinkjam.com/downloads/windows.json)" }
$text = [IO.File]::ReadAllText($Manifest)
$work = Join-Path ([IO.Path]::GetTempPath()) ('tinkjam-verify-test-' + [Guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory $work | Out-Null
$script:passed = 0
$script:failed = 0

# Expect 'pass', or words the refusal must contain.
function Test-Case([string]$want, [string]$label, [string[]]$arguments) {
  try {
    $output = (& $install --verify-only @arguments 6>&1 | Out-String).Trim()
    $got = 'pass'
  } catch {
    $output = $_.Exception.Message
    $got = 'refused'
  }
  if (($want -eq 'pass' -and $got -eq 'pass') -or ($want -ne 'pass' -and $got -eq 'refused' -and $output.Contains($want))) {
    $script:passed++; Write-Host ('ok    {0,-30} {1}' -f $label, $output)
  } else {
    $script:failed++; Write-Host ('WRONG {0,-30} expected "{1}", got {2}: {3}' -f $label, $want, $got, $output)
  }
}

# A copy of the manifest with one regex replacement.
function New-Tampered([string]$name, [string]$pattern, [string]$replacement) {
  $changed = [regex]::Replace($text, $pattern, $replacement)
  if ($changed -eq $text) { throw "The edit for $name changed nothing" }
  $file = Join-Path $work "$name.json"
  [IO.File]::WriteAllText($file, $changed, (New-Object Text.UTF8Encoding $false))
  $file
}

try {
  $sha = [regex]::Match($text, '"sha256":\s*"([^"]*)"').Groups[1].Value
  $otherSha = $(if ($sha[0] -eq '0') { '1' } else { '0' }) + $sha.Substring(1)
  $signature = [regex]::Match($text, '"signature":\s*"([^"]*)"').Groups[1].Value
  $otherSignature = $(if ($signature[0] -eq 'A') { 'B' } else { 'A' }) + $signature.Substring(1)
  $keyId = [regex]::Match($text, '"keyId":\s*"([^"]*)"').Groups[1].Value
  $otherKey = if ($keyId -eq 'ef314cdf2274b761') { 'abba1fb4c21713ca' } else { 'ef314cdf2274b761' }

  Test-Case 'pass' 'signed manifest' @($Manifest)
  Test-Case 'does not match' 'sha256 changed' @(New-Tampered sha256 $sha $otherSha)
  Test-Case 'does not match' 'url changed' @(New-Tampered url '("url":\s*")https://[^/]*/' '$1https://example.com/')
  Test-Case 'does not match' 'version changed' @(New-Tampered version '("version":\s*")[^"]*' '${1}9.9.9')
  Test-Case 'does not match' 'build added' @(New-Tampered build '("version":\s*"[^"]*",)' '$1 "build": "1",')
  Test-Case 'it is not readable' 'line break added to url' @(New-Tampered newline '("url":\s*"[^"]*)"' '$1\nx"')
  Test-Case 'it is not readable' 'sha256 made a number' @(New-Tampered shanumber '"sha256":\s*"[^"]*"' '"sha256": 12')
  Test-Case 'does not match' 'signature corrupted' @(New-Tampered badsig ([regex]::Escape($signature)) $otherSignature)
  Test-Case 'signature is not readable' 'signature truncated' @(New-Tampered shortsig ([regex]::Escape($signature)) $signature.Substring(44))
  Test-Case 'it is not signed' 'signature missing' @(New-Tampered nosig ',\s*"signature":\s*"[^"]*"' '')
  Test-Case 'a key Tinkjam does not use' 'keyId unknown' @(New-Tampered unknownkey $keyId '0000000000000000')
  Test-Case 'does not match' 'keyId names the other key' @(New-Tampered otherkey $keyId $otherKey)
  Test-Case 'it is not readable' 'not JSON' @(New-Tampered notjson '^\{' '[')

  if (Test-Path $Installer) {
    Test-Case 'pass' 'signed manifest and installer' @($Manifest, $Installer)
    $tampered = Join-Path $work 'tampered.exe'
    Copy-Item $Installer $tampered
    [IO.File]::AppendAllText($tampered, 'x')
    Test-Case 'does not match the checksum' 'installer changed by one byte' @($Manifest, $tampered)
  } else {
    Write-Host "(no installer at ${Installer}: skipped the installer checks)"
  }
} finally {
  Remove-Item -Recurse -Force $work
}
Write-Host "$script:passed passed, $script:failed failed"
if ($script:failed -ne 0) { exit 1 }
