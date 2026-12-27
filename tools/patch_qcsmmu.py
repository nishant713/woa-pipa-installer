#!/usr/bin/env python3
"""Locally patch user-downloaded WOA-Project Kona BSP SOC\\SMMU for Xiaomi Pad 6 (pipa).

Why this exists (zero proprietary binary redistribution):
  On pipa, stock qcsmmu8250 from WOA-Project/windows_silicon_qcom_kona cannot run unmodified:
    1. qcsmmu8250.inf sets Parameters\\1\\OFFI byte 5 to 0x06 (page 0x3DA6000). Any access to
       0x3DA6000/0x3DA6008 on pipa hard-hangs the CPU (CLOCK_WATCHDOG_TIMEOUT).
    2. Changing OFFI byte 5 to 0xFF in the INF alone causes stock qcsmmu8250.sys to treat 0xFF
       as a real page offset (0x3DFF008) in SetPrrBase and bugcheck with 0xBE.
    3. Boot-start pipagpu.sys must also power the Adreno CX domain and SMMU clock vote before
       qcsmmu8250 starts (otherwise MMU1 @ 0x3DA0000 stalls the bus).

What this script modifies (strictly verified against exact stock ARM64 function bytes):
  - qcsmmu8250.sys:
      * Guards SetPrrBase   (VA 0x12ec0) to return immediately when ctx->OFFI[5] == 0xFF.
      * Guards WriteImplDef1 (VA 0x11ff8) to return immediately when ctx->OFFI[5] == 0xFF.
      * Preserves original ARM64 prologues/epilogues so .pdata unwind metadata stays valid.
      * Strips stale Authenticode SecurityDir trailer and recomputes OptionalHeader.CheckSum.
  - qcsmmu8250.inf:
      * Changes Parameters\\1\\OFFI "OFFSETS" byte 5 from 0x06 to 0xFF in both RS3 and base sections.
      * Comments out CatalogFile = qcsmmu8250.cat (since the INF and .sys are locally modified).
  - Never touches the original input files when writing to a separate output directory.
"""

from __future__ import annotations

import argparse
import hashlib
import re
import shutil
import struct
import sys
import tempfile
from pathlib import Path

STOCK_SYS_SHA256 = "2fa1883f3252d2e50d63911fc9ff435f88e75210f429e86686e395e0827e1299"

# Exact stock ARM64 function bytes (for DriverVer 07/04/2024, 1.0.2100.0000)
SET_PRR_VA = 0x12EC0
SET_PRR_ORIG = bytes.fromhex(
    "fd7bbea9fd030091"  # stp x29, x30, [sp, #-0x20]! ; mov x29, sp
    "e00b00f9e10f00f9e80b40f908a100910a510091e90b40f9080a82d22801088be30f40f902018052410140b9000140f942fbff97"
    "fd7bc2a8c0035fd6"  # ldp x29, x30, [sp], #0x20 ; ret
)
SET_PRR_PATCH_BODY = bytes.fromhex(
    "083c40b9"  # ldr  w8, [x0, #0x3c]     ; ctx->OFFI[5]
    "1ffd0371"  # cmp  w8, #0xff           ; disabled?
    "60010054"  # b.eq +0x2c (epilogue)
    "e30301aa"  # mov  x3, x1              ; val64
    "02018052"  # mov  w2, #8              ; offset 8
    "e103082a"  # mov  w1, w8              ; page
    "090a82d2"  # mov  x9, #0x1050
    "006869f8"  # ldr  x0, [x0, x9]        ; mmio_base
    "46fbff97"  # bl   #0x11c00            ; MmioWrite64
    "04000014"  # b    +0x10 (epilogue)
    "1f2003d5"  # nop
    "1f2003d5"  # nop
    "1f2003d5"  # nop
)

