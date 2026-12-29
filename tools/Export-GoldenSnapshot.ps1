<#
.SYNOPSIS
    Read-only golden-state exporter for a working Xiaomi Pad 6 (pipa) Windows installation.
    Captures OS build, third-party drivers + SHA256, non-Microsoft services, ACPI\QCOM* device
    states/Device Parameters, firmware hashes, BCD flags, and trusted test-signing certs.
    Does NOT collect personal files, passwords, Wi-Fi keys, or private keys.

.EXAMPLE
    .\tools\Export-GoldenSnapshot.ps1
#>
[CmdletBinding()]
param(
    [string]$OutDir = 'C:\pipa-golden'
)

$ErrorActionPreference = 'Continue'
$stamp = Get-Date -Format 'yyyyMMdd-HHmmss'
$dir = Join-Path $OutDir "golden-$stamp"
New-Item -ItemType Directory -Force $dir | Out-Null

Write-Host "[STEP] Exporting golden snapshot -> $dir ..." -ForegroundColor Cyan

# 1. OS Build
$cv = Get-ItemProperty 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion'
[pscustomobject]@{
    ProductName = $cv.ProductName
    DisplayVersion = $cv.DisplayVersion
    CurrentBuildNumber = $cv.CurrentBuildNumber
    UBR = $cv.UBR
    BuildLabEx = $cv.BuildLabEx
    CapturedUtc = (Get-Date).ToUniversalTime().ToString('o')
} | ConvertTo-Json | Set-Content (Join-Path $dir 'os-build.json') -Encoding UTF8

# 2. All third-party drivers (pnputil) + SHA256 of .sys files in System32\drivers
pnputil /enum-drivers | Set-Content (Join-Path $dir 'oem-drivers.txt') -Encoding UTF8
pnputil /enum-devices /drivers | Set-Content (Join-Path $dir 'all-devices-drivers.txt') -Encoding UTF8
pnputil /enum-devices /problem | Set-Content (Join-Path $dir 'problem-devices.txt') -Encoding UTF8

$sysHashes = @()
Get-ChildItem 'C:\Windows\System32\drivers' -Filter '*.sys' -ErrorAction SilentlyContinue | ForEach-Object {
    $vi = $_.VersionInfo
    if ($vi.CompanyName -notmatch 'Microsoft') {
        $sig = Get-AuthenticodeSignature -LiteralPath $_.FullName -ErrorAction SilentlyContinue
        $sysHashes += [pscustomobject]@{
            Name = $_.Name
            Size = $_.Length
            SHA256 = (Get-FileHash -Algorithm SHA256 -LiteralPath $_.FullName).Hash.ToLowerInvariant()
            Company = $vi.CompanyName
            FileVersion = $vi.FileVersion
            SigStatus = if ($sig) { [string]$sig.Status } else { '' }
            Signer = if ($sig -and $sig.SignerCertificate) { $sig.SignerCertificate.Thumbprint } else { '' }
        }
    }
}
$sysHashes | Sort-Object Name | ConvertTo-Json -Depth 3 | Set-Content (Join-Path $dir 'non-ms-drivers-sha256.json') -Encoding UTF8

# 3. Services matching pipa / qc / adreno / dby / nt36532 / ktz8866 / elish
$svcList = @()
Get-ChildItem 'HKLM:\SYSTEM\CurrentControlSet\Services' -ErrorAction SilentlyContinue |
    Where-Object { $_.PSChildName -match '^(pipa|qc|adreno|dby|nt36532|ktz8866|elish|aw88)' } |
    ForEach-Object {
        $p = Get-ItemProperty $_.PSPath -ErrorAction SilentlyContinue
        $svcList += [pscustomobject]@{
            Service = $_.PSChildName
            Start = $p.Start
            Type = $p.Type
            ErrorControl = $p.ErrorControl
            Group = $p.Group
            ImagePath = $p.ImagePath
        }
        reg.exe export "HKLM\SYSTEM\CurrentControlSet\Services\$($_.PSChildName)" (Join-Path $dir "svc-$($_.PSChildName).reg") /y 2>&1 | Out-Null
    }
$svcList | Sort-Object Service | ConvertTo-Json -Depth 2 | Set-Content (Join-Path $dir 'services-summary.json') -Encoding UTF8

# 4. ACPI\QCOM* Enum keys & Device Parameters (critical for SMMU / GPU / PEP / SCM / I2C / SPI)
$qcomFile = Join-Path $dir 'acpi-qcom-enum.txt'
"### ACPI\QCOM* Enum Dump" | Set-Content $qcomFile -Encoding UTF8
Get-ChildItem 'HKLM:\SYSTEM\CurrentControlSet\Enum\ACPI' -ErrorAction SilentlyContinue |
    Where-Object { $_.PSChildName -match 'QCOM|VEN_QCOM' } |
    Sort-Object PSChildName |
    ForEach-Object {
        reg.exe query "HKLM\SYSTEM\CurrentControlSet\Enum\ACPI\$($_.PSChildName)" /s 2>&1 | Add-Content $qcomFile -Encoding UTF8
    }

# 5. Firmware file inventory & SHA256
$fwDirs = @(
    'C:\Windows\pipagpu',
    'C:\Windows\System32\drivers\dby_venus',
    'C:\Windows\System32\drivers\dby-sensors',
    'C:\Windows\System32\drivers\pipa-audio'
)
$fwInv = @()
foreach ($fd in $fwDirs) {
    if (Test-Path -LiteralPath $fd) {
        Get-ChildItem -LiteralPath $fd -Recurse -File -ErrorAction SilentlyContinue | ForEach-Object {
            $fwInv += [pscustomobject]@{
                Path = $_.FullName
                Size = $_.Length
                SHA256 = (Get-FileHash -Algorithm SHA256 -LiteralPath $_.FullName).Hash.ToLowerInvariant()
            }
        }
    }
}
foreach ($single in @('htbtfw20.tlv','htnv20.bin','bdwlan.elf','SMMC.bin')) {
    $sp = Join-Path 'C:\Windows\System32\drivers' $single
    if (Test-Path -LiteralPath $sp) {
        $fi = Get-Item -LiteralPath $sp
        $fwInv += [pscustomobject]@{
            Path = $fi.FullName
            Size = $fi.Length
            SHA256 = (Get-FileHash -Algorithm SHA256 -LiteralPath $fi.FullName).Hash.ToLowerInvariant()
        }
    }
}
$fwInv | Sort-Object Path | ConvertTo-Json -Depth 2 | Set-Content (Join-Path $dir 'firmware-manifest.json') -Encoding UTF8

# 6. BCD flags & test-signing certs
bcdedit /enum '{current}' 2>&1 | Set-Content (Join-Path $dir 'bcd-current.txt') -Encoding UTF8
Get-ChildItem 'Cert:\LocalMachine\Root', 'Cert:\LocalMachine\TrustedPublisher' -ErrorAction SilentlyContinue |
    Where-Object { $_.Subject -match 'pipa|elish|test|local' } |
    Select-Object PSPath, Subject, Thumbprint, NotAfter |
    ConvertTo-Json | Set-Content (Join-Path $dir 'test-certs.json') -Encoding UTF8

$zip = "$dir.zip"
if (Test-Path $zip) { Remove-Item $zip -Force }
Compress-Archive -Path "$dir\*" -DestinationPath $zip -Force
Write-Host "[OK] Golden snapshot saved to: $zip" -ForegroundColor Green
Write-Host "Share this zip (or diff it against a clean install's snapshot) to spot every missing driver/key." -ForegroundColor Gray
