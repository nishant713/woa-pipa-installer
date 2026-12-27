# Xiaomi Pad 6 (`pipa`) — One-Click Windows 11 ARM64 Installer

Double-click **[`Launch-PipaInstaller.cmd`](Launch-PipaInstaller.cmd)** on a Windows 10/11 PC to launch the dark Fluent-style WPF GUI installer for **Xiaomi Pad 6 (`pipa`, Snapdragon 870 / SM8250-AC)**.

> **Zero extra runtimes required:** runs on stock Windows PowerShell 5.1 + WPF (.NET Framework 4.x). Auto-elevates via UAC and unblocks downloaded scripts automatically.
> **Clean redistribution:** proprietary Qualcomm UEFI binaries and tablet firmware are never bundled — UEFI is built locally in WSL2 ([`woa-pipa-v2/uefi/BUILD.md`](https://github.com/nishant713/woa-pipa-v2/blob/main/uefi/BUILD.md)), Kona BSP downloads directly from [WOA-Project](https://github.com/WOA-Project/windows_silicon_qcom_kona), and tablet-specific firmware is extracted from your own device's partitions.

## Quick Start (Only Prerequisite: Unlocked Bootloader)

1. Connect your **unlocked Xiaomi Pad 6 (`pipa`)** via USB in **fastboot**, **Android (USB debugging on)**, or **TWRP recovery**.
   - **Important:** If Windows prompts *"You must initialize a disk before Logical Disk Manager can access it"*, always click **CANCEL**.
2. Double-click **`Launch-PipaInstaller.cmd`**.
3. In the **One-Click Install** tab:
   - Select your **Windows 11 ARM64** `.iso` / `.wim` / `.esd` (build `22621` Pro recommended).
   - Enter your local Windows **username and password**.
   - Pick your **Storage Layout**:
     - **Auto** *(default)* — keeps existing `esp`/`win` partitions if present; otherwise replaces Android `userdata` with `esp` (`1 GiB`) + `win` (remaining space).
     - **Dual Boot** — shrinks Android `userdata` (formats data), creates `esp` (`1 GiB`) + `win` (`Win GiB`, min `32 GiB`, keeps at least `16 GiB` for Android).
     - **Windows Only** — replaces `userdata` with `esp` (`1 GiB`) + `win` (full space).
     - **Skip** — leaves partitions untouched.
   - *(Everything else is automatic!)* If missing, the installer automatically downloads **`platform-tools`**, the latest **`pipa-driverpack`** release (`v1.0.0`), **`WOA-Project Kona BSP`**, and a **TWRP recovery image** (temporary `fastboot boot` only — `boot_a`/`boot_b` are never overwritten by TWRP).
   - Optional: select **`Mu-pipa.img`** (or build it locally in **Firmware & UEFI → Build Mu-pipa.img in WSL2**), or supply **Extra / `qcpep8250`** / a custom tested **TWRP `.img`**.
4. Click **One-Click Install Windows 11**, type **`YES`** to confirm partitioning & formatting, and let the 11-step pipeline run:
   1. Validate Windows 11 ARM64 image
   2. Pull Android `/vendor/firmware` & `persist` sensors (pre-wipe, if in Android)
   3. Auto-download & temporarily boot TWRP recovery (`fastboot boot`)
   4. MD5-verified backup of all `≤ 512 MiB` partitions + GPT backup
   5. Extract `modem_a`/`bluetooth_a` firmware + download `a650_gmu.bin`/`a650_sqe.fw`
   6. Auto-partition `/dev/block/sda` (4096-byte & 1 MiB aligned)
   7. Export whole UFS LUN0 over USB Mass Storage (`msc_sda.sh`)
   8. Format `esp` (FAT32) & `win` (NTFS)
   9. Apply Windows 11 ARM64 image (DISM with live `%`)
   10. Configure `unattend.xml`, registry, BCD, Kona BSP (`batch_full.txt`), `driverpack`, firmware & Wi-Fi BDF swap
   11. Boot UEFI (`fastboot boot Mu-pipa.img`, or guarded `boot_a` flash if opted in with typed `FLASH`)

> **Verified recovery bundled in Releases:** the installer automatically downloads and SHA256-verifies the known-working `boot_partitions.img` (`v1.0.0`, `76.9 MiB`) from this repo's GitHub Releases. You can still override it anytime with a custom `.img` via **Browse...**.

## Hardware Coverage (Target Full Stack)

| Subsystem | Driver Source | Firmware Source |
|---|---|---|
| Adreno 650 GPU (D3D11/D3D12) | `driverpack/inf/adreno650` | `a650_gmu.bin`, `a650_sqe.fw` (`linux-firmware`) + `a650_zap.elf` (tablet `/vendor/firmware`) |
| Wi-Fi (QCA6390, PCIe) | Kona BSP (`SOC\PCIe`, `WLAN`) + `driverpack/inf/pipapwr` | `bd_pipa255.elf` → `bdwlan.*` (tablet `/vendor/firmware`, backup in `C:\pipa\bdf_backup\`) |
| Bluetooth (QCA6390, UART) | Kona BSP (`SOC\UART`, `Bluetooth\*`) + `driverpack/inf/pipapwr` | `htbtfw20.tlv`, `htnv20.bin` (tablet `bluetooth_a`) |
| Touch (Novatek NT36532, SPI) | Kona BSP (`SOC\SPI`) + `driverpack/inf/nt36532spi` | — |
| Backlight (KTZ8866) | Kona BSP (`SOC\I2C`) + `driverpack/inf/ktz8866` | — |
| Speakers (4× AW88261, ADSP) | `driverpack/inf/pipa-audio` | `adsp.mdt`/`.b??` (`modem_a`) + `aw88230_2113_pipa.bin` (`/vendor/firmware`) |
| Sensors (auto-rotate, ALS) | `driverpack/inf/dby-sensors` (`ROOT\PIPASNS`) | `slpi.mdt`/`.b??` (`modem_a`) + `persist/sensors/*` |
| Front Camera (hi846 + vcam) | `driverpack/sys/pipacam.sys` + `app/pipavcam*` | — |
| Video Decode (Venus H.264) | `driverpack/sys/dbyvenus.sys` | `venus.mdt`/`.b??` (`modem_a`) |
| Battery / USB Charging (5 V) | `driverpack/inf/pipabatt` + `driverpack/sys/pipachg.sys` | — |
| CPU Frequency Governor | `driverpack/sys/pipadvfs.sys` | — |
| USB Host | Kona BSP (`USBHost`) | — |
| PEP (Power Engine) | User's `qcpep8250` build (via **Extra Drivers**) | — |

## Architecture

| File | Purpose |
|---|---|
| `Launch-PipaInstaller.cmd` | Double-click UAC-elevating launcher (`-NoProfile -ExecutionPolicy Bypass -STA`) |
| `PipaInstaller.ps1` | Non-blocking dark WPF GUI (runspace + `DispatcherTimer`, 4 tabs, typed confirm modals) |
| `core/PipaCommon.ps1` | Platform-tools/Kona BSP/release downloaders, adb/fastboot/4096-byte GPT disk checks, `diskpart`, registry snapshots |
| `core/PipaBackup.ps1` | Read-only partition table dump + MD5-verified backup (`≤ 512 MiB`, incl. `boot_a`, `modem_a`, `bluetooth_a`, `persist`) |
| `core/PipaFirmware.ps1` | FAT12/16/32 extractor (`modem_a`/`bluetooth_a` images or disk), `/vendor/firmware` + `persist` adb pull, `linux-firmware` fetch, exact-path deploy, Wi-Fi BDF swap |
| `core/PipaUefi.ps1` | Local WSL2 Mu-Silicium builder (`fb4efb37` + `0001-pipa-fix-boot-ram-manager.patch` + `pipa_k` ACPI), image validator, `fastboot boot`, guarded `boot_a` flash/restore |
| `core/PipaPartition.ps1` | Auto TWRP recovery download/temporary boot + safe 4096-byte aligned GPT partitioning (`Auto`, `WindowsOnly`, `DualBoot`, `Skip`) with GPT backup |
| `core/PipaDeploy.ps1` | Format, DISM apply with live `%`, `unattend.xml` + optional auto-`firstboot.ps1`, offline registry, `bcdboot`/`bcdedit`, Kona BSP + `driverpack` injection (`HKLM\PIPAOFF`), KDNET toggle, log collector |
| `core/msc_sda.sh` | TWRP USB mass storage gadget script (whole `/dev/block/sda`, keeps `adb`) |
| `core/batch_full.txt` | Core Kona BSP + I2C/SPI/UART/PCIe/WLAN/BT/USBHost driver list (excludes conflicting DXKM/SMMU/PEP) |
| `core/batch_base.txt` | Minimal known-good Kona BSP base driver list |
| `extract-firmware.ps1` | Standalone firmware extraction script |
| `fatlist.py` | Standalone FAT image lister |

## Exact Firmware Destination Map

| Component | Files | Destination on Tablet |
|---|---|---|
| Adreno 650 GPU | `a650_gmu.bin`, `a650_sqe.fw`, `a650_zap.elf` (`.mdt`/`.b??`) | `C:\Windows\pipagpu\` |
| Bluetooth | `htbtfw20.tlv`, `htnv20.bin` | `C:\Windows\System32\drivers\` |
| Venus Video Decode | `venus.mdt`, `venus.b??` | `C:\Windows\System32\drivers\dby_venus\` |
| SLPI Sensors | `slpi.mdt`, `slpi.b??` | `C:\Windows\System32\drivers\dby-sensors\` |
| Sensor Calibration | `persist_sensors\*` (from `persist/sensors/`) | `C:\Windows\System32\drivers\dby-sensors\persist_sensors\` |
| Speakers (ADSP + Amp) | `adsp.mdt`, `adsp.b??`, `aw88230_2113_pipa.bin` | `C:\Windows\System32\drivers\pipa-audio\` |
| Wi-Fi BDF | `bd_pipa255.elf` → `bdwlan.elf`, `bdwlan.e11`–`e18` | `C:\Windows\System32\drivers\` (originals backed up in `C:\pipa\bdf_backup\`) |

## Publishing a `pipa-driverpack.zip` GitHub Release

The installer's **Fetch Release** button automatically downloads the latest `*driverpack*.zip` asset attached to this repo's Releases. Before publishing prebuilt driver binaries publicly, use the included tools in `tools/`:

```powershell
# 1. Rebuild pipabatt.sys on Windows (WDK) without an embedded C:\Users\<name> PDB path
.\tools\Rebuild-Pipabatt.ps1 `
    -PipabattSrc C:\path\to\woa-pipa-v2\drivers\pipabatt `
    -DriverPackDir C:\path\to\driverpack `
    -PfxPath C:\keys\pipa-test.pfx -PfxPassword <password>

# 2. (Optional, cross-platform) Audit driverpack for leaked paths, keys, firmware, and PE signatures
python3 .\tools\audit_driverpack.py C:\path\to\driverpack

# 3. Validate, generate SHA256SUMS + AGPL notice + manifest, zip, and publish
.\tools\Package-DriverPackRelease.ps1 `
    -DriverPackDir C:\path\to\driverpack `
    -Version v1.0.0 `
    -AgplSourceUrl https://github.com/nishant713/woa-pipa-v2/tree/<commit>/gpu/a650 `
    -DbyVenusLicenseAck `
    -Publish
```

Checks enforced automatically by `Package-DriverPackRelease.ps1`:
- [ ] Zero personal `C:\Users\<name>` / `/home/<name>` paths in any binary (ASCII or UTF-16LE).
- [ ] Zero private keys (`.pfx`/`.p12`/`.key`/`.pem` or `PRIVATE KEY` markers) and zero non-redistributable firmware/UEFI images.
- [ ] `AGPL_SOURCE_NOTICE.txt` bundled when `inf\adreno650` is present (`-AgplSourceUrl` required).
- [ ] Explicit `-DbyVenusLicenseAck` required when `sys\dbyvenus.sys` is present.
- [ ] Test the packaged `driverpack` end-to-end on a clean Windows 11 22621 ARM64 install before tagging a public release.

## Safety & Credits

- Always keep a verified backup of `boot_a.img` (`Tools & Recovery → Emergency Restore boot_a.img...`).
- Credits: [woa-pipa-v2](https://github.com/nishant713/woa-pipa-v2), Project Silicium (Mu-Silicium), WOA-Project (Kona BSP), [JopangJovan/windows_oem_xiaomi_umi](https://github.com/JopangJovan/windows_oem_xiaomi_umi), SharkyWoA, lgs3137 (`windows_oem_xiaomi_elish`), and hhdy (`matepad11-dby-w09-woa-drivers`).