WRITE_IMPL1_VA = 0x11FF8
WRITE_IMPL1_ORIG = bytes.fromhex(
    "fd7bbea9fd030091"  # stp x29, x30, [sp, #-0x20]! ; mov x29, sp
    "e00f00f9e11700b9e21300b9e80f40f908a100910a510091e90f40f9080a82d22801088be31340b9e21740b9410140b9000140f9ddfeff97"
    "fd7bc2a8c0035fd6"  # ldp x29, x30, [sp], #0x20 ; ret
)
WRITE_IMPL1_PATCH_BODY = bytes.fromhex(
    "083c40b9"  # ldr  w8, [x0, #0x3c]     ; ctx->OFFI[5]
    "1ffd0371"  # cmp  w8, #0xff           ; disabled?
    "80010054"  # b.eq +0x30 (epilogue)
    "e303022a"  # mov  w3, w2              ; val
    "e203012a"  # mov  w2, w1              ; off
    "e103082a"  # mov  w1, w8              ; page
    "090a82d2"  # mov  x9, #0x1050
    "006869f8"  # ldr  x0, [x0, x9]        ; mmio_base
    "e2feff97"  # bl   #0x11ba8            ; MmioWrite32
    "05000014"  # b    +0x14 (epilogue)
    "1f2003d5"  # nop
    "1f2003d5"  # nop
    "1f2003d5"  # nop
    "1f2003d5"  # nop
)

assert len(SET_PRR_ORIG) == 8 + len(SET_PRR_PATCH_BODY) + 8
assert len(WRITE_IMPL1_ORIG) == 8 + len(WRITE_IMPL1_PATCH_BODY) + 8


def _parse_pe(data: bytes) -> tuple[int, int, int, list[tuple[str, int, int, int, int]]]:
    if len(data) < 0x100 or data[:2] != b"MZ":
        raise ValueError("Not a PE/MZ file")
    pe = struct.unpack_from("<I", data, 0x3C)[0]
    if data[pe : pe + 4] != b"PE\x00\x00":
        raise ValueError("Missing PE signature")
    mach, nsec, _, _, _, opt_sz, _ = struct.unpack_from("<HHIIIHH", data, pe + 4)
    if mach != 0xAA64:
        raise ValueError(f"Expected ARM64 PE (0xaa64), got 0x{mach:x}")
    opt = pe + 24
    magic = struct.unpack_from("<H", data, opt)[0]
    if magic != 0x020B:
        raise ValueError(f"Expected PE32+ (0x020b), got 0x{magic:x}")
    sec_off = opt + opt_sz
    secs = []
    for i in range(nsec):
        name, vsz, va, rsz, ra = struct.unpack_from("<8sIIII", data, sec_off + i * 40)
        secs.append((name.rstrip(b"\x00").decode("latin1"), va, vsz, ra, rsz))
    return pe, opt, opt_sz, secs


def _rva_to_off(secs: list[tuple[str, int, int, int, int]], rva: int) -> int:
    for _, va, vsz, ra, rsz in secs:
        if va <= rva < va + max(vsz, rsz):
            return ra + (rva - va)
    raise ValueError(f"RVA 0x{rva:x} not mapped in any section")


def compute_pe_checksum(data: bytes, opt_off: int) -> int:
    """Standard Microsoft PE CheckSum (16-bit folded sum excluding CheckSum field + file size)."""
    csum_off = opt_off + 64
    total = 0
    length = len(data)
    limit = length & ~1
    for i in range(0, limit, 2):
        if i == csum_off or i == csum_off + 2:
            continue
        total += data[i] | (data[i + 1] << 8)
        total = (total & 0xFFFF) + (total >> 16)
    if length & 1:
        total += data[-1]
        total = (total & 0xFFFF) + (total >> 16)
    total = (total & 0xFFFF) + (total >> 16)
    return (total + length) & 0xFFFFFFFF


