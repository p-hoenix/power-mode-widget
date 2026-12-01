<#
.SYNOPSIS
    Floating desktop mini-widget for Windows to switch between Power Saver and High Performance modes,
    with automatic Power Saver activation when internet connection drops.
.DESCRIPTION
    Uses native Windows WPF, powercfg (with PowrProf.dll overlay fallback for Modern Standby devices),
    and async background internet monitoring. Zero external dependencies.
#>

#Requires -Version 5.1

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

# Ensure single instance
$mutexName = 'Global\PowerModeWidget_SingleInstance_v1'
$createdNew = $false
$mutex = New-Object System.Threading.Mutex($true, $mutexName, [ref]$createdNew)
if (-not $createdNew) {
    exit 0
}

try {
    Add-Type -AssemblyName PresentationFramework
    Add-Type -AssemblyName PresentationCore
    Add-Type -AssemblyName WindowsBase
    Add-Type -AssemblyName System.Windows.Forms

    # Native PowrProf.dll helper + non-blocking async internet checker
    Add-Type -TypeDefinition @"
using System;
using System.Net.NetworkInformation;
using System.Runtime.InteropServices;
using System.Threading.Tasks;

public static class PowerOverlayHelper
{
    [DllImport("powrprof.dll", EntryPoint = "PowerSetActiveOverlayScheme")]
    public static extern uint PowerSetActiveOverlayScheme(Guid OverlaySchemeGuid);

    [DllImport("powrprof.dll", EntryPoint = "PowerGetEffectiveOverlayScheme")]
    public static extern uint PowerGetEffectiveOverlayScheme(out Guid EffectiveOverlayGuid);

    public static bool SetOverlay(string guidString)
    {
        try
        {
            Guid g = new Guid(guidString);
            return PowerSetActiveOverlayScheme(g) == 0;
        }
        catch
        {
            return false;
        }
    }

    public static string GetOverlay()
    {
        try
        {
            Guid g;
            if (PowerGetEffectiveOverlayScheme(out g) == 0)
            {
                return g.ToString("D").ToLowerInvariant();
            }
        }
        catch { }
        return string.Empty;
    }
}

public static class NetMonitorHelper
{
    private static readonly string[] Hosts = new[] { "1.1.1.1", "8.8.8.8" };

    public static Task<bool> CheckOnlineAsync()
    {
        return Task.Run(() =>
        {
            foreach (var host in Hosts)
            {
                try
                {
                    using (var ping = new Ping())
                    {
                        var reply = ping.Send(host, 1500);
                        if (reply != null && reply.Status == IPStatus.Success)
                        {
                            return true;
                        }
                    }
                }
                catch { }
            }
            return false;
        });
    }
}
"@

    # --- Constants ---
    $script:Guids = @{
        PowerSaver       = 'a1841308-3541-4fab-bc81-f71556f20b4a'
        Balanced         = '381b4222-f694-41f0-9685-ff5bb260df2e'
        HighPerformance  = '8c5e7fda-e8bf-4a96-9a85-a6e23a8c635c'
        UltimatePerf     = 'e9a42b02-d5df-448d-aa00-03f14749eb61'
        OverlayEco       = '961cc777-2547-4f9d-8174-7d86181b8a7a'
        OverlayPerf      = 'ded574b5-45a0-4f42-8737-46345c09c238'
    }

    $script:ConfigDir   = Join-Path $env:APPDATA 'PowerModeWidget'
    $script:ConfigPath  = Join-Path $script:ConfigDir 'config.json'
    $script:StartupLnk  = Join-Path ([Environment]::GetFolderPath('Startup')) 'PowerModeWidget.lnk'
    $script:ScriptPath  = $MyInvocation.MyCommand.Path
    $script:ScriptDir   = Split-Path -Parent $script:ScriptPath
    $script:LauncherVbs = Join-Path $script:ScriptDir 'StartWidget.vbs'

    # Network monitor state
    $script:NetTask          = $null
    $script:LastNetCheck     = [DateTime]::MinValue
    $script:LastPowerSync    = [DateTime]::MinValue
    $script:OfflineStreak    = 0
    $script:IsOffline        = $false
    $script:NetStatusLabel   = 'Проверка...'
    $script:AutoEcoOnOffline = $true
    $script:AutoPerfOnOnline = $false

    # --- Helpers ---
    function Invoke-PowerCfg {
        param([string]$Arguments)
        $psi = New-Object System.Diagnostics.ProcessStartInfo
        $psi.FileName = 'powercfg.exe'
        $psi.Arguments = $Arguments
        $psi.UseShellExecute = $false
        $psi.CreateNoWindow = $true
        $psi.RedirectStandardOutput = $true
        $psi.RedirectStandardError = $true

        $proc = [System.Diagnostics.Process]::Start($psi)
        $stdout = $proc.StandardOutput.ReadToEnd()
        $proc.WaitForExit()
        return [PSCustomObject]@{
            ExitCode = $proc.ExitCode
            Output   = $stdout
        }
    }

    function Get-AvailablePowerSchemes {
        $res = Invoke-PowerCfg '/list'
        $schemes = @()
        if ($res.ExitCode -eq 0 -and $res.Output) {
            foreach ($line in ($res.Output -split "`r?`n")) {
                if ($line -match '([0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12})\s+\((.+?)\)') {
                    $schemes += [PSCustomObject]@{
                        Guid   = $matches[1].ToLowerInvariant()
                        Name   = $matches[2].Trim()
                        Active = ($line -match '\*\s*$')
                    }
                }
            }
        }
        return $schemes
    }

    function Ensure-PowerScheme {
        param(
            [string]$TargetGuid,
            [string[]]$NamePatterns
        )
        $schemes = Get-AvailablePowerSchemes

        $found = $schemes | Where-Object { $_.Guid -eq $TargetGuid } | Select-Object -First 1
        if ($found) { return $found.Guid }

        $dup = Invoke-PowerCfg "/duplicatescheme $TargetGuid"
        if ($dup.ExitCode -eq 0 -and $dup.Output -match '([0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12})') {
            return $matches[1].ToLowerInvariant()
        }

        foreach ($pattern in $NamePatterns) {
            $byName = $schemes | Where-Object { $_.Name -match $pattern } | Select-Object -First 1
            if ($byName) { return $byName.Guid }
        }

        return $null
    }

    function Get-CurrentPowerMode {
        $res = Invoke-PowerCfg '/getactivescheme'
        $activeGuid = ''
        $activeName = ''

        if ($res.ExitCode -eq 0 -and $res.Output -match '([0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12})\s+\((.+?)\)') {
            $activeGuid = $matches[1].ToLowerInvariant()
            $activeName = $matches[2].Trim()
        }

        if ($activeGuid -eq $script:Guids.PowerSaver -or $activeName -match 'Экономия|Power saver') {
            return [PSCustomObject]@{ Mode = 'eco'; Label = $activeName }
        }
        if ($activeGuid -eq $script:Guids.HighPerformance -or $activeGuid -eq $script:Guids.UltimatePerf -or $activeName -match 'Высокая производительность|Максимальная производительность|High performance|Ultimate') {
            return [PSCustomObject]@{ Mode = 'perf'; Label = $activeName }
        }

        $overlay = [PowerOverlayHelper]::GetOverlay()
        if ($overlay -eq $script:Guids.OverlayEco) {
            return [PSCustomObject]@{ Mode = 'eco'; Label = "$activeName (Экономия энергии)" }
        }
        if ($overlay -eq $script:Guids.OverlayPerf) {
            return [PSCustomObject]@{ Mode = 'perf'; Label = "$activeName (Максимальная производительность)" }
        }

        return [PSCustomObject]@{ Mode = 'other'; Label = $(if ($activeName) { $activeName } else { 'Сбалансированный' }) }
    }

    function Set-PowerMode {
        param([ValidateSet('eco', 'perf')][string]$Mode)

        if ($Mode -eq 'eco') {
            $guid = Ensure-PowerScheme -TargetGuid $script:Guids.PowerSaver -NamePatterns @('Экономия', 'Power saver')
            if ($guid) {
                $null = Invoke-PowerCfg "/setactive $guid"
            }
            $null = [PowerOverlayHelper]::SetOverlay($script:Guids.OverlayEco)
        }
        else {
            $guid = Ensure-PowerScheme -TargetGuid $script:Guids.HighPerformance -NamePatterns @('Высокая производительность', 'Максимальная производительность', 'High performance', 'Ultimate')
            if ($guid) {
                $null = Invoke-PowerCfg "/setactive $guid"
            }
            $null = [PowerOverlayHelper]::SetOverlay($script:Guids.OverlayPerf)
        }
    }

    function Load-Config {
        $defaults = [PSCustomObject]@{
            Left             = -1
            Top              = -1
            Topmost          = $true
            AutoEcoOnOffline = $true
            AutoPerfOnOnline = $false
        }
        if (Test-Path $script:ConfigPath) {
            try {
                $raw = Get-Content -Path $script:ConfigPath -Raw -Encoding UTF8 | ConvertFrom-Json
                if ($null -ne $raw.PSObject.Properties['Left'])             { $defaults.Left = [double]$raw.Left }
                if ($null -ne $raw.PSObject.Properties['Top'])              { $defaults.Top = [double]$raw.Top }
                if ($null -ne $raw.PSObject.Properties['Topmost'])          { $defaults.Topmost = [bool]$raw.Topmost }
                if ($null -ne $raw.PSObject.Properties['AutoEcoOnOffline']) { $defaults.AutoEcoOnOffline = [bool]$raw.AutoEcoOnOffline }
                if ($null -ne $raw.PSObject.Properties['AutoPerfOnOnline']) { $defaults.AutoPerfOnOnline = [bool]$raw.AutoPerfOnOnline }
            }
            catch { }
        }
        return $defaults
    }

    function Save-Config {
        param([double]$Left, [double]$Top, [bool]$Topmost)
        try {
            if (-not (Test-Path $script:ConfigDir)) {
                New-Item -ItemType Directory -Path $script:ConfigDir -Force | Out-Null
            }
            [PSCustomObject]@{
                Left             = [Math]::Round($Left)
                Top              = [Math]::Round($Top)
                Topmost          = $Topmost
                AutoEcoOnOffline = $script:AutoEcoOnOffline
                AutoPerfOnOnline = $script:AutoPerfOnOnline
            } | ConvertTo-Json | Set-Content -Path $script:ConfigPath -Encoding UTF8
        }
        catch { }
    }

    function Test-StartupEnabled {
        return (Test-Path $script:StartupLnk)
    }

    function Set-StartupEnabled {
        param([bool]$Enable)
        if ($Enable) {
            $wsh = New-Object -ComObject WScript.Shell
            $shortcut = $wsh.CreateShortcut($script:StartupLnk)
            if (Test-Path $script:LauncherVbs) {
                $shortcut.TargetPath = 'wscript.exe'
                $shortcut.Arguments = "`"$($script:LauncherVbs)`""
            }
            else {
                $shortcut.TargetPath = 'powershell.exe'
                $shortcut.Arguments = "-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File `"$($script:ScriptPath)`""
            }
            $shortcut.WorkingDirectory = $script:ScriptDir
            $shortcut.Description = 'Power Mode Widget'
            $shortcut.Save()
        }
        else {
            if (Test-Path $script:StartupLnk) {
                Remove-Item -Path $script:StartupLnk -Force -ErrorAction SilentlyContinue
            }
        }
    }

    # --- WPF XAML ---
    [xml]$xaml = @"
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation"
        xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
        Title="Режим энергопотребления"
        Width="306"
        Height="74"
        WindowStyle="None"
        AllowsTransparency="True"
        Background="Transparent"
        ResizeMode="NoResize"
        ShowInTaskbar="False"
        Topmost="True"
        UseLayoutRounding="True"
        SnapsToDevicePixels="True">

    <Window.Resources>
        <Style x:Key="ModeButtonStyle" TargetType="Button">
            <Setter Property="Foreground" Value="#B8C0CC"/>
            <Setter Property="Background" Value="Transparent"/>
            <Setter Property="BorderBrush" Value="Transparent"/>
            <Setter Property="BorderThickness" Value="1"/>
            <Setter Property="Cursor" Value="Hand"/>
            <Setter Property="FontFamily" Value="Segoe UI"/>
            <Setter Property="FontSize" Value="12.5"/>
            <Setter Property="FontWeight" Value="SemiBold"/>
            <Setter Property="FocusVisualStyle" Value="{x:Null}"/>
            <Setter Property="Template">
                <Setter.Value>
                    <ControlTemplate TargetType="Button">
                        <Border x:Name="Bd"
                                Background="{TemplateBinding Background}"
                                BorderBrush="{TemplateBinding BorderBrush}"
                                BorderThickness="{TemplateBinding BorderThickness}"
                                CornerRadius="11"
                                Padding="10,0">
                            <ContentPresenter HorizontalAlignment="Center"
                                              VerticalAlignment="Center"/>
                        </Border>
                        <ControlTemplate.Triggers>
                            <Trigger Property="IsMouseOver" Value="True">
                                <Setter TargetName="Bd" Property="Opacity" Value="0.92"/>
                            </Trigger>
                            <Trigger Property="IsPressed" Value="True">
                                <Setter TargetName="Bd" Property="RenderTransform">
                                    <Setter.Value>
                                        <ScaleTransform ScaleX="0.97" ScaleY="0.97"/>
                                    </Setter.Value>
                                </Setter>
                                <Setter TargetName="Bd" Property="RenderTransformOrigin" Value="0.5,0.5"/>
                            </Trigger>
                        </ControlTemplate.Triggers>
                    </ControlTemplate>
                </Setter.Value>
            </Setter>
        </Style>

        <Style x:Key="CloseBtnStyle" TargetType="Button">
            <Setter Property="Foreground" Value="#6E7785"/>
            <Setter Property="Background" Value="Transparent"/>
            <Setter Property="Cursor" Value="Hand"/>
            <Setter Property="FocusVisualStyle" Value="{x:Null}"/>
            <Setter Property="Template">
                <Setter.Value>
                    <ControlTemplate TargetType="Button">
                        <Border x:Name="CloseBd"
                                Background="{TemplateBinding Background}"
                                CornerRadius="7"
                                Width="20" Height="20">
                            <ContentPresenter HorizontalAlignment="Center" VerticalAlignment="Center"/>
                        </Border>
                        <ControlTemplate.Triggers>
                            <Trigger Property="IsMouseOver" Value="True">
                                <Setter TargetName="CloseBd" Property="Background" Value="#33FF5F56"/>
                                <Setter Property="Foreground" Value="#FF6B6B"/>
                            </Trigger>
                        </ControlTemplate.Triggers>
                    </ControlTemplate>
                </Setter.Value>
            </Setter>
        </Style>
    </Window.Resources>

    <Grid Margin="10">
        <Border x:Name="MainCard"
                Background="#E8181B22"
                BorderBrush="#33FFFFFF"
                BorderThickness="1"
                CornerRadius="16"
                Padding="7,6">
            <Border.Effect>
                <DropShadowEffect BlurRadius="14" ShadowDepth="3" Opacity="0.45" Color="#000000"/>
            </Border.Effect>
            <Border.ContextMenu>
                <ContextMenu x:Name="WidgetMenu">
                    <MenuItem x:Name="MenuAutoEco" Header="Авто-экономия при пропаже интернета" IsCheckable="True"/>
                    <MenuItem x:Name="MenuAutoPerf" Header="Возвращать «Максимум» при появлении сети" IsCheckable="True"/>
                    <Separator/>
                    <MenuItem x:Name="MenuTopmost" Header="Поверх всех окон" IsCheckable="True"/>
                    <MenuItem x:Name="MenuStartup" Header="Запускать с Windows" IsCheckable="True"/>
                    <Separator/>
                    <MenuItem x:Name="MenuRefresh" Header="Обновить статус"/>
                    <MenuItem x:Name="MenuExit" Header="Закрыть"/>
                </ContextMenu>
            </Border.ContextMenu>

            <Grid>
                <Grid.ColumnDefinitions>
                    <ColumnDefinition Width="16"/>
                    <ColumnDefinition Width="*"/>
                    <ColumnDefinition Width="5"/>
                    <ColumnDefinition Width="*"/>
                    <ColumnDefinition Width="14"/>
                    <ColumnDefinition Width="22"/>
                </Grid.ColumnDefinitions>

                <!-- Drag handle -->
                <Grid x:Name="DragHandle" Grid.Column="0" Cursor="SizeAll" Background="Transparent" ToolTip="Перетащить виджет">
                    <Path Data="M2,2 A1.2,1.2 0 1 1 2,4.4 A1.2,1.2 0 1 1 2,2 Z M7,2 A1.2,1.2 0 1 1 7,4.4 A1.2,1.2 0 1 1 7,2 Z M2,7 A1.2,1.2 0 1 1 2,9.4 A1.2,1.2 0 1 1 2,7 Z M7,7 A1.2,1.2 0 1 1 7,9.4 A1.2,1.2 0 1 1 7,7 Z M2,12 A1.2,1.2 0 1 1 2,14.4 A1.2,1.2 0 1 1 2,12 Z M7,12 A1.2,1.2 0 1 1 7,14.4 A1.2,1.2 0 1 1 7,12 Z"
                          Fill="#556070"
                          Width="9" Height="15"
                          Stretch="Uniform"
                          HorizontalAlignment="Center"
                          VerticalAlignment="Center"/>
                </Grid>

                <!-- Eco Mode Button -->
                <Button x:Name="BtnEco" Grid.Column="1" Height="38" Style="{StaticResource ModeButtonStyle}" ToolTip="Включить экономию энергии">
                    <StackPanel Orientation="Horizontal" VerticalAlignment="Center">
                        <Path x:Name="IconEco"
                              Data="M17,8C8,10 5.9,16.17 3.82,21.34L5.71,22L6.66,19.7C7.14,19.87 7.64,20 8,20C19,20 22,3 22,3C21,5 14,5.25 9,6.25C4,7.25 2,11.5 2,13.5C2,15.5 3.75,17.25 3.75,17.25C7,8 17,8 17,8Z"
                              Fill="#8D98A8"
                              Width="14" Height="14"
                              Stretch="Uniform"
                              Margin="0,0,6,0"
                              VerticalAlignment="Center"/>
                        <TextBlock Text="Экономия" VerticalAlignment="Center"/>
                    </StackPanel>
                </Button>

                <!-- Performance Mode Button -->
                <Button x:Name="BtnPerf" Grid.Column="3" Height="38" Style="{StaticResource ModeButtonStyle}" ToolTip="Включить высокую производительность">
                    <StackPanel Orientation="Horizontal" VerticalAlignment="Center">
                        <Path x:Name="IconPerf"
                              Data="M11,21H10L11,14H7.5C6.92,14 6.67,13.68 6.95,13.22L13.15,3H14L13,10H16.5C17.08,10 17.33,10.33 17.05,10.78L11,21Z"
                              Fill="#8D98A8"
                              Width="14" Height="14"
                              Stretch="Uniform"
                              Margin="0,0,5,0"
                              VerticalAlignment="Center"/>
                        <TextBlock Text="Максимум" VerticalAlignment="Center"/>
                    </StackPanel>
                </Button>

                <!-- Internet Status Dot -->
                <Ellipse x:Name="NetDot"
                         Grid.Column="4"
                         Width="7" Height="7"
                         Fill="#6E7785"
                         HorizontalAlignment="Center"
                         VerticalAlignment="Center"
                         ToolTip="Интернет: проверка..."/>

                <!-- Close Button -->
                <Button x:Name="BtnClose" Grid.Column="5" Style="{StaticResource CloseBtnStyle}" ToolTip="Закрыть виджет (ПКМ по виджету для настроек)">
                    <Path Data="M3,3 L9,9 M9,3 L3,9"
                          Stroke="{Binding Foreground, RelativeSource={RelativeSource AncestorType=Button}}"
                          StrokeThickness="1.5"
                          StrokeStartLineCap="Round"
                          StrokeEndLineCap="Round"
                          Width="9" Height="9"
                          Stretch="Uniform"/>
                </Button>
            </Grid>
        </Border>
    </Grid>
</Window>
"@

    $reader = New-Object System.Xml.XmlNodeReader $xaml
    $window = [Windows.Markup.XamlReader]::Load($reader)

    # Controls
    $mainCard     = $window.FindName('MainCard')
    $dragHandle   = $window.FindName('DragHandle')
    $btnEco       = $window.FindName('BtnEco')
    $btnPerf      = $window.FindName('BtnPerf')
    $iconEco      = $window.FindName('IconEco')
    $iconPerf     = $window.FindName('IconPerf')
    $netDot       = $window.FindName('NetDot')
    $btnClose     = $window.FindName('BtnClose')
    $menuAutoEco  = $window.FindName('MenuAutoEco')
    $menuAutoPerf = $window.FindName('MenuAutoPerf')
    $menuTopmost  = $window.FindName('MenuTopmost')
    $menuStartup  = $window.FindName('MenuStartup')
    $menuRefresh  = $window.FindName('MenuRefresh')
    $menuExit     = $window.FindName('MenuExit')

    # Brushes
    $brushConverter = New-Object System.Windows.Media.BrushConverter
    $ecoActiveBg     = $brushConverter.ConvertFromString('#2B10B981')
    $ecoActiveBorder = $brushConverter.ConvertFromString('#9910B981')
    $ecoActiveFg     = $brushConverter.ConvertFromString('#34D399')

    $perfActiveBg     = $brushConverter.ConvertFromString('#2BF59E0B')
    $perfActiveBorder = $brushConverter.ConvertFromString('#99F59E0B')
    $perfActiveFg     = $brushConverter.ConvertFromString('#FBBF24')

    $inactiveBg     = $brushConverter.ConvertFromString('#00000000')
    $inactiveBorder = $brushConverter.ConvertFromString('#00000000')
    $inactiveFg     = $brushConverter.ConvertFromString('#9BA4B2')

    $netOnlineBrush  = $brushConverter.ConvertFromString('#34D399')
    $netOfflineBrush = $brushConverter.ConvertFromString('#F87171')
    $netWaitBrush    = $brushConverter.ConvertFromString('#6E7785')

    function Update-UiState {
        $state = Get-CurrentPowerMode

        if ($state.Mode -eq 'eco') {
            $btnEco.Background  = $ecoActiveBg
            $btnEco.BorderBrush = $ecoActiveBorder
            $btnEco.Foreground  = $ecoActiveFg
            $iconEco.Fill       = $ecoActiveFg

            $btnPerf.Background  = $inactiveBg
            $btnPerf.BorderBrush = $inactiveBorder
            $btnPerf.Foreground  = $inactiveFg
            $iconPerf.Fill       = $inactiveFg
        }
        elseif ($state.Mode -eq 'perf') {
            $btnPerf.Background  = $perfActiveBg
            $btnPerf.BorderBrush = $perfActiveBorder
            $btnPerf.Foreground  = $perfActiveFg
            $iconPerf.Fill       = $perfActiveFg

            $btnEco.Background  = $inactiveBg
            $btnEco.BorderBrush = $inactiveBorder
            $btnEco.Foreground  = $inactiveFg
            $iconEco.Fill       = $inactiveFg
        }
        else {
            $btnEco.Background  = $inactiveBg
            $btnEco.BorderBrush = $inactiveBorder
            $btnEco.Foreground  = $inactiveFg
            $iconEco.Fill       = $inactiveFg

            $btnPerf.Background  = $inactiveBg
            $btnPerf.BorderBrush = $inactiveBorder
            $btnPerf.Foreground  = $inactiveFg
            $iconPerf.Fill       = $inactiveFg
        }

        $autoState = if ($script:AutoEcoOnOffline) { 'Вкл' } else { 'Выкл' }
        $mainCard.ToolTip = "Режим: $($state.Label)`nИнтернет: $($script:NetStatusLabel) | Авто-экономия: $autoState`nПКМ — настройки виджета"
    }

    function Process-NetworkCheck {
        $now = [DateTime]::UtcNow

        if ($null -ne $script:NetTask -and $script:NetTask.IsCompleted) {
            $isOnline = $false
            try {
                $isOnline = [bool]$script:NetTask.Result
            }
            catch {
                $isOnline = $false
            }
            $script:NetTask = $null
            $script:LastNetCheck = $now

            if ($isOnline) {
                $wasOffline = $script:IsOffline
                $script:OfflineStreak = 0
                $script:IsOffline = $false
                $script:NetStatusLabel = 'Онлайн'
                $netDot.Fill = $netOnlineBrush
                $netDot.ToolTip = 'Интернет: Онлайн'

                if ($wasOffline -and $script:AutoPerfOnOnline) {
                    Set-PowerMode -Mode 'perf'
                }
                Update-UiState
            }
            else {
                $script:OfflineStreak++
                # Require 2 consecutive failures (~10 sec) to avoid single-packet false triggers
                if ($script:OfflineStreak -ge 2) {
                    $justWentOffline = (-not $script:IsOffline)
                    $script:IsOffline = $true
                    $script:NetStatusLabel = 'Офлайн'
                    $netDot.Fill = $netOfflineBrush
                    $netDot.ToolTip = 'Интернет: Офлайн'

                    if ($justWentOffline -and $script:AutoEcoOnOffline) {
                        Set-PowerMode -Mode 'eco'
                    }
                    Update-UiState
                }
            }
        }
        elseif ($null -eq $script:NetTask -and ($now - $script:LastNetCheck).TotalSeconds -ge 5) {
            $script:NetTask = [NetMonitorHelper]::CheckOnlineAsync()
        }
    }

    # Load saved config
    $cfg = Load-Config
    $workArea = [System.Windows.SystemParameters]::WorkArea
    if ($cfg.Left -ge 0 -and $cfg.Top -ge 0 -and
        $cfg.Left -le ($workArea.Right - 60) -and $cfg.Top -le ($workArea.Bottom - 40)) {
        $window.Left = $cfg.Left
        $window.Top  = $cfg.Top
    }
    else {
        $window.Left = $workArea.Right - $window.Width - 16
        $window.Top  = $workArea.Bottom - $window.Height - 16
    }

    $script:AutoEcoOnOffline = $cfg.AutoEcoOnOffline
    $script:AutoPerfOnOnline = $cfg.AutoPerfOnOnline
    $window.Topmost          = $cfg.Topmost

    $menuAutoEco.IsChecked  = $script:AutoEcoOnOffline
    $menuAutoPerf.IsChecked = $script:AutoPerfOnOnline
    $menuTopmost.IsChecked  = $cfg.Topmost
    $menuStartup.IsChecked  = Test-StartupEnabled

    # Dragging
    $dragAction = {
        param($sender, $e)
        if ($e.ChangedButton -eq [System.Windows.Input.MouseButton]::Left) {
            try {
                $window.DragMove()
                Save-Config -Left $window.Left -Top $window.Top -Topmost $window.Topmost
            }
            catch { }
        }
    }
    $dragHandle.Add_MouseLeftButtonDown($dragAction)
    $mainCard.Add_MouseLeftButtonDown($dragAction)

    # Button actions
    $btnEco.Add_Click({
        Set-PowerMode -Mode 'eco'
        Update-UiState
    })

    $btnPerf.Add_Click({
        Set-PowerMode -Mode 'perf'
        Update-UiState
    })

    $btnClose.Add_Click({
        Save-Config -Left $window.Left -Top $window.Top -Topmost $window.Topmost
        $window.Close()
    })

    # Context menu actions
    $menuAutoEco.Add_Click({
        $script:AutoEcoOnOffline = [bool]$menuAutoEco.IsChecked
        Save-Config -Left $window.Left -Top $window.Top -Topmost $window.Topmost
        Update-UiState
    })

    $menuAutoPerf.Add_Click({
        $script:AutoPerfOnOnline = [bool]$menuAutoPerf.IsChecked
        Save-Config -Left $window.Left -Top $window.Top -Topmost $window.Topmost
        Update-UiState
    })

    $menuTopmost.Add_Click({
        $window.Topmost = [bool]$menuTopmost.IsChecked
        Save-Config -Left $window.Left -Top $window.Top -Topmost $window.Topmost
    })

    $menuStartup.Add_Click({
        Set-StartupEnabled -Enable ([bool]$menuStartup.IsChecked)
        $menuStartup.IsChecked = Test-StartupEnabled
    })

    $menuRefresh.Add_Click({
        $script:LastNetCheck = [DateTime]::MinValue
        Process-NetworkCheck
        Update-UiState
    })

    $menuExit.Add_Click({
        Save-Config -Left $window.Left -Top $window.Top -Topmost $window.Topmost
        $window.Close()
    })

    # Periodic timer (1.5s tick for smooth async internet checks + 5s power plan sync)
    $timer = New-Object System.Windows.Threading.DispatcherTimer
    $timer.Interval = [TimeSpan]::FromMilliseconds(1500)
    $timer.Add_Tick({
        Process-NetworkCheck
        $now = [DateTime]::UtcNow
        if (($now - $script:LastPowerSync).TotalSeconds -ge 5) {
            $script:LastPowerSync = $now
            Update-UiState
        }
    })
    $timer.Start()

    $window.Add_Closed({
        $timer.Stop()
    })

    $netDot.Fill = $netWaitBrush
    Process-NetworkCheck
    Update-UiState
    $null = $window.ShowDialog()
}
finally {
    if ($mutex) {
        $mutex.ReleaseMutex()
        $mutex.Dispose()
    }
}
