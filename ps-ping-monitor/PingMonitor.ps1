#Requires -Version 5.1
<#
.SYNOPSIS
    轻量级 WPF 批量 Ping / TCP 端口监控工具（兼容 Windows PowerShell 5.1）
#>

$ErrorActionPreference = 'Stop'

$ScriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path
$XamlPath = Join-Path $ScriptDir 'MainWindow.xaml'
$HostsPath = Join-Path $ScriptDir 'hosts.txt'
$ConfigPath = Join-Path $ScriptDir 'config.json'
$LogDir = Join-Path $ScriptDir 'logs'

Add-Type -AssemblyName PresentationFramework, PresentationCore, WindowsBase, System.Xml

# ---------------------------------------------------------------------------
# C# ViewModels (real INotifyPropertyChanged + strict numeric DataGrid sorting)
# ---------------------------------------------------------------------------
$CSharpSource = @'
using System;
using System.Collections.ObjectModel;
using System.ComponentModel;
using System.Runtime.CompilerServices;

namespace PingMonitorTool
{
    public class ProbeHistoryEntry
    {
        public string TimeText { get; set; }
        public bool IsSuccess { get; set; }
        public string StatusText { get; set; }
        public int? RttMs { get; set; }
        public string Protocol { get; set; }
        public string Address { get; set; }
        public string Message { get; set; }
    }

    public class StateChangeEntry
    {
        public string TimeText { get; set; }
        public string EventType { get; set; }
        public string Target { get; set; }
        public string Description { get; set; }
        public string GroupName { get; set; }
        public string Detail { get; set; }
    }

    public class HostEntry : INotifyPropertyChanged
    {
        public event PropertyChangedEventHandler PropertyChanged;

        private string _host;
        private int _port;
        private string _resolvedIP = "";
        private string _description = "";
        private string _groupName = "";
        private bool _enabled = true;

        private string _statusCode = "Pending";
        private string _statusText = "待检测";
        private int? _lastRttMs;
        private int? _minRttMs;
        private double? _avgRttMs;
        private int? _maxRttMs;
        private int _successCount;
        private int _failCount;
        private double _packetLossPct;
        private int _consecutiveFails;
        private string _lastSuccessTimeText = "-";
        private string _lastFailTimeText = "-";
        private string _lastError = "";

        private long _rttSum;
        private bool _inFlight;
        private DateTime _nextProbeAt = DateTime.MinValue;
        private DateTime _lastDnsAt = DateTime.MinValue;

        public ObservableCollection<ProbeHistoryEntry> History { get; private set; }

        public HostEntry()
        {
            History = new ObservableCollection<ProbeHistoryEntry>();
        }

        protected void OnPropertyChanged([CallerMemberName] string name = null)
        {
            var handler = PropertyChanged;
            if (handler != null)
            {
                handler(this, new PropertyChangedEventArgs(name));
            }
        }

        public string Key
        {
            get
            {
                string h = (_host ?? "").Trim().ToLowerInvariant();
                return _port > 0 ? ("tcp:" + h + ":" + _port) : ("icmp:" + h);
            }
        }

        public string Host
        {
            get { return _host; }
            set
            {
                if (_host != value)
                {
                    _host = value;
                    OnPropertyChanged();
                    OnPropertyChanged("Target");
                    OnPropertyChanged("Key");
                }
            }
        }

        public int Port
        {
            get { return _port; }
            set
            {
                if (_port != value)
                {
                    _port = value;
                    OnPropertyChanged();
                    OnPropertyChanged("Target");
                    OnPropertyChanged("Protocol");
                    OnPropertyChanged("Key");
                }
            }
        }

        public string Target
        {
            get
            {
                if (_port > 0)
                {
                    if (_host != null && _host.Contains(":") && !_host.StartsWith("["))
                    {
                        return "[" + _host + "]:" + _port;
                    }
                    return _host + ":" + _port;
                }
                return _host;
            }
        }

        public string Protocol
        {
            get { return _port > 0 ? "TCP" : "ICMP"; }
        }

        public string ResolvedIP
        {
            get { return _resolvedIP; }
            set { if (_resolvedIP != value) { _resolvedIP = value; OnPropertyChanged(); } }
        }

        public string Description
        {
            get { return _description; }
            set { if (_description != value) { _description = value; OnPropertyChanged(); } }
        }

        public string GroupName
        {
            get { return _groupName; }
            set { if (_groupName != value) { _groupName = value; OnPropertyChanged(); } }
        }

        public bool Enabled
        {
            get { return _enabled; }
            set
            {
                if (_enabled != value)
                {
                    _enabled = value;
                    if (!value)
                    {
                        StatusCode = "Disabled";
                        StatusText = "已禁用";
                    }
                    else if (StatusCode == "Disabled")
                    {
                        StatusCode = "Pending";
                        StatusText = "待检测";
                        _nextProbeAt = DateTime.MinValue;
                    }
                    OnPropertyChanged();
                }
            }
        }

        public string StatusCode
        {
            get { return _statusCode; }
            set
            {
                if (_statusCode != value)
                {
                    _statusCode = value;
                    OnPropertyChanged();
                    OnPropertyChanged("StatusSortOrder");
                }
            }
        }

        public string StatusText
        {
            get { return _statusText; }
            set { if (_statusText != value) { _statusText = value; OnPropertyChanged(); } }
        }

        public int StatusSortOrder
        {
            get
            {
                if (_statusCode == "Offline") return 0;
                if (_statusCode == "Online") return 1;
                if (_statusCode == "Pending") return 2;
                return 3;
            }
        }

        public int? LastRttMs
        {
            get { return _lastRttMs; }
            set { if (_lastRttMs != value) { _lastRttMs = value; OnPropertyChanged(); } }
        }

        public int? MinRttMs
        {
            get { return _minRttMs; }
            set { if (_minRttMs != value) { _minRttMs = value; OnPropertyChanged(); } }
        }

        public double? AvgRttMs
        {
            get { return _avgRttMs; }
            set { if (_avgRttMs != value) { _avgRttMs = value; OnPropertyChanged(); } }
        }

        public int? MaxRttMs
        {
            get { return _maxRttMs; }
            set { if (_maxRttMs != value) { _maxRttMs = value; OnPropertyChanged(); } }
        }

        public int SuccessCount
        {
            get { return _successCount; }
            set { if (_successCount != value) { _successCount = value; OnPropertyChanged(); } }
        }

        public int FailCount
        {
            get { return _failCount; }
            set { if (_failCount != value) { _failCount = value; OnPropertyChanged(); } }
        }

        public double PacketLossPct
        {
            get { return _packetLossPct; }
            set { if (_packetLossPct != value) { _packetLossPct = value; OnPropertyChanged(); } }
        }

        public int ConsecutiveFails
        {
            get { return _consecutiveFails; }
            set { if (_consecutiveFails != value) { _consecutiveFails = value; OnPropertyChanged(); } }
        }

        public string LastSuccessTimeText
        {
            get { return _lastSuccessTimeText; }
            set { if (_lastSuccessTimeText != value) { _lastSuccessTimeText = value; OnPropertyChanged(); } }
        }

        public string LastFailTimeText
        {
            get { return _lastFailTimeText; }
            set { if (_lastFailTimeText != value) { _lastFailTimeText = value; OnPropertyChanged(); } }
        }

        public string LastError
        {
            get { return _lastError; }
            set { if (_lastError != value) { _lastError = value; OnPropertyChanged(); } }
        }

        public bool InFlight
        {
            get { return _inFlight; }
            set { _inFlight = value; }
        }

        public DateTime NextProbeAt
        {
            get { return _nextProbeAt; }
            set { _nextProbeAt = value; }
        }

        public DateTime LastDnsAt
        {
            get { return _lastDnsAt; }
            set { _lastDnsAt = value; }
        }

