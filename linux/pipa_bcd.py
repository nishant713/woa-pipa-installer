#!/usr/bin/env python3
"""GPT GUID parser and offline Windows 11 ARM64 BCD/EFI boot builder for Linux.

Builds <esp>/EFI/Microsoft/Boot/BCD from the image's own BCD-Template using
hivexregedit, without requiring Windows bcdboot/bcdedit.
"""

from __future__ import annotations

import os
import shutil
import struct
import subprocess
import tempfile
import uuid
from dataclasses import dataclass
from pathlib import Path
from typing import Callable, Optional

# Well-known BCD object GUIDs
BOOTMGR_GUID = "{9dea862c-5cdd-4e70-acc1-f32b344d4795}"
BOOTLOADER_SETTINGS_GUID = "{6efb52bf-1766-41db-a6b3-0ee5eff72bd7}"
DEFAULT_OS_GUID = "{b8a3f6c0-7a1e-4d9f-9e3c-6a0c8d2f4e11}"

# Verified BCD element types (Microsoft Learn / Geoff Chappell / a1ive grub)
EL_DEVICE = "11000001"
EL_APPLICATION_PATH = "12000002"
EL_DESCRIPTION = "12000004"
EL_LOCALE = "12000005"
EL_INHERIT = "14000006"
EL_RECOVERY_ENABLED = "16000009"
EL_NO_INTEGRITY_CHECKS = "16000048"
EL_TEST_SIGNING = "16000049"
EL_OS_DEVICE = "21000001"
EL_SYSTEM_ROOT = "22000002"
EL_DEFAULT_OBJECT = "23000003"
EL_DISPLAY_ORDER = "24000001"
EL_TIMEOUT = "25000004"
EL_NX_POLICY = "250000c2"
EL_BOOT_STATUS_POLICY = "250000e0"
EL_KERNEL_DEBUG = "260000a0"

BCD_TYPE_BOOTMGR = 0x10100002
BCD_TYPE_OSLOADER = 0x10200003


@dataclass
class GptPartition:
    number: int
    type_guid: str
    unique_guid: str
    first_lba: int
    last_lba: int
    name: str


@dataclass
class GptInfo:
    sector_size: int
    disk_guid: str
    partitions: list[GptPartition]

    def find_by_name(self, name: str) -> Optional[GptPartition]:
        target = name.lower()
        for p in self.partitions:
            if p.name.lower() == target:
                return p
        return None


def _fmt_reg_hex(data: bytes) -> str:
    return ",".join(f"{b:02x}" for b in data)


def _utf16le_sz_bytes(text: str) -> bytes:
    return (text + "\x00").encode("utf-16le")


def _utf16le_multi_sz_bytes(items: list[str]) -> bytes:
    return ("".join(s + "\x00" for s in items) + "\x00").encode("utf-16le")


def parse_gpt_from_path(path: str | os.PathLike, sector_size: Optional[int] = None) -> GptInfo:
    """Parse primary GPT header and entries from a block device or raw disk image."""
    candidates = [sector_size] if sector_size else [4096, 512]
    with open(path, "rb") as f:
        for ss in candidates:
            f.seek(ss)
            hdr = f.read(ss)
            if len(hdr) < 92 or hdr[:8] != b"EFI PART":
                continue
            disk_guid = str(uuid.UUID(bytes_le=hdr[56:72]))
            part_lba = struct.unpack_from("<Q", hdr, 72)[0]
            num_parts = struct.unpack_from("<I", hdr, 80)[0]
            entry_size = struct.unpack_from("<I", hdr, 84)[0]
            if entry_size < 128 or num_parts == 0:
                raise ValueError(f"Invalid GPT table geometry: entries={num_parts}, entry_size={entry_size}")
            f.seek(part_lba * ss)
            table = f.read(num_parts * entry_size)
            parts: list[GptPartition] = []
            for i in range(num_parts):
                off = i * entry_size
                if off + 128 > len(table):
                    break
                raw_type = table[off : off + 16]
                if raw_type == b"\x00" * 16:
                    continue
                type_guid = str(uuid.UUID(bytes_le=raw_type))
                uniq_guid = str(uuid.UUID(bytes_le=table[off + 16 : off + 32]))
                first_lba, last_lba = struct.unpack_from("<QQ", table, off + 32)
                raw_name = table[off + 56 : off + 128]
                name = raw_name.decode("utf-16le", errors="ignore").split("\x00", 1)[0]
                parts.append(
                    GptPartition(
                        number=i + 1,
                        type_guid=type_guid,
                        unique_guid=uniq_guid,
                        first_lba=first_lba,
                        last_lba=last_lba,
                        name=name,
                    )
                )
            return GptInfo(sector_size=ss, disk_guid=disk_guid, partitions=parts)
    raise ValueError(f"No valid EFI PART GPT header found in {path} (checked sector sizes {candidates})")


