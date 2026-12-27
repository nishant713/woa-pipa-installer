# PipaPartition.ps1 - Automatic TWRP recovery download/boot and safe 4096-byte UFS GPT partitioning for pipa.
# Turns an unlocked Xiaomi Pad 6 (with no prior manual partitioning) into an esp + win ready GPT layout.

function Get-PipaRecoveryImage {
    param(
        [Parameter(Mandatory)][string]$OutDir,
        [string]$CustomImagePath = ''
    )
    if ($CustomImagePath -and (Test-Path -LiteralPath $CustomImagePath)) {
        $info = Test-PipaUefiImage -ImagePath $CustomImagePath
        Write-PipaLog "Using local recovery image: $($info.Path) ($($info.SizeMiB) MiB, MD5 $($info.Md5))" 'OK'
        return $info.Path
    }

    New-Item -ItemType Directory -Force $OutDir | Out-Null
    $cached = Join-Path $OutDir 'twrp-pipa.img'
    if ((Test-Path -LiteralPath $cached) -and ((Get-Item -LiteralPath $cached).Length -gt 16MB)) {
        $info = Test-PipaUefiImage -ImagePath $cached
        if ($info.IsAndroidImg) {
            Write-PipaLog "Using cached recovery image: $cached ($($info.SizeMiB) MiB, MD5 $($info.Md5))" 'OK'
            return $cached
        }
    }

    [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
    $headers = @{ 'User-Agent' = 'woa-pipa-installer' }
    $downloadUrl = $null
    $expectedSha = $null

    # 1. Prefer a verified recovery/twrp image attached to the latest woa-pipa-installer GitHub Release
    try {
        $rel = Invoke-RestMethod -Uri $script:PIPA_CONST.InstallerReleaseApi -Headers $headers -TimeoutSec 20
        $asset = @($rel.assets) | Where-Object { $_.name -match '(twrp|recovery|boot_partitions).*\.img$' } | Select-Object -First 1
        if ($asset) {
            $downloadUrl = $asset.browser_download_url
            if ($asset.PSObject.Properties['digest'] -and $asset.digest -match '^sha256:([0-9a-fA-F]{64})$') {
                $expectedSha = $Matches[1].ToLowerInvariant()
            }
            Write-PipaLog "Found verified recovery asset in GitHub Releases ($($rel.tag_name)): $($asset.name)" 'INFO'
        }
    } catch {}

    # 2. Fall back to the pinned known-working v1.0.0 boot_partitions.img release asset
    if (-not $downloadUrl) {
        $downloadUrl = $script:PIPA_CONST.PipaTwrpFallbackUrl
        $expectedSha = $script:PIPA_CONST.PipaTwrpFallbackSha256
        Write-PipaLog 'Using pinned v1.0.0 boot_partitions.img recovery asset...' 'INFO'
    }
    Write-PipaLog 'Downloading pipa recovery image (temporary fastboot boot only - nothing flashed)...' 'STEP'

    Set-PipaProgress 15 'Downloading TWRP recovery image...'
    $tmpPath = "$cached.part"
    try {
        Invoke-WebRequest -Uri $downloadUrl -OutFile $tmpPath -Headers $headers -UseBasicParsing -TimeoutSec 300
        $info = Test-PipaUefiImage -ImagePath $tmpPath
        if (-not $info.IsAndroidImg) {
            throw 'Downloaded recovery image does not have a valid ANDROID! boot image header.'
        }
        if ($expectedSha -and ($info.Sha256 -ne $expectedSha)) {
            throw "Recovery SHA256 mismatch! Expected $expectedSha, got $($info.Sha256)."
        }
        Move-Item -LiteralPath $tmpPath -Destination $cached -Force
        Write-PipaLog "Recovery ready & verified: $cached ($($info.SizeMiB) MiB, SHA256 $($info.Sha256))" 'OK'
        Set-PipaProgress 100 'Recovery image ready'
        return $cached
    } finally {
        Remove-Item -LiteralPath $tmpPath -Force -ErrorAction SilentlyContinue
    }
}

function Enter-PipaTwrpRecovery {
    param(
        [Parameter(Mandatory)][string]$AdbPath,
        [Parameter(Mandatory)][string]$FastbootPath,
        [Parameter(Mandatory)][string]$RecoveryOutDir,
        [string]$CustomRecoveryPath = '',
        [int]$WaitSeconds = 120
    )
    $st = (Invoke-NativeCapture -FilePath $AdbPath -Arguments @('get-state') -TimeoutSeconds 8).StdOut.Trim()
    if ($st -match 'recovery') {
        Write-PipaLog 'Tablet is already in recovery mode.' 'OK'
        return
    }

    $recImg = Get-PipaRecoveryImage -OutDir $RecoveryOutDir -CustomImagePath $CustomRecoveryPath
    $fb = Wait-ForFastboot -FastbootPath $FastbootPath -AdbPath $AdbPath -TimeoutSeconds 180
    if (-not $fb.IsPipa) {
        throw "Connected fastboot device is '$($fb.Product)', NOT 'pipa'!"
    }
    if (-not $fb.Unlocked) {
        throw "Bootloader is NOT unlocked (unlocked=$($fb.UnlockedRaw)). Unlock the bootloader first."
    }

    Write-PipaLog "Temporarily booting recovery via: fastboot boot `"$recImg`" (boot_a/boot_b untouched)..." 'STEP'
    Set-PipaProgress 40 'Booting TWRP recovery...'
    $res = Invoke-NativeCapture -FilePath $FastbootPath -Arguments @('boot', $recImg) -TimeoutSeconds 60
    if ($res.ExitCode -ne 0) {
        throw "fastboot boot recovery failed: $($res.StdOut) $($res.StdErr)"
    }

    Write-PipaLog 'Waiting for TWRP adb recovery interface...' 'INFO'
    $deadline = (Get-Date).AddSeconds($WaitSeconds)
    while ((Get-Date) -lt $deadline) {
        Start-Sleep -Seconds 3
        $st = (Invoke-NativeCapture -FilePath $AdbPath -Arguments @('get-state') -TimeoutSeconds 8).StdOut.Trim()
        if ($st -match 'recovery') {
            Write-PipaLog 'TWRP recovery is online via adb.' 'OK'
            return
        }
    }
    throw 'Timed out waiting for TWRP adb recovery after fastboot boot. Try another pipa TWRP image via Browse...'
}

function Get-PipaSdaLayout {
    param([Parameter(Mandatory)][string]$AdbPath)
    $r = Invoke-NativeCapture -FilePath $AdbPath -Arguments @('shell', 'parted -ms /dev/block/sda unit s print') -TimeoutSeconds 20
    if ($r.ExitCode -ne 0 -or [string]::IsNullOrWhiteSpace($r.StdOut)) {
        throw "Failed to read /dev/block/sda partition table via parted: $($r.StdOut) $($r.StdErr)"
    }
    $lines = @($r.StdOut -split "`r?`n" | ForEach-Object { $_.Trim() } | Where-Object { $_ })
    $diskLine = $lines | Where-Object { $_ -like '/dev/block/sda:*' } | Select-Object -First 1
    if (-not $diskLine) { throw "Unexpected parted output (missing /dev/block/sda header): $($r.StdOut)" }

    $df = $diskLine -split ':'
    $totalSectors = [int64]($df[1] -replace 's$', '')
    $logSec = [int]$df[3]
    $phySec = [int]$df[4]
    if ($logSec -ne 4096) {
        throw "Expected 4096-byte logical sectors on pipa UFS LUN0 (/dev/block/sda), got $logSec. Aborting for safety."
    }

    $parts = @()
    foreach ($l in $lines) {
        if ($l -match '^(\d+):(\d+)s:(\d+)s:(\d+)s:([^:]*):([^:]*):([^;]*);?$') {
            $num = [int]$Matches[1]
            $start = [int64]$Matches[2]
            $end = [int64]$Matches[3]
            $sizeS = [int64]$Matches[4]
            $parts += [pscustomobject]@{
                Number     = $num
                Start      = $start
                End        = $end
                Sectors    = $sizeS
                SizeBytes  = $sizeS * $logSec
                FileSystem = $Matches[5]
                Name       = $Matches[6]
                Flags      = $Matches[7]
            }
        }
    }

    return [pscustomobject]@{
        TotalSectors = $totalSectors
        SectorSize   = $logSec
        PhysicalSize = $phySec
        SizeBytes    = $totalSectors * $logSec
        Partitions   = $parts
        RawOutput    = $r.StdOut
    }
}

function Invoke-PipaAutoPartition {
    param(
        [Parameter(Mandatory)][string]$AdbPath,
        [Parameter(Mandatory)][string]$BackupDir,
        [ValidateSet('Auto','WindowsOnly','DualBoot','Skip')][string]$Mode = 'Auto',
        [int]$DualBootWinGiB = 120
    )
    if ($Mode -eq 'Skip') {
        Write-PipaLog 'Auto-partitioning skipped by user.' 'INFO'
        return [pscustomobject]@{ Partitioned = $false; Mode = 'Skip' }
    }

    $st = (Invoke-NativeCapture -FilePath $AdbPath -Arguments @('get-state') -TimeoutSeconds 8).StdOut.Trim()
    if ($st -notmatch 'recovery') {
        throw "Auto-partitioning requires TWRP recovery mode via adb (got: '$st')."
    }

    # Verify parted and sgdisk are present in this recovery
    $toolChk = Invoke-NativeCapture -FilePath $AdbPath -Arguments @('shell', 'command -v parted && command -v sgdisk') -TimeoutSeconds 10
    if ($toolChk.ExitCode -ne 0) {
        throw 'This recovery is missing parted or sgdisk. Please use a full TWRP image for pipa.'
    }

    $layout = Get-PipaSdaLayout -AdbPath $AdbPath
    $parts = @($layout.Partitions)
    $existingEsp = $parts | Where-Object { $_.Name -ieq 'esp' -or $_.Flags -match '\besp\b' } | Select-Object -First 1
    $existingWin = $parts | Where-Object { $_.Name -ieq 'win' -or ($existingEsp -and $_.Number -ne $existingEsp.Number -and $_.SizeBytes -ge 24GB -and $_.Name -ine 'userdata' -and $_.Name -ine 'super') } | Select-Object -First 1

    Write-PipaLog ("Detected /dev/block/sda: {0:N2} GiB ({1} x {2} B sectors), {3} partition(s)" -f ($layout.SizeBytes / 1GB), $layout.TotalSectors, $layout.SectorSize, $parts.Count) 'INFO'

    if ($Mode -eq 'Auto' -and $existingEsp -and $existingWin) {
        Write-PipaLog ("Existing esp (p{0}, {1:N1} MiB) and win (p{2}, {3:N1} GiB) found - keeping existing partition layout." -f $existingEsp.Number, ($existingEsp.SizeBytes / 1MB), $existingWin.Number, ($existingWin.SizeBytes / 1GB)) 'OK'
        return [pscustomobject]@{ Partitioned = $false; Mode = 'Existing'; Layout = $layout }
    }

    # Back up GPT table BEFORE making any modification
    New-Item -ItemType Directory -Force $BackupDir | Out-Null
    $stamp = Get-Date -Format 'yyyyMMdd_HHmmss'
    $gptBak = Join-Path $BackupDir "sda_gpt_before_partition_$stamp.bak"
    Set-Content -Path (Join-Path $BackupDir "sda_parted_before_$stamp.txt") -Value $layout.RawOutput -Encoding UTF8
    $null = Invoke-NativeCapture -FilePath $AdbPath -Arguments @('shell', 'sgdisk --backup=/tmp/sda_gpt.bak /dev/block/sda') -TimeoutSeconds 15
    $pullRes = Invoke-NativeCapture -FilePath $AdbPath -Arguments @('pull', '/tmp/sda_gpt.bak', $gptBak) -TimeoutSeconds 15
    if ($pullRes.ExitCode -eq 0 -and (Test-Path $gptBak)) {
        Write-PipaLog "Saved GPT backup -> $gptBak" 'OK'
    } else {
        Write-PipaLog 'Warning: sgdisk GPT binary backup could not be pulled (text layout saved).' 'WARN'
    }

    # Locate the tail region we are allowed to touch: userdata, plus any trailing esp/win
    $userPart = $parts | Where-Object { $_.Name -ieq 'userdata' } | Select-Object -First 1
    $tailCandidates = @()
    if ($userPart) { $tailCandidates += $userPart }
    if ($existingEsp) { $tailCandidates += $existingEsp }
    if ($existingWin) { $tailCandidates += $existingWin }
    $tailCandidates = @($tailCandidates | Sort-Object Start -Unique)
    if ($tailCandidates.Count -eq 0) {
        throw 'Could not locate userdata (or existing esp/win) on /dev/block/sda. Aborting without modifying GPT.'
    }

    $regionStart = ($tailCandidates | Measure-Object -Property Start -Minimum).Minimum
    $regionEnd   = ($tailCandidates | Measure-Object -Property End -Maximum).Maximum
    $maxPartEnd  = ($parts | Measure-Object -Property End -Maximum).Maximum
    if ($regionEnd -lt $maxPartEnd) {
        throw "Found unexpected partition(s) after userdata/esp/win (regionEnd=$regionEnd < maxEnd=$maxPartEnd). Aborting safely."
    }

    # Ensure no protected Android partitions fall in our remove list
    $removeNums = @($tailCandidates | Sort-Object Number -Descending | ForEach-Object { $_.Number })
    foreach ($rn in $removeNums) {
        $rp = $parts | Where-Object { $_.Number -eq $rn }
        if ($rp.Name -notin @('userdata','esp','win')) {
            throw "Safety abort: refusing to remove partition p$rn ('$($rp.Name)')."
        }
    }

    # 1 MiB alignment on 4096-byte sectors = 256 sectors
    $align = [int64]256
    $espSectors = [int64]262144 # Exact 1 GiB (1073741824 B)
    $effectiveMode = if ($Mode -eq 'Auto') { 'WindowsOnly' } else { $Mode }

    # Round regionStart UP to 1 MiB boundary if needed, keep regionEnd within disk
    $rStart = [int64]([math]::Ceiling($regionStart / [double]$align) * $align)
    $rEnd   = $regionEnd
    $totalRegionBytes = ($rEnd - $rStart + 1) * $layout.SectorSize

    $cmds = New-Object System.Collections.Generic.List[string]
    $cmds.Add('setenforce 0 2>/dev/null || true')
    $cmds.Add('umount -l /data 2>/dev/null || true')
    $cmds.Add('umount -l /sdcard 2>/dev/null || true')
    $cmds.Add('sgdisk --resize-table 64 /dev/block/sda')
    foreach ($rn in $removeNums) {
        $cmds.Add("parted -s /dev/block/sda rm $rn")
    }

    $nextNum = ($parts | Where-Object { $removeNums -notcontains $_.Number } | Measure-Object -Property Number -Maximum).Maximum + 1
    if (-not $nextNum) { $nextNum = 34 }

    if ($effectiveMode -eq 'WindowsOnly') {
        $minNeedBytes = [int64]34GB
        if ($totalRegionBytes -lt $minNeedBytes) {
            throw ("Insufficient free space ({0:N1} GiB) for esp (1 GiB) + Windows (>= 33 GiB)." -f ($totalRegionBytes / 1GB))
        }
        $espStart = $rStart
        $espEnd   = $espStart + $espSectors - 1
        $winStart = $espEnd + 1
        $winEnd   = $rEnd
        $espNum   = $nextNum
        $winNum   = $nextNum + 1

        Write-PipaLog ("Creating Windows-Only layout: p{0} esp (1.0 GiB), p{1} win ({2:N1} GiB)" -f $espNum, $winNum, (($winEnd - $winStart + 1) * 4096 / 1GB)) 'STEP'
        $cmds.Add("parted -s /dev/block/sda mkpart esp fat32 ${espStart}s ${espEnd}s")
        $cmds.Add("parted -s /dev/block/sda mkpart win ntfs ${winStart}s ${winEnd}s")
        $cmds.Add("parted -s /dev/block/sda set $espNum esp on")
    } else {
        # DualBoot: keep Android userdata + create 1 GiB esp + DualBootWinGiB win
        $winSectors = [int64]$DualBootWinGiB * [int64]262144
        $minUserSectors = [int64]16 * [int64]262144   # 16 GiB minimum Android userdata
        $minWinSectors  = [int64]32 * [int64]262144   # 32 GiB minimum Windows
        if ($winSectors -lt $minWinSectors) { throw "Windows size for Dual Boot must be at least 32 GiB." }

        $espStartRaw = $rEnd + 1 - $winSectors - $espSectors
        $espStart = [int64]([math]::Floor($espStartRaw / [double]$align) * $align)
        $userEnd = $espStart - 1
        if (($userEnd - $rStart + 1) -lt $minUserSectors) {
            throw ("Requested {0} GiB for Windows leaves less than 16 GiB for Android userdata (total space: {1:N1} GiB)." -f $DualBootWinGiB, ($totalRegionBytes / 1GB))
        }
        $espEnd   = $espStart + $espSectors - 1
        $winStart = $espEnd + 1
        $winEnd   = $rEnd
        $uNum     = $nextNum
        $espNum   = $nextNum + 1
        $winNum   = $nextNum + 2

        Write-PipaLog ("Creating Dual-Boot layout: p{0} userdata ({1:N1} GiB), p{2} esp (1.0 GiB), p{3} win ({4:N1} GiB)" -f $uNum, (($userEnd - $rStart + 1) * 4096 / 1GB), $espNum, $winNum, (($winEnd - $winStart + 1) * 4096 / 1GB)) 'STEP'
        $cmds.Add("parted -s /dev/block/sda mkpart userdata ext4 ${rStart}s ${userEnd}s")
        $cmds.Add("parted -s /dev/block/sda mkpart esp fat32 ${espStart}s ${espEnd}s")
        $cmds.Add("parted -s /dev/block/sda mkpart win ntfs ${winStart}s ${winEnd}s")
        $cmds.Add("parted -s /dev/block/sda set $espNum esp on")
    }

    $cmds.Add('sync')
    $cmds.Add('partprobe /dev/block/sda 2>/dev/null || blockdev --rereadpt /dev/block/sda 2>/dev/null || true')

    $shellScript = $cmds -join '; '
    Write-PipaLog 'Applying GPT partition changes on /dev/block/sda...' 'STEP'
    Set-PipaProgress 50 'Partitioning tablet UFS storage...'
    $res = Invoke-NativeCapture -FilePath $AdbPath -Arguments @('shell', $shellScript) -TimeoutSeconds 60
    if ($res.ExitCode -ne 0) {
        Write-PipaLog "parted output: $($res.StdOut) $($res.StdErr)" 'ERROR'
        throw "Auto-partitioning failed (exit $($res.ExitCode)). GPT backup saved at $gptBak"
    }

    # Format resized Android userdata in DualBoot mode (best-effort)
    if ($effectiveMode -eq 'DualBoot') {
        Write-PipaLog 'Formatting resized Android userdata partition...' 'INFO'
        $null = Invoke-NativeCapture -FilePath $AdbPath -Arguments @('shell', 'twrp format data 2>/dev/null || true') -TimeoutSeconds 60
    }

    # Verify final GPT table
    $after = Get-PipaSdaLayout -AdbPath $AdbPath
    $newEsp = $after.Partitions | Where-Object { $_.Name -ieq 'esp' } | Select-Object -First 1
    $newWin = $after.Partitions | Where-Object { $_.Name -ieq 'win' } | Select-Object -First 1
    if (-not $newEsp -or -not $newWin) {
        throw "Post-partition verification failed: esp or win missing! GPT backup: $gptBak"
    }
    Set-Content -Path (Join-Path $BackupDir "sda_parted_after_$stamp.txt") -Value $after.RawOutput -Encoding UTF8
    Write-PipaLog ("Verified GPT: esp=p{0} ({1:N2} GiB), win=p{2} ({3:N2} GiB)" -f $newEsp.Number, ($newEsp.SizeBytes / 1GB), $newWin.Number, ($newWin.SizeBytes / 1GB)) 'OK'
    Set-PipaProgress 100 'Partitioning complete'

    return [pscustomobject]@{
        Partitioned = $true
        Mode        = $effectiveMode
        EspNumber   = $newEsp.Number
        WinNumber   = $newWin.Number
        Layout      = $after
        GptBackup   = $gptBak
    }
}
