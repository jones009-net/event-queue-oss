param([string]$Flutter = 'flutter.bat')
$ErrorActionPreference = 'Stop'
$eventProjectRoot = Split-Path -Parent $PSScriptRoot
if (-not (Get-Command $Flutter -ErrorAction SilentlyContinue)) {
  if (Test-Path -LiteralPath 'C:\tools\flutter\bin\flutter.bat') { $Flutter = 'C:\tools\flutter\bin\flutter.bat' }
  else { throw 'Flutter fehlt. Siehe docs/windows-demo.md.' }
}
if (Get-NetTCPConnection -LocalPort 18787 -State Listen -ErrorAction SilentlyContinue) {
  throw 'Testport 18787 ist belegt. Der Test verändert keine bestehende Sitzung.'
}
$eventOriginalPort = $env:PORT
$eventOriginalMode = $env:PROVIDER_MODE
$eventOriginalTestSession = $env:EVENT_Q_TEST_SESSION
$eventApi = $null
Push-Location $eventProjectRoot
try {
  $env:PORT = '18787'
  $env:PROVIDER_MODE = 'demo'
  $env:EVENT_Q_TEST_SESSION = '1'
  try {
    $eventApi = Start-Process -FilePath (Get-Command node.exe).Source -ArgumentList 'services/api/src/server.js' -WorkingDirectory $eventProjectRoot -WindowStyle Hidden -PassThru
  } finally {
    $env:PORT = $eventOriginalPort
    $env:PROVIDER_MODE = $eventOriginalMode
    $env:EVENT_Q_TEST_SESSION = $eventOriginalTestSession
  }
  $eventReady = $false
  for ($eventAttempt = 0; $eventAttempt -lt 40; $eventAttempt++) {
    if ($eventApi.HasExited) { throw 'Test-API konnte nicht gestartet werden.' }
    try {
      $eventHealth = Invoke-RestMethod -Uri 'http://127.0.0.1:18787/health' -TimeoutSec 1
      if ($eventHealth.status -eq 'ok' -and $eventHealth.mode -eq 'demo') { $eventReady = $true; break }
    } catch { Start-Sleep -Milliseconds 100 }
  }
  if (-not $eventReady) { throw 'Die Test-API ist nicht bereit.' }
  Set-Location (Join-Path $eventProjectRoot 'apps\client')
  & $Flutter test integration_test/windows_demo_test.dart -d windows --dart-define=API_BASE_URL=http://127.0.0.1:18787
  if ($LASTEXITCODE -ne 0) { throw 'Windows-Integrationstest fehlgeschlagen.' }
} finally {
  if ($eventApi -and -not $eventApi.HasExited) { Stop-Process -Id $eventApi.Id }
  Pop-Location
}