def build_gpt_partition_device_blob(disk_guid: str, part_guid: str) -> bytes:
    """Build exact 88-byte (0x58) BCD_DEVICE_QUALIFIED_PARTITION_DATA for GPT.

    Verified layout:
      0x00..0x0F (16B): zero (no AdditionalOptions / ramdisk parent)
      0x10..0x13 ( 4B): 0x00000006 (PartitionDevice / QualifiedPartition)
      0x14..0x17 ( 4B): 0x00000000 (Flags)
      0x18..0x1B ( 4B): 0x00000048 (72-byte payload size)
      0x1C..0x1F ( 4B): 0x00000000 (Pad)
      0x20..0x2F (16B): Partition Unique GUID (mixed-endian bytes_le)
      0x30..0x33 ( 4B): 0x00000000 (PartitionType: 0 = GPT)
      0x34..0x37 ( 4B): 0x00000000 (Pad)
      0x38..0x47 (16B): Disk Unique GUID (mixed-endian bytes_le)
      0x48..0x57 (16B): zero (Pad)
    """
    d_le = uuid.UUID(disk_guid).bytes_le
    p_le = uuid.UUID(part_guid).bytes_le
    blob = (
        b"\x00" * 16
        + struct.pack("<IIII", 6, 0, 0x48, 0)
        + p_le
        + struct.pack("<II", 0, 0)
        + d_le
        + b"\x00" * 16
    )
    assert len(blob) == 0x58
    return blob