        public string RecordResult(bool isSuccess, int? rttMs, string address, string message, DateTime now)
        {
            string prevCode = _statusCode;
            string timeText = now.ToString("yyyy-MM-dd HH:mm:ss");

            if (!string.IsNullOrEmpty(address))
            {
                ResolvedIP = address;
            }

            if (isSuccess)
            {
                int rtt = rttMs.HasValue ? rttMs.Value : 0;
                SuccessCount = _successCount + 1;
                ConsecutiveFails = 0;
                LastRttMs = rtt;
                _rttSum += rtt;
                if (!_minRttMs.HasValue || rtt < _minRttMs.Value) MinRttMs = rtt;
                if (!_maxRttMs.HasValue || rtt > _maxRttMs.Value) MaxRttMs = rtt;
                AvgRttMs = (double)_rttSum / _successCount;
                LastSuccessTimeText = timeText;
                LastError = "";
                StatusCode = "Online";
                StatusText = "在线";
            }
            else
            {
                FailCount = _failCount + 1;
                ConsecutiveFails = _consecutiveFails + 1;
                LastRttMs = null;
                LastFailTimeText = timeText;
                LastError = message ?? "探测失败";
                StatusCode = "Offline";
                StatusText = "离线";
            }

            int total = _successCount + _failCount;
            PacketLossPct = total > 0 ? ((double)_failCount * 100.0 / total) : 0.0;

            var entry = new ProbeHistoryEntry
            {
                TimeText = now.ToString("yyyy-MM-dd HH:mm:ss.fff"),
                IsSuccess = isSuccess,
                StatusText = isSuccess ? "成功" : "失败",
                RttMs = isSuccess ? rttMs : null,
                Protocol = Protocol,
                Address = !string.IsNullOrEmpty(address) ? address : _resolvedIP,
                Message = isSuccess ? (Port > 0 ? "TCP 端口可达" : "ICMP 响应正常") : (message ?? "失败")
            };
            History.Insert(0, entry);
            while (History.Count > 200)
            {
                History.RemoveAt(History.Count - 1);
            }

            if (_enabled)
            {
                if (prevCode == "Online" && !isSuccess) return "离线";
                if (prevCode == "Pending" && !isSuccess) return "离线";
                if (prevCode == "Offline" && isSuccess) return "恢复在线";
            }
            return null;
        }

        public void ResetStats()
        {
            _rttSum = 0;
            LastRttMs = null;
            MinRttMs = null;
            AvgRttMs = null;
            MaxRttMs = null;
            SuccessCount = 0;
            FailCount = 0;
            PacketLossPct = 0.0;
            ConsecutiveFails = 0;
            LastSuccessTimeText = "-";
            LastFailTimeText = "-";
            LastError = "";
            History.Clear();
            if (_enabled)
            {
                StatusCode = "Pending";
                StatusText = "待检测";
                _nextProbeAt = DateTime.MinValue;
            }
            else
            {
                StatusCode = "Disabled";
                StatusText = "已禁用";
            }
        }
    }
}
'@

if (-not ('PingMonitorTool.HostEntry' -as [type])) {
    Add-Type -TypeDefinition $CSharpSource -ReferencedAssemblies 'System'
}

# ---------------------------------------------------------------------------
# Configuration & Parsing Helpers
# ---------------------------------------------------------------------------
$script:Config = [ordered]@{
    IntervalSec = 2.0
    TimeoutMs   = 1000
}

function Load-Config {
    if (Test-Path $ConfigPath) {
        try {
            $raw = Get-Content -Path $ConfigPath -Raw -Encoding UTF8 | ConvertFrom-Json
            if ($null -ne $raw.IntervalSec) {
                $val = [double]$raw.IntervalSec
                if ($val -ge 0.5 -and $val -le 3600) { $script:Config.IntervalSec = $val }
            }
            if ($null -ne $raw.TimeoutMs) {
                $val = [int]$raw.TimeoutMs
                if ($val -ge 100 -and $val -le 30000) { $script:Config.TimeoutMs = $val }
            }
        } catch {
            # Use defaults if config is corrupted
        }
    }
}

function Save-Config {
    try {
        $json = $script:Config | ConvertTo-Json
        $utf8Bom = New-Object System.Text.UTF8Encoding($true)
        [System.IO.File]::WriteAllText($ConfigPath, $json, $utf8Bom)
    } catch {
    }
}

function Convert-IPv4ToUInt32([string]$ipText) {
    $ipObj = $null
    if (-not [System.Net.IPAddress]::TryParse($ipText, [ref]$ipObj)) { return $null }
    if ($ipObj.AddressFamily -ne [System.Net.Sockets.AddressFamily]::InterNetwork) { return $null }
    $bytes = $ipObj.GetAddressBytes()
    [Array]::Reverse($bytes)
    return [System.BitConverter]::ToUInt32($bytes, 0)
}

function Convert-UInt32ToIPv4([uint32]$num) {
    $bytes = [System.BitConverter]::GetBytes($num)
    [Array]::Reverse($bytes)
    return ([System.Net.IPAddress]::new($bytes)).ToString()
}

function Split-HostAndPort([string]$spec) {
    $s = $spec.Trim()
    if ([string]::IsNullOrWhiteSpace($s)) { return $null }

    # IPv6 bracket notation: [::1]:80 or [::1]
    if ($s -match '^\[([^\]]+)\](?::(\d+))?$') {
        $port = if ($Matches[2]) { [int]$Matches[2] } else { 0 }
        return [PSCustomObject]@{ BaseTarget = $Matches[1]; Port = $port }
    }

    # Check if raw IPv6 address (contains 2+ colons)
    $colonCount = ($s.ToCharArray() | Where-Object { $_ -eq ':' }).Count
    if ($colonCount -ge 2) {
        return [PSCustomObject]@{ BaseTarget = $s; Port = 0 }
    }

    # host:port or cidr:port or range:port
    if ($s -match '^(.+):(\d{1,5})$') {
        $p = [int]$Matches[2]
        if ($p -ge 1 -and $p -le 65535) {
            return [PSCustomObject]@{ BaseTarget = $Matches[1].Trim(); Port = $p }
        }
    }

    return [PSCustomObject]@{ BaseTarget = $s; Port = 0 }
}

function Expand-TargetSpec([string]$baseTarget) {
    $t = $baseTarget.Trim()
    $list = New-Object 'System.Collections.Generic.List[string]'

    # CIDR: e.g. 192.168.1.0/24
    if ($t -match '^(\d{1,3}(?:\.\d{1,3}){3})/(\d{1,2})$') {
        $ipNum = Convert-IPv4ToUInt32 $Matches[1]
        $prefix = [int]$Matches[2]
        if ($null -ne $ipNum -and $prefix -ge 0 -and $prefix -le 32) {
            if ($prefix -eq 32) {
                $list.Add((Convert-UInt32ToIPv4 $ipNum))
                return [PSCustomObject]@{ Hosts = $list; EstimatedCount = 1; IsLarge = $false; Valid = $true }
            }
            $hostBits = 32 - $prefix
            $total = [uint64]1 -shl $hostBits
            $allOnes = [uint64][uint32]::MaxValue
            $mask = if ($prefix -eq 0) { [uint32]0 } else { [uint32](($allOnes -shl $hostBits) -band $allOnes) }
            $network = [uint32]([uint64]$ipNum -band [uint64]$mask)
            $broadcast = [uint32]([uint64]$network + $total - 1)

            if ($prefix -le 30) {
                $usable = $total - 2
                if ($usable -gt 1024) {
                    return [PSCustomObject]@{ Hosts = $list; EstimatedCount = $usable; IsLarge = $true; Network = $network; Broadcast = $broadcast; Prefix = $prefix; Valid = $true }
                }
                for ($n = [uint64]$network + 1; $n -lt [uint64]$broadcast; $n++) {
                    $list.Add((Convert-UInt32ToIPv4 ([uint32]$n)))
                }
            } else {
                # /31 point-to-point
                $list.Add((Convert-UInt32ToIPv4 $network))
                $list.Add((Convert-UInt32ToIPv4 $broadcast))
            }
            return [PSCustomObject]@{ Hosts = $list; EstimatedCount = $list.Count; IsLarge = $false; Valid = $true }
        }
        return [PSCustomObject]@{ Hosts = $list; EstimatedCount = 0; IsLarge = $false; Valid = $false }
    }

    # Short IPv4 range: 192.168.1.1-50
    if ($t -match '^(\d{1,3}\.\d{1,3}\.\d{1,3})\.(\d{1,3})-(\d{1,3})$') {
        $prefixIp = $Matches[1]
        $startOct = [int]$Matches[2]
        $endOct = [int]$Matches[3]
        if ($startOct -ge 0 -and $startOct -le 255 -and $endOct -ge 0 -and $endOct -le 255) {
            if ($endOct -lt $startOct) {
                $tmp = $startOct; $startOct = $endOct; $endOct = $tmp
            }
            $baseCheck = Convert-IPv4ToUInt32 "$prefixIp.$startOct"
            if ($null -ne $baseCheck) {
                for ($o = $startOct; $o -le $endOct; $o++) {
                    $list.Add("$prefixIp.$o")
                }
                return [PSCustomObject]@{ Hosts = $list; EstimatedCount = $list.Count; IsLarge = $false; Valid = $true }
            }
        }
        return [PSCustomObject]@{ Hosts = $list; EstimatedCount = 0; IsLarge = $false; Valid = $false }
    }

    # Full IPv4 range: 192.168.1.10-192.168.2.20
    if ($t -match '^(\d{1,3}(?:\.\d{1,3}){3})-(\d{1,3}(?:\.\d{1,3}){3})$') {
        $startNum = Convert-IPv4ToUInt32 $Matches[1]
        $endNum = Convert-IPv4ToUInt32 $Matches[2]
        if ($null -ne $startNum -and $null -ne $endNum) {
            if ($endNum -lt $startNum) {
                $tmp = $startNum; $startNum = $endNum; $endNum = $tmp
            }
            $count = ([uint64]$endNum - [uint64]$startNum) + 1
            if ($count -gt 1024) {
                return [PSCustomObject]@{ Hosts = $list; EstimatedCount = $count; IsLarge = $true; StartNum = $startNum; EndNum = $endNum; Valid = $true }
            }
            for ($n = [uint64]$startNum; $n -le [uint64]$endNum; $n++) {
                $list.Add((Convert-UInt32ToIPv4 ([uint32]$n)))
            }
            return [PSCustomObject]@{ Hosts = $list; EstimatedCount = $list.Count; IsLarge = $false; Valid = $true }
        }
        return [PSCustomObject]@{ Hosts = $list; EstimatedCount = 0; IsLarge = $false; Valid = $false }
    }

    # Single host or IP
    $list.Add($t)
    return [PSCustomObject]@{ Hosts = $list; EstimatedCount = 1; IsLarge = $false; Valid = $true }
}

