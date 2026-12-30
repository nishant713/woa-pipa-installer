# PipaFirmware.ps1 - Firmware extraction, download (redistributable only), verification, and deployment.
# Extracts tablet-specific firmware from the user's OWN partitions or backups (no proprietary firmware redistributed).

function Initialize-PipaFatReader {
    if ('PipaFatReader' -as [type]) { return }
    Add-Type -TypeDefinition @'
using System;
using System.IO;
using System.Text;
using System.Collections.Generic;
using System.Text.RegularExpressions;

public static class PipaFatReader {
    static byte[] ReadAligned(Stream s, long off, int len) {
        if (off >= s.Length) return new byte[0];
        long a = (off / 4096) * 4096;
        int pad = (int)(off - a);
        long maxRead = s.Length - a;
        long want = ((long)pad + len + 4095) / 4096 * 4096;
        if (want > maxRead) want = maxRead;
        byte[] b = new byte[want];
        s.Position = a;
        int n = 0, r;
        while (n < b.Length && (r = s.Read(b, n, b.Length - n)) > 0) n += r;
        int copyLen = Math.Min(len, Math.Max(0, n - pad));
        byte[] o = new byte[copyLen];
        if (copyLen > 0) Array.Copy(b, pad, o, 0, copyLen);
        return o;
    }

    public static Dictionary<string, byte[]> FromImageFile(string path, string regexPattern) {
        using (var s = new FileStream(path, FileMode.Open, FileAccess.Read, FileShare.ReadWrite)) {
            return Parse(s, 0, regexPattern);
        }
    }

    public static Dictionary<string, byte[]> FromGptDisk(string diskDeviceId, string partName, string regexPattern) {
        using (var s = new FileStream(diskDeviceId, FileMode.Open, FileAccess.Read, FileShare.ReadWrite)) {
            var h = ReadAligned(s, 4096, 4096);
            if (h.Length < 92 || Encoding.ASCII.GetString(h, 0, 8) != "EFI PART") return null;
            long lba = BitConverter.ToInt64(h, 72);
            int n = BitConverter.ToInt32(h, 80);
            int es = BitConverter.ToInt32(h, 84);
            var t = ReadAligned(s, lba * 4096, n * es);
            for (int i = 0; i < n; i++) {
                if (i * es + 128 > t.Length) break;
                string nm = Encoding.Unicode.GetString(t, i * es + 56, 72).TrimEnd('\0');
                if (string.Equals(nm, partName, StringComparison.OrdinalIgnoreCase)) {
                    long startLba = BitConverter.ToInt64(t, i * es + 32);
                    return Parse(s, startLba * 4096, regexPattern);
                }
            }
            return null;
        }
    }

    static Dictionary<string, byte[]> Parse(Stream s, long p, string regexPattern) {
        var d = ReadAligned(s, p, 4096);
        if (d.Length < 512) return null;
        int bps = BitConverter.ToUInt16(d, 11);
        int spc = d[13];
        if (bps == 0 || spc == 0) return null;
        int res = BitConverter.ToUInt16(d, 14);
        int nf = d[16];
        int rootn = BitConverter.ToUInt16(d, 17);
        long tot = BitConverter.ToUInt16(d, 19);
        if (tot == 0) tot = BitConverter.ToUInt32(d, 32);
        long fsz = BitConverter.ToUInt16(d, 22);
        bool f32 = (fsz == 0);
        if (f32) fsz = BitConverter.ToUInt32(d, 36);
        if (fsz == 0 || tot == 0) return null;

        long root = ((long)res + (long)nf * fsz) * bps;
        long data = root + ((long)rootn * 32 + bps - 1) / bps * bps;
        long ncl = (tot - data / bps) / spc;
        int bits = f32 ? 32 : (ncl < 4085 ? 12 : 16);
        var fat = ReadAligned(s, p + (long)res * bps, (int)(fsz * bps));
        var files = new Dictionary<string, byte[]>(StringComparer.OrdinalIgnoreCase);
        var rx = new Regex(regexPattern, RegexOptions.IgnoreCase);

        Func<uint, byte[]> chain = c => {
            var m = new MemoryStream();
            int guard = 0;
            uint end = bits == 12 ? 0xFF8u : bits == 16 ? 0xFFF8u : 0x0FFFFFF8u;
            while (c >= 2 && c < end && guard++ < 300000) {
                var b = ReadAligned(s, p + data + (long)(c - 2) * spc * bps, spc * bps);
                m.Write(b, 0, b.Length);
                if (bits == 12) {
                    int idx = (int)(c * 3 / 2);
                    if (idx + 1 >= fat.Length) break;
                    int v = BitConverter.ToUInt16(fat, idx);
                    c = (uint)((c & 1) != 0 ? (v >> 4) : (v & 0xFFF));
                } else if (bits == 16) {
                    int idx = (int)c * 2;
                    if (idx + 1 >= fat.Length) break;
                    c = BitConverter.ToUInt16(fat, idx);
                } else {
                    int idx = (int)c * 4;
                    if (idx + 3 >= fat.Length) break;
                    c = BitConverter.ToUInt32(fat, idx) & 0x0FFFFFFFu;
                }
            }
            return m.ToArray();
        };

        Action<byte[], string, int> walk = null;
        walk = (dir, pre, depth) => {
            string lfn = "";
            for (int i = 0; i + 32 <= dir.Length && dir[i] != 0; i += 32) {
                if (dir[i] == 0xE5) { lfn = ""; continue; }
                if (dir[i + 11] == 0x0F) {
                    var u = new byte[26];
                    Array.Copy(dir, i + 1, u, 0, 10);
                    Array.Copy(dir, i + 14, u, 10, 12);
                    Array.Copy(dir, i + 28, u, 22, 4);
                    lfn = Encoding.Unicode.GetString(u).Split('\0')[0] + lfn;
                    continue;
                }
                string sn = Encoding.ASCII.GetString(dir, i, 8).TrimEnd();
                string ext = Encoding.ASCII.GetString(dir, i + 8, 3).TrimEnd();
                string nm = lfn != "" ? lfn : (sn + (ext != "" ? "." + ext : "")).ToLowerInvariant();
                lfn = "";
                if (nm == "." || nm == ".." || (dir[i + 11] & 8) != 0) continue;
                uint c = BitConverter.ToUInt16(dir, i + 26);
                if (bits == 32) c |= (uint)BitConverter.ToUInt16(dir, i + 20) << 16;
                if ((dir[i + 11] & 16) != 0) {
                    if (depth < 3) walk(chain(c), pre + nm + "/", depth + 1);
                } else if (rx.IsMatch(nm)) {
                    var all = chain(c);
                    uint fsize = BitConverter.ToUInt32(dir, i + 28);
                    int copyLen = (int)Math.Min(fsize, (uint)all.Length);
                    var f = new byte[copyLen];
                    Array.Copy(all, f, copyLen);
                    files[pre + nm] = f;
                }
            }
        };

        byte[] rootDir = f32 ? chain(BitConverter.ToUInt32(d, 44)) : ReadAligned(s, p + root, rootn * 32);
        walk(rootDir, "", 0);
        return files;
    }
}
'@
}