def patch_sys_bytes(raw: bytes) -> tuple[bytes, list[str]]:
    buf = bytearray(raw)
    _, opt, _, secs = _parse_pe(bytes(buf))
    notes: list[str] = []

    patches = [
        ("SetPrrBase", SET_PRR_VA, SET_PRR_ORIG, SET_PRR_PATCH_BODY),
        ("WriteImplDef1", WRITE_IMPL1_VA, WRITE_IMPL1_ORIG, WRITE_IMPL1_PATCH_BODY),
    ]
    for name, va, orig, body in patches:
        off = _rva_to_off(secs, va)
        expected_patched = orig[:8] + body + orig[-8:]
        cur = bytes(buf[off : off + len(orig)])
        if cur == expected_patched:
            notes.append(f"{name}@0x{va:x}: already patched")
        elif cur == orig:
            buf[off + 8 : off + 8 + len(body)] = body
            notes.append(f"{name}@0x{va:x}: guarded OFFI[5]==0xFF")
        else:
            raise ValueError(
                f"{name}@0x{va:x} (file 0x{off:x}) bytes do not match expected stock qcsmmu8250.sys! "
                "Refusing to patch unknown driver build."
            )

    # Strip stale Authenticode signature directory & trailer (file is locally modified)
    sec_dir_off = opt + 112 + 4 * 8
    sec_file_off, sec_size = struct.unpack_from("<II", buf, sec_dir_off)
    if sec_size > 0 and sec_file_off > 0 and sec_file_off + sec_size == len(buf):
        del buf[sec_file_off:]
        struct.pack_into("<II", buf, sec_dir_off, 0, 0)
        notes.append(f"stripped stale Authenticode trailer ({sec_size} bytes)")
    elif sec_size > 0:
        struct.pack_into("<II", buf, sec_dir_off, 0, 0)
        notes.append("cleared SecurityDir entry")

    # Recompute PE checksum
    new_csum = compute_pe_checksum(bytes(buf), opt)
    struct.pack_into("<I", buf, opt + 64, new_csum)
    notes.append(f"updated PE CheckSum -> 0x{new_csum:x}")
    return bytes(buf), notes


def _decode_inf(raw: bytes) -> tuple[str, str]:
    if raw.startswith(b"\xff\xfe"):
        return raw[2:].decode("utf-16-le"), "utf-16-le-bom"
    if raw.startswith(b"\xfe\xff"):
        return raw[2:].decode("utf-16-be"), "utf-16-be-bom"
    if raw.startswith(b"\xef\xbb\xbf"):
        return raw[3:].decode("utf-8"), "utf-8-bom"
    return raw.decode("utf-8"), "utf-8"


def _encode_inf(text: str, enc: str) -> bytes:
    if enc == "utf-16-le-bom":
        return b"\xff\xfe" + text.encode("utf-16-le")
    if enc == "utf-16-be-bom":
        return b"\xfe\xff" + text.encode("utf-16-be")
    if enc == "utf-8-bom":
        return b"\xef\xbb\xbf" + text.encode("utf-8")
    return text.encode("utf-8")


def patch_inf_bytes(raw: bytes) -> tuple[bytes, list[str]]:
    text, enc = _decode_inf(raw)
    notes: list[str] = []

    offi_rx = re.compile(
        r"(HKR\s*,\s*Parameters\\1\\OFFI\s*,\s*\"OFFSETS\"\s*,\s*%REG_BINARY%\s*,\s*"
        r"0x00\s*,\s*0x01\s*,\s*0xFF\s*,\s*0x03\s*,\s*0xFF\s*,\s*)(0x06|0xFF)(\s*,\s*0x08)",
        re.IGNORECASE,
    )
    count = 0
    changed = 0

    def repl(m: re.Match[str]) -> str:
        nonlocal count, changed
        count += 1
        if m.group(2).lower() == "0x06":
            changed += 1
        return f"{m.group(1)}0xFF{m.group(3)}"

    new_text = offi_rx.sub(repl, text)
    if count < 2:
        raise ValueError(f"Expected >= 2 Parameters\\1\\OFFI lines in qcsmmu8250.inf, found {count}.")
    notes.append(f"Parameters\\1\\OFFI byte 5: {changed}/{count} updated to 0xFF")

    cat_rx = re.compile(r"^([ \t]*)(CatalogFile\s*=\s*qcsmmu8250\.cat.*)$", re.IGNORECASE | re.MULTILINE)
    new_text, cat_n = cat_rx.subn(r"\1; pipa local patch: \2", new_text)
    if cat_n:
        notes.append("commented out CatalogFile = qcsmmu8250.cat")

    return _encode_inf(new_text, enc), notes


def _hex_list_to_reg(val_str: str) -> str:
    bs = [f"{int(x.strip(), 16):02x}" for x in val_str.split(",") if x.strip()]
    return "hex:" + ",".join(bs)


