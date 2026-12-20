#Requires -Version 5.1
<#
.SYNOPSIS
    PsMTR — 现代化 WPF 网络路由追踪与丢包诊断工具（复刻 WinMTR 核心功能）
    兼容 Windows PowerShell 5.1（免装环境，双击即用）
#>

$ErrorActionPreference = 'Stop'

$ScriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path
$XamlPath = Join-Path $ScriptDir 'MainWindow.xaml'
$ConfigPath = Join-Path $ScriptDir 'config.json'

Add-Type -AssemblyName PresentationFramework, PresentationCore, WindowsBase, System.Xml

# ---------------------------------------------------------------------------
# C# ViewModel (real INotifyPropertyChanged + typed numeric sorting)
# ---------------------------------------------------------------------------
$CSharpSource = @'
using System;
using System.Collections.Generic;
using System.Collections.ObjectModel;
using System.ComponentModel;
using System.Runtime.CompilerServices;

namespace PsMtrTool
{
    public class HopSample
    {
        public bool IsSuccess { get; set; }
        public int RttMs { get; set; }
        public DateTime Time { get; set; }
    }

    public class HopEntry : INotifyPropertyChanged
    {
        public event PropertyChangedEventHandler PropertyChanged;

        private int _hop;
        private string _currentIP = "";
        private string _hostname = "";
        private bool _resolveNames = true;
        private bool _isDestination;
        private int _sent;
        private int _recv;
        private double _lossPct;
        private int? _bestMs;
        private double? _avgMs;
        private int? _worstMs;
        private int? _lastMs;
        private long _rttSum;
        private readonly List<string> _seenIPs = new List<string>();
        private readonly List<HopSample> _samples = new List<HopSample>();
        private bool _inFlight;
        private DateTime _nextProbeAt = DateTime.MinValue;

        protected void OnPropertyChanged([CallerMemberName] string name = null)
        {
            var handler = PropertyChanged;
            if (handler != null) handler(this, new PropertyChangedEventArgs(name));
        }

        public int Hop
        {
            get { return _hop; }
            set { if (_hop != value) { _hop = value; OnPropertyChanged(); } }
        }

        public string CurrentIP
        {
            get { return _currentIP; }
            set
            {
                if (_currentIP != value)
                {
                    _currentIP = value;
                    _hostname = "";
                    if (!string.IsNullOrEmpty(value) && !_seenIPs.Contains(value))
                    {
                        _seenIPs.Add(value);
                        OnPropertyChanged("TooltipText");
                    }
                    OnPropertyChanged();
                    OnPropertyChanged("DisplayIP");
                    OnPropertyChanged("Hostname");
                    OnPropertyChanged("DisplayHostname");
                    OnPropertyChanged("LossLevel");
                }
            }
        }

        public string Hostname
        {
            get { return _hostname; }
            set
            {
                if (_hostname != value)
                {
                    _hostname = value;
                    OnPropertyChanged();
                    OnPropertyChanged("DisplayHostname");
                    OnPropertyChanged("TooltipText");
                }
            }
        }

        public bool ResolveNames
        {
            get { return _resolveNames; }
            set
            {
                if (_resolveNames != value)
                {
                    _resolveNames = value;
                    OnPropertyChanged();
                    OnPropertyChanged("DisplayHostname");
                }
            }
        }

        public bool IsDestination
        {
            get { return _isDestination; }
            set { if (_isDestination != value) { _isDestination = value; OnPropertyChanged(); } }
        }

        public string DisplayIP
        {
            get { return string.IsNullOrEmpty(_currentIP) ? "*" : _currentIP; }
        }

        public string DisplayHostname
        {
            get
            {
                if (string.IsNullOrEmpty(_currentIP)) return "No response from host";
                if (_resolveNames && !string.IsNullOrEmpty(_hostname)) return _hostname;
                return _currentIP;
            }
        }

        public string TooltipText
        {
            get
            {
                if (_seenIPs.Count == 0) return "暂无响应";
                string text = "节点 IP: " + string.Join(", ", _seenIPs);
                if (!string.IsNullOrEmpty(_hostname)) text = "主机名: " + _hostname + "\n" + text;
                if (_seenIPs.Count > 1) text += "\n（检测到多路径 / 负载均衡跳点）";
                return text;
            }
        }

        public int Sent
        {
            get { return _sent; }
            private set { if (_sent != value) { _sent = value; OnPropertyChanged(); } }
        }

        public int Recv
        {
            get { return _recv; }
            private set { if (_recv != value) { _recv = value; OnPropertyChanged(); } }
        }

        public double LossPct
        {
            get { return _lossPct; }
            private set
            {
                if (Math.Abs(_lossPct - value) > 0.001)
                {
                    _lossPct = value;
                    OnPropertyChanged();
                    OnPropertyChanged("LossPctText");
                    OnPropertyChanged("LossBarWidth");
                    OnPropertyChanged("LossLevel");
                }
            }
        }

        public string LossPctText
        {
            get { return string.Format("{0:F0}%", _lossPct); }
        }

        public double LossBarWidth
        {
            get
            {
                if (_sent == 0) return 0;
                double w = (_lossPct / 100.0) * 54.0;
                if (w < 0) return 0;
                if (w > 54.0) return 54.0;
                return w;
            }
        }

        public string LossLevel
        {
            get
            {
                if (_recv == 0 && _sent > 0) return "NoResponse";
                if (_lossPct >= 20.0) return "High";
                if (_lossPct > 0.0) return "Warn";
                return "Good";
            }
        }

        public int? BestMs
        {
            get { return _bestMs; }
            private set { if (_bestMs != value) { _bestMs = value; OnPropertyChanged(); } }
        }

        public double? AvgMs
        {
            get { return _avgMs; }
            private set { if (_avgMs != value) { _avgMs = value; OnPropertyChanged(); } }
        }

        public int? WorstMs
        {
            get { return _worstMs; }
            private set { if (_worstMs != value) { _worstMs = value; OnPropertyChanged(); } }
        }

        public int? LastMs
        {
            get { return _lastMs; }
            private set { if (_lastMs != value) { _lastMs = value; OnPropertyChanged(); } }
        }

        public List<HopSample> Samples { get { return _samples; } }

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

