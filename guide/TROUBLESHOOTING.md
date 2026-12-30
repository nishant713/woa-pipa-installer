# Troubleshooting — Xiaomi Pad 6 (`pipa`) Windows 11 ARM64

Always start by collecting diagnostics on the tablet:
```powershell
.\tools\Collect-PipaDiag.ps1
```

| Symptom | Cause | Fix |
|---|---|---|
| Recovery BSOD `0xc0000428` on `\Windows\System32\drivers\pipagpu.sys` | Unsigned `pipagpu.sys` at `Start=0` (rejected by `winload.efi` even with `testsigning on`) | Replace with the **test-signed** `pipagpu.sys` from release `v2026.12.30` / `pipagpu-v1.0.0` (`6,528` B, SHA-256 `85498d78...`). |
| Hard hang / `CLOCK_WATCHDOG_TIMEOUT` during boot or GPU start | Stock unpatched `qcsmmu8250` wrote to `0x3DA6008` | **Never** inject raw Kona BSP `SOC\SMMU`. Re-run `Install-Drivers.ps1` (which patches `OFFI[5]=0xFF` + guards `SetPrrBase`/`WriteImplDef1`). |
| Bugcheck `0xBE` at `qcsmmu8250` start | `OFFI[5]` set to `0xFF` in INF **without** the `qcsmmu8250.sys` skip-`0xFF` patch | Use `core/PipaSmmu.ps1` or `tools/patch_qcsmmu.py` so both `.inf` and `.sys` are patched together. |
| `Adreno650.sys`: `no firmware SMMU route for GPU/GMU after 60 s` / black DWM loop (`flips=2`) | `qcsmmu8250` did not start on `ACPI\QCOM2509\1` (common on Linux `SetupDi` installs when `ConfigFlags=0x40` or `SMMC.bin` missing) | Check `pnputil /enum-devices /instanceid "ACPI\QCOM2509\1" /drivers`, `sc.exe query qcsmmu`, and `reg query "HKLM\SYSTEM\CurrentControlSet\Enum\ACPI\QCOM2509\1" /v ConfigFlags`. Re-inject offline via Windows **`Install-Drivers.ps1`** (`DISM /ForceUnsigned`). |
| `ACPI\VEN_QCOM&DEV_253A` never enumerates | Unpatched `Mu-pipa.img` (`GPU0._DEP` still waits on `IMM0`/`IMM1`/`PILC`/`TREE`) | Use the pinned `v2026.12.30` `Mu-pipa.img` (`2,240,512` B, SHA-256 `f04e8106...`). |
| Wi-Fi scans/connects to open networks but no WPA / no internet | Generic Kona `bdwlan.*` overwrote `pipa`'s `bd_pipa255.elf` | Ensure `bd_pipa255.elf` is deployed and run the Wi-Fi BDF swap (originals saved in `C:\pipa\bdf_backup\`). |
| Wi-Fi adapter stops with code 10 after some starts | `Mu-pipa.img` older than `v2026.12.30` (PCIe SID table not set up) | Use the `Mu-pipa.img` of this release. |
| No touch | `nt36532_csot.bin` / `nt36532_tianma.bin` missing in `System32\drivers` | Run the installer's firmware step again with internet access, or copy both files there from [pipa-mainline](https://github.com/pipa-mainline/xiaomi-pipa-firmware). |
| Boot hangs before desktop after mixing drivers & UEFI | Mismatched `Mu-pipa.img`, `pipagpu.sys`, and Kona BSP versions | Re-install using the single lockstep release tag in `release-manifest.json`. |
| Emergency recovery back to Android | Bad UEFI / boot config | Boot to fastboot and flash your backed-up `boot_a.img`: `fastboot flash boot_a boot_a.img` (or use **Tools & Recovery → Emergency Restore**). |

## Quick Isolation Test

If you hit a blue screen or black screen after installing all drivers, isolate optional/experimental drivers first:
```powershell
.\Install-Drivers.ps1 -Windows F: -Esp S: -Firmware C:\pipa-work\firmware -CoreOnly
```
This installs only `pipa_core.txt` (`qcpep8250`, `adreno650`, `ktz8866`, `nt36532spi`, `pipa-audio`, `pipabatt`, `pipapwr`) plus pinned Kona BSP, signed `pipagpu.sys`, and patched `qcsmmu8250`.
