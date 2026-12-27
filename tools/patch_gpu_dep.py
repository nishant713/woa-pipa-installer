#!/usr/bin/env python3
"""Trim unstarted SM8250 dependencies from GPU0._DEP in pipa DSDT.aml or Mu-pipa.img.

On clean installs without Nishant's non-redistributable patched qcsmmu8250 / qciommu8250 /
qcpil8250 / QcTrEE8250 drivers, Windows acpi.sys refuses to enumerate GPU0
(ACPI\\VEN_QCOM&DEV_253A) because these entries in GPU0._DEP sit unstarted:
  - MMU0 / MMU1 (ACPI\\QCOM255C\\0, \\1 - qcsmmu8250)
  - IMM0 / IMM1 (ACPI\\QCOM255D\\0, \\1 - qciommu8250)
  - PILC        (ACPI\\QCOM255E\\64    - qcpil8250)
  - TREE        (ACPI\\QCOM2531        - QcTrEE8250)

Do NOT install stock unpatched qcsmmu8250 from the Kona BSP: it writes 0x3DA6008 on pipa
and hard-hangs the CPU (CLOCK_WATCHDOG_TIMEOUT).

This tool performs a same-length in-place replacement (matching make_pipa_k.py --pipa-spi4):
  - mode 1: patch a raw DSDT.aml file in-place (recomputes DSDT ACPI checksum)
  - mode 2: unpack Mu-pipa.img (Android boot -> gzip -> EDK2 FV -> LZMA GUID section ->
            inner FV -> DSDT.aml), patch GPU0._DEP, recompute DSDT & outer FFS checksums,
            and repack a valid Mu-pipa.img preserving the exact original DTB.

Usage:
  patch_gpu_dep.py <input DSDT.aml or Mu-pipa.img> <output> [--target PEP0|SCM0]
                   [--strict-pep-scm] [--also-qwln-usba]
  patch_gpu_dep.py --self-check
"""

from __future__ import annotations

import gzip
import hashlib
import lzma
import struct
import sys
import tempfile
import zlib
from pathlib import Path

LZMA_CUSTOM_GUID = bytes.fromhex("98584eee143959429d6edc7bd79403cf")
BLOCKED_GPU_DEPS = (b"MMU0", b"MMU1", b"IMM0", b"IMM1", b"PILC", b"TREE")
OPTIONAL_PMIC_RPEN = (b"PMIC", b"RPEN")


def parse_gpu0_dep(dsdt: bytes) -> tuple[int, list[bytes]]:
    """Return (offset_of_first_dep_entry, list_of_10byte_refs) for GPU0._DEP."""
    gpu = dsdt.find(b"GPU0\x08_HID")
    if gpu < 0:
        raise ValueError("Device (GPU0) _HID not found in DSDT")
    dep = dsdt.find(b"_DEP\x12", gpu)
    if dep < 0 or dep - gpu > 256:
        raise ValueError("GPU0._DEP PackageOp not found near GPU0")
    b0 = dsdt[dep + 5]
    bc = b0 >> 6
    if bc == 0:
        plen = b0 & 0x3F
        hdr_len = 1
    elif bc == 1:
        plen = (b0 & 0x0F) | (dsdt[dep + 6] << 4)
        hdr_len = 2
    else:
        raise ValueError(f"Unsupported _DEP PkgLength encoding: {b0:#x}")
    num_elem = dsdt[dep + 5 + hdr_len]
    entries_start = dep + 5 + hdr_len + 1
    if plen != hdr_len + 1 + num_elem * 10:
        raise ValueError(
            f"Unexpected GPU0._DEP layout (plen={plen}, hdr_len={hdr_len}, num_elem={num_elem})"
        )
    refs = [dsdt[entries_start + i * 10 : entries_start + (i + 1) * 10] for i in range(num_elem)]
    return entries_start, refs