        public void RecordProbe(bool isSuccess, int rttMs, string replyIp, DateTime now)
        {
            Sent = _sent + 1;
            if (isSuccess)
            {
                if (!string.IsNullOrEmpty(replyIp) && replyIp != "0.0.0.0")
                {
                    if (_currentIP != replyIp)
                    {
                        CurrentIP = replyIp;
                    }
                    else if (!_seenIPs.Contains(replyIp))
                    {
                        _seenIPs.Add(replyIp);
                        OnPropertyChanged("TooltipText");
                    }
                }
                Recv = _recv + 1;
                LastMs = rttMs;
                _rttSum += rttMs;
                if (!_bestMs.HasValue || rttMs < _bestMs.Value) BestMs = rttMs;
                if (!_worstMs.HasValue || rttMs > _worstMs.Value) WorstMs = rttMs;
                AvgMs = (double)_rttSum / _recv;
            }
            else
            {
                LastMs = null;
            }

            LossPct = _sent > 0 ? ((double)(_sent - _recv) * 100.0 / _sent) : 0.0;
            OnPropertyChanged("LossBarWidth");
            OnPropertyChanged("LossLevel");

            _samples.Add(new HopSample { IsSuccess = isSuccess, RttMs = rttMs, Time = now });
            while (_samples.Count > 120)
            {
                _samples.RemoveAt(0);
            }
        }

        public void ResetStats()
        {
            _rttSum = 0;
            Sent = 0;
            Recv = 0;
            LossPct = 0.0;
            BestMs = null;
            AvgMs = null;
            WorstMs = null;
            LastMs = null;
            _samples.Clear();
            OnPropertyChanged("LossBarWidth");
            OnPropertyChanged("LossLevel");
        }
    }
}
'@

if (-not ('PsMtrTool.HopEntry' -as [type])) {
    Add-Type -TypeDefinition $CSharpSource -ReferencedAssemblies 'System'
}

# ---------------------------------------------------------------------------
# Configuration & History Helpers
# ---------------------------------------------------------------------------
$script:Config = [ordered]@{
    IntervalSec  = 1.0
    PingSize     = 64
    MaxLruHosts  = 128
    MaxHops      = 30
    TimeoutMs    = 1000
    ResolveNames = $true
    ShowIP       = $true
    History      = @('223.5.5.5', '119.29.29.29', '8.8.8.8', 'www.baidu.com')
}

function Load-Config {
    if (Test-Path $ConfigPath) {
        try {
            $raw = Get-Content -Path $ConfigPath -Raw -Encoding UTF8 | ConvertFrom-Json
            if ($null -ne $raw.IntervalSec)  { $v = [double]$raw.IntervalSec; if ($v -ge 0.2 -and $v -le 60) { $script:Config.IntervalSec = $v } }
            if ($null -ne $raw.PingSize)     { $v = [int]$raw.PingSize; if ($v -ge 32 -and $v -le 1472) { $script:Config.PingSize = $v } }
            if ($null -ne $raw.MaxLruHosts)  { $v = [int]$raw.MaxLruHosts; if ($v -ge 5 -and $v -le 500) { $script:Config.MaxLruHosts = $v } }
            if ($null -ne $raw.MaxHops)      { $v = [int]$raw.MaxHops; if ($v -ge 1 -and $v -le 64) { $script:Config.MaxHops = $v } }
            if ($null -ne $raw.TimeoutMs)    { $v = [int]$raw.TimeoutMs; if ($v -ge 100 -and $v -le 10000) { $script:Config.TimeoutMs = $v } }
            if ($null -ne $raw.ResolveNames) { $script:Config.ResolveNames = [bool]$raw.ResolveNames }
            if ($null -ne $raw.ShowIP)       { $script:Config.ShowIP = [bool]$raw.ShowIP }
            if ($null -ne $raw.History)      { $script:Config.History = @($raw.History | Where-Object { -not [string]::IsNullOrWhiteSpace($_) }) }
        } catch {
        }
    }
}

function Save-Config {
    try {
        $json = $script:Config | ConvertTo-Json -Depth 4
        $utf8Bom = New-Object System.Text.UTF8Encoding($true)
        [System.IO.File]::WriteAllText($ConfigPath, $json, $utf8Bom)
    } catch {
    }
}

function Escape-Html([string]$s) {
    if ($null -eq $s) { return '' }
    return [System.Net.WebUtility]::HtmlEncode($s)
}

function Build-PayloadBuffer([int]$size) {
    $buf = New-Object byte[] $size
    $pattern = [System.Text.Encoding]::ASCII.GetBytes('PsMTR-Diagnostic-Packet-')
    for ($i = 0; $i -lt $size; $i++) {
        $buf[$i] = $pattern[$i % $pattern.Length]
    }
    return $buf
}

# ---------------------------------------------------------------------------
# Report Formatters (WinMTR classic Text + HTML)
# ---------------------------------------------------------------------------
function Get-TextReport {
    $sb = New-Object System.Text.StringBuilder
    $nowText = [DateTime]::Now.ToString('yyyy-MM-dd HH:mm:ss')
    $destDisplay = if ([string]::IsNullOrWhiteSpace($script:TargetIPText)) { $script:TargetHost } else { "$($script:TargetHost) ($($script:TargetIPText))" }
    [void]$sb.AppendLine('|--------------------------------------------------------------------------------------------------|')
    [void]$sb.AppendLine('|                                      PsMTR Statistics                                            |')
    [void]$sb.AppendLine(("| Target: {0,-88} |" -f $destDisplay))
    [void]$sb.AppendLine(("| Generated: {0,-85} |" -f $nowText))
    [void]$sb.AppendLine('|--------------------------------------------------------------------------------------------------|')
    [void]$sb.AppendLine('|  # | Hostname                               | IP              | Loss% | Sent | Recv | Best | Avrg | Wrst | Last |')
    [void]$sb.AppendLine('|----|----------------------------------------|-----------------|-------|------|------|------|------|------|------|')

    foreach ($h in $script:Hops) {
        $hn = $h.DisplayHostname
        if ($hn.Length -gt 38) { $hn = $hn.Substring(0, 35) + '...' }
        $best = if ($null -ne $h.BestMs) { $h.BestMs.ToString() } else { '-' }
        $avg  = if ($null -ne $h.AvgMs)  { $h.AvgMs.ToString('F0') } else { '-' }
        $wrst = if ($null -ne $h.WorstMs) { $h.WorstMs.ToString() } else { '-' }
        $last = if ($null -ne $h.LastMs) { $h.LastMs.ToString() } else { '-' }
        $loss = $h.LossPct.ToString('F0') + '%'
        [void]$sb.AppendLine(("| {0,2} | {1,-38} | {2,-15} | {3,5} | {4,4} | {5,4} | {6,4} | {7,4} | {8,4} | {9,4} |" -f $h.Hop, $hn, $h.DisplayIP, $loss, $h.Sent, $h.Recv, $best, $avg, $wrst, $last))
    }
    [void]$sb.AppendLine('|--------------------------------------------------------------------------------------------------|')
    return $sb.ToString()
}

