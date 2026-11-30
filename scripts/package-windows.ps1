[CmdletBinding()]
param(
  [string]$NodePath,
  [string]$NodeLicensePath,
  [ValidatePattern('^Event-Q(?:-[A-Za-z0-9][A-Za-z0-9._-]{0,79})?$')][string]$OutputName = 'Event-Q',
  [switch]$ReplaceExisting,
  [switch]$Archive
)
$ErrorActionPreference = 'Stop'
$repoDirectory = [IO.Path]::GetFullPath((Split-Path -Parent $PSScriptRoot))
$distributionDirectory = [IO.Path]::GetFullPath((Join-Path $repoDirectory 'dist\windows'))
$packageDirectory = [IO.Path]::GetFullPath((Join-Path $distributionDirectory $OutputName))
$stageDirectory = [IO.Path]::GetFullPath((Join-Path $distributionDirectory ('.Event-Q-stage-' + [guid]::NewGuid().ToString('N'))))
$archiveFile = [IO.Path]::GetFullPath((Join-Path $distributionDirectory ($OutputName + '.zip')))
$temporaryArchive = [IO.Path]::GetFullPath((Join-Path $distributionDirectory ('.Event-Q-archive-' + [guid]::NewGuid().ToString('N') + '.zip')))
$archiveStarted = $false
$published = $false

function Get-PackageSha256([string]$path) {
  # Works in Windows PowerShell installations without Get-FileHash available.
  $stream = [IO.File]::OpenRead($path)
  $algorithm = [Security.Cryptography.SHA256]::Create()
  try { return [BitConverter]::ToString($algorithm.ComputeHash($stream)).Replace('-', '') }
  finally { $algorithm.Dispose(); $stream.Dispose() }
}

function Assert-PackageChild([string]$path) {
  $absolute = [IO.Path]::GetFullPath($path)
  if (-not [string]::Equals((Split-Path -Parent $absolute), $distributionDirectory, [StringComparison]::OrdinalIgnoreCase)) {
    throw 'Das Paketziel liegt außerhalb des vorgesehenen dist/windows-Verzeichnisses.'
  }
}

function Move-PackageDirectory([string]$source, [string]$destination) {
  Assert-PackageChild $source
  Assert-PackageChild $destination
  $sourceInfo = Get-Item -LiteralPath $source -Force -ErrorAction Stop
  if (-not $sourceInfo.PSIsContainer -or ($sourceInfo.Attributes -band [IO.FileAttributes]::ReparsePoint)) {
    throw 'Nur ein vorhandener unverknüpfter Paketordner darf umbenannt werden.'
  }
  if (Test-Path -LiteralPath $destination) { throw 'Das Umbenennungsziel für das Paket existiert bereits.' }
  # Both paths are immediate children of the same ordinary directory. Unlike
  # Move-Item, Directory.Move cannot fall back to partially copying the tree.
  [IO.Directory]::Move([IO.Path]::GetFullPath($source), [IO.Path]::GetFullPath($destination))
}

function Move-PackageFile([string]$source, [string]$destination) {
  Assert-PackageChild $source
  Assert-PackageChild $destination
  $sourceInfo = Get-Item -LiteralPath $source -Force -ErrorAction Stop
  if ($sourceInfo.PSIsContainer -or ($sourceInfo.Attributes -band [IO.FileAttributes]::ReparsePoint)) {
    throw 'Nur eine vorhandene unverknüpfte Paketdatei darf umbenannt werden.'
  }
  if (Test-Path -LiteralPath $destination) { throw 'Das Umbenennungsziel für die Paketdatei existiert bereits.' }
  [IO.File]::Move([IO.Path]::GetFullPath($source), [IO.Path]::GetFullPath($destination))
}

function Copy-PackageFile([string]$relative) {
  $source = Join-Path $repoDirectory $relative
  if (-not (Test-Path -LiteralPath $source -PathType Leaf)) { throw ('Benötigte Paketdatei fehlt: ' + $relative) }
  if ((Get-Item -LiteralPath $source -Force).Attributes -band [IO.FileAttributes]::ReparsePoint) { throw ('Verknüpfungen werden nicht gepackt: ' + $relative) }
  $destination = Join-Path $stageDirectory $relative
  New-Item -ItemType Directory -Path (Split-Path -Parent $destination) -Force | Out-Null
  Copy-Item -LiteralPath $source -Destination $destination
}

