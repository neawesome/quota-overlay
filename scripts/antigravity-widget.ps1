# Защита от дубликатов: если виджет уже запущен, тихо выходим
$script:CreatedNew = $false
$script:SingleMutex = New-Object System.Threading.Mutex($true, "Local\AntigravityQuotaOverlayWidgetMutex", [ref]$script:CreatedNew)
if (-not $script:CreatedNew) { exit 0 }

Add-Type -AssemblyName PresentationFramework
Add-Type -AssemblyName PresentationCore
Add-Type -AssemblyName WindowsBase
Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing

# Win32 глобальный хоткей (Alt + H)
Add-Type @"
using System;
using System.Runtime.InteropServices;
public static class HotKeyNative {
    [DllImport("user32.dll", SetLastError = true)]
    public static extern bool RegisterHotKey(IntPtr hWnd, int id, uint fsModifiers, uint vk);
    [DllImport("user32.dll", SetLastError = true)]
    public static extern bool UnregisterHotKey(IntPtr hWnd, int id);
}
"@

$ErrorActionPreference = "Continue"
$script:DataDir = Join-Path $env:LOCALAPPDATA "QuotaOverlay"
if (-not (Test-Path $script:DataDir)) { New-Item -ItemType Directory -Path $script:DataDir -Force | Out-Null }
$script:ConfigFile = Join-Path $script:DataDir "config.json"
$script:HistoryFile = Join-Path $script:DataDir "usage-history.json"
$script:LogFile = Join-Path $script:DataDir "widget.log"

function Write-Log($msg) {
    try {
        $line = "[{0}] {1}" -f (Get-Date -Format "HH:mm:ss"), $msg
        Add-Content -Path $script:LogFile -Value $line -Encoding UTF8
    } catch {}
}

# --- Состояние ---
$script:Modes = @("fiveHour", "weekly", "burn")
$script:ModeIndex = 0
$script:AutoCycle = $true
$script:AutoCycleMs = 30000
$script:DemoMode = $false
$script:Scale = 1.0
$script:LastCycleTick = [Environment]::TickCount
$script:LastPollTick = 0
$script:PollIntervalMs = 60000
$script:IsHidden = $false
$script:CurWinOpacity = 1.0
$script:TargetWinOpacity = 1.0
$script:HotKeyId = 9001

$script:Data = @{
    live          = $false
    fiveHour      = 67.0
    weekly        = 3.0
    fiveHourReset = "2ч 14м"
    weeklyReset   = "4д 11ч"
    burnPerHour   = 1.0
    error         = ""
}

# --- Конфиг ---
$script:Config = @{ version = 2; x = 40; y = 40; scale = 1.0; autoCycle = $true; demoMode = $false; topMost = $true }
if (Test-Path $script:ConfigFile) {
    try {
        $loaded = Get-Content $script:ConfigFile -Raw -Encoding UTF8 | ConvertFrom-Json
        if ($null -ne $loaded.x) { $script:Config.x = [double]$loaded.x }
        if ($null -ne $loaded.y) { $script:Config.y = [double]$loaded.y }
        if ($loaded.version -ge 2) {
            if ($null -ne $loaded.scale) { $script:Config.scale = [double]$loaded.scale }
            if ($null -ne $loaded.autoCycle) { $script:Config.autoCycle = [bool]$loaded.autoCycle }
            if ($null -ne $loaded.demoMode) { $script:Config.demoMode = [bool]$loaded.demoMode }
            if ($null -ne $loaded.topMost) { $script:Config.topMost = [bool]$loaded.topMost }
        }
    } catch {}
}
$script:Scale = $script:Config.scale
$script:AutoCycle = $script:Config.autoCycle
$script:DemoMode = $script:Config.demoMode

function Save-Config {
    try {
        $script:Config.version = 2
        $script:Config.x = [math]::Round($window.Left)
        $script:Config.y = [math]::Round($window.Top)
        $script:Config.scale = $script:Scale
        $script:Config.autoCycle = $script:AutoCycle
        $script:Config.demoMode = $script:DemoMode
        $script:Config.topMost = [bool]$window.Topmost
        $script:Config | ConvertTo-Json | Set-Content -Path $script:ConfigFile -Encoding UTF8
    } catch {}
}

# --- История для расчёта расхода за час (Σ) ---
$script:History = New-Object System.Collections.ArrayList
if (Test-Path $script:HistoryFile) {
    try {
        $arr = Get-Content $script:HistoryFile -Raw -Encoding UTF8 | ConvertFrom-Json
        if ($arr) {
            foreach ($item in $arr) {
                [void]$script:History.Add(@{ ts = [int64]$item.ts; val = [double]$item.val })
            }
        }
    } catch {}
}

