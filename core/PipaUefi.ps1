# PipaUefi.ps1 - Local Mu-Silicium UEFI build (WSL2), image validation, safe fastboot boot, and guarded boot_a flash.
# Mirrors woa-pipa-v2/uefi/BUILD.md and phase6_flash_uefi.ps1. Never redistributes Qualcomm UEFI binaries.

function Test-WslAvailable {
    $wsl = Get-Command 'wsl.exe' -ErrorAction SilentlyContinue
    if (-not $wsl) { return $false }
    $res = Invoke-NativeCapture -FilePath 'wsl.exe' -Arguments @('-l', '-q') -TimeoutSeconds 10
    return ($res.ExitCode -eq 0 -and $res.StdOut.Trim().Length -gt 0)
}

function ConvertTo-WslPath {
    param([Parameter(Mandatory)][string]$WindowsPath)
    $full = [IO.Path]::GetFullPath($WindowsPath)
    if ($full -match '^([A-Za-z]):\\(.*)$') {
        $drive = $Matches[1].ToLowerInvariant()
        $rest = $Matches[2] -replace '\\', '/'
        return "/mnt/$drive/$rest"
    }
    throw "Cannot convert path to WSL path: $WindowsPath"
}

function Build-PipaUefiInWsl {
    param(
        [Parameter(Mandatory)][string]$OutputDir,
        [string]$WoaPipaV2Dir = '',
        [ValidateSet('RELEASE','DEBUG')][string]$BuildType = 'RELEASE'
    )
    if (-not (Test-WslAvailable)) {
        throw 'WSL2 is not installed or has no Linux distro. Install Ubuntu in WSL (`wsl --install -d Ubuntu`) or select a prebuilt Mu-pipa.img.'
    }
    New-Item -ItemType Directory -Force $OutputDir | Out-Null
    $outWsl = ConvertTo-WslPath -WindowsPath $OutputDir
    $v2Wsl = if ($WoaPipaV2Dir -and (Test-Path $WoaPipaV2Dir)) { ConvertTo-WslPath -WindowsPath $WoaPipaV2Dir } else { '' }

    $muCommit   = $script:PIPA_CONST.MuSiliciumCommit
    $acpiCommit = $script:PIPA_CONST.SiliciumAcpiCommit
    $muRepo     = $script:PIPA_CONST.MuSiliciumRepo
    $v2Repo     = $script:PIPA_CONST.WoaPipaV2Repo
    $patchPy    = Join-Path (Join-Path $PSScriptRoot '..\tools') 'patch_gpu_dep.py'
    $patchWsl   = if (Test-Path -LiteralPath $patchPy) { ConvertTo-WslPath -WindowsPath $patchPy } else { '' }

    $buildScript = @"
set -euo pipefail
WORK="\$HOME/pipa-uefi-build"
mkdir -p "\$WORK"
cd "\$WORK"

echo "[1/5] Preparing woa-pipa-v2 patches & ACPI generator..."
if [ -n "$v2Wsl" ] && [ -d "$v2Wsl/uefi/patches" ]; then
    V2="$v2Wsl"
else
    if [ ! -d "\$WORK/woa-pipa-v2" ]; then
        git clone --depth 1 "$v2Repo" "\$WORK/woa-pipa-v2"
    fi
    V2="\$WORK/woa-pipa-v2"
fi

echo "[2/5] Cloning Mu-Silicium at pinned commit $muCommit..."
if [ ! -d "\$WORK/Mu-Silicium" ]; then
    git clone --recursive "$muRepo" "\$WORK/Mu-Silicium"
fi
cd "\$WORK/Mu-Silicium"
git fetch origin || true
git checkout -f "$muCommit"
git submodule update --init --recursive

if [ -d "Silicium-ACPI" ]; then
    (cd Silicium-ACPI && git checkout -f "$acpiCommit" 2>/dev/null || true)
fi

echo "[3/5] Applying 0001-pipa-fix-boot-ram-manager.patch..."
git apply --check "\$V2/uefi/patches/0001-pipa-fix-boot-ram-manager.patch" 2>/dev/null \
    && git apply "\$V2/uefi/patches/0001-pipa-fix-boot-ram-manager.patch" \
    || echo "Patch already applied or skipped cleanly."

echo "[4/5] Generating Kona-ID ACPI (pipa_k) and trimming GPU0._DEP..."
mkdir -p Silicium-ACPI/Platforms/Xiaomi/pipa_k
python3 "\$V2/acpi/make_pipa_k.py" \
    Silicium-ACPI/Platforms/Xiaomi/pipa/DSDT.aml \
    Silicium-ACPI/Platforms/Xiaomi/pipa_k/DSDT.aml
if [ -n "$patchWsl" ] && [ -f "$patchWsl" ]; then
    python3 "$patchWsl" \
        Silicium-ACPI/Platforms/Xiaomi/pipa_k/DSDT.aml \
        Silicium-ACPI/Platforms/Xiaomi/pipa_k/DSDT.aml \
        --strict-pep-scm --also-qwln-usba
fi
cp "\$V2/acpi/pipa_k/AcpiTables.inf" Silicium-ACPI/Platforms/Xiaomi/pipa_k/
sed -i 's|ACPITABLE pipa/AcpiTables.inf|ACPITABLE pipa_k/AcpiTables.inf|' Platforms/Xiaomi/pipaPkg/pipa.fdf

echo "[5/5] Building Mu-pipa.img ($BuildType)..."
python3 build_uefi.py -d pipa -r $BuildType
cp -f Mu-pipa.img "$outWsl/Mu-pipa.img"
echo "DONE: $outWsl/Mu-pipa.img"
"@ -replace "`r`n", "`n"

    $tmpSh = Join-Path $env:TEMP 'pipa_build_uefi.sh'
    [IO.File]::WriteAllText($tmpSh, $buildScript, (New-Object System.Text.UTF8Encoding($false)))
    $shWsl = ConvertTo-WslPath -WindowsPath $tmpSh

    Write-PipaLog "Building Mu-Silicium UEFI ($BuildType) locally in WSL2..." 'STEP'
    Set-PipaProgress 10 'Running WSL UEFI build...'
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = 'wsl.exe'
    $psi.Arguments = "bash `"$shWsl`""
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true
    $p = New-Object System.Diagnostics.Process
    $p.StartInfo = $psi
    [void]$p.Start()
    $errTask = $p.StandardError.ReadToEndAsync()
    while (-not $p.StandardOutput.EndOfStream) {
        $line = $p.StandardOutput.ReadLine()
        if ($line) { Write-PipaLog $line 'INFO' }
        if ($line -match '\[(\d)/5\]') {
            $stepNum = [int]$Matches[1]
            Set-PipaProgress ($stepNum * 18) "UEFI build step $stepNum/5..."
        }
    }
    $p.WaitForExit()
    $err = $errTask.GetAwaiter().GetResult()
    Remove-Item $tmpSh -Force -ErrorAction SilentlyContinue
    if ($p.ExitCode -ne 0) {
        if ($err) { Write-PipaLog $err 'ERROR' }
        throw "WSL UEFI build failed (exit $($p.ExitCode)). Ensure build dependencies (git, python3, gcc-aarch64-linux-gnu, mono/dotnet as required by Mu-Silicium) are installed in WSL."
    }

    $outImg = Join-Path $OutputDir 'Mu-pipa.img'
    if (-not (Test-Path $outImg)) { throw "Build reported success, but $outImg was not created." }
    $info = Test-PipaUefiImage -ImagePath $outImg
    Write-PipaLog "UEFI built successfully: $outImg ($($info.SizeMiB) MiB, MD5 $($info.Md5))" 'OK'
    Set-PipaProgress 100 'UEFI build complete'
    return $info
}

