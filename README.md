# Xiaomi Pad 6 (`pipa`) — One-Click Windows 11 ARM64 Installer (Windows & Linux)

- **Windows host:** double-click **[`Launch-PipaInstaller.cmd`](Launch-PipaInstaller.cmd)** (stock PowerShell 5.1 + WPF, auto-elevates via UAC).
- **Linux host:** run **`./linux/launch-pipa-installer.sh`** (dark-themed Python 3 + `tkinter` GUI with auto dependency check & `sudo -E` elevation).

> **Test release `v2026.12.31`.** Its drivers and settings are the ones on the developer's own tablet, but a complete clean install with this
> installer has **not been confirmed yet**. Installing repartitions the tablet and erases data. Back up first. What works and what does not:
> [`guide/RELEASE_NOTES.md`](guide/RELEASE_NOTES.md). Releases before this one are incomplete (no power driver, no touch firmware): do not use them.

> **Clean redistribution:** proprietary tablet firmware is never bundled and is extracted from your own device's partitions. Kona BSP downloads directly from [WOA-Project](https://github.com/WOA-Project/windows_silicon_qcom_kona). The driver pack, **`boot_partitions.img`** (TWRP) and **`Mu-pipa.img`** (UEFI) are downloaded and SHA256-verified from the [release](https://github.com/nishant713/woa-pipa-installer/releases) your copy belongs to (`release-manifest.json`), never from a different one.

## Quick Start (Only Prerequisite: Unlocked Bootloader)

### Windows
1. Connect your **unlocked Xiaomi Pad 6 (`pipa`)** via USB in **fastboot**, **Android (USB debugging on)**, or **TWRP recovery**.
   - **Important:** If Windows prompts *"You must initialize a disk before Logical Disk Manager can access it"*, always click **CANCEL**.
2. Double-click **`Launch-PipaInstaller.cmd`**.
3. In the **One-Click Install** tab:
   - Select your **Windows 11 ARM64** `.iso` / `.wim` / `.esd` (build `22621` Pro recommended).
   - Enter your local Windows **username and password**.
   - Pick your **Storage Layout** (`Auto`, `Dual Boot`, `Windows Only`, or `Skip`).
   - *(Everything else is automatic!)* If missing, the installer automatically downloads **`platform-tools`**, **`pipa-driverpack`**, **`WOA-Project Kona BSP`**, **`boot_partitions.img`** (TWRP, temporary `fastboot boot` only), and **`Mu-pipa.img`** (UEFI). You can still override any of them with **Browse...** or build a custom UEFI in **Firmware & UEFI → Build Mu-pipa.img in WSL2**.
4. Click **One-Click Install Windows 11**, type **`YES`** to confirm partitioning & formatting, and let the 11-step pipeline run.

### Linux
1. Install host packages (the launcher checks and prints the exact command for your distro if anything is missing):
   - **Debian / Ubuntu:** `sudo apt-get update && sudo apt-get install -y python3-tk android-sdk-platform-tools wimtools dosfstools ntfs-3g libhivex-bin gdisk parted p7zip-full`
   - **Fedora:** `sudo dnf install -y python3-tkinter android-tools wimlib-utils dosfstools ntfs-3g hivex gdisk parted p7zip`
   - **Arch Linux:** `sudo pacman -S --needed tk android-tools wimlib dosfstools ntfs-3g hivex gptfdisk parted p7zip`
2. Connect your **unlocked Xiaomi Pad 6 (`pipa`)** in **fastboot**, **Android (USB debugging on)**, or **TWRP recovery**.
3. Run:
   ```bash
   chmod +x linux/launch-pipa-installer.sh
   ./linux/launch-pipa-installer.sh
   ```
