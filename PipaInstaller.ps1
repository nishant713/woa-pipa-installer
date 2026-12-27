#Requires -Version 5.1
<#
.SYNOPSIS
    One-Click GUI Windows 11 ARM64 Installer for Xiaomi Pad 6 (pipa).
.DESCRIPTION
    Dark Fluent-inspired WPF GUI orchestrating the woa-pipa-pvt / woa-pipa-v2 workflow:
    backup -> firmware extraction -> safe disk formatting -> DISM apply -> unattend/registry/BCD
    -> Kona BSP + driverpack injection -> firmware deploy -> Wi-Fi BDF swap -> fastboot boot / guarded boot_a flash.
#>

param(
    [switch]$SelfCheck
)

$ErrorActionPreference = 'Stop'
$InstallerRoot = $PSScriptRoot
$RepoRoot = Split-Path $InstallerRoot -Parent
$CoreDir = Join-Path $InstallerRoot 'core'

# Dot-source backend modules
. (Join-Path $CoreDir 'PipaCommon.ps1')
. (Join-Path $CoreDir 'PipaBackup.ps1')
. (Join-Path $CoreDir 'PipaFirmware.ps1')
. (Join-Path $CoreDir 'PipaUefi.ps1')
. (Join-Path $CoreDir 'PipaPartition.ps1')
. (Join-Path $CoreDir 'PipaSmmu.ps1')
. (Join-Path $CoreDir 'PipaDeploy.ps1')

if ($SelfCheck) {
    Write-Output 'PipaInstaller self-check: core modules loaded OK.'
    exit 0
}

