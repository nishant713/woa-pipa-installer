# Windows 11 on the Xiaomi Pad 6 (`pipa`), test release @TAG@

**This is a test release.** The drivers and settings in it are the ones running on the developer's own tablet. A complete
clean install with this installer has **not been confirmed by anyone yet**. It repartitions the tablet and **erases Android's data**
in most layouts. Only go ahead if you have a backup, an unlocked bootloader and know how to get back to fastboot.

## What works
Graphics (Direct3D 11 and OpenGL, also for 32-bit programs; Direct3D 12 only tried briefly) · touch · 120 Hz screen, brightness, auto-rotate · Wi-Fi · Bluetooth ·
speakers and microphone · front camera · video decoding in hardware (H.264, HEVC, VP9) · HDMI/DisplayPort over USB-C with sound ·
wireless display (Miracast) ·
USB devices, and the tablet as a USB device on a PC (file access) · battery and charging.

## New compared with v2026.12.30
- **Sound on the TV** over HDMI / USB-C, as a second output in Windows. Tested with one hub and one TV.
- **Wireless display (Miracast)** with **Win + K**. Works after the first restart following setup. Tested with a Windows PC as the receiver, not
  with a TV yet. The picture is compressed by the processor, so expect some delay and a lower frame rate.
- **Flashlight**: Start menu entry "Flashlight"; each start switches the rear light on or off. It goes off by itself after 10 minutes.
- Fixed: Bluetooth sometimes stayed on for a whole standby.
- Fixed: while a wireless or other virtual display was connected, newly started programs could not use the graphics chip.

## New in v2026.12.30, compared with v2026.12.29
- **Power driver included.** Graphics, touch and Wi-Fi need it. It was missing before, so v2026.12.29 could not give a complete system.
- **Touch, speaker and graphics firmware is fetched automatically** from the pipa-mainline project, with a checksum.
- **New UEFI image** with the fix for the Wi-Fi card that stopped with code 10; started once on the developer's tablet with touch, Wi-Fi and Bluetooth working.
- **HDMI / DisplayPort over USB-C**: tested up to 4K 30 Hz and 1080p 60 Hz with one hub and one TV.
- OpenGL and 32-bit graphics, microphone, better Bluetooth range, screen, graphics, Wi-Fi and Bluetooth off in standby.
- The installer now only uses files that belong to its own release.

## Known limits
- No rear camera.
- The right speakers can crackle above about 70 % volume. The front camera preview may freeze.
- Charging is limited to 10 W. (`MaxMa` = 3000 under `Services\pipachg\Parameters` gives 15 W; a long 15 W charge has not been tested.)
- Standby uses more power than Android.
- On a PC the tablet shows your own user folder, and only while it is unlocked.
- If the PC does not show the tablet, unlock it, unplug the cable for 10 seconds and connect it again. It tries only once per connection.
- Tested with Windows 11 22H2, build **22621**. Please use that build.
- Windows runs in test-signing mode; some games with anti-cheat will refuse to start.

## Install
1. Download **`woa-pipa-release-@TAG@.zip`** and extract it. The installer downloads everything else.
2. Follow [`guide/INSTALL.md`](https://github.com/nishant713/woa-pipa-installer/blob/main/guide/INSTALL.md).
3. Something wrong? On the tablet run `tools\Collect-PipaDiag.ps1` and send the zip it makes. Reports of successful clean installs are just as welcome.

The Linux installer is experimental; use a Windows PC if you can.

## Source and licences
GPU driver: AGPL-3.0, exact source linked in `AGPL_SOURCE_NOTICE.txt` in the driver pack. Power driver: MIT. Everything else:
[woa-pipa-v2](https://github.com/nishant713/woa-pipa-v2). No Windows files, Qualcomm board drivers or tablet firmware are in the
driver pack; the installer gets those from Microsoft's image you supply, WOA-Project, linux-firmware, pipa-mainline and your own tablet.
