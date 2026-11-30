[CmdletBinding(SupportsShouldProcess = $true, ConfirmImpact = 'Low')]
param([Parameter(Mandatory = $true)][string]$Address)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

# Windows PKI reference: SAN IPAddress syntax and a non-exportable CNG CA key.
# https://learn.microsoft.com/powershell/module/pki/new-selfsignedcertificate
# PFX export explicitly overrides the legacy default encryption algorithm.
# https://learn.microsoft.com/powershell/module/pki/export-pfxcertificate
# ConvertFrom-SecureString without -Key uses this Windows user's DPAPI protection.
# https://learn.microsoft.com/powershell/module/microsoft.powershell.security/convertfrom-securestring

$ip = $null
if (-not [Net.IPAddress]::TryParse($Address, [ref]$ip) -or
    $ip.AddressFamily -ne [Net.Sockets.AddressFamily]::InterNetwork -or
    $ip.ToString() -cne $Address) { throw 'Address must be a canonical private IPv4 address.' }
$octets = $ip.GetAddressBytes()
if (-not ($octets[0] -eq 10 -or ($octets[0] -eq 172 -and $octets[1] -ge 16 -and $octets[1] -le 31) -or
    ($octets[0] -eq 192 -and $octets[1] -eq 168))) { throw 'Address must belong to an RFC1918 private IPv4 range.' }

$repoDirectory = [IO.Path]::GetFullPath((Split-Path -Parent $PSScriptRoot))
$localDirectory = Join-Path $repoDirectory '.local'
$lanDirectory = Join-Path $localDirectory 'lan'
$configFile = Join-Path $lanDirectory 'tls.json'
$pfxFile = Join-Path $lanDirectory 'server.pfx'
$passphraseFile = Join-Path $lanDirectory 'server.passphrase.dpapi'
$rootFile = Join-Path $lanDirectory 'root.cer'
$pemFile = Join-Path $lanDirectory 'root.pem'

function Assert-OrdinaryPath([string]$Path, [bool]$Directory) {
  if (Test-Path -LiteralPath $Path) {
    $item = Get-Item -LiteralPath $Path -Force
    if (($item.Attributes -band [IO.FileAttributes]::ReparsePoint) -or $item.PSIsContainer -ne $Directory) {
      throw 'TLS storage must use ordinary files and directories, without links or junctions.'
    }
  }
}
foreach ($directory in @($repoDirectory, $localDirectory, $lanDirectory)) { Assert-OrdinaryPath $directory $true }
foreach ($file in @($configFile, $pfxFile, $passphraseFile, $rootFile, $pemFile)) { Assert-OrdinaryPath $file $false }
if (-not $PSCmdlet.ShouldProcess($lanDirectory, ('Prepare local TLS for ' + $Address))) { return }
Import-Module -Name (Join-Path $PSHOME 'Modules\Microsoft.PowerShell.Security\Microsoft.PowerShell.Security.psd1') -ErrorAction Stop

foreach ($command in @('New-SelfSignedCertificate', 'Export-PfxCertificate')) {
  if (-not (Get-Command $command -ErrorAction SilentlyContinue)) { throw ('Required Windows PKI command is unavailable: ' + $command) }
}

function Get-CertificateHash($Certificate) {
  $hash = [Security.Cryptography.SHA256]::Create()
  try { return [BitConverter]::ToString($hash.ComputeHash($Certificate.RawData)).Replace('-', '') }
  finally { $hash.Dispose() }
}

function Get-Extension($Certificate, [string]$Oid) {
  return $Certificate.Extensions | Where-Object { $_.Oid.Value -eq $Oid } | Select-Object -First 1
}