def emit_reg_files(inf_text: str, svc_reg_path: Path, dev_reg_path: Path) -> None:
    """Emit minimal offline service .reg (HKLM\\...) and device-key template .reg for Linux installs.

    svc_reg_path uses HKEY_LOCAL_MACHINE\\ControlSet001\\Services\\qcsmmu so hivexregedit can
    merge it directly into the offline SYSTEM hive. dev_reg_path is a PowerShell-templated .reg
    where __DEVKEY__ is replaced at first boot with the actual Enum\\ACPI\\QCOM2509\\<idx>\\Device Parameters key.
    """
    svc_lines = [
        "Windows Registry Editor Version 5.00",
        "",
        "[HKEY_LOCAL_MACHINE\\ControlSet001\\Services\\qcsmmu]",
        '"Type"=dword:00000001',
        '"Start"=dword:00000003',
        '"ErrorControl"=dword:00000000',
        '"DisplayName"="Qualcomm(R) System MMU Device"',
        '"ImagePath"=hex(2):53,00,79,00,73,00,74,00,65,00,6d,00,33,00,32,00,5c,00,64,00,72,00,69,00,76,00,65,00,72,00,73,00,5c,00,71,00,63,00,73,00,6d,00,6d,00,75,00,38,00,32,00,35,00,30,00,2e,00,73,00,79,00,73,00,00,00',
        "",
        "[HKEY_LOCAL_MACHINE\\ControlSet001\\Services\\qcsmmu\\Parameters]",
        '"PowerManaged"=dword:00000001',
        '"EnablePtCaching"=dword:00000001',
        '"EnableGuardPages"=dword:00000001',
        '"EnableTestInterface"=dword:00000000',
        "",
        "[HKEY_LOCAL_MACHINE\\ControlSet001\\Services\\qcsmmu\\Parameters\\Wdf]",
        '"KmdfLibraryVersion"="1.13"',
        "",
    ]

    # Parse [SMMU_Hardware_Registry_Base] for service Parameters\0 and Parameters\1
    # Parse [SMMU_V2_Registry_Settings_Static] and [SMMU_V2_Registry_Settings_Dynamic] for device key
    def parse_addreg(section_name: str) -> list[tuple[str, str, str, str]]:
        m = re.search(rf"^\[{re.escape(section_name)}\]\s*$", inf_text, re.IGNORECASE | re.MULTILINE)
        if not m:
            return []
        body = inf_text[m.end() :]
        nxt = re.search(r"^\[", body, re.MULTILINE)
        if nxt:
            body = body[: nxt.start()]
        entries = []
        for raw_line in body.splitlines():
            line = raw_line.split(";", 1)[0].strip()
            if not line.upper().startswith("HKR"):
                continue
            parts = [p.strip() for p in line.split(",")]
            if len(parts) < 5:
                continue
            subkey = parts[1]
            valname = parts[2].strip('"')
            valtype = parts[3].upper()
            valdata = ",".join(parts[4:]).strip()
            entries.append((subkey, valname, valtype, valdata))
        return entries

    def append_reg_entries(out: list[str], base_key: str, entries: list[tuple[str, str, str, str]]) -> None:
        grouped: dict[str, list[tuple[str, str, str]]] = {}
        for subkey, valname, valtype, valdata in entries:
            full = f"{base_key}\\{subkey}" if subkey else base_key
            grouped.setdefault(full, []).append((valname, valtype, valdata))
        for full, vals in grouped.items():
            out.append(f"[{full}]")
            for valname, valtype, valdata in vals:
                if "REG_DWORD" in valtype:
                    v = int(valdata, 0)
                    out.append(f'"{valname}"=dword:{v:08x}')
                elif "REG_BINARY" in valtype:
                    out.append(f'"{valname}"={_hex_list_to_reg(valdata)}')
                elif "REG_SZ" in valtype:
                    s = valdata.strip('"').replace("\\", "\\\\")
                    out.append(f'"{valname}"="{s}"')
            out.append("")

    append_reg_entries(
        svc_lines,
        "HKEY_LOCAL_MACHINE\\ControlSet001\\Services\\qcsmmu",
        parse_addreg("SMMU_Hardware_Registry_Base"),
    )
    svc_reg_path.write_text("\r\n".join(svc_lines) + "\r\n", encoding="utf-8")

    dev_lines = [
        "Windows Registry Editor Version 5.00",
        "",
        "[__DEVKEY__]",
        '"ChipSetVersion"=dword:00000002',
        "",
        "[__DEVKEY__\\Resources]",
        '"SMMU"="C:\\\\Windows\\\\System32\\\\drivers\\\\SMMC.bin"',
        "",
    ]
    append_reg_entries(dev_lines, "__DEVKEY__", parse_addreg("SMMU_V2_Registry_Settings_Static"))
    append_reg_entries(dev_lines, "__DEVKEY__", parse_addreg("SMMU_V2_Registry_Settings_Dynamic"))
    dev_reg_path.write_text("\r\n".join(dev_lines) + "\r\n", encoding="utf-8")


