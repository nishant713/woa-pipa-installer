#Requires -Version 5.1
<#
.SYNOPSIS
    Audits and packages a clean pipa-driverpack-<Version>.zip ready for GitHub Releases.
.DESCRIPTION
    Blocks private keys, proprietary firmware/UEFI images, and embedded personal C:\Users\<name> paths.
    Enforces AGPL-3.0-or-later source notice for adreno650 and explicit licence acknowledgement for dbyvenus.sys.
    Generates SHA256SUMS.txt and RELEASE_MANIFEST.json inside the zip and optionally uploads via `gh release create`.
.EXAMPLE
    .\Package-DriverPackRelease.ps1 -DriverPackDir C:\woa-pipa-pvt\driverpack -Version v1.0.0 `
        -AgplSourceUrl https://github.com/nishant713/woa-pipa-v2/tree/main/gpu/a650 -DbyVenusLicenseAck
#>
param(
    [Parameter(Mandatory)][string]$DriverPackDir,
    [Parameter(Mandatory)][string]$Version,
    [string]$OutDir = '',
    [string]$AgplSourceUrl = '',
    [switch]$DbyVenusLicenseAck,
    [switch]$Publish
)

$ErrorActionPreference = 'Stop'

if (-not (Test-Path -LiteralPath $DriverPackDir)) {
    throw "driverpack directory not found: $DriverPackDir"
}
if (-not $OutDir) { $OutDir = Join-Path (Split-Path $PSScriptRoot -Parent) 'dist' }

# 1. Verify required directory layout
foreach ($req in @('inf', 'sys', 'app', 'firstboot\firstboot.ps1', 'pipa-test.cer')) {
    $p = Join-Path $DriverPackDir $req
    if (-not (Test-Path -LiteralPath $p)) {
        throw "Missing required driverpack item: $req (expected at $p)"
    }
}

# 2. Scan every file for secrets, proprietary firmware, and leaked personal paths
$allowedUsers = @('public', 'runner')
$forbiddenExts = @('.pfx', '.p12', '.key', '.pem')
$forbiddenFwRx = '^(adsp|slpi|venus)\.(mdt|b\d\d)$|^ht(btfw20\.tlv|nv20\.bin)$|^aw88230|^a650_(gmu|sqe|zap)|^bd_pipa|^mu-.*\.img$'
$latin1 = [Text.Encoding]::GetEncoding(28591)

$issues = New-Object System.Collections.Generic.List[string]
$allFiles = @(Get-ChildItem -LiteralPath $DriverPackDir -Recurse -File)
$hasAdreno650 = $false
$hasDbyVenus = $false

foreach ($f in $allFiles) {
    $rel = $f.FullName.Substring($DriverPackDir.TrimEnd('\').Length + 1)
    $low = $f.Name.ToLowerInvariant()
    $ext = $f.Extension.ToLowerInvariant()

    if ($rel -match '(?i)^inf\\adreno650\\') { $hasAdreno650 = $true }
    if ($low -eq 'dbyvenus.sys') { $hasDbyVenus = $true }

    if ($forbiddenExts -contains $ext) {
        $issues.Add("[SECRET] Forbidden key/cert file: $rel")
    }
    if ($low -match $forbiddenFwRx) {
        $issues.Add("[FIRMWARE] Non-redistributable firmware/UEFI file: $rel")
    }

    $bytes = [IO.File]::ReadAllBytes($f.FullName)
    $ascii = $latin1.GetString($bytes)
    $utf16 = [Text.Encoding]::Unicode.GetString($bytes)

    if ($ascii -match 'PRIVATE KEY') {
        $issues.Add("[SECRET] Contains PRIVATE KEY marker: $rel")
    }

    $leaks = New-Object System.Collections.Generic.HashSet[string] ([StringComparer]::OrdinalIgnoreCase)
    foreach ($text in @($ascii, $utf16)) {
        foreach ($rx in @(
            '[A-Za-z]:\\[Uu]sers\\([A-Za-z0-9._-]+)',
            '/home/([A-Za-z0-9._-]+)',
            '/mnt/[a-z]/[Uu]sers/([A-Za-z0-9._-]+)'
        )) {
            foreach ($m in [regex]::Matches($text, $rx)) {
                $u = $m.Groups[1].Value
                if ($allowedUsers -notcontains $u.ToLowerInvariant()) { [void]$leaks.Add($u) }
            }
        }
    }
    if ($leaks.Count -gt 0) {
        $issues.Add("[PRIVACY] Embedded local username path(s) in $rel : $(($leaks | Sort-Object) -join ', ')")
    }
}

# 3. Enforce license / AGPL gates
if ($hasAdreno650 -and [string]::IsNullOrWhiteSpace($AgplSourceUrl)) {
    $issues.Add('[AGPL-3.0] inf\adreno650 is present. Pass -AgplSourceUrl pointing to the exact matching source tag/tree.')
}
if ($hasDbyVenus -and -not $DbyVenusLicenseAck) {
    $issues.Add('[LICENSE] sys\dbyvenus.sys is present. Confirm origin/license first, then pass -DbyVenusLicenseAck.')
}

if ($issues.Count -gt 0) {
    Write-Host "`nPACKAGING BLOCKED - $($issues.Count) issue(s) found:" -ForegroundColor Red
    foreach ($i in $issues) { Write-Host "  - $i" -ForegroundColor Red }
    throw 'Fix the issue(s) above (e.g. run tools\Rebuild-Pipabatt.ps1) before packaging a public release.'
}