function Copy-PackageTree([string]$relative) {
  $source = Join-Path $repoDirectory $relative
  if (-not (Test-Path -LiteralPath $source -PathType Container)) { throw ('Benötigter Paketordner fehlt: ' + $relative) }
  $entries = @((Get-Item -LiteralPath $source -Force)) + @(Get-ChildItem -LiteralPath $source -Force -Recurse)
  if ($entries | Where-Object { $_.Attributes -band [IO.FileAttributes]::ReparsePoint }) { throw ('Verknüpfungen werden nicht gepackt: ' + $relative) }
  $destination = Join-Path $stageDirectory $relative
  New-Item -ItemType Directory -Path (Split-Path -Parent $destination) -Force | Out-Null
  Copy-Item -LiteralPath $source -Destination $destination -Recurse
}

Assert-PackageChild $packageDirectory
Assert-PackageChild $stageDirectory
Assert-PackageChild $archiveFile
Assert-PackageChild $temporaryArchive
foreach ($directory in @($repoDirectory, (Join-Path $repoDirectory 'dist'), $distributionDirectory)) {
  if (Test-Path -LiteralPath $directory) {
    $directoryInfo = Get-Item -LiteralPath $directory -Force -ErrorAction Stop
    if (-not $directoryInfo.PSIsContainer -or ($directoryInfo.Attributes -band [IO.FileAttributes]::ReparsePoint)) {
      throw 'Der Paketpfad darf keine Verknüpfungen oder Dateien als Verzeichnisse enthalten.'
    }
  }
}
$publicationTarget = if ($Archive) { $archiveFile } else { $packageDirectory }
if (Test-Path -LiteralPath $publicationTarget) {
  if (-not $ReplaceExisting) { throw ('Paketziel existiert bereits: ' + $publicationTarget + '. Mit -ReplaceExisting bleibt es als Sicherung erhalten, alternativ einen neuen -OutputName wählen.') }
  $existingTarget = Get-Item -LiteralPath $publicationTarget -Force
  if (($existingTarget.Attributes -band [IO.FileAttributes]::ReparsePoint) -or $existingTarget.PSIsContainer -eq [bool]$Archive) {
    throw 'Ein verknüpftes oder typfremdes vorhandenes Paketziel wird nicht verschoben.'
  }
}
# This script never builds or installs. Refuse incomplete artifacts.
foreach ($relative in @('apps\client\build\windows\x64\runner\Release\event_queue_client.exe', 'apps\client\build\web\index.html', 'services\api\node_modules\qrcode-generator\package.json', 'integrations\windows-guard\build\EventQ.WindowGuard.exe')) {
  if (-not (Test-Path -LiteralPath (Join-Path $repoDirectory $relative) -PathType Leaf)) { throw ('Vor dem Paketieren bauen beziehungsweise Abhängigkeiten bereitstellen: ' + $relative) }
}
if (-not $NodePath) {
  $nodeCommand = Get-Command node.exe -CommandType Application -ErrorAction Stop | Select-Object -First 1
  $NodePath = $nodeCommand.Source
}
$NodePath = (Resolve-Path -LiteralPath $NodePath).Path
$nodeVersion = (& $NodePath --version | Select-Object -Last 1).Trim()
if ($LASTEXITCODE -ne 0 -or $nodeVersion -notmatch '^v(\d+)\.\d+\.\d+$' -or [int]$Matches[1] -lt 22) { throw 'Für das Paket wird Node.js ab Version 22 benötigt.' }
# Windows PowerShell 5 strips embedded quotes in native command arguments.
$nodeArchitecture = (& $NodePath -p 'process.platform.concat(String.fromCharCode(58),process.arch)' | Select-Object -Last 1).Trim()
if ($LASTEXITCODE -ne 0 -or $nodeArchitecture -ne 'win32:x64') { throw 'Für dieses Windows-x64-Paket wird eine Windows-x64-Node-Laufzeit benötigt.' }
if (-not $NodeLicensePath) {
  $candidate = Join-Path (Split-Path -Parent $NodePath) 'LICENSE'
  if (Test-Path -LiteralPath $candidate -PathType Leaf) { $NodeLicensePath = $candidate }
}