function Parse-HostLines([string[]]$lines, [string]$defaultGroup = '', [System.Windows.Window]$owner = $null) {
    $results = New-Object 'System.Collections.Generic.List[object]'
    $skipped = 0

    foreach ($rawLine in $lines) {
        $line = if ($null -eq $rawLine) { '' } else { $rawLine.Trim() }
        if ([string]::IsNullOrWhiteSpace($line) -or $line.StartsWith('#')) { continue }

        # Skip CSV header if imported
        if ($line -match '^(目标地址|Target|Host|IP)\s*[,;\t]') { continue }

        $parts = @($line -split '[,;\t]' | ForEach-Object { $_.Trim() })
        $spec = $parts[0]
        $desc = if ($parts.Count -ge 2) { $parts[1] } else { '' }
        $grp = if ($parts.Count -ge 3 -and -not [string]::IsNullOrWhiteSpace($parts[2])) { $parts[2] } else { $defaultGroup }
        $enabled = $true
        if ($parts.Count -ge 4 -and ($parts[3] -eq '0' -or $parts[3] -eq 'false' -or $parts[3] -eq '禁用')) {
            $enabled = $false
        }

        $hp = Split-HostAndPort $spec
        if ($null -eq $hp -or [string]::IsNullOrWhiteSpace($hp.BaseTarget)) {
            $skipped++
            continue
        }

        $expanded = Expand-TargetSpec $hp.BaseTarget
        if (-not $expanded.Valid) {
            $skipped++
            continue
        }

        $hostsToAdd = $expanded.Hosts
        if ($expanded.IsLarge) {
            $maxAllowed = 4096
            $est = $expanded.EstimatedCount
            if ($est -gt $maxAllowed) {
                [System.Windows.MessageBox]::Show(
                    $owner,
                    "网段 '$($hp.BaseTarget)' 将展开 $est 个 IP，超过单次安全上限 ($maxAllowed)，已跳过该行。",
                    '网段过大',
                    [System.Windows.MessageBoxButton]::OK,
                    [System.Windows.MessageBoxImage]::Warning
                ) | Out-Null
                $skipped++
                continue
            }
            $confirm = [System.Windows.MessageBox]::Show(
                $owner,
                "网段 '$($hp.BaseTarget)' 将展开 $est 个 IP 地址（大于 1024），确定继续添加吗？",
                '确认展开大网段',
                [System.Windows.MessageBoxButton]::YesNo,
                [System.Windows.MessageBoxImage]::Question
            )
            if ($confirm -ne [System.Windows.MessageBoxResult]::Yes) {
                $skipped++
                continue
            }
            $hostsToAdd = New-Object 'System.Collections.Generic.List[string]'
            if ($null -ne $expanded.StartNum) {
                for ($n = [uint64]$expanded.StartNum; $n -le [uint64]$expanded.EndNum; $n++) {
                    $hostsToAdd.Add((Convert-UInt32ToIPv4 ([uint32]$n)))
                }
            } else {
                for ($n = [uint64]$expanded.Network + 1; $n -lt [uint64]$expanded.Broadcast; $n++) {
                    $hostsToAdd.Add((Convert-UInt32ToIPv4 ([uint32]$n)))
                }
            }
        }

        foreach ($h in $hostsToAdd) {
            $ipObj = $null
            $resolved = ''
            if ([System.Net.IPAddress]::TryParse($h, [ref]$ipObj)) {
                $resolved = $ipObj.ToString()
            }
            $entry = New-Object PingMonitorTool.HostEntry
            $entry.Host = $h
            $entry.Port = $hp.Port
            $entry.ResolvedIP = $resolved
            $entry.Description = $desc
            $entry.GroupName = $grp
            $entry.Enabled = $enabled
            $results.Add($entry)
        }
    }

    return [PSCustomObject]@{ Entries = $results; Skipped = $skipped }
}

function Escape-CsvField([string]$val) {
    if ($null -eq $val) { return '' }
    if ($val.Contains(',') -or $val.Contains('"') -or $val.Contains("`n") -or $val.Contains("`r")) {
        return '"' + $val.Replace('"', '""') + '"'
    }
    return $val
}

function Translate-IPStatus($status) {
    switch ($status.ToString()) {
        'TimedOut'                    { return '请求超时' }
        'DestinationHostUnreachable'  { return '目标主机不可达' }
        'DestinationNetworkUnreachable' { return '目标网络不可达' }
        'DestinationPortUnreachable'  { return '目标端口不可达' }
        'DestinationUnreachable'      { return '目标不可达' }
        'TtlExpired'                  { return 'TTL 已过期' }
        'TimeExceeded'                { return '传输超时' }
        'PacketTooBig'                { return '数据包过大' }
        'BadDestination'              { return '无效的目标地址' }
        'HardwareError'               { return '网络硬件错误' }
        'NoResources'                 { return '系统网络资源不足' }
        'Unknown'                     { return '未知错误' }
        default                       { return $status.ToString() }
    }
}

# ---------------------------------------------------------------------------
# Modal Dialogs (Add / Bulk Paste & Edit Single Host)
# ---------------------------------------------------------------------------
function Show-AddHostsDialog([System.Windows.Window]$owner) {
    $dlgXaml = @'
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation"
        xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
        Title="添加监控主机（支持批量）" Height="460" Width="560"
        WindowStartupLocation="CenterOwner" ResizeMode="CanResizeWithGrip"
        Background="#F8FAFC" FontFamily="Microsoft YaHei UI" FontSize="12">
    <DockPanel Margin="14">
        <StackPanel DockPanel.Dock="Top" Margin="0,0,0,8">
            <TextBlock Text="每行输入一个目标，支持以下格式（# 开头为注释）：" FontWeight="SemiBold" Foreground="#1E293B" Margin="0,0,0,4"/>
            <Border Background="#EEF2FF" BorderBrush="#C7D2FE" BorderThickness="1" CornerRadius="4" Padding="8,6">
                <TextBlock Foreground="#3730A3" LineHeight="18" TextWrapping="Wrap">
                    • 单个 IP/域名：8.8.8.8,Google DNS,公网DNS&#x0a;
                    • TCP 端口检测：192.168.1.10:3389,远程桌面,服务器&#x0a;
                    • IP 段范围：192.168.1.1-50,办公网段,内网&#x0a;
                    • CIDR 网段：192.168.2.0/24:80,Web网段,业务（超1024个会弹窗确认）
                </TextBlock>
            </Border>
        </StackPanel>

        <StackPanel DockPanel.Dock="Bottom" Margin="0,10,0,0">
            <DockPanel Margin="0,0,0,10">
                <TextBlock Text="默认分组（可选，仅对未填分组的行生效）:" VerticalAlignment="Center" Foreground="#475569" Margin="0,0,8,0"/>
                <TextBox x:Name="TxtDefaultGroup" Padding="6,4" BorderBrush="#CBD5E1"/>
            </DockPanel>
            <StackPanel Orientation="Horizontal" HorizontalAlignment="Right">
                <Button x:Name="BtnOk" Content="确定添加" IsDefault="True" Width="92" Padding="8,6" Margin="0,0,8,0"
                        Background="#2563EB" Foreground="#FFFFFF" BorderBrush="#1D4ED8" FontWeight="SemiBold"/>
                <Button x:Name="BtnCancel" Content="取消" IsCancel="True" Width="76" Padding="8,6"
                        Background="#FFFFFF" BorderBrush="#CBD5E1"/>
            </StackPanel>
        </StackPanel>

        <TextBox x:Name="TxtLines" AcceptsReturn="True" AcceptsTab="True"
                 VerticalScrollBarVisibility="Auto" HorizontalScrollBarVisibility="Auto"
                 FontFamily="Consolas, Microsoft YaHei UI" FontSize="12" Padding="8"
                 BorderBrush="#CBD5E1" Background="#FFFFFF"/>
    </DockPanel>
</Window>
'@
    $reader = [System.Xml.XmlReader]::Create([System.IO.StringReader]::new($dlgXaml))
    $dlg = [System.Windows.Markup.XamlReader]::Load($reader)
    $dlg.Owner = $owner

    $txtLines = $dlg.FindName('TxtLines')
    $txtGroup = $dlg.FindName('TxtDefaultGroup')
    $btnOk = $dlg.FindName('BtnOk')
    $txtLines.Focus() | Out-Null

    $btnOk.Add_Click({
        $dlg.DialogResult = $true
        $dlg.Close()
    })

    if ($dlg.ShowDialog() -eq $true) {
        return [PSCustomObject]@{
            Text         = $txtLines.Text
            DefaultGroup = $txtGroup.Text.Trim()
        }
    }
    return $null
}