function Get-HtmlReport([bool]$standalone = $true) {
    $nowText = [DateTime]::Now.ToString('yyyy-MM-dd HH:mm:ss')
    $destDisplay = if ([string]::IsNullOrWhiteSpace($script:TargetIPText)) { $script:TargetHost } else { "$($script:TargetHost) ($($script:TargetIPText))" }
    $sb = New-Object System.Text.StringBuilder

    if ($standalone) {
        [void]$sb.AppendLine('<!DOCTYPE html><html lang="zh-CN"><head><meta charset="utf-8"><title>PsMTR Report</title>')
        [void]$sb.AppendLine('<style>body{font-family:"Microsoft YaHei UI",Segoe UI,sans-serif;background:#f3f5f8;padding:24px;color:#0f172a}h2{margin:0 0 6px}p.meta{color:#64748b;margin:0 0 16px;font-size:13px}table{border-collapse:collapse;width:100%;background:#fff;border-radius:8px;overflow:hidden;box-shadow:0 1px 3px rgba(0,0,0,.08)}th,td{padding:8px 12px;border-bottom:1px solid #e2e8f0;font-size:13px;text-align:right}th{background:#f8fafc;color:#475569;font-weight:600}td.left,th.left{text-align:left}td.mono{font-family:Consolas,monospace}.warn{background:#fffbeb}.high{background:#fef2f2;color:#991b1b}.none{background:#f8fafc;color:#64748b}</style></head><body>')
        [void]$sb.AppendLine("<h2>PsMTR 诊断报告 — $(Escape-Html $destDisplay)</h2>")
        [void]$sb.AppendLine("<p class='meta'>生成时间: $(Escape-Html $nowText) | 间隔: $($script:Config.IntervalSec)s | 包大小: $($script:Config.PingSize)B | 超时: $($script:Config.TimeoutMs)ms</p>")
    }

    [void]$sb.AppendLine('<table border="1" cellspacing="0" cellpadding="6" style="border-collapse:collapse;font-family:Segoe UI,Microsoft YaHei UI,sans-serif;font-size:12px;">')
    [void]$sb.AppendLine('<thead><tr><th>#</th><th class="left">Hostname</th><th class="left">IP</th><th>Loss%</th><th>Sent</th><th>Recv</th><th>Best</th><th>Avrg</th><th>Wrst</th><th>Last</th></tr></thead><tbody>')

    foreach ($h in $script:Hops) {
        $cls = switch ($h.LossLevel) {
            'Warn'       { ' class="warn" style="background:#fffbeb;"' }
            'High'       { ' class="high" style="background:#fef2f2;color:#991b1b;"' }
            'NoResponse' { ' class="none" style="background:#f8fafc;color:#64748b;"' }
            default      { '' }
        }
        $best = if ($null -ne $h.BestMs) { $h.BestMs.ToString() } else { '-' }
        $avg  = if ($null -ne $h.AvgMs)  { $h.AvgMs.ToString('F1') } else { '-' }
        $wrst = if ($null -ne $h.WorstMs) { $h.WorstMs.ToString() } else { '-' }
        $last = if ($null -ne $h.LastMs) { $h.LastMs.ToString() } else { '-' }
        [void]$sb.AppendLine("<tr$cls><td>$($h.Hop)</td><td class='left'>$(Escape-Html $h.DisplayHostname)</td><td class='left mono'>$(Escape-Html $h.DisplayIP)</td><td>$($h.LossPct.ToString('F0'))%</td><td>$($h.Sent)</td><td>$($h.Recv)</td><td>$best</td><td>$avg</td><td>$wrst</td><td>$last</td></tr>")
    }

    [void]$sb.AppendLine('</tbody></table>')
    if ($standalone) {
        [void]$sb.AppendLine('</body></html>')
    }
    return $sb.ToString()
}

