#Requires -Version 5.1
<#
.SYNOPSIS
    Flash Mode switch (刷机模式开关): keeps Wi-Fi internet alive while Ethernet is connected to a device being flashed.
.DESCRIPTION
    ON : Ethernet -> static IP (default 192.168.1.50/24), no gateway, no DNS, ignore default routes, IPv6 RA/DHCPv6 off, metric high;
         WLAN DNS -> public DNS; Windows DisableSmartNameResolution=1; firewall blocks outbound DNS(53) on Ethernet.
    OFF: restores the settings saved when flash mode was turned on.
    RESET: Ethernet back to DHCP, WLAN DNS auto, removes all flash-mode firewall/registry changes.
#>
param(
    [ValidateSet('Gui','On','Off','Status','ResetDefault')]
    [string]$Mode = 'Gui',
    [string]$EthernetAlias = '',
    [string]$WifiAlias = '',
    [string]$StaticIp = '192.168.1.50',
    [int]$PrefixLength = 24,
    [string]$WifiDns1 = '223.5.5.5',
    [string]$WifiDns2 = '119.29.29.29',
    [int]$FlashMetric = 500
)

$ErrorActionPreference = 'Stop'
$ScriptDir = if ($PSScriptRoot) { $PSScriptRoot } else { Split-Path -Parent $MyInvocation.MyCommand.Path }
$StateFile = Join-Path $ScriptDir 'flash-mode-state.json'
$LogFile = Join-Path $ScriptDir 'flash-mode.log'
$DnsPolicyKey = 'HKLM:\SOFTWARE\Policies\Microsoft\Windows NT\DNSClient'
$DnsPolicyName = 'DisableSmartNameResolution'
$FwRuleUdp = 'FlashModeBlockDNS-Ethernet-UDP'
$FwRuleTcp = 'FlashModeBlockDNS-Ethernet-TCP'
$script:IsGui = ($Mode -eq 'Gui')
$script:OutputLines = New-Object System.Collections.ArrayList

