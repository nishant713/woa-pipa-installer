# pipa One-Click GUI Windows 11 Installer (private)

Double-click **[`Launch-PipaInstaller.cmd`](Launch-PipaInstaller.cmd)** on a Windows 10/11 PC to launch the dark Fluent-style WPF GUI installer for **Xiaomi Pad 6 (`pipa`, Snapdragon 870 / SM8250-AC)**.

> **No external runtime required:** built on stock Windows PowerShell 5.1 + WPF (.NET Framework 4.x). Auto-elevates via UAC and unblocks downloaded scripts automatically.
> **No proprietary binaries redistributed:** UEFI is built locally in WSL2 (`uefi/BUILD.md`), Windows 11 ARM64 comes from your own `.iso`/`.wim`/`.esd`, Kona BSP comes from WOA-Project, and proprietary firmware is extracted from your own tablet's partitions (only redistributable `a650_gmu.bin` and `a650_sqe.fw` are optionally fetched from `linux-firmware`).

## Quick Start

1. Prepare the tablet with unlocked bootloader and `esp` (p34) + `win` (p35) GPT partitions.
   - Default verified 256 GB Windows-only layout: `sda` = `253461790720` B, `p34` = `1 GiB` FAT32, `p35` = `224.7 GiB` NTFS.
   - Enable **Allow custom partition layout** only if you intentionally resized partitions (e.g., 128 GB or Ubuntu dual boot).
2. Boot the tablet into **TWRP recovery** (or UEFI Mass Storage) and connect via USB.
   - **Important:** If Windows prompts *"You must initialize a disk before Logical Disk Manager can access it"*, always click **CANCEL**.
3. Double-click **`Launch-PipaInstaller.cmd`**.
4. In the **One-Click Install** tab:
   - Click **Install platform-tools** if `ADB` shows `Missing`.
   - Select your **Windows 11 ARM64** `.iso` / `.wim` / `.esd` (recommends build `22621` Pro).
   - Confirm **`driverpack\`** (auto-detected from `.\driverpack` or `..\driverpack`, or select via **Browse...**). Proprietary driver binaries are not included in this repo.
   - Select **WOA-Project Kona BSP** (`windows_silicon_qcom_kona\Drivers`) and optionally **Extra / `qcpep8250`**.
   - Select an existing **`Mu-pipa.img`** (or build one locally in the **Firmware & UEFI** tab via WSL2).
   - Enter your local Windows **username and password** (replaces the placeholder `CHANGE_ME`).
5. Click **One-Click Install Windows 11**, review the exact detected disk & partitions, type **`YES`** to confirm formatting, and wait for completion (15–40 min for DISM apply).
   - Default boot action is safe temporary **`fastboot boot Mu-pipa.img`** (nothing is flashed to `boot_a`).
   - Persistent `boot_a` flashing is opt-in and requires typing **`FLASH`** plus strict `product=pipa`, `unlocked=yes`, `current-slot=a`, and size checks.

## Architecture

| File | Purpose |
|---|---|
| `Launch-PipaInstaller.cmd` | Double-click UAC-elevating launcher (`-NoProfile -ExecutionPolicy Bypass -STA`) |
| `PipaInstaller.ps1` | Non-blocking dark WPF GUI (runspace + `DispatcherTimer`, 4 views, typed confirm modals) |
| `core/PipaCommon.ps1` | Platform-tools locator/downloader, adb/fastboot/GPT 4096-byte disk detection, diskpart, registry snapshots |
| `core/PipaBackup.ps1` | Read-only partition table dump + MD5-verified backup (`<= 512 MiB`, incl. `boot_a`, `modem_a`, `bluetooth_a`, `persist`) |
| `core/PipaFirmware.ps1` | FAT12/16/32 extractor (`modem_a`/`bluetooth_a` images or disk), `/vendor/firmware` + `persist` adb pull, `linux-firmware` fetch, exact-path deploy, Wi-Fi BDF swap |
| `core/PipaUefi.ps1` | Local WSL2 Mu-Silicium builder (`fb4efb37` + `0001-pipa-fix-boot-ram-manager.patch` + `pipa_k` ACPI), image validator, `fastboot boot`, guarded `boot_a` flash/restore |
| `core/PipaDeploy.ps1` | Format, DISM apply with live `%`, `unattend.xml` + optional auto-`firstboot.ps1`, offline registry, `bcdboot`/`bcdedit`, Kona BSP + `driverpack` injection (`HKLM\PIPAOFF`), KDNET toggle, log collector |
| `core/msc_sda.sh` | TWRP USB mass storage gadget script (whole `/dev/block/sda`, keeps `adb`) |
| `core/batch_base.txt` | Known-good Kona BSP pre-first-boot driver list |
| `extract-firmware.ps1` | Original standalone firmware extraction script (kept intact) |
| `fatlist.py` | Original standalone FAT image lister (kept intact) |

## Exact Firmware Destination Map

Verified directly against driver sources (`dby-sensors-pipa`, `dbyvenus`, `kmd`, `pipa-audio`, `wifi_bdf_offline.ps1`):

| Component | Files | Destination on Tablet |
|---|---|---|
| Adreno 650 GPU | `a650_gmu.bin`, `a650_sqe.fw`, `a650_zap.elf` (`.mdt`/`.b??`) | `C:\Windows\pipagpu\` |
| Bluetooth | `htbtfw20.tlv`, `htnv20.bin` | `C:\Windows\System32\drivers\` |
| Venus Video Decode | `venus.mdt`, `venus.b??` | `C:\Windows\System32\drivers\dby_venus\` |
| SLPI Sensors | `slpi.mdt`, `slpi.b??` | `C:\Windows\System32\drivers\dby-sensors\` |
| Sensor Calibration | `persist_sensors\*` (from `persist/sensors/`) | `C:\Windows\System32\drivers\dby-sensors\persist_sensors\` |
| Speakers (ADSP + Amp) | `adsp.mdt`, `adsp.b??`, `aw88230_2113_pipa.bin` | `C:\Windows\System32\drivers\pipa-audio\` |
| Wi-Fi BDF | `bd_pipa255.elf` → `bdwlan.elf`, `bdwlan.e11`–`e18` | `C:\Windows\System32\drivers\` (originals backed up in `C:\pipa\bdf_backup\`) |

## Safety & Current Caveats

- Always keep a verified backup of `boot_a.img` (`Tools & Recovery → Emergency Restore boot_a.img...`).
- `qciommu` / `qcsmmu` patches and `qcpep8250` are not redistributed inside `driverpack/`; supply them via **Extra / `qcpep8250`** if your clean install requires them.
- `driverpack/` binaries were captured from a working Win11 22621 tablet and still need clean-install testing.
- `bd_pipa255.elf` origin/md5 vs `modem_a`'s `bd_m82*.elf` remains to be confirmed.
- `pipabatt.sys` in `driverpack/` still needs rebuilding before any public release (per `driverpack/README.md`).
- Ubuntu dual-boot automation is deferred until after Windows-only clean install testing.
