<#
.SYNOPSIS
    Canonical offline Windows 11 ARM64 driver installer for Xiaomi Pad 6 (pipa).
    Modeled after Xiaomi Pad 5 (nabu)'s declarative definition + offline DISM flow.

.EXAMPLE
    .\Install-Drivers.ps1 -Windows F: -Esp S: -Firmware C:\pipa-work\firmware

.EXAMPLE
    .\Install-Drivers.ps1 -Windows F: -CoreOnly
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$Windows,
    [string]$Esp = '',
    [string]$Firmware = '',
    [string]$KonaBsp = '',
    [string]$DriverPack = '',
    [string]$ExtraDrivers = '',
    [string]$WorkDir = 'C:\pipa-work',
    [switch]$CoreOnly,
    [switch]$MinimalKona,
    [switch]$SkipSmmu,
    [switch]$SkipReg,
    [switch]$EnableKdnet
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

$Root = $PSScriptRoot
$CoreDir = Join-Path $Root 'core'
$DefDir  = Join-Path $Root 'definitions\Desktop\ARM64'

. (Join-Path $CoreDir 'PipaCommon.ps1')
. (Join-Path $CoreDir 'PipaFirmware.ps1')
. (Join-Path $CoreDir 'PipaSmmu.ps1')
. (Join-Path $CoreDir 'PipaDeploy.ps1')

if (-not (Test-IsAdmin)) {
    throw 'Administrator privileges are required. Run PowerShell as Administrator.'
}