$script:PIPA_FW_REGEX = '^(adsp|slpi|venus)\.(mdt|b\d\d)$|^ht(btfw20\.tlv|nv20\.bin)$|^(amss20|m3|regdb)\.bin$'

function Export-FirmwareFromPartitionImages {
    param(
        [Parameter(Mandatory)][string]$OutDir,
        [string]$BackupDir = '',
        [switch]$FromLocalDisk
    )
    Initialize-PipaFatReader
    New-Item -ItemType Directory -Force $OutDir | Out-Null
    $extracted = 0
    foreach ($part in @('modem_a', 'bluetooth_a')) {
        $files = $null
        if ($BackupDir) {
            $imgPath = Join-Path $BackupDir "$part.img"
            if (Test-Path -LiteralPath $imgPath) {
                Write-PipaLog "Reading FAT firmware from backup image $part.img..." 'INFO'
                $files = [PipaFatReader]::FromImageFile($imgPath, $script:PIPA_FW_REGEX)
            }
        }
        if (-not $files -and $FromLocalDisk) {
            foreach ($d in (Get-CimInstance Win32_DiskDrive)) {
                $files = [PipaFatReader]::FromGptDisk($d.DeviceID, $part, $script:PIPA_FW_REGEX)
                if ($files) { break }
            }
        }
        if (-not $files) {
            Write-PipaLog "Partition $part not found (skipping FAT extract)." 'WARN'
            continue
        }
        foreach ($k in $files.Keys) {
            $name = Split-Path $k -Leaf
            $dest = Join-Path $OutDir $name
            [IO.File]::WriteAllBytes($dest, $files[$k])
            $extracted++
            Write-PipaLog ("  {0}: {1} ({2:N0} bytes)" -f $part, $name, $files[$k].Length) 'INFO'
        }
    }
    Write-PipaLog "Extracted $extracted firmware files from modem_a/bluetooth_a -> $OutDir" $(if ($extracted -gt 0) { 'OK' } else { 'WARN' })
    return $extracted
}

