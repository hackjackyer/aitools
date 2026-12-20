# aitools

Windows PowerShell **5.1 + WPF** 轻量级网络诊断与运维小工具集合，免安装外部依赖，双击即用。

## 工具列表

| 目录 | 工具名称 | 简介 | 启动方式 |
| --- | --- | --- | --- |
| [`ps-ping-monitor/`](./ps-ping-monitor) | **Ping 监控工具** | 参考 PingInfoView 的批量并发 ICMP Ping / TCP 端口监控工具，支持网段展开、分组筛选、状态切换日志与 CSV 报表导出 | 双击 `Start-PingMonitor.bat` |
| [`psmtr/`](./psmtr) | **PsMTR** | 现代化 WinMTR 复刻版，支持并发 TTL 路由追踪、异步反向 DNS、丢包进度条、实时延迟趋势图及 TXT/HTML 报告导出 | 双击 `Start-PsMTR.bat` |

## 环境要求

- Windows 10 / 11（系统自带 **Windows PowerShell 5.1** 与 .NET Framework WPF）
- 无需管理员权限即可运行（标准 ICMP/TCP 与 TTL 探测）

## 注意事项

- 各工具运行时的 `config.json`、`logs/` 及导出报表均已在 `.gitignore` 中忽略，不会污染仓库。
- `ps-ping-monitor/hosts.txt` 为公开示例列表，本地新增/修改监控目标后建议注意避免将内网 IP 列表提交到公开仓库。
