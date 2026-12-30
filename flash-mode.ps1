#Requires -Version 5.1
<#
  flash-mode.ps1 - 刷机模式开关 v2.1（便携版：图形界面 + 命令行）

  用途：
    电脑用网线直连要刷机的设备（光猫/路由器，自带 DHCP，地址常为 192.168.1.1）时，
    隔离有线口，避免它抢走默认网关 / DNS 导致 Wi-Fi 断网；刷完一键恢复正常。

  开启（On）：
    1. 以太网设为静态 192.168.1.50/24，无网关、无 DNS
    2. 以太网 忽略默认路由、跃点数 500、IPv6 关闭 RA/DHCPv6
    3. 防火墙阻止以太网口发出 DNS(53)
    4. Wi-Fi 的 DNS 临时换成公共 DNS（IP/网关不动，Wi-Fi 继续上网）
    5. 系统策略 DisableSmartNameResolution=1

  关闭 / 一键恢复（Off / Reset）——幂等，不依赖历史记录：
    1. 删除所有刷机模式防火墙规则（含旧版遗留）
    2. 删除 DisableSmartNameResolution 策略
    3. 以太网恢复 DHCP / 自动 DNS / 自动跃点 / 不忽略默认路由 / IPv6 自动
    4. Wi-Fi DNS 恢复自动获取
    5. 刷新 DNS 缓存并等待 DHCP 拿回地址

  便携特性：
    - 不写系统目录、不装任何组件，整个文件夹可放在 U 盘 / 任意路径直接运行
    - 状态与日志（flash-mode-state.json / flash-mode.log）写在脚本同目录；
      若目录只读，自动退到 %LOCALAPPDATA%\FlashMode（或 %TEMP%\FlashMode）
    - 仅依赖 Windows 10/11 自带的 Windows PowerShell 5.1

  用法：
    双击 flash-mode.cmd 打开图形界面（自动请求管理员权限）
    命令行：powershell -NoProfile -STA -ExecutionPolicy Bypass -File flash-mode.ps1 -Mode Status|On|Off|Reset
            -DataDir <目录> 可指定状态/日志目录；-Version 打印版本
#>
param(
    [ValidateSet('Gui', 'Status', 'On', 'Off', 'Reset')]
    [string]$Mode = 'Gui',
    [string]$EthernetAlias = '',
    [string]$WifiAlias = '',
    [string]$StaticIp = '192.168.1.50',
    [int]$PrefixLength = 24,
    [int]$FlashMetric = 500,
    [string]$WifiDns1 = '223.5.5.5',
    [string]$WifiDns2 = '119.29.29.29',
    [string]$DataDir = '',
    [switch]$Version
)

$ErrorActionPreference = 'SilentlyContinue'
$ScriptVersion = '2.1-portable'
$ScriptDir = if ($PSScriptRoot) { $PSScriptRoot } elseif ($MyInvocation.MyCommand.Path) { Split-Path -Parent $MyInvocation.MyCommand.Path } else { (Get-Location).Path }
$StateFile = $null
$LogFile = $null