function Export-VendorFirmwareViaAdb {
    param(
        [Parameter(Mandatory)][string]$AdbPath,
        [Parameter(Mandatory)][string]$OutDir
    )
    New-Item -ItemType Directory -Force $OutDir | Out-Null
    $st = (Invoke-NativeCapture -FilePath $AdbPath -Arguments @('get-state')).StdOut.Trim()
    if ($st -notmatch 'device|recovery') {
        Write-PipaLog "No adb device connected for /vendor/firmware pull (state: '$st')." 'WARN'
        return 0
    }
    Write-PipaLog "Pulling pipa vendor firmware & persist sensors via adb ($st)..." 'STEP'

    $pulled = 0
    # Best-effort vendor mount in TWRP
    if ($st -eq 'recovery') {
        $null = Invoke-NativeCapture -FilePath $AdbPath -Arguments @('shell', 'mount /vendor 2>/dev/null; mount -o ro /dev/block/by-name/persist /mnt/vendor/persist 2>/dev/null || mount -o ro /dev/block/by-name/persist /persist 2>/dev/null || true') -TimeoutSeconds 15
    }

    $vendorFiles = @(
        '/vendor/firmware/a650_zap.elf',
        '/vendor/firmware/a650_zap.mdt',
        '/vendor/firmware/a650_zap.b00',
        '/vendor/firmware/a650_zap.b01',
        '/vendor/firmware/a650_zap.b02',
        '/vendor/firmware/aw88230_2113_pipa.bin',
        '/vendor/firmware/bd_pipa255.elf',
        '/vendor/firmware_mnt/image/bd_pipa255.elf',
        '/vendor/firmware/qca6390/bd_pipa255.elf'
    )
    foreach ($vf in $vendorFiles) {
        $chk = Invoke-NativeCapture -FilePath $AdbPath -Arguments @('shell', "test -r '$vf' && echo YES") -TimeoutSeconds 8
        if ($chk.StdOut.Trim() -eq 'YES') {
            $leaf = Split-Path $vf -Leaf
            $dest = Join-Path $OutDir $leaf
            $r = Invoke-NativeCapture -FilePath $AdbPath -Arguments @('pull', $vf, $dest) -TimeoutSeconds 30
            if ($r.ExitCode -eq 0 -and (Test-Path $dest)) {
                $pulled++
                Write-PipaLog "  pulled $vf -> $leaf" 'OK'
            }
        }
    }

    # Pull persist sensor registry (read-only copy)
    $persistDest = Join-Path $OutDir 'persist_sensors'
    foreach ($pSrc in @('/mnt/vendor/persist/sensors', '/persist/sensors')) {
        $chk = Invoke-NativeCapture -FilePath $AdbPath -Arguments @('shell', "test -d '$pSrc' && echo YES") -TimeoutSeconds 8
        if ($chk.StdOut.Trim() -eq 'YES') {
            New-Item -ItemType Directory -Force $persistDest | Out-Null
            $r = Invoke-NativeCapture -FilePath $AdbPath -Arguments @('pull', "$pSrc/.", $persistDest) -TimeoutSeconds 45
            if ($r.ExitCode -eq 0) {
                $pulled++
                Write-PipaLog "  pulled sensor registry from $pSrc -> persist_sensors\" 'OK'
                break
            } else {
                Write-PipaLog "  could not pull $pSrc (may require root or TWRP mount): $($r.StdErr.Trim())" 'WARN'
            }
        }
    }

    if ($pulled -eq 0) {
        Write-PipaLog 'No files could be pulled from /vendor/firmware or persist (Android may restrict non-root reads). You can select a local firmware folder manually.' 'WARN'
    }
    return $pulled
}

