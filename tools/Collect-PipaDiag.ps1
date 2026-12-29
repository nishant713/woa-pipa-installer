<#
.SYNOPSIS
    One-click diagnostic collector for Xiaomi Pad 6 (pipa) Windows 11 ARM64 bug reports.
    Collects OS build, PnP problem devices, GPU/SMMU service status, install logs, and
    firmware presence into a single zip file (no personal documents or passwords).

.EXAMPLE
    .\tools\Collect-PipaDiag.ps1
#>
[CmdletBinding()]
param(
    [string]$OutDir = 'C:\pipa-logs'
)

$ErrorActionPreference = 'Continue'
$stamp = Get-Date -Format 'yyyyMMdd-HHmmss'
$dir = Join-Path $OutDir "diag-$stamp"
New-Item -ItemType Directory -Force $dir | Out-Null

Write-Host "[STEP] Collecting pipa diagnostics -> $dir ..." -ForegroundColor Cyan

# OS build
$cv = Get-ItemProperty 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion'
"$($cv.ProductName) | $($cv.DisplayVersion) | Build $($cv.CurrentBuildNumber).$($cv.UBR)" |
    Set-Content (Join-Path $dir 'os-build.txt') -Encoding UTF8

# Devices & problem devices
pnputil /enum-devices /problem | Set-Content (Join-Path $dir 'problem-devices.txt') -Encoding UTF8
pnputil /enum-devices /drivers | Set-Content (Join-Path $dir 'all-devices-drivers.txt') -Encoding UTF8
pnputil /enum-devices /instanceid 'ACPI\QCOM2509\0' /drivers 2>&1 | Set-Content (Join-Path $dir 'mmu0-status.txt') -Encoding UTF8
pnputil /enum-devices /instanceid 'ACPI\QCOM2509\1' /drivers 2>&1 | Set-Content (Join-Path $dir 'mmu1-status.txt') -Encoding UTF8
pnputil /enum-devices /instanceid 'ACPI\QCOM253A\0' /drivers 2>&1 | Set-Content (Join-Path $dir 'gpu0-status.txt') -Encoding UTF8

# Key services & SMMU registry
sc.exe query pipagpu 2>&1 | Set-Content (Join-Path $dir 'svc-pipagpu.txt') -Encoding UTF8
sc.exe query qcsmmu 2>&1 | Set-Content (Join-Path $dir 'svc-qcsmmu.txt') -Encoding UTF8
sc.exe query Adreno650 2>&1 | Set-Content (Join-Path $dir 'svc-adreno650.txt') -Encoding UTF8
reg.exe query 'HKLM\SYSTEM\CurrentControlSet\Enum\ACPI\QCOM2509\1' /v ConfigFlags 2>&1 |
    Set-Content (Join-Path $dir 'mmu1-configflags.txt') -Encoding UTF8
reg.exe query 'HKLM\SYSTEM\CurrentControlSet\Services\qcsmmu\Parameters\1\OFFI' 2>&1 |
    Set-Content (Join-Path $dir 'qcsmmu-offi.txt') -Encoding UTF8
bcdedit /enum '{current}' 2>&1 | Set-Content (Join-Path $dir 'bcd-current.txt') -Encoding UTF8

# Copy known pipa logs if present
foreach ($lf in @(
    'C:\pipa-logs\postinstall.log',
    'C:\Windows\adreno740.log',
    'C:\Windows\pipa-standby.log',
    'C:\Windows\inf\setupapi.dev.log'
)) {
    if (Test-Path -LiteralPath $lf) {
        Copy-Item -LiteralPath $lf -Destination $dir -Force -ErrorAction SilentlyContinue
    }
}

# Firmware & key driver file presence
$checkFiles = @(
    'C:\Windows\System32\drivers\pipagpu.sys',
    'C:\Windows\System32\drivers\qcsmmu8250.sys',
    'C:\Windows\System32\drivers\SMMC.bin',
    'C:\Windows\System32\drivers\htbtfw20.tlv',
    'C:\Windows\System32\drivers\htnv20.bin',
    'C:\Windows\System32\drivers\bdwlan.elf',
    'C:\Windows\pipagpu\a650_gmu.bin',
    'C:\Windows\pipagpu\a650_sqe.fw',
    'C:\Windows\pipagpu\a650_zap.elf'
)
$checkFiles | ForEach-Object {
    if (Test-Path -LiteralPath $_) {
        $f = Get-Item -LiteralPath $_
        $h = (Get-FileHash -Algorithm SHA256 -LiteralPath $_).Hash.ToLowerInvariant()
        "[OK] $($f.FullName) ($($f.Length) B) sha256=$h"
    } else {
        "[MISSING] $_"
    }
} | Set-Content (Join-Path $dir 'files-check.txt') -Encoding UTF8

$zip = Join-Path $OutDir "pipa-diag-$stamp.zip"
if (Test-Path $zip) { Remove-Item $zip -Force }
Compress-Archive -Path "$dir\*" -DestinationPath $zip -Force
Write-Host "[OK] Diagnostics bundle saved to: $zip" -ForegroundColor Green