function Write-Log([string]$Message) {
    $line = ('[{0}] {1}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $Message)
    try { Add-Content -Path $LogFile -Value $line -Encoding UTF8 -ErrorAction SilentlyContinue } catch {}
    [void]$script:OutputLines.Add($line)
    if (-not $script:IsGui) { Write-Output $line }
}

function Test-Admin {
    $id = [Security.Principal.WindowsIdentity]::GetCurrent()
    $p = New-Object Security.Principal.WindowsPrincipal($id)
    return $p.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

function Get-MaskFromPrefix([int]$Prefix) {
    if ($Prefix -lt 0 -or $Prefix -gt 32) { throw 'Invalid prefix length' }
    [uint64]$pow = [math]::Pow(2, 32) - [math]::Pow(2, (32 - $Prefix))
    [uint32]$val = [uint32]$pow
    $b = [BitConverter]::GetBytes($val)
    return ('{0}.{1}.{2}.{3}' -f $b[3], $b[2], $b[1], $b[0])
}

function Get-EthAdapter {
    if ($EthernetAlias) { return Get-NetAdapter -Name $EthernetAlias -ErrorAction Stop }
    $all = @(Get-NetAdapter -ErrorAction SilentlyContinue | Where-Object { $_.Status -ne 'Not Present' })
    $a = $all | Where-Object { $_.InterfaceDescription -match 'Realtek Gaming 2\.5GbE' } | Select-Object -First 1
    if (-not $a) {
        $a = $all | Where-Object {
            $_.Name -notmatch 'WLAN|Wi-Fi|WiFi' -and
            $_.InterfaceDescription -notmatch 'Wi-Fi|Wireless|WLAN|Bluetooth|802\.11' -and
            $_.InterfaceDescription -notmatch 'Virtual|Loopback|TAP|TUN|VPN'
        } | Sort-Object @{Expression = { if ($_.Status -eq 'Up') { 0 } else { 1 } }}, Name | Select-Object -First 1
    }
    return $a
}

function Get-WifiAdapter {
    if ($WifiAlias) { return Get-NetAdapter -Name $WifiAlias -ErrorAction Stop }
    $all = @(Get-NetAdapter -ErrorAction SilentlyContinue | Where-Object { $_.Status -eq 'Up' })
    return ($all | Where-Object { $_.Name -match 'WLAN|Wi-Fi|WiFi' -or $_.InterfaceDescription -match 'Wi-Fi|Wireless|FastConnect' } | Select-Object -First 1)
}

function Get-DnsList([int]$IfIndex, [string]$Family) {
    $r = Get-DnsClientServerAddress -InterfaceIndex $IfIndex -AddressFamily $Family -ErrorAction SilentlyContinue
    if (-not $r) { return @() }
    return @($r.ServerAddresses | Where-Object { $_ })
}

function New-BackupState($eth, $wlan) {
    $idx = [int]$eth.ifIndex
    $i4 = Get-NetIPInterface -InterfaceIndex $idx -AddressFamily IPv4 -ErrorAction Stop
    $i6 = Get-NetIPInterface -InterfaceIndex $idx -AddressFamily IPv6 -ErrorAction SilentlyContinue
    $ipInfo = Get-NetIPConfiguration -InterfaceIndex $idx -ErrorAction SilentlyContinue
    $gw = ''
    if ($ipInfo -and $ipInfo.IPv4DefaultGateway) {
        $gws = @($ipInfo.IPv4DefaultGateway | ForEach-Object { $_.NextHop } | Where-Object { $_ })
        if ($gws.Count -gt 0) { $gw = [string]$gws[0] }
    }
    $dhcp = ($i4.Dhcp -eq 'Enabled')
    $ip = ''
    $prefix = 24
    if (-not $dhcp) {
        $prim = Get-NetIPAddress -InterfaceIndex $idx -AddressFamily IPv4 -ErrorAction SilentlyContinue |
            Where-Object { $_.IPAddress -notlike '169.254.*' -and $_.PrefixOrigin -ne 'WellKnown' } |
            Sort-Object SkipAsSource, InterfaceMetric | Select-Object -First 1
        if ($prim) { $ip = [string]$prim.IPAddress; $prefix = [int]$prim.PrefixLength }
    }
    $ethDns4 = @(Get-DnsList $idx 'IPv4')
    $ethDns6 = @(Get-DnsList $idx 'IPv6')
    $ignore4 = $null
    $p4 = $i4.PSObject.Properties['IgnoreDefaultRoutes']
    if ($p4) { $ignore4 = [bool]$p4.Value }
    $ignore6 = $null
    if ($i6) { $p6 = $i6.PSObject.Properties['IgnoreDefaultRoutes']; if ($p6) { $ignore6 = [bool]$p6.Value } }
    $eth6Dhcp = $true; $eth6Auto = $true; $eth6Metric = 0
    if ($i6) {
        $eth6Dhcp = ($i6.Dhcp -eq 'Enabled')
        $eth6Auto = ($i6.AutomaticMetric -eq 'Enabled')
        $eth6Metric = [int]$i6.InterfaceMetric
    }
    $wifiName = ''
    $wlanDns4 = @()
    $wlanDhcp = $false
    if ($wlan) {
        $wifiName = [string]$wlan.Name
        $wlanDns4 = @(Get-DnsList $wlan.ifIndex 'IPv4')
        $wi4 = Get-NetIPInterface -InterfaceIndex $wlan.ifIndex -AddressFamily IPv4 -ErrorAction SilentlyContinue
        if ($wi4) { $wlanDhcp = ($wi4.Dhcp -eq 'Enabled') }
    }
    $policyExisted = $false
    $policyValue = 0
    $pol = Get-ItemProperty -Path $DnsPolicyKey -Name $DnsPolicyName -ErrorAction SilentlyContinue
    if ($null -ne $pol) { $policyExisted = $true; $policyValue = [int]$pol.$DnsPolicyName }
    $obj = [ordered]@{
        enabled = $true
        savedAt = (Get-Date).ToString('yyyy-MM-dd HH:mm:ss')
        ethernetAlias = [string]$eth.Name
        wifiAlias = $wifiName
        ethDhcp = [bool]$dhcp
        ethIp = $ip
        ethPrefix = [int]$prefix
        ethGateway = $gw
        ethDns4 = $ethDns4
        ethDns6 = $ethDns6
        ethIgnoreDefault4 = $ignore4
        ethIgnoreDefault6 = $ignore6
        ethAutoMetric = ($i4.AutomaticMetric -eq 'Enabled')
        ethMetric4 = [int]$i4.InterfaceMetric
        eth6Dhcp = [bool]$eth6Dhcp
        eth6AutoMetric = [bool]$eth6Auto
        ethMetric6 = [int]$eth6Metric
        wlanDns4 = $wlanDns4
        wlanDhcp = [bool]$wlanDhcp
        dnsPolicyExisted = $policyExisted
        dnsPolicyValue = $policyValue
    }
    return $obj
}

function Enable-FlashMode {
    $eth = Get-EthAdapter
    if (-not $eth) { throw '未找到以太网适配器' }
    $wlan = Get-WifiAdapter
    $state = $null
    if (Test-Path $StateFile) {
        try { $state = Get-Content -Path $StateFile -Raw -Encoding UTF8 | ConvertFrom-Json } catch { $state = $null }
    }
    if (-not $state -or $state.enabled -ne $true) {
        $state = New-BackupState $eth $wlan
        ($state | ConvertTo-Json -Depth 8) | Set-Content -Path $StateFile -Encoding UTF8
        Write-Log '已保存进入刷机模式前的网卡配置'
    } else {
        Write-Log '检测到刷机模式此前已开启，保留原备份'
    }
    if (-not $state.ethernetAlias) { $state.ethernetAlias = [string]$eth.Name }
    $idx = [int]$eth.ifIndex
    $name = [string]$eth.Name
    $mask = Get-MaskFromPrefix $PrefixLength

    Remove-NetFirewallRule -Name $FwRuleUdp -ErrorAction SilentlyContinue
    Remove-NetFirewallRule -Name $FwRuleTcp -ErrorAction SilentlyContinue

    if (-not (Test-Path $DnsPolicyKey)) { New-Item -Path $DnsPolicyKey -Force | Out-Null }
    Set-ItemProperty -Path $DnsPolicyKey -Name $DnsPolicyName -Type DWord -Value 1
    Write-Log '已设置 DisableSmartNameResolution=1'

    $out = & netsh interface ipv4 set address "name=$name" source=static address=$StaticIp mask=$mask gateway=none 2>&1
    Write-Log ('netsh 设置以太网静态IP: ' + ((($out | Out-String).Trim())))
    Start-Sleep -Milliseconds 400
    $p4 = Get-NetIPInterface -InterfaceIndex $idx -AddressFamily IPv4 -ErrorAction SilentlyContinue
    if ($p4 -and $p4.Dhcp -eq 'Enabled') {
        Write-Log 'netsh 后 DHCP 仍为启用，尝试 PowerShell 回退'
        try { Set-NetIPInterface -InterfaceIndex $idx -AddressFamily IPv4 -Dhcp Disabled -ErrorAction Stop } catch { Write-Log ('Set-NetIPInterface 失败: ' + $_.Exception.Message) }
        Start-Sleep -Milliseconds 300
        $have = Get-NetIPAddress -InterfaceIndex $idx -AddressFamily IPv4 -ErrorAction SilentlyContinue | Where-Object { $_.IPAddress -eq $StaticIp }
        if (-not $have) {
            try { New-NetIPAddress -InterfaceIndex $idx -AddressFamily IPv4 -IPAddress $StaticIp -PrefixLength $PrefixLength -ErrorAction Stop | Out-Null } catch { Write-Log ('New-NetIPAddress 失败: ' + $_.Exception.Message) }
        }
    }
    try { Remove-NetRoute -InterfaceIndex $idx -DestinationPrefix '0.0.0.0/0' -Confirm:$false -ErrorAction SilentlyContinue } catch {}
    try { Remove-NetRoute -InterfaceIndex $idx -DestinationPrefix '::/0' -Confirm:$false -ErrorAction SilentlyContinue } catch {}

    & netsh interface ipv4 set dnsservers "name=$name" source=static address=none 2>&1 | Out-Null
    & netsh interface ipv6 set dnsservers "name=$name" source=static address=none 2>&1 | Out-Null

    & netsh interface ipv4 set interface "interface=$idx" ignoredefaultroutes=enabled metric=$FlashMetric 2>&1 | Out-Null
    & netsh interface ipv6 set interface "interface=$idx" ignoredefaultroutes=enabled metric=$FlashMetric 2>&1 | Out-Null
    & netsh interface ipv6 set interface "interface=$idx" routerdiscovery=disabled 2>&1 | Out-Null
    try { Set-NetIPInterface -InterfaceIndex $idx -AddressFamily IPv6 -Dhcp Disabled -ErrorAction SilentlyContinue } catch {}

    if ($wlan) {
        Set-DnsClientServerAddress -InterfaceIndex $wlan.ifIndex -ServerAddresses @($WifiDns1, $WifiDns2) -ErrorAction SilentlyContinue
        Write-Log ('已设置 WLAN DNS: ' + $WifiDns1 + ', ' + $WifiDns2)
    } else {
        Write-Log '未找到活动的 WLAN 适配器，跳过 WLAN DNS 设置'
    }

    try {
        New-NetFirewallRule -Name $FwRuleUdp -DisplayName 'Flash Mode: Block DNS UDP on Ethernet' -Direction Outbound -Action Block -Protocol UDP -RemotePort 53 -InterfaceAlias $name -Profile Any -ErrorAction Stop | Out-Null
        New-NetFirewallRule -Name $FwRuleTcp -DisplayName 'Flash Mode: Block DNS TCP on Ethernet' -Direction Outbound -Action Block -Protocol TCP -RemotePort 53 -InterfaceAlias $name -Profile Any -ErrorAction Stop | Out-Null
        Write-Log '已添加防火墙规则：阻止以太网口发出 DNS(53)'
    } catch {
        Write-Log ('防火墙规则添加失败: ' + $_.Exception.Message)
    }

    try { Restart-Service Dnscache -Force -ErrorAction SilentlyContinue } catch {}
    & ipconfig /flushdns | Out-Null

    $ips = @(Get-NetIPAddress -InterfaceIndex $idx -AddressFamily IPv4 -ErrorAction SilentlyContinue | ForEach-Object { $_.IPAddress + '/' + $_.PrefixLength })
    $defRoutes = @(Get-NetRoute -AddressFamily IPv4 -DestinationPrefix '0.0.0.0/0' -ErrorAction SilentlyContinue | ForEach-Object { $_.InterfaceAlias + ' via ' + $_.NextHop })
    $dnsA = @(Resolve-DnsName -Name 'www.baidu.com' -Type A -ErrorAction SilentlyContinue | Where-Object { $_.IPAddress } | ForEach-Object { $_.IPAddress })
    Write-Log ('以太网 IPv4: ' + ($ips -join ', '))
    Write-Log ('默认路由: ' + ($defRoutes -join ' | '))
    Write-Log ('DNS 测试 www.baidu.com -> ' + ($dnsA -join ', '))
    if ($wlan) {
        $wips = @(Get-NetIPAddress -InterfaceIndex $wlan.ifIndex -AddressFamily IPv4 -ErrorAction SilentlyContinue | ForEach-Object { $_.IPAddress })
        Write-Log ('WLAN IPv4: ' + ($wips -join ', '))
    }
    Write-Log '刷机模式已开启'
}

function Disable-FlashMode {
    $state = $null
    if (Test-Path $StateFile) {
        try { $state = Get-Content -Path $StateFile -Raw -Encoding UTF8 | ConvertFrom-Json } catch { $state = $null }
    }
    $eth = $null
    $wlan = $null
    if ($state -and $state.ethernetAlias) { try { $eth = Get-NetAdapter -Name ([string]$state.ethernetAlias) -ErrorAction Stop } catch {} }
    if (-not $eth) { $eth = Get-EthAdapter }
    if ($state -and $state.wifiAlias) { try { $wlan = Get-NetAdapter -Name ([string]$state.wifiAlias) -ErrorAction Stop } catch {} }
    if (-not $wlan) { $wlan = Get-WifiAdapter }

    Remove-NetFirewallRule -Name $FwRuleUdp -ErrorAction SilentlyContinue
    Remove-NetFirewallRule -Name $FwRuleTcp -ErrorAction SilentlyContinue
    Write-Log '已移除防火墙 DNS 拦截规则'

    $restorePolicy = $false
    if ($state -and $state.dnsPolicyExisted -eq $true) {
        try {
            Set-ItemProperty -Path $DnsPolicyKey -Name $DnsPolicyName -Type DWord -Value ([int]$state.dnsPolicyValue) -ErrorAction Stop
            $restorePolicy = $true
            Write-Log ('已恢复 DisableSmartNameResolution=' + [int]$state.dnsPolicyValue)
        } catch { Write-Log ('恢复 DNSClient 策略失败: ' + $_.Exception.Message) }
    }
    if (-not $restorePolicy) {
        Remove-ItemProperty -Path $DnsPolicyKey -Name $DnsPolicyName -ErrorAction SilentlyContinue
        Write-Log '已移除 DisableSmartNameResolution 策略值'
    }

    if ($eth) {
        $idx = [int]$eth.ifIndex
        $name = [string]$eth.Name
        $ign4 = 'disabled'
        if ($state -and $state.ethIgnoreDefault4 -eq $true) { $ign4 = 'enabled' }
        $ign6 = 'disabled'
        if ($state -and $state.ethIgnoreDefault6 -eq $true) { $ign6 = 'enabled' }
        & netsh interface ipv4 set interface "interface=$idx" ignoredefaultroutes=$ign4 2>&1 | Out-Null
        & netsh interface ipv6 set interface "interface=$idx" ignoredefaultroutes=$ign6 routerdiscovery=enabled 2>&1 | Out-Null
        $staticRestored = $false
        if ($state -and $state.ethDhcp -eq $false -and $state.ethIp) {
            $mask = Get-MaskFromPrefix ([int]$state.ethPrefix)
            $gw = 'none'
            if ($state.ethGateway) { $gw = [string]$state.ethGateway }
            $out = & netsh interface ipv4 set address "name=$name" source=static address=$([string]$state.ethIp) mask=$mask gateway=$gw 2>&1
            Write-Log ('恢复以太网静态IP: ' + ((($out | Out-String).Trim())))
            $staticRestored = $true
            if ($state.ethAutoMetric -eq $true) {
                try { Set-NetIPInterface -InterfaceIndex $idx -AddressFamily IPv4 -AutomaticMetric Enabled -ErrorAction SilentlyContinue } catch {}
            } else {
                try {
                    Set-NetIPInterface -InterfaceIndex $idx -AddressFamily IPv4 -AutomaticMetric Disabled -ErrorAction SilentlyContinue
                    Set-NetIPInterface -InterfaceIndex $idx -AddressFamily IPv4 -InterfaceMetric ([int]$state.ethMetric4) -ErrorAction SilentlyContinue
                } catch {}
            }
            $dns4 = @($state.ethDns4 | Where-Object { $_ })
            if ($dns4.Count -gt 0) { Set-DnsClientServerAddress -InterfaceIndex $idx -ServerAddresses $dns4 -ErrorAction SilentlyContinue }
            else { Set-DnsClientServerAddress -InterfaceIndex $idx -ResetServerAddresses -ErrorAction SilentlyContinue }
        }
        if (-not $staticRestored) {
            & netsh interface ipv4 set address "name=$name" source=dhcp 2>&1 | Out-Null
            & netsh interface ipv4 set dnsservers "name=$name" source=dhcp 2>&1 | Out-Null
            try { Set-NetIPInterface -InterfaceIndex $idx -AddressFamily IPv4 -AutomaticMetric Enabled -ErrorAction SilentlyContinue } catch {}
            Write-Log '已恢复以太网为 DHCP / 自动 DNS / 自动跃点'
        }
        if ($state -and $state.eth6Dhcp -eq $false) {
            try { Set-NetIPInterface -InterfaceIndex $idx -AddressFamily IPv6 -Dhcp Disabled -ErrorAction SilentlyContinue } catch {}
        } else {
            try { Set-NetIPInterface -InterfaceIndex $idx -AddressFamily IPv6 -Dhcp Enabled -ErrorAction SilentlyContinue } catch {}
        }
        if ($state -and $state.eth6AutoMetric -eq $false) {
            try {
                Set-NetIPInterface -InterfaceIndex $idx -AddressFamily IPv6 -AutomaticMetric Disabled -ErrorAction SilentlyContinue
                Set-NetIPInterface -InterfaceIndex $idx -AddressFamily IPv6 -InterfaceMetric ([int]$state.ethMetric6) -ErrorAction SilentlyContinue
            } catch {}
        } else {
            try { Set-NetIPInterface -InterfaceIndex $idx -AddressFamily IPv6 -AutomaticMetric Enabled -ErrorAction SilentlyContinue } catch {}
        }
        & netsh interface ipv6 set dnsservers "name=$name" source=dhcp 2>&1 | Out-Null
    }

    if ($wlan) {
        $wdns = @()
        if ($state -and $state.wlanDns4) { $wdns = @($state.wlanDns4 | Where-Object { $_ }) }
        if ($wdns.Count -gt 0) { Set-DnsClientServerAddress -InterfaceIndex $wlan.ifIndex -ServerAddresses $wdns -ErrorAction SilentlyContinue }
        else { Set-DnsClientServerAddress -InterfaceIndex $wlan.ifIndex -ResetServerAddresses -ErrorAction SilentlyContinue }
        $dnsDesc = '自动/DHCP'
        if ($wdns.Count -gt 0) { $dnsDesc = ($wdns -join ', ') }
        Write-Log ('已恢复 WLAN DNS: ' + $dnsDesc)
    }

    if ($state) {
        $state.enabled = $false
        ($state | ConvertTo-Json -Depth 8) | Set-Content -Path $StateFile -Encoding UTF8
    }
    try { Restart-Service Dnscache -Force -ErrorAction SilentlyContinue } catch {}
    & ipconfig /flushdns | Out-Null
    Write-Log '刷机模式已关闭'
}

function Reset-DefaultNetwork {
    Remove-NetFirewallRule -Name $FwRuleUdp -ErrorAction SilentlyContinue
    Remove-NetFirewallRule -Name $FwRuleTcp -ErrorAction SilentlyContinue
    Remove-ItemProperty -Path $DnsPolicyKey -Name $DnsPolicyName -ErrorAction SilentlyContinue
    $eth = Get-EthAdapter
    $wlan = Get-WifiAdapter
    if ($eth) {
        $idx = [int]$eth.ifIndex
        $name = [string]$eth.Name
        & netsh interface ipv4 set address "name=$name" source=dhcp 2>&1 | Out-Null
        & netsh interface ipv4 set dnsservers "name=$name" source=dhcp 2>&1 | Out-Null
        & netsh interface ipv4 set interface "interface=$idx" ignoredefaultroutes=disabled 2>&1 | Out-Null
        & netsh interface ipv6 set interface "interface=$idx" ignoredefaultroutes=disabled routerdiscovery=enabled 2>&1 | Out-Null
        & netsh interface ipv6 set dnsservers "name=$name" source=dhcp 2>&1 | Out-Null
        try { Set-NetIPInterface -InterfaceIndex $idx -AddressFamily IPv4 -AutomaticMetric Enabled -ErrorAction SilentlyContinue } catch {}
        try {
            Set-NetIPInterface -InterfaceIndex $idx -AddressFamily IPv6 -AutomaticMetric Enabled -ErrorAction SilentlyContinue
            Set-NetIPInterface -InterfaceIndex $idx -AddressFamily IPv6 -Dhcp Enabled -ErrorAction SilentlyContinue
        } catch {}
    }
    if ($wlan) { Set-DnsClientServerAddress -InterfaceIndex $wlan.ifIndex -ResetServerAddresses -ErrorAction SilentlyContinue }
    $s = [ordered]@{ enabled = $false; resetAt = (Get-Date).ToString('yyyy-MM-dd HH:mm:ss') }
    ($s | ConvertTo-Json) | Set-Content -Path $StateFile -Encoding UTF8
    try { Restart-Service Dnscache -Force -ErrorAction SilentlyContinue } catch {}
    & ipconfig /flushdns | Out-Null
    Write-Log '已恢复普通网络（DHCP / 自动 DNS / 自动跃点）'
}

function Get-StatusText {
    $state = $null
    if (Test-Path $StateFile) {
        try { $state = Get-Content -Path $StateFile -Raw -Encoding UTF8 | ConvertFrom-Json } catch { $state = $null }
    }
    $eth = Get-EthAdapter
    $wlan = Get-WifiAdapter
    $lines = @()
    if ($state -and $state.enabled -eq $true) { $lines += '刷机模式：已开启' } else { $lines += '刷机模式：未开启（普通）' }
    if ($eth) {
        $idx = [int]$eth.ifIndex
        $i4 = Get-NetIPInterface -InterfaceIndex $idx -AddressFamily IPv4 -ErrorAction SilentlyContinue
        $dhcp = '?'
        if ($i4) { $dhcp = [string]$i4.Dhcp }
        $ips = @(Get-NetIPAddress -InterfaceIndex $idx -AddressFamily IPv4 -ErrorAction SilentlyContinue | ForEach-Object { $_.IPAddress + '/' + $_.PrefixLength })
        $dns = @(Get-DnsList $idx 'IPv4')
        $dnsText = '无'
        if ($dns.Count -gt 0) { $dnsText = ($dns -join ', ') }
        $lines += ('以太网 {0}: {1}, DHCP={2}, IP={3}, DNS={4}' -f $eth.Name, $eth.Status, $dhcp, ($ips -join ', '), $dnsText)
    }
    if ($wlan) {
        $ips = @(Get-NetIPAddress -InterfaceIndex $wlan.ifIndex -AddressFamily IPv4 -ErrorAction SilentlyContinue | ForEach-Object { $_.IPAddress + '/' + $_.PrefixLength })
        $dns = @(Get-DnsList $wlan.ifIndex 'IPv4')
        $dnsText = '无'
        if ($dns.Count -gt 0) { $dnsText = ($dns -join ', ') }
        $lines += ('WLAN {0}: {1}, IP={2}, DNS={3}' -f $wlan.Name, $wlan.Status, ($ips -join ', '), $dnsText)
    }
    $def4 = @(Get-NetRoute -AddressFamily IPv4 -DestinationPrefix '0.0.0.0/0' -ErrorAction SilentlyContinue | ForEach-Object { $_.InterfaceAlias + ' -> ' + $_.NextHop })
    $lines += ('IPv4 默认路由: ' + ($def4 -join ' | '))
    $pol = Get-ItemProperty -Path $DnsPolicyKey -Name $DnsPolicyName -ErrorAction SilentlyContinue
    $polText = '未设置'
    if ($null -ne $pol) { $polText = [string]$pol.$DnsPolicyName }
    $lines += ('DisableSmartNameResolution: ' + $polText)
    $rules = @(Get-NetFirewallRule -Name $FwRuleUdp, $FwRuleTcp -ErrorAction SilentlyContinue | ForEach-Object { $_.Name })
    $ruleText = '无'
    if ($rules.Count -gt 0) { $ruleText = ($rules -join ', ') }
    $lines += ('DNS 防火墙拦截规则: ' + $ruleText)
    return $lines
}

if (-not (Test-Admin)) {
    if ($Mode -eq 'Gui') {
        try {
            $argList = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $PSCommandPath)
            Start-Process -FilePath 'powershell.exe' -Verb RunAs -ArgumentList $argList | Out-Null
            exit 0
        } catch {
            try {
                Add-Type -AssemblyName System.Windows.Forms -ErrorAction SilentlyContinue
                [void][System.Windows.Forms.MessageBox]::Show(('需要管理员权限: ' + $_.Exception.Message), '刷机模式')
            } catch {}
            exit 1
        }
    } else {
        Write-Output 'ERROR: administrator rights required. Use flash-mode.cmd for the GUI.'
        exit 1
    }
}

if ($Mode -eq 'Status') {
    $lines = Get-StatusText
    foreach ($l in $lines) { Write-Log $l }
    return
}
if ($Mode -eq 'On') {
    Enable-FlashMode
    return
}
if ($Mode -eq 'Off') {
    Disable-FlashMode
    return
}
if ($Mode -eq 'ResetDefault') {
    Reset-DefaultNetwork
    return
}

# ------------------------- GUI -------------------------
Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing
[System.Windows.Forms.Application]::EnableVisualStyles()

$form = New-Object System.Windows.Forms.Form
$form.Text = '刷机模式开关'
$form.StartPosition = 'CenterScreen'
$form.ClientSize = New-Object System.Drawing.Size(660, 530)
$form.MinimumSize = New-Object System.Drawing.Size(660, 530)
try { $form.Font = New-Object System.Drawing.Font('Microsoft YaHei UI', 10) } catch {}

$script:UiStatus = New-Object System.Windows.Forms.Label
$script:UiStatus.Location = New-Object System.Drawing.Point(16, 16)
$script:UiStatus.Size = New-Object System.Drawing.Size(628, 28)
$script:UiStatus.Font = New-Object System.Drawing.Font('Microsoft YaHei UI', 12, [System.Drawing.FontStyle]::Bold)
$script:UiStatus.Text = '刷机模式：读取中...'

$script:UiInfo = New-Object System.Windows.Forms.Label
$script:UiInfo.Location = New-Object System.Drawing.Point(16, 50)
$script:UiInfo.Size = New-Object System.Drawing.Size(628, 104)
$script:UiInfo.Text = ''

$script:UiToggle = New-Object System.Windows.Forms.Button
$script:UiToggle.Location = New-Object System.Drawing.Point(16, 160)
$script:UiToggle.Size = New-Object System.Drawing.Size(628, 56)
$script:UiToggle.Text = '开启刷机模式'

$script:UiReset = New-Object System.Windows.Forms.Button
$script:UiReset.Location = New-Object System.Drawing.Point(16, 228)
$script:UiReset.Size = New-Object System.Drawing.Size(306, 34)
$script:UiReset.Text = '恢复普通网络（DHCP / 自动 DNS）'

$script:UiRefresh = New-Object System.Windows.Forms.Button
$script:UiRefresh.Location = New-Object System.Drawing.Point(338, 228)
$script:UiRefresh.Size = New-Object System.Drawing.Size(306, 34)
$script:UiRefresh.Text = '刷新状态'

$script:UiLog = New-Object System.Windows.Forms.TextBox
$script:UiLog.Location = New-Object System.Drawing.Point(16, 274)
$script:UiLog.Size = New-Object System.Drawing.Size(628, 240)
$script:UiLog.Multiline = $true
$script:UiLog.ReadOnly = $true
$script:UiLog.ScrollBars = [System.Windows.Forms.ScrollBars]::Vertical
try { $script:UiLog.Font = New-Object System.Drawing.Font('Consolas', 9) } catch {}
$script:UiLog.Text = '就绪。开启后：以太网设为 192.168.1.50/24、无网关、无 DNS、禁止抢默认路由；WLAN DNS 切到公共 DNS；屏蔽以太网 DNS 请求。关闭会恢复进入前的配置。'

$form.Controls.AddRange(@($script:UiStatus, $script:UiInfo, $script:UiToggle, $script:UiReset, $script:UiRefresh, $script:UiLog))

$script:UpdateFlashUi = {
    $state = $null
    if (Test-Path $StateFile) {
        try { $state = Get-Content -Path $StateFile -Raw -Encoding UTF8 | ConvertFrom-Json } catch { $state = $null }
    }
    $on = ($state -and $state.enabled -eq $true)
    $lines = @(Get-StatusText)
    $script:UiStatus.Text = $lines[0]
    if ($lines.Count -gt 1) { $script:UiInfo.Text = ($lines[1..($lines.Count - 1)] -join [Environment]::NewLine) }
    if ($on) {
        $script:UiToggle.Text = '关闭刷机模式（恢复到进入前的网卡设置）'
    } else {
        $script:UiToggle.Text = '开启刷机模式（屏蔽以太网 DNS / 抢路由 / 抢 DNS）'
    }
}

& $script:UpdateFlashUi

$script:UiToggle.Add_Click({
    $script:UiToggle.Enabled = $false
    $script:UiReset.Enabled = $false
    $script:UiRefresh.Enabled = $false
    $script:UiLog.Text = '处理中，请稍候...'
    try {
        $script:OutputLines.Clear()
        $state = $null
        if (Test-Path $StateFile) {
            try { $state = Get-Content -Path $StateFile -Raw -Encoding UTF8 | ConvertFrom-Json } catch { $state = $null }
        }
        if ($state -and $state.enabled -eq $true) { Disable-FlashMode } else { Enable-FlashMode }
        $script:UiLog.Text = ($script:OutputLines | Select-Object -Last 120) -join [Environment]::NewLine
        & $script:UpdateFlashUi
    } catch {
        [void][System.Windows.Forms.MessageBox]::Show(('操作失败: ' + $_.Exception.Message), '刷机模式', 'OK', 'Error')
    } finally {
        $script:UiToggle.Enabled = $true
        $script:UiReset.Enabled = $true
        $script:UiRefresh.Enabled = $true
    }
})

$script:UiRefresh.Add_Click({
    $script:OutputLines.Clear()
    $lines = @(Get-StatusText)
    foreach ($l in $lines) { [void]$script:OutputLines.Add($l) }
    $script:UiLog.Text = ($script:OutputLines -join [Environment]::NewLine)
    & $script:UpdateFlashUi
})

$script:UiReset.Add_Click({
    $r = [System.Windows.Forms.MessageBox]::Show('确认把以太网恢复为 DHCP、WLAN DNS 恢复自动，并移除所有刷机模式改动？', '恢复普通网络', 'YesNo', 'Question')
    if ($r -ne [System.Windows.Forms.DialogResult]::Yes) { return }
    $script:UiToggle.Enabled = $false
    $script:UiReset.Enabled = $false
    $script:UiRefresh.Enabled = $false
    try {
        $script:OutputLines.Clear()
        Reset-DefaultNetwork
        $script:UiLog.Text = ($script:OutputLines | Select-Object -Last 120) -join [Environment]::NewLine
        & $script:UpdateFlashUi
    } catch {
        [void][System.Windows.Forms.MessageBox]::Show(('操作失败: ' + $_.Exception.Message), '刷机模式', 'OK', 'Error')
    } finally {
        $script:UiToggle.Enabled = $true
        $script:UiReset.Enabled = $true
        $script:UiRefresh.Enabled = $true
    }
})

[void][System.Windows.Forms.Application]::Run($form)