function Show-EditHostDialog([System.Windows.Window]$owner, $entry) {
    $dlgXaml = @'
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation"
        xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
        Title="编辑主机" Height="310" Width="430"
        WindowStartupLocation="CenterOwner" ResizeMode="NoResize"
        Background="#F8FAFC" FontFamily="Microsoft YaHei UI" FontSize="12">
    <Grid Margin="16">
        <Grid.RowDefinitions>
            <RowDefinition Height="Auto"/>
            <RowDefinition Height="Auto"/>
            <RowDefinition Height="Auto"/>
            <RowDefinition Height="Auto"/>
            <RowDefinition Height="Auto"/>
            <RowDefinition Height="*"/>
            <RowDefinition Height="Auto"/>
        </Grid.RowDefinitions>
        <Grid.ColumnDefinitions>
            <ColumnDefinition Width="96"/>
            <ColumnDefinition Width="*"/>
        </Grid.ColumnDefinitions>

        <TextBlock Grid.Row="0" Grid.Column="0" Text="IP / 域名:" VerticalAlignment="Center" Margin="0,0,0,10"/>
        <TextBox x:Name="TxtHost" Grid.Row="0" Grid.Column="1" Padding="6,4" Margin="0,0,0,10" BorderBrush="#CBD5E1"/>

        <TextBlock Grid.Row="1" Grid.Column="0" Text="TCP 端口:" VerticalAlignment="Center" Margin="0,0,0,10"/>
        <TextBox x:Name="TxtPort" Grid.Row="1" Grid.Column="1" Padding="6,4" Margin="0,0,0,10" BorderBrush="#CBD5E1"
                 ToolTip="留空或填 0 表示使用 ICMP Ping；填 1-65535 表示检测 TCP 端口"/>

        <TextBlock Grid.Row="2" Grid.Column="0" Text="备注:" VerticalAlignment="Center" Margin="0,0,0,10"/>
        <TextBox x:Name="TxtDesc" Grid.Row="2" Grid.Column="1" Padding="6,4" Margin="0,0,0,10" BorderBrush="#CBD5E1"/>

        <TextBlock Grid.Row="3" Grid.Column="0" Text="分组:" VerticalAlignment="Center" Margin="0,0,0,10"/>
        <TextBox x:Name="TxtGroup" Grid.Row="3" Grid.Column="1" Padding="6,4" Margin="0,0,0,10" BorderBrush="#CBD5E1"/>

        <CheckBox x:Name="ChkEnabled" Grid.Row="4" Grid.Column="1" Content="启用监控" Margin="0,2,0,10"/>

        <StackPanel Grid.Row="6" Grid.Column="0" Grid.ColumnSpan="2" Orientation="Horizontal" HorizontalAlignment="Right">
            <Button x:Name="BtnOk" Content="保存" IsDefault="True" Width="82" Padding="8,6" Margin="0,0,8,0"
                    Background="#2563EB" Foreground="#FFFFFF" BorderBrush="#1D4ED8" FontWeight="SemiBold"/>
            <Button x:Name="BtnCancel" Content="取消" IsCancel="True" Width="74" Padding="8,6"
                    Background="#FFFFFF" BorderBrush="#CBD5E1"/>
        </StackPanel>
    </Grid>
</Window>
'@
    $reader = [System.Xml.XmlReader]::Create([System.IO.StringReader]::new($dlgXaml))
    $dlg = [System.Windows.Markup.XamlReader]::Load($reader)
    $dlg.Owner = $owner

    $txtHost = $dlg.FindName('TxtHost')
    $txtPort = $dlg.FindName('TxtPort')
    $txtDesc = $dlg.FindName('TxtDesc')
    $txtGroup = $dlg.FindName('TxtGroup')
    $chkEnabled = $dlg.FindName('ChkEnabled')
    $btnOk = $dlg.FindName('BtnOk')

    $txtHost.Text = $entry.Host
    $txtPort.Text = if ($entry.Port -gt 0) { $entry.Port.ToString() } else { '' }
    $txtDesc.Text = $entry.Description
    $txtGroup.Text = $entry.GroupName
    $chkEnabled.IsChecked = $entry.Enabled

    $btnOk.Add_Click({
        $newHost = $txtHost.Text.Trim()
        if ([string]::IsNullOrWhiteSpace($newHost)) {
            [System.Windows.MessageBox]::Show($dlg, '请输入有效的 IP 或域名。', '提示') | Out-Null
            return
        }
        $portText = $txtPort.Text.Trim()
        $portNum = 0
        if (-not [string]::IsNullOrWhiteSpace($portText)) {
            if (-not [int]::TryParse($portText, [ref]$portNum) -or $portNum -lt 0 -or $portNum -gt 65535) {
                [System.Windows.MessageBox]::Show($dlg, '端口必须是 0（ICMP）或 1-65535 之间的整数。', '提示') | Out-Null
                return
            }
        }
        $dlg.DialogResult = $true
        $dlg.Close()
    })

    if ($dlg.ShowDialog() -eq $true) {
        $portNum = 0
        if (-not [string]::IsNullOrWhiteSpace($txtPort.Text.Trim())) {
            $portNum = [int]$txtPort.Text.Trim()
        }
        return [PSCustomObject]@{
            Host        = $txtHost.Text.Trim()
            Port        = $portNum
            Description = $txtDesc.Text.Trim()
            GroupName   = $txtGroup.Text.Trim()
            Enabled     = [bool]$chkEnabled.IsChecked
        }
    }
    return $null
}

# ---------------------------------------------------------------------------
# Load Main Window
# ---------------------------------------------------------------------------
if (-not (Test-Path $XamlPath)) {
    [System.Windows.MessageBox]::Show("找不到界面文件: $XamlPath", '启动失败') | Out-Null
    exit 1
}

Load-Config

$xamlContent = [System.IO.File]::ReadAllText($XamlPath, [System.Text.Encoding]::UTF8)
$xmlReader = [System.Xml.XmlReader]::Create([System.IO.StringReader]::new($xamlContent))
$window = [System.Windows.Markup.XamlReader]::Load($xmlReader)

# Named controls
$controls = @(
    'BtnStartPause', 'BtnStop', 'BtnResetStats', 'BtnAddHosts', 'BtnImport',
    'BtnExportHosts', 'BtnExportCsv', 'TxtInterval', 'TxtTimeout', 'BtnApplyConfig',
    'TxtSearch', 'CmbGroup', 'ChkOnlyFailed', 'BtnClearFilter',
    'LblTotalCount', 'LblOnlineCount', 'LblOfflineCount', 'LblPendingCount',
    'LblRunState', 'LblInFlight', 'LblLogPath',
    'GridHosts', 'GridHistory', 'GridStateLog', 'LblSelectedHost', 'BtnClearStateLog',
    'MnuProbeNow', 'MnuEditHost', 'MnuToggleEnable', 'MnuCopyTarget',
    'MnuCopyRow', 'MnuCmdPing', 'MnuClearHostStats', 'MnuDeleteHost'
)
$ui = @{}
foreach ($name in $controls) {
    $ui[$name] = $window.FindName($name)
}

$ui.TxtInterval.Text = $script:Config.IntervalSec.ToString()
$ui.TxtTimeout.Text = $script:Config.TimeoutMs.ToString()
$ui.LblLogPath.Text = "日志目录: $LogDir"

# Observable Collections
$script:Hosts = New-Object 'System.Collections.ObjectModel.ObservableCollection[PingMonitorTool.HostEntry]'
$script:HostKeySet = New-Object 'System.Collections.Generic.HashSet[string]'
$script:StateLog = New-Object 'System.Collections.ObjectModel.ObservableCollection[PingMonitorTool.StateChangeEntry]'
$script:InFlight = New-Object 'System.Collections.Generic.List[object]'
$script:DnsInFlight = New-Object 'System.Collections.Generic.List[object]'

$script:IsRunning = $false
$script:IsPaused = $false
$script:MaxConcurrency = 128

$script:HostsView = [System.Windows.Data.CollectionViewSource]::GetDefaultView($script:Hosts)
$ui.GridHosts.ItemsSource = $script:HostsView
$ui.GridStateLog.ItemsSource = $script:StateLog