def patch_smmu_dir(src_dir: Path, out_dir: Path, emit_reg: bool = False) -> list[str]:
    src_sys = src_dir / "qcsmmu8250.sys"
    src_inf = src_dir / "qcsmmu8250.inf"
    if not src_sys.is_file() or not src_inf.is_file():
        raise FileNotFoundError(f"Missing qcsmmu8250.sys or qcsmmu8250.inf in {src_dir}")

    raw_sys = src_sys.read_bytes()
    sys_sha = hashlib.sha256(raw_sys).hexdigest()
    notes = [f"input qcsmmu8250.sys sha256={sys_sha}"]
    if sys_sha != STOCK_SYS_SHA256:
        notes.append("WARN: sha256 differs from pinned Kona BSP build; verifying exact function bytes")

    patched_sys, sys_notes = patch_sys_bytes(raw_sys)
    patched_inf, inf_notes = patch_inf_bytes(src_inf.read_bytes())
    notes.extend(sys_notes)
    notes.extend(inf_notes)

    out_dir.mkdir(parents=True, exist_ok=True)
    if out_dir.resolve() != src_dir.resolve():
        for item in src_dir.iterdir():
            if item.is_file() and item.name.lower() != "qcsmmu8250.cat":
                shutil.copy2(item, out_dir / item.name)
    else:
        cat = src_dir / "qcsmmu8250.cat"
        if cat.is_file():
            cat.rename(src_dir / "qcsmmu8250.cat.orig")

    (out_dir / "qcsmmu8250.sys").write_bytes(patched_sys)
    (out_dir / "qcsmmu8250.inf").write_bytes(patched_inf)
    notes.append(f"output qcsmmu8250.sys sha256={hashlib.sha256(patched_sys).hexdigest()}")

    if emit_reg:
        inf_text, _ = _decode_inf(patched_inf)
        emit_reg_files(inf_text, out_dir / "qcsmmu_service.reg", out_dir / "qcsmmu_dev.reg")
        notes.append("emitted qcsmmu_service.reg and qcsmmu_dev.reg")

    return notes


