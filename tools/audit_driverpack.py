#!/usr/bin/env python3
"""Cross-platform privacy, secret, firmware, and PE signature auditor for pipa driverpack/."""
import os, re, struct, sys

ALLOWED_USERS = {"public", "runner"}
FORBIDDEN_EXTS = {".pfx", ".p12", ".key", ".pem"}
FORBIDDEN_FW_RX = re.compile(
    r"^(adsp|slpi|venus)\.(mdt|b\d\d)$|^ht(btfw20\.tlv|nv20\.bin)$|"
    r"^aw88230|^nt36532_(csot|tianma)|^a650_(gmu|sqe|zap)|^bd_pipa|^mu-.*\.img$",
    re.I,
)
PATH_PATTERNS = [
    re.compile(rb"[A-Za-z]:\\[Uu]sers\\([A-Za-z0-9._-]+)"),
    re.compile(rb"/home/([A-Za-z0-9._-]+)"),
    re.compile(rb"/mnt/[a-z]/[Uu]sers/([A-Za-z0-9._-]+)"),
]
UTF16_USER_RX = re.compile(r"[A-Za-z]:\\[Uu]sers\\([A-Za-z0-9._-]+)".encode("utf-16le"))


def pe_info(data: bytes):
    if len(data) < 0x40 or data[:2] != b"MZ":
        return None
    pe_off = struct.unpack_from("<I", data, 0x3C)[0]
    if pe_off + 24 > len(data) or data[pe_off : pe_off + 4] != b"PE\0\0":
        return None
    opt_off = pe_off + 24
    magic = struct.unpack_from("<H", data, opt_off)[0]
    if magic != 0x20B:
        return {"pe": "non-PE32+"}
    dd_off = opt_off + 112
    sec_rva, sec_sz = struct.unpack_from("<II", data, dd_off + 4 * 8)
    mach = struct.unpack_from("<H", data, pe_off + 4)[0]
    return {"arch": f"0x{mach:x}", "signed": sec_sz > 0}


def audit(root: str) -> int:
    issues = []
    warnings = []
    count = 0
    for dirpath, _, filenames in os.walk(root):
        for fn in sorted(filenames):
            count += 1
            p = os.path.join(dirpath, fn)
            rel = os.path.relpath(p, root)
            low = fn.lower()
            ext = os.path.splitext(low)[1]

            if ext in FORBIDDEN_EXTS:
                issues.append(f"[SECRET] Forbidden private key/cert file: {rel}")
            if FORBIDDEN_FW_RX.search(low):
                issues.append(f"[FIRMWARE] Non-redistributable firmware/UEFI file: {rel}")

            data = open(p, "rb").read()
            if b"PRIVATE KEY" in data:
                issues.append(f"[SECRET] Contains PRIVATE KEY marker: {rel}")

            leaked = set()
            for rx in PATH_PATTERNS:
                for m in rx.findall(data):
                    user = m.decode("latin1", "replace")
                    if user.lower() not in ALLOWED_USERS:
                        leaked.add(user)
            for m in UTF16_USER_RX.findall(data):
                user = m.decode("utf-16le", "replace")
                if user.lower() not in ALLOWED_USERS:
                    leaked.add(user)
            if leaked:
                issues.append(f"[PRIVACY] Embedded local username path(s) in {rel}: {sorted(leaked)}")

            if ext in {".sys", ".dll", ".exe"}:
                info = pe_info(data)
                if info and info.get("arch") == "0xaa64" and not info.get("signed") and ext == ".sys":
                    warnings.append(f"[UNSIGNED] ARM64 driver is not Authenticode-signed: {rel}")
                if "dbyvenus.sys" == low:
                    warnings.append(f"[LICENSE] Confirm origin/license of {rel} before public release")
                if "adreno650" in rel.lower() and ext in {".sys", ".dll"}:
                    pass

    if os.path.isdir(os.path.join(root, "inf", "adreno650")):
        warnings.append("[AGPL-3.0] inf/adreno650 present: include/link exact matching source code in release")

    print(f"Scanned {count} files in {root}")
    for w in warnings:
        print("  WARN ", w)
    for i in issues:
        print("  FAIL ", i)

    if issues:
        print(f"\nAUDIT FAILED ({len(issues)} issue(s), {len(warnings)} warning(s))")
        return 1
    print(f"\nAUDIT PASSED (0 blocking issues, {len(warnings)} warning(s))")
    return 0


if __name__ == "__main__":
    if len(sys.argv) != 2:
        print("Usage: audit_driverpack.py <path-to-driverpack>")
        raise SystemExit(2)
    raise SystemExit(audit(sys.argv[1]))