# ---------------------------------------------------------------------------
# Filter, Summary, Persistence & Logging
# ---------------------------------------------------------------------------
$script:HostsView.Filter = {
    param($item)
    if ($null -eq $item) { return $false }

    if ($ui.ChkOnlyFailed.IsChecked -eq $true) {
        if ($item.StatusCode -ne 'Offline') { return $false }
    }

    $selectedGroup = $ui.CmbGroup.SelectedItem
    if ($null -ne $selectedGroup -and $selectedGroup -ne '全部分组') {
        $itemGroup = if ([string]::IsNullOrWhiteSpace($item.GroupName)) { '未分组' } else { $item.GroupName }
        if ($itemGroup -ne $selectedGroup) { return $false }
    }

    $kw = $ui.TxtSearch.Text.Trim()
    if (-not [string]::IsNullOrWhiteSpace($kw)) {
        $hay = "$($item.Target)|$($item.ResolvedIP)|$($item.Description)|$($item.GroupName)|$($item.LastError)"
        if ($hay.IndexOf($kw, [System.StringComparison]::OrdinalIgnoreCase) -lt 0) {
            return $false
        }
    }

    return $true
}

function Refresh-GroupCombo {
    $prev = $ui.CmbGroup.SelectedItem
    $groups = New-Object 'System.Collections.Generic.SortedSet[string]'
    $hasEmpty = $false
    foreach ($h in $script:Hosts) {
        if ([string]::IsNullOrWhiteSpace($h.GroupName)) { $hasEmpty = $true }
        else { [void]$groups.Add($h.GroupName) }
    }

    $ui.CmbGroup.Items.Clear()
    [void]$ui.CmbGroup.Items.Add('全部分组')
    foreach ($g in $groups) {
        [void]$ui.CmbGroup.Items.Add($g)
    }
    if ($hasEmpty) { [void]$ui.CmbGroup.Items.Add('未分组') }

    if ($null -ne $prev -and $ui.CmbGroup.Items.Contains($prev)) {
        $ui.CmbGroup.SelectedItem = $prev
    } else {
        $ui.CmbGroup.SelectedIndex = 0
    }
}

function Update-SummaryCounters {
    $total = $script:Hosts.Count
    $online = 0
    $offline = 0
    $pending = 0
    foreach ($h in $script:Hosts) {
        switch ($h.StatusCode) {
            'Online'  { $online++ }
            'Offline' { $offline++ }
            'Pending' { $pending++ }
        }
    }
    $ui.LblTotalCount.Text = "总计: $total"
    $ui.LblOnlineCount.Text = "在线: $online"
    $ui.LblOfflineCount.Text = "离线: $offline"
    $ui.LblPendingCount.Text = "待检: $pending"
    $ui.LblInFlight.Text = "并发中: $($script:InFlight.Count)"

    $sel = $ui.GridHosts.SelectedItem
    if ($null -ne $sel) {
        $ui.LblSelectedHost.Text = "当前选中: $($sel.Target) ($($sel.ResolvedIP))  |  成功: $($sel.SuccessCount)  失败: $($sel.FailCount)  丢包率: $($sel.PacketLossPct.ToString('F1'))%  |  最近 200 条记录"
    }
}

function Write-StateChangeLog($entry, [string]$eventType, [string]$detail, [datetime]$now) {
    $timeText = $now.ToString('yyyy-MM-dd HH:mm:ss')
    $ev = New-Object PingMonitorTool.StateChangeEntry
    $ev.TimeText = $timeText
    $ev.EventType = $eventType
    $ev.Target = $entry.Target
    $ev.Description = $entry.Description
    $ev.GroupName = $entry.GroupName
    $ev.Detail = $detail

    $script:StateLog.Insert(0, $ev)
    while ($script:StateLog.Count > 1000) {
        $script:StateLog.RemoveAt($script:StateLog.Count - 1)
    }

    try {
        if (-not (Test-Path $LogDir)) {
            New-Item -ItemType Directory -Path $LogDir -Force | Out-Null
        }
        $logFile = Join-Path $LogDir ("status_" + $now.ToString('yyyy-MM-dd') + ".csv")
        $utf8Bom = New-Object System.Text.UTF8Encoding($true)
        if (-not (Test-Path $logFile)) {
            [System.IO.File]::WriteAllText($logFile, "时间,事件,目标地址,解析IP,类型,备注,分组,详情`r`n", $utf8Bom)
        }
        $csvLine = (@(
            (Escape-CsvField $timeText),
            (Escape-CsvField $eventType),
            (Escape-CsvField $entry.Target),
            (Escape-CsvField $entry.ResolvedIP),
            (Escape-CsvField $entry.Protocol),
            (Escape-CsvField $entry.Description),
            (Escape-CsvField $entry.GroupName),
            (Escape-CsvField $detail)
        ) -join ',') + "`r`n"
        [System.IO.File]::AppendAllText($logFile, $csvLine, $utf8Bom)
    } catch {
    }
}

function Save-HostsToFile([string]$path) {
    $sb = New-Object System.Text.StringBuilder
    [void]$sb.AppendLine('# 格式：目标地址,备注,分组,启用(1/0)')
    [void]$sb.AppendLine('# 支持 IP、域名、IP:端口（TCP）、IP范围（192.168.1.1-50）、CIDR（192.168.1.0/24）')
    foreach ($h in $script:Hosts) {
        $en = if ($h.Enabled) { '1' } else { '0' }
        $line = @(
            (Escape-CsvField $h.Target),
            (Escape-CsvField $h.Description),
            (Escape-CsvField $h.GroupName),
            $en
        ) -join ','
        [void]$sb.AppendLine($line)
    }
    $utf8Bom = New-Object System.Text.UTF8Encoding($true)
    [System.IO.File]::WriteAllText($path, $sb.ToString(), $utf8Bom)
}

function Add-HostEntries($entries) {
    $added = 0
    $dups = 0
    foreach ($e in $entries) {
        if ($script:HostKeySet.Contains($e.Key)) {
            $dups++
            continue
        }
        [void]$script:HostKeySet.Add($e.Key)
        $script:Hosts.Add($e)
        $added++
    }
    Refresh-GroupCombo
    Update-SummaryCounters
    return [PSCustomObject]@{ Added = $added; Duplicates = $dups }
}

function Apply-ConfigFromInputs([bool]$showAlert = $true) {
    $intervalVal = 0.0
    $timeoutVal = 0
    if (-not [double]::TryParse($ui.TxtInterval.Text.Trim(), [ref]$intervalVal) -or $intervalVal -lt 0.5 -or $intervalVal -gt 3600) {
        if ($showAlert) {
            [System.Windows.MessageBox]::Show($window, '探测间隔必须是 0.5 到 3600 之间的数字（单位：秒）。', '参数无效') | Out-Null
        }
        $ui.TxtInterval.Text = $script:Config.IntervalSec.ToString()
        return $false
    }
    if (-not [int]::TryParse($ui.TxtTimeout.Text.Trim(), [ref]$timeoutVal) -or $timeoutVal -lt 100 -or $timeoutVal -gt 30000) {
        if ($showAlert) {
            [System.Windows.MessageBox]::Show($window, '超时时间必须是 100 到 30000 之间的整数（单位：毫秒）。', '参数无效') | Out-Null
        }
        $ui.TxtTimeout.Text = $script:Config.TimeoutMs.ToString()
        return $false
    }

    $script:Config.IntervalSec = $intervalVal
    $script:Config.TimeoutMs = $timeoutVal
    Save-Config

    if ($script:IsRunning -and -not $script:IsPaused) {
        $ui.LblRunState.Text = "监控中（间隔 ${intervalVal}s / 超时 ${timeoutVal}ms）"
    } elseif ($script:IsPaused) {
        $ui.LblRunState.Text = "已暂停（间隔 ${intervalVal}s / 超时 ${timeoutVal}ms）"
    } else {
        $ui.LblRunState.Text = "就绪（间隔 ${intervalVal}s / 超时 ${timeoutVal}ms）"
    }
    return $true
}

# ---------------------------------------------------------------------------
# Asynchronous Probe Engine (Non-blocking ICMP + TCP + DNS)
# ---------------------------------------------------------------------------
function Dispose-ProbeJob($job) {
    try {
        if ($job.Type -eq 'ICMP' -and $null -ne $job.Ping) {
            $job.Ping.Dispose()
        } elseif ($job.Type -eq 'TCP' -and $null -ne $job.Client) {
            $job.Client.Close()
            $job.Client.Dispose()
        }
    } catch {
    }
}

function Cancel-AllInFlight {
    for ($i = $script:InFlight.Count - 1; $i -ge 0; $i--) {
        $job = $script:InFlight[$i]
        try {
            if ($job.Type -eq 'ICMP' -and $null -ne $job.Ping) {
                $job.Ping.SendAsyncCancel()
            }
        } catch {}
        Dispose-ProbeJob $job
        $job.Entry.InFlight = $false
    }
    $script:InFlight.Clear()
    $script:DnsInFlight.Clear()
}