try {
  New-Item -ItemType Directory -Path $stageDirectory -Force | Out-Null
  # Positive list only: never copy the working tree, .local or user configuration.
  foreach ($relative in @(
    'Start-Event-Q.cmd',
    'Start-Event-Q-Web.cmd',
    'LICENSE',
    'THIRD_PARTY_NOTICES.md',
    'package.json',
    'services\api\package.json',
    'services\api\package-lock.json',
    'scripts\start-demo.mjs',
    'scripts\start-web.mjs',
    'scripts\build-windows-guard.ps1',
    'scripts\setup-lan-tls.ps1',
    'scripts\read-lan-tls.ps1',
    'scripts\setup-lan-firewall.ps1',
    'integrations\windows-guard\build\EventQ.WindowGuard.exe',
    'integrations\windows-guard\GuardCore.cs',
    'integrations\windows-guard\Program.cs',
    'integrations\windows-guard\GuardSelfTest.cs',
    'integrations\windows-guard\README.md'
  )) { Copy-PackageFile $relative }
  foreach ($relative in @(
    'apps\client\build\windows\x64\runner\Release',
    'apps\client\build\web',
    'docs',
    'services\api\src',
    'services\api\node_modules\qrcode-generator'
  )) { Copy-PackageTree $relative }
  $runtimeDirectory = Join-Path $stageDirectory 'runtime'
  New-Item -ItemType Directory -Path $runtimeDirectory -Force | Out-Null
  Copy-Item -LiteralPath $NodePath -Destination (Join-Path $runtimeDirectory 'node.exe')
  $licenseDestination = Join-Path $runtimeDirectory 'LICENSE-node.txt'
  if ($NodeLicensePath) {
    Copy-Item -LiteralPath $NodeLicensePath -Destination $licenseDestination
  } else {
    # The installed MSI may omit LICENSE; fetch text from the matching official tag.
    Invoke-WebRequest -UseBasicParsing -Uri ('https://raw.githubusercontent.com/nodejs/node/' + $nodeVersion + '/LICENSE') -OutFile $licenseDestination
  }
  if (-not (Get-Content -LiteralPath $licenseDestination -TotalCount 1).StartsWith('Node.js is licensed for use as follows:')) { throw 'Die Node-Lizenzdatei ist ungültig.' }
  $forbidden = Get-ChildItem -LiteralPath $stageDirectory -Force -Recurse | Where-Object {
    $_.Name -match '^(?:\.local|\.git|\.env(?:\..*)?|desktop-bridge\.json|event-q-bridge\.js|played-history\.json|playlist-library\.json|party-protection\.json|window-guard\.json|(?:.+\.)?receipts\.json|cookies(?:\..*)?)$'
  }
  if ($forbidden) { throw 'Das Paket enthält unerlaubte lokale Konfiguration oder Sitzungsdateien.' }
  @"
Event Queue - lokales Windows-x64-Paket

Start: Start-Event-Q.cmd
Web-Oberfläche: Start-Event-Q-Web.cmd
Node.js und der optionale Windows-Fensterhelfer sind enthalten.
Anleitungen: docs\device-setup.md und docs\security.md.

Ohne eigene Spotify-Konfiguration startet eine ausdrücklich gekennzeichnete
Demo mit erfundenen Titeln, ohne Musikwiedergabe. Die optionale offizielle
Spotify-Web-API wird lokal unter /organizer eingerichtet. Eigene Client ID
und Anmeldung erforderlich. Keine Spotify-Desktop-Modifikation enthalten.

Dieses Paket enthält keine Konten, Cookies, Passwörter, Tokens, Zertifikate,
privaten Schlüssel, Verlauf oder lokale Konfiguration. Der API-Kern bindet
nur an Loopback; Tablet-Zugang erfordert separate lokale Einrichtung.
Drittanbieter-Lizenzen in THIRD_PARTY_NOTICES.md und runtime/LICENSE-node.txt
beachten. Die generierte Flutter-Lizenzregistrierung bleibt im Build enthalten.
"@ | Set-Content -LiteralPath (Join-Path $stageDirectory 'README-PORTABLE.txt') -Encoding UTF8
  $manifest = [ordered]@{
    name = 'Event-Q Desktop'
    builtAt = [DateTime]::UtcNow.ToString('o')
    platform = 'windows-x64'
    nodeVersion = $nodeVersion
    nodeSha256 = Get-PackageSha256 (Join-Path $runtimeDirectory 'node.exe')
    sourceCommit = $null
    sourceDirty = $null
    localStateIncluded = $false
  }
  $gitCommand = Get-Command git -ErrorAction SilentlyContinue
  if ($gitCommand) {
    $commit = & $gitCommand.Source -C $repoDirectory rev-parse HEAD 2>$null
    if ($LASTEXITCODE -eq 0) {
      $manifest.sourceCommit = ($commit | Select-Object -Last 1).Trim()
      $changes = & $gitCommand.Source -C $repoDirectory status --porcelain --untracked-files=normal 2>$null
      if ($LASTEXITCODE -eq 0) { $manifest.sourceDirty = @($changes).Count -gt 0 }
    }
  }
  $manifest | ConvertTo-Json | Set-Content -LiteralPath (Join-Path $stageDirectory 'package-manifest.json') -Encoding UTF8
  if ($Archive) {
    # Zip only the newly completed positive-list stage, never an older output.
    Add-Type -AssemblyName System.IO.Compression.FileSystem
    if (Test-Path -LiteralPath $temporaryArchive) { throw 'Die temporäre Archivdatei existiert bereits.' }
    $archiveStarted = $true
    [IO.Compression.ZipFile]::CreateFromDirectory($stageDirectory, $temporaryArchive, [IO.Compression.CompressionLevel]::Optimal, $false)
    if (Test-Path -LiteralPath $archiveFile) {
      $previous = [IO.Path]::GetFullPath((Join-Path $distributionDirectory ($OutputName + '.previous-' + [guid]::NewGuid().ToString('N') + '.zip')))
      Move-PackageFile $archiveFile $previous
      Write-Output ('Bisheriges ZIP-Paket erhalten: ' + $previous)
    }
    Move-PackageFile $temporaryArchive $archiveFile
    $published = $true
    Write-Output ('Portables ZIP-Paket erstellt: ' + $archiveFile)
  } else {
    if (Test-Path -LiteralPath $packageDirectory) {
      $previous = [IO.Path]::GetFullPath((Join-Path $distributionDirectory ($OutputName + '.previous-' + [guid]::NewGuid().ToString('N'))))
      Assert-PackageChild $packageDirectory
      Assert-PackageChild $previous
      Move-PackageDirectory $packageDirectory $previous
      Write-Output ('Bisheriges Paket erhalten: ' + $previous)
    }
    Assert-PackageChild $stageDirectory
    Assert-PackageChild $packageDirectory
    Move-PackageDirectory $stageDirectory $packageDirectory
    $published = $true
    Write-Output ('Portables Paket erstellt: ' + $packageDirectory)
  }
} finally {
  if ($archiveStarted -and (Test-Path -LiteralPath $temporaryArchive)) {
    Assert-PackageChild $temporaryArchive
    $archiveInfo = Get-Item -LiteralPath $temporaryArchive -Force
    if ((Split-Path -Leaf $temporaryArchive) -notmatch '^\.Event-Q-archive-[a-f0-9]{32}\.zip$' -or
        $archiveInfo.PSIsContainer -or ($archiveInfo.Attributes -band [IO.FileAttributes]::ReparsePoint)) { throw 'Ungültige temporäre Archivdatei.' }
    Remove-Item -LiteralPath $temporaryArchive -Force
  }
  # Only this invocation's freshly generated staging directory can be removed.
  if (($Archive -or -not $published) -and (Test-Path -LiteralPath $stageDirectory)) {
    Assert-PackageChild $stageDirectory
    if ((Split-Path -Leaf $stageDirectory) -notmatch '^\.Event-Q-stage-[a-f0-9]{32}$') { throw 'Ungültiges temporäres Paketziel.' }
    Remove-Item -LiteralPath $stageDirectory -Recurse -Force
  }
}
