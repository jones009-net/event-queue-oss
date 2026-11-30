param([string]$Flutter = 'flutter.bat')
$ErrorActionPreference = 'Stop'
$eventProjectRoot = Split-Path -Parent $PSScriptRoot
if (-not (Get-Command $Flutter -ErrorAction SilentlyContinue)) {
  if (Test-Path -LiteralPath 'C:\tools\flutter\bin\flutter.bat') { $Flutter = 'C:\tools\flutter\bin\flutter.bat' }
  else { throw 'Flutter fehlt. Siehe docs/windows-demo.md.' }
}
Push-Location (Join-Path $eventProjectRoot 'apps\client')
try {
  & $Flutter pub get
  if ($LASTEXITCODE -ne 0) { throw 'Flutter pub get fehlgeschlagen.' }
  & $Flutter build windows --release
  if ($LASTEXITCODE -ne 0) { throw 'Windows-Build fehlgeschlagen.' }
} finally { Pop-Location }
