[CmdletBinding()]
param()
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

# Internal Node IPC only: capture stdout, never display or log its JSON payload.
# No arguments select paths, and loading certificates uses ephemeral keys only.
$repoDirectory = [IO.Path]::GetFullPath((Split-Path -Parent $PSScriptRoot))
$localDirectory = Join-Path $repoDirectory '.local'
$lanDirectory = Join-Path $localDirectory 'lan'
$root = $null
$leaf = $null
$secret = $null
$chain = $null
try {
  # Node may inherit a PowerShell 7 PSModulePath. Load this host's built-in DPAPI
  # commands explicitly so a Windows PowerShell 5.1 child uses its own module.
  Import-Module -Name (Join-Path $PSHOME 'Modules\Microsoft.PowerShell.Security\Microsoft.PowerShell.Security.psd1') -ErrorAction Stop
  foreach ($directory in @($repoDirectory, $localDirectory, $lanDirectory)) {
    $item = Get-Item -LiteralPath $directory -Force
    if (-not $item.PSIsContainer -or ($item.Attributes -band [IO.FileAttributes]::ReparsePoint)) { throw 'Invalid TLS directory.' }
  }
  foreach ($name in @('tls.json', 'root.cer', 'server.pfx', 'server.passphrase.dpapi')) {
    $item = Get-Item -LiteralPath (Join-Path $lanDirectory $name) -Force
    if ($item.PSIsContainer -or ($item.Attributes -band [IO.FileAttributes]::ReparsePoint) -or $item.Length -gt 65536) { throw 'Invalid TLS file.' }
  }
  $config = [IO.File]::ReadAllText((Join-Path $lanDirectory 'tls.json')) | ConvertFrom-Json
  if ($config.version -ne 1 -or $config.pfxFile -cne 'server.pfx' -or $config.rootCertificateFile -cne 'root.cer' -or
      $config.passphraseFile -cne 'server.passphrase.dpapi' -or $config.rootSubject -cnotmatch '^CN=Event-Q Local CA [a-f0-9]{32}$' -or
      $config.rootThumbprint -cnotmatch '^[A-F0-9]{40}$' -or $config.leafThumbprint -cnotmatch '^[A-F0-9]{40}$' -or
      $config.rootSha256 -cnotmatch '^[A-F0-9]{64}$') { throw 'Invalid TLS metadata.' }
  $ip = $null
  if (-not [Net.IPAddress]::TryParse($config.address, [ref]$ip) -or $ip.AddressFamily -ne [Net.Sockets.AddressFamily]::InterNetwork -or
      $ip.ToString() -cne $config.address) { throw 'Invalid TLS address.' }
  $octets = $ip.GetAddressBytes()
  if (-not ($octets[0] -eq 10 -or ($octets[0] -eq 172 -and $octets[1] -ge 16 -and $octets[1] -le 31) -or
      ($octets[0] -eq 192 -and $octets[1] -eq 168))) { throw 'Invalid TLS private address.' }

  $root = [Security.Cryptography.X509Certificates.X509Certificate2]::new((Join-Path $lanDirectory 'root.cer'))
  $hasher = [Security.Cryptography.SHA256]::Create()
  try { $fingerprint = [BitConverter]::ToString($hasher.ComputeHash($root.RawData)).Replace('-', '') }
  finally { $hasher.Dispose() }
  if ($fingerprint -cne $config.rootSha256 -or $root.Thumbprint -cne $config.rootThumbprint -or
      $root.Subject -cne $config.rootSubject -or $root.Issuer -cne $root.Subject -or $root.NotBefore -gt (Get-Date) -or
      $root.NotAfter -le (Get-Date) -or $root.SignatureAlgorithm.Value -ne '1.2.840.113549.1.1.11') { throw 'Invalid TLS authority.' }
  $basic = $root.Extensions | Where-Object { $_.Oid.Value -eq '2.5.29.19' } | Select-Object -First 1
  $usage = $root.Extensions | Where-Object { $_.Oid.Value -eq '2.5.29.15' } | Select-Object -First 1
  if (-not $basic -or -not $usage) { throw 'Invalid TLS authority constraints.' }
  $constraints = [Security.Cryptography.X509Certificates.X509BasicConstraintsExtension]::new($basic, $basic.Critical)
  $rootUsage = [Security.Cryptography.X509Certificates.X509KeyUsageExtension]::new($usage, $usage.Critical)
  $caUsage = [Security.Cryptography.X509Certificates.X509KeyUsageFlags]::KeyCertSign -bor [Security.Cryptography.X509Certificates.X509KeyUsageFlags]::CrlSign
  if (-not $basic.Critical -or -not $constraints.CertificateAuthority -or -not $constraints.HasPathLengthConstraint -or
      $constraints.PathLengthConstraint -ne 0 -or $rootUsage.KeyUsages -ne $caUsage) { throw 'Invalid TLS authority constraints.' }

  $secret = ConvertTo-SecureString ([IO.File]::ReadAllText((Join-Path $lanDirectory 'server.passphrase.dpapi')).Trim())
  $leaf = [Security.Cryptography.X509Certificates.X509Certificate2]::new((Join-Path $lanDirectory 'server.pfx'), $secret, [Security.Cryptography.X509Certificates.X509KeyStorageFlags]::EphemeralKeySet)
  # ConvertFrom-Json may already materialize ISO dates as DateTime. Parsing that
  # object as text loses its UTC Kind through a culture-specific string coercion.
  $metadataExpiry = if ($config.expiresAt -is [DateTime]) { $config.expiresAt.ToUniversalTime() }
    elseif ($config.expiresAt -is [DateTimeOffset]) { $config.expiresAt.UtcDateTime }
    else { [DateTimeOffset]::Parse([string]$config.expiresAt, [Globalization.CultureInfo]::InvariantCulture).UtcDateTime }
  if (-not $leaf.HasPrivateKey -or $leaf.Thumbprint -cne $config.leafThumbprint -or $leaf.Subject -cne 'CN=Event-Q LAN Server' -or
      $leaf.Issuer -cne $root.Subject -or $leaf.NotBefore -gt (Get-Date) -or $leaf.NotAfter -le (Get-Date) -or
      $leaf.NotAfter -gt $root.NotAfter -or ($leaf.NotAfter - $leaf.NotBefore).TotalDays -gt 365 -or
      $leaf.NotAfter.ToUniversalTime() -ne $metadataExpiry -or
      $leaf.SignatureAlgorithm.Value -ne '1.2.840.113549.1.1.11') { throw 'Invalid TLS server certificate.' }
  $san = $leaf.Extensions | Where-Object { $_.Oid.Value -eq '2.5.29.17' } | Select-Object -First 1
  $eku = $leaf.Extensions | Where-Object { $_.Oid.Value -eq '2.5.29.37' } | Select-Object -First 1
  $basic = $leaf.Extensions | Where-Object { $_.Oid.Value -eq '2.5.29.19' } | Select-Object -First 1
  if (-not $san -or -not $eku -or -not $basic -or
      [Convert]::ToBase64String($san.RawData) -cne [Convert]::ToBase64String([byte[]](@(0x30, 0x06, 0x87, 0x04) + $octets))) { throw 'Invalid TLS server IP identity.' }
  $purposes = [Security.Cryptography.X509Certificates.X509EnhancedKeyUsageExtension]::new($eku, $eku.Critical)
  $constraints = [Security.Cryptography.X509Certificates.X509BasicConstraintsExtension]::new($basic, $basic.Critical)
  if ($constraints.CertificateAuthority -or $purposes.EnhancedKeyUsages.Count -ne 1 -or
      $purposes.EnhancedKeyUsages[0].Value -ne '1.3.6.1.5.5.7.3.1') { throw 'Invalid TLS server purpose.' }
  $chain = [Security.Cryptography.X509Certificates.X509Chain]::new()
  $chain.ChainPolicy.RevocationMode = [Security.Cryptography.X509Certificates.X509RevocationMode]::NoCheck
  $chain.ChainPolicy.VerificationFlags = [Security.Cryptography.X509Certificates.X509VerificationFlags]::AllowUnknownCertificateAuthority
  $chain.ChainPolicy.ExtraStore.Add($root) | Out-Null
  if (-not $chain.Build($leaf) -or $chain.ChainElements.Count -ne 2 -or $chain.ChainElements[1].Certificate.Thumbprint -cne $root.Thumbprint) { throw 'Invalid TLS signature chain.' }

  $payload = @{ passphrase = [Net.NetworkCredential]::new('', $secret).Password } | ConvertTo-Json -Compress
  [Console]::Out.Write($payload)
} catch { throw 'Event-Q LAN TLS validation failed. Repair the local TLS setup before starting LAN access.' }
finally {
  if ($chain) { $chain.Dispose() }
  if ($leaf) { $leaf.Dispose() }
  if ($root) { $root.Dispose() }
  if ($secret) { $secret.Dispose() }
}
