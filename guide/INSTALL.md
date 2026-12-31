# Xiaomi Pad 6 (`pipa`) — Canonical Windows 11 ARM64 Install Guide (`v2026.12.31`)

This guide follows the same lockstep, versioned model as Xiaomi Pad 5 (`nabu`): **matched UEFI + recovery + signed `pipagpu.sys` + driver pack + pinned Kona BSP commit + one offline Windows DISM path**.

> **Test release:** a complete clean install has not been confirmed yet. Read [`RELEASE_NOTES.md`](RELEASE_NOTES.md) first and keep your backups.
> **Tested OS Baseline:** **Windows 11 22H2 ARM64 (Build `22621`)**. Newer builds (24H2/25H2) are currently untested.
> **Only Tablet Prerequisite:** Unlocked bootloader.
> **Do NOT mix releases:** Always use the `Mu-pipa.img`, `pipagpu.sys`, and `pipa-driverpack` pinned in [`release-manifest.json`](../release-manifest.json).

---

## 1. Release Files (all verified by SHA-256 in `SHA256SUMS.txt`)

| Asset | Purpose |
|---|---|
| `woa-pipa-release-v2026.12.31.zip` | Installer, `Install-Drivers.cmd/.ps1`, declarative `definitions/`, guides & diagnostic tools |
| `Mu-pipa.img` | Project Mu UEFI (`GPU0._DEP` trimmed to `{PEP0, SCM0}`) |
| `boot_partitions.img` | TWRP recovery image for temporary `fastboot boot` + backup/partitioning |
| `pipagpu.sys` | Open-source boot-start CX/SMMU helper (**test-signed** with `pipa-test.pfx` for `winload.efi` `Start=0`) |
| `pipa-driverpack-v2026.12.31.zip` | Pinned `pipa` driverpack (`core` + `optional` drivers) |

*(No Windows ISO, proprietary Qualcomm Kona BSP binaries, or extracted Xiaomi firmware are redistributed in GitHub releases. `Install-Drivers.ps1` downloads the pinned Kona BSP commit `22221a09e02cb7054792427af60299b1c34d3c3e` directly to your PC and patches `SOC\SMMU` locally.)*

---

## 2. Recommended: One-Click Windows GUI

1. Extract `woa-pipa-release-v2026.12.31.zip` on a Windows 10/11 PC.
2. Right-click **`Launch-PipaInstaller.cmd`** → **Run as administrator**.
3. Select your **Windows 11 22621 ARM64 ISO/WIM/ESD** and click **Start One-Click Install**.
   - The GUI handles backup, partitioning, firmware extraction, DISM image apply, pinned Kona BSP, signed `pipagpu.sys`, locally patched `qcsmmu8250`, driverpack, BCD, and safe `fastboot boot Mu-pipa.img`.

---

## 3. Canonical Manual Install (Same Exact Pipeline, No GUI)

### A. Back up critical partitions & extract firmware (TWRP)
```cmd
fastboot boot boot_partitions.img
```
Once TWRP boots:
1. Back up `boot_a`, `modem_a`, `bluetooth_a`, `persist`, and partition tables (`sgdisk --print /dev/block/sda`). **Keep `boot_a.img` safe for recovery!**
2. Extract firmware from `modem_a.img` + `bluetooth_a.img` and pull `/vendor/firmware` (`a650_zap.*`, `aw88230_2113_pipa.bin`, `bd_pipa255.elf`) + `persist/sensors/` (or use `.\extract-firmware.ps1`).
3. Partition `/dev/block/sda` with 4096-byte / 1 MiB alignment (`esp` FAT32 ≥ 512 MB, `win` NTFS).

### B. Export USB Mass Storage & apply Windows 11 22621 ARM64
```cmd
adb push core\msc_sda.sh /tmp/msc_sda.sh
adb shell sh /tmp/msc_sda.sh
```
Format `esp` as FAT32 (label `ESP`, mount as `S:`) and `win` as NTFS (label `Windows`, mount as `F:`), then apply Windows:
```cmd
dism /Apply-Image /ImageFile:"C:\path\to\install.wim" /Index:1 /ApplyDir:F:\
```

### C. Install drivers, signed `pipagpu.sys`, patched `qcsmmu8250`, firmware & BCD (one command)
From an **Administrator** PowerShell inside the extracted release folder:
```powershell
.\Install-Drivers.ps1 -Windows F: -Esp S: -Firmware C:\pipa-work\firmware
```
- Add **`-CoreOnly`** to skip optional/experimental packages (`dby-sensors`, `pipachg`, `pipadvfs`, `pipacam`, `dbyvenus`, `pipausbc`, `btrail`, `wlpwr`, `sidfix`, `pipatorch`, `pipavcam.dll`).
- Uses native Windows `DISM /Image:F:\ /Add-Driver ... /ForceUnsigned`, reads declarative lists from `definitions\Desktop\ARM64\`, verifies SHA-256 on downloads, and logs to `C:\pipa-work\logs\`.

### D. First boot
```cmd
fastboot boot Mu-pipa.img
```
On the tablet desktop, run **`C:\pipa\firstboot.ps1`** as Administrator (if not auto-run by `unattend.xml`), then **restart once**.

---

## 4. Comparing Against a Working Tablet / Reporting Bugs

- **Working tablet owner:** run `.\tools\Export-GoldenSnapshot.ps1` (read-only; dumps OS build, 3rd-party driver hashes, services, `ACPI\QCOM*` states, firmware manifest, BCD).
- **Reporting a problem:** run `.\tools\Collect-PipaDiag.ps1` and attach the generated `C:\pipa-logs\pipa-diag-*.zip`.

---

## 5. Linux Installer Status

The Linux edition (`linux/launch-pipa-installer.sh`) is currently **experimental** because Linux cannot invoke Windows offline `DISM` and instead uses `hivexregedit` + first-boot `SetupDi` binding. For the most reliable clean install, use the **Windows `Install-Drivers.ps1` / GUI DISM path** above.