def patch_dsdt_bytes(
    dsdt_bytes: bytes,
    target: bytes = b"PEP0",
    strict_pep_scm: bool = False,
    also_qwln_usba: bool = False,
) -> tuple[bytes, list[str]]:
    """Patch GPU0._DEP in-place and recompute DSDT checksum."""
    assert len(target) == 4 and target.isalnum()
    d = bytearray(dsdt_bytes)
    if d[:4] != b"DSDT":
        raise ValueError("Not a DSDT ACPI table")
    tbl_len = struct.unpack_from("<I", d, 4)[0]
    if tbl_len != len(d):
        raise ValueError(f"DSDT length mismatch: header={tbl_len}, actual={len(d)}")

    changes: list[str] = []
    start, refs = parse_gpu0_dep(bytes(d))
    replace_set = set(BLOCKED_GPU_DEPS)
    if strict_pep_scm:
        replace_set.update(OPTIONAL_PMIC_RPEN)

    for idx, ref in enumerate(refs):
        if not ref.startswith(b"\\._SB_") or len(ref) != 10:
            raise ValueError(f"Unexpected GPU0._DEP[{idx}] entry: {ref!r}")
        name = ref[6:10]
        if name in replace_set:
            off = start + idx * 10 + 6
            d[off : off + 4] = target
            changes.append(f"GPU0._DEP[{idx}] {name.decode()} -> {target.decode()}")

    if also_qwln_usba:
        qw = bytes(d).find(b"QWLN")
        while qw != -1:
            if b"_DEP\x12" in bytes(d[qw : qw + 64]):
                qj = bytes(d).find(b"_DEP\x12", qw)
                seg = bytes(d[qj : qj + 32])
                m = seg.find(b"_SB_MMU0")
                if m > 0:
                    d[qj + m + 4 : qj + m + 8] = target
                    changes.append(f"QWLN._DEP MMU0 -> {target.decode()}")
                break
            qw = bytes(d).find(b"QWLN", qw + 1)

        ua = bytes(d).find(b"USBA\x08_DEP")
        if ua != -1:
            seg = bytes(d[ua : ua + 32])
            m = seg.find(b"_SB_IMM0")
            if m > 0:
                d[ua + m + 4 : ua + m + 8] = target
                changes.append(f"USBA._DEP IMM0 -> {target.decode()}")

    # Recompute ACPI 8-bit table checksum at offset 9
    d[9] = 0
    d[9] = (-sum(d)) & 0xFF
    assert (sum(d) & 0xFF) == 0
    return bytes(d), changes


def _find_valid_dsdt_offset(buf: bytes) -> tuple[int, int]:
    pos = 0
    while True:
        di = buf.find(b"DSDT", pos)
        if di < 0:
            raise ValueError("No valid DSDT table found inside EDK2 inner FV")
        if di + 36 <= len(buf):
            length = struct.unpack_from("<I", buf, di + 4)[0]
            if 50000 < length < 1000000 and di + length <= len(buf):
                if (sum(buf[di : di + length]) & 0xFF) == 0:
                    return di, length
        pos = di + 1


def _update_ffs_header_checksum(buf: bytearray, ffs_start: int) -> None:
    buf[ffs_start + 16] = 0
    s = (sum(buf[ffs_start : ffs_start + 17]) + sum(buf[ffs_start + 18 : ffs_start + 23])) & 0xFF
    buf[ffs_start + 16] = (-s) & 0xFF
    check = (sum(buf[ffs_start : ffs_start + 17]) + sum(buf[ffs_start + 18 : ffs_start + 23])) & 0xFF
    assert check == 0


def _recompute_boot_img_id(hdr: bytearray, kern: bytes, ramdisk: bytes, second: bytes, rec_dtbo: bytes) -> None:
    h = hashlib.sha1()
    h.update(kern)
    h.update(struct.pack("<I", len(kern)))
    h.update(ramdisk)
    h.update(struct.pack("<I", len(ramdisk)))
    h.update(second)
    h.update(struct.pack("<I", len(second)))
    if len(rec_dtbo) > 0:
        h.update(rec_dtbo)
        h.update(struct.pack("<I", len(rec_dtbo)))
    digest = h.digest()
    hdr[576 : 576 + 20] = digest


