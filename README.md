# flash-mode

Windows 刷机模式开关：用网线直连光猫/路由器刷机时，保持笔记本 Wi‑Fi 上网，屏蔽来自刷机网口的 DNS 劫持与默认路由/网关抢占。

## 文件
- `flash-mode.cmd` — 双击启动 GUI 开关（自动请求管理员权限）
- `flash-mode.ps1` — 主脚本（Windows PowerShell 5.1+，**UTF-8 with BOM**；编辑时请保留 BOM，否则 Windows PowerShell 5.1 会把中文按 ANSI 解析而报语法错误）
- `flash-mode-state.json`、`flash-mode.log` — 运行后生成在脚本目录（状态备份与日志，不会被提交到本仓库）

## 功能

### 开启刷机模式（On）
- 自动识别有线网卡（默认 Realtek 2.5GbE / `以太网`）与活动的 Wi‑Fi（`WLAN`）
- 有线网卡设为静态 `192.168.1.50/24`（默认；可用 `-StaticIp`、`-PrefixLength` 修改），**不设网关、不设 DNS**
- 有线网卡：IPv4/IPv6 `ignoredefaultroutes=enabled`，IPv6 路由发现关闭、DHCPv6 关闭，跃点数 500
- Wi‑Fi DNS 设为 `223.5.5.5`、`119.29.29.29`
- 注册表设置 `DisableSmartNameResolution=1`（关闭 Windows 多网卡并发 DNS 解析）
- Windows 防火墙对有线网口阻止出站 DNS（UDP/TCP 53）
- 进入前的网卡配置保存到 `flash-mode-state.json`，用于关闭时还原
- 重启 DNS Client 服务并刷新 DNS 缓存

### 关闭刷机模式（Off）
- 移除防火墙规则
- 恢复 `DisableSmartNameResolution` 原值
- 按 `flash-mode-state.json` 还原进入前的有线网卡 IP/DNS/跃点/IPv6 设置及 Wi‑Fi DNS

### 恢复普通网络（ResetDefault）
- 有线网卡回 DHCP、Wi‑Fi DNS 回自动、移除全部刷机模式改动

## 用法

### GUI（推荐）
双击 `flash-mode.cmd`，在窗口里点击开关按钮即可。

### 命令行
在管理员 PowerShell 中：
```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File .\flash-mode.ps1 -Mode On
powershell -NoProfile -ExecutionPolicy Bypass -File .\flash-mode.ps1 -Mode Status
powershell -NoProfile -ExecutionPolicy Bypass -File .\flash-mode.ps1 -Mode Off
powershell -NoProfile -ExecutionPolicy Bypass -File .\flash-mode.ps1 -Mode ResetDefault
```

可选参数：
- `-EthernetAlias "以太网"`：指定刷机用的有线网卡名
- `-WifiAlias "WLAN"`：指定保持上网的 Wi‑Fi 网卡名
- `-StaticIp 192.168.1.50`、`-PrefixLength 24`：刷机模式下的静态地址（目标不是 `192.168.1.0/24` 时使用）
- `-WifiDns1 223.5.5.5`、`-WifiDns2 119.29.29.29`
- `-FlashMetric 500`

## 注意事项
- 需要管理员权限；`flash-mode.cmd` 会自动 UAC 提权，GUI 也会在非管理员时尝试自提权
- `-Mode Off` 恢复的是**进入刷机模式前**保存的配置；如果当时有线网卡是静态 IP，关闭后也会回到那个静态 IP
- `flash-mode-state.json` 记录进入前配置和 `enabled` 状态；删除它不会改变网卡，但下次 Off 将按 DHCP/自动 恢复
- 如需彻底恢复 Windows 默认网络配置，请使用 `-Mode ResetDefault` 或 GUI 的“恢复普通网络”按钮
- 脚本默认假定目标设备管理地址为 `192.168.1.1`；其他网段请配合 `-StaticIp` 使用
- 已在 Windows 11 + Realtek Gaming 2.5GbE + Qualcomm FastConnect 6900（WLAN）上实测：On 时有线 `192.168.1.50/24`、默认路由在 WLAN、DNS 解析为公网地址；Off 能还原并在 Wi‑Fi 下保持上网
