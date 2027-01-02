<#
  sign-and-publish-windows.ps1 - ONE-command Windows release signing.

  Signs the app, packs the setup program around the signed app, signs the setup
  and replaces the files on the GitHub release. The uninstaller is signed too.

  The release workflow keeps what the setup is made of as the artifact
  "windows-setup-kit" (90 days). This script starts from that kit, never from
  the release files, so it can be run again for the same tag.

  PREREQUISITES:
    - SimplySign Desktop, logged in, with "register certificate in the Windows
      store" enabled, so the cert is in CurrentUser\My.
    - signtool (Windows SDK), gh CLI logged in (gh auth login).
    - NSIS 3.08 or newer:  winget install NSIS.NSIS

  USAGE:
    .\sign-and-publish-windows.ps1 -Tag v1.1.6.14
    .\sign-and-publish-windows.ps1 -Tag v1.1.6.14 -NoUpload           # do not replace anything
    .\sign-and-publish-windows.ps1 -Tag v1.1.6.14 -Thumbprint ABC123  # pin a cert

  AFTERWARDS run ./publish-updates.sh <tag> on the web server. Until then the
  apps are still offered the unsigned setup.

  Keep this file plain ASCII: Windows PowerShell 5.1 misreads anything else.
#>
param(
  [Parameter(Mandatory)][ValidatePattern('^v\d+(\.\d+){2,3}$')][string]$Tag,
  [string]$Repo = "hoep/privycs-vpn",
  [string]$Thumbprint,
  [string]$TimestampUrl = "http://time.certum.pl",
  [switch]$NoUpload
)
$ErrorActionPreference = "Stop"

# --- locate the tools ---
function Find-SignTool {
  $cmd = Get-Command signtool.exe -ErrorAction SilentlyContinue
  if ($cmd) { return $cmd.Source }
  foreach ($r in @("${env:ProgramFiles(x86)}\Windows Kits\10\bin", "${env:ProgramFiles}\Windows Kits\10\bin")) {
    if (Test-Path $r) {
      $st = Get-ChildItem $r -Recurse -Filter signtool.exe -ErrorAction SilentlyContinue |
            Where-Object { $_.FullName -match '\\x64\\' } | Sort-Object FullName -Descending | Select-Object -First 1
      if ($st) { return $st.FullName }
    }
  }
  throw "signtool.exe not found - install the Windows SDK."
}
function Find-MakeNsis {
  $cmd = Get-Command makensis.exe -ErrorAction SilentlyContinue
  if ($cmd) { return $cmd.Source }
  foreach ($r in @(${env:ProgramFiles(x86)}, $env:ProgramFiles)) {
    if ($r -and (Test-Path "$r\NSIS\makensis.exe")) { return "$r\NSIS\makensis.exe" }
  }
  throw "makensis.exe not found - run: winget install NSIS.NSIS"
}
$signtool = Find-SignTool
$makensis = Find-MakeNsis
Write-Host "signtool: $signtool"
Write-Host "makensis: $makensis"

# --- pick code-signing cert ---
if (-not $Thumbprint) {
  $certs = @(Get-ChildItem Cert:\CurrentUser\My -CodeSigningCert | Where-Object { $_.NotAfter -gt (Get-Date) })
  if ($certs.Count -eq 0) { throw "No valid code-signing cert in CurrentUser\My. Is SimplySign Desktop logged in + cert registered in the store?" }
  if ($certs.Count -gt 1) {
    Write-Host "Multiple code-signing certs - pass -Thumbprint:"; $certs | ForEach-Object { Write-Host "  $($_.Thumbprint)  $($_.Subject)" }
    throw "Ambiguous certificate."
  }
  $Thumbprint = $certs[0].Thumbprint
  Write-Host "Using cert: $($certs[0].Subject)  [$Thumbprint]"
}

function Invoke-Sign([string]$File) {
  Write-Host "`n=== Signing $File ===" -ForegroundColor Cyan
  & $signtool sign /sha1 $Thumbprint /fd sha256 /tr $TimestampUrl /td sha256 /v $File | Out-Host
  if ($LASTEXITCODE -ne 0) { throw "signtool sign failed for $File" }
  & $signtool verify /pa /v $File | Out-Host
  if ($LASTEXITCODE -ne 0) { throw "signtool verify failed for $File" }
}