4. Select your **Windows 11 ARM64** `.iso` / `.wim` / `.esd`, enter your **username & password**, choose **Storage Layout**, and click **One-Click Install Windows 11** (type **`YES`** to confirm).
   - Because Linux has no `dism /Add-Driver`, the Linux edition builds `<ESP>\EFI\Microsoft\Boot\BCD` offline via `hivexregedit`, merges `driverpack/sys/*.reg` into `SYSTEM`, deploys all firmware to exact driver paths, stages Kona BSP + `driverpack/inf/` into `C:\pipa\drivers\`, and runs **`C:\pipa\linux_postinstall.ps1`** automatically on first Windows desktop logon (`certutil` + `pnputil /add-driver ... /subdirs /install` + Wi-Fi BDF swap + `firstboot.ps1` + single reboot).

### 11-Step Pipeline (Windows & Linux)
1. Validate Windows 11 ARM64 image
2. Pull Android `/vendor/firmware` & `persist` sensors (pre-wipe, if in Android)
3. Auto-download & temporarily boot TWRP recovery (`fastboot boot boot_partitions.img`)
4. MD5-verified backup of all `<= 512 MiB` partitions + GPT backup
5. Extract `modem_a`/`bluetooth_a` firmware + download `a650_gmu.bin`/`a650_sqe.fw`
6. Auto-partition `/dev/block/sda` (4096-byte & 1 MiB aligned)
7. Export whole UFS LUN0 over USB Mass Storage (`core/msc_sda.sh`)
8. Format `esp` (FAT32) & `win` (NTFS)
9. Apply Windows 11 ARM64 image (`dism` on Windows / `wimlib-imagex` on Linux, live `%`)
10. Configure `unattend.xml`, offline registry, BCD, Kona BSP (`batch_full.txt`), `driverpack`, firmware & Wi-Fi BDF swap
11. Auto-download & boot verified **`Mu-pipa.img`** (`fastboot boot`, or guarded `boot_a` flash if opted in with typed `FLASH`)

> Sizes and SHA-256 of every downloaded file are in [`release-manifest.json`](release-manifest.json) and checked automatically.

## Hardware Coverage (Target Full Stack)

| Subsystem | Driver Source | Firmware Source |
|---|---|---|
| Adreno 650 GPU (D3D11, D3D12, Vulkan, OpenGL, HDMI over USB-C) | `driverpack/inf/adreno650` | `a650_gmu.bin`, `a650_sqe.fw` (`linux-firmware`) + `a650_zap.elf` (tablet or pipa-mainline) |
| Wi-Fi (QCA6390, PCIe) | Kona BSP (`SOC\PCIe`, `WLAN`) + `driverpack/inf/pipapwr` | `bd_pipa255.elf` → `bdwlan.*` (tablet `/vendor/firmware`, backup in `C:\pipa\bdf_backup\`) |
| Bluetooth (QCA6390, UART) | Kona BSP (`SOC\UART`, `Bluetooth\*`) + `driverpack/inf/pipapwr` | `htbtfw20.tlv`, `htnv20.bin` (tablet `bluetooth_a`) |
| Touch (Novatek NT36532, SPI) | Kona BSP (`SOC\SPI`) + `driverpack/inf/nt36532spi` | `nt36532_csot.bin`, `nt36532_tianma.bin` (pipa-mainline) |
| Backlight (KTZ8866) | Kona BSP (`SOC\I2C`) + `driverpack/inf/ktz8866` | — |
| Speakers, microphone (4× AW88261, ADSP) | `driverpack/inf/pipa-audio` | `adsp.mdt`/`.b??` (`modem_a`) + `aw88230_2113_pipa.bin` (tablet or pipa-mainline) |
| Sensors (auto-rotate, ALS) | `driverpack/inf/dby-sensors` (`ROOT\PIPASNS`) | `slpi.mdt`/`.b??` (`modem_a`) + `persist/sensors/*` |
| Front Camera (hi846 + vcam) | `driverpack/sys/pipacam.sys` + `app/pipavcam*` | — |
| Video Decode (Venus H.264, HEVC, VP9) | `driverpack/sys/dbyvenus.sys` | `venus.mdt`/`.b??` (`modem_a`) |
| Battery / USB Charging (10 W) | `driverpack/inf/pipabatt` + `driverpack/sys/pipachg.sys` | — |
| CPU Frequency Governor | `driverpack/sys/pipadvfs.sys` | — |
| USB-C port: 5 V supply, HDMI, PC connection | Kona BSP (`USBHost`) + `driverpack/sys/pipausbc.sys` + `app/usb/*` | — |
| Wi-Fi / Bluetooth power and range | `driverpack/sys/btrail.sys`, `wlpwr.sys`, `sidfix.sys` + `app/svc/*` | — |
| Flashlight (rear LED) | `driverpack/sys/pipatorch.sys` + `app/svc/Flashlight.exe` | — |
| PEP (power engine) | `driverpack/inf/qcpep8250` (own port of QualcommPEP, MIT) | — |

## Architecture

| File | Purpose |
|---|---|
| `Launch-PipaInstaller.cmd` | Double-click UAC-elevating Windows launcher (`-NoProfile -ExecutionPolicy Bypass -STA`) |
| `PipaInstaller.ps1` | Non-blocking dark WPF GUI (runspace + `DispatcherTimer`, 4 tabs, typed confirm modals) |
| `core/PipaCommon.ps1` | Platform-tools/Kona BSP/release downloaders, adb/fastboot/4096-byte GPT disk checks, `diskpart`, registry snapshots |
| `core/PipaBackup.ps1` | Read-only partition table dump + MD5-verified backup (`≤ 512 MiB`, incl. `boot_a`, `modem_a`, `bluetooth_a`, `persist`) |
| `core/PipaFirmware.ps1` | FAT12/16/32 extractor (`modem_a`/`bluetooth_a` images or disk), `/vendor/firmware` + `persist` adb pull, `linux-firmware` fetch, exact-path deploy, Wi-Fi BDF swap |
| `core/PipaUefi.ps1` | Auto-download/SHA256-verify `Mu-pipa.img`, local WSL2 Mu-Silicium builder, image validator, `fastboot boot`, guarded `boot_a` flash/restore |
| `core/PipaPartition.ps1` | Auto TWRP recovery download/temporary boot + safe 4096-byte aligned GPT partitioning (`Auto`, `WindowsOnly`, `DualBoot`, `Skip`) with GPT backup |
| `release-manifest.json` | Lockstep release pins (`v2026.12.31`, tested Windows build `22621`, `Mu-pipa.img`, `boot_partitions.img`, signed `pipagpu.sys`, `pipa-driverpack`, pinned Kona BSP commit `22221a09`) |
| `Install-Drivers.cmd` / `.ps1` | Standalone offline Windows `DISM /ForceUnsigned` installer driven by `definitions/Desktop/ARM64/` (supports `-CoreOnly`) |
| `definitions/Desktop/ARM64/` | Declarative driver lists (`kona_base.txt`, `kona_full.txt`, `pipa_core.txt`, `pipa_optional.txt`) separating core from optional/experimental drivers |
| `guide/INSTALL.md` / `TROUBLESHOOTING.md` | Canonical versioned manual install guide and exact error-to-fix reference (modeled on `nabu`) |
| `tools/Export-GoldenSnapshot.ps1` | Read-only working-tablet state dumper (OS build, non-MS driver SHA-256, services, `ACPI\QCOM*`, firmware manifest, BCD) |
| `tools/Collect-PipaDiag.ps1` | One-click user bug-report diagnostic collector (`C:\pipa-logs\pipa-diag-*.zip`) |
| `core/PipaSmmu.ps1` | Downloads signed boot-start `pipagpu.sys` helper and locally patches Kona BSP `SOC\SMMU` (`OFFI[5]=0xFF` + skip-`0xFF` guard, PE checksum) |
| `core/PipaDeploy.ps1` | Format, DISM apply with live `%`, `unattend.xml` + optional auto-`firstboot.ps1`, offline registry, `bcdboot`/`bcdedit`, Kona BSP + `driverpack` injection (`HKLM\PIPAOFF`), KDNET toggle, log collector |
| `drivers/pipagpu/pipagpu.c` | Minimal open-source boot-start CX/SMMU clock helper (`Group=Base`, `Start=0`) built & test-signed via GitHub Actions (`build-pipagpu.yml`) |
| `tools/patch_qcsmmu.py` | Local zero-redistribution `qcsmmu8250` patcher used by the Linux installer (mirrors `core/PipaSmmu.ps1`) |
| `linux/launch-pipa-installer.sh` | **Experimental** Linux launcher with distro dependency check and display-preserving `sudo -E`/`pkexec` elevation |
| `linux/pipa_installer_gui.py` | **Experimental** dark-themed `tkinter`/`ttk` 4-tab Linux GUI with live device pills, typed confirm dialogs & `--self-check` |
| `linux/pipa_core.py` | **Experimental** Linux backend (`wimlib-imagex`, `mkfs`, `hivexregedit`, FAT12/16/32 extractor, `linux_postinstall.ps1` staging) |
| `linux/pipa_bcd.py` | Pure-Python GPT GUID parser + offline Windows 11 ARM64 BCD/EFI builder (`BCD-Template` + `hivexregedit`) |
| `core/msc_sda.sh` | TWRP USB mass storage gadget script (whole `/dev/block/sda`, keeps `adb`) |
| `core/batch_full.txt` | Legacy Kona BSP full list (mirrors `definitions/Desktop/ARM64/kona_full.txt`) |
| `core/batch_base.txt` | Legacy Kona BSP base list (mirrors `definitions/Desktop/ARM64/kona_base.txt`) |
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

## Making a release (maintainer)
1. In the private repo: `python3 -I release/build_pack.py OUT` assembles the pack; commit it as `release/pack/`.
2. Run the workflow **Build Driver Pack (draft release)**: signs the power driver, makes and signs a catalog per INF, audits, and puts the
   pack and `Mu-pipa.img` on a draft release. The GPU driver needs the exact public source commit (AGPL-3.0).
3. Enter tag, sizes and SHA-256 in `release-manifest.json`, update `guide/RELEASE_NOTES.md`, commit.
4. Run **Publish Lockstep Release Bundle**. Keep "pre-release" on until clean installs are confirmed.

The audit blocks private keys, tablet firmware and personal folder names in any file.

## Clean-Install GPU Notes (`GPU0._DEP`, `pipagpu.sys` & `qcsmmu8250`)

- **Do NOT install stock unpatched `qcsmmu8250` from the Kona BSP.** On `pipa`, it writes to `0x3DA6008` and hard-hangs the CPU (`CLOCK_WATCHDOG_TIMEOUT`).
- **Automatic clean-install SMMU routing (no proprietary redistribution):**
  - `Adreno650.sys` requires firmware/SMMU routes for `SID 0` (GPU) and `SID 5` (GMU) on `0x03DA0000`.
  - Both Windows (`core/PipaSmmu.ps1`) and Linux (`linux/pipa_core.py` + `tools/patch_qcsmmu.py`) installers automatically:
    1. Install the minimal open-source boot-start **`pipagpu.sys`** helper (`drivers/pipagpu/pipagpu.c`, built by GitHub Actions into release `pipagpu-v1.0.0`, `Group=Base`, `Start=0`) to power the Adreno CX domain and GPU SMMU clock vote before `qcsmmu8250` starts.
    2. Locally patch the user's downloaded Kona BSP `SOC\SMMU` (strictly byte-verified): sets `Parameters\1\OFFI` byte 5 `0x06 → 0xFF`, guards `SetPrrBase` (`0x12ec0`) and `WriteImplDef1` (`0x11ff8`) in `qcsmmu8250.sys` to skip `OFFI[5] == 0xFF` (avoiding the `0xBE` bugcheck on `0x3DFF008`), strips the stale Authenticode trailer, and recomputes PE `CheckSum`.
    3. On Windows, injects the patched copy offline via `DISM /ForceUnsigned`. On Linux, pre-seeds the `qcsmmu` service via `hivexregedit` and binds `ACPI\QCOM2509` (`MMU0`/`MMU1`) on first boot in `linux_postinstall.ps1`.
- The published **`Mu-pipa.img`** (auto-downloaded by both Windows & Linux installers) has also been patched with **[`tools/patch_gpu_dep.py`](tools/patch_gpu_dep.py)** (`--strict-pep-scm --also-qwln-usba`):
  - `GPU0._DEP` trimmed strictly to `{PEP0, SCM0}` (drops `MMU0`, `MMU1`, `IMM0`, `IMM1`, `PMIC`, `PILC`, `RPEN`, `TREE`) so `ACPI\VEN_QCOM&DEV_253A` enumerates cleanly.
  - `QWLN._DEP` (`MMU0` → `PEP0`) and `USBA._DEP` (`IMM0` → `PEP0`) trimmed as well.
- Local WSL2 builds in **Firmware & UEFI** apply the same patch automatically. To patch a custom `DSDT.aml` or `Mu-pipa.img` manually:
  ```bash
  python3 tools/patch_gpu_dep.py Mu-pipa.img Mu-pipa-fixed.img --strict-pep-scm --also-qwln-usba
  ```

## Safety & Credits

- Always keep a verified backup of `boot_a.img` (`Tools & Recovery → Emergency Restore boot_a.img...`).
- Credits: [woa-pipa-v2](https://github.com/nishant713/woa-pipa-v2), Project Silicium (Mu-Silicium), WOA-Project (Kona BSP), [JopangJovan/windows_oem_xiaomi_umi](https://github.com/JopangJovan/windows_oem_xiaomi_umi), SharkyWoA, lgs3137 (`windows_oem_xiaomi_elish`), and hhdy (`matepad11-dby-w09-woa-drivers`).
