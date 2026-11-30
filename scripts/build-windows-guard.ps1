param([switch]$Test)
$ErrorActionPreference = 'Stop'
$repoDirectory = Split-Path -Parent $PSScriptRoot
$sourceDirectory = Join-Path $repoDirectory 'integrations\windows-guard'
$outputDirectory = Join-Path $sourceDirectory 'build'
$compiler = Join-Path $env:WINDIR 'Microsoft.NET\Framework64\v4.0.30319\csc.exe'
if (-not (Test-Path -LiteralPath $compiler)) { throw 'Der lokale .NET-Framework-C#-Compiler fehlt.' }
New-Item -ItemType Directory -Path $outputDirectory -Force | Out-Null
$target = Join-Path $outputDirectory 'EventQ.WindowGuard.exe'
$sources = @((Join-Path $sourceDirectory 'GuardCore.cs'), (Join-Path $sourceDirectory 'Program.cs'), (Join-Path $sourceDirectory 'GuardSelfTest.cs'))
& $compiler /nologo /target:exe /platform:x64 /optimize+ /warn:4 "/out:$target" /reference:System.dll /reference:System.Core.dll /reference:System.Windows.Forms.dll /reference:System.Drawing.dll /reference:System.Web.Extensions.dll /reference:System.Security.dll $sources
if ($LASTEXITCODE -ne 0) { throw 'Windows-Guard konnte nicht kompiliert werden.' }
if ($Test) {
  & $target --self-test
  if ($LASTEXITCODE -ne 0) { throw 'Isolierte Windows-Guard-Modelltests fehlgeschlagen.' }
}
Write-Output $target