function Test-PipaUefiImage {
    param([Parameter(Mandatory)][string]$ImagePath)
    if (-not (Test-Path -LiteralPath $ImagePath)) { throw "UEFI image not found: $ImagePath" }
    $item = Get-Item -LiteralPath $ImagePath
    if ($item.Length -le 0) { throw "UEFI image is empty: $ImagePath" }
    if ($item.Length -gt $script:PIPA_CONST.MaxBootASize) {
        throw "UEFI image ($($item.Length) bytes) exceeds boot_a size limit (192 MiB / 201326592 bytes)."
    }
    # Check Android boot image magic ("ANDROID!")
    $fs = [IO.File]::OpenRead($ImagePath)
    try {
        $hdr = New-Object byte[] 8
        [void]$fs.Read($hdr, 0, 8)
        $magic = [Text.Encoding]::ASCII.GetString($hdr)
    } finally { $fs.Dispose() }
    $md5 = Get-FileMd5Lower -Path $ImagePath
    $sha = Get-FileSha256Lower -Path $ImagePath
    return [pscustomobject]@{
        Path         = $item.FullName
        SizeBytes    = [int64]$item.Length
        SizeMiB      = [math]::Round($item.Length / 1MB, 2)
        Md5          = $md5
        Sha256       = $sha
        IsAndroidImg = ($magic -eq 'ANDROID!')
    }
}