# ---------------------------------------------------------------------------
# WinMTR Options Modal Dialog
# ---------------------------------------------------------------------------
function Show-OptionsDialog([System.Windows.Window]$owner) {
    $dlgXaml = @'
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation"
        xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
        Title="PsMTR 选项" Height="360" Width="400"
        WindowStartupLocation="CenterOwner" ResizeMode="NoResize"
        Background="#F8FAFC" FontFamily="Microsoft YaHei UI" FontSize="12">
    <Grid Margin="18">
        <Grid.RowDefinitions>
            <RowDefinition Height="Auto"/>
            <RowDefinition Height="Auto"/>
            <RowDefinition Height="Auto"/>
            <RowDefinition Height="Auto"/>
            <RowDefinition Height="Auto"/>
            <RowDefinition Height="Auto"/>
            <RowDefinition Height="Auto"/>
            <RowDefinition Height="*"/>
            <RowDefinition Height="Auto"/>
        </Grid.RowDefinitions>
        <Grid.ColumnDefinitions>
            <ColumnDefinition Width="165"/>
            <ColumnDefinition Width="*"/>
        </Grid.ColumnDefinitions>

        <TextBlock Grid.Row="0" Grid.Column="0" Text="探测间隔 Interval (秒):" VerticalAlignment="Center" Margin="0,0,0,10"/>
        <TextBox x:Name="TxtInterval" Grid.Row="0" Grid.Column="1" Padding="6,4" Margin="0,0,0,10" BorderBrush="#CBD5E1"/>

        <TextBlock Grid.Row="1" Grid.Column="0" Text="Ping 包大小 (bytes):" VerticalAlignment="Center" Margin="0,0,0,10"/>
        <TextBox x:Name="TxtSize" Grid.Row="1" Grid.Column="1" Padding="6,4" Margin="0,0,0,10" BorderBrush="#CBD5E1"/>

        <TextBlock Grid.Row="2" Grid.Column="0" Text="超时时间 Timeout (ms):" VerticalAlignment="Center" Margin="0,0,0,10"/>
        <TextBox x:Name="TxtTimeout" Grid.Row="2" Grid.Column="1" Padding="6,4" Margin="0,0,0,10" BorderBrush="#CBD5E1"/>

        <TextBlock Grid.Row="3" Grid.Column="0" Text="最大跳数 Max Hops:" VerticalAlignment="Center" Margin="0,0,0,10"/>
        <TextBox x:Name="TxtMaxHops" Grid.Row="3" Grid.Column="1" Padding="6,4" Margin="0,0,0,10" BorderBrush="#CBD5E1"/>

        <TextBlock Grid.Row="4" Grid.Column="0" Text="历史主机最大记录数 (LRU):" VerticalAlignment="Center" Margin="0,0,0,10"/>
        <TextBox x:Name="TxtMaxLru" Grid.Row="4" Grid.Column="1" Padding="6,4" Margin="0,0,0,10" BorderBrush="#CBD5E1"/>

        <CheckBox x:Name="ChkResolve" Grid.Row="5" Grid.Column="0" Grid.ColumnSpan="2" Content="反向解析主机名 (Resolve names)" Margin="0,4,0,6"/>
        <CheckBox x:Name="ChkShowIP" Grid.Row="6" Grid.Column="0" Grid.ColumnSpan="2" Content="表格中单独显示 IP 地址列" Margin="0,2,0,10"/>

        <StackPanel Grid.Row="8" Grid.Column="0" Grid.ColumnSpan="2" Orientation="Horizontal" HorizontalAlignment="Right">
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

    $txtInterval = $dlg.FindName('TxtInterval')
    $txtSize     = $dlg.FindName('TxtSize')
    $txtTimeout  = $dlg.FindName('TxtTimeout')
    $txtMaxHops  = $dlg.FindName('TxtMaxHops')
    $txtMaxLru   = $dlg.FindName('TxtMaxLru')
    $chkResolve  = $dlg.FindName('ChkResolve')
    $chkShowIP   = $dlg.FindName('ChkShowIP')
    $btnOk       = $dlg.FindName('BtnOk')

    $txtInterval.Text = $script:Config.IntervalSec.ToString()
    $txtSize.Text     = $script:Config.PingSize.ToString()
    $txtTimeout.Text  = $script:Config.TimeoutMs.ToString()
    $txtMaxHops.Text  = $script:Config.MaxHops.ToString()
    $txtMaxLru.Text   = $script:Config.MaxLruHosts.ToString()
    $chkResolve.IsChecked = [bool]$script:Config.ResolveNames
    $chkShowIP.IsChecked  = [bool]$script:Config.ShowIP

    $btnOk.Add_Click({
        $iVal = 0.0; $sz = 0; $to = 0; $mh = 0; $lru = 0
        if (-not [double]::TryParse($txtInterval.Text.Trim(), [ref]$iVal) -or $iVal -lt 0.2 -or $iVal -gt 60) {
            [System.Windows.MessageBox]::Show($dlg, '探测间隔需在 0.2 - 60 秒之间。', '提示') | Out-Null; return
        }
        if (-not [int]::TryParse($txtSize.Text.Trim(), [ref]$sz) -or $sz -lt 32 -or $sz -gt 1472) {
            [System.Windows.MessageBox]::Show($dlg, 'Ping 包大小需在 32 - 1472 字节之间。', '提示') | Out-Null; return
        }
        if (-not [int]::TryParse($txtTimeout.Text.Trim(), [ref]$to) -or $to -lt 100 -or $to -gt 10000) {
            [System.Windows.MessageBox]::Show($dlg, '超时时间需在 100 - 10000 ms 之间。', '提示') | Out-Null; return
        }
        if (-not [int]::TryParse($txtMaxHops.Text.Trim(), [ref]$mh) -or $mh -lt 1 -or $mh -gt 64) {
            [System.Windows.MessageBox]::Show($dlg, '最大跳数需在 1 - 64 之间。', '提示') | Out-Null; return
        }
        if (-not [int]::TryParse($txtMaxLru.Text.Trim(), [ref]$lru) -or $lru -lt 5 -or $lru -gt 500) {
            [System.Windows.MessageBox]::Show($dlg, '历史主机数需在 5 - 500 之间。', '提示') | Out-Null; return
        }
        $script:Config.IntervalSec  = $iVal
        $script:Config.PingSize     = $sz
        $script:Config.TimeoutMs    = $to
        $script:Config.MaxHops      = $mh
        $script:Config.MaxLruHosts  = $lru
        $script:Config.ResolveNames = [bool]$chkResolve.IsChecked
        $script:Config.ShowIP       = [bool]$chkShowIP.IsChecked
        Save-Config
        $dlg.DialogResult = $true
        $dlg.Close()
    })

    return ($dlg.ShowDialog() -eq $true)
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

$controlNames = @(
    'CmbHost', 'BtnStartStop', 'BtnReset', 'BtnOptions', 'ChkResolveNames',
    'BtnCopyText', 'BtnCopyHtml', 'BtnExportText', 'BtnExportHtml',
    'LblTargetIP', 'LblHopCount', 'LblCycles', 'LblDestLoss', 'LblDestRtt', 'LblElapsed',
    'DotStatus', 'LblStatus', 'LblParams',
    'GridHops', 'MnuCopyIP', 'MnuCopyHost', 'MnuCopyRow', 'MnuCmdPing',
    'LblChartTitle', 'LblChartStats', 'ChartCanvas'
)
$ui = @{}
foreach ($n in $controlNames) {
    $ui[$n] = $window.FindName($n)
}

# Runtime state
$script:Hops = New-Object 'System.Collections.ObjectModel.ObservableCollection[PsMtrTool.HopEntry]'
$script:InFlight = New-Object 'System.Collections.Generic.List[object]'
$script:PtrCache = @{}
$script:PtrInFlight = New-Object 'System.Collections.Generic.List[object]'
$script:PtrPendingSet = New-Object 'System.Collections.Generic.HashSet[string]'
$script:TargetDnsTask = $null

$script:IsRunning = $false
$script:TargetHost = ''
$script:TargetIP = $null
$script:TargetIPText = ''
$script:DestinationHop = 0
$script:DiscoveredLimit = 0
$script:StartedAt = $null
$script:PayloadBuffer = Build-PayloadBuffer ([int]$script:Config.PingSize)

$ui.GridHops.ItemsSource = $script:Hops
$ui.ChkResolveNames.IsChecked = [bool]$script:Config.ResolveNames

function Refresh-HistoryDropdown {
    $currentText = $ui.CmbHost.Text
    $ui.CmbHost.Items.Clear()
    foreach ($item in $script:Config.History) {
        [void]$ui.CmbHost.Items.Add($item)
    }
    $ui.CmbHost.Text = $currentText
}

function Add-HostToHistory([string]$h) {
    $clean = $h.Trim()
    if ([string]::IsNullOrWhiteSpace($clean)) { return }
    $list = New-Object 'System.Collections.Generic.List[string]'
    $list.Add($clean)
    foreach ($old in $script:Config.History) {
        if ($old -ne $clean -and $list.Count -lt $script:Config.MaxLruHosts) {
            $list.Add($old)
        }
    }
    $script:Config.History = @($list.ToArray())
    Save-Config
    Refresh-HistoryDropdown
}

function Apply-ColumnVisibility {
    # IP column is index 2
    if ($ui.GridHops.Columns.Count -ge 3) {
        $ui.GridHops.Columns[2].Visibility = if ($script:Config.ShowIP) {
            [System.Windows.Visibility]::Visible
        } else {
            [System.Windows.Visibility]::Collapsed
        }
    }
    $ui.LblParams.Text = "间隔: $($script:Config.IntervalSec)s  |  包大小: $($script:Config.PingSize)B  |  超时: $($script:Config.TimeoutMs)ms  |  最大跳数: $($script:Config.MaxHops)"
}

Refresh-HistoryDropdown
if ($script:Config.History.Count -gt 0) {
    $ui.CmbHost.Text = $script:Config.History[0]
}
Apply-ColumnVisibility

# ---------------------------------------------------------------------------
# Latency Sparkline Renderer (pure WPF Canvas, zero external libs)
# ---------------------------------------------------------------------------
function Draw-LatencyChart {
    $canvas = $ui.ChartCanvas
    $canvas.Children.Clear()

    $w = $canvas.ActualWidth
    $h = $canvas.ActualHeight
    if ($w -lt 80 -or $h -lt 50) { return }

    $hop = $ui.GridHops.SelectedItem
    if ($null -eq $hop -and $script:Hops.Count -gt 0) {
        $hop = $script:Hops | Where-Object { $_.IsDestination } | Select-Object -First 1
        if ($null -eq $hop) { $hop = $script:Hops[$script:Hops.Count - 1] }
    }

    if ($null -eq $hop -or $hop.Samples.Count -eq 0) {
        $ui.LblChartTitle.Text = if ($null -ne $hop) { "节点延迟趋势图 — Hop #$($hop.Hop) $($hop.DisplayHostname)" } else { '节点延迟趋势图（选中任意一跳查看实时 RTT 与丢包波动）' }
        $ui.LblChartStats.Text = ''
        $hint = New-Object System.Windows.Controls.TextBlock
        $hint.Text = '等待采样数据...'
        $hint.Foreground = [System.Windows.Media.Brushes]::SlateGray
        [System.Windows.Controls.Canvas]::SetLeft($hint, 16)
        [System.Windows.Controls.Canvas]::SetTop($hint, ($h / 2) - 8)
        [void]$canvas.Children.Add($hint)
        return
    }

    $samples = $hop.Samples
    $best = if ($null -ne $hop.BestMs) { "$($hop.BestMs)ms" } else { '-' }
    $avg  = if ($null -ne $hop.AvgMs)  { "$($hop.AvgMs.ToString('F1'))ms" } else { '-' }
    $wrst = if ($null -ne $hop.WorstMs) { "$($hop.WorstMs)ms" } else { '-' }
    $ui.LblChartTitle.Text = "节点延迟趋势图 — Hop #$($hop.Hop) $($hop.DisplayHostname) ($($hop.DisplayIP))"
    $ui.LblChartStats.Text = "Best $best | Avrg $avg | Wrst $wrst | 最近 $($samples.Count) 次"

    $padLeft = 44.0
    $padRight = 14.0
    $padTop = 14.0
    $padBottom = 16.0
    $plotW = [Math]::Max(10.0, $w - $padLeft - $padRight)
    $plotH = [Math]::Max(10.0, $h - $padTop - $padBottom)

    $maxRtt = 10
    foreach ($s in $samples) {
        if ($s.IsSuccess -and $s.RttMs -gt $maxRtt) { $maxRtt = $s.RttMs }
    }
    $yMax = [Math]::Max(10.0, [Math]::Ceiling($maxRtt * 1.15 / 10.0) * 10.0)

    # Horizontal gridlines (0%, 50%, 100%)
    $gridBrush = [System.Windows.Media.SolidColorBrush]::new([System.Windows.Media.Color]::FromRgb(226, 232, 240))
    $labelBrush = [System.Windows.Media.SolidColorBrush]::new([System.Windows.Media.Color]::FromRgb(100, 116, 139))
    foreach ($frac in @(0.0, 0.5, 1.0)) {
        $y = $padTop + $plotH * (1.0 - $frac)
        $line = New-Object System.Windows.Shapes.Line
        $line.X1 = $padLeft; $line.X2 = $padLeft + $plotW
        $line.Y1 = $y; $line.Y2 = $y
        $line.Stroke = $gridBrush
        $line.StrokeThickness = 1
        [void]$canvas.Children.Add($line)

        $lbl = New-Object System.Windows.Controls.TextBlock
        $lbl.Text = "$([int]($yMax * $frac))"
        $lbl.FontSize = 10
        $lbl.FontFamily = New-Object System.Windows.Media.FontFamily('Consolas')
        $lbl.Foreground = $labelBrush
        [System.Windows.Controls.Canvas]::SetLeft($lbl, 6)
        [System.Windows.Controls.Canvas]::SetTop($lbl, $y - 7)
        [void]$canvas.Children.Add($lbl)
    }

    $count = $samples.Count
    $stepX = if ($count -gt 1) { $plotW / ($count - 1) } else { 0.0 }
    $lossBrush = [System.Windows.Media.SolidColorBrush]::new([System.Windows.Media.Color]::FromArgb(190, 239, 68, 68))
    $lineBrush = [System.Windows.Media.SolidColorBrush]::new([System.Windows.Media.Color]::FromRgb(37, 99, 235))
    $dotBrush  = [System.Windows.Media.SolidColorBrush]::new([System.Windows.Media.Color]::FromRgb(29, 78, 216))

    # Break polyline cleanly on lost packets + draw red vertical loss bars
    $segPoints = New-Object System.Windows.Media.PointCollection
    for ($i = 0; $i -lt $count; $i++) {
        $s = $samples[$i]
        $x = if ($count -gt 1) { $padLeft + $i * $stepX } else { $padLeft + $plotW * 0.5 }
        if (-not $s.IsSuccess) {
            if ($segPoints.Count -gt 1) {
                $pl = New-Object System.Windows.Shapes.Polyline
                $pl.Stroke = $lineBrush
                $pl.StrokeThickness = 2
                $pl.Points = $segPoints
                [void]$canvas.Children.Add($pl)
            }
            $segPoints = New-Object System.Windows.Media.PointCollection

            $rect = New-Object System.Windows.Shapes.Rectangle
            $rect.Width = [Math]::Max(2.0, [Math]::Min(6.0, $(if ($stepX -gt 0) { $stepX * 0.5 } else { 5.0 })))
            $rect.Height = $plotH
            $rect.Fill = $lossBrush
            [System.Windows.Controls.Canvas]::SetLeft($rect, $x - ($rect.Width / 2.0))
            [System.Windows.Controls.Canvas]::SetTop($rect, $padTop)
            [void]$canvas.Children.Add($rect)
        } else {
            $y = $padTop + $plotH * (1.0 - ([Math]::Min($yMax, $s.RttMs) / $yMax))
            $segPoints.Add([System.Windows.Point]::new($x, $y))
            if ($count -le 40) {
                $dot = New-Object System.Windows.Shapes.Ellipse
                $dot.Width = 5; $dot.Height = 5
                $dot.Fill = $dotBrush
                [System.Windows.Controls.Canvas]::SetLeft($dot, $x - 2.5)
                [System.Windows.Controls.Canvas]::SetTop($dot, $y - 2.5)
                [void]$canvas.Children.Add($dot)
            }
        }
    }
    if ($segPoints.Count -gt 1) {
        $pl = New-Object System.Windows.Shapes.Polyline
        $pl.Stroke = $lineBrush
        $pl.StrokeThickness = 2
        $pl.Points = $segPoints
        [void]$canvas.Children.Add($pl)
    }
}

# ---------------------------------------------------------------------------
# Async MTR Engine (Parallel TTL Probes + Async PTR Reverse DNS)
# ---------------------------------------------------------------------------
function Dispose-InFlight {
    for ($i = $script:InFlight.Count - 1; $i -ge 0; $i--) {
        $job = $script:InFlight[$i]
        try {
            $job.Ping.SendAsyncCancel()
            $job.Ping.Dispose()
        } catch {}
        $job.Entry.InFlight = $false
    }
    $script:InFlight.Clear()
    $script:PtrInFlight.Clear()
    $script:PtrPendingSet.Clear()
    $script:TargetDnsTask = $null
}

function Ensure-HopsUpTo([int]$maxHop) {
    while ($script:Hops.Count -lt $maxHop) {
        $hopNum = $script:Hops.Count + 1
        $e = New-Object PsMtrTool.HopEntry
        $e.Hop = $hopNum
        $e.ResolveNames = [bool]$script:Config.ResolveNames
        $script:Hops.Add($e)
    }
}

function Queue-PtrLookup([string]$ip) {
    if (-not $script:Config.ResolveNames) { return }
    if ([string]::IsNullOrWhiteSpace($ip) -or $ip -eq '0.0.0.0') { return }
    if ($script:PtrCache.ContainsKey($ip)) {
        foreach ($h in $script:Hops) {
            if ($h.CurrentIP -eq $ip -and [string]::IsNullOrEmpty($h.Hostname)) {
                $h.Hostname = $script:PtrCache[$ip]
            }
        }
        return
    }
    if ($script:PtrPendingSet.Contains($ip)) { return }
    [void]$script:PtrPendingSet.Add($ip)
    try {
        $task = [System.Net.Dns]::GetHostEntryAsync($ip)
        $script:PtrInFlight.Add([PSCustomObject]@{ IP = $ip; Task = $task })
    } catch {
        $script:PtrCache[$ip] = $ip
    }
}

function Send-HopProbe($entry) {
    if ($null -eq $script:TargetIP -or $entry.InFlight) { return }
    try {
        $ping = New-Object System.Net.NetworkInformation.Ping
        $opts = New-Object System.Net.NetworkInformation.PingOptions($entry.Hop, $false)
        $sw = [System.Diagnostics.Stopwatch]::StartNew()
        $task = $ping.SendPingAsync($script:TargetIP, [int]$script:Config.TimeoutMs, $script:PayloadBuffer, $opts)
        $entry.InFlight = $true
        $script:InFlight.Add([PSCustomObject]@{
            Entry     = $entry
            Ping      = $ping
            Task      = $task
            Stopwatch = $sw
            TimeoutMs = [int]$script:Config.TimeoutMs
        })
    } catch {
        $entry.InFlight = $false
        $entry.RecordProbe($false, 0, '', [DateTime]::Now)
        $entry.NextProbeAt = [DateTime]::Now.AddSeconds($script:Config.IntervalSec)
    }
}

function Update-Kpis {
    $ui.LblTargetIP.Text = if ([string]::IsNullOrWhiteSpace($script:TargetIPText)) { '-' } else { $script:TargetIPText }
    $ui.LblHopCount.Text = "$($script:Hops.Count)"

    $maxSent = 0
    foreach ($h in $script:Hops) {
        if ($h.Sent -gt $maxSent) { $maxSent = $h.Sent }
    }
    $ui.LblCycles.Text = "$maxSent"

    $dest = $script:Hops | Where-Object { $_.IsDestination } | Select-Object -First 1
    if ($null -ne $dest -and $dest.Sent -gt 0) {
        $ui.LblDestLoss.Text = "$($dest.LossPct.ToString('F0'))%"
        $ui.LblDestLoss.Foreground = if ($dest.LossPct -ge 20) {
            [System.Windows.Media.Brushes]::Crimson
        } elseif ($dest.LossPct -gt 0) {
            [System.Windows.Media.Brushes]::DarkOrange
        } else {
            [System.Windows.Media.SolidColorBrush]::new([System.Windows.Media.Color]::FromRgb(22, 163, 74))
        }
        $avg = if ($null -ne $dest.AvgMs) { "$($dest.AvgMs.ToString('F1'))ms" } else { '-' }
        $last = if ($null -ne $dest.LastMs) { "$($dest.LastMs)ms" } else { '-' }
        $ui.LblDestRtt.Text = "$avg / $last"
    } else {
        $ui.LblDestLoss.Text = '-'
        $ui.LblDestLoss.Foreground = [System.Windows.Media.Brushes]::SlateGray
        $ui.LblDestRtt.Text = '-'
    }

    if ($script:IsRunning -and $null -ne $script:StartedAt) {
        $ts = [DateTime]::Now - $script:StartedAt
        $ui.LblElapsed.Text = $ts.ToString('hh\:mm\:ss')
    }
}

function Stop-Tracing([string]$statusMsg = '已停止') {
    $script:IsRunning = $false
    Dispose-InFlight
    $ui.BtnStartStop.Content = '▶ 开始'
    $ui.BtnStartStop.Style = $window.FindResource('PrimaryBtn')
    $ui.DotStatus.Fill = [System.Windows.Media.SolidColorBrush]::new([System.Windows.Media.Color]::FromRgb(148, 163, 184))
    $ui.LblStatus.Text = $statusMsg
    $ui.CmbHost.IsEnabled = $true
}

function Start-Tracing {
    $target = $ui.CmbHost.Text.Trim()
    if ([string]::IsNullOrWhiteSpace($target)) {
        [System.Windows.MessageBox]::Show($window, '请输入要诊断的目标域名或 IP 地址。', '提示') | Out-Null
        return
    }

    Dispose-InFlight
    $script:Hops.Clear()
    $script:TargetHost = $target
    $script:TargetIP = $null
    $script:TargetIPText = ''
    $script:DestinationHop = 0
    $script:DiscoveredLimit = [Math]::Min(20, [int]$script:Config.MaxHops)
    $script:StartedAt = [DateTime]::Now
    $script:PayloadBuffer = Build-PayloadBuffer ([int]$script:Config.PingSize)
    $script:IsRunning = $true

    Add-HostToHistory $target

    $ui.BtnStartStop.Content = '■ 停止'
    $ui.BtnStartStop.Style = $window.FindResource('StopBtn')
    $ui.DotStatus.Fill = [System.Windows.Media.SolidColorBrush]::new([System.Windows.Media.Color]::FromRgb(22, 163, 74))
    $ui.CmbHost.IsEnabled = $false

    $parsedIp = $null
    if ([System.Net.IPAddress]::TryParse($target, [ref]$parsedIp)) {
        $script:TargetIP = $parsedIp
        $script:TargetIPText = $parsedIp.ToString()
        $ui.LblStatus.Text = "正在追踪 $target ($($script:TargetIPText)) ..."
        Ensure-HopsUpTo $script:DiscoveredLimit
    } else {
        $ui.LblStatus.Text = "正在解析目标域名 $target ..."
        try {
            $script:TargetDnsTask = [System.Net.Dns]::GetHostAddressesAsync($target)
        } catch {
            Stop-Tracing "域名解析失败: $($_.Exception.Message)"
        }
    }
    Update-Kpis
    Draw-LatencyChart
}

function Process-MtrTick {
    $now = [DateTime]::Now
    $needChartRedraw = $false

    # 1. Finish target DNS lookup
    if ($null -ne $script:TargetDnsTask -and $script:TargetDnsTask.IsCompleted) {
        $t = $script:TargetDnsTask
        $script:TargetDnsTask = $null
        if ($t.IsFaulted -or $t.IsCanceled) {
            $err = if ($t.Exception -and $t.Exception.InnerException) { $t.Exception.InnerException.Message } else { '域名解析失败' }
            Stop-Tracing "解析 $($script:TargetHost) 失败: $err"
            return
        }
        $addrs = $t.Result
        $picked = $addrs | Where-Object { $_.AddressFamily -eq [System.Net.Sockets.AddressFamily]::InterNetwork } | Select-Object -First 1
        if ($null -eq $picked -and $addrs.Length -gt 0) { $picked = $addrs[0] }
        if ($null -eq $picked) {
            Stop-Tracing "未解析到有效 IP: $($script:TargetHost)"
            return
        }
        $script:TargetIP = $picked
        $script:TargetIPText = $picked.ToString()
        $ui.LblStatus.Text = "正在追踪 $($script:TargetHost) ($($script:TargetIPText)) ..."
        Ensure-HopsUpTo $script:DiscoveredLimit
    }

    # 2. Complete async PTR reverse DNS lookups
    for ($i = $script:PtrInFlight.Count - 1; $i -ge 0; $i--) {
        $p = $script:PtrInFlight[$i]
        if ($p.Task.IsCompleted) {
            $script:PtrInFlight.RemoveAt($i)
            [void]$script:PtrPendingSet.Remove($p.IP)
            $resolvedName = $p.IP
            if (-not $p.Task.IsFaulted -and -not $p.Task.IsCanceled -and $p.Task.Result) {
                $hn = $p.Task.Result.HostName
                if (-not [string]::IsNullOrWhiteSpace($hn)) { $resolvedName = $hn }
            }
            $script:PtrCache[$p.IP] = $resolvedName
            foreach ($hop in $script:Hops) {
                if ($hop.CurrentIP -eq $p.IP) { $hop.Hostname = $resolvedName }
            }
        }
    }

    # 3. Complete in-flight TTL probes
    for ($i = $script:InFlight.Count - 1; $i -ge 0; $i--) {
        $job = $script:InFlight[$i]
        $elapsed = $job.Stopwatch.ElapsedMilliseconds
        if ($job.Task.IsCompleted -or $elapsed -ge ($job.TimeoutMs + 1000)) {
            $script:InFlight.RemoveAt($i)
            $hop = $job.Entry
            $hop.InFlight = $false

            $ok = $false
            $rtt = 0
            $replyIp = ''
            $reachedDest = $false

            if ($job.Task.IsCompleted -and -not $job.Task.IsFaulted -and -not $job.Task.IsCanceled) {
                $reply = $job.Task.Result
                $st = $reply.Status
                if ($st -eq [System.Net.NetworkInformation.IPStatus]::TtlExpired -or $st -eq [System.Net.NetworkInformation.IPStatus]::TimeExceeded) {
                    $ok = $true
                    # Windows IcmpSendEcho often returns RoundtripTime=0 for TtlExpired; fall back to Stopwatch
                    $rtt = if ($reply.RoundtripTime -gt 0) { [int]$reply.RoundtripTime } else { [int][Math]::Max(1, $elapsed) }
                    if ($reply.Address) { $replyIp = $reply.Address.ToString() }
                } elseif ($st -eq [System.Net.NetworkInformation.IPStatus]::Success) {
                    $ok = $true
                    $rtt = [int][Math]::Max(0, $reply.RoundtripTime)
                    if ($reply.Address) { $replyIp = $reply.Address.ToString() }
                    $reachedDest = $true
                }
            }

            try {
                if (-not $job.Task.IsCompleted) { $job.Ping.SendAsyncCancel() }
                $job.Ping.Dispose()
            } catch {}

            $hop.RecordProbe($ok, $rtt, $replyIp, $now)
            if ($ok -and -not [string]::IsNullOrEmpty($replyIp)) {
                Queue-PtrLookup $replyIp
            }

            if ($reachedDest) {
                if ($script:DestinationHop -eq 0 -or $hop.Hop -lt $script:DestinationHop) {
                    $script:DestinationHop = $hop.Hop
                    for ($k = $script:Hops.Count - 1; $k -ge 0; $k--) {
                        $hItem = $script:Hops[$k]
                        $hItem.IsDestination = ($hItem.Hop -eq $script:DestinationHop)
                        if ($hItem.Hop -gt $script:DestinationHop) {
                            $script:Hops.RemoveAt($k)
                        }
                    }
                    $ui.LblStatus.Text = "正在追踪 $($script:TargetHost) ($($script:TargetIPText)) — 共 $($script:DestinationHop) 跳到达终点"
                }
            }

            $hop.NextProbeAt = $now.AddSeconds($script:Config.IntervalSec)
            $needChartRedraw = $true
        }
    }

    # 4. Expand discovery hops if destination not yet reached beyond current limit
    if ($script:IsRunning -and $null -ne $script:TargetIP -and $script:DestinationHop -eq 0) {
        if ($script:DiscoveredLimit -lt [int]$script:Config.MaxHops) {
            $lastHop = if ($script:Hops.Count -gt 0) { $script:Hops[$script:Hops.Count - 1] } else { $null }
            if ($null -ne $lastHop -and $lastHop.Sent -ge 1) {
                $script:DiscoveredLimit = [Math]::Min([int]$script:Config.MaxHops, $script:DiscoveredLimit + 5)
                Ensure-HopsUpTo $script:DiscoveredLimit
            }
        }
    }

    # 5. Dispatch due hop probes concurrently
    if ($script:IsRunning -and $null -ne $script:TargetIP) {
        $hopCount = $script:Hops.Count
        for ($i = 0; $i -lt $hopCount; $i++) {
            $h = $script:Hops[$i]
            if (-not $h.InFlight -and $h.NextProbeAt -le $now) {
                Send-HopProbe $h
            }
        }
    }

    Update-Kpis
    if ($needChartRedraw) { Draw-LatencyChart }
}

$script:Timer = New-Object System.Windows.Threading.DispatcherTimer
$script:Timer.Interval = [TimeSpan]::FromMilliseconds(120)
$script:Timer.Add_Tick({ Process-MtrTick })
$script:Timer.Start()

# ---------------------------------------------------------------------------
# UI Events
# ---------------------------------------------------------------------------
$ui.BtnStartStop.Add_Click({
    if ($script:IsRunning) {
        Stop-Tracing "已停止追踪 $($script:TargetHost)"
    } else {
        Start-Tracing
    }
})

$ui.CmbHost.Add_KeyDown({
    if ($_.Key -eq [System.Windows.Input.Key]::Enter -and -not $script:IsRunning) {
        Start-Tracing
    }
})

$ui.BtnReset.Add_Click({
    foreach ($h in $script:Hops) { $h.ResetStats() }
    if ($script:IsRunning) {
        $script:StartedAt = [DateTime]::Now
        foreach ($h in $script:Hops) { $h.NextProbeAt = [DateTime]::MinValue }
    }
    Update-Kpis
    Draw-LatencyChart
})

$ui.BtnOptions.Add_Click({
    if (Show-OptionsDialog $window) {
        $ui.ChkResolveNames.IsChecked = [bool]$script:Config.ResolveNames
        foreach ($h in $script:Hops) {
            $h.ResolveNames = [bool]$script:Config.ResolveNames
            if ($script:Config.ResolveNames -and -not [string]::IsNullOrEmpty($h.CurrentIP)) {
                Queue-PtrLookup $h.CurrentIP
            }
        }
        $script:PayloadBuffer = Build-PayloadBuffer ([int]$script:Config.PingSize)
        Apply-ColumnVisibility
        if ($script:IsRunning -and $script:DestinationHop -eq 0 -and $script:Hops.Count -lt [int]$script:Config.MaxHops) {
            $script:DiscoveredLimit = [Math]::Min([int]$script:Config.MaxHops, $script:Hops.Count + 5)
            Ensure-HopsUpTo $script:DiscoveredLimit
        }
    }
})

$ui.ChkResolveNames.Add_Click({
    $script:Config.ResolveNames = [bool]$ui.ChkResolveNames.IsChecked
    Save-Config
    foreach ($h in $script:Hops) {
        $h.ResolveNames = [bool]$script:Config.ResolveNames
        if ($script:Config.ResolveNames -and -not [string]::IsNullOrEmpty($h.CurrentIP)) {
            Queue-PtrLookup $h.CurrentIP
        }
    }
    Draw-LatencyChart
})

$ui.BtnCopyText.Add_Click({
    if ($script:Hops.Count -eq 0) { return }
    [System.Windows.Clipboard]::SetText((Get-TextReport))
    $ui.LblStatus.Text = '已复制纯文本 WinMTR 报告到剪贴板'
})

$ui.BtnCopyHtml.Add_Click({
    if ($script:Hops.Count -eq 0) { return }
    [System.Windows.Clipboard]::SetText((Get-HtmlReport $false))
    $ui.LblStatus.Text = '已复制 HTML 表格报告到剪贴板'
})

$ui.BtnExportText.Add_Click({
    if ($script:Hops.Count -eq 0) { return }
    $sfd = New-Object Microsoft.Win32.SaveFileDialog
    $sfd.Title = '导出 TXT 报告'
    $sfd.Filter = '文本报告 (*.txt)|*.txt'
    $sfd.FileName = "psmtr_$($script:TargetHost -replace '[^\w\.-]','_')_$([DateTime]::Now.ToString('yyyyMMdd_HHmmss')).txt"
    if ($sfd.ShowDialog($window) -eq $true) {
        $utf8Bom = New-Object System.Text.UTF8Encoding($true)
        [System.IO.File]::WriteAllText($sfd.FileName, (Get-TextReport), $utf8Bom)
        $ui.LblStatus.Text = "已导出 TXT 报告: $($sfd.FileName)"
    }
})

$ui.BtnExportHtml.Add_Click({
    if ($script:Hops.Count -eq 0) { return }
    $sfd = New-Object Microsoft.Win32.SaveFileDialog
    $sfd.Title = '导出 HTML 报告'
    $sfd.Filter = 'HTML 网页报告 (*.html)|*.html'
    $sfd.FileName = "psmtr_$($script:TargetHost -replace '[^\w\.-]','_')_$([DateTime]::Now.ToString('yyyyMMdd_HHmmss')).html"
    if ($sfd.ShowDialog($window) -eq $true) {
        $utf8Bom = New-Object System.Text.UTF8Encoding($true)
        [System.IO.File]::WriteAllText($sfd.FileName, (Get-HtmlReport $true), $utf8Bom)
        $ui.LblStatus.Text = "已导出 HTML 报告: $($sfd.FileName)"
    }
})

# Selection & Canvas resize
$ui.GridHops.Add_SelectionChanged({ Draw-LatencyChart })
$ui.ChartCanvas.Add_SizeChanged({ Draw-LatencyChart })

# Context menu actions
$ui.MnuCopyIP.Add_Click({
    $sel = $ui.GridHops.SelectedItem
    if ($null -ne $sel -and -not [string]::IsNullOrEmpty($sel.CurrentIP)) {
        [System.Windows.Clipboard]::SetText($sel.CurrentIP)
        $ui.LblStatus.Text = "已复制 IP: $($sel.CurrentIP)"
    }
})

$ui.MnuCopyHost.Add_Click({
    $sel = $ui.GridHops.SelectedItem
    if ($null -ne $sel) {
        [System.Windows.Clipboard]::SetText($sel.DisplayHostname)
        $ui.LblStatus.Text = "已复制主机名: $($sel.DisplayHostname)"
    }
})

$ui.MnuCopyRow.Add_Click({
    $sel = $ui.GridHops.SelectedItem
    if ($null -ne $sel) {
        $line = "$($sel.Hop)`t$($sel.DisplayHostname)`t$($sel.DisplayIP)`t$($sel.LossPctText)`t$($sel.Sent)`t$($sel.Recv)`t$($sel.BestMs)`t$(if($null -ne $sel.AvgMs){$sel.AvgMs.ToString('F1')}else{'-'})`t$($sel.WorstMs)`t$($sel.LastMs)"
        [System.Windows.Clipboard]::SetText($line)
        $ui.LblStatus.Text = "已复制 Hop #$($sel.Hop) 统计行"
    }
})

$ui.MnuCmdPing.Add_Click({
    $sel = $ui.GridHops.SelectedItem
    if ($null -ne $sel -and -not [string]::IsNullOrEmpty($sel.CurrentIP)) {
        Start-Process -FilePath 'cmd.exe' -ArgumentList "/k title Ping $($sel.CurrentIP) && ping -t $($sel.CurrentIP)"
    }
})

$window.Add_Closing({
    $script:Timer.Stop()
    Dispose-InFlight
    Save-Config
})

$window.Dispatcher.Add_UnhandledException({
    param($sender, $e)
    $e.Handled = $true
    [System.Windows.MessageBox]::Show(
        $window,
        "运行发生异常: $($e.Exception.Message)`r`n`r`n$($e.Exception.GetType().FullName)",
        'PsMTR 错误',
        [System.Windows.MessageBoxButton]::OK,
        [System.Windows.MessageBoxImage]::Error
    ) | Out-Null
})

[void]$window.ShowDialog()