function Start-ProbeForEntry($entry) {
    if ($entry.InFlight) { return }
    $now = [DateTime]::Now
    $timeoutMs = [int]$script:Config.TimeoutMs
    $targetHost = $entry.Host
    $ipObj = $null

    # Resolve domain asynchronously without blocking UI thread
    $connectTarget = $targetHost
    if ([System.Net.IPAddress]::TryParse($targetHost, [ref]$ipObj)) {
        $entry.ResolvedIP = $ipObj.ToString()
        $connectTarget = $ipObj.ToString()
    } else {
        $needDns = [string]::IsNullOrWhiteSpace($entry.ResolvedIP) -or (($now - $entry.LastDnsAt).TotalSeconds -ge 60)
        if ($needDns) {
            $entry.InFlight = $true
            $entry.LastDnsAt = $now
            try {
                $dnsTask = [System.Net.Dns]::GetHostAddressesAsync($targetHost)
                $script:DnsInFlight.Add([PSCustomObject]@{
                    Entry     = $entry
                    Task      = $dnsTask
                    StartedAt = $now
                    TimeoutMs = $timeoutMs
                })
                return
            } catch {
                $entry.InFlight = $false
                $ev = $entry.RecordResult($false, $null, '', "DNS 解析失败: $($_.Exception.Message)", $now)
                if ($ev) { Write-StateChangeLog $entry $ev "DNS 解析失败: $($_.Exception.Message)" $now }
                $entry.NextProbeAt = $now.AddSeconds($script:Config.IntervalSec)
                return
            }
        } else {
            $connectTarget = $entry.ResolvedIP
        }
    }

    Launch-SocketProbe $entry $connectTarget $timeoutMs
}

function Launch-SocketProbe($entry, [string]$connectTarget, [int]$timeoutMs) {
    $now = [DateTime]::Now
    $sw = [System.Diagnostics.Stopwatch]::StartNew()

    if ($entry.Port -gt 0) {
        try {
            $ipCheck = $null
            if ([System.Net.IPAddress]::TryParse($connectTarget, [ref]$ipCheck) -and $ipCheck.AddressFamily -eq [System.Net.Sockets.AddressFamily]::InterNetworkV6) {
                $client = New-Object System.Net.Sockets.TcpClient([System.Net.Sockets.AddressFamily]::InterNetworkV6)
            } else {
                $client = New-Object System.Net.Sockets.TcpClient
            }
            $iar = $client.BeginConnect($connectTarget, $entry.Port, $null, $null)
            $entry.InFlight = $true
            $script:InFlight.Add([PSCustomObject]@{
                Entry      = $entry
                Type       = 'TCP'
                Client     = $client
                AsyncRes   = $iar
                TargetAddr = $connectTarget
                Stopwatch  = $sw
                TimeoutMs  = $timeoutMs
            })
        } catch {
            $entry.InFlight = $false
            $msg = $_.Exception.Message
            $ev = $entry.RecordResult($false, $null, $connectTarget, $msg, $now)
            if ($ev) { Write-StateChangeLog $entry $ev $msg $now }
            $entry.NextProbeAt = $now.AddSeconds($script:Config.IntervalSec)
        }
    } else {
        try {
            $ping = New-Object System.Net.NetworkInformation.Ping
            $task = $ping.SendPingAsync($connectTarget, $timeoutMs)
            $entry.InFlight = $true
            $script:InFlight.Add([PSCustomObject]@{
                Entry      = $entry
                Type       = 'ICMP'
                Ping       = $ping
                Task       = $task
                TargetAddr = $connectTarget
                Stopwatch  = $sw
                TimeoutMs  = $timeoutMs
            })
        } catch {
            $entry.InFlight = $false
            $msg = $_.Exception.Message
            $ev = $entry.RecordResult($false, $null, $connectTarget, $msg, $now)
            if ($ev) { Write-StateChangeLog $entry $ev $msg $now }
            $entry.NextProbeAt = $now.AddSeconds($script:Config.IntervalSec)
        }
    }
}

function Process-ProbeTick {
    $now = [DateTime]::Now
    $changed = $false

    # 1. Complete async DNS lookups
    for ($i = $script:DnsInFlight.Count - 1; $i -ge 0; $i--) {
        $d = $script:DnsInFlight[$i]
        if ($d.Task.IsCompleted) {
            $script:DnsInFlight.RemoveAt($i)
            $entry = $d.Entry
            $entry.InFlight = $false
            $changed = $true
            if ($d.Task.IsFaulted -or $d.Task.IsCanceled) {
                $errMsg = if ($d.Task.Exception -and $d.Task.Exception.InnerException) {
                    $d.Task.Exception.InnerException.Message
                } else {
                    'DNS 解析失败'
                }
                $ev = $entry.RecordResult($false, $null, '', $errMsg, $now)
                if ($ev) { Write-StateChangeLog $entry $ev $errMsg $now }
                $entry.NextProbeAt = $now.AddSeconds($script:Config.IntervalSec)
            } else {
                $addrs = $d.Task.Result
                $picked = $null
                if ($addrs -and $addrs.Length -gt 0) {
                    $picked = ($addrs | Where-Object { $_.AddressFamily -eq [System.Net.Sockets.AddressFamily]::InterNetwork } | Select-Object -First 1)
                    if ($null -eq $picked) { $picked = $addrs[0] }
                }
                if ($null -ne $picked) {
                    $entry.ResolvedIP = $picked.ToString()
                    Launch-SocketProbe $entry $entry.ResolvedIP $d.TimeoutMs
                } else {
                    $ev = $entry.RecordResult($false, $null, '', 'DNS 未返回有效地址', $now)
                    if ($ev) { Write-StateChangeLog $entry $ev 'DNS 未返回有效地址' $now }
                    $entry.NextProbeAt = $now.AddSeconds($script:Config.IntervalSec)
                }
            }
        }
    }

    # 2. Complete finished or timed-out ICMP / TCP probes
    for ($i = $script:InFlight.Count - 1; $i -ge 0; $i--) {
        $job = $script:InFlight[$i]
        $entry = $job.Entry
        $elapsed = $job.Stopwatch.ElapsedMilliseconds

        if ($job.Type -eq 'ICMP') {
            if ($job.Task.IsCompleted -or $elapsed -ge ($job.TimeoutMs + 1500)) {
                $script:InFlight.RemoveAt($i)
                $entry.InFlight = $false
                $changed = $true

                $ok = $false
                $rtt = $null
                $addr = $job.TargetAddr
                $msg = ''

                if (-not $job.Task.IsCompleted) {
                    try { $job.Ping.SendAsyncCancel() } catch {}
                    $msg = '请求超时'
                } elseif ($job.Task.IsFaulted) {
                    $ex = $job.Task.Exception
                    $inner = if ($ex -and $ex.InnerException) { $ex.InnerException } else { $ex }
                    $msg = if ($inner.InnerException) { $inner.InnerException.Message } elseif ($inner) { $inner.Message } else { 'ICMP 异常' }
                } elseif ($job.Task.IsCanceled) {
                    $msg = '已取消'
                } else {
                    $reply = $job.Task.Result
                    if ($reply.Status -eq [System.Net.NetworkInformation.IPStatus]::Success) {
                        $ok = $true
                        $rtt = [int]$reply.RoundtripTime
                        if ($reply.Address) { $addr = $reply.Address.ToString() }
                    } else {
                        $msg = Translate-IPStatus $reply.Status
                        if ($reply.Address -and $reply.Address.ToString() -ne '0.0.0.0') {
                            $addr = $reply.Address.ToString()
                        }
                    }
                }

                Dispose-ProbeJob $job
                $ev = $entry.RecordResult($ok, $rtt, $addr, $msg, $now)
                if ($ev) {
                    $detail = if ($ok) { "延迟 ${rtt}ms" } else { $msg }
                    Write-StateChangeLog $entry $ev $detail $now
                }
                $entry.NextProbeAt = $now.AddSeconds($script:Config.IntervalSec)
            }
        } elseif ($job.Type -eq 'TCP') {
            if ($job.AsyncRes.IsCompleted -or $elapsed -ge $job.TimeoutMs) {
                $script:InFlight.RemoveAt($i)
                $entry.InFlight = $false
                $changed = $true

                $ok = $false
                $rtt = $null
                $addr = $job.TargetAddr
                $msg = ''

                if (-not $job.AsyncRes.IsCompleted) {
                    $msg = 'TCP 连接超时'
                } else {
                    try {
                        $job.Client.EndConnect($job.AsyncRes)
                        $ok = $true
                        $rtt = [int][Math]::Max(0, $elapsed)
                    } catch {
                        $inner = $_.Exception
                        if ($inner.InnerException) { $inner = $inner.InnerException }
                        $msg = $inner.Message
                    }
                }

                Dispose-ProbeJob $job
                $ev = $entry.RecordResult($ok, $rtt, $addr, $msg, $now)
                if ($ev) {
                    $detail = if ($ok) { "端口 $($entry.Port) 可达 (${rtt}ms)" } else { "端口 $($entry.Port): $msg" }
                    Write-StateChangeLog $entry $ev $detail $now
                }
                $entry.NextProbeAt = $now.AddSeconds($script:Config.IntervalSec)
            }
        }
    }

    # 3. Dispatch due probes when actively running
    if ($script:IsRunning -and -not $script:IsPaused) {
        $activeCount = $script:InFlight.Count + $script:DnsInFlight.Count
        if ($activeCount -lt $script:MaxConcurrency) {
            foreach ($h in $script:Hosts) {
                if ($activeCount -ge $script:MaxConcurrency) { break }
                if ($h.Enabled -and -not $h.InFlight -and $h.NextProbeAt -le $now) {
                    Start-ProbeForEntry $h
                    $activeCount++
                }
            }
        }
    }

    if ($changed -and $ui.ChkOnlyFailed.IsChecked -eq $true) {
        $script:HostsView.Refresh()
    }
    Update-SummaryCounters
}