function Initialize-DataDir {
    # 便携：状态/日志优先放脚本同目录；目录不可写（只读 U 盘/受限目录）时退到用户目录
    $candidates = @()
    if ($DataDir) { $candidates += $DataDir }
    if ($env:FLASHMODE_DATA) { $candidates += $env:FLASHMODE_DATA }
    $candidates += $ScriptDir
    if ($env:LOCALAPPDATA) { $candidates += (Join-Path $env:LOCALAPPDATA 'FlashMode') }
    if ($env:TEMP) { $candidates += (Join-Path $env:TEMP 'FlashMode') }
    foreach ($d in $candidates) {
        try {
            if (-not (Test-Path -LiteralPath $d)) { New-Item -ItemType Directory -Path $d -Force -ErrorAction Stop | Out-Null }
            $probe = Join-Path $d ('.write-test-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
            [IO.File]::WriteAllText($probe, 'ok')
            Remove-Item -LiteralPath $probe -Force -ErrorAction SilentlyContinue
            return $d
        } catch { }
    }
    return $ScriptDir
}

$DataDirResolved = Initialize-DataDir
$StateFile = Join-Path $DataDirResolved 'flash-mode-state.json'
$LogFile = Join-Path $DataDirResolved 'flash-mode.log'
# 日志超过 256KB 时只保留最近 200 行
try {
    if ((Test-Path -LiteralPath $LogFile) -and ((Get-Item -LiteralPath $LogFile).Length -gt 262144)) {
        $tail = @(Get-Content -LiteralPath $LogFile -Tail 200 -Encoding UTF8)
        Set-Content -LiteralPath $LogFile -Value $tail -Encoding UTF8
    }
} catch { }
$DnsPolicyKey = 'HKLM:\SOFTWARE\Policies\Microsoft\Windows NT\DNSClient'
$DnsPolicyName = 'DisableSmartNameResolution'
$FwRules = @(
    'FlashModeBlockDNS-Ethernet-UDP',
    'FlashModeBlockDNS-Ethernet-TCP',
    'FlashMode-Block-DHCP-In',
    'FlashMode-Block-DHCP-Out'
)
$script:GuiLog = $null
$script:IsGui = $false

function Write-Log {
    param([string]$Message)
    $line = '[{0}] {1}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $Message
    try { Add-Content -LiteralPath $LogFile -Value $line -Encoding UTF8 } catch { }
    if ($script:GuiLog) { [void]$script:GuiLog.Add($line) }
    if (-not $script:IsGui) { Write-Output $line }
}

function Test-Admin {
    $id = [Security.Principal.WindowsIdentity]::GetCurrent()
    $p = New-Object Security.Principal.WindowsPrincipal($id)
    return $p.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

function Get-MaskFromPrefix {
    param([int]$Prefix)
    [uint64]$pow = [math]::Pow(2, 32) - [math]::Pow(2, (32 - $Prefix))
    [uint32]$val = [uint32]$pow
    $b = [BitConverter]::GetBytes($val)
    return ('{0}.{1}.{2}.{3}' -f $b[3], $b[2], $b[1], $b[0])
}

function Get-EthAdapter {
    if ($EthernetAlias) { return Get-NetAdapter -Name $EthernetAlias -ErrorAction SilentlyContinue }
    $all = @(Get-NetAdapter -ErrorAction SilentlyContinue | Where-Object {
        $_.Virtual -eq $false -and $_.Status -ne 'Not Present' -and
        $_.PhysicalMediaType -eq '802.3' -and $_.Name -notmatch 'WLAN|Wi-Fi|WiFi'
    })
    if ($all.Count -eq 0) {
        $all = @(Get-NetAdapter -ErrorAction SilentlyContinue | Where-Object {
            $_.Status -ne 'Not Present' -and $_.InterfaceDescription -match 'Realtek Gaming 2\.5GbE|Ethernet|GbE|PCIe'
        })
    }
    if ($all.Count -eq 0) { return $null }
    $up = @($all | Where-Object { $_.Status -eq 'Up' })
    if ($up.Count -ge 1) { return $up[0] }
    return $all[0]
}

function Get-WifiAdapter {
    if ($WifiAlias) { return Get-NetAdapter -Name $WifiAlias -ErrorAction SilentlyContinue }
    $all = @(Get-NetAdapter -ErrorAction SilentlyContinue | Where-Object { $_.Status -eq 'Up' })
    $w = @($all | Where-Object { $_.Name -match 'WLAN|Wi-Fi|WiFi' -or $_.PhysicalMediaType -eq 'Native 802.11' -or $_.InterfaceDescription -match 'Wi-Fi|Wireless|FastConnect' })
    if ($w.Count -ge 1) { return $w[0] }
    return $null
}

function Get-DnsList {
    param([int]$IfIndex, [string]$Family = 'IPv4')
    $r = Get-DnsClientServerAddress -InterfaceIndex $IfIndex -AddressFamily $Family -ErrorAction SilentlyContinue
    if (-not $r) { return @() }
    return @($r.ServerAddresses | Where-Object { $_ })
}

function Get-FlashFirewallRules {
    return @(Get-NetFirewallRule -ErrorAction SilentlyContinue | Where-Object {
        $_.Name -in $FwRules -or $_.Name -like 'FlashMode*' -or $_.DisplayName -like 'Flash Mode*' -or $_.DisplayName -like 'FlashMode*'
    })
}

function Get-DnsPolicyValue {
    $p = Get-ItemProperty -Path $DnsPolicyKey -Name $DnsPolicyName -ErrorAction SilentlyContinue
    if ($null -eq $p) { return $null }
    return [int]$p.$DnsPolicyName
}

function Get-Snapshot {
    $eth = Get-EthAdapter
    $wifi = Get-WifiAdapter
    $snap = [ordered]@{
        Eth = $null; Wifi = $null; Rules = @(); DnsPolicy = $null
        DefRoutes = @(); Active = $false; ActiveReasons = @()
        RouteToDevice = ''; InternetOut = ''
    }
    if ($eth) {
        $idx = [int]$eth.ifIndex
        $i4 = Get-NetIPInterface -InterfaceIndex $idx -AddressFamily IPv4 -ErrorAction SilentlyContinue
        $i6 = Get-NetIPInterface -InterfaceIndex $idx -AddressFamily IPv6 -ErrorAction SilentlyContinue
        $ips4 = @(Get-NetIPAddress -InterfaceIndex $idx -AddressFamily IPv4 -ErrorAction SilentlyContinue | Where-Object { $_.IPAddress -notlike '169.254.*' })
        $ips6 = @(Get-NetIPAddress -InterfaceIndex $idx -AddressFamily IPv6 -ErrorAction SilentlyContinue | Where-Object { $_.IPAddress -notlike 'fe80*' })
        $snap.Eth = [pscustomobject]@{
            Name = $eth.Name; Status = [string]$eth.Status; Speed = [string]$eth.LinkSpeed; Index = $idx
            Dhcp = if ($i4) { [string]$i4.Dhcp } else { '?' }
            Ip4 = if ($ips4.Count) { ($ips4 | ForEach-Object { '{0}/{1}' -f $_.IPAddress, $_.PrefixLength }) -join ', ' } else { '无' }
            Metric = if ($i4) { [int]$i4.InterfaceMetric } else { 0 }
            AutoMetric = if ($i4) { [string]$i4.AutomaticMetric } else { '?' }
            Ignore4 = if ($i4) { [string]$i4.IgnoreDefaultRoutes } else { '?' }
            Ignore6 = if ($i6) { [string]$i6.IgnoreDefaultRoutes } else { '?' }
            V6Dhcp = if ($i6) { [string]$i6.Dhcp } else { '?' }
            V6Ra = if ($i6) { [string]$i6.RouterDiscovery } else { '?' }
            V6Metric = if ($i6) { [int]$i6.InterfaceMetric } else { 0 }
            V6AutoMetric = if ($i6) { [string]$i6.AutomaticMetric } else { '?' }
            Dns = (Get-DnsList $idx 'IPv4')
            V6AddrCount = $ips6.Count
        }
    }
    if ($wifi) {
        $widx = [int]$wifi.ifIndex
        $wips = @(Get-NetIPAddress -InterfaceIndex $widx -AddressFamily IPv4 -ErrorAction SilentlyContinue | Where-Object { $_.IPAddress -notlike '169.254.*' })
        $wi4 = Get-NetIPInterface -InterfaceIndex $widx -AddressFamily IPv4 -ErrorAction SilentlyContinue
        $snap.Wifi = [pscustomobject]@{
            Name = $wifi.Name; Status = [string]$wifi.Status; Speed = [string]$wifi.LinkSpeed; Index = $widx
            Ip4 = if ($wips.Count) { ($wips | ForEach-Object { '{0}/{1}' -f $_.IPAddress, $_.PrefixLength }) -join ', ' } else { '无' }
            Dhcp = if ($wi4) { [string]$wi4.Dhcp } else { '?' }
            Dns = (Get-DnsList $widx 'IPv4')
        }
    }
    $snap.DefRoutes = @(Get-NetRoute -AddressFamily IPv4 -DestinationPrefix '0.0.0.0/0' -ErrorAction SilentlyContinue |
        ForEach-Object { '{0} -> {1} (跃点{2})' -f $_.InterfaceAlias, $_.NextHop, $_.InterfaceMetric })
    $snap.Rules = Get-FlashFirewallRules
    $snap.DnsPolicy = Get-DnsPolicyValue

    $reasons = @()
    if ($snap.Eth) {
        if ($snap.Eth.Ignore4 -eq 'Enabled') { $reasons += '以太网忽略默认路由' }
        if ($snap.Eth.Ignore6 -eq 'Enabled') { $reasons += '以太网 IPv6 忽略默认路由' }
        if ($snap.Eth.AutoMetric -eq 'Disabled') { $reasons += ('以太网手动跃点 {0}' -f $snap.Eth.Metric) }
        if ($snap.Eth.V6Dhcp -eq 'Disabled') { $reasons += '以太网 IPv6 DHCP 关闭' }
        if ($snap.Eth.V6Ra -eq 'Disabled') { $reasons += '以太网 IPv6 RA 关闭' }
    }
    if ($snap.Rules.Count -gt 0) { $reasons += ('防火墙 DNS 规则 {0} 条' -f $snap.Rules.Count) }
    if ($snap.DnsPolicy -eq 1) { $reasons += 'DisableSmartNameResolution=1' }
    $snap.ActiveReasons = $reasons
    $snap.Active = ($reasons.Count -gt 0)

    try {
        $isStaticMode = ($snap.Eth -and $snap.Eth.Dhcp -eq 'Disabled')
        $targetIp = if ($isStaticMode) { $StaticIp } else { '192.168.1.1' }
        $r = @(Find-NetRoute -RemoteIPAddress $targetIp -ErrorAction SilentlyContinue)
        if ($isStaticMode) {
            $snap.RouteToDevice = '{0} → 直连（以太网 {1}）' -f $targetIp, $snap.Eth.Ip4
        } else {
            $rt = $r | Where-Object { $_.PSObject.Properties['DestinationPrefix'] -and $_.DestinationPrefix } | Select-Object -First 1
            if ($rt) { $snap.RouteToDevice = '{0} → {1} via {2}' -f $targetIp, $rt.InterfaceAlias, $rt.NextHop } else { $snap.RouteToDevice = '未知' }
        }
    } catch { $snap.RouteToDevice = '未知' }
    try {
        $ri = @(Find-NetRoute -RemoteIPAddress '223.5.5.5' -ErrorAction SilentlyContinue)
        $rt2 = $ri | Where-Object { $_.PSObject.Properties['DestinationPrefix'] -and $_.DestinationPrefix } | Select-Object -First 1
        if ($rt2) { $snap.InternetOut = '{0} via {1}' -f $rt2.InterfaceAlias, $rt2.NextHop } else { $snap.InternetOut = '无默认路由' }
    } catch { $snap.InternetOut = '未知' }
    return $snap
}

function Get-StatusLines {
    $s = Get-Snapshot
    $lines = @()
    $lines += ('版本: flash-mode v{0}（便携版） | 数据目录: {1}' -f $ScriptVersion, $DataDirResolved)
    $state = $null
    if (Test-Path -LiteralPath $StateFile) {
        try { $state = Get-Content -LiteralPath $StateFile -Raw -Encoding UTF8 | ConvertFrom-Json } catch { $state = $null }
    }
    if ($s.Active) {
        $lines += '状态: 刷机模式已开启 / 检测到残留设置'
    } else {
        $lines += '状态: 正常模式（刷机模式未开启）'
    }
    if ($s.Eth) {
        $e = $s.Eth
        $metricText = if ($e.AutoMetric -eq 'Enabled') { '{0}（自动）' -f $e.Metric } else { '{0}（手动）' -f $e.Metric }
        $lines += ('以太网 [{0}] {1} {2} | IP {3}（DHCP {4}）| 跃点 {5} | 忽略默认路由 IPv4={6} IPv6={7} | IPv6 DHCP={8} RA={9}' -f `
            $e.Name, $e.Status, $e.Speed, $e.Ip4, $e.Dhcp, $metricText, $e.Ignore4, $e.Ignore6, $e.V6Dhcp, $e.V6Ra)
    } else {
        $lines += '以太网: 未找到有线网卡'
    }
    if ($s.Wifi) {
        $w = $s.Wifi
        $wdns = if ($w.Dns.Count) { $w.Dns -join ', ' } else { '无' }
        $lines += ('Wi-Fi [{0}] {1} {2} | IP {3} | DNS {4}' -f $w.Name, $w.Status, $w.Speed, $w.Ip4, $wdns)
    } else {
        $lines += 'Wi-Fi: 未连接'
    }
    $defText = if ($s.DefRoutes.Count) { $s.DefRoutes -join '  |  ' } else { '无' }
    $lines += ('默认路由: ' + $defText)
    $lines += ('上网出口: ' + $s.InternetOut + '    |    ' + $s.RouteToDevice)
    $lines += ('防火墙 DNS 拦截规则: ' + $(if ($s.Rules.Count) { ($s.Rules | ForEach-Object { $_.DisplayName }) -join '; ' } else { '无' }))
    $lines += ('系统策略 DisableSmartNameResolution: ' + $(if ($null -eq $s.DnsPolicy) { '未设置' } else { [string]$s.DnsPolicy }))
    if ($state) {
        $lines += ('状态记录: enabled={0}, 时间={1}' -f $state.enabled, $state.savedAt)
    }
    return $lines
}

function Remove-FlashFirewallRules {
    $removed = 0
    foreach ($r in (Get-FlashFirewallRules)) {
        try { Remove-NetFirewallRule -Name $r.Name -ErrorAction Stop; $removed++ } catch { }
    }
    $names = @('FlashModeBlockDNS-Ethernet-UDP', 'FlashModeBlockDNS-Ethernet-TCP', 'FlashMode-Block-DHCP-In', 'FlashMode-Block-DHCP-Out')
    foreach ($n in $names) {
        $exists = Get-NetFirewallRule -Name $n -ErrorAction SilentlyContinue
        if ($exists) { try { Remove-NetFirewallRule -Name $n -ErrorAction Stop; $removed++ } catch { } }
    }
    return $removed
}

function Invoke-FlashOn {
    $eth = Get-EthAdapter
    if (-not $eth) { throw '未找到有线网卡' }
    $wifi = Get-WifiAdapter
    $idx = [int]$eth.ifIndex
    $name = [string]$eth.Name
    $mask = Get-MaskFromPrefix -Prefix $PrefixLength
    Write-Log ('开始开启刷机模式：以太网=[{0}] idx={1}，Wi-Fi=[{2}]' -f $name, $idx, $(if ($wifi) { $wifi.Name } else { '无' }))

    # 保存进入前的状态（仅作记录）
    $snap = Get-Snapshot
    $state = [ordered]@{
        enabled = $true
        savedAt = (Get-Date).ToString('yyyy-MM-dd HH:mm:ss')
        ethernetAlias = $name
        wifiAlias = if ($wifi) { [string]$wifi.Name } else { '' }
        before = [ordered]@{
            ethDhcp = $snap.Eth.Dhcp
            ethIp = $snap.Eth.Ip4
            ethMetric = $snap.Eth.Metric
            ethAutoMetric = $snap.Eth.AutoMetric
            wifiDns = if ($snap.Wifi) { @($snap.Wifi.Dns) } else { @() }
            dnsPolicy = $snap.DnsPolicy
        }
    }
    try { ($state | ConvertTo-Json -Depth 6) | Set-Content -LiteralPath $StateFile -Encoding UTF8 } catch { }

    Remove-FlashFirewallRules | Out-Null

    # 1. 静态 IP，无网关、无 DNS
    & netsh.exe interface ipv4 set address "name=$name" source=static address=$StaticIp mask=$mask gateway=none 2>&1 | Out-Null
    & netsh.exe interface ipv4 set dnsservers "name=$name" source=static address=none 2>&1 | Out-Null
    & netsh.exe interface ipv6 set dnsservers "name=$name" source=static address=none 2>&1 | Out-Null
    Start-Sleep -Milliseconds 500
    $ipNow = @(Get-NetIPAddress -InterfaceIndex $idx -AddressFamily IPv4 -ErrorAction SilentlyContinue | Where-Object { $_.IPAddress -eq $StaticIp })
    if ($ipNow.Count -eq 0) {
        & netsh.exe interface ipv4 set address "name=$name" source=static address=$StaticIp mask=$mask 2>&1 | Out-Null
        Start-Sleep -Milliseconds 500
    }
    Write-Log ('以太网设为静态 {0}/{1}，无网关、无 DNS' -f $StaticIp, $PrefixLength)

    # 2. 忽略默认路由 + 高跃点 + IPv6 关闭 RA/DHCPv6
    & netsh.exe interface ipv4 set interface "interface=$idx" ignoredefaultroutes=enabled metric=$FlashMetric 2>&1 | Out-Null
    & netsh.exe interface ipv6 set interface "interface=$idx" ignoredefaultroutes=enabled metric=$FlashMetric routerdiscovery=disabled 2>&1 | Out-Null
    & netsh.exe interface ipv4 delete route "0.0.0.0/0" "interface=$idx" 2>&1 | Out-Null
    try { Set-NetIPInterface -InterfaceIndex $idx -AddressFamily IPv6 -Dhcp Disabled -ErrorAction SilentlyContinue } catch { }
    Write-Log ('以太网已隔离：忽略默认路由、跃点 {0}、IPv6 RA/DHCPv6 关闭' -f $FlashMetric)

    # 3. 防火墙拦截以太网口 DNS(53)
    $fwOk = $false
    try {
        New-NetFirewallRule -Name 'FlashModeBlockDNS-Ethernet-UDP' -DisplayName 'Flash Mode: Block DNS UDP on Ethernet' -Direction Outbound -Action Block -Protocol UDP -RemotePort 53 -InterfaceAlias $name -Profile Any -ErrorAction Stop | Out-Null
        New-NetFirewallRule -Name 'FlashModeBlockDNS-Ethernet-TCP' -DisplayName 'Flash Mode: Block DNS TCP on Ethernet' -Direction Outbound -Action Block -Protocol TCP -RemotePort 53 -InterfaceAlias $name -Profile Any -ErrorAction Stop | Out-Null
        $fwOk = $true
    } catch { Write-Log ('防火墙规则添加失败: ' + $_.Exception.Message) }
    if ($fwOk) { Write-Log '已添加防火墙规则：阻止以太网口发出 DNS(53)' }

    # 4. Wi-Fi DNS 临时换成公共 DNS
    if ($wifi) {
        $wid = [int]$wifi.ifIndex
        Set-DnsClientServerAddress -InterfaceIndex $wid -ServerAddresses @($WifiDns1, $WifiDns2) -ErrorAction SilentlyContinue
        Write-Log ('Wi-Fi DNS 临时设为 {0}, {1}（IP/网关不变）' -f $WifiDns1, $WifiDns2)
    } else {
        Write-Log '当前 Wi-Fi 未连接，跳过 Wi-Fi DNS 设置（注意：此时电脑可能无法上网）'
    }

    # 5. 系统策略
    if (-not (Test-Path $DnsPolicyKey)) { New-Item -Path $DnsPolicyKey -Force | Out-Null }
    Set-ItemProperty -Path $DnsPolicyKey -Name $DnsPolicyName -Type DWord -Value 1
    Write-Log '已设置 DisableSmartNameResolution=1'

    & ipconfig.exe /flushdns 2>&1 | Out-Null
    Start-Sleep -Milliseconds 600
    Write-Log '========== 刷机模式已开启（Wi-Fi 可继续上网）=========='
    return (Get-StatusLines)
}

function Invoke-FlashOff {
    param([switch]$Reset)
    $eth = Get-EthAdapter
    $wifi = Get-WifiAdapter
    Write-Log ('开始恢复正常网络（{0}）...' -f $(if ($Reset) { '一键恢复/清残留' } else { '关闭刷机模式' }))

    # 1. 删除所有刷机模式防火墙规则（新旧名称都删）
    $removed = Remove-FlashFirewallRules
    Write-Log ('已移除刷机模式防火墙规则 {0} 条' -f $removed)

    # 2. 删除 DNSClient 策略
    Remove-ItemProperty -Path $DnsPolicyKey -Name $DnsPolicyName -ErrorAction SilentlyContinue
    Write-Log '已移除 DisableSmartNameResolution 策略'

    # 3. 以太网恢复默认
    if ($eth) {
        $idx = [int]$eth.ifIndex
        $name = [string]$eth.Name
        & netsh.exe interface ipv4 set address "name=$name" source=dhcp 2>&1 | Out-Null
        & netsh.exe interface ipv4 set dnsservers "name=$name" source=dhcp 2>&1 | Out-Null
        & netsh.exe interface ipv6 set dnsservers "name=$name" source=dhcp 2>&1 | Out-Null
        & netsh.exe interface ipv4 set interface "interface=$idx" ignoredefaultroutes=disabled 2>&1 | Out-Null
        & netsh.exe interface ipv6 set interface "interface=$idx" ignoredefaultroutes=disabled routerdiscovery=enabled 2>&1 | Out-Null
        Set-NetIPInterface -InterfaceIndex $idx -AddressFamily IPv4 -Dhcp Enabled -ErrorAction SilentlyContinue
        Set-NetIPInterface -InterfaceIndex $idx -AddressFamily IPv4 -AutomaticMetric Enabled -ErrorAction SilentlyContinue
        Set-NetIPInterface -InterfaceIndex $idx -AddressFamily IPv6 -Dhcp Enabled -ErrorAction SilentlyContinue
        Set-NetIPInterface -InterfaceIndex $idx -AddressFamily IPv6 -AutomaticMetric Enabled -ErrorAction SilentlyContinue
        Write-Log ('以太网 [{0}] 恢复为 DHCP / 自动 DNS / 自动跃点 / IPv6 自动' -f $name)
        # 等待 DHCP 拿回地址
        for ($i = 0; $i -lt 20; $i++) {
            Start-Sleep -Milliseconds 700
            $ip = @(Get-NetIPAddress -InterfaceIndex $idx -AddressFamily IPv4 -ErrorAction SilentlyContinue | Where-Object { $_.IPAddress -notlike '169.254.*' -and $_.PrefixOrigin -ne 'WellKnown' })
            if ($ip.Count -gt 0) { break }
        }
    } else {
        Write-Log '未找到有线网卡，跳过以太网恢复'
    }

    # 4. Wi-Fi DNS 恢复自动
    if ($wifi) {
        Set-DnsClientServerAddress -InterfaceIndex ([int]$wifi.ifIndex) -ResetServerAddresses -ErrorAction SilentlyContinue
        Write-Log ('Wi-Fi [{0}] DNS 已恢复为自动获取' -f $wifi.Name)
    }

    try { Restart-Service Dnscache -Force -ErrorAction Stop } catch { }
    & ipconfig.exe /flushdns 2>&1 | Out-Null
    Start-Sleep -Milliseconds 800

    $state = [ordered]@{ enabled = $false; savedAt = (Get-Date).ToString('yyyy-MM-dd HH:mm:ss'); reset = [bool]$Reset }
    try { ($state | ConvertTo-Json) | Set-Content -LiteralPath $StateFile -Encoding UTF8 } catch { }

    Write-Log '========== 已恢复正常网络 =========='
    return (Get-StatusLines)
}

# ---------------------------------------------------------------- 入口

if ($Version) {
    Write-Output ('flash-mode ' + $ScriptVersion)
    exit 0
}

if ($Mode -ne 'Gui' -and $Mode -ne 'Status' -and -not (Test-Admin)) {
    Write-Output '需要管理员权限：请右键以管理员身份运行，或以 GUI 方式打开。'
    exit 1
}

if ($Mode -eq 'Status') {
    Get-StatusLines | ForEach-Object { Write-Output $_ }
    exit 0
}
if ($Mode -eq 'On') {
    try { Invoke-FlashOn | Out-Null } catch { Write-Log ('执行失败: ' + $_.Exception.Message); exit 1 }
    exit 0
}
if ($Mode -eq 'Off') {
    try { Invoke-FlashOff | Out-Null } catch { Write-Log ('执行失败: ' + $_.Exception.Message); exit 1 }
    exit 0
}
if ($Mode -eq 'Reset') {
    try { Invoke-FlashOff -Reset | Out-Null } catch { Write-Log ('执行失败: ' + $_.Exception.Message); exit 1 }
    exit 0
}

# ---------------------------------------------------------------- GUI

# 隐藏控制台窗口
try {
    Add-Type -Namespace Native -Name Console -MemberDefinition '[DllImport("kernel32.dll")] public static extern IntPtr GetConsoleWindow(); [DllImport("user32.dll")] public static extern bool ShowWindow(IntPtr hWnd, int nCmdShow);' -ErrorAction SilentlyContinue
    $h = [Native.Console]::GetConsoleWindow()
    if ($h -ne [IntPtr]::Zero) { [Native.Console]::ShowWindow($h, 0) | Out-Null }
} catch { }

if (-not (Test-Admin)) {
    try {
        $selfPath = if ($PSCommandPath) { $PSCommandPath } else { $MyInvocation.MyCommand.Path }
        $argList = @('-NoProfile', '-STA', '-ExecutionPolicy', 'Bypass', '-WindowStyle', 'Hidden', '-File', ('"' + $selfPath + '"'), '-Mode', 'Gui')
        if ($DataDir) { $argList += @('-DataDir', ('"' + $DataDir + '"')) }
        Start-Process -FilePath 'powershell.exe' -Verb RunAs -ArgumentList $argList | Out-Null
    } catch {
        try {
            Add-Type -AssemblyName System.Windows.Forms
            [void][System.Windows.Forms.MessageBox]::Show('需要管理员权限：' + $_.Exception.Message, '刷机模式开关')
        } catch { }
    }
    exit 0
}

$script:IsGui = $true
$script:GuiLog = New-Object System.Collections.ArrayList
$script:Busy = $false

Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing
[System.Windows.Forms.Application]::EnableVisualStyles()

$form = New-Object System.Windows.Forms.Form
$form.Text = '刷机模式开关'
$form.StartPosition = 'CenterScreen'
$form.ClientSize = New-Object System.Drawing.Size(680, 580)
$form.MinimumSize = New-Object System.Drawing.Size(680, 580)
$form.MaximumSize = New-Object System.Drawing.Size(900, 760)
$form.BackColor = [System.Drawing.Color]::FromArgb(245, 247, 250)
try { $form.Icon = [System.Drawing.SystemIcons]::Shield } catch { }
try { $form.Font = New-Object System.Drawing.Font('Microsoft YaHei UI', 10) } catch { }

$panelTop = New-Object System.Windows.Forms.Panel
$panelTop.Location = New-Object System.Drawing.Point(14, 12)
$panelTop.Size = New-Object System.Drawing.Size(650, 74)
$panelTop.BackColor = [System.Drawing.Color]::White
$panelTop.BorderStyle = [System.Windows.Forms.BorderStyle]::FixedSingle

$lblStatus = New-Object System.Windows.Forms.Label
$lblStatus.Location = New-Object System.Drawing.Point(16, 10)
$lblStatus.Size = New-Object System.Drawing.Size(618, 30)
try { $lblStatus.Font = New-Object System.Drawing.Font('Microsoft YaHei UI', 15, [System.Drawing.FontStyle]::Bold) } catch { }
$lblStatus.BackColor = [System.Drawing.Color]::Transparent
$lblStatus.Text = '读取中...'

$lblSub = New-Object System.Windows.Forms.Label
$lblSub.Location = New-Object System.Drawing.Point(17, 43)
$lblSub.Size = New-Object System.Drawing.Size(618, 22)
$lblSub.ForeColor = [System.Drawing.Color]::FromArgb(95, 105, 115)
$lblSub.Text = '正在检测当前网络配置...'
$panelTop.Controls.AddRange(@($lblStatus, $lblSub))

$txtInfo = New-Object System.Windows.Forms.TextBox
$txtInfo.Location = New-Object System.Drawing.Point(14, 96)
$txtInfo.Size = New-Object System.Drawing.Size(650, 126)
$txtInfo.Multiline = $true
$txtInfo.ReadOnly = $true
$txtInfo.BackColor = [System.Drawing.Color]::White
$txtInfo.BorderStyle = [System.Windows.Forms.BorderStyle]::FixedSingle
$txtInfo.ScrollBars = [System.Windows.Forms.ScrollBars]::Vertical
try { $txtInfo.Font = New-Object System.Drawing.Font('Microsoft YaHei UI', 9.5) } catch { }

$btnToggle = New-Object System.Windows.Forms.Button
$btnToggle.Location = New-Object System.Drawing.Point(14, 232)
$btnToggle.Size = New-Object System.Drawing.Size(650, 54)
$btnToggle.FlatStyle = [System.Windows.Forms.FlatStyle]::Flat
$btnToggle.FlatAppearance.BorderSize = 0
$btnToggle.BackColor = [System.Drawing.Color]::FromArgb(34, 132, 255)
$btnToggle.ForeColor = [System.Drawing.Color]::White
try { $btnToggle.Font = New-Object System.Drawing.Font('Microsoft YaHei UI', 12, [System.Drawing.FontStyle]::Bold) } catch { }
$btnToggle.Text = '开启刷机模式'
$btnToggle.Cursor = [System.Windows.Forms.Cursors]::Hand

$btnReset = New-Object System.Windows.Forms.Button
$btnReset.Location = New-Object System.Drawing.Point(14, 294)
$btnReset.Size = New-Object System.Drawing.Size(392, 36)
$btnReset.Text = '一键恢复正常网络（清除所有残留设置）'
$btnReset.BackColor = [System.Drawing.Color]::FromArgb(238, 241, 245)
$btnReset.FlatStyle = [System.Windows.Forms.FlatStyle]::Flat
$btnReset.FlatAppearance.BorderColor = [System.Drawing.Color]::FromArgb(200, 208, 218)
$btnReset.ForeColor = [System.Drawing.Color]::FromArgb(45, 55, 65)

$btnRefresh = New-Object System.Windows.Forms.Button
$btnRefresh.Location = New-Object System.Drawing.Point(416, 294)
$btnRefresh.Size = New-Object System.Drawing.Size(248, 36)
$btnRefresh.Text = '刷新状态'
$btnRefresh.BackColor = [System.Drawing.Color]::FromArgb(238, 241, 245)
$btnRefresh.FlatStyle = [System.Windows.Forms.FlatStyle]::Flat
$btnRefresh.FlatAppearance.BorderColor = [System.Drawing.Color]::FromArgb(200, 208, 218)
$btnRefresh.ForeColor = [System.Drawing.Color]::FromArgb(45, 55, 65)

$lblLogTitle = New-Object System.Windows.Forms.Label
$lblLogTitle.Location = New-Object System.Drawing.Point(16, 340)
$lblLogTitle.Size = New-Object System.Drawing.Size(200, 20)
$lblLogTitle.Text = '操作日志：'
$lblLogTitle.ForeColor = [System.Drawing.Color]::FromArgb(95, 105, 115)

$txtLog = New-Object System.Windows.Forms.TextBox
$txtLog.Location = New-Object System.Drawing.Point(14, 362)
$txtLog.Size = New-Object System.Drawing.Size(650, 204)
$txtLog.Multiline = $true
$txtLog.ReadOnly = $true
$txtLog.BackColor = [System.Drawing.Color]::FromArgb(252, 253, 254)
$txtLog.BorderStyle = [System.Windows.Forms.BorderStyle]::FixedSingle
$txtLog.ScrollBars = [System.Windows.Forms.ScrollBars]::Vertical
$txtLog.Font = New-Object System.Drawing.Font('Consolas', 9)
$txtLog.Anchor = 'Top, Bottom, Left, Right'
$txtLog.Text = '就绪。' + [Environment]::NewLine + '说明：开启后电脑可继续用 Wi-Fi 上网，网线只用来刷机（192.168.1.50 ↔ 192.168.1.1）；刷完点上面的按钮或“一键恢复正常网络”即可。'

$form.Controls.AddRange(@($panelTop, $txtInfo, $btnToggle, $btnReset, $btnRefresh, $lblLogTitle, $txtLog))

function Update-Ui {
    $lines = @(Get-StatusLines)
    $snap = Get-Snapshot
    if ($snap.Active) {
        $lblStatus.Text = '● 刷机模式：已开启（有线口已隔离）'
        $lblStatus.ForeColor = [System.Drawing.Color]::FromArgb(205, 110, 0)
        $lblSub.Text = '当前原因：' + ($snap.ActiveReasons -join '；')
        $btnToggle.Text = '关闭刷机模式（恢复到正常网络）'
        $btnToggle.BackColor = [System.Drawing.Color]::FromArgb(230, 126, 34)
    } else {
        $lblStatus.Text = '● 正常模式：未开启刷机模式'
        $lblStatus.ForeColor = [System.Drawing.Color]::FromArgb(22, 140, 80)
        $lblSub.Text = '以太网自动获取 IP，优先走有线；需要网线刷机时再点下面的按钮开启'
        $btnToggle.Text = '开启刷机模式（网线隔离，Wi-Fi 继续上网）'
        $btnToggle.BackColor = [System.Drawing.Color]::FromArgb(34, 132, 255)
    }
    $txtInfo.Text = ($lines -join [Environment]::NewLine)
    return $lines
}

function Set-UiBusy {
    param([bool]$Busy)
    $script:Busy = $Busy
    $btnToggle.Enabled = -not $Busy
    $btnReset.Enabled = -not $Busy
    $btnRefresh.Enabled = -not $Busy
    if ($Busy) { $form.Cursor = [System.Windows.Forms.Cursors]::WaitCursor } else { $form.Cursor = [System.Windows.Forms.Cursors]::Default }
}

$btnToggle.Add_Click({
    if ($script:Busy) { return }
    Set-UiBusy $true
    try {
        $script:GuiLog.Clear()
        $snap = Get-Snapshot
        if ($snap.Active) {
            Invoke-FlashOff | Out-Null
        } else {
            Invoke-FlashOn | Out-Null
        }
        $script:GuiLog.Add('')
        [void](Update-Ui)
        if ($script:GuiLog.Count -gt 0) { $txtLog.Text = (($script:GuiLog | Select-Object -Last 100) -join [Environment]::NewLine) }
    } catch {
        [void][System.Windows.Forms.MessageBox]::Show(('操作失败：' + $_.Exception.Message), '刷机模式开关', 'OK', 'Error')
        $script:GuiLog.Add('[ERROR] ' + $_.Exception.Message)
        $txtLog.Text = (($script:GuiLog | Select-Object -Last 100) -join [Environment]::NewLine)
    } finally {
        Set-UiBusy $false
    }
})

$btnReset.Add_Click({
    if ($script:Busy) { return }
    $r = [System.Windows.Forms.MessageBox]::Show('将把以太网恢复为自动获取 IP/DNS、自动跃点，移除刷机模式防火墙规则和策略，并恢复 Wi-Fi DNS 自动。' + [Environment]::NewLine + '继续？', '一键恢复正常网络', 'YesNo', 'Question')
    if ($r -ne [System.Windows.Forms.DialogResult]::Yes) { return }
    Set-UiBusy $true
    try {
        $script:GuiLog.Clear()
        Invoke-FlashOff -Reset | Out-Null
        $script:GuiLog.Add('')
        [void](Update-Ui)
        if ($script:GuiLog.Count -gt 0) { $txtLog.Text = (($script:GuiLog | Select-Object -Last 100) -join [Environment]::NewLine) }
    } catch {
        [void][System.Windows.Forms.MessageBox]::Show(('操作失败：' + $_.Exception.Message), '刷机模式开关', 'OK', 'Error')
    } finally {
        Set-UiBusy $false
    }
})

$btnRefresh.Add_Click({
    if ($script:Busy) { return }
    $lines = @(Update-Ui)
    $txtLog.Text = ($lines -join [Environment]::NewLine)
})

$timer = New-Object System.Windows.Forms.Timer
$timer.Interval = 3000
$timer.Add_Tick({
    if (-not $script:Busy) {
        try { [void](Update-Ui) } catch { }
    }
})
$timer.Start()

$form.Add_Shown({
    $lines = @(Update-Ui)
    $txtLog.Text = ($lines -join [Environment]::NewLine) + [Environment]::NewLine + [Environment]::NewLine + $txtLog.Text
})

[void][System.Windows.Forms.Application]::Run($form)