def generate_bcd_reg_patch(
    disk_guid: str,
    esp_part_guid: str,
    win_part_guid: str,
    os_guid: str = DEFAULT_OS_GUID,
    description: str = "Windows 11",
    locale: str = "en-US",
    enable_debug: bool = False,
) -> str:
    """Generate a .reg file (compatible with `hivexregedit --merge --prefix=HKEY_LOCAL_MACHINE`)."""
    esp_dev = build_gpt_partition_device_blob(disk_guid, esp_part_guid)
    win_dev = build_gpt_partition_device_blob(disk_guid, win_part_guid)
    lines = [
        "Windows Registry Editor Version 5.00",
        "",
        # Ensure root Description exists cleanly
        r"[HKEY_LOCAL_MACHINE\Description]",
        '"KeyName"="BCD00000000"',
        "",
        # Boot Manager ({bootmgr})
        rf"[HKEY_LOCAL_MACHINE\Objects\{BOOTMGR_GUID}\Description]",
        f'"Type"=dword:{BCD_TYPE_BOOTMGR:08x}',
        "",
        rf"[HKEY_LOCAL_MACHINE\Objects\{BOOTMGR_GUID}\Elements\{EL_DEVICE}]",
        f'"Element"=hex:{_fmt_reg_hex(esp_dev)}',
        "",
        rf"[HKEY_LOCAL_MACHINE\Objects\{BOOTMGR_GUID}\Elements\{EL_APPLICATION_PATH}]",
        r'"Element"="\\EFI\\Microsoft\\Boot\\bootmgfw.efi"',
        "",
        rf"[HKEY_LOCAL_MACHINE\Objects\{BOOTMGR_GUID}\Elements\{EL_DESCRIPTION}]",
        '"Element"="Windows Boot Manager"',
        "",
        rf"[HKEY_LOCAL_MACHINE\Objects\{BOOTMGR_GUID}\Elements\{EL_LOCALE}]",
        f'"Element"="{locale}"',
        "",
        rf"[HKEY_LOCAL_MACHINE\Objects\{BOOTMGR_GUID}\Elements\{EL_DEFAULT_OBJECT}]",
        f'"Element"="{os_guid}"',
        "",
        rf"[HKEY_LOCAL_MACHINE\Objects\{BOOTMGR_GUID}\Elements\{EL_DISPLAY_ORDER}]",
        f'"Element"=hex(7):{_fmt_reg_hex(_utf16le_multi_sz_bytes([os_guid]))}',
        "",
        rf"[HKEY_LOCAL_MACHINE\Objects\{BOOTMGR_GUID}\Elements\{EL_TIMEOUT}]",
        '"Element"=hex:05,00,00,00,00,00,00,00',
        "",
        # OS Loader object
        rf"[HKEY_LOCAL_MACHINE\Objects\{os_guid}\Description]",
        f'"Type"=dword:{BCD_TYPE_OSLOADER:08x}',
        "",
        rf"[HKEY_LOCAL_MACHINE\Objects\{os_guid}\Elements\{EL_DEVICE}]",
        f'"Element"=hex:{_fmt_reg_hex(win_dev)}',
        "",
        rf"[HKEY_LOCAL_MACHINE\Objects\{os_guid}\Elements\{EL_OS_DEVICE}]",
        f'"Element"=hex:{_fmt_reg_hex(win_dev)}',
        "",
        rf"[HKEY_LOCAL_MACHINE\Objects\{os_guid}\Elements\{EL_APPLICATION_PATH}]",
        r'"Element"="\\Windows\\system32\\winload.efi"',
        "",
        rf"[HKEY_LOCAL_MACHINE\Objects\{os_guid}\Elements\{EL_DESCRIPTION}]",
        f'"Element"="{description}"',
        "",
        rf"[HKEY_LOCAL_MACHINE\Objects\{os_guid}\Elements\{EL_LOCALE}]",
        f'"Element"="{locale}"',
        "",
        rf"[HKEY_LOCAL_MACHINE\Objects\{os_guid}\Elements\{EL_INHERIT}]",
        f'"Element"=hex(7):{_fmt_reg_hex(_utf16le_multi_sz_bytes([BOOTLOADER_SETTINGS_GUID]))}',
        "",
        rf"[HKEY_LOCAL_MACHINE\Objects\{os_guid}\Elements\{EL_SYSTEM_ROOT}]",
        r'"Element"="\\Windows"',
        "",
        # Allow unsigned/test-signed pipa drivers & suppress WinRE loop on first boot
        rf"[HKEY_LOCAL_MACHINE\Objects\{os_guid}\Elements\{EL_TEST_SIGNING}]",
        '"Element"=hex:01',
        "",
        rf"[HKEY_LOCAL_MACHINE\Objects\{os_guid}\Elements\{EL_NO_INTEGRITY_CHECKS}]",
        '"Element"=hex:01',
        "",
        rf"[HKEY_LOCAL_MACHINE\Objects\{os_guid}\Elements\{EL_RECOVERY_ENABLED}]",
        '"Element"=hex:00',
        "",
        rf"[HKEY_LOCAL_MACHINE\Objects\{os_guid}\Elements\{EL_NX_POLICY}]",
        '"Element"=hex:00,00,00,00,00,00,00,00',
        "",
        rf"[HKEY_LOCAL_MACHINE\Objects\{os_guid}\Elements\{EL_BOOT_STATUS_POLICY}]",
        '"Element"=hex:01,00,00,00,00,00,00,00',
        "",
        rf"[HKEY_LOCAL_MACHINE\Objects\{os_guid}\Elements\{EL_KERNEL_DEBUG}]",
        f'"Element"=hex:{"01" if enable_debug else "00"}',
        "",
    ]
    return "\r\n".join(lines) + "\r\n"