# Require Administrator (Launch-PipaInstaller.cmd auto-elevates; handle direct PS launch too)
if (-not (Test-IsAdmin)) {
    Start-Process -FilePath 'powershell.exe' -Verb RunAs -ArgumentList "-NoProfile -ExecutionPolicy Bypass -STA -WindowStyle Hidden -File `"$PSCommandPath`""
    exit 0
}

Add-Type -AssemblyName PresentationFramework, PresentationCore, WindowsBase, System.Windows.Forms

# Default workspace & auto-detected paths
$DefaultWorkDir = Join-Path $env:USERPROFILE 'pipa-installer-work'
$DefaultDriverPack = ''
foreach ($candDp in @((Join-Path $InstallerRoot 'driverpack'), (Join-Path $RepoRoot 'driverpack'))) {
    if (Test-Path (Join-Path $candDp 'inf')) { $DefaultDriverPack = $candDp; break }
}
$DefaultPlatformTools = if (Test-Path 'C:\platform-tools\adb.exe') { 'C:\platform-tools' } else { '' }
$DefaultFwDir = Join-Path $DefaultWorkDir 'firmware'

$script:LogQueue = [System.Collections.Concurrent.ConcurrentQueue[hashtable]]::new()
$script:ProgressState = [hashtable]::Synchronized(@{ Percent = 0.0; Status = 'Ready'; Running = $false; StartTime = $null; LastError = $null; Done = $false })
$script:ActiveRunspace = $null
$script:ActivePS = $null
$script:ActiveAsync = $null
$script:WimEditions = @()

[xml]$Xaml = @'
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation"
        xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
        Title="Xiaomi Pad 6 (pipa) - Windows 11 One-Click Installer"
        Width="1160" Height="780" MinWidth="1020" MinHeight="680"
        WindowStartupLocation="CenterScreen"
        Background="#0D1117" Foreground="#E6EDF3"
        FontFamily="Segoe UI">
  <Window.Resources>
    <SolidColorBrush x:Key="BgBase" Color="#0D1117"/>
    <SolidColorBrush x:Key="BgSide" Color="#11161F"/>
    <SolidColorBrush x:Key="BgCard" Color="#161C27"/>
    <SolidColorBrush x:Key="BgInput" Color="#0F141C"/>
    <SolidColorBrush x:Key="BorderSubtle" Color="#263042"/>
    <SolidColorBrush x:Key="Accent" Color="#3B82F6"/>
    <SolidColorBrush x:Key="AccentHover" Color="#2563EB"/>
    <SolidColorBrush x:Key="Success" Color="#22C55E"/>
    <SolidColorBrush x:Key="Warn" Color="#F59E0B"/>
    <SolidColorBrush x:Key="Danger" Color="#EF4444"/>
    <SolidColorBrush x:Key="TextMain" Color="#E6EDF3"/>
    <SolidColorBrush x:Key="TextMuted" Color="#8B98AD"/>

    <Style TargetType="TextBox">
      <Setter Property="Background" Value="#0F141C"/>
      <Setter Property="Foreground" Value="#E6EDF3"/>
      <Setter Property="BorderBrush" Value="#2A3548"/>
      <Setter Property="BorderThickness" Value="1"/>
      <Setter Property="Padding" Value="8,5"/>
      <Setter Property="FontSize" Value="12.5"/>
      <Setter Property="CaretBrush" Value="#E6EDF3"/>
      <Setter Property="VerticalContentAlignment" Value="Center"/>
    </Style>
    <Style TargetType="PasswordBox">
      <Setter Property="Background" Value="#0F141C"/>
      <Setter Property="Foreground" Value="#E6EDF3"/>
      <Setter Property="BorderBrush" Value="#2A3548"/>
      <Setter Property="BorderThickness" Value="1"/>
      <Setter Property="Padding" Value="8,5"/>
      <Setter Property="FontSize" Value="12.5"/>
      <Setter Property="CaretBrush" Value="#E6EDF3"/>
      <Setter Property="VerticalContentAlignment" Value="Center"/>
    </Style>
    <Style TargetType="ComboBox">
      <Setter Property="Background" Value="#0F141C"/>
      <Setter Property="Foreground" Value="#11161F"/>
      <Setter Property="BorderBrush" Value="#2A3548"/>
      <Setter Property="Padding" Value="6,4"/>
      <Setter Property="FontSize" Value="12.5"/>
    </Style>
    <Style TargetType="CheckBox">
      <Setter Property="Foreground" Value="#CBD5E1"/>
      <Setter Property="FontSize" Value="12.5"/>
      <Setter Property="Margin" Value="0,3,14,3"/>
    </Style>
    <Style TargetType="RadioButton">
      <Setter Property="Foreground" Value="#CBD5E1"/>
      <Setter Property="FontSize" Value="12.5"/>
      <Setter Property="Margin" Value="0,3,16,3"/>
    </Style>
    <Style x:Key="SecBtn" TargetType="Button">
      <Setter Property="Background" Value="#1F2937"/>
      <Setter Property="Foreground" Value="#E6EDF3"/>
      <Setter Property="BorderBrush" Value="#334155"/>
      <Setter Property="BorderThickness" Value="1"/>
      <Setter Property="Padding" Value="12,6"/>
      <Setter Property="FontSize" Value="12.5"/>
      <Setter Property="Cursor" Value="Hand"/>
      <Setter Property="Template">
        <Setter.Value>
          <ControlTemplate TargetType="Button">
            <Border Background="{TemplateBinding Background}" BorderBrush="{TemplateBinding BorderBrush}"
                    BorderThickness="{TemplateBinding BorderThickness}" CornerRadius="6" Padding="{TemplateBinding Padding}">
              <ContentPresenter HorizontalAlignment="Center" VerticalAlignment="Center"/>
            </Border>
          </ControlTemplate>
        </Setter.Value>
      </Setter>
      <Style.Triggers>
        <Trigger Property="IsMouseOver" Value="True">
          <Setter Property="Background" Value="#2B374A"/>
        </Trigger>
        <Trigger Property="IsEnabled" Value="False">
          <Setter Property="Opacity" Value="0.45"/>
        </Trigger>
      </Style.Triggers>
    </Style>
    <Style x:Key="PrimaryBtn" TargetType="Button" BasedOn="{StaticResource SecBtn}">
      <Setter Property="Background" Value="#2563EB"/>
      <Setter Property="BorderBrush" Value="#3B82F6"/>
      <Setter Property="FontWeight" Value="SemiBold"/>
      <Setter Property="FontSize" Value="13.5"/>
      <Setter Property="Padding" Value="18,10"/>
      <Style.Triggers>
        <Trigger Property="IsMouseOver" Value="True">
          <Setter Property="Background" Value="#1D4ED8"/>
        </Trigger>
      </Style.Triggers>
    </Style>
    <Style x:Key="DangerBtn" TargetType="Button" BasedOn="{StaticResource SecBtn}">
      <Setter Property="Background" Value="#7F1D1D"/>
      <Setter Property="BorderBrush" Value="#B91C1C"/>
      <Style.Triggers>
        <Trigger Property="IsMouseOver" Value="True">
          <Setter Property="Background" Value="#991B1B"/>
        </Trigger>
      </Style.Triggers>
    </Style>
    <Style x:Key="NavBtn" TargetType="Button">
      <Setter Property="Background" Value="Transparent"/>
      <Setter Property="Foreground" Value="#9AA7BA"/>
      <Setter Property="BorderThickness" Value="0"/>
      <Setter Property="Padding" Value="14,10"/>
      <Setter Property="FontSize" Value="13"/>
      <Setter Property="HorizontalContentAlignment" Value="Left"/>
      <Setter Property="Cursor" Value="Hand"/>
      <Setter Property="Template">
        <Setter.Value>
          <ControlTemplate TargetType="Button">
            <Border Background="{TemplateBinding Background}" CornerRadius="7" Padding="{TemplateBinding Padding}" Margin="8,2">
              <ContentPresenter HorizontalAlignment="Left" VerticalAlignment="Center"/>
            </Border>
          </ControlTemplate>
        </Setter.Value>
      </Setter>
      <Style.Triggers>
        <Trigger Property="IsMouseOver" Value="True">
          <Setter Property="Background" Value="#1A2230"/>
          <Setter Property="Foreground" Value="#E6EDF3"/>
        </Trigger>
      </Style.Triggers>
    </Style>
    <Style x:Key="Card" TargetType="Border">
      <Setter Property="Background" Value="#161C27"/>
      <Setter Property="BorderBrush" Value="#242E40"/>
      <Setter Property="BorderThickness" Value="1"/>
      <Setter Property="CornerRadius" Value="10"/>
      <Setter Property="Padding" Value="16,13"/>
      <Setter Property="Margin" Value="0,0,0,12"/>
    </Style>
  </Window.Resources>

  <Grid>
    <Grid.RowDefinitions>
      <RowDefinition Height="64"/>
      <RowDefinition Height="*"/>
      <RowDefinition Height="58"/>
    </Grid.RowDefinitions>

    <!-- Header Bar -->
    <Border Grid.Row="0" Background="#11161F" BorderBrush="#242E40" BorderThickness="0,0,0,1" Padding="18,0">
      <Grid>
        <Grid.ColumnDefinitions>
          <ColumnDefinition Width="Auto"/>
          <ColumnDefinition Width="*"/>
          <ColumnDefinition Width="Auto"/>
        </Grid.ColumnDefinitions>
        <StackPanel Grid.Column="0" Orientation="Horizontal" VerticalAlignment="Center">
          <Border Width="36" Height="36" CornerRadius="9" Background="#2563EB" Margin="0,0,12,0">
            <TextBlock Text="W" FontWeight="Bold" FontSize="18" Foreground="White" HorizontalAlignment="Center" VerticalAlignment="Center"/>
          </Border>
          <StackPanel VerticalAlignment="Center">
            <TextBlock Text="Xiaomi Pad 6 (pipa) Windows 11 Installer" FontSize="15.5" FontWeight="SemiBold" Foreground="#F1F5F9"/>
            <TextBlock Text="woa-pipa-pvt • Snapdragon 870 (SM8250-AC) • Mu-Silicium UEFI • Offline DriverPack" FontSize="11.5" Foreground="#8B98AD"/>
          </StackPanel>
        </StackPanel>

        <!-- Live Device Status Pills -->
        <StackPanel Grid.Column="2" Orientation="Horizontal" VerticalAlignment="Center">
          <Border x:Name="PillAdb" CornerRadius="12" Background="#1E293B" BorderBrush="#334155" BorderThickness="1" Padding="10,4" Margin="0,0,8,0">
            <TextBlock x:Name="TxtPillAdb" Text="ADB: Checking" FontSize="11.5" Foreground="#94A3B8"/>
          </Border>
          <Border x:Name="PillFb" CornerRadius="12" Background="#1E293B" BorderBrush="#334155" BorderThickness="1" Padding="10,4" Margin="0,0,8,0">
            <TextBlock x:Name="TxtPillFb" Text="Fastboot: -" FontSize="11.5" Foreground="#94A3B8"/>
          </Border>
          <Border x:Name="PillDisk" CornerRadius="12" Background="#1E293B" BorderBrush="#334155" BorderThickness="1" Padding="10,4" Margin="0,0,10,0">
            <TextBlock x:Name="TxtPillDisk" Text="UFS Disk: -" FontSize="11.5" Foreground="#94A3B8"/>
          </Border>
          <Button x:Name="BtnRefresh" Content="Refresh" Style="{StaticResource SecBtn}" Padding="10,4" FontSize="11.5"/>
        </StackPanel>
      </Grid>
    </Border>

    <!-- Main Body -->
    <Grid Grid.Row="1">
      <Grid.ColumnDefinitions>
        <ColumnDefinition Width="210"/>
        <ColumnDefinition Width="*"/>
      </Grid.ColumnDefinitions>

      <!-- Left Navigation -->
      <Border Grid.Column="0" Background="#11161F" BorderBrush="#242E40" BorderThickness="0,0,1,0" Padding="0,14,0,14">
        <DockPanel LastChildFill="False">
          <StackPanel DockPanel.Dock="Top">
            <TextBlock Text="WORKFLOW" FontSize="10.5" FontWeight="SemiBold" Foreground="#64748B" Margin="20,4,0,6"/>
            <Button x:Name="NavInstall" Content="  One-Click Install" Style="{StaticResource NavBtn}"/>
            <Button x:Name="NavFirmware" Content="  Firmware &amp; UEFI" Style="{StaticResource NavBtn}"/>
            <Button x:Name="NavTools" Content="  Tools &amp; Recovery" Style="{StaticResource NavBtn}"/>
            <Button x:Name="NavLog" Content="  Live Log" Style="{StaticResource NavBtn}"/>
          </StackPanel>

          <Border DockPanel.Dock="Bottom" Margin="12,0" Padding="11" CornerRadius="8" Background="#1F1912" BorderBrush="#5C3D12" BorderThickness="1">
            <StackPanel>
              <TextBlock Text="SAFETY NOTICE" FontSize="10.5" FontWeight="Bold" Foreground="#F59E0B" Margin="0,0,0,3"/>
              <TextBlock Text="If Windows asks to Initialize a disk when connecting TWRP/UEFI mass storage, always click CANCEL."
                         FontSize="11" Foreground="#FDE68A" TextWrapping="Wrap" LineHeight="15"/>
            </StackPanel>
          </Border>
        </DockPanel>
      </Border>

      <!-- Right Content Area -->
      <Grid Grid.Column="1" Background="#0D1117">

        <!-- VIEW 1: ONE-CLICK INSTALL -->
        <ScrollViewer x:Name="ViewInstall" VerticalScrollBarVisibility="Auto" Padding="22,18">
          <StackPanel>
            <!-- Warning Banner -->
            <Border Background="#172033" BorderBrush="#2B3E5E" BorderThickness="1" CornerRadius="9" Padding="14,10" Margin="0,0,0,14">
              <Grid>
                <Grid.ColumnDefinitions>
                  <ColumnDefinition Width="*"/>
                  <ColumnDefinition Width="Auto"/>
                </Grid.ColumnDefinitions>
                <StackPanel>
                  <TextBlock Text="Only Prerequisite: Unlocked Bootloader - Auto TWRP, Partition &amp; Install" FontWeight="SemiBold" FontSize="13" Foreground="#93C5FD"/>
                  <TextBlock Text="Connect your unlocked Xiaomi Pad 6 in fastboot, Android, or TWRP. The installer automatically fetches platform-tools, driverpack, Kona BSP, and TWRP, backs up partitions, partitions storage, and installs Windows 11 + drivers + firmware."
                             FontSize="11.5" Foreground="#B6C4D9" TextWrapping="Wrap" Margin="0,2,0,0"/>
                </StackPanel>
                <Button x:Name="BtnGetPt" Grid.Column="1" Content="Install platform-tools" Style="{StaticResource SecBtn}" VerticalAlignment="Center" Margin="12,0,0,0"/>
              </Grid>
            </Border>

            <!-- Card: Windows Image -->
            <Border Style="{StaticResource Card}">
              <StackPanel>
                <TextBlock Text="1. Windows 11 ARM64 Image" FontSize="13.5" FontWeight="SemiBold" Foreground="#F1F5F9" Margin="0,0,0,8"/>
                <Grid Margin="0,0,0,8">
                  <Grid.ColumnDefinitions>
                    <ColumnDefinition Width="150"/>
                    <ColumnDefinition Width="*"/>
                    <ColumnDefinition Width="Auto"/>
                  </Grid.ColumnDefinitions>
                  <TextBlock Text="ISO / WIM / ESD:" Foreground="#9AA7BA" VerticalAlignment="Center"/>
                  <TextBox x:Name="TxtWinSource" Grid.Column="1" Margin="0,0,8,0"/>
                  <Button x:Name="BtnBrowseWin" Grid.Column="2" Content="Browse..." Style="{StaticResource SecBtn}"/>
                </Grid>
                <Grid>
                  <Grid.ColumnDefinitions>
                    <ColumnDefinition Width="150"/>
                    <ColumnDefinition Width="*"/>
                    <ColumnDefinition Width="Auto"/>
                  </Grid.ColumnDefinitions>
                  <TextBlock Text="Edition Index:" Foreground="#9AA7BA" VerticalAlignment="Center"/>
                  <ComboBox x:Name="CmbEdition" Grid.Column="1" Margin="0,0,8,0"/>
                  <Button x:Name="BtnScanWim" Grid.Column="2" Content="Scan Editions" Style="{StaticResource SecBtn}"/>
                </Grid>
              </StackPanel>
            </Border>

            <!-- Card: Drivers & UEFI -->
            <Border Style="{StaticResource Card}">
              <StackPanel>
                <TextBlock Text="2. Drivers, Firmware &amp; Mu-Silicium UEFI" FontSize="13.5" FontWeight="SemiBold" Foreground="#F1F5F9" Margin="0,0,0,8"/>
                <Grid Margin="0,0,0,7">
                  <Grid.ColumnDefinitions>
                    <ColumnDefinition Width="150"/>
                    <ColumnDefinition Width="*"/>
                    <ColumnDefinition Width="Auto"/>
                    <ColumnDefinition Width="Auto"/>
                  </Grid.ColumnDefinitions>
                  <TextBlock Text="woa-pipa DriverPack:" Foreground="#9AA7BA" VerticalAlignment="Center"/>
                  <TextBox x:Name="TxtDriverPack" Grid.Column="1" Margin="0,0,8,0"/>
                  <Button x:Name="BtnFetchDp" Grid.Column="2" Content="Fetch Release" Style="{StaticResource SecBtn}" Margin="0,0,6,0" ToolTip="Download latest pipa-driverpack*.zip from GitHub Releases"/>
                  <Button x:Name="BtnBrowseDp" Grid.Column="3" Content="Browse..." Style="{StaticResource SecBtn}"/>
                </Grid>
                <Grid Margin="0,0,0,7">
                  <Grid.ColumnDefinitions>
                    <ColumnDefinition Width="150"/>
                    <ColumnDefinition Width="*"/>
                    <ColumnDefinition Width="Auto"/>
                    <ColumnDefinition Width="Auto"/>
                  </Grid.ColumnDefinitions>
                  <TextBlock Text="Kona BSP Drivers:" Foreground="#9AA7BA" VerticalAlignment="Center"/>
                  <TextBox x:Name="TxtKonaBsp" Grid.Column="1" Margin="0,0,8,0" ToolTip="Path to windows_silicon_qcom_kona\Drivers"/>
                  <Button x:Name="BtnFetchKona" Grid.Column="2" Content="Download" Style="{StaticResource SecBtn}" Margin="0,0,6,0" ToolTip="Download WOA-Project/windows_silicon_qcom_kona from GitHub"/>
                  <Button x:Name="BtnBrowseKona" Grid.Column="3" Content="Browse..." Style="{StaticResource SecBtn}"/>
                </Grid>
                <Grid Margin="0,0,0,7">
                  <Grid.ColumnDefinitions>
                    <ColumnDefinition Width="150"/>
                    <ColumnDefinition Width="*"/>
                    <ColumnDefinition Width="Auto"/>
                  </Grid.ColumnDefinitions>
                  <TextBlock Text="Extra / qcpep8250:" Foreground="#9AA7BA" VerticalAlignment="Center"/>
                  <TextBox x:Name="TxtExtraDrv" Grid.Column="1" Margin="0,0,8,0" ToolTip="Optional: qcpep8250 or local patched Qualcomm drivers folder"/>
                  <Button x:Name="BtnBrowseExtra" Grid.Column="2" Content="Browse..." Style="{StaticResource SecBtn}"/>
                </Grid>
                <Grid Margin="0,0,0,7">
                  <Grid.ColumnDefinitions>
                    <ColumnDefinition Width="150"/>
                    <ColumnDefinition Width="*"/>
                    <ColumnDefinition Width="Auto"/>
                  </Grid.ColumnDefinitions>
                  <TextBlock Text="Firmware Folder:" Foreground="#9AA7BA" VerticalAlignment="Center"/>
                  <TextBox x:Name="TxtFwDir" Grid.Column="1" Margin="0,0,8,0"/>
                  <Button x:Name="BtnBrowseFw" Grid.Column="2" Content="Browse..." Style="{StaticResource SecBtn}"/>
                </Grid>
                <Grid Margin="0,0,0,7">
                  <Grid.ColumnDefinitions>
                    <ColumnDefinition Width="150"/>
                    <ColumnDefinition Width="*"/>
                    <ColumnDefinition Width="Auto"/>
                    <ColumnDefinition Width="Auto"/>
                  </Grid.ColumnDefinitions>
                  <TextBlock Text="UEFI Image (.img):" Foreground="#9AA7BA" VerticalAlignment="Center"/>
                  <TextBox x:Name="TxtUefiImg" Grid.Column="1" Margin="0,0,8,0" ToolTip="Leave blank to auto-download latest Mu-pipa.img from GitHub Releases (or build in Firmware &amp; UEFI tab)"/>
                  <Button x:Name="BtnFetchUefi" Grid.Column="2" Content="Download" Style="{StaticResource SecBtn}" Margin="0,0,6,0" ToolTip="Download latest verified Mu-pipa.img from GitHub Releases"/>
                  <Button x:Name="BtnBrowseUefi" Grid.Column="3" Content="Browse..." Style="{StaticResource SecBtn}"/>
                </Grid>
                <Grid Margin="0,0,0,4">
                  <Grid.ColumnDefinitions>
                    <ColumnDefinition Width="150"/>
                    <ColumnDefinition Width="*"/>
                    <ColumnDefinition Width="Auto"/>
                    <ColumnDefinition Width="Auto"/>
                  </Grid.ColumnDefinitions>
                  <TextBlock Text="TWRP Recovery (opt):" Foreground="#9AA7BA" VerticalAlignment="Center"/>
                  <TextBox x:Name="TxtRecImg" Grid.Column="1" Margin="0,0,8,0" ToolTip="Leave blank to auto-download TWRP for temporary fastboot boot"/>
                  <Button x:Name="BtnFetchRec" Grid.Column="2" Content="Download" Style="{StaticResource SecBtn}" Margin="0,0,6,0" ToolTip="Download TWRP recovery image for pipa"/>
                  <Button x:Name="BtnBrowseRec" Grid.Column="3" Content="Browse..." Style="{StaticResource SecBtn}"/>
                </Grid>
                <TextBlock Text="Note: GPU SMMU (qcsmmu8250) is patched locally from Kona BSP (OFFI[5]=0xFF + skip-0xFF guard) and paired with boot-start pipagpu.sys. qcpep8250 is not in driverpack; add it in Extra Drivers if needed."
                           FontSize="11" Foreground="#7C8BA1" Margin="150,2,0,0" TextWrapping="Wrap"/>
              </StackPanel>
            </Border>

            <!-- Card: Unattend Account -->
            <Border Style="{StaticResource Card}">
              <StackPanel>
                <TextBlock Text="3. Windows Account &amp; OOBE Bypass (Unattend)" FontSize="13.5" FontWeight="SemiBold" Foreground="#F1F5F9" Margin="0,0,0,8"/>
                <Grid Margin="0,0,0,8">
                  <Grid.ColumnDefinitions>
                    <ColumnDefinition Width="110"/>
                    <ColumnDefinition Width="*"/>
                    <ColumnDefinition Width="20"/>
                    <ColumnDefinition Width="110"/>
                    <ColumnDefinition Width="*"/>
                  </Grid.ColumnDefinitions>
                  <TextBlock Text="Username:" Foreground="#9AA7BA" VerticalAlignment="Center"/>
                  <TextBox x:Name="TxtUser" Grid.Column="1" Text="pipa"/>
                  <TextBlock Grid.Column="3" Text="Password:" Foreground="#9AA7BA" VerticalAlignment="Center"/>
                  <PasswordBox x:Name="PwdBox" Grid.Column="4"/>
                </Grid>
                <Grid>
                  <Grid.ColumnDefinitions>
                    <ColumnDefinition Width="110"/>
                    <ColumnDefinition Width="*"/>
                    <ColumnDefinition Width="20"/>
                    <ColumnDefinition Width="110"/>
                    <ColumnDefinition Width="*"/>
                  </Grid.ColumnDefinitions>
                  <TextBlock Text="PC Name:" Foreground="#9AA7BA" VerticalAlignment="Center"/>
                  <TextBox x:Name="TxtPcName" Grid.Column="1" Text="PIPA"/>
                  <TextBlock Grid.Column="3" Text="Time Zone:" Foreground="#9AA7BA" VerticalAlignment="Center"/>
                  <TextBox x:Name="TxtTimeZone" Grid.Column="4" Text="India Standard Time"/>
                </Grid>
                <WrapPanel Margin="0,10,0,0">
                  <CheckBox x:Name="ChkAutoLogon" Content="Auto-logon to desktop" IsChecked="True"/>
                  <CheckBox x:Name="ChkAutoFirstBoot" Content="Run C:\pipa\firstboot.ps1 on first logon" IsChecked="True"/>
                  <CheckBox x:Name="ChkEnableKdnet" Content="Enable KDNET USB debug (disables USB host)"/>
                </WrapPanel>
              </StackPanel>
            </Border>

            <!-- Card: Pipeline Options & Workspace -->
            <Border Style="{StaticResource Card}">
              <StackPanel>
                <TextBlock Text="4. Install Pipeline &amp; Boot Mode" FontSize="13.5" FontWeight="SemiBold" Foreground="#F1F5F9" Margin="0,0,0,8"/>
                <Grid Margin="0,0,0,8">
                  <Grid.ColumnDefinitions>
                    <ColumnDefinition Width="150"/>
                    <ColumnDefinition Width="*"/>
                    <ColumnDefinition Width="Auto"/>
                  </Grid.ColumnDefinitions>
                  <TextBlock Text="Workspace / Backups:" Foreground="#9AA7BA" VerticalAlignment="Center"/>
                  <TextBox x:Name="TxtWorkDir" Grid.Column="1" Margin="0,0,8,0"/>
                  <Button x:Name="BtnBrowseWork" Grid.Column="2" Content="Browse..." Style="{StaticResource SecBtn}"/>
                </Grid>
                <WrapPanel Margin="0,2,0,8">
                  <CheckBox x:Name="ChkDoBackup" Content="MD5-verified partition backup (&lt;=512 MiB)" IsChecked="True"/>
                  <CheckBox x:Name="ChkDoExtractFw" Content="Auto-extract firmware before wiping" IsChecked="True"/>
                  <CheckBox x:Name="ChkDownloadGpuFw" Content="Download a650_gmu + a650_sqe (linux-firmware)" IsChecked="True"/>
                  <CheckBox x:Name="ChkFullKona" Content="Include Kona peripherals (I2C, SPI, UART, PCIe, WLAN, BT, USBHost)" IsChecked="True"/>
                  <CheckBox x:Name="ChkCustomLayout" Content="Allow custom partition layout (dual boot / 128 GB)"/>
                </WrapPanel>
                <WrapPanel Margin="0,0,0,8" VerticalAlignment="Center">
                  <TextBlock Text="Storage Layout:" Foreground="#9AA7BA" VerticalAlignment="Center" Margin="0,0,12,0"/>
                  <RadioButton x:Name="RbPartAuto" Content="Auto (keep esp/win or Windows-only)" IsChecked="True"/>
                  <RadioButton x:Name="RbPartWinOnly" Content="Windows only (replace userdata)"/>
                  <RadioButton x:Name="RbPartDual" Content="Dual boot (shrink userdata)"/>
                  <TextBlock Text="Win GiB:" Foreground="#9AA7BA" VerticalAlignment="Center" Margin="6,0,6,0"/>
                  <TextBox x:Name="TxtDualWinGiB" Text="120" Width="56" VerticalContentAlignment="Center"/>
                  <RadioButton x:Name="RbPartSkip" Content="Skip" Margin="12,3,0,3"/>
                </WrapPanel>
                <StackPanel Orientation="Horizontal">
                  <TextBlock Text="After Install:" Foreground="#9AA7BA" VerticalAlignment="Center" Margin="0,0,14,0"/>
                  <RadioButton x:Name="RbSafeBoot" Content="Safe temporary boot (fastboot boot - recommended)" IsChecked="True"/>
                  <RadioButton x:Name="RbFlashBootA" Content="Flash UEFI to boot_a (requires FLASH confirmation)"/>
                  <RadioButton x:Name="RbNoBoot" Content="Do not boot yet"/>
                </StackPanel>
              </StackPanel>
            </Border>

            <!-- Action Row -->
            <Grid Margin="0,4,0,6">
              <Grid.ColumnDefinitions>
                <ColumnDefinition Width="*"/>
                <ColumnDefinition Width="Auto"/>
              </Grid.ColumnDefinitions>
              <TextBlock x:Name="TxtPreflightHint" Text="Only prerequisite: unlocked bootloader. Connect in fastboot, Android, or TWRP, pick your Windows ISO &amp; password, and click Install."
                         Foreground="#94A3B8" FontSize="12" VerticalAlignment="Center" TextWrapping="Wrap"/>
              <StackPanel Grid.Column="1" Orientation="Horizontal">
                <Button x:Name="BtnCancelTask" Content="Stop" Style="{StaticResource DangerBtn}" Margin="0,0,10,0" IsEnabled="False" Padding="14,10"/>
                <Button x:Name="BtnStartInstall" Content="One-Click Install Windows 11" Style="{StaticResource PrimaryBtn}"/>
              </StackPanel>
            </Grid>
          </StackPanel>
        </ScrollViewer>

        <!-- VIEW 2: FIRMWARE & UEFI -->
        <ScrollViewer x:Name="ViewFirmware" Visibility="Collapsed" VerticalScrollBarVisibility="Auto" Padding="22,18">
          <StackPanel>
            <Border Style="{StaticResource Card}">
              <StackPanel>
                <TextBlock Text="Tablet Firmware Manager" FontSize="14.5" FontWeight="SemiBold" Foreground="#F1F5F9" Margin="0,0,0,4"/>
                <TextBlock Text="All proprietary firmware comes from your own Xiaomi Pad 6 partitions. Only a650_gmu.bin and a650_sqe.fw are downloaded from linux-firmware."
                           FontSize="12" Foreground="#8B98AD" TextWrapping="Wrap" Margin="0,0,0,12"/>
                <WrapPanel Margin="0,0,0,12">
                  <Button x:Name="BtnBackupOnly" Content="Backup Partitions (MD5)" Style="{StaticResource SecBtn}" Margin="0,0,8,8"/>
                  <Button x:Name="BtnPullVendor" Content="Pull /vendor/firmware (adb)" Style="{StaticResource SecBtn}" Margin="0,0,8,8"/>
                  <Button x:Name="BtnExtractFromBk" Content="Extract from modem_a/bluetooth_a" Style="{StaticResource SecBtn}" Margin="0,0,8,8"/>
                  <Button x:Name="BtnDlGpuFw" Content="Download GPU FW (linux-firmware)" Style="{StaticResource SecBtn}" Margin="0,0,8,8"/>
                  <Button x:Name="BtnCheckFw" Content="Verify Checklist" Style="{StaticResource PrimaryBtn}" Padding="14,6" FontSize="12.5" Margin="0,0,8,8"/>
                </WrapPanel>
                <ListView x:Name="LstFirmware" Background="#0F141C" Foreground="#E6EDF3" BorderBrush="#263042" Height="270">
                  <ListView.View>
                    <GridView>
                      <GridViewColumn Header="Status" Width="80" DisplayMemberBinding="{Binding Status}"/>
                      <GridViewColumn Header="Component" Width="280" DisplayMemberBinding="{Binding Name}"/>
                      <GridViewColumn Header="File" Width="190" DisplayMemberBinding="{Binding File}"/>
                      <GridViewColumn Header="Required For" Width="180" DisplayMemberBinding="{Binding RequiredFor}"/>
                    </GridView>
                  </ListView.View>
                </ListView>
              </StackPanel>
            </Border>

            <Border Style="{StaticResource Card}">
              <StackPanel>
                <TextBlock Text="Build Mu-Silicium UEFI Locally (WSL2)" FontSize="14.5" FontWeight="SemiBold" Foreground="#F1F5F9" Margin="0,0,0,4"/>
                <TextBlock Text="Clones Mu-Silicium (pinned commit fb4efb37), applies 0001-pipa-fix-boot-ram-manager.patch, generates Kona-ID ACPI (pipa_k), and builds Mu-pipa.img on this PC."
                           FontSize="12" Foreground="#8B98AD" TextWrapping="Wrap" Margin="0,0,0,10"/>
                <Grid Margin="0,0,0,10">
                  <Grid.ColumnDefinitions>
                    <ColumnDefinition Width="165"/>
                    <ColumnDefinition Width="*"/>
                    <ColumnDefinition Width="Auto"/>
                  </Grid.ColumnDefinitions>
                  <TextBlock Text="Local woa-pipa-v2 (opt):" Foreground="#9AA7BA" VerticalAlignment="Center"/>
                  <TextBox x:Name="TxtV2Dir" Grid.Column="1" Margin="0,0,8,0" ToolTip="Leave blank to auto-clone public nishant713/woa-pipa-v2 in WSL"/>
                  <Button x:Name="BtnBrowseV2" Grid.Column="2" Content="Browse..." Style="{StaticResource SecBtn}"/>
                </Grid>
                <StackPanel Orientation="Horizontal">
                  <RadioButton x:Name="RbUefiRel" Content="RELEASE build (recommended)" IsChecked="True"/>
                  <RadioButton x:Name="RbUefiDbg" Content="DEBUG build (on-screen boot log)"/>
                  <Button x:Name="BtnBuildUefi" Content="Build Mu-pipa.img in WSL2" Style="{StaticResource PrimaryBtn}" Padding="16,7" FontSize="12.5" Margin="20,0,0,0"/>
                </StackPanel>
              </StackPanel>
            </Border>
          </StackPanel>
        </ScrollViewer>

        <!-- VIEW 3: TOOLS & RECOVERY -->
        <ScrollViewer x:Name="ViewTools" Visibility="Collapsed" VerticalScrollBarVisibility="Auto" Padding="22,18">
          <StackPanel>
            <Border Style="{StaticResource Card}">
              <StackPanel>
                <TextBlock Text="Offline Windows Maintenance (UEFI / TWRP Mass Storage)" FontSize="14.5" FontWeight="SemiBold" Foreground="#F1F5F9" Margin="0,0,0,4"/>
                <TextBlock Text="Connect the tablet in Mass Storage mode (hold Vol Down at Silicium logo or run TWRP Mass Storage)." FontSize="12" Foreground="#8B98AD" Margin="0,0,0,12"/>
                <WrapPanel>
                  <Button x:Name="BtnToolBootTwrp" Content="Download &amp; Boot TWRP" Style="{StaticResource SecBtn}" Margin="0,0,8,8"/>
                  <Button x:Name="BtnToolPart" Content="Auto-Partition Storage (GPT)" Style="{StaticResource SecBtn}" Margin="0,0,8,8"/>
                  <Button x:Name="BtnToolMsc" Content="Start TWRP Mass Storage (sda)" Style="{StaticResource SecBtn}" Margin="0,0,8,8"/>
                  <Button x:Name="BtnToolUpdateDp" Content="Update driverpack + Firmware (with snapshot)" Style="{StaticResource SecBtn}" Margin="0,0,8,8"/>
                  <Button x:Name="BtnToolUndoReg" Content="Undo Last Registry Snapshot" Style="{StaticResource SecBtn}" Margin="0,0,8,8"/>
                  <Button x:Name="BtnToolWifiBdf" Content="Swap Wi-Fi BDF (bd_pipa255.elf)" Style="{StaticResource SecBtn}" Margin="0,0,8,8"/>
                  <Button x:Name="BtnToolKdOn" Content="Enable KDNET USB Debug" Style="{StaticResource SecBtn}" Margin="0,0,8,8"/>
                  <Button x:Name="BtnToolKdOff" Content="Disable KDNET USB Debug" Style="{StaticResource SecBtn}" Margin="0,0,8,8"/>
                  <Button x:Name="BtnToolLogs" Content="Collect Tablet Logs &amp; Minidump" Style="{StaticResource SecBtn}" Margin="0,0,8,8"/>
                </WrapPanel>
              </StackPanel>
            </Border>

            <Border Style="{StaticResource Card}">
              <StackPanel>
                <TextBlock Text="Fastboot &amp; UEFI Recovery" FontSize="14.5" FontWeight="SemiBold" Foreground="#F1F5F9" Margin="0,0,0,4"/>
                <TextBlock Text="Power + Volume Down always reaches fastboot (fastboot itself is never modified by this tool)." FontSize="12" Foreground="#8B98AD" Margin="0,0,0,12"/>
                <WrapPanel>
                  <Button x:Name="BtnToolSafeBoot" Content="Safe Boot UEFI (fastboot boot)" Style="{StaticResource PrimaryBtn}" Padding="14,7" FontSize="12.5" Margin="0,0,10,8"/>
                  <Button x:Name="BtnToolFlashA" Content="Flash UEFI to boot_a..." Style="{StaticResource DangerBtn}" Margin="0,0,10,8"/>
                  <Button x:Name="BtnToolRestoreA" Content="Emergency Restore boot_a.img..." Style="{StaticResource DangerBtn}" Margin="0,0,10,8"/>
                </WrapPanel>
              </StackPanel>
            </Border>

            <Border Style="{StaticResource Card}">
              <StackPanel>
                <TextBlock Text="Known Driver Caveats (from driverpack/README.md)" FontSize="13.5" FontWeight="SemiBold" Foreground="#F1F5F9" Margin="0,0,0,6"/>
                <TextBlock Text="• Driverpack binaries are taken from a working Win11 22621 tablet and are experimental on clean installs.&#x0a;• First boot automatically requires C:\pipa\firstboot.ps1 as Administrator (imports pipa-test.cer, creates ROOT\PIPASNS, installs dby-sensors &amp; pipavcam).&#x0a;• pipapwr + Wi-Fi BDF (bd_pipa255.elf) are required for WPA/internet.&#x0a;• Right speaker pair may crackle above ~68% volume; rear camera &amp; fast charging are unfinished."
                           FontSize="12" Foreground="#9AA7BA" LineHeight="19" TextWrapping="Wrap"/>
              </StackPanel>
            </Border>
          </StackPanel>
        </ScrollViewer>

        <!-- VIEW 4: LIVE LOG -->
        <Grid x:Name="ViewLog" Visibility="Collapsed" Margin="20,16">
          <Grid.RowDefinitions>
            <RowDefinition Height="Auto"/>
            <RowDefinition Height="*"/>
          </Grid.RowDefinitions>
          <DockPanel Grid.Row="0" Margin="0,0,0,10">
            <TextBlock Text="Live Installer Output" FontSize="14.5" FontWeight="SemiBold" Foreground="#F1F5F9" VerticalAlignment="Center"/>
            <StackPanel Orientation="Horizontal" DockPanel.Dock="Right" HorizontalAlignment="Right">
              <Button x:Name="BtnCopyLog" Content="Copy Log" Style="{StaticResource SecBtn}" Margin="0,0,8,0"/>
              <Button x:Name="BtnOpenLogs" Content="Open Logs Folder" Style="{StaticResource SecBtn}" Margin="0,0,8,0"/>
              <Button x:Name="BtnClearLog" Content="Clear" Style="{StaticResource SecBtn}"/>
            </StackPanel>
          </DockPanel>
          <TextBox x:Name="TxtLog" Grid.Row="1" Background="#0A0E14" Foreground="#CBD5E1" BorderBrush="#242E40"
                   FontFamily="Consolas" FontSize="12" IsReadOnly="True" TextWrapping="Wrap"
                   VerticalScrollBarVisibility="Auto" HorizontalScrollBarVisibility="Auto"
                   VerticalContentAlignment="Top" Padding="10"/>
        </Grid>
      </Grid>
    </Grid>

    <!-- Bottom Progress & Status Bar -->
    <Border Grid.Row="2" Background="#11161F" BorderBrush="#242E40" BorderThickness="0,1,0,0" Padding="18,0">
      <Grid VerticalAlignment="Center">
        <Grid.ColumnDefinitions>
          <ColumnDefinition Width="*"/>
          <ColumnDefinition Width="260"/>
          <ColumnDefinition Width="75"/>
        </Grid.ColumnDefinitions>
        <TextBlock x:Name="TxtStatus" Text="Ready" Foreground="#CBD5E1" FontSize="12.5" VerticalAlignment="Center" TextTrimming="CharacterEllipsis"/>
        <ProgressBar x:Name="ProgBar" Grid.Column="1" Height="10" Minimum="0" Maximum="100" Value="0"
                     Background="#1E293B" Foreground="#3B82F6" BorderThickness="0" Margin="14,0"/>
        <TextBlock x:Name="TxtElapsed" Grid.Column="2" Text="" Foreground="#8B98AD" FontSize="12" HorizontalAlignment="Right" VerticalAlignment="Center"/>
      </Grid>
    </Border>
  </Grid>
</Window>
'@

$reader = New-Object System.Xml.XmlNodeReader $Xaml
$Window = [Windows.Markup.XamlReader]::Load($reader)

# Bind controls
$ctrlNames = @(
    'PillAdb','TxtPillAdb','PillFb','TxtPillFb','PillDisk','TxtPillDisk','BtnRefresh',
    'NavInstall','NavFirmware','NavTools','NavLog',
    'ViewInstall','ViewFirmware','ViewTools','ViewLog',
    'BtnGetPt','TxtWinSource','BtnBrowseWin','CmbEdition','BtnScanWim',
    'TxtDriverPack','BtnFetchDp','BtnBrowseDp','TxtKonaBsp','BtnFetchKona','BtnBrowseKona','TxtExtraDrv','BtnBrowseExtra',
    'TxtFwDir','BtnBrowseFw','TxtUefiImg','BtnFetchUefi','BtnBrowseUefi','TxtRecImg','BtnFetchRec','BtnBrowseRec',
    'TxtUser','PwdBox','TxtPcName','TxtTimeZone','ChkAutoLogon','ChkAutoFirstBoot','ChkEnableKdnet',
    'TxtWorkDir','BtnBrowseWork','ChkDoBackup','ChkDoExtractFw','ChkDownloadGpuFw','ChkFullKona','ChkCustomLayout',
    'RbPartAuto','RbPartWinOnly','RbPartDual','TxtDualWinGiB','RbPartSkip',
    'RbSafeBoot','RbFlashBootA','RbNoBoot','TxtPreflightHint','BtnCancelTask','BtnStartInstall',
    'BtnBackupOnly','BtnPullVendor','BtnExtractFromBk','BtnDlGpuFw','BtnCheckFw','LstFirmware',
    'TxtV2Dir','BtnBrowseV2','RbUefiRel','RbUefiDbg','BtnBuildUefi',
    'BtnToolBootTwrp','BtnToolPart','BtnToolMsc','BtnToolUpdateDp','BtnToolUndoReg','BtnToolWifiBdf','BtnToolKdOn','BtnToolKdOff','BtnToolLogs',
    'BtnToolSafeBoot','BtnToolFlashA','BtnToolRestoreA',
    'BtnCopyLog','BtnOpenLogs','BtnClearLog','TxtLog',
    'TxtStatus','ProgBar','TxtElapsed'
)
$C = @{}
foreach ($n in $ctrlNames) { $C[$n] = $Window.FindName($n) }

# Populate defaults
$C.TxtWorkDir.Text = $DefaultWorkDir
$C.TxtDriverPack.Text = $DefaultDriverPack
$C.TxtFwDir.Text = $DefaultFwDir

# Navigation helper
function Show-View([string]$Target) {
    foreach ($v in @('ViewInstall','ViewFirmware','ViewTools','ViewLog')) {
        $C[$v].Visibility = if ($v -eq $Target) { 'Visible' } else { 'Collapsed' }
    }
    $map = @{ ViewInstall = 'NavInstall'; ViewFirmware = 'NavFirmware'; ViewTools = 'NavTools'; ViewLog = 'NavLog' }
    foreach ($k in $map.Keys) {
        $btn = $C[$map[$k]]
        if ($k -eq $Target) {
            $btn.Background = [Windows.Media.BrushConverter]::new().ConvertFrom('#1E293B')
            $btn.Foreground = [Windows.Media.BrushConverter]::new().ConvertFrom('#F8FAFC')
        } else {
            $btn.Background = [Windows.Media.Brushes]::Transparent
            $btn.Foreground = [Windows.Media.BrushConverter]::new().ConvertFrom('#9AA7BA')
        }
    }
}
Show-View 'ViewInstall'
$C.NavInstall.Add_Click({ Show-View 'ViewInstall' })
$C.NavFirmware.Add_Click({ Show-View 'ViewFirmware'; Update-FirmwareChecklist })
$C.NavTools.Add_Click({ Show-View 'ViewTools' })
$C.NavLog.Add_Click({ Show-View 'ViewLog' })

# Dialog helpers
function Browse-File([string]$Filter, [string]$Title) {
    $dlg = New-Object System.Windows.Forms.OpenFileDialog
    $dlg.Filter = $Filter; $dlg.Title = $Title
    if ($dlg.ShowDialog() -eq [System.Windows.Forms.DialogResult]::OK) { return $dlg.FileName }
    return $null
}
function Browse-Folder([string]$Description) {
    $dlg = New-Object System.Windows.Forms.FolderBrowserDialog
    $dlg.Description = $Description; $dlg.ShowNewFolderButton = $true
    if ($dlg.ShowDialog() -eq [System.Windows.Forms.DialogResult]::OK) { return $dlg.SelectedPath }
    return $null
}

function Show-TypedConfirmDialog([string]$Title, [string]$Body, [string]$RequiredWord) {
    $safeTitle = [Security.SecurityElement]::Escape($Title)
    $safeWord = [Security.SecurityElement]::Escape($RequiredWord)
    [xml]$dx = @"
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation"
        xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
        Title="$safeTitle" Width="500" SizeToContent="Height" WindowStartupLocation="CenterOwner"
        ResizeMode="NoResize" Background="#11161F" Foreground="#E6EDF3" FontFamily="Segoe UI">
  <StackPanel Margin="20">
    <TextBlock Text="$safeTitle" FontSize="15.5" FontWeight="SemiBold" Foreground="#F59E0B" Margin="0,0,0,10"/>
    <TextBlock x:Name="TxtBody" TextWrapping="Wrap" FontSize="12.5" Foreground="#CBD5E1" LineHeight="18" Margin="0,0,0,12"/>
    <TextBlock Text="Type $safeWord below to confirm:" FontSize="12" Foreground="#94A3B8" Margin="0,0,0,5"/>
    <TextBox x:Name="TxtConfirm" Background="#0A0E14" Foreground="#F8FAFC" BorderBrush="#334155" Padding="8,6" FontSize="13"/>
    <StackPanel Orientation="Horizontal" HorizontalAlignment="Right" Margin="0,14,0,0">
      <Button x:Name="BtnCancel" Content="Cancel" Width="90" Padding="8,6" Margin="0,0,8,0" Background="#1F2937" Foreground="#E6EDF3" BorderBrush="#334155"/>
      <Button x:Name="BtnOk" Content="Confirm" Width="100" Padding="8,6" Background="#B91C1C" Foreground="White" BorderBrush="#DC2626" FontWeight="SemiBold"/>
    </StackPanel>
  </StackPanel>
</Window>
"@
    $dw = [Windows.Markup.XamlReader]::Load((New-Object System.Xml.XmlNodeReader $dx))
    $dw.Owner = $Window
    $dw.FindName('TxtBody').Text = $Body
    $tb = $dw.FindName('TxtConfirm')
    $okBtn = $dw.FindName('BtnOk')
    $cancelBtn = $dw.FindName('BtnCancel')
    $okBtn.Add_Click({
        if ($tb.Text -ceq $RequiredWord) { $dw.DialogResult = $true; $dw.Close() }
        else { [System.Windows.MessageBox]::Show("Please type exactly: $RequiredWord", 'Confirmation Required', 'OK', 'Warning') | Out-Null }
    })
    $cancelBtn.Add_Click({ $dw.DialogResult = $false; $dw.Close() })
    return ($dw.ShowDialog() -eq $true)
}

function Append-GuiLog([string]$Line) {
    $C.TxtLog.AppendText($Line + "`r`n")
    $C.TxtLog.ScrollToEnd()
}

function Set-BusyState([bool]$Busy) {
    $C.BtnStartInstall.IsEnabled = -not $Busy
    $C.BtnCancelTask.IsEnabled = $Busy
    foreach ($b in @('BtnGetPt','BtnFetchDp','BtnFetchKona','BtnFetchUefi','BtnFetchRec','BtnBackupOnly','BtnPullVendor','BtnExtractFromBk','BtnDlGpuFw','BtnBuildUefi',
                     'BtnToolMsc','BtnToolUpdateDp','BtnToolUndoReg','BtnToolWifiBdf','BtnToolKdOn','BtnToolKdOff',
                     'BtnToolLogs','BtnToolSafeBoot','BtnToolFlashA','BtnToolRestoreA')) {
        $C[$b].IsEnabled = -not $Busy
    }
}

function Start-PipaTask {
    param(
        [Parameter(Mandatory)][string]$Name,
        [Parameter(Mandatory)][scriptblock]$Action,
        [hashtable]$ArgsMap = @{}
    )
    if ($script:ProgressState.Running) {
        [System.Windows.MessageBox]::Show('Another task is currently running.', 'Busy', 'OK', 'Information') | Out-Null
        return
    }
    $workDir = $C.TxtWorkDir.Text.Trim()
    if (-not $workDir) { $workDir = $DefaultWorkDir }
    $logFile = Join-Path (Join-Path $workDir 'logs') ("pipa_" + (Get-Date -Format 'yyyyMMdd_HHmmss') + ".log")

    $script:ProgressState.Running = $true
    $script:ProgressState.Done = $false
    $script:ProgressState.Percent = 0
    $script:ProgressState.Status = "Starting: $Name..."
    $script:ProgressState.StartTime = Get-Date
    $script:ProgressState.LastError = $null
    Set-BusyState $true
    Show-View 'ViewLog'
    Append-GuiLog "===== $Name ====="

    $rs = [runspacefactory]::CreateRunspace()
    $rs.ApartmentState = 'STA'
    $rs.ThreadOptions = 'ReuseThread'
    $rs.Open()
    $rs.SessionStateProxy.SetVariable('LogQueue', $script:LogQueue)
    $rs.SessionStateProxy.SetVariable('ProgressState', $script:ProgressState)
    $rs.SessionStateProxy.SetVariable('CoreDir', $CoreDir)
    $rs.SessionStateProxy.SetVariable('LogFile', $logFile)
    $rs.SessionStateProxy.SetVariable('ArgsMap', $ArgsMap)
    $rs.SessionStateProxy.SetVariable('ActionText', $Action.ToString())

    $ps = [powershell]::Create()
    $ps.Runspace = $rs
    [void]$ps.AddScript({
        $ErrorActionPreference = 'Stop'
        try {
            . (Join-Path $CoreDir 'PipaCommon.ps1')
            . (Join-Path $CoreDir 'PipaBackup.ps1')
            . (Join-Path $CoreDir 'PipaFirmware.ps1')
            . (Join-Path $CoreDir 'PipaUefi.ps1')
            . (Join-Path $CoreDir 'PipaPartition.ps1')
            . (Join-Path $CoreDir 'PipaSmmu.ps1')
            . (Join-Path $CoreDir 'PipaDeploy.ps1')

            $script:PipaLogFile = $LogFile
            $script:PipaLogCallback = {
                param($line, $lvl)
                $LogQueue.Enqueue(@{ Line = $line; Level = $lvl })
            }
            $script:PipaProgressCallback = {
                param($pct, $status)
                if ($pct -ge 0) { $ProgressState.Percent = [double]$pct }
                if ($status) { $ProgressState.Status = [string]$status }
            }

            $sb = [scriptblock]::Create($ActionText)
            & $sb $ArgsMap
        } catch {
            $ProgressState.LastError = $_.Exception.Message
            $LogQueue.Enqueue(@{ Line = "[$(Get-Date -Format 'HH:mm:ss')] [ERROR] $($_.Exception.Message)"; Level = 'ERROR' })
        } finally {
            $ProgressState.Done = $true
        }
    })
    $script:ActiveRunspace = $rs
    $script:ActivePS = $ps
    $script:ActiveAsync = $ps.BeginInvoke()
}

# UI Pump Timer (150 ms)
$timer = New-Object System.Windows.Threading.DispatcherTimer
$timer.Interval = [TimeSpan]::FromMilliseconds(150)
$timer.Add_Tick({
    $item = $null
    while ($script:LogQueue.TryDequeue([ref]$item)) {
        Append-GuiLog $item.Line
    }
    if ($script:ProgressState.Running) {
        $C.ProgBar.Value = [math]::Max(0, [math]::Min(100, $script:ProgressState.Percent))
        $C.TxtStatus.Text = $script:ProgressState.Status
        if ($script:ProgressState.StartTime) {
            $el = (Get-Date) - $script:ProgressState.StartTime
            $C.TxtElapsed.Text = $el.ToString('mm\:ss')
        }
        if ($script:ProgressState.Done) {
            try { $script:ActivePS.EndInvoke($script:ActiveAsync) } catch {}
            try { $script:ActivePS.Dispose(); $script:ActiveRunspace.Close(); $script:ActiveRunspace.Dispose() } catch {}
            $script:ProgressState.Running = $false
            Set-BusyState $false
            if ($script:ProgressState.LastError) {
                $C.TxtStatus.Text = "Failed: $($script:ProgressState.LastError)"
                [System.Windows.MessageBox]::Show($script:ProgressState.LastError, 'Task Failed', 'OK', 'Error') | Out-Null
            } else {
                $C.ProgBar.Value = 100
                $C.TxtStatus.Text = 'Completed successfully.'
            }
            Update-DevicePills
            Update-FirmwareChecklist
        }
    }
})
$timer.Start()

function Update-DevicePills {
    try {
        $st = Get-PipaDeviceStatus -PlatformToolsDir $DefaultPlatformTools
        if ($st.Adb) {
            $C.TxtPillAdb.Text = "ADB: $($st.Adb.Mode) ($($st.Adb.Product))"
            $C.PillAdb.Background = [Windows.Media.BrushConverter]::new().ConvertFrom('#0F2E1E')
            $C.PillAdb.BorderBrush = [Windows.Media.BrushConverter]::new().ConvertFrom('#16A34A')
            $C.TxtPillAdb.Foreground = [Windows.Media.BrushConverter]::new().ConvertFrom('#86EFAC')
        } else {
            $C.TxtPillAdb.Text = if ($st.AdbPath) { 'ADB: Waiting' } else { 'ADB: Missing' }
            $C.PillAdb.Background = [Windows.Media.BrushConverter]::new().ConvertFrom('#1E293B')
            $C.PillAdb.BorderBrush = [Windows.Media.BrushConverter]::new().ConvertFrom( $(if ($st.AdbPath) { '#334155' } else { '#D97706' }) )
            $C.TxtPillAdb.Foreground = [Windows.Media.BrushConverter]::new().ConvertFrom('#94A3B8')
        }

        if ($st.Fastboot) {
            $tag = if ($st.Fastboot.IsPipa) { 'pipa' } else { $st.Fastboot.Product }
            $C.TxtPillFb.Text = "Fastboot: $tag (slot $($st.Fastboot.CurrentSlot))"
            $C.PillFb.Background = [Windows.Media.BrushConverter]::new().ConvertFrom('#0F2E1E')
            $C.PillFb.BorderBrush = [Windows.Media.BrushConverter]::new().ConvertFrom('#16A34A')
            $C.TxtPillFb.Foreground = [Windows.Media.BrushConverter]::new().ConvertFrom('#86EFAC')
        } else {
            $C.TxtPillFb.Text = 'Fastboot: -'
            $C.PillFb.Background = [Windows.Media.BrushConverter]::new().ConvertFrom('#1E293B')
            $C.PillFb.BorderBrush = [Windows.Media.BrushConverter]::new().ConvertFrom('#334155')
            $C.TxtPillFb.Foreground = [Windows.Media.BrushConverter]::new().ConvertFrom('#94A3B8')
        }

        if ($st.Disk) {
            $C.TxtPillDisk.Text = "UFS: Disk $($st.Disk.DiskNumber) ($($st.Disk.SizeGiB) GiB $($st.Disk.PartitionStyle))"
            $ok = ($st.Disk.PartitionStyle -eq 'GPT' -and $st.Disk.EspPartNumber -and $st.Disk.WinPartNumber)
            $C.PillDisk.Background = [Windows.Media.BrushConverter]::new().ConvertFrom($(if ($ok) { '#0F2E1E' } else { '#33240D' }))
            $C.PillDisk.BorderBrush = [Windows.Media.BrushConverter]::new().ConvertFrom($(if ($ok) { '#16A34A' } else { '#F59E0B' }))
            $C.TxtPillDisk.Foreground = [Windows.Media.BrushConverter]::new().ConvertFrom($(if ($ok) { '#86EFAC' } else { '#FDE68A' }))
        } else {
            $C.TxtPillDisk.Text = 'UFS Disk: -'
            $C.PillDisk.Background = [Windows.Media.BrushConverter]::new().ConvertFrom('#1E293B')
            $C.PillDisk.BorderBrush = [Windows.Media.BrushConverter]::new().ConvertFrom('#334155')
            $C.TxtPillDisk.Foreground = [Windows.Media.BrushConverter]::new().ConvertFrom('#94A3B8')
        }
    } catch {
        $C.TxtPillAdb.Text = 'Status: Error'
    }
}

function Update-FirmwareChecklist {
    $fwDir = $C.TxtFwDir.Text.Trim()
    if (-not $fwDir) { $C.LstFirmware.ItemsSource = $null; return }
    $rows = @(Test-PipaFirmwareSet -FirmwareDir $fwDir | ForEach-Object {
        [pscustomobject]@{
            Status      = if ($_.Present) { '✓ OK' } else { '✗ Missing' }
            Name        = $_.Name
            File        = $_.File
            RequiredFor = $_.RequiredFor
        }
    })
    $C.LstFirmware.ItemsSource = $rows
}

function Scan-WimEditions {
    $src = $C.TxtWinSource.Text.Trim()
    if (-not $src -or -not (Test-Path $src)) {
        [System.Windows.MessageBox]::Show('Please select a valid Windows 11 ARM64 .iso, .wim, or .esd file first.', 'Missing Image', 'OK', 'Warning') | Out-Null
        return
    }
    try {
        $C.TxtStatus.Text = 'Scanning Windows image editions...'
        $res = Resolve-WindowsImageSource -SourcePath $src
        try {
            $editions = @(Get-WimEditions -ImagePath $res.WimPath)
            $script:WimEditions = $editions
            $C.CmbEdition.Items.Clear()
            $selIdx = 0
            for ($i = 0; $i -lt $editions.Count; $i++) {
                $e = $editions[$i]
                [void]$C.CmbEdition.Items.Add("$($e.Index) - $($e.Name)")
                if ($e.Name -match 'Windows 11 Pro$') { $selIdx = $i }
            }
            if ($C.CmbEdition.Items.Count -gt 0) { $C.CmbEdition.SelectedIndex = $selIdx }
            $C.TxtStatus.Text = "Found $($editions.Count) edition(s)."
        } finally {
            if ($res.Mounted) { Dismount-DiskImage -ImagePath $res.IsoPath -ErrorAction SilentlyContinue | Out-Null }
        }
    } catch {
        [System.Windows.MessageBox]::Show($_.Exception.Message, 'Scan Failed', 'OK', 'Error') | Out-Null
    }
}

# Wire Browse & Utility Events
$C.BtnRefresh.Add_Click({ Update-DevicePills })
$C.BtnBrowseWin.Add_Click({
    $p = Browse-File 'Windows Images (*.iso;*.wim;*.esd)|*.iso;*.wim;*.esd|All files (*.*)|*.*' 'Select Windows 11 ARM64 Image'
    if ($p) { $C.TxtWinSource.Text = $p; Scan-WimEditions }
})
$C.BtnScanWim.Add_Click({ Scan-WimEditions })
$C.BtnBrowseDp.Add_Click({ $p = Browse-Folder 'Select woa-pipa-pvt driverpack folder'; if ($p) { $C.TxtDriverPack.Text = $p } })
$C.BtnBrowseKona.Add_Click({ $p = Browse-Folder 'Select WOA-Project Kona BSP Drivers folder'; if ($p) { $C.TxtKonaBsp.Text = $p } })
$C.BtnBrowseExtra.Add_Click({ $p = Browse-Folder 'Select optional extra drivers folder (e.g. qcpep8250)'; if ($p) { $C.TxtExtraDrv.Text = $p } })
$C.BtnBrowseFw.Add_Click({ $p = Browse-Folder 'Select pipa firmware folder'; if ($p) { $C.TxtFwDir.Text = $p; Update-FirmwareChecklist } })
$C.BtnBrowseUefi.Add_Click({ $p = Browse-File 'UEFI Boot Image (*.img)|*.img|All files (*.*)|*.*' 'Select Mu-pipa.img'; if ($p) { $C.TxtUefiImg.Text = $p } })
$C.BtnFetchUefi.Add_Click({
    $out = Join-Path $C.TxtWorkDir.Text.Trim() 'uefi'
    $C.TxtUefiImg.Text = Join-Path $out 'Mu-pipa.img'
    Start-PipaTask -Name 'Download Mu-pipa.img UEFI' -ArgsMap @{ Out = $out } -Action {
        param($m)
        $null = Get-PipaUefiImage -OutDir $m.Out
    }
})
$C.BtnBrowseRec.Add_Click({ $p = Browse-File 'Recovery Image (*.img)|*.img|All files (*.*)|*.*' 'Select TWRP / boot_partitions.img'; if ($p) { $C.TxtRecImg.Text = $p } })
$C.BtnFetchRec.Add_Click({
    $out = Join-Path $C.TxtWorkDir.Text.Trim() 'recovery'
    $C.TxtRecImg.Text = Join-Path $out 'twrp-pipa.img'
    Start-PipaTask -Name 'Download pipa TWRP recovery' -ArgsMap @{ Out = $out } -Action {
        param($m)
        $null = Get-PipaRecoveryImage -OutDir $m.Out
    }
})
$C.BtnBrowseWork.Add_Click({ $p = Browse-Folder 'Select workspace / backup directory'; if ($p) { $C.TxtWorkDir.Text = $p } })
$C.BtnBrowseV2.Add_Click({ $p = Browse-Folder 'Select local woa-pipa-v2 folder (optional)'; if ($p) { $C.TxtV2Dir.Text = $p } })

$C.BtnCopyLog.Add_Click({ [System.Windows.Clipboard]::SetText($C.TxtLog.Text) })
$C.BtnClearLog.Add_Click({ $C.TxtLog.Clear() })
$C.BtnOpenLogs.Add_Click({
    $d = Join-Path $C.TxtWorkDir.Text.Trim() 'logs'
    New-Item -ItemType Directory -Force $d | Out-Null
    Start-Process explorer.exe $d
})

$C.BtnCancelTask.Add_Click({
    if ($script:ActivePS) {
        try { $script:ActivePS.Stop() } catch {}
        Append-GuiLog '[WARN] Stop requested by user.'
    }
})

# Install platform-tools
$C.BtnGetPt.Add_Click({
    Start-PipaTask -Name 'Install Android platform-tools' -Action {
        param($m)
        $null = Install-PlatformTools -DestDir 'C:\platform-tools'
    }
})

# Fetch latest pipa-driverpack release from GitHub Releases
$C.BtnFetchDp.Add_Click({
    $dest = Join-Path $InstallerRoot 'driverpack'
    $C.TxtDriverPack.Text = $dest
    Start-PipaTask -Name 'Fetch pipa-driverpack from GitHub Releases' -ArgsMap @{ Dest = $dest } -Action {
        param($m)
        $null = Install-PipaDriverPackFromRelease -DestDir $m.Dest
    }
})

# Download WOA-Project Kona BSP archive from GitHub
$C.BtnFetchKona.Add_Click({
    $parent = $C.TxtWorkDir.Text.Trim()
    if (-not $parent) { $parent = $DefaultWorkDir }
    $C.TxtKonaBsp.Text = Join-Path (Join-Path $parent 'windows_silicon_qcom_kona') 'Drivers'
    Start-PipaTask -Name 'Download WOA-Project Kona BSP' -ArgsMap @{ Parent = $parent } -Action {
        param($m)
        $null = Install-KonaBspFromGitHub -DestParentDir $m.Parent
    }
})

# Primary One-Click Install
$C.BtnStartInstall.Add_Click({
    $winSrc = $C.TxtWinSource.Text.Trim()
    $pw = $C.PwdBox.Password
    if (-not $winSrc -or -not (Test-Path $winSrc)) {
        [System.Windows.MessageBox]::Show('Select a valid Windows 11 ARM64 .iso, .wim, or .esd image first.', 'Missing Windows Image', 'OK', 'Warning') | Out-Null
        return
    }
    if ([string]::IsNullOrEmpty($pw)) {
        [System.Windows.MessageBox]::Show('Enter a local Windows account password (replaces the sample CHANGE_ME placeholder).', 'Password Required', 'OK', 'Warning') | Out-Null
        return
    }
    $selText = [string]$C.CmbEdition.SelectedItem
    $wimIdx = if ($selText -match '^(\d+)\s') { [int]$Matches[1] } else { 1 }

    $diskDesc = 'the connected Xiaomi Pad 6 (pipa) tablet UFS LUN0 (GPT)'
    $disks = @(Get-PipaGptDiskInfo)
    if ($disks.Count -gt 0) {
        $d = $disks[0]
        $diskDesc = "Disk #$($d.DiskNumber): $($d.FriendlyName) ($($d.SizeGiB) GiB, $($d.PartitionStyle))`n  • Partition $($d.EspPartNumber) (ESP) -> FAT32`n  • Partition $($d.WinPartNumber) (Windows) -> NTFS"
    }
    $partMode = if ($C.RbPartWinOnly.IsChecked -eq $true) { 'WindowsOnly' }
                elseif ($C.RbPartDual.IsChecked -eq $true) { 'DualBoot' }
                elseif ($C.RbPartSkip.IsChecked -eq $true) { 'Skip' }
                else { 'Auto' }
    $dualWinGiB = 120
    [void][int]::TryParse($C.TxtDualWinGiB.Text.Trim(), [ref]$dualWinGiB)
    if ($dualWinGiB -lt 32) { $dualWinGiB = 32 }

    $partNote = switch ($partMode) {
        'WindowsOnly' { "PARTITIONING: Replace Android userdata with esp (1 GiB) + win (full space)." }
        'DualBoot'    { "PARTITIONING: Shrink Android userdata (will format data!) + create esp (1 GiB) + win ($dualWinGiB GiB)." }
        'Skip'        { "PARTITIONING: Skipped (uses existing esp/win partitions)." }
        default       { "PARTITIONING: Auto (keeps existing esp/win if found; otherwise replaces userdata with esp 1 GiB + win)." }
    }
    $confirmMsg = "$partNote`n`nThen FORMAT esp (FAT32) & win (NTFS) on:`n$diskDesc`n`nBackups (MD5-verified + GPT table) run automatically first. Android userdata / existing Windows data will be erased."
    if (-not (Show-TypedConfirmDialog -Title 'Confirm Partition & Format' -Body $confirmMsg -RequiredWord 'YES')) { return }

    if ($C.RbFlashBootA.IsChecked -eq $true) {
        $uTxt = $C.TxtUefiImg.Text.Trim()
        $uDesc = if ($uTxt -and (Test-Path $uTxt)) { $uTxt } else { 'latest verified Mu-pipa.img (auto-downloaded from GitHub Releases)' }
        $flashMsg = "After Windows finishes installing, this will FLASH $uDesc to boot_a (slot a only).`nboot_b, vbmeta, and fastboot remain untouched."
        if (-not (Show-TypedConfirmDialog -Title 'Confirm boot_a Flash' -Body $flashMsg -RequiredWord 'FLASH')) { return }
    }

    $cfg = @{
        WorkDir          = $C.TxtWorkDir.Text.Trim()
        PlatformToolsDir = $DefaultPlatformTools
        WinSourcePath    = $winSrc
        WimIndex         = $wimIdx
        DriverPackDir    = $C.TxtDriverPack.Text.Trim()
        KonaBspDir       = $C.TxtKonaBsp.Text.Trim()
        ExtraDriversDir  = $C.TxtExtraDrv.Text.Trim()
        FirmwareDir      = $C.TxtFwDir.Text.Trim()
        UefiImagePath    = $C.TxtUefiImg.Text.Trim()
        RecoveryImagePath = $C.TxtRecImg.Text.Trim()
        PartitionMode    = $partMode
        DualBootWinGiB   = $dualWinGiB
        Username         = $C.TxtUser.Text.Trim()
        Password         = $pw
        ComputerName     = $C.TxtPcName.Text.Trim()
        TimeZone         = $C.TxtTimeZone.Text.Trim()
        AutoLogon        = ($C.ChkAutoLogon.IsChecked -eq $true)
        AutoFirstBoot    = ($C.ChkAutoFirstBoot.IsChecked -eq $true)
        EnableKdnet      = ($C.ChkEnableKdnet.IsChecked -eq $true)
        DoBackup         = ($C.ChkDoBackup.IsChecked -eq $true)
        DoExtractFw      = ($C.ChkDoExtractFw.IsChecked -eq $true)
        DownloadGpuFw    = ($C.ChkDownloadGpuFw.IsChecked -eq $true)
        UseFullKonaBatch = ($C.ChkFullKona.IsChecked -eq $true)
        AllowCustomLayout= ($C.ChkCustomLayout.IsChecked -eq $true)
        SafeFastbootBoot = ($C.RbSafeBoot.IsChecked -eq $true)
        FlashBootA       = ($C.RbFlashBootA.IsChecked -eq $true)
    }

    Start-PipaTask -Name 'One-Click Windows 11 ARM64 Install (pipa)' -ArgsMap $cfg -Action {
        param($m)
        Invoke-PipaFullInstall -Config $m
    }
})

