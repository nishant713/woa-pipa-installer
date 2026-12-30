# PipaCommon.ps1 - Shared helpers for Xiaomi Pad 6 (pipa) Windows 11 GUI Installer.
# Targets stock Windows PowerShell 5.1+ (.NET Framework 4.x) with no external runtime required.

Set-StrictMode -Version Latest

$script:PIPA_CONST = @{
    Ufs256Size     = [int64]253461790720   # 61880320 x 4096 (pipa 256 GB LUN0)
    DefaultEspSize = [int64]1073741824     # 1 GiB (p34)
    DefaultWinSize = [int64]241330814976   # 224.7 GiB (p35, Windows-only layout)
    MaxBootASize   = [int64]201326592      # 192 MiB boot_a partition
    MaxBackupBytes = [int64]536870912      # 512 MiB per backed-up partition (covers modem_a/b)
    PlatformToolsUrl = 'https://dl.google.com/android/repository/platform-tools-latest-windows.zip'
    MuSiliciumRepo   = 'https://github.com/Project-Silicium/Mu-Silicium.git'
    MuSiliciumCommit = 'fb4efb37b4ac289ce83ad94c7acb73defb87955c'
    SiliciumAcpiCommit = '8c4cdc43abf23cffdeb588621126253bb2c559da'
    WoaPipaV2Repo    = 'https://github.com/nishant713/woa-pipa-v2.git'
    KonaBspCommit    = '22221a09e02cb7054792427af60299b1c34d3c3e'
    KonaBspZipUrl    = 'https://github.com/WOA-Project/windows_silicon_qcom_kona/archive/22221a09e02cb7054792427af60299b1c34d3c3e.zip'
    InstallerReleaseApi = 'https://api.github.com/repos/nishant713/woa-pipa-installer/releases/latest'
    PipaTwrpFallbackUrl = 'https://github.com/nishant713/woa-pipa-installer/releases/download/v1.0.0/boot_partitions.img'
    PipaTwrpFallbackSha256 = '47f8440ad8635dc0d030f2318fb6dbc85d7f106f01620396085c0565f6c944c8'
    PipaUefiFallbackUrl = 'https://github.com/nishant713/woa-pipa-installer/releases/download/v1.0.0/Mu-pipa.img'
    PipaUefiFallbackSha256 = '0dc5bc92d1fd3b11525d9c2fa3c623220a1b9839e2911c45f3fa0e599fabdc6f'
    PipaGpuFallbackUrl = 'https://github.com/nishant713/woa-pipa-installer/releases/download/pipagpu-v1.0.0/pipagpu.sys'
    PipaGpuFallbackSha256 = '85498d784c12121d1de84945811590f8d0710fc230c8bd7adef7c9f9a7a4ce9c'
    LinuxFwBaseUrl   = 'https://git.kernel.org/pub/scm/linux/kernel/git/firmware/linux-firmware.git/plain/qcom'
}

# One release is one matched set: every download comes from the release this copy belongs to, not from "latest".
$pipaManifestPath = Join-Path (Split-Path $PSScriptRoot -Parent) 'release-manifest.json'
if (Test-Path -LiteralPath $pipaManifestPath) {
    $pm = Get-Content -LiteralPath $pipaManifestPath -Raw -Encoding UTF8 | ConvertFrom-Json
    $script:PIPA_CONST.InstallerReleaseApi    = "https://api.github.com/repos/nishant713/woa-pipa-installer/releases/tags/$($pm.release_tag)"
    $script:PIPA_CONST.PipaTwrpFallbackUrl    = $pm.recovery.url
    $script:PIPA_CONST.PipaTwrpFallbackSha256 = $pm.recovery.sha256
    $script:PIPA_CONST.PipaUefiFallbackUrl    = $pm.uefi.url
    $script:PIPA_CONST.PipaUefiFallbackSha256 = $pm.uefi.sha256
    $script:PIPA_CONST.DriverPackUrl          = $pm.driverpack.url
    $script:PIPA_CONST.DriverPackSha256       = $pm.driverpack.sha256
    $script:PIPA_CONST.ReleaseTag             = $pm.release_tag
}