function Record-History([double]$exactPct) {
    $now = [DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds()
    [void]$script:History.Add(@{ ts = $now; val = $exactPct })
    $cutoff = $now - 24 * 3600 * 1000
    $kept = New-Object System.Collections.ArrayList
    foreach ($e in $script:History) {
        if ($e.ts -ge $cutoff) { [void]$kept.Add($e) }
    }
    $script:History = $kept
    try {
        $script:History | ConvertTo-Json | Set-Content -Path $script:HistoryFile -Encoding UTF8
    } catch {}
}

function Get-HourlyBurn {
    if ($script:History.Count -lt 2) { return 0.0 }
    $oneHourAgo = [DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds() - 3600 * 1000
    $recent = @($script:History | Where-Object { $_.ts -ge $oneHourAgo })
    if ($recent.Count -lt 2) { return 0.0 }
    $burned = 0.0
    for ($i = 1; $i -lt $recent.Count; $i++) {
        $prev = [double]$recent[$i - 1].val
        $curr = [double]$recent[$i].val
        if ($curr -lt $prev) {
            $burned += ($prev - $curr)
        }
    }
    return [math]::Round($burned, 1)
}

function Format-Countdown($iso) {
    if ([string]::IsNullOrWhiteSpace($iso)) { return $null }
    try {
        $dt = [DateTimeOffset]::Parse($iso)
        $diff = $dt - [DateTimeOffset]::UtcNow
        if ($diff.TotalMinutes -le 0) { return "скоро" }
        $d = [int][math]::Floor($diff.TotalDays)
        $h = $diff.Hours
        $m = $diff.Minutes
        if ($d -gt 0) { return "${d}д ${h}ч" }
        if ($h -gt 0) { return "${h}ч ${m}м" }
        return "${m}м"
    } catch { return $null }
}

# --- Асинхронный опрос agy.exe usage --json ---
$script:PollPs = $null
$script:PollHandle = $null

function Start-UsagePoll {
    if ($script:DemoMode) {
        $script:Data = @{
            live          = $false
            fiveHour      = 67.0
            weekly        = 3.0
            fiveHourReset = "2ч 14м"
            weeklyReset   = "4д 11ч"
            burnPerHour   = 1.0
            error         = ""
        }
        Apply-TargetState
        return
    }
    if ($null -ne $script:PollHandle) { return }

    $agyPath = Join-Path $env:LOCALAPPDATA "agy\bin\agy.exe"
    if (-not (Test-Path $agyPath)) { $agyPath = "agy" }

    $ps = [powershell]::Create()
    [void]$ps.AddScript({
        param($bin)
        $psi = New-Object System.Diagnostics.ProcessStartInfo
        $psi.FileName = $bin
        $psi.Arguments = "usage --json"
        $psi.UseShellExecute = $false
        $psi.RedirectStandardOutput = $true
        $psi.RedirectStandardError = $true
        $psi.CreateNoWindow = $true
        $psi.StandardOutputEncoding = [System.Text.Encoding]::UTF8
        $psi.EnvironmentVariables["AGY_CLI_DISABLE_AUTO_UPDATE"] = "true"
        $psi.EnvironmentVariables["NO_COLOR"] = "1"
        try {
            $p = [System.Diagnostics.Process]::Start($psi)
            $out = $p.StandardOutput.ReadToEnd()
            $err = $p.StandardError.ReadToEnd()
            $p.WaitForExit(18000) | Out-Null
            if (-not $p.HasExited) { try { $p.Kill() } catch {} }
            return @{ ok = ($p.ExitCode -eq 0); stdout = $out; stderr = $err }
        } catch {
            return @{ ok = $false; stdout = ""; stderr = $_.Exception.Message }
        }
    }).AddArgument($agyPath)

    $script:PollPs = $ps
    $script:PollHandle = $ps.BeginInvoke()
    $script:LastPollTick = [Environment]::TickCount
}

function Check-PollResult {
    if ($null -eq $script:PollHandle) { return }
    if (-not $script:PollHandle.IsCompleted) { return }

    try {
        $resList = $script:PollPs.EndInvoke($script:PollHandle)
        $res = $resList[0]
        if ($res -and $res.stdout) {
            $raw = $res.stdout.Trim()
            $idx = $raw.IndexOf('{')
            $end = $raw.LastIndexOf('}')
            if ($idx -ge 0 -and $end -gt $idx) {
                $json = $raw.Substring($idx, $end - $idx + 1) | ConvertFrom-Json
                $groups = $json.command.data.groups
                if ($groups) {
                    $fiveExact = $null
                    $weekExact = $null
                    $fiveReset = $null
                    $weekReset = $null
                    foreach ($g in $groups) {
                        $gn = ([string]$g.name).ToLower()
                        if ($gn -like "*gemini*") {
                            foreach ($b in $g.buckets) {
                                $pct = if ($b.disabled) { 0.0 } else { [double]$b.remaining_fraction * 100.0 }
                                if ($b.window -eq "5h" -or $b.id -like "*5h*") {
                                    $fiveExact = $pct
                                    $fiveReset = Format-Countdown $b.reset_time
                                } elseif ($b.window -eq "weekly" -or $b.id -like "*weekly*") {
                                    $weekExact = $pct
                                    $weekReset = Format-Countdown $b.reset_time
                                }
                            }
                        }
                    }
                    if ($null -ne $fiveExact -or $null -ne $weekExact) {
                        $primary = if ($null -ne $fiveExact) { $fiveExact } else { $weekExact }
                        Record-History $primary
                        $script:Data = @{
                            live          = $true
                            fiveHour      = if ($null -ne $fiveExact) { [math]::Round($fiveExact) } else { [math]::Round($weekExact) }
                            weekly        = if ($null -ne $weekExact) { [math]::Round($weekExact) } else { [math]::Round($fiveExact) }
                            fiveHourReset = $fiveReset
                            weeklyReset   = $weekReset
                            burnPerHour   = Get-HourlyBurn
                            error         = ""
                        }
                        Apply-TargetState
                    }
                }
            }
        }
    } catch {
        Write-Log "Poll parse error: $($_.Exception.Message)"
    } finally {
        try { $script:PollPs.Dispose() } catch {}
        $script:PollPs = $null
        $script:PollHandle = $null
    }
}

# --- Компактный XAML Интерфейс ---
[xml]$xaml = @'
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation"
        xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
        Title="Antigravity Limits"
        Width="280" Height="88"
        WindowStyle="None"
        AllowsTransparency="True"
        Background="Transparent"
        Topmost="True"
        ShowInTaskbar="False"
        ResizeMode="NoResize">
    <Grid x:Name="RootGrid" Margin="12,12,12,12" Background="Transparent" Cursor="Hand">
        <Grid.RenderTransform>
            <ScaleTransform x:Name="RootScale" ScaleX="1" ScaleY="1" />
        </Grid.RenderTransform>
        <StackPanel Orientation="Horizontal" VerticalAlignment="Center">
            <Grid x:Name="HubGrid" Width="54" Height="54" RenderTransformOrigin="0.5,0.5">
                <Grid.RenderTransform>
                    <ScaleTransform x:Name="HubScale" ScaleX="1" ScaleY="1" />
                </Grid.RenderTransform>

                <Ellipse Width="48" Height="48" HorizontalAlignment="Center" VerticalAlignment="Center">
                    <Ellipse.Fill>
                        <RadialGradientBrush Center="0.35,0.3" GradientOrigin="0.35,0.3" RadiusX="0.75" RadiusY="0.75">
                            <GradientStop Color="#252831" Offset="0" />
                            <GradientStop Color="#14151A" Offset="1" />
                        </RadialGradientBrush>
                    </Ellipse.Fill>
                    <Ellipse.Effect>
                        <DropShadowEffect Color="#000000" BlurRadius="11" ShadowDepth="3" Opacity="0.55" />
                    </Ellipse.Effect>
                </Ellipse>

                <Ellipse Width="46" Height="46" Stroke="#2AFFFFFF" StrokeThickness="2.8" />

                <Path x:Name="ProgressArc" Stroke="#F3F4F6" StrokeThickness="3.0"
                      StrokeStartLineCap="Round" StrokeEndLineCap="Round" Width="54" Height="54">
                    <Path.Data>
                        <PathGeometry>
                            <PathFigure x:Name="ArcFigure" StartPoint="27,4" IsClosed="False">
                                <ArcSegment x:Name="ArcSeg" Point="27,4" Size="23,23" SweepDirection="Clockwise" IsLargeArc="False" />
                            </PathFigure>
                        </PathGeometry>
                    </Path.Data>
                </Path>

                <Ellipse x:Name="DashedRing" Width="46" Height="46"
                         Stroke="#E6FAF5" StrokeThickness="2.5"
                         StrokeDashArray="1.0, 2.0" StrokeDashCap="Round"
                         Opacity="0" RenderTransformOrigin="0.5,0.5">
                    <Ellipse.RenderTransform>
                        <RotateTransform x:Name="DashedRotate" Angle="0" />
                    </Ellipse.RenderTransform>
                </Ellipse>

                <Viewbox Width="24" Height="24" HorizontalAlignment="Center" VerticalAlignment="Center">
                    <Canvas Width="32" Height="32">
                        <Path Data="M 4.4,26.8 C 7.6,17.2 11.4,6.4 16.0,6.4 C 20.6,6.4 24.4,17.2 27.6,26.8 C 28.1,28.1 26.8,29.1 25.5,28.3 C 22.0,26.0 19.2,23.2 16.0,23.2 C 12.8,23.2 10.0,26.0 6.5,28.3 C 5.2,29.1 3.9,28.1 4.4,26.8 Z">
                            <Path.Fill>
                                <LinearGradientBrush StartPoint="0.05,0.85" EndPoint="0.95,0.25">
                                    <GradientStop Color="#EA4335" Offset="0.0" />
                                    <GradientStop Color="#FBBC04" Offset="0.32" />
                                    <GradientStop Color="#34A853" Offset="0.62" />
                                    <GradientStop Color="#4285F4" Offset="0.88" />
                                    <GradientStop Color="#749BFF" Offset="1.0" />
                                </LinearGradientBrush>
                            </Path.Fill>
                        </Path>
                    </Canvas>
                </Viewbox>

                <Border x:Name="BadgeBorder" Width="19" Height="19" CornerRadius="9.5"
                        Background="#FFFFFF" BorderBrush="#14151A" BorderThickness="1.8"
                        HorizontalAlignment="Right" VerticalAlignment="Bottom"
                        Margin="0,0,-1,-1" RenderTransformOrigin="0.5,0.5">
                    <Border.RenderTransform>
                        <ScaleTransform x:Name="BadgeScale" ScaleX="1" ScaleY="1" />
                    </Border.RenderTransform>
                    <TextBlock x:Name="BadgeText" Text="1" Foreground="#111216"
                               FontFamily="Segoe UI" FontSize="10.5" FontWeight="ExtraBold"
                               HorizontalAlignment="Center" VerticalAlignment="Center" Margin="0,-1,0,0" />
                </Border>
            </Grid>

            <Border x:Name="PillBorder" Height="31" Margin="8,0,0,0"
                    CornerRadius="15.5" Background="#EB181A1F"
                    BorderBrush="#1AFFFFFF" BorderThickness="1"
                    VerticalAlignment="Center" ClipToBounds="True">
                <Border.Effect>
                    <DropShadowEffect Color="#000000" BlurRadius="11" ShadowDepth="3" Opacity="0.48" />
                </Border.Effect>
                <StackPanel x:Name="PillContent" Orientation="Horizontal"
                            VerticalAlignment="Center" Margin="12,0,12,0">
                    <StackPanel.RenderTransform>
                        <TranslateTransform x:Name="PillSlide" Y="0" />
                    </StackPanel.RenderTransform>
                    <Canvas x:Name="ClockIcon" Width="13" Height="13" Margin="0,0,5,0" Visibility="Collapsed" VerticalAlignment="Center">
                        <Ellipse Width="11.5" Height="11.5" Canvas.Left="0.75" Canvas.Top="0.75" Stroke="#F4F5F7" StrokeThickness="1.6" />
                        <Path Data="M 6.5,3.6 L 6.5,6.5 L 8.7,7.8" Stroke="#F4F5F7" StrokeThickness="1.6" StrokeStartLineCap="Round" StrokeEndLineCap="Round" />
                    </Canvas>
                    <TextBlock x:Name="PillLabel" Text="Лимиты:" Foreground="#EBF4F5F7"
                               FontFamily="Segoe UI" FontSize="12.5" FontWeight="Bold"
                               VerticalAlignment="Center" Margin="0,0,4,1" />
                    <TextBlock x:Name="PillValue" Text="67%" Foreground="#FFFFFF"
                               FontFamily="Segoe UI" FontSize="12.5" FontWeight="Bold"
                               VerticalAlignment="Center" Margin="0,0,0,1" />
                </StackPanel>
            </Border>
        </StackPanel>
    </Grid>
</Window>
'@

$reader = New-Object System.Xml.XmlNodeReader $xaml
$window = [Windows.Markup.XamlReader]::Load($reader)

$RootGrid     = $window.FindName("RootGrid")
$RootScale    = $window.FindName("RootScale")
$ProgressArc  = $window.FindName("ProgressArc")
$ArcSeg       = $window.FindName("ArcSeg")
$DashedRing   = $window.FindName("DashedRing")
$DashedRotate = $window.FindName("DashedRotate")
$BadgeBorder  = $window.FindName("BadgeBorder")
$BadgeScale   = $window.FindName("BadgeScale")
$BadgeText    = $window.FindName("BadgeText")
$PillBorder   = $window.FindName("PillBorder")
$PillContent  = $window.FindName("PillContent")
$PillSlide    = $window.FindName("PillSlide")
$ClockIcon    = $window.FindName("ClockIcon")
$PillLabel    = $window.FindName("PillLabel")
$PillValue    = $window.FindName("PillValue")

$window.Left = $script:Config.x
$window.Top = $script:Config.y
$window.Topmost = $script:Config.topMost
$RootScale.ScaleX = $script:Scale
$RootScale.ScaleY = $script:Scale
$window.Width = [math]::Round(280 * $script:Scale)
$window.Height = [math]::Round(88 * $script:Scale)

function Toggle-WidgetVisibility {
    $script:IsHidden = -not $script:IsHidden
    if ($script:IsHidden) {
        $script:TargetWinOpacity = 0.0
    } else {
        $window.Visibility = [System.Windows.Visibility]::Visible
        $script:TargetWinOpacity = 1.0
    }
}

# Регистрация глобального хоткея Alt + H
$script:HwndSource = $null
$script:WindowHandle = [IntPtr]::Zero
$window.Add_SourceInitialized({
    try {
        $helper = New-Object System.Windows.Interop.WindowInteropHelper($window)
        $script:WindowHandle = $helper.Handle
        $script:HwndSource = [System.Windows.Interop.HwndSource]::FromHwnd($script:WindowHandle)
        # MOD_ALT = 0x0001, VK_H = 0x48
        [void][HotKeyNative]::RegisterHotKey($script:WindowHandle, $script:HotKeyId, 0x0001, 0x48)
        $hook = [System.Windows.Interop.HwndSourceHook]{
            param($hwnd, $msg, $wParam, $lParam, [ref]$handled)
            if ($msg -eq 0x0312 -and $wParam.ToInt32() -eq $script:HotKeyId) {
                Toggle-WidgetVisibility
                $handled.Value = $true
            }
            return [IntPtr]::Zero
        }
        $script:HwndSource.AddHook($hook)
    } catch {
        Write-Log "HotKey register error: $($_.Exception.Message)"
    }
})

# --- Анимационные переменные (60 FPS) ---
$script:CurPct = 0.0
$script:TargetPct = 67.0
$script:CurNum = 0.0
$script:TargetNum = 67.0
$script:NumSuffix = "%"
$script:NumDecimals = 0
$script:CurBurnOpacity = 0.0
$script:TargetBurnOpacity = 0.0
$script:CurPillWidth = 112.0
$script:TargetPillWidth = 112.0
$script:CurBadgeScale = 1.0
$script:CurSlideY = 0.0
$script:CurTextOpacity = 1.0

function Update-ArcGeometry([double]$pct) {
    $safe = [math]::Max(0.0, [math]::Min(100.0, $pct))
    if ($safe -le 0.1) {
        $ProgressArc.Visibility = [System.Windows.Visibility]::Hidden
        return
    }
    $ProgressArc.Visibility = [System.Windows.Visibility]::Visible
    $visual = if ($safe -lt 3.0) { 3.0 } elseif ($safe -ge 99.9) { 99.9 } else { $safe }
    $angle = ($visual / 100.0) * 360.0
    $rad = ($angle - 90.0) * [math]::PI / 180.0
    $x = 27.0 + 23.0 * [math]::Cos($rad)
    $y = 27.0 + 23.0 * [math]::Sin($rad)
    $ArcSeg.Point = New-Object System.Windows.Point($x, $y)
    $ArcSeg.IsLargeArc = ($angle -gt 180.0)
}

function Apply-TargetState {
    $mode = $script:Modes[$script:ModeIndex]
    if ($mode -eq "fiveHour") {
        $val = [double]$script:Data.fiveHour
        $BadgeText.Text = "1"
        $BadgeBorder.Background = [System.Windows.Media.BrushConverter]::new().ConvertFrom("#FFFFFF")
        $ClockIcon.Visibility = [System.Windows.Visibility]::Collapsed
        $PillLabel.Text = "Лимиты:"
        $script:TargetPct = $val
        $script:TargetNum = $val
        $script:NumSuffix = "%"
        $script:NumDecimals = 0
        $script:TargetBurnOpacity = 0.0
        $script:TargetPillWidth = if ($val -ge 100) { 120.0 } elseif ($val -ge 10) { 113.0 } else { 106.0 }
        $reset = if ($script:Data.fiveHourReset) { " • сброс: $($script:Data.fiveHourReset)" } else { "" }
        $demoTag = if ($script:DemoMode -or -not $script:Data.live) { " [ДЕМО]" } else { "" }
        $RootGrid.ToolTip = "Antigravity (5ч)$reset$demoTag`nКлик — переключить | Alt+H — скрыть | ПКМ — меню"
    } elseif ($mode -eq "weekly") {
        $val = [double]$script:Data.weekly
        $BadgeText.Text = "2"
        $BadgeBorder.Background = [System.Windows.Media.BrushConverter]::new().ConvertFrom("#FFFFFF")
        $ClockIcon.Visibility = [System.Windows.Visibility]::Collapsed
        $PillLabel.Text = "Лимиты:"
        $script:TargetPct = $val
        $script:TargetNum = $val
        $script:NumSuffix = "%"
        $script:NumDecimals = 0
        $script:TargetBurnOpacity = 0.0
        $script:TargetPillWidth = if ($val -ge 100) { 120.0 } elseif ($val -ge 10) { 113.0 } else { 106.0 }
        $reset = if ($script:Data.weeklyReset) { " • сброс: $($script:Data.weeklyReset)" } else { "" }
        $demoTag = if ($script:DemoMode -or -not $script:Data.live) { " [ДЕМО]" } else { "" }
        $RootGrid.ToolTip = "Antigravity (неделя)$reset$demoTag`nКлик — переключить | Alt+H — скрыть | ПКМ — меню"
    } else {
        $val = [double]$script:Data.burnPerHour
        $BadgeText.Text = "Σ"
        $BadgeBorder.Background = [System.Windows.Media.BrushConverter]::new().ConvertFrom("#A7F3D0")
        $ClockIcon.Visibility = [System.Windows.Visibility]::Visible
        $PillLabel.Text = "За час:"
        $script:TargetNum = $val
        $script:NumSuffix = " п.п."
        $script:NumDecimals = 1
        $script:TargetBurnOpacity = 1.0
        $script:TargetPillWidth = 136.0
        $demoTag = if ($script:DemoMode -or -not $script:Data.live) { " [ДЕМО]" } else { "" }
        $RootGrid.ToolTip = "Antigravity • расход за последний час$demoTag`nКлик — переключить | Alt+H — скрыть | ПКМ — меню"
    }

    if ($mode -ne "burn") {
        if ($script:TargetPct -le 10) {
            $ProgressArc.Stroke = [System.Windows.Media.BrushConverter]::new().ConvertFrom("#EF4444")
        } elseif ($script:TargetPct -le 20) {
            $ProgressArc.Stroke = [System.Windows.Media.BrushConverter]::new().ConvertFrom("#FBBF24")
        } else {
            $ProgressArc.Stroke = [System.Windows.Media.BrushConverter]::new().ConvertFrom("#F3F4F6")
        }
    }
}

function Cycle-Mode {
    $script:ModeIndex = ($script:ModeIndex + 1) % $script:Modes.Count
    $script:LastCycleTick = [Environment]::TickCount
    $script:CurBadgeScale = 1.24
    $script:CurSlideY = 6.0
    $script:CurTextOpacity = 0.15
    Apply-TargetState
}

# --- Контекстное меню (ПКМ) ---
function Build-ContextMenu {
    $cm = New-Object System.Windows.Controls.ContextMenu

    $addItem = {
        param($text, $checked, $onClick)
        $mi = New-Object System.Windows.Controls.MenuItem
        $mi.Header = $text
        if ($null -ne $checked) {
            $mi.IsCheckable = $true
            $mi.IsChecked = $checked
        }
        $mi.Add_Click($onClick)
        [void]$cm.Items.Add($mi)
    }

    $cur = $script:Modes[$script:ModeIndex]
    & $addItem "1 — 5-часовой лимит" ($cur -eq "fiveHour") { $script:ModeIndex = 0; $script:LastCycleTick = [Environment]::TickCount; $script:CurBadgeScale = 1.22; $script:CurSlideY = 5.0; Apply-TargetState }
    & $addItem "2 — Недельный лимит" ($cur -eq "weekly") { $script:ModeIndex = 1; $script:LastCycleTick = [Environment]::TickCount; $script:CurBadgeScale = 1.22; $script:CurSlideY = 5.0; Apply-TargetState }
    & $addItem "Σ — Расход за час" ($cur -eq "burn") { $script:ModeIndex = 2; $script:LastCycleTick = [Environment]::TickCount; $script:CurBadgeScale = 1.22; $script:CurSlideY = 5.0; Apply-TargetState }
    [void]$cm.Items.Add((New-Object System.Windows.Controls.Separator))

    & $addItem "Скрыть виджет (Alt+H)" $null { Toggle-WidgetVisibility }
    & $addItem "Обновить сейчас" $null { Start-UsagePoll }
    & $addItem "Автопереключение (30 сек)" $script:AutoCycle {
        $script:AutoCycle = -not $script:AutoCycle
        $script:LastCycleTick = [Environment]::TickCount
        Save-Config
    }
    & $addItem "Демо-режим" $script:DemoMode {
        $script:DemoMode = -not $script:DemoMode
        Save-Config
        Start-UsagePoll
    }
    & $addItem "Поверх всех окон" ([bool]$window.Topmost) {
        $window.Topmost = -not $window.Topmost
        Save-Config
    }

    $scaleMenu = New-Object System.Windows.Controls.MenuItem
    $scaleMenu.Header = "Масштаб"
    foreach ($s in @(0.85, 1.0, 1.2)) {
        $si = New-Object System.Windows.Controls.MenuItem
        $si.Header = "$([int]($s * 100))%"
        $si.IsCheckable = $true
        $si.IsChecked = ([math]::Abs($script:Scale - $s) -lt 0.01)
        $val = $s
        $si.Add_Click({
            $script:Scale = $val
            $RootScale.ScaleX = $val
            $RootScale.ScaleY = $val
            $window.Width = [math]::Round(280 * $val)
            $window.Height = [math]::Round(88 * $val)
            Save-Config
        }.GetNewClosure())
        [void]$scaleMenu.Items.Add($si)
    }
    [void]$cm.Items.Add($scaleMenu)
    [void]$cm.Items.Add((New-Object System.Windows.Controls.Separator))
    & $addItem "Закрыть виджет" $null { $window.Close() }

    return $cm
}

# --- Мышь: перетаскивание + клик ---
$RootGrid.Add_MouseLeftButtonDown({
    param($s, $e)
    $beforeX = $window.Left
    $beforeY = $window.Top
    try { $window.DragMove() } catch {}
    $moved = ([math]::Abs($window.Left - $beforeX) -gt 2) -or ([math]::Abs($window.Top - $beforeY) -gt 2)
    if ($moved) {
        Save-Config
    } else {
        Cycle-Mode
    }
})

$RootGrid.Add_MouseRightButtonUp({
    $cm = Build-ContextMenu
    $cm.IsOpen = $true
})

# --- Главный 60 FPS таймер анимации ---
$timer = New-Object System.Windows.Threading.DispatcherTimer
$timer.Interval = [TimeSpan]::FromMilliseconds(16)
$timer.Add_Tick({
    # Плавное скрытие / появление по Alt+H
    if ([math]::Abs($script:TargetWinOpacity - $script:CurWinOpacity) -gt 0.01) {
        $script:CurWinOpacity += ($script:TargetWinOpacity - $script:CurWinOpacity) * 0.25
        $window.Opacity = $script:CurWinOpacity
        if ($script:IsHidden -and $script:CurWinOpacity -lt 0.03) {
            $script:CurWinOpacity = 0.0
            $window.Opacity = 0.0
            $window.Visibility = [System.Windows.Visibility]::Hidden
        }
    }

    $script:CurPct += ($script:TargetPct - $script:CurPct) * 0.14
    Update-ArcGeometry $script:CurPct

    $script:CurBurnOpacity += ($script:TargetBurnOpacity - $script:CurBurnOpacity) * 0.14
    $DashedRing.Opacity = $script:CurBurnOpacity
    $ProgressArc.Opacity = 1.0 - $script:CurBurnOpacity
    if ($script:CurBurnOpacity -gt 0.02) {
        $DashedRotate.Angle = ($DashedRotate.Angle + 0.35) % 360.0
    }

    $script:CurNum += ($script:TargetNum - $script:CurNum) * 0.16
    if ([math]::Abs($script:TargetNum - $script:CurNum) -lt 0.05) {
        $script:CurNum = $script:TargetNum
    }
    if ($script:NumDecimals -gt 0 -and ($script:TargetNum % 1 -ne 0)) {
        $PillValue.Text = ("{0:0.0}{1}" -f $script:CurNum, $script:NumSuffix)
    } else {
        $PillValue.Text = ("{0}{1}" -f [int][math]::Round($script:CurNum), $script:NumSuffix)
    }

    $script:CurPillWidth += ($script:TargetPillWidth - $script:CurPillWidth) * 0.16
    $PillBorder.Width = $script:CurPillWidth

    $script:CurSlideY += (0.0 - $script:CurSlideY) * 0.22
    $PillSlide.Y = $script:CurSlideY
    $script:CurTextOpacity += (1.0 - $script:CurTextOpacity) * 0.22
    $PillContent.Opacity = $script:CurTextOpacity

    $script:CurBadgeScale += (1.0 - $script:CurBadgeScale) * 0.20
    $BadgeScale.ScaleX = $script:CurBadgeScale
    $BadgeScale.ScaleY = $script:CurBadgeScale

    Check-PollResult
    $now = [Environment]::TickCount
    if (($now - $script:LastPollTick) -ge $script:PollIntervalMs) {
        Start-UsagePoll
    }
    if ($script:AutoCycle -and (($now - $script:LastCycleTick) -ge $script:AutoCycleMs)) {
        Cycle-Mode
    }
})

# --- Системный трей ---
$script:NotifyIcon = $null
try {
    $bmp = New-Object System.Drawing.Bitmap(32, 32)
    $g = [System.Drawing.Graphics]::FromImage($bmp)
    $g.SmoothingMode = [System.Drawing.Drawing2D.SmoothingMode]::AntiAlias
    $g.FillEllipse([System.Drawing.Brushes]::Black, 2, 2, 28, 28)
    $pen = New-Object System.Drawing.Pen([System.Drawing.Color]::White, 2.4)
    $g.DrawEllipse($pen, 3, 3, 26, 26)
    $g.FillEllipse([System.Drawing.Brushes]::CornflowerBlue, 11, 11, 10, 10)
    $g.Dispose()
    $iconHandle = $bmp.GetHicon()
    $script:NotifyIcon = New-Object System.Windows.Forms.NotifyIcon
    $script:NotifyIcon.Icon = [System.Drawing.Icon]::FromHandle($iconHandle)
    $script:NotifyIcon.Text = "Antigravity Limits (Alt+H — скрыть/показать)"
    $script:NotifyIcon.Visible = $true
    $script:NotifyIcon.Add_Click({
        param($s, $e)
        if ($e.Button -eq [System.Windows.Forms.MouseButtons]::Left) {
            $window.Dispatcher.Invoke([Action]{ Toggle-WidgetVisibility })
        }
    })
    $trayMenu = New-Object System.Windows.Forms.ContextMenuStrip
    [void]$trayMenu.Items.Add("Скрыть / Показать (Alt+H)", $null, { $window.Dispatcher.Invoke([Action]{ Toggle-WidgetVisibility }) })
    [void]$trayMenu.Items.Add("Обновить сейчас", $null, { $window.Dispatcher.Invoke([Action]{ Start-UsagePoll }) })
    [void]$trayMenu.Items.Add("Сбросить позицию", $null, { $window.Dispatcher.Invoke([Action]{ $window.Left = 40; $window.Top = 40; Save-Config }) })
    [void]$trayMenu.Items.Add("Выход", $null, { $window.Dispatcher.Invoke([Action]{ $window.Close() }) })
    $script:NotifyIcon.ContextMenuStrip = $trayMenu
} catch {}

$window.Add_Closed({
    $timer.Stop()
    try { $script:SingleMutex.ReleaseMutex(); $script:SingleMutex.Dispose() } catch {}
    if ($script:WindowHandle -ne [IntPtr]::Zero) {
        try { [void][HotKeyNative]::UnregisterHotKey($script:WindowHandle, $script:HotKeyId) } catch {}
    }
    if ($null -ne $script:NotifyIcon) {
        $script:NotifyIcon.Visible = $false
        $script:NotifyIcon.Dispose()
    }
})

Apply-TargetState
$timer.Start()
Start-UsagePoll
[void]$window.ShowDialog()