# --- work in a temp dir ---
$ver = $Tag.Substring(1)
$work = Join-Path $env:TEMP "privycs-sign-$Tag"
if (Test-Path $work) { Remove-Item $work -Recurse -Force }
New-Item -ItemType Directory -Path $work | Out-Null
Push-Location $work
try {
  # 1. the kit from the finished release build of this tag
  Write-Host "`n=== Downloading the setup kit of $Tag from $Repo ===" -ForegroundColor Cyan
  $json = & gh run list --repo $Repo --workflow desktop-release.yml --branch $Tag --event push --limit 1 --json databaseId,status,conclusion
  if ($LASTEXITCODE -ne 0) { throw "gh run list failed (exit $LASTEXITCODE)" }
  $run = ($json | Out-String | ConvertFrom-Json) | Select-Object -First 1
  if (-not $run) { throw "No release build found for $Tag." }
  if ($run.status -ne "completed") { throw "The release build of $Tag is still running. Try again when it is done." }
  if ($run.conclusion -ne "success") { throw "The release build of $Tag did not succeed ($($run.conclusion))." }
  & gh run download $run.databaseId --repo $Repo --name windows-setup-kit --dir kit
  if ($LASTEXITCODE -ne 0) { throw "No setup kit for $Tag. Either the kit is older than 90 days, the release did not rebuild Windows, or it is older than this script." }

  $bin = Join-Path $work "kit\bin"
  $nsi = Join-Path $work "kit\windows\installer"
  $app = Join-Path $bin "privycs-vpn.exe"
  foreach ($p in @($app, "$bin\wintun.dll", "$nsi\project.nsi", "$nsi\wails_tools.nsh")) {
    if (-not (Test-Path $p)) { throw "The setup kit is incomplete: $p is missing." }
  }

  # 2. the app
  Invoke-Sign $app

  # 3. the setup around it. makensis runs sign.cmd for the uninstaller.
  Write-Host "`n=== Packing the setup ===" -ForegroundColor Cyan
  @("@echo off",
    "`"$signtool`" sign /sha1 $Thumbprint /fd sha256 /tr $TimestampUrl /td sha256 %1 || exit /b 1",
    "`"$signtool`" verify /pa %1 || exit /b 1") | Out-File -Encoding ASCII (Join-Path $nsi "sign.cmd")
  Push-Location $nsi
  try {
    & $makensis /V2 "/DARG_WAILS_AMD64_BINARY=$app" "/DSIGN_COMMAND=.\sign.cmd" project.nsi | Out-Host
    if ($LASTEXITCODE -ne 0) { throw "makensis failed (exit $LASTEXITCODE)" }
  } finally { Pop-Location }
  $setup = Join-Path $bin "privycs-vpn-amd64-installer.exe"
  if (-not (Test-Path $setup)) { throw "makensis did not write $setup" }
  Invoke-Sign $setup

  # 4. release names + checksums
  $names = @("privycs-vpn-windows-amd64-$ver.exe", "privycs-vpn-windows-amd64-setup-$ver.exe")
  Copy-Item $app $names[0]
  Copy-Item $setup $names[1]
  $upload = @()
  foreach ($f in $names) {
    $hash = (Get-FileHash $f -Algorithm SHA256).Hash.ToLower()
    [IO.File]::WriteAllText((Join-Path $work "$f.sha256"), "$hash  $f`n")
    $upload += $f; $upload += "$f.sha256"
  }

  # 5. replace the files on the release
  if ($NoUpload) {
    Write-Host "`n-NoUpload: signed files are in $work" -ForegroundColor Yellow
  } else {
    Write-Host "`n=== Uploading signed files to $Tag ===" -ForegroundColor Cyan
    & gh release upload $Tag --repo $Repo --clobber @upload
    if ($LASTEXITCODE -ne 0) { throw "gh release upload failed (exit $LASTEXITCODE)" }
    Write-Host "`nDone - signed + published: $($names -join ', ')" -ForegroundColor Green
    Write-Host "Next, on the web server: ./publish-updates.sh $Tag" -ForegroundColor Yellow
  }
} finally {
  Pop-Location
}
