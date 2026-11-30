[CmdletBinding(SupportsShouldProcess = $true, ConfirmImpact = 'Medium')]
param(
  [ValidateSet('Status', 'Apply', 'Remove')][string]$Mode = 'Status',
  [string]$Address,
  [string]$Subnet,
  [string]$NodePath
)
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

# One repository-owned rule only. No network category, router or other rule changes.
# https://learn.microsoft.com/powershell/module/netsecurity/new-netfirewallrule
# https://learn.microsoft.com/powershell/module/netadapter/get-netadapter
# https://learn.microsoft.com/powershell/module/netconnection/get-netconnectionprofile
$repoDirectory = [IO.Path]::GetFullPath((Split-Path -Parent $PSScriptRoot))
$hasher = [Security.Cryptography.SHA256]::Create()
try { $repositoryId = [BitConverter]::ToString($hasher.ComputeHash([Text.Encoding]::UTF8.GetBytes($repoDirectory.ToUpperInvariant()))).Replace('-', '').Substring(0, 24) }
finally { $hasher.Dispose() }
$ruleName = 'Event-Q-LAN-8788-' + $repositoryId
$ruleGroup = 'Event-Q Local LAN'
$ruleDescription = 'Managed by Event-Q at ' + $repoDirectory + '; TCP 8788; private physical interface only.'

function Read-OwnRule {
  try { $rules = @(Get-NetFirewallRule -PolicyStore PersistentStore -Name $ruleName -ErrorAction Stop) }
  catch {
    if ($_.CategoryInfo.Category -eq [Management.Automation.ErrorCategory]::ObjectNotFound -and
        $_.FullyQualifiedErrorId -match '^CmdletizationQuery_NotFound_(?:Name|InstanceID),Get-NetFirewallRule$') { return $null }
    throw
  }
  if ($rules.Count -ne 1 -or $rules[0].Name -cne $ruleName -or $rules[0].Group -cne $ruleGroup -or
      $rules[0].Description -cne $ruleDescription) { throw 'The expected firewall rule name is occupied by an unrecognized rule. It will not be changed.' }
  return $rules[0]
}

function Write-RuleStatus {
  $rule = Read-OwnRule
  if (-not $rule) { @{ ruleName = $ruleName; present = $false } | ConvertTo-Json -Compress; return }
  $addressFilter = $rule | Get-NetFirewallAddressFilter
  $portFilter = $rule | Get-NetFirewallPortFilter
  $applicationFilter = $rule | Get-NetFirewallApplicationFilter
  $interfaceFilter = $rule | Get-NetFirewallInterfaceFilter
  [ordered]@{
    ruleName = $ruleName; present = $true; enabled = [string]$rule.Enabled
    profile = [string]$rule.Profile; direction = [string]$rule.Direction; action = [string]$rule.Action
    edgeTraversal = [string]$rule.EdgeTraversalPolicy
    localAddress = @($addressFilter.LocalAddress); remoteAddress = @($addressFilter.RemoteAddress)
    protocol = [string]$portFilter.Protocol; localPort = @($portFilter.LocalPort)
    program = $applicationFilter.Program; interfaceAlias = @($interfaceFilter.InterfaceAlias)
  } | ConvertTo-Json -Compress
}

if ($Mode -eq 'Status') { Write-RuleStatus; return }
if ($Mode -eq 'Remove') {
  $existing = Read-OwnRule
  if ($existing -and $PSCmdlet.ShouldProcess($ruleName, 'Remove only the Event-Q LAN rule')) {
    Remove-NetFirewallRule -PolicyStore PersistentStore -Name $ruleName -Confirm:$false
  }
  Write-RuleStatus
  return
}

function Get-PrivateIPv4([string]$Value) {
  $parsed = $null
  if (-not [Net.IPAddress]::TryParse($Value, [ref]$parsed) -or $parsed.AddressFamily -ne [Net.Sockets.AddressFamily]::InterNetwork -or
      $parsed.ToString() -cne $Value) { throw 'A canonical RFC1918 IPv4 address is required.' }
  $bytes = $parsed.GetAddressBytes()
  if (-not ($bytes[0] -eq 10 -or ($bytes[0] -eq 172 -and $bytes[1] -ge 16 -and $bytes[1] -le 31) -or
      ($bytes[0] -eq 192 -and $bytes[1] -eq 168))) { throw 'Only RFC1918 IPv4 addresses are allowed.' }
  return $parsed
}

function Get-NetworkAddress([Net.IPAddress]$Ip, [int]$Prefix) {
  $bytes = $Ip.GetAddressBytes()
  for ($index = 0; $index -lt 4; $index++) {
    $bits = [Math]::Max(0, [Math]::Min(8, $Prefix - 8 * $index))
    $mask = if ($bits -eq 0) { 0 } else { 256 - (1 -shl (8 - $bits)) }
    $bytes[$index] = $bytes[$index] -band $mask
  }
  return [Net.IPAddress]::new($bytes).ToString()
}