# 4. Stage clean package with manifest, checksums, and AGPL notice
$OutDir = (New-Item -ItemType Directory -Force $OutDir).FullName   # not TEMP: its short name (RUNNER~1) breaks the relative paths below
$stage = Join-Path $OutDir ("pipa_dp_stage_" + [guid]::NewGuid().ToString('N').Substring(0, 8))
$zipName = "pipa-driverpack-$Version.zip"
New-Item -ItemType Directory -Force $stage, $OutDir | Out-Null
$zipPath = Join-Path $OutDir $zipName

try {
    Copy-Item -Path "$DriverPackDir\*" -Destination $stage -Recurse -Force

    if ($hasAdreno650) {
        $notice = @"
Adreno 650 GPU Driver Stack (inf\adreno650\)
License: GNU Affero General Public License v3.0 or later (AGPL-3.0-or-later)
Exact corresponding source: $AgplSourceUrl
"@
        Set-Content -LiteralPath (Join-Path $stage 'AGPL_SOURCE_NOTICE.txt') -Value $notice -Encoding UTF8
    }

    # Build SHA256SUMS.txt
    $stagedFiles = @(Get-ChildItem -LiteralPath $stage -Recurse -File | Sort-Object FullName)
    $sums = New-Object System.Collections.Generic.List[string]
    $manifestFiles = New-Object System.Collections.Generic.List[hashtable]
    foreach ($sf in $stagedFiles) {
        $r = ($sf.FullName.Substring($stage.Length + 1)) -replace '\\', '/'
        $h = (Get-FileHash -Algorithm SHA256 -LiteralPath $sf.FullName).Hash.ToLowerInvariant()
        $sums.Add("$h  $r")
        $manifestFiles.Add(@{ path = $r; size = $sf.Length; sha256 = $h })
    }
    Set-Content -LiteralPath (Join-Path $stage 'SHA256SUMS.txt') -Value $sums -Encoding UTF8

    $manifest = @{
        version       = $Version
        createdUtc    = (Get-Date).ToUniversalTime().ToString('o')
        fileCount     = $manifestFiles.Count
        agplSourceUrl = $AgplSourceUrl
        dbyVenusAck   = [bool]$DbyVenusLicenseAck
        files         = $manifestFiles
    } | ConvertTo-Json -Depth 5
    Set-Content -LiteralPath (Join-Path $stage 'RELEASE_MANIFEST.json') -Value $manifest -Encoding UTF8

    if (Test-Path -LiteralPath $zipPath) { Remove-Item -LiteralPath $zipPath -Force }
    Compress-Archive -Path "$stage\*" -DestinationPath $zipPath -CompressionLevel Optimal
    $zipSha = (Get-FileHash -Algorithm SHA256 -LiteralPath $zipPath).Hash.ToLowerInvariant()
    $zipMiB = [math]::Round((Get-Item -LiteralPath $zipPath).Length / 1MB, 2)

    Write-Host "`n[OK] Packaged $zipPath ($zipMiB MiB)" -ForegroundColor Green
    Write-Host "     SHA256: $zipSha" -ForegroundColor Cyan

    if ($Publish) {
        $gh = Get-Command gh -ErrorAction SilentlyContinue
        if (-not $gh) { throw 'gh CLI not found; install GitHub CLI or upload the zip manually.' }
        Write-Host "[STEP] Publishing GitHub Release $Version on nishant713/woa-pipa-installer..." -ForegroundColor Cyan
        $notes = "pipa-driverpack $Version`n`nSHA256: ``$zipSha```nAGPL source: $AgplSourceUrl"
        & gh release create $Version $zipPath --repo nishant713/woa-pipa-installer --title "pipa driver pack $Version" --notes $notes
        if ($LASTEXITCODE -ne 0) { throw "gh release create failed (exit $LASTEXITCODE)" }
        Write-Host "[OK] Release $Version published!" -ForegroundColor Green
    } else {
        Write-Host "`nTo publish this release for the installer's Fetch Release button, run:" -ForegroundColor Yellow
        Write-Host "  gh release create $Version `"$zipPath`" --repo nishant713/woa-pipa-installer --title `"pipa driver pack $Version`" --notes `"SHA256: $zipSha`""
    }
} finally {
    Remove-Item -LiteralPath $stage -Recurse -Force -ErrorAction SilentlyContinue
}