def _find_case_insensitive(base: Path, rel: str) -> Optional[Path]:
    cur = base
    for part in rel.replace("\\", "/").split("/"):
        if not part:
            continue
        nxt = cur / part
        if nxt.exists():
            cur = nxt
            continue
        if not cur.is_dir():
            return None
        match = None
        pl = part.lower()
        for child in cur.iterdir():
            if child.name.lower() == pl:
                match = child
                break
        if match is None:
            return None
        cur = match
    return cur


def install_efi_boot_files(
    win_root: str | os.PathLike,
    esp_root: str | os.PathLike,
    disk_guid: str,
    esp_part_guid: str,
    win_part_guid: str,
    enable_debug: bool = False,
    log: Callable[[str, str], None] = lambda msg, lvl="INFO": print(f"[{lvl}] {msg}"),
) -> Path:
    """Copy ARM64 EFI boot files from applied Windows image to ESP and write BCD."""
    w = Path(win_root)
    e = Path(esp_root)

    if not shutil.which("hivexregedit"):
        raise RuntimeError(
            "hivexregedit is required to build BCD offline on Linux. "
            "Install libhivex-bin (Debian/Ubuntu) or hivex (Fedora/Arch)."
        )

    efi_boot_src = _find_case_insensitive(w, "Windows/Boot/EFI")
    if not efi_boot_src or not efi_boot_src.is_dir():
        raise FileNotFoundError(f"Windows/Boot/EFI not found under {w}")

    bootmgfw = _find_case_insensitive(efi_boot_src, "bootmgfw.efi")
    if not bootmgfw:
        raise FileNotFoundError(f"bootmgfw.efi not found under {efi_boot_src}")

    bcd_template = _find_case_insensitive(w, "Windows/System32/config/BCD-Template")
    if not bcd_template:
        raise FileNotFoundError(f"BCD-Template not found under {w}/Windows/System32/config/")

    ms_boot = e / "EFI" / "Microsoft" / "Boot"
    fallback_boot = e / "EFI" / "Boot"
    ms_boot.mkdir(parents=True, exist_ok=True)
    fallback_boot.mkdir(parents=True, exist_ok=True)

    # Copy EFI boot manager & localization resources
    shutil.copytree(efi_boot_src, ms_boot, dirs_exist_ok=True)
    shutil.copy2(bootmgfw, fallback_boot / "bootaa64.efi")

    fonts_src = _find_case_insensitive(w, "Windows/Boot/Fonts")
    if fonts_src and fonts_src.is_dir():
        shutil.copytree(fonts_src, ms_boot / "Fonts", dirs_exist_ok=True)

    res_src = _find_case_insensitive(w, "Windows/Boot/Resources")
    if res_src and res_src.is_dir():
        shutil.copytree(res_src, ms_boot / "Resources", dirs_exist_ok=True)

    # Clone BCD-Template and merge pipa ARM64 boot configuration
    bcd_path = ms_boot / "BCD"
    shutil.copy2(bcd_template, bcd_path)

    reg_text = generate_bcd_reg_patch(
        disk_guid=disk_guid,
        esp_part_guid=esp_part_guid,
        win_part_guid=win_part_guid,
        os_guid=DEFAULT_OS_GUID,
        description="Windows 11",
        enable_debug=enable_debug,
    )
    with tempfile.NamedTemporaryFile("w", suffix=".reg", encoding="utf-8", delete=False) as tf:
        tf.write(reg_text)
        reg_path = tf.name
    try:
        res = subprocess.run(
            ["hivexregedit", "--merge", "--prefix=HKEY_LOCAL_MACHINE", str(bcd_path), reg_path],
            capture_output=True,
            text=True,
        )
        if res.returncode != 0:
            raise RuntimeError(f"hivexregedit failed on BCD (exit {res.returncode}): {res.stderr.strip()}")
    finally:
        try:
            os.unlink(reg_path)
        except OSError:
            pass

    log(
        f"Built EFI boot files & BCD -> {bcd_path} "
        f"(testsigning=on, nointegritychecks=on, recoveryenabled=no, debug={'on' if enable_debug else 'off'})",
        "OK",
    )
    return bcd_path


