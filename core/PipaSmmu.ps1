# PipaSmmu.ps1 - Clean-install GPU SMMU setup for Xiaomi Pad 6 (pipa).
# Pure stock Windows PowerShell 5.1 (zero Python dependency).
#
# Why this exists (zero proprietary binary redistribution):
#   1. Installs open-source boot-start pipagpu.sys (Group="Base", Start=0) so the Adreno CX
#      domain, GPUCC clocks, and SMMU clock vote are enabled before qcsmmu8250 starts.
#   2. Locally patches the user's downloaded WOA-Project Kona BSP SOC\SMMU:
#        - qcsmmu8250.inf: Parameters\1\OFFI byte 5: 0x06 -> 0xFF (avoids 0x3DA6008 hang).
#        - qcsmmu8250.sys: guards SetPrrBase (0x12ec0) and WriteImplDef1 (0x11ff8) to return
#          early when ctx->OFFI[5] == 0xFF (avoids 0xBE bugcheck on 0x3DFF008).
#        - Strips stale Authenticode trailer and recomputes OptionalHeader.CheckSum.
#   3. Injects ONLY the patched copy via DISM /ForceUnsigned; never injects stock unpatched SMMU.

Set-StrictMode -Version Latest

function Get-PipaGpuHelperSys {
    param([Parameter(Mandatory)][string]$OutDir)
    New-Item -ItemType Directory -Force $OutDir | Out-Null
    $dest = Join-Path $OutDir 'pipagpu.sys'
    $apiUrl = 'https://api.github.com/repos/nishant713/woa-pipa-installer/releases/tags/pipagpu-v1.0.0'
    $dlUrl  = 'https://github.com/nishant713/woa-pipa-installer/releases/download/pipagpu-v1.0.0/pipagpu.sys'
    $expectedSha = '85498d784c12121d1de84945811590f8d0710fc230c8bd7adef7c9f9a7a4ce9c'

    try {
        [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
        $rel = Invoke-RestMethod -Uri $apiUrl -Headers @{ 'User-Agent' = 'woa-pipa-installer' } -TimeoutSec 30
        if ($rel -and $rel.assets) {
            $asset = @($rel.assets | Where-Object { $_.name -eq 'pipagpu.sys' }) | Select-Object -First 1
            if ($asset) {
                $dlUrl = $asset.browser_download_url
                if ($asset.PSObject.Properties['digest'] -and $asset.digest -match '^sha256:([0-9a-fA-F]{64})$') {
                    $expectedSha = $Matches[1].ToLowerInvariant()
                }
            }
            if (-not $expectedSha) {
                $shaAsset = @($rel.assets | Where-Object { $_.name -eq 'pipagpu.sys.sha256' }) | Select-Object -First 1
                if ($shaAsset) {
                    $shaTxt = (Invoke-WebRequest -Uri $shaAsset.browser_download_url -UseBasicParsing -TimeoutSec 20).Content
                    if ($shaTxt -match '([0-9a-fA-F]{64})') { $expectedSha = $Matches[1].ToLowerInvariant() }
                }
            }
        }
    } catch {
        Write-PipaLog "GitHub release lookup for pipagpu.sys failed ($($_.Exception.Message)); trying direct URL." 'WARN'
    }

    if ((Test-Path -LiteralPath $dest) -and $expectedSha) {
        $cur = (Get-FileHash -Algorithm SHA256 -LiteralPath $dest).Hash.ToLowerInvariant()
        if ($cur -eq $expectedSha) {
            Write-PipaLog "Cached pipagpu.sys verified ($cur)." 'OK'
            return $dest
        }
    }

    Write-PipaLog "Downloading open-source pipagpu.sys boot-start helper..." 'INFO'
    Invoke-WebRequest -Uri $dlUrl -OutFile $dest -UseBasicParsing -TimeoutSec 60
    $actualSha = (Get-FileHash -Algorithm SHA256 -LiteralPath $dest).Hash.ToLowerInvariant()
    if ($expectedSha -and $actualSha -ne $expectedSha) {
        Remove-Item -LiteralPath $dest -Force -ErrorAction SilentlyContinue
        throw "pipagpu.sys SHA256 mismatch! Expected $expectedSha, got $actualSha."
    }
    Write-PipaLog "pipagpu.sys ready ($actualSha)." 'OK'
    return $dest
}

function Install-PipaGpuHelperOffline {
    param(
        [Parameter(Mandatory)][string]$WindowsRoot,
        [Parameter(Mandatory)][string]$WorkDir
    )
    $w = $WindowsRoot.TrimEnd('\')
    if ($w -ieq $env:SystemDrive) { throw 'Refusing to modify this PC''s own Windows drive!' }
    $sysPath = Get-PipaGpuHelperSys -OutDir (Join-Path $WorkDir 'pipagpu')
    $drvDest = Join-Path $w 'Windows\System32\drivers\pipagpu.sys'
    Copy-Item -LiteralPath $sysPath -Destination $drvDest -Force

    $sysHive = Join-Path $w 'Windows\System32\config\SYSTEM'
    $ld = Invoke-NativeCapture -FilePath 'reg.exe' -Arguments @('load', 'HKLM\PIPA_GPU', $sysHive) -TimeoutSeconds 30
    if ($ld.ExitCode -ne 0) { throw "reg load HKLM\PIPA_GPU failed: $($ld.StdErr)" }
    try {
        $svc = 'HKLM\PIPA_GPU\ControlSet001\Services\pipagpu'
        $null = Invoke-NativeCapture -FilePath 'reg.exe' -Arguments @('add', $svc, '/v', 'Type', '/t', 'REG_DWORD', '/d', '1', '/f')
        $null = Invoke-NativeCapture -FilePath 'reg.exe' -Arguments @('add', $svc, '/v', 'Start', '/t', 'REG_DWORD', '/d', '0', '/f')
        $null = Invoke-NativeCapture -FilePath 'reg.exe' -Arguments @('add', $svc, '/v', 'ErrorControl', '/t', 'REG_DWORD', '/d', '0', '/f')
        $null = Invoke-NativeCapture -FilePath 'reg.exe' -Arguments @('add', $svc, '/v', 'Group', '/t', 'REG_SZ', '/d', 'Base', '/f')
        $null = Invoke-NativeCapture -FilePath 'reg.exe' -Arguments @('add', $svc, '/v', 'ImagePath', '/t', 'REG_EXPAND_SZ', '/d', 'System32\drivers\pipagpu.sys', '/f')
    } finally {
        [gc]::Collect(); Start-Sleep -Seconds 2
        $null = Invoke-NativeCapture -FilePath 'reg.exe' -Arguments @('unload', 'HKLM\PIPA_GPU') -TimeoutSeconds 30
    }
    Write-PipaLog 'Installed boot-start pipagpu.sys helper (Group=Base, Start=0).' 'OK'
}

function ConvertFrom-HexString {
    param([Parameter(Mandatory)][string]$Hex)
    $bytes = New-Object byte[] ($Hex.Length / 2)
    for ($i = 0; $i -lt $bytes.Length; $i++) {
        $bytes[$i] = [Convert]::ToByte($Hex.Substring($i * 2, 2), 16)
    }
    return $bytes
}

function Compare-ByteSlice {
    param([byte[]]$Buf, [int]$Offset, [byte[]]$Expected)
    if ($Offset -lt 0 -or ($Offset + $Expected.Length) -gt $Buf.Length) { return $false }
    for ($i = 0; $i -lt $Expected.Length; $i++) {
        if ($Buf[$Offset + $i] -ne $Expected[$i]) { return $false }
    }
    return $true
}

function Get-PeCheckSum {
    param([byte[]]$Buf, [int]$OptOffset)
    $csumOff = $OptOffset + 64
    [uint64]$sum = 0
    $len = $Buf.Length
    $limit = $len - ($len % 2)
    for ($i = 0; $i -lt $limit; $i += 2) {
        if ($i -eq $csumOff -or $i -eq ($csumOff + 2)) { continue }
        $word = ([uint64]$Buf[$i]) -bor (([uint64]$Buf[$i + 1]) -shl 8)
        $sum += $word
        $sum = ($sum -band 0xFFFF) + ($sum -shr 16)
    }
    if (($len % 2) -eq 1) {
        $sum += [uint64]$Buf[$len - 1]
        $sum = ($sum -band 0xFFFF) + ($sum -shr 16)
    }
    $sum = ($sum -band 0xFFFF) + ($sum -shr 16)
    return [uint32](($sum + [uint64]$len) -band 0xFFFFFFFF)
}

function Convert-PeRvaToOffset {
    param([byte[]]$Buf, [int]$OptOffset, [int]$OptSize, [int]$NumSec, [uint32]$Rva)
    $secOff = $OptOffset + $OptSize
    for ($i = 0; $i -lt $NumSec; $i++) {
        $e = $secOff + ($i * 40)
        $vsz = [BitConverter]::ToUInt32($Buf, $e + 8)
        $va  = [BitConverter]::ToUInt32($Buf, $e + 12)
        $rsz = [BitConverter]::ToUInt32($Buf, $e + 16)
        $ra  = [BitConverter]::ToUInt32($Buf, $e + 20)
        $span = [Math]::Max([uint64]$vsz, [uint64]$rsz)
        if ([uint64]$Rva -ge [uint64]$va -and [uint64]$Rva -lt ([uint64]$va + $span)) {
            return [int]($ra + ($Rva - $va))
        }
    }
    throw ("RVA 0x{0:X} not mapped in any PE section." -f $Rva)
}

function Invoke-PipaPatchQcSmmu {
    param(
        [Parameter(Mandatory)][string]$SrcDir,
        [Parameter(Mandatory)][string]$OutDir
    )
    $srcSys = Join-Path $SrcDir 'qcsmmu8250.sys'
    $srcInf = Join-Path $SrcDir 'qcsmmu8250.inf'
    if (-not (Test-Path -LiteralPath $srcSys) -or -not (Test-Path -LiteralPath $srcInf)) {
        throw "Missing qcsmmu8250.sys or qcsmmu8250.inf in $SrcDir"
    }

    $stockSha = '2fa1883f3252d2e50d63911fc9ff435f88e75210f429e86686e395e0827e1299'
    $curSha = (Get-FileHash -Algorithm SHA256 -LiteralPath $srcSys).Hash.ToLowerInvariant()
    if ($curSha -ne $stockSha) {
        Write-PipaLog "qcsmmu8250.sys sha256 differs from pinned Kona BSP ($curSha); verifying exact ARM64 bytes." 'WARN'
    }

    [byte[]]$buf = [IO.File]::ReadAllBytes($srcSys)
    if ($buf.Length -lt 0x100 -or $buf[0] -ne 0x4D -or $buf[1] -ne 0x5A) {
        throw 'qcsmmu8250.sys is not a valid PE file.'
    }
    $pe = [BitConverter]::ToInt32($buf, 0x3C)
    if ($buf[$pe] -ne 0x50 -or $buf[$pe + 1] -ne 0x45 -or $buf[$pe + 2] -ne 0 -or $buf[$pe + 3] -ne 0) {
        throw 'Missing PE signature in qcsmmu8250.sys.'
    }
    $mach  = [BitConverter]::ToUInt16($buf, $pe + 4)
    $nsec  = [BitConverter]::ToUInt16($buf, $pe + 6)
    $optSz = [BitConverter]::ToUInt16($buf, $pe + 20)
    $opt   = $pe + 24
    if ($mach -ne 0xAA64) { throw ('Expected ARM64 PE (0xAA64), got 0x{0:X}' -f $mach) }

    $patches = @(
        @{
            Name  = 'SetPrrBase'
            Va    = [uint32]0x12EC0
            Orig  = ConvertFrom-HexString 'fd7bbea9fd030091e00b00f9e10f00f9e80b40f908a100910a510091e90b40f9080a82d22801088be30f40f902018052410140b9000140f942fbff97fd7bc2a8c0035fd6'
            Body  = ConvertFrom-HexString '083c40b91ffd037160010054e30301aa02018052e103082a090a82d2006869f846fbff97040000141f2003d51f2003d51f2003d5'
        },
        @{
            Name  = 'WriteImplDef1'
            Va    = [uint32]0x11FF8
            Orig  = ConvertFrom-HexString 'fd7bbea9fd030091e00f00f9e11700b9e21300b9e80f40f908a100910a510091e90f40f9080a82d22801088be31340b9e21740b9410140b9000140f9ddfeff97fd7bc2a8c0035fd6'
            Body  = ConvertFrom-HexString '083c40b91ffd037180010054e303022ae203012ae103082a090a82d2006869f8e2feff97050000141f2003d51f2003d51f2003d51f2003d5'
        }
    )

    foreach ($p in $patches) {
        $off = Convert-PeRvaToOffset -Buf $buf -OptOffset $opt -OptSize $optSz -NumSec $nsec -Rva $p.Va
        $expectedPatched = New-Object byte[] $p.Orig.Length
        [Array]::Copy($p.Orig, 0, $expectedPatched, 0, 8)
        [Array]::Copy($p.Body, 0, $expectedPatched, 8, $p.Body.Length)
        [Array]::Copy($p.Orig, $p.Orig.Length - 8, $expectedPatched, $p.Orig.Length - 8, 8)

        if (Compare-ByteSlice -Buf $buf -Offset $off -Expected $expectedPatched) {
            Write-PipaLog "  $($p.Name)@0x$($p.Va.ToString('X')): already patched" 'INFO'
        } elseif (Compare-ByteSlice -Buf $buf -Offset $off -Expected $p.Orig) {
            [Array]::Copy($p.Body, 0, $buf, $off + 8, $p.Body.Length)
            Write-PipaLog "  $($p.Name)@0x$($p.Va.ToString('X')): guarded OFFI[5]==0xFF" 'OK'
        } else {
            throw "$($p.Name) bytes do not match expected stock qcsmmu8250.sys; refusing to patch unknown build."
        }
    }

    # Strip stale Authenticode signature directory & trailer
    $secDirOff = $opt + 112 + (4 * 8)
    $secFileOff = [BitConverter]::ToUInt32($buf, $secDirOff)
    $secSize    = [BitConverter]::ToUInt32($buf, $secDirOff + 4)
    if ($secSize -gt 0 -and $secFileOff -gt 0 -and ($secFileOff + $secSize) -eq [uint32]$buf.Length) {
        [byte[]]$trimmed = New-Object byte[] $secFileOff
        [Array]::Copy($buf, 0, $trimmed, 0, [int]$secFileOff)
        $buf = $trimmed
        [Array]::Copy([BitConverter]::GetBytes([uint32]0), 0, $buf, $secDirOff, 4)
        [Array]::Copy([BitConverter]::GetBytes([uint32]0), 0, $buf, $secDirOff + 4, 4)
    } elseif ($secSize -gt 0) {
        [Array]::Copy([BitConverter]::GetBytes([uint32]0), 0, $buf, $secDirOff, 4)
        [Array]::Copy([BitConverter]::GetBytes([uint32]0), 0, $buf, $secDirOff + 4, 4)
    }

    $newCsum = Get-PeCheckSum -Buf $buf -OptOffset $opt
    [Array]::Copy([BitConverter]::GetBytes($newCsum), 0, $buf, $opt + 64, 4)

    # Patch qcsmmu8250.inf (preserve UTF-16LE BOM if present)
    [byte[]]$infRaw = [IO.File]::ReadAllBytes($srcInf)
    $isUtf16Le = ($infRaw.Length -ge 2 -and $infRaw[0] -eq 0xFF -and $infRaw[1] -eq 0xFE)
    $infText = if ($isUtf16Le) {
        [Text.Encoding]::Unicode.GetString($infRaw, 2, $infRaw.Length - 2)
    } else {
        [Text.Encoding]::UTF8.GetString($infRaw)
    }

    $offiRx = '(?i)(HKR\s*,\s*Parameters\\1\\OFFI\s*,\s*"OFFSETS"\s*,\s*%REG_BINARY%\s*,\s*0x00\s*,\s*0x01\s*,\s*0xFF\s*,\s*0x03\s*,\s*0xFF\s*,\s*)(0x06|0xFF)(\s*,\s*0x08)'
    $matchCount = ([regex]::Matches($infText, $offiRx)).Count
    if ($matchCount -lt 2) {
        throw "Expected >= 2 Parameters\1\OFFI entries in qcsmmu8250.inf, found $matchCount."
    }
    $newInfText = [regex]::Replace($infText, $offiRx, '${1}0xFF${3}')
    $newInfText = [regex]::Replace($newInfText, '(?im)^([ \t]*)(CatalogFile\s*=\s*qcsmmu8250\.cat.*)$', '$1; pipa local patch: $2')

    if (Test-Path -LiteralPath $OutDir) { Remove-Item -LiteralPath $OutDir -Recurse -Force }
    New-Item -ItemType Directory -Force $OutDir | Out-Null
    Get-ChildItem -LiteralPath $SrcDir -File | Where-Object { $_.Name -ine 'qcsmmu8250.cat' } | ForEach-Object {
        Copy-Item -LiteralPath $_.FullName -Destination (Join-Path $OutDir $_.Name) -Force
    }
    $outSys = Join-Path $OutDir 'qcsmmu8250.sys'
    [IO.File]::WriteAllBytes($outSys, $buf)
    if ($isUtf16Le) {
        [byte[]]$enc = [Text.Encoding]::Unicode.GetBytes($newInfText)
        [byte[]]$outInf = New-Object byte[] ($enc.Length + 2)
        $outInf[0] = 0xFF; $outInf[1] = 0xFE
        [Array]::Copy($enc, 0, $outInf, 2, $enc.Length)
        [IO.File]::WriteAllBytes((Join-Path $OutDir 'qcsmmu8250.inf'), $outInf)
    } else {
        [IO.File]::WriteAllText((Join-Path $OutDir 'qcsmmu8250.inf'), $newInfText, (New-Object Text.UTF8Encoding($false)))
    }

    # Best-effort local test-signing so qcsmmu8250.sys carries a valid embedded SHA256 Authenticode signature
    $tmpCert = $null
    try {
        $tmpCert = New-SelfSignedCertificate -Type CodeSigningCert -Subject 'CN=pipa-local-smmu-test' -CertStoreLocation 'Cert:\CurrentUser\My' -NotAfter (Get-Date).AddYears(10) -HashAlgorithm 'SHA256'
        $sigRes = Set-AuthenticodeSignature -LiteralPath $outSys -Certificate $tmpCert -HashAlgorithm 'SHA256'
        if ($sigRes -and $sigRes.SignerCertificate) {
            Write-PipaLog "  Test-signed qcsmmu8250.sys (Thumbprint=$($tmpCert.Thumbprint))" 'OK'
        } else {
            Write-PipaLog "  Could not test-sign qcsmmu8250.sys (status=$($sigRes.Status)); continuing unsigned (Start=3)." 'WARN'
        }
    } catch {
        Write-PipaLog "  Local test-sign skipped for qcsmmu8250.sys ($($_.Exception.Message)); continuing unsigned (Start=3)." 'WARN'
    } finally {
        if ($tmpCert) {
            Remove-Item -LiteralPath "Cert:\CurrentUser\My\$($tmpCert.Thumbprint)" -Force -ErrorAction SilentlyContinue
        }
    }

    Write-PipaLog ("Patched qcsmmu8250 -> $OutDir (OFFI[5]=0xFF x$matchCount, CheckSum=0x{0:X})" -f $newCsum) 'OK'
    return $OutDir
}

function Install-PipaPatchedQcSmmuOffline {
    param(
        [Parameter(Mandatory)][string]$WindowsRoot,
        [Parameter(Mandatory)][string]$KonaBspDriversDir,
        [Parameter(Mandatory)][string]$WorkDir
    )
    $smmuSrc = Join-Path $KonaBspDriversDir 'SOC\SMMU'
    if (-not (Test-Path -LiteralPath $smmuSrc)) {
        Write-PipaLog "Kona BSP SOC\SMMU not found at $smmuSrc; skipping GPU SMMU setup." 'WARN'
        return
    }
    try {
        Install-PipaGpuHelperOffline -WindowsRoot $WindowsRoot -WorkDir $WorkDir
        $patchedDir = Invoke-PipaPatchQcSmmu -SrcDir $smmuSrc -OutDir (Join-Path $WorkDir 'qcsmmu_patched')
        Add-PipaDriversOffline -WindowsRoot $WindowsRoot -DriverDir $patchedDir -Label 'Patched qcsmmu8250 (OFFI[5]=0xFF)'
    } catch {
        Write-PipaLog "GPU SMMU auto-setup skipped: $($_.Exception.Message)" 'WARN'
        Write-PipaLog 'DO NOT install stock unpatched qcsmmu8250 manually (writes 0x3DA6008 and hangs pipa).' 'WARN'
    }
}
