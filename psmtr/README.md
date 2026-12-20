# PsMTR — 现代化网络路由与丢包诊断工具

基于 **PowerShell 5.1 + WPF** 构建的现代化 WinMTR 复刻版，免安装任何外部依赖，双击即可运行。

## 文件说明

| 文件 | 说明 |
| --- | --- |
| `Start-PsMTR.bat` | 双击无黑框启动脚本（自动携带 `-STA -ExecutionPolicy Bypass`） |
| `PsMTR.ps1` | 主程序、异步并发 TTL 探测引擎、反向 DNS 解析、导出报表与配置管理（UTF-8 with BOM） |
| `MainWindow.xaml` | 现代化 WPF 界面布局（顶部控制卡、KPI 汇总条、丢包条表格、底部实时延迟折线图） |
| `config.json` | 自动保存的选项与历史主机列表（已加入 `.gitignore`） |

## 复刻的 WinMTR 全部功能 + 现代增强

- **实时并发路由追踪**：基于 `.NET` 原生 `Ping.SendPingAsync` + `PingOptions(ttl, false)`，首轮即并发探测 `TTL 1..20`（未达终点自动递增至 `Max Hops`），到达终点后自动裁剪后续空跳并标记「终点」。
- **完整 WinMTR 统计列**：`#`、`Hostname`、`IP`（可开关）、`Loss%`（带可视化进度条）、`Sent`、`Recv`、`Best`、`Avrg`、`Wrst`、`Last`，支持真实数值排序。
- **异步反向 DNS（Resolve names）**：后台异步 PTR 查询并缓存，绝不卡顿界面，可随时在工具栏开关切换显示域名/IP。
- **WinMTR 选项对话框**：支持自定义 **探测间隔（Interval）**、**Ping 包大小（32–1472 B）**、**超时时间（Timeout ms）**、**最大跳数（Max Hops）**、**LRU 历史主机数**、**反向域名解析** 与 **独立 IP 列显示**，自动持久化到 `config.json`。
- **四种报告复制/导出**：
  - `复制文本`（WinMTR 经典对齐纯文本表格）
  - `复制 HTML`（带色彩标注的 HTML 表格片段，可直接粘贴到邮件/工单/文档）
  - `导出 TXT`（UTF-8 with BOM）
  - `导出 HTML`（独立美观的网页诊断报告）
- **现代体验增强**：
  - 顶部 6 张实时 KPI 卡片（目标解析 IP、当前跳数、探测轮次、终点丢包率、终点平均/最近延迟、运行时长）
  - 底部纯 WPF `Canvas` **节点延迟趋势图**（蓝线 RTT 波动 + 红竖条丢包标记）
  - 悬停主机名可查看 **ECMP 多路径/负载均衡** 曾出现过的全部 IP
  - 右键菜单：复制 IP、复制主机名、复制整行、打开 CMD 持续 `ping -t`

## 快速启动

直接双击 **`Start-PsMTR.bat`**，或在 PowerShell 5.1 中执行：

```powershell
powershell.exe -NoProfile -STA -ExecutionPolicy Bypass -File .\PsMTR.ps1
```

## 说明

针对 Windows `IcmpSendEcho` 在 `TtlExpired` 响应时常返回 `RoundtripTime = 0` 的特性，程序会自动回退使用高精度 `Stopwatch` 实测往返耗时，以保证中间跳点延迟真实准确。