def set_bcd_debug_flag(bcd_path: str | os.PathLike, enable: bool, os_guid: str = DEFAULT_OS_GUID) -> None:
    """Toggle kernel debugger flag (0x260000a0) in an existing offline BCD hive."""
    if not shutil.which("hivexregedit"):
        raise RuntimeError("hivexregedit is required (install libhivex-bin / hivex).")
    reg_text = "\r\n".join(
        [
            "Windows Registry Editor Version 5.00",
            "",
            rf"[HKEY_LOCAL_MACHINE\Objects\{os_guid}\Elements\{EL_KERNEL_DEBUG}]",
            f'"Element"=hex:{"01" if enable else "00"}',
            "",
        ]
    )
    with tempfile.NamedTemporaryFile("w", suffix=".reg", encoding="utf-8", delete=False) as tf:
        tf.write(reg_text)
        reg_path = tf.name
    try:
        res = subprocess.run(
            ["hivexregedit", "--merge", "--prefix=HKEY_LOCAL_MACHINE", str(bcd_path), reg_path],
            capture_output=True,
            text=True,
        )
        if res.returncode != 0:
            raise RuntimeError(f"hivexregedit failed toggling debug flag: {res.stderr.strip()}")
    finally:
        try:
            os.unlink(reg_path)
        except OSError:
            pass


def _self_test() -> None:
    """Synthetic GPT + BCD .reg generation sanity check."""
    disk_u = uuid.UUID("11111111-2222-3333-4444-555555555555")
    esp_u = uuid.UUID("aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee")
    win_u = uuid.UUID("99999999-8888-7777-6666-555555555555")
    type_u = uuid.UUID("c12a7328-f81f-11d2-ba4b-00a0c93ec93b")

    with tempfile.NamedTemporaryFile(suffix=".img", delete=False) as tf:
        img_path = tf.name
        ss = 4096
        buf = bytearray(ss * 16)
        # Protective header at LBA 1
        hdr = bytearray(ss)
        hdr[0:8] = b"EFI PART"
        hdr[56:72] = disk_u.bytes_le
        struct.pack_into("<QII", hdr, 72, 2, 128, 128)
        buf[ss : ss * 2] = hdr
        # Entry 0: esp
        e0 = bytearray(128)
        e0[0:16] = type_u.bytes_le
        e0[16:32] = esp_u.bytes_le
        struct.pack_into("<QQ", e0, 32, 100, 262243)
        e0[56:62] = "esp".encode("utf-16le")
        # Entry 1: win
        e1 = bytearray(128)
        e1[0:16] = type_u.bytes_le
        e1[16:32] = win_u.bytes_le
        struct.pack_into("<QQ", e1, 32, 262244, 500000)
        e1[56:62] = "win".encode("utf-16le")
        buf[ss * 2 : ss * 2 + 128] = e0
        buf[ss * 2 + 128 : ss * 2 + 256] = e1
        tf.write(buf)
    try:
        info = parse_gpt_from_path(img_path)
        assert info.sector_size == 4096
        assert info.disk_guid == str(disk_u)
        assert info.find_by_name("esp").unique_guid == str(esp_u)
        assert info.find_by_name("win").unique_guid == str(win_u)

        blob = build_gpt_partition_device_blob(str(disk_u), str(win_u))
        assert len(blob) == 0x58
        assert struct.unpack_from("<I", blob, 0x10)[0] == 6
        assert struct.unpack_from("<I", blob, 0x18)[0] == 0x48
        assert blob[0x20:0x30] == win_u.bytes_le
        assert struct.unpack_from("<I", blob, 0x30)[0] == 0
        assert blob[0x38:0x48] == disk_u.bytes_le

        reg = generate_bcd_reg_patch(str(disk_u), str(esp_u), str(win_u))
        assert EL_TEST_SIGNING in reg and EL_NO_INTEGRITY_CHECKS in reg
        assert EL_RECOVERY_ENABLED in reg and EL_BOOT_STATUS_POLICY in reg
        print("[OK] pipa_bcd self-test passed (4096B GPT GUIDs, 0x58 device blob, BCD .reg patch)")
    finally:
        os.unlink(img_path)


if __name__ == "__main__":
    _self_test()