# Thread-safe callback hooks (set by GUI runspace or console runner)
if (-not (Get-Variable -Name PipaLogCallback -Scope Script -ErrorAction SilentlyContinue)) {
    $script:PipaLogCallback = $null
}
if (-not (Get-Variable -Name PipaProgressCallback -Scope Script -ErrorAction SilentlyContinue)) {
    $script:PipaProgressCallback = $null
}
if (-not (Get-Variable -Name PipaLogFile -Scope Script -ErrorAction SilentlyContinue)) {
    $script:PipaLogFile = $null
}

function Write-PipaLog {
    param(
        [Parameter(Mandatory)][string]$Message,
        [ValidateSet('INFO','OK','WARN','ERROR','STEP')][string]$Level = 'INFO'
    )
    $ts = Get-Date -Format 'HH:mm:ss'
    $line = "[$ts] [$Level] $Message"
    if ($script:PipaLogFile) {
        try {
            $dir = Split-Path $script:PipaLogFile -Parent
            if ($dir -and -not (Test-Path $dir)) { New-Item -ItemType Directory -Force $dir | Out-Null }
            Add-Content -Path $script:PipaLogFile -Value $line -Encoding UTF8 -ErrorAction SilentlyContinue
        } catch {}
    }
    if ($script:PipaLogCallback) {
        & $script:PipaLogCallback $line $Level
    } else {
        $color = switch ($Level) {
            'OK'    { 'Green' }
            'WARN'  { 'Yellow' }
            'ERROR' { 'Red' }
            'STEP'  { 'Cyan' }
            default { 'Gray' }
        }
        Write-Host $line -ForegroundColor $color
    }
}

function Set-PipaProgress {
    param(
        [double]$Percent = -1,
        [string]$Status = ''
    )
    if ($script:PipaProgressCallback) {
        & $script:PipaProgressCallback $Percent $Status
    }
}

