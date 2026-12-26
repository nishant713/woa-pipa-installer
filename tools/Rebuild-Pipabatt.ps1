#Requires -Version 5.1
<#
.SYNOPSIS
    Rebuilds pipabatt.sys (ARM64) cleanly without leaking a local C:\Users\<name> PDB path.
.DESCRIPTION
    Patches a temporary copy of pipabatt.vcxproj to pass /PDBALTPATH:%_PDB% (and /Brepro) to the linker,
    builds Release|ARM64 via MSBuild + WDK, optionally signs with your local test PFX, verifies zero
    personal paths remain in the output binary, and copies it into your driverpack folder.
.EXAMPLE
    .\Rebuild-Pipabatt.ps1 -PipabattSrc C:\src\woa-pipa-v2\drivers\pipabatt -DriverPackDir C:\woa-pipa-pvt\driverpack -PfxPath C:\keys\pipa-test.pfx -PfxPassword pipa
#>
param(
    [Parameter(Mandatory)][string]$PipabattSrc,
    [string]$DriverPackDir = '',
    [string]$PfxPath = '',
    [string]$PfxPassword = '',
    [switch]$SkipBuild
)

$ErrorActionPreference = 'Stop'

$projSrc = Join-Path $PipabattSrc 'pipabatt.vcxproj'
if (-not (Test-Path -LiteralPath $projSrc)) {
    throw "pipabatt.vcxproj not found at: $projSrc"
}

$tmpDir = Join-Path $env:TEMP ("pipabatt_clean_" + [guid]::NewGuid().ToString('N').Substring(0, 8))
New-Item -ItemType Directory -Force $tmpDir | Out-Null

try {
    Copy-Item -Path "$PipabattSrc\*" -Destination $tmpDir -Recurse -Force
    $proj = Join-Path $tmpDir 'pipabatt.vcxproj'
    $txt = Get-Content -LiteralPath $proj -Raw

    # Inject /PDBALTPATH:%_PDB% so only "pipabatt.pdb" is stored in the RSDS debug record
    $linkPatch = '<AdditionalOptions>/PDBALTPATH:%_PDB% /Brepro %(AdditionalOptions)</AdditionalOptions>'
    if ($txt -notmatch '/PDBALTPATH:') {
        $txt = $txt -replace '(<Link>)', "`$1`r`n      $linkPatch"
        Set-Content -LiteralPath $proj -Value $txt -Encoding UTF8
        Write-Host '[OK] Patched temp pipabatt.vcxproj with /PDBALTPATH:%_PDB% /Brepro' -ForegroundColor Green
    }

    if ($SkipBuild) {
        Write-Host "SkipBuild set. Patched project staged at: $proj" -ForegroundColor Yellow
        return
    }

    # Locate MSBuild (Visual Studio 2022 / BuildTools)
    $vswhere = "${env:ProgramFiles(x86)}\Microsoft Visual Studio\Installer\vswhere.exe"
    $msbuild = $null
    if (Test-Path $vswhere) {
        $found = & $vswhere -latest -prerelease -products * -requires Microsoft.Component.MSBuild -find 'MSBuild\**\Bin\MSBuild.exe' 2>$null | Select-Object -First 1
        if ($found) { $msbuild = $found }
    }
    if (-not $msbuild) {
        $cmd = Get-Command msbuild.exe -ErrorAction SilentlyContinue
        if ($cmd) { $msbuild = $cmd.Source }
    }
    if (-not $msbuild) {
        throw 'MSBuild.exe not found. Run from a Visual Studio Developer PowerShell with WDK 10/11 (ARM64) installed.'
    }

    Write-Host "[STEP] Building Release|ARM64 with $msbuild ..." -ForegroundColor Cyan
    & $msbuild $proj /p:Configuration=Release /p:Platform=ARM64 /t:Rebuild /m
    if ($LASTEXITCODE -ne 0) { throw "MSBuild failed with exit code $LASTEXITCODE" }

    $outSys = Get-ChildItem -LiteralPath $tmpDir -Recurse -Filter 'pipabatt.sys' | Sort-Object LastWriteTime -Descending | Select-Object -First 1
    if (-not $outSys) { throw 'Build succeeded but pipabatt.sys was not found in temp output.' }

    # Optionally sign with local PFX (never commit PFX files!)
    if ($PfxPath) {
        if (-not (Test-Path -LiteralPath $PfxPath)) { throw "PFX not found: $PfxPath" }
        $signtool = Get-ChildItem "${env:ProgramFiles(x86)}\Windows Kits\10\bin" -Recurse -Filter 'signtool.exe' -ErrorAction SilentlyContinue |
            Where-Object { $_.FullName -match '\\x64\\' } | Sort-Object FullName -Descending | Select-Object -First 1
        if (-not $signtool) { throw 'signtool.exe not found under Windows Kits\10\bin.' }
        $signArgs = @('sign', '/fd', 'sha256', '/f', $PfxPath)
        if ($PfxPassword) { $signArgs += @('/p', $PfxPassword) }
        $signArgs += $outSys.FullName
        & $signtool.FullName @signArgs
        if ($LASTEXITCODE -ne 0) { throw "signtool failed with exit code $LASTEXITCODE" }
        Write-Host "[OK] Signed $($outSys.Name) with $PfxPath" -ForegroundColor Green
    }

    # Verify zero personal C:\Users\<name> paths remain (ASCII and UTF-16LE)
    $bytes = [IO.File]::ReadAllBytes($outSys.FullName)
    $ascii = [Text.Encoding]::GetEncoding(28591).GetString($bytes)
    $utf16 = [Text.Encoding]::Unicode.GetString($bytes)
    $leaks = @()
    foreach ($text in @($ascii, $utf16)) {
        foreach ($m in [regex]::Matches($text, '[A-Za-z]:\\[Uu]sers\\[A-Za-z0-9._-]+')) {
            if ($m.Value -notmatch '\\Users\\Public$') { $leaks += $m.Value }
        }
    }
    if ($leaks.Count -gt 0) {
        throw "Privacy check FAILED! Personal path(s) still present in pipabatt.sys: $($leaks | Select-Object -Unique)"
    }
    $hash = (Get-FileHash -Algorithm SHA256 -LiteralPath $outSys.FullName).Hash.ToLowerInvariant()
    Write-Host "[OK] Clean pipabatt.sys verified (0 personal paths, SHA256 $hash)" -ForegroundColor Green

    if ($DriverPackDir) {
        $dest = Join-Path $DriverPackDir 'inf\pipabatt\pipabatt.sys'
        New-Item -ItemType Directory -Force (Split-Path $dest -Parent) | Out-Null
        Copy-Item -LiteralPath $outSys.FullName -Destination $dest -Force
        Write-Host "[OK] Updated $dest" -ForegroundColor Green
    } else {
        $localOut = Join-Path $PSScriptRoot 'pipabatt.sys'
        Copy-Item -LiteralPath $outSys.FullName -Destination $localOut -Force
        Write-Host "[OK] Saved clean binary to $localOut" -ForegroundColor Green
    }
} finally {
    if (-not $SkipBuild) {
        Remove-Item -LiteralPath $tmpDir -Recurse -Force -ErrorAction SilentlyContinue
    }
}
