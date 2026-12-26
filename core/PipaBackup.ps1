# PipaBackup.ps1 - Read-only partition table dump and MD5-verified backup for pipa.
# Mirrors woa-pipa phase0b_verify.ps1 with structured logging and progress reporting.

function Invoke-PipaPartitionBackup {
    param(
        [Parameter(Mandatory)][string]$AdbPath,
        [Parameter(Mandatory)][string]$BackupDir,
        [int64]$MaxPartitionBytes = 536870912, # 512 MiB (includes modem_a/b)
        [switch]$ForceRedump
    )
    Write-PipaLog 'Starting read-only partition backup (<= 512 MiB partitions, MD5 verified)...' 'STEP'
    Set-PipaProgress 2 'Checking adb recovery connection...'
    $st = (Invoke-NativeCapture -FilePath $AdbPath -Arguments @('get-state')).StdOut.Trim()
    if ($st -notmatch 'recovery') {
        throw "Partition backup requires TWRP recovery mode via adb (got: '$st'). Boot TWRP first."
    }
    New-Item -ItemType Directory -Force $BackupDir | Out-Null

    # Dump partition tables for all UFS LUNs (sda..sdf)
    $tablesFile = Join-Path $BackupDir 'partition_tables.txt'
    $tablesOut = New-Object System.Text.StringBuilder
    foreach ($l in @('a','b','c','d','e','f')) {
        [void]$tablesOut.AppendLine("### LUN sd$l")
        $r = Invoke-NativeCapture -FilePath $AdbPath -Arguments @('shell', "sgdisk --print /dev/block/sd$l 2>&1; echo ---; parted -s /dev/block/sd$l unit s print 2>&1") -TimeoutSeconds 20
        [void]$tablesOut.AppendLine($r.StdOut)
    }
    Set-Content -Path $tablesFile -Value $tablesOut.ToString() -Encoding UTF8
    Write-PipaLog "Saved partition tables -> $tablesFile" 'OK'

    # List partitions with 64-bit-safe sizes computed on PC
    $rawRes = Invoke-NativeCapture -FilePath $AdbPath -Arguments @(
        'shell',
        'cd /dev/block/by-name && for p in *; do d=$(readlink -f $p); n=${d##*/}; echo "$p $n $(cat /sys/class/block/$n/size) $(cat /sys/class/block/$n/partition 2>/dev/null)"; done'
    ) -TimeoutSeconds 20
    if ($rawRes.ExitCode -ne 0) { throw "Failed to enumerate partitions: $($rawRes.StdErr)" }

    $parts = @()
    foreach ($line in ($rawRes.StdOut -split "`r?`n")) {
        $f = $line.Trim() -split '\s+'
        if ($f.Count -lt 4) { continue }
        try {
            $sz = ([int64]$f[2]) * 512
            $parts += [pscustomobject]@{ Name = $f[0]; Dev = $f[1]; Size = $sz }
        } catch {}
    }
    $parts | ForEach-Object { "{0} {1} {2}" -f $_.Name, $_.Dev, $_.Size } |
        Set-Content -Path (Join-Path $BackupDir 'partition_list_64bit.txt') -Encoding UTF8

    $skip = @('userdata','esp','win','super','cache','metadata','sda34','sda35','cust')
    $targets = @($parts | Where-Object { $skip -notcontains $_.Name -and $_.Size -gt 0 -and $_.Size -le $MaxPartitionBytes })
    if ($targets.Count -eq 0) { throw 'No partitions matched backup filter.' }

    $results = @()
    $mismatches = 0
    for ($i = 0; $i -lt $targets.Count; $i++) {
        $p = $targets[$i]
        $pct = 5 + [int](($i / [double]$targets.Count) * 90)
        Set-PipaProgress $pct "Backing up $($p.Name) ($([math]::Round($p.Size / 1MB, 1)) MiB) [$($i+1)/$($targets.Count)]"
        $out = Join-Path $BackupDir "$($p.Name).img"
        $needDump = $ForceRedump -or (-not (Test-Path $out)) -or ((Get-Item $out).Length -ne $p.Size)
        if ($needDump) {
            # Use cmd redirection so binary stdout streams cleanly without PowerShell string mangling
            $cmdLine = "`"`"$AdbPath`" exec-out `"dd if=/dev/block/$($p.Dev) bs=1048576 2>/dev/null`" > `"$out`"`""
            $proc = Start-Process -FilePath 'cmd.exe' -ArgumentList @('/c', $cmdLine) -NoNewWindow -Wait -PassThru
            if ($proc.ExitCode -ne 0) {
                Write-PipaLog "dd failed for $($p.Name) (exit $($proc.ExitCode))" 'WARN'
            }
        }
        $got = if (Test-Path $out) { (Get-Item $out).Length } else { 0 }
        $md5Res = Invoke-NativeCapture -FilePath $AdbPath -Arguments @('shell', "md5sum /dev/block/$($p.Dev)") -TimeoutSeconds 60
        $devMd5 = (($md5Res.StdOut.Trim()) -split '\s+')[0].ToLowerInvariant()
        $pcMd5  = if ($got -gt 0) { Get-FileMd5Lower -Path $out } else { '' }
        $ok = ($got -eq $p.Size) -and ($devMd5 -ne '') -and ($devMd5 -eq $pcMd5)
        if (-not $ok) { $mismatches++ }
        $status = if ($ok) { 'OK' } else { 'MISMATCH' }
        $row = "{0,-20} {1,-7} {2,11} {3,11} {4} {5}" -f $p.Name, $p.Dev, $p.Size, $got, $status, $pcMd5
        $results += $row
        Write-PipaLog $row $(if ($ok) { 'OK' } else { 'ERROR' })
    }

    $results | Set-Content -Path (Join-Path $BackupDir 'backup_results.txt') -Encoding UTF8
    Set-PipaProgress 100 "Backup finished: $($targets.Count) partitions, $mismatches mismatches"
    if ($mismatches -gt 0) {
        Write-PipaLog "Backup completed with $mismatches MISMATCH(ES)! Do NOT proceed to formatting until resolved." 'ERROR'
    } else {
        Write-PipaLog "All $($targets.Count) critical partitions backed up and MD5-verified in $BackupDir" 'OK'
    }
    return [pscustomobject]@{
        BackupDir  = $BackupDir
        Total      = $targets.Count
        Mismatches = $mismatches
        Results    = $results
    }
}