function Test-IsAdmin {
    $id = [Security.Principal.WindowsIdentity]::GetCurrent()
    $p = New-Object Security.Principal.WindowsPrincipal($id)
    return $p.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

function Find-PlatformTool {
    param(
        [Parameter(Mandatory)][ValidateSet('adb.exe','fastboot.exe')][string]$ToolName,
        [string]$CustomDir = ''
    )
    $candidates = New-Object System.Collections.Generic.List[string]
    if ($CustomDir) { $candidates.Add((Join-Path $CustomDir $ToolName)) }
    $candidates.Add((Join-Path (Join-Path $PSScriptRoot '..\tools\platform-tools') $ToolName))
    $candidates.Add((Join-Path 'C:\platform-tools' $ToolName))
    $cmd = Get-Command $ToolName -ErrorAction SilentlyContinue
    if ($cmd -and $cmd.Source) { $candidates.Add($cmd.Source) }
    foreach ($c in $candidates) {
        if ($c -and (Test-Path -LiteralPath $c)) { return (Resolve-Path -LiteralPath $c).Path }
    }
    return $null
}

function Install-PlatformTools {
    param([string]$DestDir = 'C:\platform-tools')
    Write-PipaLog "Downloading Android platform-tools from Google..." 'STEP'
    Set-PipaProgress 10 'Downloading platform-tools...'
    $tmpZip = Join-Path $env:TEMP 'pipa_platform_tools.zip'
    $tmpExt = Join-Path $env:TEMP 'pipa_platform_tools_ext'
    try {
        [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
        Invoke-WebRequest -Uri $script:PIPA_CONST.PlatformToolsUrl -OutFile $tmpZip -UseBasicParsing
        if (Test-Path $tmpExt) { Remove-Item $tmpExt -Recurse -Force }
        Expand-Archive -Path $tmpZip -DestinationPath $tmpExt -Force
        $src = Join-Path $tmpExt 'platform-tools'
        if (-not (Test-Path (Join-Path $src 'adb.exe'))) { throw 'Downloaded zip did not contain adb.exe' }
        New-Item -ItemType Directory -Force $DestDir | Out-Null
        Copy-Item "$src\*" $DestDir -Recurse -Force
        Write-PipaLog "Installed platform-tools to $DestDir" 'OK'
        Set-PipaProgress 100 'platform-tools ready'
        return $DestDir
    } finally {
        Remove-Item $tmpZip -Force -ErrorAction SilentlyContinue
        Remove-Item $tmpExt -Recurse -Force -ErrorAction SilentlyContinue
    }
}

function Install-KonaBspFromGitHub {
    param([Parameter(Mandatory)][string]$DestParentDir)
    Write-PipaLog 'Downloading WOA-Project Kona BSP archive (~270 MB)...' 'STEP'
    Set-PipaProgress 10 'Downloading WOA-Project Kona BSP...'
    $tmpZip = Join-Path $env:TEMP 'pipa_kona_bsp.zip'
    $tmpExt = Join-Path $env:TEMP 'pipa_kona_bsp_ext'
    try {
        [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
        Invoke-WebRequest -Uri $script:PIPA_CONST.KonaBspZipUrl -OutFile $tmpZip -UseBasicParsing -TimeoutSec 600
        Set-PipaProgress 60 'Extracting Kona BSP archive...'
        if (Test-Path $tmpExt) { Remove-Item $tmpExt -Recurse -Force }
        Expand-Archive -Path $tmpZip -DestinationPath $tmpExt -Force
        $inner = Get-ChildItem -LiteralPath $tmpExt -Directory | Select-Object -First 1
        if (-not $inner -or -not (Test-Path (Join-Path $inner.FullName 'Drivers'))) {
            throw 'Downloaded Kona BSP archive did not contain a Drivers folder.'
        }
        $targetRoot = Join-Path $DestParentDir 'windows_silicon_qcom_kona'
        if (Test-Path $targetRoot) { Remove-Item $targetRoot -Recurse -Force }
        New-Item -ItemType Directory -Force $DestParentDir | Out-Null
        Move-Item -LiteralPath $inner.FullName -Destination $targetRoot
        $driversDir = Join-Path $targetRoot 'Drivers'
        Write-PipaLog "Kona BSP ready at $driversDir" 'OK'
        Set-PipaProgress 100 'Kona BSP ready'
        return $driversDir
    } finally {
        Remove-Item $tmpZip -Force -ErrorAction SilentlyContinue
        Remove-Item $tmpExt -Recurse -Force -ErrorAction SilentlyContinue
    }
}

function Install-PipaDriverPackFromRelease {
    param([Parameter(Mandatory)][string]$DestDir)
    if (-not $script:PIPA_CONST.ContainsKey('DriverPackUrl')) { throw 'release-manifest.json is missing: extract the complete release zip again, or select a local driverpack folder with Browse...' }
    $tag = $script:PIPA_CONST.ReleaseTag
    Write-PipaLog "Downloading the pipa-driverpack of release $tag..." 'STEP'
    [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
    $headers = @{ 'User-Agent' = 'woa-pipa-installer' }
    $tmpZip = Join-Path $env:TEMP 'pipa_driverpack.zip'
    $tmpExt = Join-Path $env:TEMP 'pipa_driverpack_ext'
    try {
        Set-PipaProgress 30 'Downloading driverpack...'
        Invoke-WebRequest -Uri $script:PIPA_CONST.DriverPackUrl -OutFile $tmpZip -Headers $headers -UseBasicParsing -TimeoutSec 300
        $sha = Get-FileSha256Lower -Path $tmpZip
        if ($sha -ne $script:PIPA_CONST.DriverPackSha256) { throw "driverpack SHA256 mismatch! Expected $($script:PIPA_CONST.DriverPackSha256), got $sha." }
        Write-PipaLog "driverpack SHA256 verified: $sha" 'INFO'
        Set-PipaProgress 70 'Extracting driverpack...'
        if (Test-Path $tmpExt) { Remove-Item $tmpExt -Recurse -Force }
        Expand-Archive -Path $tmpZip -DestinationPath $tmpExt -Force
        $dpRoot = if (Test-Path (Join-Path $tmpExt 'inf')) { $tmpExt } else {
            $sub = Get-ChildItem -LiteralPath $tmpExt -Directory | Where-Object { Test-Path (Join-Path $_.FullName 'inf') } | Select-Object -First 1
            if ($sub) { $sub.FullName } else { $null }
        }
        if (-not $dpRoot) { throw 'Downloaded driverpack archive did not contain an inf\ folder.' }
        if (Test-Path -LiteralPath $DestDir) { Rename-Item -LiteralPath $DestDir -NewName ((Split-Path $DestDir -Leaf) + '_old_' + (Get-Date -Format 'yyyyMMdd_HHmmss')) }
        New-Item -ItemType Directory -Force $DestDir | Out-Null
        Copy-Item -Path "$dpRoot\*" -Destination $DestDir -Recurse -Force
        Write-PipaLog "Installed driverpack ($tag) -> $DestDir" 'OK'
        Set-PipaProgress 100 'driverpack ready'
        return $DestDir
    } finally {
        Remove-Item $tmpZip -Force -ErrorAction SilentlyContinue
        Remove-Item $tmpExt -Recurse -Force -ErrorAction SilentlyContinue
    }
}

function Invoke-NativeCapture {
    param(
        [Parameter(Mandatory)][string]$FilePath,
        [string[]]$Arguments = @(),
        [int]$TimeoutSeconds = 0
    )
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $FilePath
    $escaped = $Arguments | ForEach-Object {
        if ($_ -match '[\s"]') {
            $e = $_ -replace '(\\*)"', '$1$1\"'
            $e = $e -replace '(\\+)$', '$1$1'
            '"' + $e + '"'
        } else {
            $_
        }
    }
    $psi.Arguments = ($escaped -join ' ')
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true
    $p = New-Object System.Diagnostics.Process
    $p.StartInfo = $psi
    [void]$p.Start()
    $outTask = $p.StandardOutput.ReadToEndAsync()
    $errTask = $p.StandardError.ReadToEndAsync()
    if ($TimeoutSeconds -gt 0) {
        $done = $p.WaitForExit($TimeoutSeconds * 1000)
        if (-not $done) {
            try { $p.Kill() } catch {}
            return [pscustomobject]@{ ExitCode = -1; StdOut = ''; StdErr = "Timed out after ${TimeoutSeconds}s" }
        }
    } else {
        $p.WaitForExit()
    }
    $stdout = $outTask.GetAwaiter().GetResult()
    $stderr = $errTask.GetAwaiter().GetResult()
    return [pscustomobject]@{ ExitCode = $p.ExitCode; StdOut = $stdout; StdErr = $stderr }
}

function Get-FileMd5Lower {
    param([Parameter(Mandatory)][string]$Path)
    return (Get-FileHash -Algorithm MD5 -LiteralPath $Path).Hash.ToLowerInvariant()
}

function Get-FileSha256Lower {
    param([Parameter(Mandatory)][string]$Path)
    return (Get-FileHash -Algorithm SHA256 -LiteralPath $Path).Hash.ToLowerInvariant()
}

function Get-PipaFastbootInfo {
    param([string]$FastbootPath)
    if (-not $FastbootPath -or -not (Test-Path $FastbootPath)) { return $null }
    $dev = Invoke-NativeCapture -FilePath $FastbootPath -Arguments @('devices') -TimeoutSeconds 8
    $line = ($dev.StdOut -split "`r?`n") | Where-Object { $_ -match '\bfastboot\b' } | Select-Object -First 1
    if (-not $line) { return $null }
    $serial = ($line -split '\s+')[0]
    $vars = Invoke-NativeCapture -FilePath $FastbootPath -Arguments @('getvar','all') -TimeoutSeconds 12
    $txt = $vars.StdOut + "`n" + $vars.StdErr
    $prod = ([regex]::Match($txt, 'product:\s*(\S+)')).Groups[1].Value
    $unl  = ([regex]::Match($txt, 'unlocked:\s*(\S+)')).Groups[1].Value
    $slot = ([regex]::Match($txt, 'current-slot:\s*(\S+)')).Groups[1].Value
    $psz  = ([regex]::Match($txt, 'partition-size:boot_a:\s*(\S+)')).Groups[1].Value
    $bootABytes = [int64]0
    if ($psz -match '^0x[0-9a-fA-F]+$') { $bootABytes = [Convert]::ToInt64($psz, 16) }
    elseif ($psz -match '^[0-9a-fA-F]+$') { try { $bootABytes = [Convert]::ToInt64($psz, 16) } catch {} }
    return [pscustomobject]@{
        Connected   = $true
        Mode        = 'fastboot'
        Serial      = $serial
        Product     = $prod
        Unlocked    = ($unl -eq 'yes')
        UnlockedRaw = $unl
        CurrentSlot = $slot
        BootASize   = $bootABytes
        IsPipa      = ($prod -eq 'pipa')
    }
}

function Get-PipaAdbInfo {
    param([string]$AdbPath)
    if (-not $AdbPath -or -not (Test-Path $AdbPath)) { return $null }
    $st = Invoke-NativeCapture -FilePath $AdbPath -Arguments @('get-state') -TimeoutSeconds 8
    $state = ($st.StdOut + ' ' + $st.StdErr).Trim()
    if ($state -match '\b(device|recovery)\b') {
        $mode = $Matches[1]
        $prod = ''
        $prop = Invoke-NativeCapture -FilePath $AdbPath -Arguments @('shell','getprop ro.product.device') -TimeoutSeconds 8
        if ($prop.ExitCode -eq 0) { $prod = $prop.StdOut.Trim() }
        if (-not $prod) {
            $prop2 = Invoke-NativeCapture -FilePath $AdbPath -Arguments @('shell','getprop ro.build.product') -TimeoutSeconds 8
            if ($prop2.ExitCode -eq 0) { $prod = $prop2.StdOut.Trim() }
        }
        return [pscustomobject]@{
            Connected = $true
            Mode      = "adb-$mode"
            Product   = $prod
            IsPipa    = ($prod -eq '' -or $prod -match 'pipa')
        }
    }
    return $null
}

function Get-PipaGptDiskInfo {
    param(
        [switch]$StrictSizeOnly
    )
    Update-HostStorageCache -ErrorAction SilentlyContinue
    $candidates = @(Get-Disk | Where-Object {
        $_.BusType -eq 'USB' -and $_.LogicalSectorSize -eq 4096
    })
    if ($StrictSizeOnly) {
        $candidates = @($candidates | Where-Object { $_.Size -eq $script:PIPA_CONST.Ufs256Size })
    }
    $results = @()
    foreach ($d in $candidates) {
        $parts = @(Get-Partition -DiskNumber $d.Number -ErrorAction SilentlyContinue | Sort-Object PartitionNumber)
        $espPart = $parts | Where-Object {
            ($_.GptType -eq '{c12a7328-f81f-11d2-ba4b-00a0c93ec93b}' -and $_.Size -ge 100MB -and $_.Size -le 4GB)
        } | Select-Object -First 1
        if (-not $espPart) {
            $espPart = $parts | Where-Object {
                ($_.PartitionNumber -in @(34, 35) -and $_.Size -ge 100MB -and $_.Size -le 4GB)
            } | Select-Object -First 1
        }
        $winPart = $null
        if ($espPart) {
            $winPart = $parts | Where-Object {
                $_.PartitionNumber -gt $espPart.PartitionNumber -and $_.Size -ge 24GB
            } | Sort-Object PartitionNumber -Descending | Select-Object -First 1
        }
        if (-not $winPart) {
            $winPart = $parts | Where-Object {
                $_.PartitionNumber -in @(35, 36) -and $_.Size -ge 24GB -and (-not $espPart -or $_.PartitionNumber -ne $espPart.PartitionNumber)
            } | Select-Object -First 1
        }
        $isExact256 = ($d.Size -eq $script:PIPA_CONST.Ufs256Size)
        $isExactLayout = ($isExact256 -and $espPart -and $winPart -and
            $espPart.Size -eq $script:PIPA_CONST.DefaultEspSize -and
            $winPart.Size -eq $script:PIPA_CONST.DefaultWinSize)
        $results += [pscustomobject]@{
            DiskNumber     = $d.Number
            FriendlyName   = $d.FriendlyName
            Size           = [int64]$d.Size
            SizeGiB        = [math]::Round($d.Size / 1GB, 2)
            LogicalSector  = $d.LogicalSectorSize
            PartitionStyle = [string]$d.PartitionStyle
            NumPartitions  = $d.NumberOfPartitions
            IsExact256     = $isExact256
            IsExactLayout  = $isExactLayout
            EspPartNumber  = if ($espPart) { $espPart.PartitionNumber } else { $null }
            EspSize        = if ($espPart) { [int64]$espPart.Size } else { [int64]0 }
            EspLetter      = if ($espPart -and $espPart.DriveLetter -and [int][char]$espPart.DriveLetter -ne 0) { [string]$espPart.DriveLetter } else { $null }
            WinPartNumber  = if ($winPart) { $winPart.PartitionNumber } else { $null }
            WinSize        = if ($winPart) { [int64]$winPart.Size } else { [int64]0 }
            WinLetter      = if ($winPart -and $winPart.DriveLetter -and [int][char]$winPart.DriveLetter -ne 0) { [string]$winPart.DriveLetter } else { $null }
        }
    }
    # Prefer exact 256 GB layout first
    return @($results | Sort-Object @{Expression='IsExactLayout';Descending=$true}, @{Expression='IsExact256';Descending=$true})
}

function Get-PipaDeviceStatus {
    param([string]$PlatformToolsDir = '')
    $adb = Find-PlatformTool -ToolName 'adb.exe' -CustomDir $PlatformToolsDir
    $fb  = Find-PlatformTool -ToolName 'fastboot.exe' -CustomDir $PlatformToolsDir
    $fbInfo = Get-PipaFastbootInfo -FastbootPath $fb
    $adbInfo = Get-PipaAdbInfo -AdbPath $adb
    $disks = @(Get-PipaGptDiskInfo)
    $disk = if ($disks.Count -gt 0) { $disks[0] } else { $null }
    return [pscustomobject]@{
        AdbPath      = $adb
        FastbootPath = $fb
        Fastboot     = $fbInfo
        Adb          = $adbInfo
        Disk         = $disk
        AllDisks     = $disks
    }
}

function Get-FreeDriveLetter {
    param([string[]]$Preferred = @('W','V','U','R','Q','P','S','T','Y','O','N','M'))
    $used = @((Get-PSDrive -PSProvider FileSystem).Name)
    foreach ($l in $Preferred) {
        if ($used -notcontains $l) { return $l }
    }
    throw 'No free drive letter available.'
}

function Invoke-DiskpartScript {
    param([Parameter(Mandatory)][string]$ScriptText)
    $dp = Join-Path $env:TEMP ("pipa_dp_" + [guid]::NewGuid().ToString('N').Substring(0,8) + ".txt")
    try {
        Set-Content -Path $dp -Value $ScriptText -Encoding ASCII
        $res = Invoke-NativeCapture -FilePath 'diskpart.exe' -Arguments @('/s', $dp) -TimeoutSeconds 180
        if ($res.ExitCode -ne 0) {
            throw "diskpart failed (exit $($res.ExitCode)): $($res.StdOut) $($res.StdErr)"
        }
        return $res.StdOut
    } finally {
        Remove-Item $dp -Force -ErrorAction SilentlyContinue
    }
}

function Mount-PipaPartition {
    param(
        [Parameter(Mandatory)][int]$DiskNumber,
        [Parameter(Mandatory)][int]$PartitionNumber,
        [string[]]$PreferredLetters = @('W','V','U','R','Q','P')
    )
    $part = Get-Partition -DiskNumber $DiskNumber -PartitionNumber $PartitionNumber -ErrorAction Stop
    if ($part.DriveLetter -and [int][char]$part.DriveLetter -ne 0) {
        return [pscustomobject]@{ Letter = [string]$part.DriveLetter; WasAlreadyMounted = $true }
    }
    $letter = Get-FreeDriveLetter -Preferred $PreferredLetters
    $null = Invoke-DiskpartScript -ScriptText @"
select disk $DiskNumber
select partition $PartitionNumber
assign letter=$letter
exit
"@
    Start-Sleep -Seconds 2
    if (-not (Test-Path "${letter}:\")) {
        throw "Failed to mount Disk $DiskNumber Partition $PartitionNumber as ${letter}:"
    }
    return [pscustomobject]@{ Letter = $letter; WasAlreadyMounted = $false }
}

function Dismount-PipaPartition {
    param(
        [Parameter(Mandatory)][int]$DiskNumber,
        [Parameter(Mandatory)][int]$PartitionNumber,
        [Parameter(Mandatory)][string]$Letter
    )
    try {
        $null = Invoke-DiskpartScript -ScriptText @"
select disk $DiskNumber
select partition $PartitionNumber
remove letter=$Letter
exit
"@
    } catch {
        Write-PipaLog "Warning removing drive letter ${Letter}: $_" 'WARN'
    }
}

function Start-TwpMassStorage {
    param(
        [Parameter(Mandatory)][string]$AdbPath,
        [string]$MscScriptPath = (Join-Path $PSScriptRoot 'msc_sda.sh'),
        [int]$WaitSeconds = 80
    )
    if (-not (Test-Path $MscScriptPath)) { throw "Missing msc_sda.sh at $MscScriptPath" }
    $st = (Invoke-NativeCapture -FilePath $AdbPath -Arguments @('get-state')).StdOut.Trim()
    if ($st -notmatch 'recovery') {
        throw "Tablet must be in TWRP recovery mode (current adb state: $st)."
    }
    Write-PipaLog 'Pushing msc_sda.sh to TWRP to export whole UFS LUN0 (sda)...' 'STEP'
    $r1 = Invoke-NativeCapture -FilePath $AdbPath -Arguments @('push', $MscScriptPath, '/tmp/msc_sda.sh') -TimeoutSeconds 15
    if ($r1.ExitCode -ne 0) { throw "adb push msc_sda.sh failed: $($r1.StdErr)" }
    $null = Invoke-NativeCapture -FilePath $AdbPath -Arguments @('shell', 'chmod 755 /tmp/msc_sda.sh && nohup sh /tmp/msc_sda.sh > /tmp/msc.log 2>&1 &') -TimeoutSeconds 15
    Write-PipaLog 'Waiting for tablet UFS GPT disk to appear over USB (DO NOT click Windows Initialize Disk)...' 'INFO'
    $deadline = (Get-Date).AddSeconds($WaitSeconds)
    while ((Get-Date) -lt $deadline) {
        Start-Sleep -Seconds 2
        $disks = @(Get-PipaGptDiskInfo)
        if ($disks.Count -ge 1 -and $disks[0].PartitionStyle -eq 'GPT') {
            Write-PipaLog "Detected tablet disk #$($disks[0].DiskNumber): $($disks[0].FriendlyName) ($($disks[0].SizeGiB) GiB, GPT)" 'OK'
            return $disks[0]
        }
    }
    throw 'Tablet UFS did not appear as a GPT disk. Never click "Initialize" if Windows prompts.'
}

function Save-PipaRegistrySnapshot {
    param(
        [Parameter(Mandatory)][string]$WindowsRoot,
        [Parameter(Mandatory)][string]$BackupRoot
    )
    $w = $WindowsRoot.TrimEnd('\')
    $cfg = "$w\Windows\System32\config"
    if (-not (Test-Path "$cfg\SYSTEM")) { throw "SYSTEM hive not found at $cfg\SYSTEM" }
    $stamp = Get-Date -Format 'yyyyMMdd_HHmmss'
    $dest = Join-Path $BackupRoot "config_snapshot_$stamp"
    New-Item -ItemType Directory -Force $dest | Out-Null
    Write-PipaLog "Snapshotting offline registry hives to $dest..." 'INFO'
    $null = & robocopy $cfg $dest /MIR /B /R:1 /W:1 /NFL /NDL /NP
    if ($LASTEXITCODE -ge 8) { throw "robocopy registry snapshot failed (exit $LASTEXITCODE)" }
    Set-Content -Path (Join-Path $BackupRoot 'LAST_CONFIG_SNAPSHOT.txt') -Value $dest -Encoding UTF8
    Write-PipaLog "Registry snapshot saved: $dest" 'OK'
    return $dest
}

function Restore-PipaRegistrySnapshot {
    param(
        [Parameter(Mandatory)][string]$WindowsRoot,
        [Parameter(Mandatory)][string]$SnapshotDir
    )
    $w = $WindowsRoot.TrimEnd('\')
    if ($w -ieq $env:SystemDrive) { throw 'Refusing to touch this PC''s own Windows drive!' }
    if (-not (Test-Path (Join-Path $SnapshotDir 'SYSTEM'))) { throw "No SYSTEM hive in snapshot: $SnapshotDir" }
    $cfg = "$w\Windows\System32\config"
    Write-PipaLog "Restoring registry hives from $SnapshotDir -> $cfg ..." 'STEP'
    $null = & robocopy $SnapshotDir $cfg /MIR /B /R:1 /W:1 /NFL /NDL /NP
    if ($LASTEXITCODE -ge 8) { throw "robocopy restore failed (exit $LASTEXITCODE)" }
    Write-PipaLog 'Registry snapshot restored successfully.' 'OK'
}

function Get-WimEditions {
    param([Parameter(Mandatory)][string]$ImagePath)
    if (-not (Test-Path -LiteralPath $ImagePath)) { throw "Image not found: $ImagePath" }
    $res = Invoke-NativeCapture -FilePath 'dism.exe' -Arguments @('/English','/Get-WimInfo',"/WimFile:$ImagePath") -TimeoutSeconds 60
    if ($res.ExitCode -ne 0) { throw "dism /Get-WimInfo failed: $($res.StdOut) $($res.StdErr)" }
    $items = @()
    $curIdx = $null; $curName = ''; $curDesc = ''; $curSize = ''
    foreach ($line in ($res.StdOut -split "`r?`n")) {
        if ($line -match '^\s*Index\s*:\s*(\d+)') {
            if ($curIdx) {
                $items += [pscustomobject]@{ Index = [int]$curIdx; Name = $curName; Description = $curDesc; Size = $curSize }
            }
            $curIdx = $Matches[1]; $curName = ''; $curDesc = ''; $curSize = ''
        } elseif ($line -match '^\s*Name\s*:\s*(.+)$') { $curName = $Matches[1].Trim() }
        elseif ($line -match '^\s*Description\s*:\s*(.+)$') { $curDesc = $Matches[1].Trim() }
        elseif ($line -match '^\s*Size\s*:\s*(.+)$') { $curSize = $Matches[1].Trim() }
    }
    if ($curIdx) {
        $items += [pscustomobject]@{ Index = [int]$curIdx; Name = $curName; Description = $curDesc; Size = $curSize }
    }
    return $items
}

function Get-WimBuildNumber {
    param(
        [Parameter(Mandatory)][string]$ImagePath,
        [int]$Index = 1
    )
    $res = Invoke-NativeCapture -FilePath 'dism.exe' -Arguments @('/English','/Get-WimInfo',"/WimFile:$ImagePath","/Index:$Index") -TimeoutSeconds 60
    if ($res.ExitCode -ne 0) { return $null }
    $ver = ([regex]::Match($res.StdOut, 'Version\s*:\s*([0-9\.]+)')).Groups[1].Value
    $sp  = ([regex]::Match($res.StdOut, 'ServicePack Build\s*:\s*(\d+)')).Groups[1].Value
    $arch = ([regex]::Match($res.StdOut, 'Architecture\s*:\s*(\S+)')).Groups[1].Value
    return [pscustomobject]@{ Version = $ver; Build = $sp; Architecture = $arch }
}

function Resolve-WindowsImageSource {
    param([Parameter(Mandatory)][string]$SourcePath)
    if (-not (Test-Path -LiteralPath $SourcePath)) { throw "Windows source not found: $SourcePath" }
    $ext = [IO.Path]::GetExtension($SourcePath).ToLowerInvariant()
    if ($ext -eq '.iso') {
        Write-PipaLog "Mounting ISO: $SourcePath" 'INFO'
        $img = Mount-DiskImage -ImagePath $SourcePath -PassThru -ErrorAction Stop
        Start-Sleep -Seconds 2
        $vol = Get-Volume -DiskImage $img | Where-Object { $_.DriveLetter } | Select-Object -First 1
        if (-not $vol) { throw 'Mounted ISO has no drive letter.' }
        $dl = "$($vol.DriveLetter):"
        foreach ($cand in @("$dl\sources\install.wim", "$dl\sources\install.esd")) {
            if (Test-Path $cand) {
                return [pscustomobject]@{ WimPath = $cand; IsoPath = $SourcePath; Mounted = $true }
            }
        }
        Dismount-DiskImage -ImagePath $SourcePath -ErrorAction SilentlyContinue | Out-Null
        throw "No sources\install.wim or install.esd found inside ISO $SourcePath"
    }
    if ($ext -in @('.wim','.esd')) {
        return [pscustomobject]@{ WimPath = $SourcePath; IsoPath = $null; Mounted = $false }
    }
    throw "Unsupported Windows image format: $ext (expected .iso, .wim, or .esd)"
}

function Escape-XmlText {
    param([string]$Text)
    if ($null -eq $Text) { return '' }
    return [Security.SecurityElement]::Escape($Text)
}