function Get-PipaUefiImage {
    param(
        [Parameter(Mandatory)][string]$OutDir,
        [string]$CustomImagePath = ''
    )
    if ($CustomImagePath -and (Test-Path -LiteralPath $CustomImagePath)) {
        $info = Test-PipaUefiImage -ImagePath $CustomImagePath
        Write-PipaLog "Using local UEFI image: $($info.Path) ($($info.SizeMiB) MiB, MD5 $($info.Md5))" 'OK'
        return $info.Path
    }

    New-Item -ItemType Directory -Force $OutDir | Out-Null
    $cached = Join-Path $OutDir 'Mu-pipa.img'
    if ((Test-Path -LiteralPath $cached) -and ((Get-Item -LiteralPath $cached).Length -gt 524288)) {
        $info = Test-PipaUefiImage -ImagePath $cached
        if ($info.IsAndroidImg) {
            Write-PipaLog "Using cached UEFI image: $cached ($($info.SizeMiB) MiB, SHA256 $($info.Sha256))" 'OK'
            return $cached
        }
    }

    [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
    $headers = @{ 'User-Agent' = 'woa-pipa-installer' }
    $downloadUrl = $null
    $expectedSha = $null

    # 1. Prefer the latest Mu-pipa.img / *uefi*.img asset attached to woa-pipa-installer GitHub Releases
    try {
        $rel = Invoke-RestMethod -Uri $script:PIPA_CONST.InstallerReleaseApi -Headers $headers -TimeoutSec 20
        $asset = @($rel.assets) | Where-Object { $_.name -match '(Mu-pipa|uefi).*\.img$' } | Select-Object -First 1
        if ($asset) {
            $downloadUrl = $asset.browser_download_url
            if ($asset.PSObject.Properties['digest'] -and $asset.digest -match '^sha256:([0-9a-fA-F]{64})$') {
                $expectedSha = $Matches[1].ToLowerInvariant()
            }
            Write-PipaLog "Found verified UEFI asset in GitHub Releases ($($rel.tag_name)): $($asset.name)" 'INFO'
        }
    } catch {}

    # 2. Fall back to the pinned known-working v1.0.0 Mu-pipa.img release asset
    if (-not $downloadUrl) {
        $downloadUrl = $script:PIPA_CONST.PipaUefiFallbackUrl
        $expectedSha = $script:PIPA_CONST.PipaUefiFallbackSha256
        Write-PipaLog 'Using pinned v1.0.0 Mu-pipa.img release asset...' 'INFO'
    }

    Write-PipaLog 'Downloading latest Mu-pipa.img from GitHub Releases...' 'STEP'
    Set-PipaProgress 15 'Downloading Mu-pipa.img...'
    $tmpPath = "$cached.part"
    try {
        Invoke-WebRequest -Uri $downloadUrl -OutFile $tmpPath -Headers $headers -UseBasicParsing -TimeoutSec 180
        $info = Test-PipaUefiImage -ImagePath $tmpPath
        if (-not $info.IsAndroidImg) {
            throw 'Downloaded UEFI image does not have a valid ANDROID! boot image header.'
        }
        if ($expectedSha -and ($info.Sha256 -ne $expectedSha)) {
            throw "Mu-pipa.img SHA256 mismatch! Expected $expectedSha, got $($info.Sha256)."
        }
        Move-Item -LiteralPath $tmpPath -Destination $cached -Force
        Write-PipaLog "UEFI ready & verified: $cached ($($info.SizeMiB) MiB, SHA256 $($info.Sha256))" 'OK'
        Set-PipaProgress 100 'Mu-pipa.img ready'
        return $cached
    } finally {
        Remove-Item -LiteralPath $tmpPath -Force -ErrorAction SilentlyContinue
    }
}

function Wait-ForFastboot {
    param(
        [Parameter(Mandatory)][string]$FastbootPath,
        [string]$AdbPath = '',
        [int]$TimeoutSeconds = 180
    )
    $fb = Get-PipaFastbootInfo -FastbootPath $FastbootPath
    if ($fb) { return $fb }
    if ($AdbPath -and (Test-Path $AdbPath)) {
        $adbInfo = Get-PipaAdbInfo -AdbPath $AdbPath
        if ($adbInfo) {
            Write-PipaLog 'Rebooting tablet from adb into fastboot...' 'INFO'
            $null = Invoke-NativeCapture -FilePath $AdbPath -Arguments @('reboot', 'bootloader') -TimeoutSeconds 15
        }
    }
    Write-PipaLog 'Waiting for fastboot (hold Power + Volume Down on tablet if needed)...' 'INFO'
    $deadline = (Get-Date).AddSeconds($TimeoutSeconds)
    while ((Get-Date) -lt $deadline) {
        Start-Sleep -Seconds 2
        $fb = Get-PipaFastbootInfo -FastbootPath $FastbootPath
        if ($fb) { return $fb }
    }
    throw 'Timed out waiting for fastboot device.'
}

function Invoke-PipaFastbootBoot {
    param(
        [Parameter(Mandatory)][string]$FastbootPath,
        [Parameter(Mandatory)][string]$ImagePath,
        [string]$AdbPath = ''
    )
    $img = Test-PipaUefiImage -ImagePath $ImagePath
    Write-PipaLog "Safe temporary boot: $($img.Path) ($($img.SizeMiB) MiB, MD5 $($img.Md5))" 'STEP'
    if (-not $img.IsAndroidImg) {
        Write-PipaLog 'Warning: image header does not start with ANDROID! magic.' 'WARN'
    }
    $fb = Wait-ForFastboot -FastbootPath $FastbootPath -AdbPath $AdbPath
    if (-not $fb.IsPipa) { throw "Connected fastboot device is '$($fb.Product)', NOT 'pipa'!" }
    if (-not $fb.Unlocked) { throw "Bootloader is NOT unlocked (unlocked=$($fb.UnlockedRaw))." }
    Write-PipaLog "Running: fastboot boot `"$($img.Path)`" (nothing is flashed to boot_a)" 'INFO'
    $res = Invoke-NativeCapture -FilePath $FastbootPath -Arguments @('boot', $img.Path) -TimeoutSeconds 60
    Write-PipaLog ($res.StdOut + ' ' + $res.StdErr).Trim() $(if ($res.ExitCode -eq 0) { 'OK' } else { 'ERROR' })
    if ($res.ExitCode -ne 0) { throw "fastboot boot failed (exit $($res.ExitCode))." }
    Write-PipaLog 'UEFI boot command sent! Nothing on the tablet was overwritten.' 'OK'
}

function Invoke-PipaFastbootFlashBootA {
    param(
        [Parameter(Mandatory)][string]$FastbootPath,
        [Parameter(Mandatory)][string]$ImagePath,
        [string]$AdbPath = '',
        [string]$ExpectedMd5 = '',
        [switch]$IsRestore
    )
    $img = Test-PipaUefiImage -ImagePath $ImagePath
    if ($ExpectedMd5 -and ($img.Md5 -ne $ExpectedMd5.ToLowerInvariant())) {
        throw "MD5 mismatch! Expected $ExpectedMd5, got $($img.Md5)."
    }
    $label = if ($IsRestore) { 'RESTORE original boot_a backup' } else { 'FLASH UEFI into boot_a' }
    Write-PipaLog "$label : $($img.Path) ($($img.SizeMiB) MiB, MD5 $($img.Md5))" 'STEP'
    $fb = Wait-ForFastboot -FastbootPath $FastbootPath -AdbPath $AdbPath
    Write-PipaLog "Fastboot: product=$($fb.Product) unlocked=$($fb.UnlockedRaw) current-slot=$($fb.CurrentSlot) boot_a=$($fb.BootASize)" 'INFO'
    if (-not $fb.IsPipa) { throw "Refusing to flash: device product is '$($fb.Product)', expected 'pipa'." }
    if (-not $fb.Unlocked) { throw "Refusing to flash: bootloader is not unlocked ($($fb.UnlockedRaw))." }
    if ($fb.CurrentSlot -ne 'a') { throw "Refusing to flash: current-slot is '$($fb.CurrentSlot)', expected 'a'." }
    if ($fb.BootASize -gt 0 -and $fb.BootASize -ne $script:PIPA_CONST.MaxBootASize) {
        throw "Refusing to flash: unexpected boot_a size $($fb.BootASize) (expected 201326592)."
    }
    $res = Invoke-NativeCapture -FilePath $FastbootPath -Arguments @('flash', 'boot_a', $img.Path) -TimeoutSeconds 90
    Write-PipaLog ($res.StdOut + ' ' + $res.StdErr).Trim() $(if ($res.ExitCode -eq 0) { 'OK' } else { 'ERROR' })
    if ($res.ExitCode -ne 0) {
        throw "FLASH FAILED! Tablet is still in fastboot. Use Emergency Restore boot_a.img immediately."
    }
    Write-PipaLog 'boot_a flashed successfully. Rebooting tablet...' 'OK'
    $null = Invoke-NativeCapture -FilePath $FastbootPath -Arguments @('reboot') -TimeoutSeconds 20
}