# Firmware & UEFI tab buttons
$C.BtnCheckFw.Add_Click({ Update-FirmwareChecklist })
$C.BtnBackupOnly.Add_Click({
    $bk = Join-Path $C.TxtWorkDir.Text.Trim() 'backup'
    Start-PipaTask -Name 'Read-Only Partition Backup (MD5)' -ArgsMap @{ Bk = $bk; Pt = $DefaultPlatformTools } -Action {
        param($m)
        $adb = Find-PlatformTool -ToolName 'adb.exe' -CustomDir $m.Pt
        if (-not $adb) { throw 'adb.exe not found. Click Install platform-tools first.' }
        $null = Invoke-PipaPartitionBackup -AdbPath $adb -BackupDir $m.Bk
    }
})
$C.BtnPullVendor.Add_Click({
    Start-PipaTask -Name 'Pull /vendor/firmware & persist sensors via adb' -ArgsMap @{ Fw = $C.TxtFwDir.Text.Trim(); Pt = $DefaultPlatformTools } -Action {
        param($m)
        $adb = Find-PlatformTool -ToolName 'adb.exe' -CustomDir $m.Pt
        if (-not $adb) { throw 'adb.exe not found.' }
        $null = Export-VendorFirmwareViaAdb -AdbPath $adb -OutDir $m.Fw
    }
})
$C.BtnExtractFromBk.Add_Click({
    $bk = Join-Path $C.TxtWorkDir.Text.Trim() 'backup'
    Start-PipaTask -Name 'Extract firmware from modem_a / bluetooth_a' -ArgsMap @{ Fw = $C.TxtFwDir.Text.Trim(); Bk = $bk } -Action {
        param($m)
        $null = Export-FirmwareFromPartitionImages -OutDir $m.Fw -BackupDir $m.Bk -FromLocalDisk
    }
})
$C.BtnDlGpuFw.Add_Click({
    Start-PipaTask -Name 'Download redistributable GPU firmware' -ArgsMap @{ Fw = $C.TxtFwDir.Text.Trim() } -Action {
        param($m)
        $null = Get-RedistributableGpuFirmware -OutDir $m.Fw
    }
})
$C.BtnBuildUefi.Add_Click({
    $out = Join-Path $C.TxtWorkDir.Text.Trim() 'uefi'
    $type = if ($C.RbUefiDbg.IsChecked -eq $true) { 'DEBUG' } else { 'RELEASE' }
    Start-PipaTask -Name "Build Mu-Silicium UEFI ($type) in WSL2" -ArgsMap @{ Out = $out; V2 = $C.TxtV2Dir.Text.Trim(); Type = $type } -Action {
        param($m)
        $null = Build-PipaUefiInWsl -OutputDir $m.Out -WoaPipaV2Dir $m.V2 -BuildType $m.Type
    }
    $cand = Join-Path $out 'Mu-pipa.img'
    if (-not $C.TxtUefiImg.Text.Trim()) { $C.TxtUefiImg.Text = $cand }
})