$w = $Windows.TrimEnd('\')
if ($w -notmatch '^[A-Za-z]:$') {
    throw "Specify a drive letter like F: (got '$Windows')."
}
if ($w -ieq $env:SystemDrive) {
    throw "Refusing to modify this PC's own Windows drive ($w)."
}
if (-not (Test-Path -LiteralPath "$w\Windows\System32\config\SYSTEM")) {
    throw "No offline Windows installation found at $w\Windows."
}

New-Item -ItemType Directory -Force (Join-Path $WorkDir 'logs') | Out-Null
$logFile = Join-Path $WorkDir ("logs\install-drivers-{0}.log" -f (Get-Date -Format 'yyyyMMdd-HHmmss'))
$script:PipaLogFile = $logFile
Start-Transcript -Path $logFile -Append | Out-Null

try {
    # Load lockstep release-manifest.json if present
    $manifestPath = Join-Path $Root 'release-manifest.json'
    $manifest = $null
    if (Test-Path -LiteralPath $manifestPath) {
        $manifest = Get-Content -LiteralPath $manifestPath -Raw -Encoding UTF8 | ConvertFrom-Json
        Write-PipaLog "Loaded release-manifest.json: tag=$($manifest.release_tag) targetBuild=$($manifest.tested_windows_build) kona=$($manifest.kona_bsp.commit.Substring(0,8))" 'STEP'
        if ($manifest.kona_bsp.zip_url) { $script:PIPA_CONST.KonaBspZipUrl = $manifest.kona_bsp.zip_url }
        if ($manifest.pipagpu.sha256)   { $script:PIPA_CONST.PipaGpuFallbackSha256 = $manifest.pipagpu.sha256 }
    }

    # Warn if target Windows build differs from tested build (22621)
    $swHive = "$w\Windows\System32\config\SOFTWARE"
    if (Test-Path -LiteralPath $swHive) {
        $ldSw = Invoke-NativeCapture -FilePath 'reg.exe' -Arguments @('load', 'HKLM\PIPA_CHK', $swHive) -TimeoutSeconds 30
        if ($ldSw.ExitCode -eq 0) {
            try {
                $q = Invoke-NativeCapture -FilePath 'reg.exe' -Arguments @('query', 'HKLM\PIPA_CHK\Microsoft\Windows NT\CurrentVersion', '/v', 'CurrentBuildNumber') -TimeoutSeconds 15
                if ($q.StdOut -match 'CurrentBuildNumber\s+REG_SZ\s+(\d+)') {
                    $bld = $Matches[1]
                    $want = if ($manifest -and $manifest.tested_windows_build) { [string]$manifest.tested_windows_build } else { '22621' }
                    if ($bld -ne $want) {
                        Write-PipaLog "Target Windows build is $bld (tested baseline is $want). Continuing, but issues may differ." 'WARN'
                    } else {
                        Write-PipaLog "Verified target Windows build: $bld (matches baseline)." 'OK'
                    }
                }
            } finally {
                [gc]::Collect(); Start-Sleep -Seconds 1
                $null = Invoke-NativeCapture -FilePath 'reg.exe' -Arguments @('unload', 'HKLM\PIPA_CHK') -TimeoutSeconds 30
            }
        }
    }

    # 1. Resolve pinned Kona BSP Drivers folder
    if (-not $KonaBsp) {
        $cachedKona = Join-Path $WorkDir 'windows_silicon_qcom_kona\Drivers'
        if (Test-Path -LiteralPath $cachedKona) {
            $KonaBsp = $cachedKona
            Write-PipaLog "Using cached Kona BSP: $KonaBsp" 'INFO'
        } else {
            Write-PipaLog 'Downloading pinned WOA-Project Kona BSP commit...' 'STEP'
            $KonaBsp = Install-KonaBspFromGitHub -DestParentDir $WorkDir
        }
    }
    if (-not (Test-Path -LiteralPath $KonaBsp)) {
        throw "Kona BSP Drivers folder not found: $KonaBsp"
    }

    # 2. Resolve driverpack folder
    if (-not $DriverPack) {
        $localDp = Join-Path $Root 'driverpack'
        $cachedDp = Join-Path $WorkDir 'driverpack'
        if (Test-Path -LiteralPath (Join-Path $localDp 'inf')) {
            $DriverPack = $localDp
        } elseif (Test-Path -LiteralPath (Join-Path $cachedDp 'inf')) {
            $DriverPack = $cachedDp
        } else {
            Write-PipaLog 'Downloading verified pipa-driverpack release asset...' 'STEP'
            $DriverPack = Install-PipaDriverPackFromRelease -DestDir $cachedDp
        }
    }
    if (-not (Test-Path -LiteralPath (Join-Path $DriverPack 'inf'))) {
        throw "Invalid driverpack folder (missing inf\): $DriverPack"
    }

    # 3. Backup offline registry snapshot before modifications
    $null = Save-PipaRegistrySnapshot -WindowsRoot $w -BackupRoot $WorkDir

    # 4. Install Kona BSP drivers from declarative definition
    $konaDef = Join-Path $DefDir $(if ($MinimalKona) { 'kona_base.txt' } else { 'kona_full.txt' })
    if (-not (Test-Path -LiteralPath $konaDef)) {
        $konaDef = Join-Path $CoreDir $(if ($MinimalKona) { 'batch_base.txt' } else { 'batch_full.txt' })
    }
    Install-PipaKonaBaseDrivers -WindowsRoot $w -KonaBspDriversDir $KonaBsp -BatchFile $konaDef

    # 5. Boot-start signed pipagpu.sys + locally patched qcsmmu8250 (OFFI[5]=0xFF + skip-0xFF guard)
    if (-not $SkipSmmu) {
        Install-PipaPatchedQcSmmuOffline -WindowsRoot $w -KonaBspDriversDir $KonaBsp -WorkDir $WorkDir
    } else {
        Write-PipaLog 'Skipped pipagpu.sys / qcsmmu8250 (-SkipSmmu).' 'WARN'
    }

    # 6. Optional extra drivers (e.g. qcpep8250)
    if ($ExtraDrivers) {
        Add-PipaDriversOffline -WindowsRoot $w -DriverDir $ExtraDrivers -Label 'Extra drivers'
    }

    # 7. Install driverpack using declarative core + optional definitions
    function Install-FromDefinition {
        param([string]$DefPath, [string]$GroupLabel)
        if (-not (Test-Path -LiteralPath $DefPath)) {
            Write-PipaLog "Definition not found: $DefPath" 'WARN'
            return
        }
        Write-PipaLog "Installing $GroupLabel from $(Split-Path $DefPath -Leaf)..." 'STEP'
        $lines = @(Get-Content -LiteralPath $DefPath | Where-Object { $_ -and -not $_.Trim().StartsWith('#') })
        $regFiles = New-Object System.Collections.Generic.List[string]
        foreach ($raw in $lines) {
            $entry = $raw.Trim()
            if ($entry -notmatch '^(inf|sys|app):(.+)$') { continue }
            $kind = $Matches[1].ToLowerInvariant()
            $rel  = $Matches[2].Trim()
            if ($kind -eq 'inf') {
                $dir = Join-Path $DriverPack $rel
                Add-PipaDriversOffline -WindowsRoot $w -DriverDir $dir -Label "$GroupLabel ($rel)"
            } elseif ($kind -eq 'sys') {
                $sysFile = Join-Path $DriverPack "$rel.sys"
                $regFile = Join-Path $DriverPack "$rel.reg"
                if (Test-Path -LiteralPath $sysFile) {
                    Copy-Item -LiteralPath $sysFile -Destination "$w\Windows\System32\drivers\" -Force
                    Write-PipaLog "  copied $(Split-Path $sysFile -Leaf) -> System32\drivers\" 'OK'
                } else {
                    Write-PipaLog "  missing $sysFile" 'WARN'
                }
                if (Test-Path -LiteralPath $regFile) {
                    $regFiles.Add($regFile)
                }
            } elseif ($kind -eq 'app') {
                $srcApp = Join-Path $DriverPack $rel
                if (Test-Path -LiteralPath $srcApp) {
                    Copy-Item -LiteralPath $srcApp -Destination "$w\Windows\System32\" -Force
                    Write-PipaLog "  copied $(Split-Path $srcApp -Leaf) -> System32\" 'OK'
                }
            }
        }
        if ($regFiles.Count -gt 0) {
            $ld = Invoke-NativeCapture -FilePath 'reg.exe' -Arguments @('load', 'HKLM\PIPAOFF', "$w\Windows\System32\config\SYSTEM") -TimeoutSeconds 30
            if ($ld.ExitCode -ne 0) { throw "reg load HKLM\PIPAOFF failed: $($ld.StdErr)" }
            try {
                foreach ($rf in $regFiles) {
                    $im = Invoke-NativeCapture -FilePath 'reg.exe' -Arguments @('import', $rf) -TimeoutSeconds 30
                    if ($im.ExitCode -ne 0) {
                        throw "reg import $(Split-Path $rf -Leaf) failed ($($im.ExitCode)): $($im.StdErr)"
                    }
                    Write-PipaLog "  imported $(Split-Path $rf -Leaf)" 'OK'
                }
            } finally {
                [gc]::Collect(); Start-Sleep -Seconds 2
                $null = Invoke-NativeCapture -FilePath 'reg.exe' -Arguments @('unload', 'HKLM\PIPAOFF') -TimeoutSeconds 30
            }
        }
    }

    Install-FromDefinition -DefPath (Join-Path $DefDir 'pipa_core.txt') -GroupLabel 'pipa core drivers'
    if (-not $CoreOnly) {
        Install-FromDefinition -DefPath (Join-Path $DefDir 'pipa_optional.txt') -GroupLabel 'pipa optional drivers'
    } else {
        Write-PipaLog 'Skipped optional/experimental drivers (-CoreOnly).' 'INFO'
    }

    # Copy firstboot helpers + cert + virtual camera setup
    New-Item -ItemType Directory -Force "$w\pipa" | Out-Null
    foreach ($f in @(
        (Join-Path $DriverPack 'app\pipavcam_setup.exe'),
        (Join-Path $DriverPack 'pipa-test.cer'),
        (Join-Path $DriverPack 'firstboot\firstboot.ps1')
    )) {
        if (Test-Path -LiteralPath $f) {
            Copy-Item -LiteralPath $f -Destination "$w\pipa\" -Force
        }
    }
    Write-PipaLog 'Copied firstboot.ps1, pipa-test.cer, and pipavcam_setup.exe -> C:\pipa\.' 'OK'
    foreach ($sub in @('svc', 'usb')) {
        $subSrc = Join-Path $DriverPack "app\$sub"
        if (Test-Path -LiteralPath $subSrc) {
            Copy-Item -LiteralPath $subSrc -Destination (Join-Path "$w\pipa" $sub) -Recurse -Force
            Write-PipaLog "Staged app\$sub -> C:\pipa\$sub\ (set up by firstboot.ps1)." 'OK'
        }
    }

    # 8. Optional offline base registry + firmware + BCD
    if (-not $SkipReg) {
        Set-PipaOfflineBaseRegistry -WindowsRoot $w
    }
    if ($Firmware) {
        Deploy-PipaFirmwareOffline -WindowsRoot $w -FirmwareDir $Firmware
    } else {
        Write-PipaLog 'No -Firmware folder specified. Deploy your tablet firmware before first boot (see guide\INSTALL.md).' 'WARN'
    }
    if ($Esp) {
        Set-PipaBootFiles -WindowsRoot $w -EspRoot $Esp -EnableKdnet ([bool]$EnableKdnet)
    }

    Write-PipaLog "Done! Log saved to $logFile" 'OK'
    Write-PipaLog 'Next: boot Mu-pipa.img, run C:\pipa\firstboot.ps1 as Administrator on the tablet, and restart once.' 'OK'
} finally {
    Stop-Transcript | Out-Null
}
