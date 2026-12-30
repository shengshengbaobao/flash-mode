# flash-mode（刷机模式开关 · 便携版 v2.1）

Windows 小工具：用网线直连光猫 / 路由器 / 开发板刷机时，**隔离有线口、保留 Wi‑Fi 正常上网**，避免刷机网口抢走默认网关和 DNS；刷完一键恢复，不留下任何残留设置。

> 不安装、不写系统目录、不依赖第三方组件：解压到任意位置或 U 盘，双击 `flash-mode.cmd` 即可运行（Windows 10 / 11 自带的 Windows PowerShell 5.1 即可）。

## 文件

| 文件 | 说明 |
| --- | --- |
| `flash-mode.cmd` | 双击启动图形界面（自动请求管理员权限）；也支持透传命令行参数 |
| `flash-mode.ps1` | 主程序（**UTF-8 with BOM**，编辑时请保留 BOM，否则 PowerShell 5.1 会把中文按 ANSI 解析） |
| `flash-mode-state.json`、`flash-mode.log` | 运行后生成的开关记录与日志（不随仓库提交） |

## 便携特性

- 整个文件夹可放任意路径（含带空格路径）或 U 盘直接运行，不写注册表以外的任何系统位置。
- 状态和日志优先写在脚本同目录；**目录只读时自动回退**到 `%LOCALAPPDATA%\FlashMode`（再不行 `%TEMP%\FlashMode`），界面顶部会显示实际数据目录。
- 可用 `-DataDir <目录>` 或环境变量 `FLASHMODE_DATA` 指定数据目录。
- 日志超过 256 KB 自动截断为最近 200 行，不会无限增长。

## 它做了什么

### 开启刷机模式（On）
1. 自动识别有线网卡（默认第一个物理以太网卡）与当前活动的 Wi‑Fi；
2. 有线网卡设为静态 `192.168.1.50/24`，**不设网关、不设 DNS**；
3. 有线网卡：IPv4/IPv6 忽略默认路由、跃点数 500、IPv6 关闭 RA 与 DHCPv6 → 默认路由始终留在 Wi‑Fi；
4. 防火墙阻止有线口发出 DNS（UDP/TCP 53），防止 DNS 被刷机设备劫持；
5. Wi‑Fi 的 DNS 临时改为 `223.5.5.5`、`119.29.29.29`（IP/网关不动，Wi‑Fi 照常上网）；
6. 设置系统策略 `DisableSmartNameResolution=1`。

### 关闭刷机模式 / 一键恢复正常网络（Off / Reset）
**幂等**，不依赖历史状态文件，即使旧版工具没关干净也能一次清完：
- 删除全部刷机模式防火墙规则（新旧命名都认）；
- 删除 `DisableSmartNameResolution` 策略；
- 以太网恢复 DHCP、自动 DNS、自动跃点、不忽略默认路由、IPv6 自动；
- Wi‑Fi DNS 恢复自动获取；
- 重启 DNS Client 服务并刷新 DNS 缓存，等待 DHCP 重新拿到地址。

## 界面怎么看

- 顶部大字：**绿色 = 正常模式**；**橙色 = 刷机模式已开启 / 检测到残留**（副标题列出具体原因）。
- 信息框：版本、数据目录、以太网与 Wi‑Fi 的 IP / 跃点 / 忽略默认路由 / IPv6 / DNS、默认路由、上网出口、防火墙规则、系统策略。
- 按钮：主按钮（开启 / 关闭刷机模式）、**一键恢复正常网络（清除所有残留设置）**、刷新状态。
- 下方：操作日志。

## 用法

### 图形界面（推荐）
双击 `flash-mode.cmd`，UAC 点「是」，在窗口里点按钮即可。

### 命令行
```powershell
# 查看状态（不需要管理员）
powershell -NoProfile -ExecutionPolicy Bypass -File .\flash-mode.ps1 -Mode Status

# 开启 / 关闭 / 一键恢复（需要管理员 PowerShell）
powershell -NoProfile -ExecutionPolicy Bypass -File .\flash-mode.ps1 -Mode On
powershell -NoProfile -ExecutionPolicy Bypass -File .\flash-mode.ps1 -Mode Off
powershell -NoProfile -ExecutionPolicy Bypass -File .\flash-mode.ps1 -Mode Reset

# 版本
powershell -NoProfile -ExecutionPolicy Bypass -File .\flash-mode.ps1 -Version
```

也可以直接 `flash-mode.cmd -Mode Status`。

### 可选参数

| 参数 | 默认值 | 说明 |
| --- | --- | --- |
| `-EthernetAlias` | 自动识别 | 指定刷机用的有线网卡名（如 `以太网`、`Ethernet`） |
| `-WifiAlias` | 自动识别 | 指定保持上网的 Wi‑Fi 网卡名（如 `WLAN`、`Wi-Fi`） |
| `-StaticIp` / `-PrefixLength` | `192.168.1.50` / `24` | 刷机模式下有线口的静态地址（目标网段不是 `192.168.1.0/24` 时改） |
| `-FlashMetric` | `500` | 刷机模式下有线口的跃点数 |
| `-WifiDns1` / `-WifiDns2` | `223.5.5.5` / `119.29.29.29` | 刷机模式下临时给 Wi‑Fi 用的 DNS |
| `-DataDir` | 脚本同目录 | 状态/日志输出目录 |

## 注意事项

- 开启 / 关闭需要管理员权限；GUI 在非管理员启动时会自动请求 UAC 提权。
- `On` 假定目标设备管理地址是 `192.168.1.1`；其他网段请配合 `-StaticIp`。
- 想让 Wi‑Fi 继续上网，刷机模式下 Wi‑Fi 必须保持连接；若只插网线不开 Wi‑Fi，电脑将无法上网（这是预期行为）。
- 状态文件 `flash-mode-state.json` 只作记录；`Off` / `Reset` 都以「恢复 Windows 默认网络配置」为准，不依赖它。
- 若之前用过旧版工具（如 `flash-mode.ps1` 旧脚本、桌面版），直接运行本版的「一键恢复正常网络」即可清除其残留。

## 更新记录

- **v2.1-portable**：图形界面重做（状态大字、残留原因、实时刷新）；`Off`/`Reset` 改为幂等清残留，不再依赖进入前状态；修复之前“旧版工具有残留关不干净、插网线后 Windows 仍走失效 Wi‑Fi 路由导致上不了网”的问题；识别旧版全部防火墙规则名；状态/日志目录支持只读介质自动回退；日志自动截断；无 Wi‑Fi 场景保存状态不再报错；启动器支持透传命令行参数。
- **v1（12-17）**：初版 `flash-mode.ps1` + `flash-mode.cmd`，仅基础 On / Off / ResetDefault。