# Tools & Recovery tab buttons
$C.BtnToolBootTwrp.Add_Click({
    $recDir = Join-Path $C.TxtWorkDir.Text.Trim() 'recovery'
    $customRec = $C.TxtRecImg.Text.Trim()
    Start-PipaTask -Name 'Download & Boot TWRP Recovery' -ArgsMap @{ RecDir = $recDir; Custom = $customRec; Pt = $DefaultPlatformTools } -Action {
        param($m)
        $adb = Find-PlatformTool -ToolName 'adb.exe' -CustomDir $m.Pt
        $fb  = Find-PlatformTool -ToolName 'fastboot.exe' -CustomDir $m.Pt
        if (-not $adb -or -not $fb) { $pt = Install-PlatformTools -DestDir 'C:\platform-tools'; $adb = Find-PlatformTool -ToolName 'adb.exe' -CustomDir $pt; $fb = Find-PlatformTool -ToolName 'fastboot.exe' -CustomDir $pt }
        Enter-PipaTwrpRecovery -AdbPath $adb -FastbootPath $fb -RecoveryOutDir $m.RecDir -CustomRecoveryPath $m.Custom
    }
})
$C.BtnToolPart.Add_Click({
    $partMode = if ($C.RbPartWinOnly.IsChecked -eq $true) { 'WindowsOnly' }
                elseif ($C.RbPartDual.IsChecked -eq $true) { 'DualBoot' }
                else { 'Auto' }
    $dualWinGiB = 120
    [void][int]::TryParse($C.TxtDualWinGiB.Text.Trim(), [ref]$dualWinGiB)
    if ($dualWinGiB -lt 32) { $dualWinGiB = 32 }
    if (-not (Show-TypedConfirmDialog -Title 'Confirm Auto-Partition' -Body "This will run auto-partitioning ($partMode) on /dev/block/sda.`nA GPT backup is saved first, and Android userdata may be wiped/resized." -RequiredWord 'YES')) { return }
    $bk = Join-Path $C.TxtWorkDir.Text.Trim() 'backup'
    $recDir = Join-Path $C.TxtWorkDir.Text.Trim() 'recovery'
    $customRec = $C.TxtRecImg.Text.Trim()
    Start-PipaTask -Name "Auto-Partition Storage ($partMode)" -ArgsMap @{ Bk = $bk; RecDir = $recDir; Custom = $customRec; Mode = $partMode; WinGiB = $dualWinGiB; Pt = $DefaultPlatformTools } -Action {
        param($m)
        $adb = Find-PlatformTool -ToolName 'adb.exe' -CustomDir $m.Pt
        $fb  = Find-PlatformTool -ToolName 'fastboot.exe' -CustomDir $m.Pt
        if (-not $adb -or -not $fb) { $pt = Install-PlatformTools -DestDir 'C:\platform-tools'; $adb = Find-PlatformTool -ToolName 'adb.exe' -CustomDir $pt; $fb = Find-PlatformTool -ToolName 'fastboot.exe' -CustomDir $pt }
        Enter-PipaTwrpRecovery -AdbPath $adb -FastbootPath $fb -RecoveryOutDir $m.RecDir -CustomRecoveryPath $m.Custom
        $null = Invoke-PipaAutoPartition -AdbPath $adb -BackupDir $m.Bk -Mode $m.Mode -DualBootWinGiB $m.WinGiB
    }
})
$C.BtnToolMsc.Add_Click({
    Start-PipaTask -Name 'Start TWRP Mass Storage (whole sda)' -ArgsMap @{ Pt = $DefaultPlatformTools } -Action {
        param($m)
        $adb = Find-PlatformTool -ToolName 'adb.exe' -CustomDir $m.Pt
        if (-not $adb) { throw 'adb.exe not found.' }
        $null = Start-TwpMassStorage -AdbPath $adb
    }
})
$C.BtnToolUpdateDp.Add_Click({
    $argsMap = @{
        Work = $C.TxtWorkDir.Text.Trim()
        Dp   = $C.TxtDriverPack.Text.Trim()
        Fw   = $C.TxtFwDir.Text.Trim()
    }
    Start-PipaTask -Name 'Offline Update driverpack + Firmware (with snapshot)' -ArgsMap $argsMap -Action {
        param($m)
        $disks = @(Get-PipaGptDiskInfo)
        if ($disks.Count -eq 0 -or -not $disks[0].WinPartNumber) { throw 'Tablet GPT disk not detected (enable Mass Storage first).' }
        $d = $disks[0]
        $mt = Mount-PipaPartition -DiskNumber $d.DiskNumber -PartitionNumber $d.WinPartNumber
        try {
            Install-PipaDriverPackOffline -WindowsRoot "$($mt.Letter):" -DriverPackDir $m.Dp -SnapshotBackupRoot $m.Work
            Deploy-PipaFirmwareOffline -WindowsRoot "$($mt.Letter):" -FirmwareDir $m.Fw
        } finally {
            if (-not $mt.WasAlreadyMounted) { Dismount-PipaPartition -DiskNumber $d.DiskNumber -PartitionNumber $d.WinPartNumber -Letter $mt.Letter }
        }
    }
})
$C.BtnToolUndoReg.Add_Click({
    $lastFile = Join-Path $C.TxtWorkDir.Text.Trim() 'LAST_CONFIG_SNAPSHOT.txt'
    if (-not (Test-Path $lastFile)) {
        [System.Windows.MessageBox]::Show("No snapshot pointer found at $lastFile", 'No Snapshot', 'OK', 'Warning') | Out-Null
        return
    }
    $snap = (Get-Content $lastFile -Raw).Trim()
    Start-PipaTask -Name 'Restore Last Registry Snapshot' -ArgsMap @{ Snap = $snap } -Action {
        param($m)
        $disks = @(Get-PipaGptDiskInfo)
        if ($disks.Count -eq 0 -or -not $disks[0].WinPartNumber) { throw 'Tablet GPT disk not detected.' }
        $d = $disks[0]
        $mt = Mount-PipaPartition -DiskNumber $d.DiskNumber -PartitionNumber $d.WinPartNumber
        try {
            Restore-PipaRegistrySnapshot -WindowsRoot "$($mt.Letter):" -SnapshotDir $m.Snap
        } finally {
            if (-not $mt.WasAlreadyMounted) { Dismount-PipaPartition -DiskNumber $d.DiskNumber -PartitionNumber $d.WinPartNumber -Letter $mt.Letter }
        }
    }
})
$C.BtnToolWifiBdf.Add_Click({
    $bdf = Join-Path $C.TxtFwDir.Text.Trim() 'bd_pipa255.elf'
    Start-PipaTask -Name 'Swap Wi-Fi BDF (bd_pipa255.elf)' -ArgsMap @{ Bdf = $bdf } -Action {
        param($m)
        $disks = @(Get-PipaGptDiskInfo)
        if ($disks.Count -eq 0 -or -not $disks[0].WinPartNumber) { throw 'Tablet GPT disk not detected.' }
        $d = $disks[0]
        $mt = Mount-PipaPartition -DiskNumber $d.DiskNumber -PartitionNumber $d.WinPartNumber
        try {
            $null = Install-PipaWifiBdfOffline -WindowsRoot "$($mt.Letter):" -BdfPath $m.Bdf
        } finally {
            if (-not $mt.WasAlreadyMounted) { Dismount-PipaPartition -DiskNumber $d.DiskNumber -PartitionNumber $d.WinPartNumber -Letter $mt.Letter }
        }
    }
})
$C.BtnToolKdOn.Add_Click({
    Start-PipaTask -Name 'Enable KDNET USB Debugging' -ArgsMap @{ Work = $C.TxtWorkDir.Text.Trim(); Enable = $true } -Action {
        param($m)
        $disks = @(Get-PipaGptDiskInfo)
        if ($disks.Count -eq 0 -or -not $disks[0].EspPartNumber) { throw 'Tablet GPT disk / ESP not detected.' }
        $d = $disks[0]
        $mt = Mount-PipaPartition -DiskNumber $d.DiskNumber -PartitionNumber $d.EspPartNumber -PreferredLetters @('S','T','Y','O','N','M')
        try {
            Set-PipaKdnet -EspRoot "$($mt.Letter):" -Enable $m.Enable -BackupDir (Join-Path $m.Work 'logs')
        } finally {
            if (-not $mt.WasAlreadyMounted) { Dismount-PipaPartition -DiskNumber $d.DiskNumber -PartitionNumber $d.EspPartNumber -Letter $mt.Letter }
        }
    }
})
$C.BtnToolKdOff.Add_Click({
    Start-PipaTask -Name 'Disable KDNET USB Debugging' -ArgsMap @{ Work = $C.TxtWorkDir.Text.Trim(); Enable = $false } -Action {
        param($m)
        $disks = @(Get-PipaGptDiskInfo)
        if ($disks.Count -eq 0 -or -not $disks[0].EspPartNumber) { throw 'Tablet GPT disk / ESP not detected.' }
        $d = $disks[0]
        $mt = Mount-PipaPartition -DiskNumber $d.DiskNumber -PartitionNumber $d.EspPartNumber -PreferredLetters @('S','T','Y','O','N','M')
        try {
            Set-PipaKdnet -EspRoot "$($mt.Letter):" -Enable $m.Enable -BackupDir (Join-Path $m.Work 'logs')
        } finally {
            if (-not $mt.WasAlreadyMounted) { Dismount-PipaPartition -DiskNumber $d.DiskNumber -PartitionNumber $d.EspPartNumber -Letter $mt.Letter }
        }
    }
})
$C.BtnToolLogs.Add_Click({
    Start-PipaTask -Name 'Collect Tablet Logs & Minidump' -ArgsMap @{ Work = $C.TxtWorkDir.Text.Trim() } -Action {
        param($m)
        $disks = @(Get-PipaGptDiskInfo)
        if ($disks.Count -eq 0 -or -not $disks[0].WinPartNumber) { throw 'Tablet GPT disk not detected.' }
        $d = $disks[0]
        $mt = Mount-PipaPartition -DiskNumber $d.DiskNumber -PartitionNumber $d.WinPartNumber
        try {
            $null = Export-PipaTabletLogs -WindowsRoot "$($mt.Letter):" -OutRoot (Join-Path $m.Work 'logs')
        } finally {
            if (-not $mt.WasAlreadyMounted) { Dismount-PipaPartition -DiskNumber $d.DiskNumber -PartitionNumber $d.WinPartNumber -Letter $mt.Letter }
        }
    }
})
$C.BtnToolSafeBoot.Add_Click({
    $img = $C.TxtUefiImg.Text.Trim()
    if (-not $img -or -not (Test-Path $img)) { $img = Browse-File 'UEFI Image (*.img)|*.img' 'Select Mu-pipa.img' }
    if (-not $img) { return }
    Start-PipaTask -Name 'Safe Temporary Boot (fastboot boot)' -ArgsMap @{ Img = $img; Pt = $DefaultPlatformTools } -Action {
        param($m)
        $fb  = Find-PlatformTool -ToolName 'fastboot.exe' -CustomDir $m.Pt
        $adb = Find-PlatformTool -ToolName 'adb.exe' -CustomDir $m.Pt
        if (-not $fb) { throw 'fastboot.exe not found.' }
        Invoke-PipaFastbootBoot -FastbootPath $fb -AdbPath $adb -ImagePath $m.Img
    }
})
$C.BtnToolFlashA.Add_Click({
    $img = $C.TxtUefiImg.Text.Trim()
    if (-not $img -or -not (Test-Path $img)) { $img = Browse-File 'UEFI Image (*.img)|*.img' 'Select Mu-pipa.img to flash' }
    if (-not $img) { return }
    if (-not (Show-TypedConfirmDialog -Title 'Confirm boot_a Flash' -Body "Flash $img into boot_a (slot a only)?`nboot_b, vbmeta, and fastboot stay untouched." -RequiredWord 'FLASH')) { return }
    Start-PipaTask -Name 'Flash UEFI to boot_a' -ArgsMap @{ Img = $img; Pt = $DefaultPlatformTools } -Action {
        param($m)
        $fb  = Find-PlatformTool -ToolName 'fastboot.exe' -CustomDir $m.Pt
        $adb = Find-PlatformTool -ToolName 'adb.exe' -CustomDir $m.Pt
        if (-not $fb) { throw 'fastboot.exe not found.' }
        Invoke-PipaFastbootFlashBootA -FastbootPath $fb -AdbPath $adb -ImagePath $m.Img
    }
})
$C.BtnToolRestoreA.Add_Click({
    $bkImg = Join-Path (Join-Path $C.TxtWorkDir.Text.Trim() 'backup') 'boot_a.img'
    if (-not (Test-Path $bkImg)) { $bkImg = Browse-File 'boot_a Backup (*.img)|*.img' 'Select original boot_a.img backup' }
    if (-not $bkImg) { return }
    if (-not (Show-TypedConfirmDialog -Title 'Restore Original boot_a' -Body "Restore original backup:`n$bkImg`nback into boot_a (slot a only)?" -RequiredWord 'FLASH')) { return }
    Start-PipaTask -Name 'Emergency Restore boot_a.img' -ArgsMap @{ Img = $bkImg; Pt = $DefaultPlatformTools } -Action {
        param($m)
        $fb  = Find-PlatformTool -ToolName 'fastboot.exe' -CustomDir $m.Pt
        $adb = Find-PlatformTool -ToolName 'adb.exe' -CustomDir $m.Pt
        if (-not $fb) { throw 'fastboot.exe not found.' }
        Invoke-PipaFastbootFlashBootA -FastbootPath $fb -AdbPath $adb -ImagePath $m.Img -IsRestore
    }
})

# Initial device scan
$Window.Add_ContentRendered({
    Update-DevicePills
    Update-FirmwareChecklist
})

[void]$Window.ShowDialog()
$timer.Stop()