function Assert-OwnRoot($Certificate, [string]$Subject) {
  if (-not $Certificate -or -not $Certificate.HasPrivateKey -or $Subject -cnotmatch '^CN=Event-Q Local CA [a-f0-9]{32}$' -or
      $Certificate.Subject -cne $Subject -or $Certificate.Issuer -cne $Subject -or
      $Certificate.NotBefore -gt (Get-Date) -or $Certificate.NotAfter -lt (Get-Date).AddDays(31) -or
      $Certificate.SignatureAlgorithm.Value -ne '1.2.840.113549.1.1.11') { throw 'The configured Event-Q certificate authority cannot be safely reused.' }
  $basic = Get-Extension $Certificate '2.5.29.19'
  $usage = Get-Extension $Certificate '2.5.29.15'
  if (-not $basic -or -not $usage) { throw 'The Event-Q certificate authority is missing CA constraints.' }
  $constraints = [Security.Cryptography.X509Certificates.X509BasicConstraintsExtension]::new($basic, $basic.Critical)
  $keyUsage = [Security.Cryptography.X509Certificates.X509KeyUsageExtension]::new($usage, $usage.Critical)
  $signingUsage = [Security.Cryptography.X509Certificates.X509KeyUsageFlags]::KeyCertSign -bor [Security.Cryptography.X509Certificates.X509KeyUsageFlags]::CrlSign
  if (-not $basic.Critical -or -not $constraints.CertificateAuthority -or -not $constraints.HasPathLengthConstraint -or
      $constraints.PathLengthConstraint -ne 0 -or $keyUsage.KeyUsages -ne $signingUsage) { throw 'The Event-Q certificate authority has unexpected CA constraints.' }
  $key = [Security.Cryptography.X509Certificates.RSACertificateExtensions]::GetRSAPrivateKey($Certificate)
  try {
    if ($key -isnot [Security.Cryptography.RSACng] -or $key.KeySize -ne 3072 -or $key.Key.IsMachineKey -or
        $key.Key.Provider.Provider -ne 'Microsoft Software Key Storage Provider' -or
        $key.Key.ExportPolicy -ne [Security.Cryptography.CngExportPolicies]::None) { throw 'The Event-Q CA key must be a non-exportable, current-user RSA-3072 CNG key.' }
  } finally { if ($key) { $key.Dispose() } }
}

function Test-ExistingLeaf($Configuration, $Root) {
  $loaded = $null
  $secret = $null
  $chain = $null
  try {
    if ($Configuration.address -cne $Address -or $Configuration.leafThumbprint -cnotmatch '^[A-F0-9]{40}$' -or
        -not (Test-Path -LiteralPath $pfxFile -PathType Leaf) -or -not (Test-Path -LiteralPath $passphraseFile -PathType Leaf)) { return $false }
    $secret = ConvertTo-SecureString ([IO.File]::ReadAllText($passphraseFile).Trim())
    $loaded = [Security.Cryptography.X509Certificates.X509Certificate2]::new($pfxFile, $secret, [Security.Cryptography.X509Certificates.X509KeyStorageFlags]::EphemeralKeySet)
    if (-not $loaded.HasPrivateKey -or $loaded.Thumbprint -cne $Configuration.leafThumbprint -or
        $loaded.Subject -cne 'CN=Event-Q LAN Server' -or $loaded.Issuer -cne $Root.Subject -or
        $loaded.NotAfter -lt (Get-Date).AddDays(30) -or $loaded.NotBefore -gt (Get-Date)) { return $false }
    $san = Get-Extension $loaded '2.5.29.17'
    $eku = Get-Extension $loaded '2.5.29.37'
    $expectedSan = [byte[]](@(0x30, 0x06, 0x87, 0x04) + $octets)
    if (-not $san -or -not $eku -or [Convert]::ToBase64String($san.RawData) -cne [Convert]::ToBase64String($expectedSan)) { return $false }
    $purposes = [Security.Cryptography.X509Certificates.X509EnhancedKeyUsageExtension]::new($eku, $eku.Critical)
    if ($purposes.EnhancedKeyUsages.Count -ne 1 -or $purposes.EnhancedKeyUsages[0].Value -ne '1.3.6.1.5.5.7.3.1') { return $false }
    $chain = [Security.Cryptography.X509Certificates.X509Chain]::new()
    $chain.ChainPolicy.RevocationMode = [Security.Cryptography.X509Certificates.X509RevocationMode]::NoCheck
    $chain.ChainPolicy.VerificationFlags = [Security.Cryptography.X509Certificates.X509VerificationFlags]::AllowUnknownCertificateAuthority
    $chain.ChainPolicy.ExtraStore.Add($Root) | Out-Null
    return ($chain.Build($loaded) -and $chain.ChainElements.Count -eq 2 -and $chain.ChainElements[1].Certificate.Thumbprint -ceq $Root.Thumbprint)
  } catch { return $false }
  finally {
    if ($chain) { $chain.Dispose() }
    if ($loaded) { $loaded.Dispose() }
    if ($secret) { $secret.Dispose() }
  }
}

function Publish-File([string]$Name) {
  $source = Join-Path $stageDirectory $Name
  $destination = Join-Path $lanDirectory $Name
  Assert-OrdinaryPath $destination $false
  if (Test-Path -LiteralPath $destination) { [IO.File]::Replace($source, $destination, $null) }
  else { [IO.File]::Move($source, $destination) }
}