def patch_mu_pipa_img(
    img_bytes: bytes,
    target: bytes = b"PEP0",
    strict_pep_scm: bool = False,
    also_qwln_usba: bool = False,
) -> tuple[bytes, list[str]]:
    """Unpack Mu-pipa.img, patch embedded DSDT.aml GPU0._DEP, and repack cleanly."""
    if img_bytes[:8] != b"ANDROID!":
        raise ValueError("Input image does not start with ANDROID! magic")

    ksize, _, rsize, _, ssize, _, _, psize, hver = struct.unpack_from("<IIIIIIIII", img_bytes, 8)
    k_off = psize
    kern = img_bytes[k_off : k_off + ksize]

    r_pages = (ksize + psize - 1) // psize
    r_off = k_off + r_pages * psize
    ramdisk = img_bytes[r_off : r_off + rsize]
    s_pages = (rsize + psize - 1) // psize
    s_off = r_off + s_pages * psize
    second = img_bytes[s_off : s_off + ssize]
    tail_off = s_off + ((ssize + psize - 1) // psize) * psize
    tail = img_bytes[tail_off:]

    # Decompress EDK2 FD + capture exact trailing DTB
    decomp = zlib.decompressobj(16 + zlib.MAX_WBITS)
    fd_orig = decomp.decompress(kern)
    dtb = decomp.unused_data
    fd = bytearray(fd_orig)

    # Locate outer FV & LZMA GUID-defined section
    fvh_off = bytes(fd).find(b"_FVH")
    if fvh_off < 40:
        raise ValueError("Outer EDK2 FV header not found")
    fv_start = fvh_off - 40
    fv_len = struct.unpack_from("<Q", fd, fv_start + 32)[0]
    fv_end = fv_start + fv_len

    goff = bytes(fd).find(LZMA_CUSTOM_GUID)
    if goff < 28:
        raise ValueError("LZMA custom guided section not found in outer FV")
    sec_start = goff - 4
    ffs_start = sec_start - 24
    old_sec_size = int.from_bytes(fd[sec_start : sec_start + 3], "little")
    old_ffs_size = int.from_bytes(fd[ffs_start + 20 : ffs_start + 23], "little")
    if fd[ffs_start + 19] != 0x00:
        raise ValueError(f"Unsupported outer FFS attributes {fd[ffs_start + 19]:#x} (expected 0x00)")
    data_off, _ = struct.unpack_from("<HH", fd, goff + 16)
    lz_start = sec_start + data_off
    lz_orig = bytes(fd[lz_start : sec_start + old_sec_size])

    # Parse original LZMA1 properties so we match EDK2 LzmaCompress exactly
    props = lz_orig[0]
    pb = props // 45
    rem = props % 45
    lp = rem // 9
    lc = rem % 9
    dict_size = struct.unpack_from("<I", lz_orig, 1)[0]
    uncomp_size = struct.unpack_from("<Q", lz_orig, 5)[0]

    inner = bytearray(lzma.decompress(lz_orig))
    if len(inner) != uncomp_size:
        raise ValueError(f"Inner FV size mismatch: {len(inner)} != {uncomp_size}")

    di, dlen = _find_valid_dsdt_offset(bytes(inner))
    patched_dsdt, changes = patch_dsdt_bytes(
        bytes(inner[di : di + dlen]),
        target=target,
        strict_pep_scm=strict_pep_scm,
        also_qwln_usba=also_qwln_usba,
    )
    if not changes:
        return img_bytes, []
    inner[di : di + dlen] = patched_dsdt

    # Recompress with identical LZMA1 parameters (bt4/nice=273 matches or beats EDK2 LzmaCompress)
    lz_new = bytearray(
        lzma.compress(
            bytes(inner),
            format=lzma.FORMAT_ALONE,
            filters=[
                {
                    "id": lzma.FILTER_LZMA1,
                    "lc": lc,
                    "lp": lp,
                    "pb": pb,
                    "dict_size": dict_size,
                    "mode": lzma.MODE_NORMAL,
                    "mf": lzma.MF_BT4,
                    "nice_len": 273,
                    "depth": 0,
                }
            ],
        )
    )
    # Python FORMAT_ALONE writes 0xFFFFFFFFFFFFFFFF for streamed data; EDK2 expects exact length
    struct.pack_into("<Q", lz_new, 5, len(inner))

    new_sec_size = data_off + len(lz_new)
    new_ffs_size = 24 + new_sec_size
    if ffs_start + new_ffs_size > fv_end:
        raise ValueError(
            f"Recompressed FV overflows outer FV by {ffs_start + new_ffs_size - fv_end} bytes"
        )

    old_ffs_end = ffs_start + old_ffs_size
    new_ffs_end = ffs_start + new_ffs_size
    if new_ffs_end > old_ffs_end:
        if any(b != 0xFF for b in fd[old_ffs_end:new_ffs_end]):
            raise ValueError("Refusing to overwrite non-0xFF bytes in outer FV slack")

    # Write new LZMA stream + pad remaining FFS slack with 0xFF
    fd[lz_start : lz_start + len(lz_new)] = lz_new
    if new_ffs_end < old_ffs_end:
        fd[new_ffs_end:old_ffs_end] = b"\xff" * (old_ffs_end - new_ffs_end)

    # Update GUID section size, FFS size, and FFS header checksum (data_ck stays 0xAA since attr=0x00)
    fd[sec_start : sec_start + 3] = new_sec_size.to_bytes(3, "little")
    fd[ffs_start + 20 : ffs_start + 23] = new_ffs_size.to_bytes(3, "little")
    _update_ffs_header_checksum(fd, ffs_start)

    # Re-gzip FD with deterministic mtime=0 and append exact original DTB
    new_kern = gzip.compress(bytes(fd), compresslevel=9, mtime=0) + dtb

    # Rebuild Android boot image preserving header metadata and page alignment
    hdr = bytearray(img_bytes[:psize])
    struct.pack_into("<I", hdr, 8, len(new_kern))
    _recompute_boot_img_id(hdr, new_kern, ramdisk, second, b"")

    def pad(data: bytes) -> bytes:
        rem_p = len(data) % psize
        return data if rem_p == 0 else data + b"\x00" * (psize - rem_p)

    out = bytes(hdr) + pad(new_kern) + pad(ramdisk) + (pad(second) if second else b"") + tail
    return out, changes


def verify_mu_pipa_img(img_bytes: bytes, forbidden: tuple[bytes, ...] = BLOCKED_GPU_DEPS) -> list[bytes]:
    ksize = struct.unpack_from("<I", img_bytes, 8)[0]
    psize = struct.unpack_from("<I", img_bytes, 36)[0]
    dec = zlib.decompressobj(16 + zlib.MAX_WBITS)
    fd = dec.decompress(img_bytes[psize : psize + ksize])
    goff = fd.find(LZMA_CUSTOM_GUID)
    sec_start = goff - 4
    ffs_start = sec_start - 24
    sec_size = int.from_bytes(fd[sec_start : sec_start + 3], "little")
    data_off, _ = struct.unpack_from("<HH", fd, goff + 16)
    s_hdr = (sum(fd[ffs_start : ffs_start + 17]) + sum(fd[ffs_start + 18 : ffs_start + 23])) & 0xFF
    assert s_hdr == 0, f"Outer FFS header checksum failed: {s_hdr:#x}"
    inner = lzma.decompress(fd[sec_start + data_off : sec_start + sec_size])
    di, dlen = _find_valid_dsdt_offset(inner)
    _, refs = parse_gpu0_dep(inner[di : di + dlen])
    names = [r[6:10] for r in refs]
    still_bad = [n for n in names if n in forbidden]
    assert not still_bad, f"Forbidden deps still present in GPU0._DEP: {still_bad}"
    return names


def _self_test() -> None:
    # Build a synthetic DSDT containing GPU0._HID + GPU0._DEP (10 entries matching SM8250)
    deps = [b"MMU0", b"MMU1", b"IMM0", b"IMM1", b"PEP0", b"PMIC", b"PILC", b"RPEN", b"TREE", b"SCM0"]
    dep_body = b"\x0a" + b"".join(b"\\._SB_" + n for n in deps)
    plen = 2 + len(dep_body)
    b0 = 0x40 | (plen & 0x0F)
    b1 = plen >> 4
    aml = bytearray(b"DSDT\x00\x00\x00\x00\x02\x00OEMID1OEMTBLID\x01\x00\x00\x00INTL\x01\x00\x00\x00")
    aml += b"GPU0\x08_HID\rQCOM253A\x00_DEP\x12" + bytes([b0, b1]) + dep_body
    struct.pack_into("<I", aml, 4, len(aml))
    aml[9] = (-sum(aml)) & 0xFF

    patched, changes = patch_dsdt_bytes(bytes(aml), target=b"PEP0")
    assert len(changes) == 6, changes
    assert len(patched) == len(aml)
    assert (sum(patched) & 0xFF) == 0
    _, after_refs = parse_gpu0_dep(patched)
    after_names = [r[6:10] for r in after_refs]
    for bad in BLOCKED_GPU_DEPS:
        assert bad not in after_names, f"{bad} still present"
    assert b"PEP0" in after_names and b"SCM0" in after_names
    print(f"[OK] patch_gpu_dep self-test passed ({len(changes)} GPU0._DEP entries trimmed -> {[n.decode() for n in after_names]})")


def main() -> int:
    if "--self-check" in sys.argv:
        _self_test()
        return 0
    args = [a for a in sys.argv[1:] if not a.startswith("--")]
    if len(args) < 2:
        print(__doc__)
        return 2
    src, dst = Path(args[0]), Path(args[1])
    target = b"PEP0"
    for a in sys.argv[1:]:
        if a.startswith("--target="):
            target = a.split("=", 1)[1].encode("ascii")
    strict = "--strict-pep-scm" in sys.argv
    also_qu = "--also-qwln-usba" in sys.argv

    raw = src.read_bytes()
    if raw[:4] == b"DSDT":
        out, changes = patch_dsdt_bytes(raw, target=target, strict_pep_scm=strict, also_qwln_usba=also_qu)
        dst.write_bytes(out)
        print(f"[OK] Patched DSDT {src} -> {dst} ({len(changes)} change(s))")
    elif raw[:8] == b"ANDROID!":
        out, changes = patch_mu_pipa_img(raw, target=target, strict_pep_scm=strict, also_qwln_usba=also_qu)
        forbidden = BLOCKED_GPU_DEPS + (OPTIONAL_PMIC_RPEN if strict else ())
        final_names = verify_mu_pipa_img(out, forbidden=forbidden)
        dst.write_bytes(out)
        print(f"[OK] Patched Mu-pipa.img {src} -> {dst} ({len(out)} bytes, {len(changes)} change(s))")
        print(f"     GPU0._DEP now: {[n.decode() for n in final_names]}")
    else:
        raise ValueError(f"Unrecognized input file format (magic: {raw[:8]!r})")
    for c in changes:
        print(f"  - {c}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
