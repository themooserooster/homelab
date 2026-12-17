#!/usr/bin/env pwsh
#Requires -Version 5.1
<#
.SYNOPSIS
Break-glass static IPv4 for the homelab LAN recovery scenario.

.DESCRIPTION
When the homelab (running Pi-hole as the network's DHCP server) is offline,
the AT&T gateway's DHCP is off, and client leases have expired, household
machines have no address — but the gateway's web UI at http://192.168.1.254
is still alive. This script puts one machine back on the network with a
manual static IPv4 so the gateway UI is reachable and DHCP can be
re-enabled. Run it again with -Undo to put the machine back exactly the way
it was (usually: DHCP/automatic).

Defaults are chosen for the AT&T gateway LAN (192.168.1.0/24, gateway
.254): 192.168.1.50 sits below the typical DHCP pool (~192.168.1.64+) so it
cannot collide with leases once DHCP returns. DNS defaults to 1.1.1.1 so
the rescue machine keeps working internet while you fix things.

Platform support:
  - Windows 10/11: built-in Windows PowerShell 5.1 or PowerShell 7+
  - Linux: NetworkManager via nmcli (Ubuntu desktop default)

.PARAMETER IPAddress
Static address to assign. Default: 192.168.1.50.

.PARAMETER PrefixLength
Subnet prefix length. Default: 24 (255.255.255.0).

.PARAMETER Gateway
Default route. Default: 192.168.1.254 (the AT&T gateway LAN address).

.PARAMETER DnsServers
DNS servers while in recovery mode. Default: 1.1.1.1.

.PARAMETER Connection
Windows: adapter name (see Get-NetAdapter). Linux: NetworkManager
connection name, or a device name (resolved to its connection). Omit to
auto-detect; auto-detection requires exactly one candidate, otherwise the
script lists them and asks for -Connection.

.PARAMETER Undo
Revert the changes made by a previous run by restoring the recorded
configuration. With -Connection and no recorded state, falls back to a
plain "set back to automatic (DHCP)".

.EXAMPLE
./Set-RecoveryIp.ps1
Applies 192.168.1.50/24, gateway 192.168.1.254, DNS 1.1.1.1.

.EXAMPLE
./Set-RecoveryIp.ps1 -Connection 'Wi-Fi' -IPAddress 192.168.1.60
Explicit adapter/connection and address.

.EXAMPLE
./Set-RecoveryIp.ps1 -Undo
Restores whatever the interface had before the last apply.

.NOTES
Apply and -Undo must run the same way (same user, same sudo) so they see
the same state file: ~/.homelab-ip-recovery.json
#>
[CmdletBinding(SupportsShouldProcess)]
param(
    [string]$IPAddress = '192.168.1.50',
    [ValidateRange(1, 32)]
    [int]$PrefixLength = 24,
    [string]$Gateway = '192.168.1.254',
    [string[]]$DnsServers = @('1.1.1.1'),
    [string]$Connection = '',
    [switch]$Undo
)

$StateFile = Join-Path $HOME '.homelab-ip-recovery.json'

function Write-Step { param([string]$Message) Write-Host "==> $Message" -ForegroundColor Cyan }
function Write-Note { param([string]$Message) Write-Host "    $Message" -ForegroundColor DarkGray }

# --- platform detection (works on Windows PowerShell 5.1 and pwsh 7) -------
if (Test-Path Variable:\IsWindows) { $IsWin = $IsWindows }
else { $IsWin = ($env:OS -eq 'Windows_NT') }

function Test-IPv4String {
    param([string]$Value)
    $parsed = $null
    if (-not [System.Net.IPAddress]::TryParse($Value, [ref]$parsed)) { return $false }
    return ($parsed.AddressFamily -eq [System.Net.Sockets.AddressFamily]::InterNetwork)
}

# ---------------------------------------------------------------------------
# Windows implementation (NetTCPIP / NetAdapter cmdlets)
# ---------------------------------------------------------------------------

function Get-RecoveryAdapter {
    param([string]$Name = '')
    if ($Name) {
        $a = @(Get-NetAdapter -Name $Name -ErrorAction SilentlyContinue)
        if ($a.Count -lt 1) { throw "No Windows network adapter named '$Name'. List candidates with: Get-NetAdapter" }
        return $a[0]
    }
    $up = @(Get-NetAdapter | Where-Object { $_.Status -eq 'Up' })
    if ($up.Count -eq 1) { return $up[0] }
    if ($up.Count -gt 1) {
        $list = ($up | ForEach-Object { "  - '$($_.Name)' ($($_.InterfaceDescription))" }) -join [Environment]::NewLine
        throw "Multiple network adapters are Up. Pass -Connection with one of them:$([Environment]::NewLine)$list"
    }
    throw "No 'Up' network adapters found (see: Get-NetAdapter)."
}

function Invoke-ApplyWindows {
    param([string]$Ip, [int]$Prefix, [string]$Gw, [string[]]$Dns, [string]$Conn)

    $adapter = Get-RecoveryAdapter -Name $Conn
    $idx = $adapter.ifIndex
    Write-Step "Using adapter '$($adapter.Name)' ($($adapter.InterfaceDescription))"

    # Capture the current configuration BEFORE touching anything.
    $ipif = Get-NetIPInterface -InterfaceIndex $idx -AddressFamily IPv4 -ErrorAction Stop
    $dnsNow = @((Get-DnsClientServerAddress -InterfaceIndex $idx -AddressFamily IPv4 -ErrorAction SilentlyContinue).ServerAddresses)
    $routeNow = Get-NetRoute -InterfaceIndex $idx -DestinationPrefix '0.0.0.0/0' -ErrorAction SilentlyContinue |
        Select-Object -First 1
    $manualNow = @((Get-NetIPAddress -InterfaceIndex $idx -AddressFamily IPv4 -ErrorAction SilentlyContinue |
        Where-Object { $_.PrefixOrigin -eq 'Manual' } |
        ForEach-Object { '{0}/{1}' -f $_.IPAddress, $_.PrefixLength }))

    $state = [ordered]@{
        platform   = 'windows'
        adapter    = $adapter.Name
        dhcpWas    = [string]$ipif.Dhcp
        dnsWas     = $dnsNow
        gatewayWas = [string]$routeNow.NextHop
        staticWas  = $manualNow
        applied    = [ordered]@{ ip = $Ip; prefix = $Prefix; gateway = $Gw; dns = @($Dns) }
        at         = (Get-Date).ToString('o')
    }

    Write-Step "Disabling DHCP and clearing old addresses on '$($adapter.Name)'"
    if ($ipif.Dhcp -eq 'Enabled') {
        Set-NetIPInterface -InterfaceIndex $idx -Dhcp Disabled
    }
    # Drop DHCP/APIPA leftovers so only the recovery address remains.
    Get-NetIPAddress -InterfaceIndex $idx -AddressFamily IPv4 -ErrorAction SilentlyContinue |
        Where-Object { $_.PrefixOrigin -in @('Dhcp', 'WellKnown') } |
        Remove-NetIPAddress -Confirm:$false -ErrorAction SilentlyContinue
    Remove-NetRoute -InterfaceIndex $idx -DestinationPrefix '0.0.0.0/0' -Confirm:$false -ErrorAction SilentlyContinue

    Write-Step "Assigning $Ip/$Prefix (gateway $Gw)"
    New-NetIPAddress -InterfaceIndex $idx -IPAddress $Ip -PrefixLength $Prefix -DefaultGateway $Gw -ErrorAction Stop | Out-Null

    Write-Step "Setting DNS to $($Dns -join ', ')"
    Set-DnsClientServerAddress -InterfaceIndex $idx -ServerAddresses $Dns -ErrorAction Stop

    return $state
}

function Invoke-UndoWindows {
    param([Parameter(Mandatory = $true)][psobject]$State)
    $name = [string]$State.adapter
    $adapter = @(Get-NetAdapter -Name $name -ErrorAction SilentlyContinue)
    if ($adapter.Count -lt 1) {
        throw "Adapter '$name' (from the recorded state) no longer exists. If it was renamed, run: $PSCommandPath -Undo -Connection <new-name> to force DHCP."
    }
    $idx = $adapter[0].ifIndex
    Write-Step "Restoring adapter '$name'"

    # Remove what this script set: manual addresses and the default route.
    Get-NetIPAddress -InterfaceIndex $idx -AddressFamily IPv4 -ErrorAction SilentlyContinue |
        Where-Object { $_.PrefixOrigin -eq 'Manual' } |
        Remove-NetIPAddress -Confirm:$false -ErrorAction SilentlyContinue
    Remove-NetRoute -InterfaceIndex $idx -DestinationPrefix '0.0.0.0/0' -Confirm:$false -ErrorAction SilentlyContinue

    if ([string]$State.dhcpWas -eq 'Enabled') {
        Write-Step "Returning to DHCP"
        Set-NetIPInterface -InterfaceIndex $idx -Dhcp Enabled
        Set-DnsClientServerAddress -InterfaceIndex $idx -ResetServerAddresses -ErrorAction SilentlyContinue
    }
    else {
        Write-Step "Restoring previous static configuration"
        Set-NetIPInterface -InterfaceIndex $idx -Dhcp Disabled
        $first = $true
        foreach ($addr in @($State.staticWas)) {
            if (-not $addr) { continue }
            $parts = $addr -split '/'
            $gwParams = @{}
            if ($first -and $State.gatewayWas) { $gwParams = @{ DefaultGateway = [string]$State.gatewayWas } }
            New-NetIPAddress -InterfaceIndex $idx -IPAddress $parts[0] -PrefixLength ([int]$parts[1]) @gwParams -ErrorAction Stop | Out-Null
            $first = $false
        }
        if (@($State.dnsWas).Count -gt 0) {
            Set-DnsClientServerAddress -InterfaceIndex $idx -ServerAddresses @($State.dnsWas) -ErrorAction SilentlyContinue
        }
        else {
            Set-DnsClientServerAddress -InterfaceIndex $idx -ResetServerAddresses -ErrorAction SilentlyContinue
        }
    }

    Write-Step "Restarting adapter '$name' (connectivity blips for a few seconds)"
    Restart-NetAdapter -Name $name
}

function Invoke-ResetWindows {
    param([string]$Conn)
    $adapter = Get-RecoveryAdapter -Name $Conn
    $idx = $adapter.ifIndex
    Write-Step "Forcing adapter '$($adapter.Name)' back to DHCP"
    Get-NetIPAddress -InterfaceIndex $idx -AddressFamily IPv4 -ErrorAction SilentlyContinue |
        Where-Object { $_.PrefixOrigin -eq 'Manual' } |
        Remove-NetIPAddress -Confirm:$false -ErrorAction SilentlyContinue
    Remove-NetRoute -InterfaceIndex $idx -DestinationPrefix '0.0.0.0/0' -Confirm:$false -ErrorAction SilentlyContinue
    Set-NetIPInterface -InterfaceIndex $idx -Dhcp Enabled
    Set-DnsClientServerAddress -InterfaceIndex $idx -ResetServerAddresses -ErrorAction SilentlyContinue
    Restart-NetAdapter -Name $adapter.Name
}

# ---------------------------------------------------------------------------
# Linux implementation (NetworkManager via nmcli)
# ---------------------------------------------------------------------------

function Invoke-Nmcli {
    param([string[]]$NmArgs, [switch]$AllowFail)
    $output = & nmcli @NmArgs 2>&1
    if ($LASTEXITCODE -ne 0) {
        if ($AllowFail) { return $output }
        $text = ($output | ForEach-Object { [string]$_ }) -join [Environment]::NewLine
        throw "nmcli $($NmArgs -join ' ') failed:$([Environment]::NewLine)$text$([Environment]::NewLine)If this is a permissions error, re-run with: sudo pwsh $PSCommandPath"
    }
    return $output
}

function Get-DeviceConnection {
    # Returns the connection name active on a device, or $null when the
    # device doesn't exist / has no connection. Only successful output
    # counts — nmcli writes errors to stderr and exits nonzero.
    param([string]$Device)
    $output = & nmcli -g GENERAL.CONNECTION device show $Device 2>$null
    if ($LASTEXITCODE -ne 0) { return $null }
    $conn = @($output | Where-Object { $_ } | Select-Object -First 1)
    if ($conn.Count -lt 1) { return $null }
    return ([string]$conn[0]).Trim()
}

function Get-RecoveryConnection {
    param([string]$Requested = '')
    if ($Requested) {
        # 1) An exact NetworkManager connection name?
        $names = @(Invoke-Nmcli @('-t', '-f', 'NAME', 'con', 'show') | Where-Object { $_ })
        if ($names -contains $Requested) { return $Requested }
        # 2) A device name with a connection on it?
        $byDevice = Get-DeviceConnection -Device $Requested
        if ($byDevice) { return $byDevice }
        throw "'$Requested' is neither a NetworkManager connection name nor a connected device. List with: nmcli -t -f NAME con show"
    }
    # Auto-detect from active connections (excluding loopback).
    $devices = @(Invoke-Nmcli @('-t', '-f', 'DEVICE', 'con', 'show', '--active') | Where-Object { $_ -and $_ -ne 'lo' })
    $conns = @()
    foreach ($dev in $devices) {
        $c = Get-DeviceConnection -Device $dev
        if ($c) { $conns += [pscustomobject]@{ conn = $c; device = $dev } }
    }
    if ($conns.Count -eq 1) { return $conns[0].conn }
    if ($conns.Count -gt 1) {
        $list = ($conns | ForEach-Object { "  - '$($_.conn)' (device $($_.device))" }) -join [Environment]::NewLine
        throw "Multiple active connections. Pass -Connection with one of them:$([Environment]::NewLine)$list"
    }
    # None active — with DHCP stuck the connection may sit in "activating"
    # state; fall back to configured wifi/ethernet connections.
    $all = @(Invoke-Nmcli @('-t', '-f', 'NAME,TYPE', 'con', 'show') |
        Where-Object { $_ -match ':(802-11-wireless|ethernet)$' } |
        ForEach-Object { $_ -replace ':(802-11-wireless|ethernet)$', '' })
    if ($all.Count -eq 1) { return $all[0] }
    $list = ($all | ForEach-Object { "  - '$_'" }) -join [Environment]::NewLine
    throw "No active connection found. Pass -Connection with one of these:$([Environment]::NewLine)$list"
}

function Get-NmValue {
    param([string]$Connection, [string]$Key)
    $v = @(Invoke-Nmcli @('-g', $Key, 'con', 'show', $Connection) | Where-Object { $_ })
    if ($v.Count -eq 0) { return '' }
    return ([string]$v[0]).Trim()
}

function Invoke-ApplyLinux {
    param([string]$Ip, [int]$Prefix, [string]$Gw, [string[]]$Dns, [string]$Conn)

    if (-not (Get-Command nmcli -ErrorAction SilentlyContinue)) {
        throw "nmcli not found. This script manages NetworkManager (Ubuntu desktop default). On netplan/systemd-networkd systems, set the static IP manually — see local_recovery/readme.md."
    }
    $conn = Get-RecoveryConnection -Requested $Conn
    Write-Step "Using NetworkManager connection '$conn'"

    # Capture the current configuration BEFORE touching anything.
    $state = [ordered]@{
        platform   = 'linux'
        connection = $conn
        method     = Get-NmValue -Connection $conn -Key 'ipv4.method'
        addresses  = Get-NmValue -Connection $conn -Key 'ipv4.addresses'
        gateway    = Get-NmValue -Connection $conn -Key 'ipv4.gateway'
        dns        = Get-NmValue -Connection $conn -Key 'ipv4.dns'
        applied    = [ordered]@{ ip = $Ip; prefix = $Prefix; gateway = $Gw; dns = @($Dns) }
        at         = (Get-Date).ToString('o')
    }
    Write-Note "Previous: method=$($state.method) addresses='$($state.addresses)' gateway='$($state.gateway)' dns='$($state.dns)'"

    Write-Step "Setting $Ip/$Prefix, gateway $Gw, DNS $($Dns -join ',')"
    Invoke-Nmcli @('con', 'mod', $conn,
        'ipv4.method', 'manual',
        'ipv4.addresses', "$Ip/$Prefix",
        'ipv4.gateway', $Gw,
        'ipv4.dns', ($Dns -join ','))

    Write-Step "Reactivating connection '$conn'"
    Invoke-Nmcli @('con', 'up', $conn)

    return $state
}

function Invoke-UndoLinux {
    param([Parameter(Mandatory = $true)][psobject]$State)
    $conn = [string]$State.connection
    Write-Step "Restoring connection '$conn' to its previous IPv4 configuration"
    $mod = @('con', 'mod', $conn, 'ipv4.method', [string]$State.method)
    foreach ($pair in @(
            @('ipv4.addresses', [string]$State.addresses),
            @('ipv4.gateway', [string]$State.gateway),
            @('ipv4.dns', [string]$State.dns))) {
        if ($pair[1]) { $mod += @($pair[0], $pair[1]) }
        else { $mod += @($pair[0], '') }
    }
    Invoke-Nmcli $mod
    Invoke-Nmcli @('con', 'up', $conn)
}

function Invoke-ResetLinux {
    param([string]$Conn)
    $conn = Get-RecoveryConnection -Requested $Conn
    Write-Step "Forcing connection '$conn' back to automatic (DHCP)"
    Invoke-Nmcli @('con', 'mod', $conn,
        'ipv4.method', 'auto',
        'ipv4.addresses', '',
        'ipv4.gateway', '',
        'ipv4.dns', '')
    Invoke-Nmcli @('con', 'up', $conn)
}

# ---------------------------------------------------------------------------
# Connectivity check (Test-Connection parameters differ between 5.1 and 7)
# ---------------------------------------------------------------------------

function Test-GatewayReachable {
    param([string]$Gw)
    foreach ($paramSet in @(@{ ComputerName = $Gw }, @{ TargetName = $Gw })) {
        try {
            if (Test-Connection @paramSet -Count 1 -Quiet -ErrorAction SilentlyContinue) { return $true }
        }
        catch { }
    }
    return $false
}

# ---------------------------------------------------------------------------
# Main
# ---------------------------------------------------------------------------

if ($Undo) {
    $state = $null
    if (Test-Path $StateFile) {
        $state = Get-Content -Raw -Path $StateFile | ConvertFrom-Json
    }

    if ($state) {
        if (-not $PSCmdlet.ShouldProcess($StateFile, 'revert recorded IP configuration')) { return }
        Write-Step "Undoing the static IP recorded at $($state.at)"
        if ([string]$state.platform -eq 'windows') { Invoke-UndoWindows -State $state }
        else { Invoke-UndoLinux -State $state }
        Remove-Item -Path $StateFile -Force
        Write-Host "Done — previous configuration restored. Toggle Wi-Fi on any device that still has stale DNS."
    }
    elseif ($Connection) {
        if (-not $PSCmdlet.ShouldProcess($Connection, 'force back to automatic (DHCP)')) { return }
        if ($IsWin) { Invoke-ResetWindows -Conn $Connection }
        else { Invoke-ResetLinux -Conn $Connection }
        Remove-Item -Path $StateFile -Force -ErrorAction SilentlyContinue
        Write-Host "Done — forced back to automatic. Toggle Wi-Fi on any device that still has stale DNS."
    }
    else {
        throw "No recorded state at $StateFile. Pass -Connection <name> to force that connection back to automatic (DHCP)."
    }
    return
}

# --- apply ---
if (-not (Test-IPv4String $IPAddress)) { throw "-IPAddress '$IPAddress' is not a valid IPv4 address." }
if (-not (Test-IPv4String $Gateway)) { throw "-Gateway '$Gateway' is not a valid IPv4 address." }
if ($IPAddress -eq $Gateway) { throw "-IPAddress and -Gateway must differ." }
foreach ($d in @($DnsServers)) {
    if (-not (Test-IPv4String $d)) { throw "-DnsServers entry '$d' is not a valid IPv4 address." }
}

if (Test-Path $StateFile) {
    throw "A previous apply is recorded in $StateFile. Run with -Undo first (one apply, one undo)."
}

if (-not $PSCmdlet.ShouldProcess("$IPAddress/$PrefixLength via $Gateway", 'assign static IPv4')) { return }

if ($IsWin) { $state = Invoke-ApplyWindows -Ip $IPAddress -Prefix $PrefixLength -Gw $Gateway -Dns $DnsServers -Conn $Connection }
else { $state = Invoke-ApplyLinux -Ip $IPAddress -Prefix $PrefixLength -Gw $Gateway -Dns $DnsServers -Conn $Connection }

# Persist the state so -Undo can restore it (same user/sudo required).
$state | ConvertTo-Json -Depth 5 | Set-Content -Path $StateFile -Encoding UTF8
Write-Note "State saved to $StateFile"

Write-Step "Recovery IP active"
$reachable = Test-GatewayReachable -Gw $Gateway
if ($reachable) { Write-Host "  Gateway $Gateway responded to ping." }
else { Write-Host "  Gateway $Gateway did not respond to ping (it may still serve its web UI — check in a browser)." }
Write-Host "  1. Open http://$Gateway and log in (device access code is on the unit's sticker)."
Write-Host "  2. Re-enable the gateway's DHCP server."
Write-Host "  3. Run this script with -Undo to put this machine back on automatic."
Write-Host "  4. When the homelab returns, turn one of the two DHCP servers back off."