$root = $null
$leaf = $null
$password = $null
$stageDirectory = $null
$lock = $null
$lockHeld = $false
try {
  # A repository-specific mutex serializes provisioning; no certificate-store search.
  $pathHash = [Security.Cryptography.SHA256]::Create()
  try { $lockId = [BitConverter]::ToString($pathHash.ComputeHash([Text.Encoding]::UTF8.GetBytes($repoDirectory.ToUpperInvariant()))).Replace('-', '').Substring(0, 24) }
  finally { $pathHash.Dispose() }
  $lock = [Threading.Mutex]::new($false, ('Local\Event-Q.LanTls.' + $lockId))
  try { $lockHeld = $lock.WaitOne(0) } catch [Threading.AbandonedMutexException] { $lockHeld = $true }
  if (-not $lockHeld) { throw 'Event-Q TLS setup is already running for this repository.' }

  # Verify writable local staging before creating any certificate-store keys.
  New-Item -ItemType Directory -Path $lanDirectory -Force | Out-Null
  Assert-OrdinaryPath $localDirectory $true
  Assert-OrdinaryPath $lanDirectory $true
  $stageDirectory = Join-Path $lanDirectory ('.stage-' + [guid]::NewGuid().ToString('N'))
  New-Item -ItemType Directory -Path $stageDirectory | Out-Null

  $configuration = $null
  if (Test-Path -LiteralPath $configFile -PathType Leaf) {
    if ((Get-Item -LiteralPath $configFile).Length -gt 16384) { throw 'The local TLS configuration is invalid.' }
    $configuration = [IO.File]::ReadAllText($configFile) | ConvertFrom-Json
    if ($configuration.version -ne 1 -or $configuration.rootThumbprint -cnotmatch '^[A-F0-9]{40}$' -or
        $configuration.pfxFile -cne 'server.pfx' -or $configuration.rootCertificateFile -cne 'root.cer' -or
        $configuration.passphraseFile -cne 'server.passphrase.dpapi') { throw 'The local TLS configuration is invalid.' }
    # Only the exact authority named by our configuration is opened in CurrentUser\My.
    $root = Get-Item -LiteralPath ('Cert:\CurrentUser\My\' + $configuration.rootThumbprint) -ErrorAction Stop
    Assert-OwnRoot $root $configuration.rootSubject
    if ((Get-CertificateHash $root) -cne $configuration.rootSha256) { throw 'The configured Event-Q authority fingerprint does not match.' }
    if ((Test-Path -LiteralPath $rootFile -PathType Leaf) -and (Test-Path -LiteralPath $pemFile -PathType Leaf) -and (Test-ExistingLeaf $configuration $root)) {
      $publicRoot = [Security.Cryptography.X509Certificates.X509Certificate2]::new($rootFile)
      try { if ((Get-CertificateHash $publicRoot) -cne $configuration.rootSha256) { throw 'The public Event-Q authority does not match its configuration.' } }
      finally { $publicRoot.Dispose() }
      Write-Output ('Event-Q LAN TLS is ready: ' + $configFile)
      return
    }
  } else {
    foreach ($file in @($pfxFile, $passphraseFile, $rootFile, $pemFile)) {
      if (Test-Path -LiteralPath $file) { throw 'Existing TLS files have no authority configuration. Preserve them and resolve the incomplete setup before retrying.' }
    }
    $rootSubject = 'CN=Event-Q Local CA ' + [guid]::NewGuid().ToString('N')
    $rootNotBefore = (Get-Date).AddMinutes(-5)
    $rootParameters = @{
      Type = 'Custom'; Subject = $rootSubject; FriendlyName = 'Event-Q Local CA'
      CertStoreLocation = 'Cert:\CurrentUser\My'; Provider = 'Microsoft Software Key Storage Provider'
      KeyAlgorithm = 'RSA'; KeyLength = 3072; HashAlgorithm = 'SHA256'
      KeyExportPolicy = 'NonExportable'; KeyUsage = @('CertSign', 'CRLSign'); KeyUsageProperty = 'Sign'
      TextExtension = @('2.5.29.19={critical}{text}ca=1&pathlength=0')
      NotBefore = $rootNotBefore; NotAfter = $rootNotBefore.AddYears(3)
    }
    $root = New-SelfSignedCertificate @rootParameters
    Assert-OwnRoot $root $rootSubject
  }

  $notBefore = (Get-Date).AddMinutes(-5)
  $notAfter = $notBefore.AddDays(365)
  if ($root.NotAfter.AddMinutes(-5) -lt $notAfter) { $notAfter = $root.NotAfter.AddMinutes(-5) }
  $leafParameters = @{
    Type = 'Custom'; Subject = 'CN=Event-Q LAN Server'; FriendlyName = ('Event-Q LAN ' + $Address); Signer = $root
    CertStoreLocation = 'Cert:\CurrentUser\My'; Provider = 'Microsoft Software Key Storage Provider'
    KeyAlgorithm = 'RSA'; KeyLength = 3072; HashAlgorithm = 'SHA256'
    KeyExportPolicy = 'Exportable'; KeyUsage = @('DigitalSignature', 'KeyEncipherment')
    TextExtension = @('2.5.29.19={critical}{text}ca=0', '2.5.29.37={text}1.3.6.1.5.5.7.3.1', ('2.5.29.17={text}IPAddress=' + $Address))
    NotBefore = $notBefore; NotAfter = $notAfter
  }
  $leaf = New-SelfSignedCertificate @leafParameters
  $random = [Security.Cryptography.RandomNumberGenerator]::Create()
  $bytes = [byte[]]::new(48)
  try {
    $random.GetBytes($bytes)
    $password = ConvertTo-SecureString ([Convert]::ToBase64String($bytes)) -AsPlainText -Force
  } finally { [Array]::Clear($bytes, 0, $bytes.Length); $random.Dispose() }
  # The leaf alone is exported; the CA private key stays non-exportable in My.
  Export-PfxCertificate -Cert $leaf -FilePath (Join-Path $stageDirectory 'server.pfx') -Password $password -CryptoAlgorithmOption AES256_SHA256 -ChainOption EndEntityCertOnly -NoProperties | Out-Null
  $utf8 = [Text.UTF8Encoding]::new($false)
  [IO.File]::WriteAllText((Join-Path $stageDirectory 'server.passphrase.dpapi'), (ConvertFrom-SecureString $password), $utf8)
  [IO.File]::WriteAllBytes((Join-Path $stageDirectory 'root.cer'), $root.RawData)
  $pemBody = ([regex]::Matches([Convert]::ToBase64String($root.RawData), '.{1,64}').Value -join "`n")
  [IO.File]::WriteAllText((Join-Path $stageDirectory 'root.pem'), ("-----BEGIN CERTIFICATE-----`n" + $pemBody + "`n-----END CERTIFICATE-----`n"), [Text.Encoding]::ASCII)
  $configuration = [ordered]@{
    version = 1
    address = $Address
    rootSubject = $root.Subject
    rootThumbprint = $root.Thumbprint
    leafThumbprint = $leaf.Thumbprint
    rootSha256 = Get-CertificateHash $root
    expiresAt = $leaf.NotAfter.ToUniversalTime().ToString('o')
    pfxFile = 'server.pfx'
    rootCertificateFile = 'root.cer'
    passphraseFile = 'server.passphrase.dpapi'
  }
  [IO.File]::WriteAllText((Join-Path $stageDirectory 'tls.json'), ($configuration | ConvertTo-Json), $utf8)
  foreach ($name in @('root.cer', 'root.pem', 'server.pfx', 'server.passphrase.dpapi', 'tls.json')) { Publish-File $name }
  Write-Output ('Event-Q LAN TLS is ready: ' + $configFile)
} finally {
  if ($password) { $password.Dispose() }
  if ($leaf) { $leaf.Dispose() }
  if ($root) { $root.Dispose() }
  if ($stageDirectory -and (Test-Path -LiteralPath $stageDirectory)) {
    $stageAbsolute = [IO.Path]::GetFullPath($stageDirectory)
    if ((Split-Path -Parent $stageAbsolute) -cne $lanDirectory -or (Split-Path -Leaf $stageAbsolute) -notmatch '^\.stage-[a-f0-9]{32}$') { throw 'Unexpected TLS staging path.' }
    Assert-OrdinaryPath $stageAbsolute $true
    foreach ($name in @('root.cer', 'root.pem', 'server.pfx', 'server.passphrase.dpapi', 'tls.json')) {
      $temporaryFile = Join-Path $stageAbsolute $name
      Assert-OrdinaryPath $temporaryFile $false
      if (Test-Path -LiteralPath $temporaryFile -PathType Leaf) { Remove-Item -LiteralPath $temporaryFile -Force }
    }
    Remove-Item -LiteralPath $stageAbsolute -Force
  }
  if ($lockHeld -and $lock) { $lock.ReleaseMutex() }
  if ($lock) { $lock.Dispose() }
}