$ip = Get-PrivateIPv4 $Address
$requestedPrefix = $null
if ($Subnet) {
  $cidrMatch = [regex]::Match($Subnet, '^([0-9.]+)/([0-9]{1,2})$')
  if (-not $cidrMatch.Success) { throw 'Subnet must be a canonical IPv4 network/prefix CIDR.' }
  $networkIp = Get-PrivateIPv4 $cidrMatch.Groups[1].Value
  $requestedPrefix = [int]$cidrMatch.Groups[2].Value
  $minimumPrefix = if ($networkIp.GetAddressBytes()[0] -eq 10) { 8 } elseif ($networkIp.GetAddressBytes()[0] -eq 172) { 12 } else { 16 }
  if ($requestedPrefix -lt $minimumPrefix -or $requestedPrefix -gt 32 -or
      $Subnet -cne ((Get-NetworkAddress $networkIp $requestedPrefix) + '/' + $requestedPrefix)) { throw 'Subnet must be a canonical network wholly inside an RFC1918 range.' }
}
$addresses = @(Get-NetIPAddress -AddressFamily IPv4 -IPAddress $Address -AddressState Preferred -ErrorAction Stop)
if ($addresses.Count -ne 1) { throw 'Address must identify exactly one active physical adapter address.' }
$interface = $addresses[0]
$adapters = @(Get-NetAdapter -InterfaceIndex $interface.InterfaceIndex -Physical -ErrorAction Stop)
$profiles = @(Get-NetConnectionProfile -InterfaceIndex $interface.InterfaceIndex -ErrorAction Stop)
if ($adapters.Count -ne 1 -or $adapters[0].Status -ne 'Up' -or -not $adapters[0].HardwareInterface -or $adapters[0].Virtual -or
    $profiles.Count -ne 1 -or $profiles[0].NetworkCategory -ne 'Private') { throw 'Address must be on an up physical adapter already marked Private. Network categories are not changed.' }
$actualSubnet = (Get-NetworkAddress $ip ([int]$interface.PrefixLength)) + '/' + $interface.PrefixLength
$minimumPrefix = if ($ip.GetAddressBytes()[0] -eq 10) { 8 } elseif ($ip.GetAddressBytes()[0] -eq 172) { 12 } else { 16 }
if ($interface.PrefixLength -lt $minimumPrefix -or $interface.PrefixLength -gt 32 -or ($Subnet -and $Subnet -cne $actualSubnet)) {
  throw 'The allowed remote subnet must exactly match this adapter IPv4 prefix and stay inside RFC1918.'
}
$Subnet = $actualSubnet

$globalNode = Get-Command node.exe -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
$portableNode = Join-Path $repoDirectory 'runtime\node.exe'
if (-not $NodePath) {
  if (Test-Path -LiteralPath $portableNode -PathType Leaf) { $NodePath = $portableNode }
  elseif ($globalNode) { $NodePath = $globalNode.Source }
  else { throw 'The Event-Q portable or installed Node runtime was not found.' }
}
$NodePath = [IO.Path]::GetFullPath($NodePath)
if ($NodePath -notmatch '^[A-Za-z]:\\' -or ((-not [string]::Equals($NodePath, $portableNode, [StringComparison]::OrdinalIgnoreCase)) -and
    (-not $globalNode -or -not [string]::Equals($NodePath, [IO.Path]::GetFullPath($globalNode.Source), [StringComparison]::OrdinalIgnoreCase)))) {
  throw 'NodePath must be the actual Event-Q portable runtime or the installed node.exe resolved on PATH.'
}
$nodeItem = Get-Item -LiteralPath $NodePath -Force
if ($nodeItem.PSIsContainer -or $nodeItem.Name -ine 'node.exe' -or ($nodeItem.Attributes -band [IO.FileAttributes]::ReparsePoint)) { throw 'NodePath must be an ordinary node.exe file.' }
for ($parent = $nodeItem.Directory; $parent; $parent = $parent.Parent) {
  if ($parent.Attributes -band [IO.FileAttributes]::ReparsePoint) { throw 'The Node runtime path must not contain links or junctions.' }
}
$version = (& $NodePath --version | Select-Object -Last 1).Trim()
if ($LASTEXITCODE -ne 0 -or $version -notmatch '^v(\d+)\.\d+\.\d+$' -or [int]$Matches[1] -lt 22) { throw 'A working Node runtime at version 22 or later is required.' }
$existing = Read-OwnRule
$parameters = @{
  PolicyStore = 'PersistentStore'; Name = $ruleName; DisplayName = 'Event-Q LAN HTTPS (8788)'
  Description = $ruleDescription; Group = $ruleGroup; Direction = 'Inbound'; Action = 'Allow'; Enabled = 'True'
  Profile = 'Private'; Protocol = 'TCP'; LocalPort = '8788'; LocalAddress = $Address; RemoteAddress = $Subnet
  Program = $NodePath; InterfaceAlias = [WildcardPattern]::Escape($adapters[0].Name); EdgeTraversalPolicy = 'Block'
}
if ($PSCmdlet.ShouldProcess(($ruleName + ' ' + $Address + ':8788 from ' + $Subnet + ' using ' + $NodePath), 'Apply the exact Event-Q private LAN firewall rule')) {
  $identity = [Security.Principal.WindowsIdentity]::GetCurrent()
  try {
    $principal = [Security.Principal.WindowsPrincipal]::new($identity)
    if (-not $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) { throw 'Applying this firewall rule requires an administrator PowerShell process.' }
  } finally { $identity.Dispose() }
  if ($existing) {
    # On Set-NetFirewallRule, Group/DisplayName select sets of rules; never pass them.
    $parameters.Remove('Group')
    $parameters.NewDisplayName = $parameters.DisplayName
    $parameters.Remove('DisplayName')
    Set-NetFirewallRule @parameters -Confirm:$false | Out-Null
  }
  else { New-NetFirewallRule @parameters -Confirm:$false | Out-Null }
}
Write-RuleStatus