function Get-RedistributableGpuFirmware {
    param([Parameter(Mandatory)][string]$OutDir)
    New-Item -ItemType Directory -Force $OutDir | Out-Null
    [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
    $ok = 0
    foreach ($name in @('a650_gmu.bin', 'a650_sqe.fw')) {
        $dest = Join-Path $OutDir $name
        if ((Test-Path $dest) -and ((Get-Item $dest).Length -gt 0)) {
            Write-PipaLog "  $name already present ($((Get-Item $dest).Length) bytes)" 'INFO'
            $ok++
            continue
        }
        $url = "$($script:PIPA_CONST.LinuxFwBaseUrl)/$name"
        Write-PipaLog "Downloading redistributable $name from linux-firmware..." 'INFO'
        try {
            Invoke-WebRequest -Uri $url -OutFile $dest -UseBasicParsing -TimeoutSec 60
            Write-PipaLog "  downloaded $name ($((Get-Item $dest).Length) bytes)" 'OK'
            $ok++
        } catch {
            Write-PipaLog "  failed to download $name : $_" 'WARN'
        }
    }
    # Touch, amplifier and GPU zap files: downloaded from the pipa-mainline project at a pinned commit, never re-hosted.
    # Files taken from the tablet itself are kept.
    $pmBase = 'https://raw.githubusercontent.com/pipa-mainline/xiaomi-pipa-firmware/842d35beffeda8c6d1b0e611b335543bf0e6b41e/lib/firmware'
    $pmOk = 0
    $pmFiles = @(
        @{ Path = 'novatek/nt36532_csot.bin'; Name = 'nt36532_csot.bin'; Sha256 = '7a3f069a9a83b6b5b557a9f70e06037d9fb4c170070681016afed6c7f6df1a5b' },
        @{ Path = 'novatek/nt36532_tianma.bin'; Name = 'nt36532_tianma.bin'; Sha256 = 'c3387b6a4698cefc8bf2266e50426b3d4a1a9e8aa67a599624c18a81de33e7c8' },
        @{ Path = 'awinic/aw88230_2113_pipa.bin'; Name = 'aw88230_2113_pipa.bin'; Sha256 = 'febde0109888bd6fc66823e731001761956f03832162dc0c407ba28131e7fac3' },
        @{ Path = 'sm8250/xiaomi/pipa/a650_zap.mbn'; Name = 'a650_zap.elf'; Sha256 = '5747e9d63a06703b9875347ffd1d01eff97d8353715ecdd613d6be8c76111813' }
    )
    foreach ($f in $pmFiles) {
        $dest = Join-Path $OutDir $f.Name
        if ((Test-Path -LiteralPath $dest) -and ((Get-Item -LiteralPath $dest).Length -gt 0)) { $pmOk++; continue }
        $part = "$dest.part"
        try {
            Invoke-WebRequest -Uri "$pmBase/$($f.Path)" -OutFile $part -UseBasicParsing -TimeoutSec 60
            $got = (Get-FileHash -Algorithm SHA256 -LiteralPath $part).Hash
            if ($got -ne $f.Sha256) { throw "checksum mismatch ($got)" }
            Move-Item -LiteralPath $part -Destination $dest -Force
            Write-PipaLog "  downloaded $($f.Name) (checksum OK)" 'OK'
            $pmOk++
        } catch {
            Write-PipaLog "  failed to download $($f.Name): $_" 'WARN'
        }
    }
    return (($ok -eq 2) -and ($pmOk -eq $pmFiles.Count))
}

function Test-PipaFirmwareSet {
    param([Parameter(Mandatory)][string]$FirmwareDir)
    $checks = @(
        @{ Name = 'GPU GMU (a650_gmu.bin)';       File = 'a650_gmu.bin';       RequiredFor = 'Adreno 650 GPU' },
        @{ Name = 'GPU SQE (a650_sqe.fw)';        File = 'a650_sqe.fw';        RequiredFor = 'Adreno 650 GPU' },
        @{ Name = 'GPU Zap (a650_zap.elf)';       File = 'a650_zap.elf';       RequiredFor = 'Adreno 650 GPU' },
        @{ Name = 'Touch panel (nt36532_csot.bin)';   File = 'nt36532_csot.bin';   RequiredFor = 'Touch (CSOT panel)' },
        @{ Name = 'Touch panel (nt36532_tianma.bin)'; File = 'nt36532_tianma.bin'; RequiredFor = 'Touch (Tianma panel)' },
        @{ Name = 'Bluetooth FW (htbtfw20.tlv)';  File = 'htbtfw20.tlv';       RequiredFor = 'Bluetooth' },
        @{ Name = 'Bluetooth NV (htnv20.bin)';    File = 'htnv20.bin';         RequiredFor = 'Bluetooth' },
        @{ Name = 'Venus Video (venus.mdt)';      File = 'venus.mdt';          RequiredFor = 'HW Video Decode' },
        @{ Name = 'SLPI Sensors (slpi.mdt)';      File = 'slpi.mdt';           RequiredFor = 'Auto-Rotate / ALS' },
        @{ Name = 'ADSP Audio (adsp.mdt)';        File = 'adsp.mdt';           RequiredFor = 'Speakers' },
        @{ Name = 'Amp Profile (aw88230_2113_pipa.bin)'; File = 'aw88230_2113_pipa.bin'; RequiredFor = 'Speakers' },
        @{ Name = 'Wi-Fi BDF (bd_pipa255.elf)';   File = 'bd_pipa255.elf';     RequiredFor = 'Wi-Fi WPA / Internet' },
        @{ Name = 'Persist Sensors Folder';       File = 'persist_sensors';    RequiredFor = 'Sensor Calibration' }
    )
    $rows = @()
    foreach ($c in $checks) {
        $p = Join-Path $FirmwareDir $c.File
        $exists = Test-Path -LiteralPath $p
        $rows += [pscustomobject]@{
            Name        = $c.Name
            File        = $c.File
            RequiredFor = $c.RequiredFor
            Present     = $exists
        }
    }
    return $rows
}

function Copy-MatchingFiles {
    param(
        [string]$SourceDir,
        [string]$Pattern,
        [string]$DestDir
    )
    if (-not (Test-Path -LiteralPath $SourceDir)) { return 0 }
    $items = @(Get-ChildItem -LiteralPath $SourceDir -File -ErrorAction SilentlyContinue | Where-Object { $_.Name -match $Pattern })
    if ($items.Count -eq 0) { return 0 }
    New-Item -ItemType Directory -Force $DestDir | Out-Null
    foreach ($it in $items) {
        Copy-Item -LiteralPath $it.FullName -Destination (Join-Path $DestDir $it.Name) -Force
    }
    return $items.Count
}

function Install-PipaWifiBdfOffline {
    param(
        [Parameter(Mandatory)][string]$WindowsRoot,
        [Parameter(Mandatory)][string]$BdfPath
    )
    $w = $WindowsRoot.TrimEnd('\')
    if (-not (Test-Path -LiteralPath $BdfPath)) {
        Write-PipaLog "Wi-Fi BDF not found at $BdfPath (skipping swap)." 'WARN'
        return 0
    }
    $driversDir = "$w\Windows\System32\drivers"
    $bkDir = "$w\pipa\bdf_backup"
    New-Item -ItemType Directory -Force $bkDir | Out-Null
    $srcMd5 = Get-FileMd5Lower -Path $BdfPath
    $count = 0
    foreach ($n in @('bdwlan.elf','bdwlan.e11','bdwlan.e12','bdwlan.e13','bdwlan.e14','bdwlan.e15','bdwlan.e16','bdwlan.e17','bdwlan.e18')) {
        $f = Join-Path $driversDir $n
        if (Test-Path -LiteralPath $f) {
            $bkFile = Join-Path $bkDir $n
            if (-not (Test-Path -LiteralPath $bkFile)) {
                Copy-Item -LiteralPath $f -Destination $bkFile -Force
            }
            $null = Invoke-NativeCapture -FilePath 'takeown.exe' -Arguments @('/f', $f) -TimeoutSeconds 15
            $null = Invoke-NativeCapture -FilePath 'icacls.exe' -Arguments @($f, '/grant', '*S-1-5-32-544:F') -TimeoutSeconds 15
            Copy-Item -LiteralPath $BdfPath -Destination $f -Force
            $count++
            Write-PipaLog "  swapped $n -> md5 $srcMd5" 'OK'
        }
    }
    if ($count -eq 0) {
        Write-PipaLog 'No existing bdwlan.* files found yet in System32\drivers (install Kona Wi-Fi driver first, then re-run Swap Wi-Fi BDF).' 'WARN'
    } else {
        Write-PipaLog "Swapped $count Wi-Fi board data files (backup in C:\pipa\bdf_backup on tablet)." 'OK'
    }
    return $count
}

function Deploy-PipaFirmwareOffline {
    param(
        [Parameter(Mandatory)][string]$WindowsRoot,
        [Parameter(Mandatory)][string]$FirmwareDir
    )
    $w = $WindowsRoot.TrimEnd('\')
    if (-not (Test-Path -LiteralPath $FirmwareDir)) {
        Write-PipaLog "Firmware directory not found: $FirmwareDir (skipping firmware copy)." 'WARN'
        return
    }
    Write-PipaLog "Deploying pipa firmware from $FirmwareDir to exact driver locations..." 'STEP'

    # 1. GPU -> C:\Windows\pipagpu\
    $n = Copy-MatchingFiles -SourceDir $FirmwareDir -Pattern '^(a650_gmu\.bin|a650_sqe\.fw|a650_zap\.(elf|mdt|b\d\d))$' -DestDir "$w\Windows\pipagpu"
    Write-PipaLog "  GPU firmware -> C:\Windows\pipagpu\ ($n files)" $(if ($n -ge 3) { 'OK' } else { 'WARN' })

    # 1b. Touch (loaded by nt36532spi.sys at every start; without it there is no touch)
    $n = Copy-MatchingFiles -SourceDir $FirmwareDir -Pattern '^nt36532_(csot|tianma)\.bin$' -DestDir "$w\Windows\System32\drivers"
    Write-PipaLog "  Touch firmware -> C:\Windows\System32\drivers\ ($n files)" $(if ($n -ge 2) { 'OK' } else { 'WARN' })

    # 2. Bluetooth -> C:\Windows\System32\drivers\
    $n = Copy-MatchingFiles -SourceDir $FirmwareDir -Pattern '^ht(btfw20\.tlv|nv20\.bin)$' -DestDir "$w\Windows\System32\drivers"
    Write-PipaLog "  Bluetooth firmware -> C:\Windows\System32\drivers\ ($n files)" $(if ($n -ge 2) { 'OK' } else { 'WARN' })

    # 3. Video decode (Venus) -> C:\Windows\System32\drivers\dby_venus\
    $n = Copy-MatchingFiles -SourceDir $FirmwareDir -Pattern '^venus\.(mdt|b\d\d)$' -DestDir "$w\Windows\System32\drivers\dby_venus"
    Write-PipaLog "  Venus video firmware -> C:\Windows\System32\drivers\dby_venus\ ($n files)" $(if ($n -ge 1) { 'OK' } else { 'WARN' })

    # 4. Sensors (SLPI) -> C:\Windows\System32\drivers\dby-sensors\ + persist_sensors\
    $n = Copy-MatchingFiles -SourceDir $FirmwareDir -Pattern '^slpi\.(mdt|b\d\d)$' -DestDir "$w\Windows\System32\drivers\dby-sensors"
    Write-PipaLog "  SLPI firmware -> C:\Windows\System32\drivers\dby-sensors\ ($n files)" $(if ($n -ge 1) { 'OK' } else { 'WARN' })
    $psSrc = Join-Path $FirmwareDir 'persist_sensors'
    if (Test-Path -LiteralPath $psSrc) {
        $psDst = "$w\Windows\System32\drivers\dby-sensors\persist_sensors"
        New-Item -ItemType Directory -Force $psDst | Out-Null
        Copy-Item -Path "$psSrc\*" -Destination $psDst -Recurse -Force
        Write-PipaLog '  Sensor registry -> C:\Windows\System32\drivers\dby-sensors\persist_sensors\' 'OK'
    } else {
        Write-PipaLog '  persist_sensors folder missing (sensors will need calibration files copied later).' 'WARN'
    }

    # 5. Speakers (ADSP + AW88261 profile) -> C:\Windows\System32\drivers\pipa-audio\
    $n = Copy-MatchingFiles -SourceDir $FirmwareDir -Pattern '^(adsp\.(mdt|b\d\d)|aw88230_2113_pipa\.bin)$' -DestDir "$w\Windows\System32\drivers\pipa-audio"
    Write-PipaLog "  Audio firmware -> C:\Windows\System32\drivers\pipa-audio\ ($n files)" $(if ($n -ge 1) { 'OK' } else { 'WARN' })

    # 6. Wi-Fi board data -> swap bdwlan.* (with backup)
    $bdf = Join-Path $FirmwareDir 'bd_pipa255.elf'
    if (Test-Path -LiteralPath $bdf) {
        $null = Install-PipaWifiBdfOffline -WindowsRoot $w -BdfPath $bdf
    } else {
        Write-PipaLog '  bd_pipa255.elf missing (Wi-Fi WPA/internet requires pipa''s own BDF).' 'WARN'
    }
}