def self_check() -> None:
    """Validate patcher logic on a synthetic ARM64 PE and INF without proprietary bytes."""
    # Build minimal ARM64 PE32+ with .text mapped at RVA 0x1000, file offset 0x400
    buf = bytearray(0x20000)
    buf[0:2] = b"MZ"
    struct.pack_into("<I", buf, 0x3C, 0x80)
    pe = 0x80
    buf[pe : pe + 4] = b"PE\x00\x00"
    struct.pack_into("<HHIIIHH", buf, pe + 4, 0xAA64, 1, 0, 0, 0, 0xF0, 0x22)
    opt = pe + 24
    struct.pack_into("<H", buf, opt, 0x020B)
    sec_off = opt + 0xF0
    struct.pack_into("<8sIIII", buf, sec_off, b".text\x00\x00\x00", 0x1F000, 0x1000, 0x1F000, 0x400)
    # Place exact stock stubs at RVA 0x11ff8 and 0x12ec0
    buf[0x400 + (WRITE_IMPL1_VA - 0x1000) : 0x400 + (WRITE_IMPL1_VA - 0x1000) + len(WRITE_IMPL1_ORIG)] = WRITE_IMPL1_ORIG
    buf[0x400 + (SET_PRR_VA - 0x1000) : 0x400 + (SET_PRR_VA - 0x1000) + len(SET_PRR_ORIG)] = SET_PRR_ORIG
    # Append fake Authenticode trailer
    trailer_off = len(buf)
    buf.extend(b"\xde\xad\xbe\xef" * 4)
    struct.pack_into("<II", buf, opt + 112 + 4 * 8, trailer_off, 16)

    patched, notes = patch_sys_bytes(bytes(buf))
    assert len(patched) == trailer_off, "Trailer should be stripped"
    _, opt2, _, secs2 = _parse_pe(patched)
    assert struct.unpack_from("<I", patched, opt2 + 64)[0] == compute_pe_checksum(patched, opt2)
    # Idempotent check
    patched2, notes2 = patch_sys_bytes(patched)
    assert patched2 == patched and any("already patched" in n for n in notes2)
    # Wrong-build safety check
    bad = bytearray(buf)
    bad[0x400 + (SET_PRR_VA - 0x1000)] ^= 0xFF
    try:
        patch_sys_bytes(bytes(bad))
        raise AssertionError("Should refuse mismatched bytes")
    except ValueError:
        pass

    sample_inf = (
        "[Version]\r\nCatalogFile = qcsmmu8250.cat\r\n"
        "[SMMU_Hardware_Registry_Base_RS3]\r\n"
        'HKR, Parameters\\1\\OFFI, "OFFSETS", %REG_BINARY%, 0x00, 0x01, 0xFF, 0x03, 0xFF, 0x06, 0x08\r\n'
        "[SMMU_Hardware_Registry_Base]\r\n"
        'HKR, Parameters\\1\\OFFI, "OFFSETS", %REG_BINARY%, 0x00, 0x01, 0xFF, 0x03, 0xFF, 0x06, 0x08\r\n'
        "[SMMU_V2_Registry_Settings_Static]\r\n"
        'HKR, 1\\S2CB\\0x03\\0x04\\0x00, "MAP", %REG_BINARY%, 0xFF, 0x00, 0x00, 0x04, 0x01\r\n'
    )
    pinf, _ = patch_inf_bytes(b"\xff\xfe" + sample_inf.encode("utf-16-le"))
    assert pinf.startswith(b"\xff\xfe")
    ptxt, _ = _decode_inf(pinf)
    assert "0x06" not in ptxt and ptxt.count("0x00, 0x01, 0xFF, 0x03, 0xFF, 0xFF, 0x08") == 2
    assert "; pipa local patch: CatalogFile = qcsmmu8250.cat" in ptxt

    with tempfile.TemporaryDirectory() as td:
        svc_r = Path(td) / "svc.reg"
        dev_r = Path(td) / "dev.reg"
        emit_reg_files(ptxt, svc_r, dev_r)
        assert "00,01,ff,03,ff,ff,08" in svc_r.read_text(encoding="utf-8").lower()
        assert "ff,00,00,04,01" in dev_r.read_text(encoding="utf-8").lower()

    print("[OK] patch_qcsmmu.py self-check passed")


def main() -> int:
    ap = argparse.ArgumentParser(description="Locally patch Kona BSP SOC\\SMMU for Xiaomi Pad 6 (pipa).")
    ap.add_argument("src_dir", nargs="?", help="Path to Drivers/SOC/SMMU")
    ap.add_argument("--out-dir", help="Output directory (defaults to modifying src_dir in place)")
    ap.add_argument("--emit-reg", action="store_true", help="Also emit qcsmmu_service.reg and qcsmmu_dev.reg")
    ap.add_argument("--self-check", action="store_true", help="Run synthetic unit check")
    args = ap.parse_args()

    if args.self_check:
        self_check()
        return 0
    if not args.src_dir:
        ap.error("src_dir is required unless --self-check is passed")

    src = Path(args.src_dir)
    out = Path(args.out_dir) if args.out_dir else src
    for line in patch_smmu_dir(src, out, emit_reg=args.emit_reg):
        print(line)
    return 0


if __name__ == "__main__":
    sys.exit(main())