$script:Timer = New-Object System.Windows.Threading.DispatcherTimer
$script:Timer.Interval = [TimeSpan]::FromMilliseconds(150)
$script:Timer.Add_Tick({ Process-ProbeTick })
$script:Timer.Start()

# ---------------------------------------------------------------------------
# Event Handlers
# ---------------------------------------------------------------------------
$ui.BtnStartPause.Add_Click({
    if (-not (Apply-ConfigFromInputs $true)) { return }

    if (-not $script:IsRunning) {
        $script:IsRunning = $true
        $script:IsPaused = $false
        foreach ($h in $script:Hosts) {
            if ($h.Enabled -and -not $h.InFlight) { $h.NextProbeAt = [DateTime]::MinValue }
        }
        $ui.BtnStartPause.Content = '⏸ 暂停监控'
        $ui.BtnStop.IsEnabled = $true
        $ui.LblRunState.Text = "监控中（间隔 $($script:Config.IntervalSec)s / 超时 $($script:Config.TimeoutMs)ms）"
    } elseif (-not $script:IsPaused) {
        $script:IsPaused = $true
        $ui.BtnStartPause.Content = '▶ 继续监控'
        $ui.LblRunState.Text = "已暂停（间隔 $($script:Config.IntervalSec)s / 超时 $($script:Config.TimeoutMs)ms）"
    } else {
        $script:IsPaused = $false
        foreach ($h in $script:Hosts) {
            if ($h.Enabled -and -not $h.InFlight) { $h.NextProbeAt = [DateTime]::MinValue }
        }
        $ui.BtnStartPause.Content = '⏸ 暂停监控'
        $ui.LblRunState.Text = "监控中（间隔 $($script:Config.IntervalSec)s / 超时 $($script:Config.TimeoutMs)ms）"
    }
})

$ui.BtnStop.Add_Click({
    $script:IsRunning = $false
    $script:IsPaused = $false
    Cancel-AllInFlight
    $ui.BtnStartPause.Content = '▶ 开始监控'
    $ui.BtnStop.IsEnabled = $false
    $ui.LblRunState.Text = '已停止监控'
    Update-SummaryCounters
})

$ui.BtnResetStats.Add_Click({
    foreach ($h in $script:Hosts) {
        $h.ResetStats()
    }
    if ($ui.ChkOnlyFailed.IsChecked -eq $true) { $script:HostsView.Refresh() }
    Update-SummaryCounters
})

$ui.BtnApplyConfig.Add_Click({ [void](Apply-ConfigFromInputs $true) })
$ui.TxtInterval.Add_KeyDown({
    if ($_.Key -eq [System.Windows.Input.Key]::Enter) { [void](Apply-ConfigFromInputs $true) }
})
$ui.TxtTimeout.Add_KeyDown({
    if ($_.Key -eq [System.Windows.Input.Key]::Enter) { [void](Apply-ConfigFromInputs $true) }
})

$ui.BtnAddHosts.Add_Click({
    $dlgRes = Show-AddHostsDialog $window
    if ($null -eq $dlgRes -or [string]::IsNullOrWhiteSpace($dlgRes.Text)) { return }
    $lines = $dlgRes.Text -split "`r?`n"
    $parsed = Parse-HostLines $lines $dlgRes.DefaultGroup $window
    $res = Add-HostEntries $parsed.Entries
    Save-HostsToFile $HostsPath
    $msg = "已添加 $($res.Added) 个目标。"
    if ($res.Duplicates -gt 0) { $msg += " 跳过重复 $($res.Duplicates) 个。" }
    if ($parsed.Skipped -gt 0) { $msg += " 跳过无效/取消行 $($parsed.Skipped) 行。" }
    $ui.LblRunState.Text = $msg
})

$ui.BtnImport.Add_Click({
    $ofd = New-Object Microsoft.Win32.OpenFileDialog
    $ofd.Title = '导入主机列表'
    $ofd.Filter = '文本/CSV 列表 (*.txt;*.csv)|*.txt;*.csv|所有文件 (*.*)|*.*'
    $ofd.InitialDirectory = $ScriptDir
    if ($ofd.ShowDialog($window) -eq $true) {
        try {
            $lines = [System.IO.File]::ReadAllLines($ofd.FileName, [System.Text.Encoding]::UTF8)
            $parsed = Parse-HostLines $lines '' $window
            $res = Add-HostEntries $parsed.Entries
            Save-HostsToFile $HostsPath
            [System.Windows.MessageBox]::Show(
                $window,
                "导入完成：新增 $($res.Added) 个，跳过重复 $($res.Duplicates) 个，跳过无效 $($parsed.Skipped) 行。",
                '导入结果'
            ) | Out-Null
        } catch {
            [System.Windows.MessageBox]::Show($window, "导入失败: $($_.Exception.Message)", '错误') | Out-Null
        }
    }
})

$ui.BtnExportHosts.Add_Click({
    $sfd = New-Object Microsoft.Win32.SaveFileDialog
    $sfd.Title = '导出主机列表'
    $sfd.Filter = '文本列表 (*.txt)|*.txt|CSV 文件 (*.csv)|*.csv'
    $sfd.FileName = 'hosts_export.txt'
    $sfd.InitialDirectory = $ScriptDir
    if ($sfd.ShowDialog($window) -eq $true) {
        try {
            Save-HostsToFile $sfd.FileName
            $ui.LblRunState.Text = "已导出主机列表至: $($sfd.FileName)"
        } catch {
            [System.Windows.MessageBox]::Show($window, "导出失败: $($_.Exception.Message)", '错误') | Out-Null
        }
    }
})

$ui.BtnExportCsv.Add_Click({
    $sfd = New-Object Microsoft.Win32.SaveFileDialog
    $sfd.Title = '导出当前统计 CSV 报表'
    $sfd.Filter = 'CSV 报表 (*.csv)|*.csv'
    $sfd.FileName = "ping_report_$([DateTime]::Now.ToString('yyyyMMdd_HHmmss')).csv"
    $sfd.InitialDirectory = $ScriptDir
    if ($sfd.ShowDialog($window) -eq $true) {
        try {
            $sb = New-Object System.Text.StringBuilder
            [void]$sb.AppendLine('状态,目标地址,类型,解析IP,备注,分组,最后延迟(ms),最小(ms),平均(ms),最大(ms),成功次数,失败次数,丢包率(%),连续失败,最后成功时间,最后失败时间,最后错误')
            foreach ($h in $script:HostsView) {
                $avg = if ($null -ne $h.AvgRttMs) { $h.AvgRttMs.ToString('F1') } else { '' }
                $line = @(
                    (Escape-CsvField $h.StatusText),
                    (Escape-CsvField $h.Target),
                    (Escape-CsvField $h.Protocol),
                    (Escape-CsvField $h.ResolvedIP),
                    (Escape-CsvField $h.Description),
                    (Escape-CsvField $h.GroupName),
                    $(if ($null -ne $h.LastRttMs) { $h.LastRttMs } else { '' }),
                    $(if ($null -ne $h.MinRttMs) { $h.MinRttMs } else { '' }),
                    $avg,
                    $(if ($null -ne $h.MaxRttMs) { $h.MaxRttMs } else { '' }),
                    $h.SuccessCount,
                    $h.FailCount,
                    $h.PacketLossPct.ToString('F1'),
                    $h.ConsecutiveFails,
                    (Escape-CsvField $h.LastSuccessTimeText),
                    (Escape-CsvField $h.LastFailTimeText),
                    (Escape-CsvField $h.LastError)
                ) -join ','
                [void]$sb.AppendLine($line)
            }
            $utf8Bom = New-Object System.Text.UTF8Encoding($true)
            [System.IO.File]::WriteAllText($sfd.FileName, $sb.ToString(), $utf8Bom)
            $ui.LblRunState.Text = "报表已导出: $($sfd.FileName)"
        } catch {
            [System.Windows.MessageBox]::Show($window, "导出失败: $($_.Exception.Message)", '错误') | Out-Null
        }
    }
})

# Filtering
$ui.TxtSearch.Add_TextChanged({ $script:HostsView.Refresh() })
$ui.CmbGroup.Add_SelectionChanged({ $script:HostsView.Refresh() })
$ui.ChkOnlyFailed.Add_Click({ $script:HostsView.Refresh() })
$ui.BtnClearFilter.Add_Click({
    $ui.TxtSearch.Text = ''
    $ui.CmbGroup.SelectedIndex = 0
    $ui.ChkOnlyFailed.IsChecked = $false
    $script:HostsView.Refresh()
})

# Selection -> Lower History panel
$ui.GridHosts.Add_SelectionChanged({
    $sel = $ui.GridHosts.SelectedItem
    if ($null -ne $sel) {
        $ui.GridHistory.ItemsSource = $sel.History
        $ui.LblSelectedHost.Text = "当前选中: $($sel.Target) ($($sel.ResolvedIP))  |  成功: $($sel.SuccessCount)  失败: $($sel.FailCount)  丢包率: $($sel.PacketLossPct.ToString('F1'))%  |  最近 200 条记录"
    } else {
        $ui.GridHistory.ItemsSource = $null
        $ui.LblSelectedHost.Text = '请在上方表格中选择一个主机以查看其历史探测记录'
    }
})

function Edit-SelectedHost {
    $sel = $ui.GridHosts.SelectedItem
    if ($null -eq $sel) { return }
    $origKey = $sel.Key
    $res = Show-EditHostDialog $window $sel
    if ($null -eq $res) { return }
    $newKey = if ($res.Port -gt 0) { "tcp:$($res.Host.ToLowerInvariant()):$($res.Port)" } else { "icmp:$($res.Host.ToLowerInvariant())" }
    if ($newKey -ne $origKey -and $script:HostKeySet.Contains($newKey)) {
        [System.Windows.MessageBox]::Show($window, '修改后的目标地址与已有主机重复。', '提示') | Out-Null
        return
    }
    [void]$script:HostKeySet.Remove($origKey)
    $sel.Host = $res.Host
    $sel.Port = $res.Port
    $sel.Description = $res.Description
    $sel.GroupName = $res.GroupName
    $sel.Enabled = $res.Enabled
    if ($newKey -ne $origKey) {
        $ipObj = $null
        $sel.ResolvedIP = if ([System.Net.IPAddress]::TryParse($res.Host, [ref]$ipObj)) { $ipObj.ToString() } else { '' }
        $sel.ResetStats()
    }
    [void]$script:HostKeySet.Add($sel.Key)
    Refresh-GroupCombo
    Update-SummaryCounters
    Save-HostsToFile $HostsPath
}

# Double-click data row to edit (ignore header / blank space)
$ui.GridHosts.Add_MouseDoubleClick({
    $src = $_.OriginalSource
    while ($null -ne $src -and -not ($src -is [System.Windows.Controls.DataGridRow])) {
        $src = [System.Windows.Media.VisualTreeHelper]::GetParent($src)
    }
    if ($null -ne $src) { Edit-SelectedHost }
})

function Get-SelectedHostList {
    $list = New-Object 'System.Collections.Generic.List[object]'
    $count = $ui.GridHosts.SelectedItems.Count
    for ($i = 0; $i -lt $count; $i++) {
        $list.Add($ui.GridHosts.SelectedItems[$i])
    }
    return ,$list
}

# Context Menu Actions
$ui.MnuProbeNow.Add_Click({
    $selected = Get-SelectedHostList
    for ($i = 0; $i -lt $selected.Count; $i++) {
        $sel = $selected[$i]
        if ($sel.Enabled -and -not $sel.InFlight) { Start-ProbeForEntry $sel }
    }
})

$ui.MnuEditHost.Add_Click({ Edit-SelectedHost })

$ui.MnuToggleEnable.Add_Click({
    $selected = Get-SelectedHostList
    for ($i = 0; $i -lt $selected.Count; $i++) {
        $selected[$i].Enabled = -not $selected[$i].Enabled
    }
    Update-SummaryCounters
    Save-HostsToFile $HostsPath
})

$ui.MnuCopyTarget.Add_Click({
    $selected = Get-SelectedHostList
    if ($selected.Count -gt 0) {
        $targets = New-Object 'System.Collections.Generic.List[string]'
        for ($i = 0; $i -lt $selected.Count; $i++) { $targets.Add($selected[$i].Target) }
        [System.Windows.Clipboard]::SetText(($targets.ToArray() -join "`r`n"))
    }
})

$ui.MnuCopyRow.Add_Click({
    $selected = Get-SelectedHostList
    if ($selected.Count -eq 0) { return }
    $lines = New-Object 'System.Collections.Generic.List[string]'
    $lines.Add("状态`t目标地址`t类型`t解析IP`t备注`t分组`t最后(ms)`t最小`t平均`t最大`t成功`t失败`t丢包%`t连续失败`t最后成功`t最后失败`t错误")
    for ($i = 0; $i -lt $selected.Count; $i++) {
        $h = $selected[$i]
        $avg = if ($null -ne $h.AvgRttMs) { $h.AvgRttMs.ToString('F1') } else { '-' }
        $lines.Add("$($h.StatusText)`t$($h.Target)`t$($h.Protocol)`t$($h.ResolvedIP)`t$($h.Description)`t$($h.GroupName)`t$($h.LastRttMs)`t$($h.MinRttMs)`t$avg`t$($h.MaxRttMs)`t$($h.SuccessCount)`t$($h.FailCount)`t$($h.PacketLossPct.ToString('F1'))%`t$($h.ConsecutiveFails)`t$($h.LastSuccessTimeText)`t$($h.LastFailTimeText)`t$($h.LastError)")
    }
    [System.Windows.Clipboard]::SetText(($lines.ToArray() -join "`r`n"))
})

$ui.MnuCmdPing.Add_Click({
    $sel = $ui.GridHosts.SelectedItem
    if ($null -eq $sel) { return }
    Start-Process -FilePath 'cmd.exe' -ArgumentList "/k title Ping $($sel.Host) && ping -t $($sel.Host)"
})

$ui.MnuClearHostStats.Add_Click({
    $selected = Get-SelectedHostList
    for ($i = 0; $i -lt $selected.Count; $i++) {
        $selected[$i].ResetStats()
    }
    Update-SummaryCounters
})

$ui.MnuDeleteHost.Add_Click({
    $selected = Get-SelectedHostList
    if ($selected.Count -eq 0) { return }
    $confirm = [System.Windows.MessageBox]::Show(
        $window,
        "确定删除选中的 $($selected.Count) 个主机吗？",
        '确认删除',
        [System.Windows.MessageBoxButton]::YesNo,
        [System.Windows.MessageBoxImage]::Question
    )
    if ($confirm -ne [System.Windows.MessageBoxResult]::Yes) { return }
    for ($i = 0; $i -lt $selected.Count; $i++) {
        $sel = $selected[$i]
        [void]$script:HostKeySet.Remove($sel.Key)
        [void]$script:Hosts.Remove($sel)
    }
    Refresh-GroupCombo
    Update-SummaryCounters
    Save-HostsToFile $HostsPath
})

$ui.BtnClearStateLog.Add_Click({
    $script:StateLog.Clear()
})

# Clean shutdown
$window.Add_Closing({
    $script:Timer.Stop()
    Cancel-AllInFlight
    [void](Apply-ConfigFromInputs $false)
})

# ---------------------------------------------------------------------------
# Initial Load & Show
# ---------------------------------------------------------------------------
if (Test-Path $HostsPath) {
    try {
        $lines = [System.IO.File]::ReadAllLines($HostsPath, [System.Text.Encoding]::UTF8)
        $parsed = Parse-HostLines $lines '' $null
        [void](Add-HostEntries $parsed.Entries)
    } catch {
    }
}
Refresh-GroupCombo
Update-SummaryCounters
$ui.LblRunState.Text = "就绪（间隔 $($script:Config.IntervalSec)s / 超时 $($script:Config.TimeoutMs)ms）— 点击「开始监控」启动"

$window.Dispatcher.Add_UnhandledException({
    param($sender, $e)
    $e.Handled = $true
    [System.Windows.MessageBox]::Show(
        $window,
        "运行发生异常: $($e.Exception.Message)`r`n`r`n$($e.Exception.GetType().FullName)",
        'Ping 监控工具错误',
        [System.Windows.MessageBoxButton]::OK,
        [System.Windows.MessageBoxImage]::Error
    ) | Out-Null
})

[void]$window.ShowDialog()
