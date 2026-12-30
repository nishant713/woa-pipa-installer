#!/usr/bin/env python3
"""Core Linux backend for Xiaomi Pad 6 (pipa) Windows 11 ARM64 One-Click Installer.

Provides full parity with the Windows PowerShell core modules:
  - Auto-download & SHA256 verification of driverpack, boot_partitions.img, Mu-pipa.img, Kona BSP, GPU firmware
  - ADB / Fastboot / USB 4096-byte GPT disk detection (never guesses internal drives)
  - Read-only MD5-verified partition backup (<= 512 MiB)
  - Pure-Python FAT12/16/32 firmware extractor + adb /vendor/firmware & persist pull
  - Safe 4096-byte / 1 MiB aligned GPT auto-partitioning in TWRP (Auto / WindowsOnly / DualBoot / Skip)
  - TWRP USB Mass Storage export (core/msc_sda.sh)
  - mkfs.vfat / mkfs.ntfs formatting + wimlib-imagex info/apply with live percentage callback
  - unattend.xml + offline SYSTEM/SOFTWARE registry tweaks via hivexregedit
  - Exact-path firmware deployment + staged Kona BSP & driverpack + C:\\pipa\\linux_postinstall.ps1
  - Safe fastboot boot, guarded boot_a flash, emergency restore, log collector, registry snapshot/undo
"""

from __future__ import annotations

import datetime
import hashlib
import json
import mmap
import os
import re
import shutil
import struct
import subprocess
import tempfile
import threading
import time
import urllib.error
import urllib.request
import xml.sax.saxutils as xmlutils
import zipfile
from dataclasses import dataclass, field
from pathlib import Path
from typing import Callable, Optional

from pipa_bcd import install_efi_boot_files, parse_gpt_from_path, set_bcd_debug_flag

REPO_ROOT = Path(__file__).resolve().parent.parent
CORE_DIR = REPO_ROOT / "core"

CONST = {
    "ufs_256_size": 253461790720,
    "default_esp_size": 1073741824,
    "default_win_size": 241330814976,
    "max_boot_a_size": 201326592,  # 192 MiB
    "max_backup_bytes": 536870912,  # 512 MiB
    "kona_bsp_commit": "22221a09e02cb7054792427af60299b1c34d3c3e",
    "kona_bsp_zip_url": "https://github.com/WOA-Project/windows_silicon_qcom_kona/archive/22221a09e02cb7054792427af60299b1c34d3c3e.zip",
    "installer_release_api": "https://api.github.com/repos/nishant713/woa-pipa-installer/releases/latest",
    "twrp_fallback_url": "https://github.com/nishant713/woa-pipa-installer/releases/download/v1.0.0/boot_partitions.img",
    "twrp_fallback_sha256": "47f8440ad8635dc0d030f2318fb6dbc85d7f106f01620396085c0565f6c944c8",
    "uefi_fallback_url": "https://github.com/nishant713/woa-pipa-installer/releases/download/v1.0.0/Mu-pipa.img",
    "uefi_fallback_sha256": "0dc5bc92d1fd3b11525d9c2fa3c623220a1b9839e2911c45f3fa0e599fabdc6f",
    "driverpack_fallback_url": "https://github.com/nishant713/woa-pipa-installer/releases/download/v1.0.0/pipa-driverpack-v1.0.0.zip",
    "driverpack_fallback_sha256": "f3e354eb0991792a99bfbcac1990fec71d15995c2d965e0c43b4b9e973f569da",
    "pipagpu_release_api": "https://api.github.com/repos/nishant713/woa-pipa-installer/releases/tags/pipagpu-v1.0.0",
    "pipagpu_fallback_url": "https://github.com/nishant713/woa-pipa-installer/releases/download/pipagpu-v1.0.0/pipagpu.sys",
    "pipagpu_fallback_sha256": "85498d784c12121d1de84945811590f8d0710fc230c8bd7adef7c9f9a7a4ce9c",
    "linux_fw_base_url": "https://git.kernel.org/pub/scm/linux/kernel/git/firmware/linux-firmware.git/plain/qcom",
}

# One release is one matched set: every download comes from the release this copy belongs to, not from "latest".
_mf = REPO_ROOT / "release-manifest.json"
if _mf.is_file():
    _m = json.loads(_mf.read_text(encoding="utf-8"))
    CONST["release_tag"] = _m["release_tag"]
    CONST["installer_release_api"] = f"https://api.github.com/repos/nishant713/woa-pipa-installer/releases/tags/{_m['release_tag']}"
    for _k, _c in (("recovery", "twrp"), ("uefi", "uefi"), ("driverpack", "driverpack")):
        CONST[f"{_c}_fallback_url"] = _m[_k]["url"]
        CONST[f"{_c}_fallback_sha256"] = _m[_k]["sha256"]

FW_REGEX = re.compile(r"^(adsp|slpi|venus)\.(mdt|b\d\d)$|^ht(btfw20\.tlv|nv20\.bin)$|^(amss20|m3|regdb)\.bin$", re.I)

LogFn = Callable[[str, str], None]
ProgFn = Callable[[float, str], None]


@dataclass
class TaskContext:
    log_fn: LogFn = lambda msg, lvl="INFO": print(f"[{lvl}] {msg}")
    prog_fn: ProgFn = lambda pct, status="": None
    log_file: Optional[Path] = None
    cancel_event: threading.Event = field(default_factory=threading.Event)

    def log(self, message: str, level: str = "INFO") -> None:
        ts = datetime.datetime.now().strftime("%H:%M:%S")
        line = f"[{ts}] [{level}] {message}"
        if self.log_file:
            try:
                self.log_file.parent.mkdir(parents=True, exist_ok=True)
                with open(self.log_file, "a", encoding="utf-8") as f:
                    f.write(line + "\n")
            except OSError:
                pass
        self.log_fn(line, level)

    def progress(self, percent: float, status: str = "") -> None:
        self.prog_fn(percent, status)

    def check_cancel(self) -> None:
        if self.cancel_event.is_set():
            raise InterruptedError("Cancelled by user.")


@dataclass
class FastbootInfo:
    serial: str
    product: str
    unlocked_raw: str
    unlocked: bool
    current_slot: str
    boot_a_size: int
    is_pipa: bool


@dataclass
class AdbInfo:
    serial: str
    mode: str
    product: str
    is_pipa: bool


@dataclass
class DiskPartitionInfo:
    number: int
    path: str
    size_bytes: int
    fstype: str
    partlabel: str
    partuuid: str
    mountpoint: str


@dataclass
class UfsDiskInfo:
    path: str
    model: str
    size_bytes: int
    logical_sector_size: int
    transport: str
    is_gpt: bool
    esp_part: Optional[DiskPartitionInfo]
    win_part: Optional[DiskPartitionInfo]
    partitions: list[DiskPartitionInfo]

    @property
    def size_gib(self) -> float:
        return round(self.size_bytes / (1024**3), 2)


def sha256_file(path: str | os.PathLike) -> str:
    h = hashlib.sha256()
    with open(path, "rb") as f:
        while chunk := f.read(1024 * 1024):
            h.update(chunk)
    return h.hexdigest().lower()


def md5_file(path: str | os.PathLike) -> str:
    h = hashlib.md5()
    with open(path, "rb") as f:
        while chunk := f.read(1024 * 1024):
            h.update(chunk)
    return h.hexdigest().lower()


def check_linux_dependencies() -> dict[str, Optional[str]]:
    bins = [
        "adb",
        "fastboot",
        "wimlib-imagex",
        "mkfs.vfat",
        "mkfs.ntfs",
        "hivexregedit",
        "sgdisk",
        "parted",
        "lsblk",
        "7z",
    ]
    return {b: shutil.which(b) for b in bins}


def run_cmd(args: list[str], timeout: Optional[int] = 60, check: bool = False) -> subprocess.CompletedProcess:
    res = subprocess.run(args, capture_output=True, text=True, timeout=timeout)
    if check and res.returncode != 0:
        raise RuntimeError(f"Command failed ({' '.join(args)}): exit {res.returncode}\n{res.stderr.strip()}")
    return res


def _download_file(url: str, dest: Path, ctx: TaskContext, label: str, timeout: int = 300) -> Path:
    dest.parent.mkdir(parents=True, exist_ok=True)
    tmp = Path(str(dest) + ".part")
    req = urllib.request.Request(url, headers={"User-Agent": "woa-pipa-installer-linux"})
    try:
        with urllib.request.urlopen(req, timeout=timeout) as resp:
            total = int(resp.headers.get("Content-Length") or 0)
            read = 0
            last_pct = -1
            with open(tmp, "wb") as out:
                while True:
                    ctx.check_cancel()
                    chunk = resp.read(256 * 1024)
                    if not chunk:
                        break
                    out.write(chunk)
                    read += len(chunk)
                    if total > 0:
                        pct = int((read / total) * 100)
                        if pct != last_pct and pct % 2 == 0:
                            last_pct = pct
                            ctx.progress(pct, f"Downloading {label}: {pct}%")
        tmp.replace(dest)
        return dest
    except Exception:
        tmp.unlink(missing_ok=True)
        raise


def _query_latest_release_asset(pattern: str) -> tuple[Optional[str], Optional[str], Optional[str]]:
    """Return (download_url, sha256_or_none, tag_name) from the release this installer belongs to."""
    req = urllib.request.Request(CONST["installer_release_api"], headers={"User-Agent": "woa-pipa-installer-linux"})
    try:
        with urllib.request.urlopen(req, timeout=20) as resp:
            data = json.loads(resp.read().decode("utf-8"))
        tag = data.get("tag_name")
        rx = re.compile(pattern, re.I)
        for asset in data.get("assets", []):
            name = asset.get("name", "")
            if rx.search(name):
                url = asset.get("browser_download_url")
                digest = asset.get("digest") or ""
                m = re.match(r"^sha256:([0-9a-fA-F]{64})$", digest)
                sha = m.group(1).lower() if m else None
                return url, sha, tag
    except Exception:
        pass
    return None, None, None


def validate_android_img(path: str | os.PathLike) -> dict:
    p = Path(path)
    if not p.is_file():
        raise FileNotFoundError(f"Image not found: {p}")
    size = p.stat().st_size
    if size <= 0:
        raise ValueError(f"Image is empty: {p}")
    if size > CONST["max_boot_a_size"]:
        raise ValueError(f"Image ({size} bytes) exceeds boot_a limit (192 MiB / {CONST['max_boot_a_size']} bytes).")
    with open(p, "rb") as f:
        magic = f.read(8)
    return {
        "path": str(p.resolve()),
        "size_bytes": size,
        "size_mib": round(size / (1024 * 1024), 2),
        "md5": md5_file(p),
        "sha256": sha256_file(p),
        "is_android_img": magic == b"ANDROID!",
    }


def fetch_release_image(
    kind: str,
    out_dir: Path,
    ctx: TaskContext,
    custom_path: str = "",
) -> Path:
    """Download & SHA256-verify either 'recovery' (boot_partitions.img) or 'uefi' (Mu-pipa.img)."""
    if custom_path and Path(custom_path).is_file():
        info = validate_android_img(custom_path)
        ctx.log(f"Using local {kind} image: {info['path']} ({info['size_mib']} MiB, MD5 {info['md5']})", "OK")
        return Path(info["path"])

    out_dir.mkdir(parents=True, exist_ok=True)
    if kind == "recovery":
        dest = out_dir / "twrp-pipa.img"
        min_bytes = 16 * 1024 * 1024
        pattern = r"(twrp|recovery|boot_partitions).*\.img$"
        fb_url = CONST["twrp_fallback_url"]
        fb_sha = CONST["twrp_fallback_sha256"]
        label = "boot_partitions.img (TWRP)"
    else:
        dest = out_dir / "Mu-pipa.img"
        min_bytes = 512 * 1024
        pattern = r"(Mu-pipa|uefi).*\.img$"
        fb_url = CONST["uefi_fallback_url"]
        fb_sha = CONST["uefi_fallback_sha256"]
        label = "Mu-pipa.img (UEFI)"

    if dest.is_file() and dest.stat().st_size > min_bytes:
        info = validate_android_img(dest)
        if info["is_android_img"] and info["sha256"] == fb_sha:
            ctx.log(f"Using cached {label}: {dest} ({info['size_mib']} MiB, SHA256 {info['sha256']})", "OK")
            return dest

    url, expected_sha, tag = _query_latest_release_asset(pattern)
    if url:
        ctx.log(f"Found verified {kind} asset in GitHub Releases ({tag}): {url.rsplit('/', 1)[-1]}", "INFO")
    else:
        url, expected_sha = fb_url, fb_sha
        ctx.log(f"Using the {label} address in release-manifest.json...", "INFO")

    ctx.log(f"Downloading {label}...", "STEP")
    ctx.progress(5, f"Downloading {label}...")
    tmp = Path(str(dest) + ".part")
    try:
        _download_file(url, tmp, ctx, label, timeout=300)
        info = validate_android_img(tmp)
        if not info["is_android_img"]:
            raise ValueError(f"Downloaded {label} does not start with ANDROID! boot image magic.")
        if expected_sha and info["sha256"] != expected_sha:
            raise ValueError(f"{label} SHA256 mismatch! Expected {expected_sha}, got {info['sha256']}.")
        tmp.replace(dest)
        ctx.log(f"{label} ready & verified: {dest} ({info['size_mib']} MiB, SHA256 {info['sha256']})", "OK")
        ctx.progress(100, f"{label} ready")
        return dest
    finally:
        tmp.unlink(missing_ok=True)


def fetch_driverpack_release(dest_dir: Path, ctx: TaskContext) -> Path:
    url = CONST["driverpack_fallback_url"]
    expected_sha = CONST["driverpack_fallback_sha256"]
    tag = CONST.get("release_tag", "v1.0.0")
    ctx.log(f"Downloading the pipa-driverpack of release {tag}...", "STEP")

    with tempfile.TemporaryDirectory(prefix="pipa_dp_") as td:
        zpath = Path(td) / "pipa-driverpack.zip"
        _download_file(url, zpath, ctx, f"driverpack ({tag})", timeout=300)
        actual_sha = sha256_file(zpath)
        if expected_sha and actual_sha != expected_sha:
            raise ValueError(f"driverpack SHA256 mismatch! Expected {expected_sha}, got {actual_sha}.")
        ctx.log(f"driverpack SHA256 verified: {actual_sha}", "INFO")
        ext = Path(td) / "ext"
        with zipfile.ZipFile(zpath, "r") as zf:
            zf.extractall(ext)
        dp_root = ext if (ext / "inf").is_dir() else next((d for d in ext.iterdir() if d.is_dir() and (d / "inf").is_dir()), None)
        if not dp_root:
            raise RuntimeError("Downloaded driverpack zip did not contain an inf/ folder.")
        if dest_dir.is_dir():
            dest_dir.rename(dest_dir.with_name(dest_dir.name + time.strftime("_old_%Y%m%d_%H%M%S")))
        shutil.copytree(dp_root, dest_dir)
    ctx.log(f"Installed driverpack ({tag}) -> {dest_dir}", "OK")
    ctx.progress(100, "driverpack ready")
    return dest_dir


def fetch_kona_bsp(dest_parent: Path, ctx: TaskContext) -> Path:
    ctx.log("Downloading WOA-Project Kona BSP archive (~270 MB)...", "STEP")
    with tempfile.TemporaryDirectory(prefix="pipa_kona_") as td:
        zpath = Path(td) / "kona.zip"
        _download_file(CONST["kona_bsp_zip_url"], zpath, ctx, "Kona BSP", timeout=600)
        ctx.progress(75, "Extracting Kona BSP archive...")
        ext = Path(td) / "ext"
        with zipfile.ZipFile(zpath, "r") as zf:
            zf.extractall(ext)
        inner = next((d for d in ext.iterdir() if d.is_dir() and (d / "Drivers").is_dir()), None)
        if not inner:
            raise RuntimeError("Downloaded Kona BSP archive did not contain a Drivers/ folder.")
        target = dest_parent / "windows_silicon_qcom_kona"
        if target.exists():
            shutil.rmtree(target)
        dest_parent.mkdir(parents=True, exist_ok=True)
        shutil.move(str(inner), str(target))
        drivers_dir = target / "Drivers"
    ctx.log(f"Kona BSP ready at {drivers_dir}", "OK")
    ctx.progress(100, "Kona BSP ready")
    return drivers_dir


def fetch_redistributable_gpu_fw(out_dir: Path, ctx: TaskContext) -> bool:
    out_dir.mkdir(parents=True, exist_ok=True)
    ok = 0
    for name in ("a650_gmu.bin", "a650_sqe.fw"):
        dest = out_dir / name
        if dest.is_file() and dest.stat().st_size > 0:
            ctx.log(f"  {name} already present ({dest.stat().st_size} bytes)", "INFO")
            ok += 1
            continue
        url = f"{CONST['linux_fw_base_url']}/{name}"
        ctx.log(f"Downloading redistributable {name} from linux-firmware...", "INFO")
        try:
            _download_file(url, dest, ctx, name, timeout=60)
            ctx.log(f"  downloaded {name} ({dest.stat().st_size} bytes)", "OK")
            ok += 1
        except Exception as e:
            ctx.log(f"  failed to download {name}: {e}", "WARN")
    # Touch, amplifier and GPU zap files: from the pipa-mainline project at a pinned commit, never re-hosted.
    # Files taken from the tablet itself are kept.
    base = "https://raw.githubusercontent.com/pipa-mainline/xiaomi-pipa-firmware/842d35beffeda8c6d1b0e611b335543bf0e6b41e/lib/firmware"
    files = (
        ("novatek/nt36532_csot.bin", "nt36532_csot.bin", "7a3f069a9a83b6b5b557a9f70e06037d9fb4c170070681016afed6c7f6df1a5b"),
        ("novatek/nt36532_tianma.bin", "nt36532_tianma.bin", "c3387b6a4698cefc8bf2266e50426b3d4a1a9e8aa67a599624c18a81de33e7c8"),
        ("awinic/aw88230_2113_pipa.bin", "aw88230_2113_pipa.bin", "febde0109888bd6fc66823e731001761956f03832162dc0c407ba28131e7fac3"),
        ("sm8250/xiaomi/pipa/a650_zap.mbn", "a650_zap.elf", "5747e9d63a06703b9875347ffd1d01eff97d8353715ecdd613d6be8c76111813"),
    )
    pm_ok = 0
    for rel, name, want in files:
        dest = out_dir / name
        if dest.is_file() and dest.stat().st_size > 0:
            pm_ok += 1
            continue
        part = out_dir / (name + ".part")
        try:
            _download_file(f"{base}/{rel}", part, ctx, name, timeout=60)
            got = sha256_file(part)
            if got.lower() != want:
                raise ValueError(f"checksum mismatch ({got})")
            os.replace(part, dest)
            ctx.log(f"  downloaded {name} (checksum OK)", "OK")
            pm_ok += 1
        except Exception as e:
            ctx.log(f"  failed to download {name}: {e}", "WARN")
    return ok == 2 and pm_ok == len(files)


# ---------------------------------------------------------------------------
# Device detection (adb / fastboot / USB 4096-byte GPT UFS disk)
# ---------------------------------------------------------------------------

def get_adb_info() -> Optional[AdbInfo]:
    adb = shutil.which("adb")
    if not adb:
        return None
    try:
        res = run_cmd([adb, "devices", "-l"], timeout=8)
    except Exception:
        return None
    for line in res.stdout.splitlines()[1:]:
        line = line.strip()
        if not line:
            continue
        parts = line.split()
        if len(parts) >= 2 and parts[1] in ("device", "recovery", "sideload"):
            m = re.search(r"device:(\S+)", line)
            prod = m.group(1) if m else ""
            if not prod:
                m2 = re.search(r"product:(\S+)", line)
                prod = m2.group(1) if m2 else "unknown"
            return AdbInfo(serial=parts[0], mode=parts[1], product=prod, is_pipa=("pipa" in prod.lower()))
    return None


def get_fastboot_info() -> Optional[FastbootInfo]:
    fb = shutil.which("fastboot")
    if not fb:
        return None
    try:
        dev = run_cmd([fb, "devices"], timeout=8)
    except Exception:
        return None
    line = next((l.strip() for l in dev.stdout.splitlines() if "\tfastboot" in l or " fastboot" in l), "")
    if not line:
        return None
    serial = line.split()[0]
    try:
        gv = run_cmd([fb, "getvar", "all"], timeout=12)
        combined = gv.stdout + "\n" + gv.stderr
    except Exception:
        combined = ""
    def gvar(key: str) -> str:
        m = re.search(rf"\(bootloader\)\s*{re.escape(key)}:\s*(.+)", combined, re.I)
        if not m:
            m = re.search(rf"^{re.escape(key)}:\s*(.+)", combined, re.I | re.M)
        return m.group(1).strip() if m else ""

    product = gvar("product")
    unlocked_raw = gvar("unlocked")
    slot = gvar("current-slot") or "a"
    raw_sz = gvar("partition-size:boot_a")
    boot_sz = 0
    if raw_sz:
        try:
            boot_sz = int(raw_sz, 16) if raw_sz.lower().startswith("0x") else int(raw_sz)
        except ValueError:
            boot_sz = 0
    return FastbootInfo(
        serial=serial,
        product=product,
        unlocked_raw=unlocked_raw,
        unlocked=(unlocked_raw.lower() == "yes"),
        current_slot=slot,
        boot_a_size=boot_sz,
        is_pipa=(product.lower() == "pipa"),
    )


def _read_sysfs_int(path: Path) -> int:
    try:
        return int(path.read_text(encoding="utf-8").strip())
    except Exception:
        return 0


def find_pipa_ufs_disks() -> list[UfsDiskInfo]:
    """Find USB-attached 4096-byte logical-sector GPT disks matching pipa UFS LUN0."""
    if not shutil.which("lsblk"):
        return []
    try:
        res = run_cmd(
            ["lsblk", "-J", "-b", "-o", "NAME,PATH,TYPE,SIZE,LOG-SEC,TRAN,MODEL,FSTYPE,PARTLABEL,PARTUUID,PTTYPE,MOUNTPOINT"],
            timeout=10,
        )
        data = json.loads(res.stdout)
    except Exception:
        return []

    found: list[UfsDiskInfo] = []
    for dev in data.get("blockdevices", []):
        if dev.get("type") != "disk":
            continue
        name = dev.get("name", "")
        tran = (dev.get("tran") or "").lower()
        log_sec = int(dev.get("log-sec") or 0) or _read_sysfs_int(Path(f"/sys/block/{name}/queue/logical_block_size"))
        size_b = int(dev.get("size") or 0)
        pttype = (dev.get("pttype") or "").lower()
        if tran != "usb" or log_sec != 4096 or size_b < 32 * (1024**3):
            continue
        parts: list[DiskPartitionInfo] = []
        for idx, ch in enumerate(dev.get("children") or [], start=1):
            pnum = idx
            m = re.search(r"(\d+)$", ch.get("name", ""))
            if m:
                pnum = int(m.group(1))
            parts.append(
                DiskPartitionInfo(
                    number=pnum,
                    path=ch.get("path") or f"/dev/{ch.get('name')}",
                    size_bytes=int(ch.get("size") or 0),
                    fstype=(ch.get("fstype") or "").lower(),
                    partlabel=(ch.get("partlabel") or ""),
                    partuuid=(ch.get("partuuid") or ""),
                    mountpoint=(ch.get("mountpoint") or ""),
                )
            )
        esp = next((p for p in parts if p.partlabel.lower() == "esp"), None)
        win = next((p for p in parts if p.partlabel.lower() == "win"), None)
        if not win and esp:
            win = next(
                (p for p in parts if p.number != esp.number and p.size_bytes >= 24 * (1024**3) and p.partlabel.lower() not in ("userdata", "super")),
                None,
            )
        found.append(
            UfsDiskInfo(
                path=dev.get("path") or f"/dev/{name}",
                model=(dev.get("model") or "USB UFS").strip(),
                size_bytes=size_b,
                logical_sector_size=log_sec,
                transport=tran,
                is_gpt=(pttype == "gpt"),
                esp_part=esp,
                win_part=win,
                partitions=parts,
            )
        )
    return found


def wait_for_fastboot(ctx: TaskContext, timeout_s: int = 180) -> FastbootInfo:
    fb = get_fastboot_info()
    if fb:
        return fb
    adb = shutil.which("adb")
    adb_info = get_adb_info()
    if adb and adb_info:
        ctx.log("Rebooting tablet from adb into fastboot...", "INFO")
        run_cmd([adb, "reboot", "bootloader"], timeout=15)
    ctx.log("Waiting for fastboot (hold Power + Volume Down on tablet if needed)...", "INFO")
    deadline = time.time() + timeout_s
    while time.time() < deadline:
        ctx.check_cancel()
        time.sleep(2)
        fb = get_fastboot_info()
        if fb:
            return fb
    raise TimeoutError("Timed out waiting for fastboot device.")


def enter_twrp_recovery(recovery_dir: Path, ctx: TaskContext, custom_recovery_path: str = "", wait_s: int = 120) -> None:
    adb = shutil.which("adb")
    fb_bin = shutil.which("fastboot")
    if not adb or not fb_bin:
        raise RuntimeError("adb and fastboot are required. Install android-sdk-platform-tools / android-tools.")

    info = get_adb_info()
    if info and info.mode == "recovery":
        ctx.log("Tablet is already in TWRP recovery mode.", "OK")
        return

    rec_img = fetch_release_image("recovery", recovery_dir, ctx, custom_path=custom_recovery_path)
    fb = wait_for_fastboot(ctx)
    if not fb.is_pipa:
        raise RuntimeError(f"Connected fastboot device is '{fb.product}', NOT 'pipa'!")
    if not fb.unlocked:
        raise RuntimeError(f"Bootloader is NOT unlocked (unlocked={fb.unlocked_raw}). Unlock the bootloader first.")

    ctx.log(f"Temporarily booting recovery: fastboot boot {rec_img} (boot_a/boot_b untouched)...", "STEP")
    ctx.progress(40, "Booting TWRP recovery...")
    res = run_cmd([fb_bin, "boot", str(rec_img)], timeout=60)
    if res.returncode != 0:
        raise RuntimeError(f"fastboot boot recovery failed: {res.stdout} {res.stderr}")

    ctx.log("Waiting for TWRP adb recovery interface...", "INFO")
    deadline = time.time() + wait_s
    while time.time() < deadline:
        ctx.check_cancel()
        time.sleep(3)
        st = get_adb_info()
        if st and st.mode == "recovery":
            ctx.log("TWRP recovery is online via adb.", "OK")
            return
    raise TimeoutError("Timed out waiting for TWRP recovery via adb after fastboot boot.")


# ---------------------------------------------------------------------------
# Pure-Python FAT12/16/32 firmware extractor (reuses fatlist.py logic)
# ---------------------------------------------------------------------------

def extract_fat_firmware_from_image(img_path: Path, out_dir: Path, pattern: re.Pattern = FW_REGEX) -> list[tuple[str, int]]:
    """Extract files matching regex from a raw FAT12/16/32 partition image."""
    out_dir.mkdir(parents=True, exist_ok=True)
    extracted: list[tuple[str, int]] = []
    with open(img_path, "rb") as f:
        if img_path.stat().st_size < 512:
            return extracted
        d = mmap.mmap(f.fileno(), 0, access=mmap.ACCESS_READ)
        try:
            bps, spc, res_sec, nf, rootn, tot16 = struct.unpack_from("<HBHBHH", d, 11)
            if bps == 0 or spc == 0:
                return extracted
            fsz = struct.unpack_from("<H", d, 22)[0]
            tot = tot16 or struct.unpack_from("<I", d, 32)[0]
            f32 = fsz == 0
            fsz = fsz or struct.unpack_from("<I", d, 36)[0]
            if fsz == 0 or tot == 0:
                return extracted
            root_off = (res_sec + nf * fsz) * bps
            data_off = root_off + ((rootn * 32 + bps - 1) // bps) * bps
            ncl = (tot - data_off // bps) // spc
            bits = 32 if f32 else (12 if ncl < 4085 else 16)
            end_mark = {12: 0xFF8, 16: 0xFFF8, 32: 0x0FFFFFF8}[bits]

            def nxt(c: int) -> int:
                if bits == 12:
                    idx = res_sec * bps + c * 3 // 2
                    if idx + 2 > len(d):
                        return end_mark
                    v = struct.unpack_from("<H", d, idx)[0]
                    return (v >> 4) if (c & 1) else (v & 0xFFF)
                if bits == 16:
                    idx = res_sec * bps + c * 2
                    if idx + 2 > len(d):
                        return end_mark
                    return struct.unpack_from("<H", d, idx)[0]
                idx = res_sec * bps + c * 4
                if idx + 4 > len(d):
                    return end_mark
                return struct.unpack_from("<I", d, idx)[0] & 0x0FFFFFFF

            def read_chain(c: int) -> bytes:
                chunks = []
                guard = 0
                csz = spc * bps
                while 2 <= c < end_mark and guard < 300000:
                    off = data_off + (c - 2) * csz
                    chunks.append(d[off : off + csz])
                    c = nxt(c)
                    guard += 1
                return b"".join(chunks)

            def walk_dir(buf: bytes, depth: int = 0) -> None:
                lfn = ""
                for i in range(0, len(buf), 32):
                    e = buf[i : i + 32]
                    if len(e) < 32 or e[0] == 0:
                        break
                    if e[0] == 0xE5:
                        lfn = ""
                        continue
                    if e[11] == 0x0F:
                        piece = (e[1:11] + e[14:26] + e[28:32]).decode("utf-16le", errors="ignore").split("\x00", 1)[0]
                        lfn = piece + lfn
                        continue
                    sn = e[:8].decode("latin1").rstrip()
                    ext = e[8:11].decode("latin1").rstrip()
                    name = lfn if lfn else (sn + ("." + ext if ext else "")).lower()
                    lfn = ""
                    if name in (".", "..") or (e[11] & 8):
                        continue
                    c = struct.unpack_from("<H", e, 26)[0]
                    if bits == 32:
                        c |= struct.unpack_from("<H", e, 20)[0] << 16
                    if e[11] & 16:
                        if depth < 3:
                            walk_dir(read_chain(c), depth + 1)
                    elif pattern.search(name):
                        fsize = struct.unpack_from("<I", e, 28)[0]
                        blob = read_chain(c)[:fsize]
                        (out_dir / name).write_bytes(blob)
                        extracted.append((name, len(blob)))

            root_buf = read_chain(struct.unpack_from("<I", d, 44)[0]) if f32 else bytes(d[root_off:data_off])
            walk_dir(root_buf, 0)
        finally:
            d.close()
    return extracted


def extract_firmware_from_backups(backup_dir: Path, out_dir: Path, ctx: TaskContext) -> int:
    total = 0
    for part in ("modem_a", "bluetooth_a"):
        img = backup_dir / f"{part}.img"
        if not img.is_file():
            ctx.log(f"Backup image {img.name} not found (skipping FAT extract).", "WARN")
            continue
        ctx.log(f"Reading FAT firmware from {img.name}...", "INFO")
        files = extract_fat_firmware_from_image(img, out_dir)
        for name, sz in files:
            ctx.log(f"  {part}: {name} ({sz:,} bytes)", "INFO")
        total += len(files)
    ctx.log(f"Extracted {total} firmware files -> {out_dir}", "OK" if total > 0 else "WARN")
    return total


def pull_vendor_firmware_adb(out_dir: Path, ctx: TaskContext) -> int:
    adb = shutil.which("adb")
    if not adb:
        raise RuntimeError("adb not found.")
    info = get_adb_info()
    if not info:
        ctx.log("No adb device connected for /vendor/firmware pull.", "WARN")
        return 0
    out_dir.mkdir(parents=True, exist_ok=True)
    ctx.log(f"Pulling pipa vendor firmware & persist sensors via adb ({info.mode})...", "STEP")
    if info.mode == "recovery":
        run_cmd(
            [
                adb,
                "shell",
                "mount /vendor 2>/dev/null; mount -o ro /dev/block/by-name/persist /mnt/vendor/persist 2>/dev/null "
                "|| mount -o ro /dev/block/by-name/persist /persist 2>/dev/null || true",
            ],
            timeout=15,
        )
    pulled = 0
    candidates = [
        "/vendor/firmware/a650_zap.elf",
        "/vendor/firmware/a650_zap.mdt",
        "/vendor/firmware/a650_zap.b00",
        "/vendor/firmware/a650_zap.b01",
        "/vendor/firmware/a650_zap.b02",
        "/vendor/firmware/aw88230_2113_pipa.bin",
        "/vendor/firmware/bd_pipa255.elf",
        "/vendor/firmware_mnt/image/bd_pipa255.elf",
        "/vendor/firmware/qca6390/bd_pipa255.elf",
    ]
    for vf in candidates:
        chk = run_cmd([adb, "shell", f"test -r '{vf}' && echo YES"], timeout=8)
        if chk.stdout.strip() == "YES":
            leaf = Path(vf).name
            r = run_cmd([adb, "pull", vf, str(out_dir / leaf)], timeout=30)
            if r.returncode == 0 and (out_dir / leaf).is_file():
                pulled += 1
                ctx.log(f"  pulled {vf} -> {leaf}", "OK")
    persist_dest = out_dir / "persist_sensors"
    for psrc in ("/mnt/vendor/persist/sensors", "/persist/sensors"):
        chk = run_cmd([adb, "shell", f"test -d '{psrc}' && echo YES"], timeout=8)
        if chk.stdout.strip() == "YES":
            persist_dest.mkdir(parents=True, exist_ok=True)
            r = run_cmd([adb, "pull", f"{psrc}/.", str(persist_dest)], timeout=45)
            if r.returncode == 0:
                pulled += 1
                ctx.log(f"  pulled sensor registry from {psrc} -> persist_sensors/", "OK")
                break
            ctx.log(f"  could not pull {psrc}: {r.stderr.strip()}", "WARN")
    if pulled == 0:
        ctx.log("No files could be pulled from /vendor/firmware or persist (non-root Android restriction or unmounted).", "WARN")
    return pulled


def firmware_checklist(fw_dir: Path) -> list[dict]:
    items = [
        ("GPU GMU (a650_gmu.bin)", "a650_gmu.bin", "Adreno 650 GPU"),
        ("GPU SQE (a650_sqe.fw)", "a650_sqe.fw", "Adreno 650 GPU"),
        ("GPU Zap (a650_zap.elf)", "a650_zap.elf", "Adreno 650 GPU"),
        ("Touch panel (nt36532_csot.bin)", "nt36532_csot.bin", "Touch (CSOT panel)"),
        ("Touch panel (nt36532_tianma.bin)", "nt36532_tianma.bin", "Touch (Tianma panel)"),
        ("Bluetooth FW (htbtfw20.tlv)", "htbtfw20.tlv", "Bluetooth"),
        ("Bluetooth NV (htnv20.bin)", "htnv20.bin", "Bluetooth"),
        ("Venus Video (venus.mdt)", "venus.mdt", "HW Video Decode"),
        ("SLPI Sensors (slpi.mdt)", "slpi.mdt", "Auto-Rotate / ALS"),
        ("ADSP Audio (adsp.mdt)", "adsp.mdt", "Speakers"),
        ("Amp Profile (aw88230_2113_pipa.bin)", "aw88230_2113_pipa.bin", "Speakers"),
        ("Wi-Fi BDF (bd_pipa255.elf)", "bd_pipa255.elf", "Wi-Fi WPA / Internet"),
        ("Persist Sensors Folder", "persist_sensors", "Sensor Calibration"),
    ]
    return [
        {"name": n, "file": f, "required_for": r, "present": (fw_dir / f).exists()}
        for n, f, r in items
    ]


# ---------------------------------------------------------------------------
# Backup & Auto-Partition (TWRP adb)
# ---------------------------------------------------------------------------

def backup_partitions_md5(backup_dir: Path, ctx: TaskContext, force: bool = False) -> dict:
    adb = shutil.which("adb")
    if not adb:
        raise RuntimeError("adb not found.")
    info = get_adb_info()
    if not info or info.mode != "recovery":
        raise RuntimeError("Partition backup requires TWRP recovery mode via adb.")
    backup_dir.mkdir(parents=True, exist_ok=True)
    ctx.log("Starting read-only partition backup (<= 512 MiB, MD5 verified)...", "STEP")

    tables_out = []
    for lun in ("a", "b", "c", "d", "e", "f"):
        tables_out.append(f"### LUN sd{lun}")
        r = run_cmd([adb, "shell", f"sgdisk --print /dev/block/sd{lun} 2>&1; echo ---; parted -s /dev/block/sd{lun} unit s print 2>&1"], timeout=20)
        tables_out.append(r.stdout)
    (backup_dir / "partition_tables.txt").write_text("\n".join(tables_out), encoding="utf-8")

    raw = run_cmd(
        [
            adb,
            "shell",
            'cd /dev/block/by-name && for p in *; do d=$(readlink -f $p); n=${d##*/}; '
            'echo "$p $n $(cat /sys/class/block/$n/size) $(cat /sys/class/block/$n/partition 2>/dev/null)"; done',
        ],
        timeout=20,
        check=True,
    )
    skip = {"userdata", "esp", "win", "super", "cache", "metadata", "sda34", "sda35", "cust"}
    targets = []
    for line in raw.stdout.splitlines():
        f = line.strip().split()
        if len(f) < 4:
            continue
        try:
            sz = int(f[2]) * 512
        except ValueError:
            continue
        if f[0] not in skip and 0 < sz <= CONST["max_backup_bytes"]:
            targets.append((f[0], f[1], sz))
    if not targets:
        raise RuntimeError("No partitions matched backup filter.")

    mismatches = 0
    results = []
    for idx, (name, dev, sz) in enumerate(targets, start=1):
        ctx.check_cancel()
        ctx.progress(5 + int((idx - 1) / len(targets) * 90), f"Backing up {name} ({sz/1048576:.1f} MiB) [{idx}/{len(targets)}]")
        out = backup_dir / f"{name}.img"
        if force or not out.is_file() or out.stat().st_size != sz:
            with open(out, "wb") as fh:
                proc = subprocess.run([adb, "exec-out", f"dd if=/dev/block/{dev} bs=1048576 2>/dev/null"], stdout=fh, stderr=subprocess.PIPE, timeout=180)
                if proc.returncode != 0:
                    ctx.log(f"dd warning for {name}: exit {proc.returncode}", "WARN")
        got = out.stat().st_size if out.is_file() else 0
        dev_md5 = (run_cmd([adb, "shell", f"md5sum /dev/block/{dev}"], timeout=60).stdout.strip().split() or [""])[0].lower()
        pc_md5 = md5_file(out) if got > 0 else ""
        ok = (got == sz) and bool(dev_md5) and (dev_md5 == pc_md5)
        if not ok:
            mismatches += 1
        row = f"{name:<20} {dev:<7} {sz:>11} {got:>11} {'OK' if ok else 'MISMATCH'} {pc_md5}"
        results.append(row)
        ctx.log(row, "OK" if ok else "ERROR")

    (backup_dir / "backup_results.txt").write_text("\n".join(results), encoding="utf-8")
    ctx.progress(100, f"Backup complete: {len(targets)} partitions, {mismatches} mismatches")
    if mismatches:
        raise RuntimeError(f"Partition backup had {mismatches} MD5 mismatch(es). Aborting before any disk writes.")
    return {"total": len(targets), "mismatches": mismatches}


def _parse_parted_sda(adb: str) -> dict:
    r = run_cmd([adb, "shell", "parted -ms /dev/block/sda unit s print"], timeout=20, check=True)
    lines = [l.strip() for l in r.stdout.splitlines() if l.strip()]
    disk_line = next((l for l in lines if l.startswith("/dev/block/sda:")), None)
    if not disk_line:
        raise RuntimeError(f"Unexpected parted output: {r.stdout}")
    df = disk_line.split(":")
    total_sec = int(df[1].rstrip("s"))
    log_sec = int(df[3])
    if log_sec != 4096:
        raise RuntimeError(f"Expected 4096-byte logical sectors on /dev/block/sda, got {log_sec}. Aborting safely.")
    parts = []
    for l in lines:
        m = re.match(r"^(\d+):(\d+)s:(\d+)s:(\d+)s:([^:]*):([^:]*):([^;]*);?$", l)
        if m:
            num, st, en, sz = int(m.group(1)), int(m.group(2)), int(m.group(3)), int(m.group(4))
            parts.append(
                {
                    "number": num,
                    "start": st,
                    "end": en,
                    "sectors": sz,
                    "size_bytes": sz * log_sec,
                    "fs": m.group(5),
                    "name": m.group(6),
                    "flags": m.group(7),
                }
            )
    return {"total_sectors": total_sec, "sector_size": log_sec, "size_bytes": total_sec * log_sec, "partitions": parts, "raw": r.stdout}


def auto_partition_sda(backup_dir: Path, mode: str, dual_win_gib: int, ctx: TaskContext) -> dict:
    if mode == "Skip":
        ctx.log("Auto-partitioning skipped by user.", "INFO")
        return {"partitioned": False, "mode": "Skip"}
    adb = shutil.which("adb")
    if not adb:
        raise RuntimeError("adb not found.")
    info = get_adb_info()
    if not info or info.mode != "recovery":
        raise RuntimeError("Auto-partitioning requires TWRP recovery mode via adb.")
    chk = run_cmd([adb, "shell", "command -v parted && command -v sgdisk"], timeout=10)
    if chk.returncode != 0:
        raise RuntimeError("This recovery is missing parted or sgdisk. Use a full TWRP image for pipa.")

    layout = _parse_parted_sda(adb)
    parts = layout["partitions"]
    ex_esp = next((p for p in parts if p["name"].lower() == "esp" or "esp" in p["flags"]), None)
    ex_win = next(
        (
            p
            for p in parts
            if p["name"].lower() == "win"
            or (ex_esp and p["number"] != ex_esp["number"] and p["size_bytes"] >= 24 * 1024**3 and p["name"].lower() not in ("userdata", "super"))
        ),
        None,
    )
    ctx.log(f"Detected /dev/block/sda: {layout['size_bytes']/1024**3:.2f} GiB ({layout['total_sectors']} x 4096 B), {len(parts)} partitions", "INFO")

    if mode == "Auto" and ex_esp and ex_win:
        ctx.log(f"Existing esp (p{ex_esp['number']}) and win (p{ex_win['number']}) found - keeping layout.", "OK")
        return {"partitioned": False, "mode": "Existing"}

    backup_dir.mkdir(parents=True, exist_ok=True)
    stamp = datetime.datetime.now().strftime("%Y%m%d_%H%M%S")
    (backup_dir / f"sda_parted_before_{stamp}.txt").write_text(layout["raw"], encoding="utf-8")
    gpt_bak = backup_dir / f"sda_gpt_before_partition_{stamp}.bak"
    run_cmd([adb, "shell", "sgdisk --backup=/tmp/sda_gpt.bak /dev/block/sda"], timeout=15)
    pr = run_cmd([adb, "pull", "/tmp/sda_gpt.bak", str(gpt_bak)], timeout=15)
    if pr.returncode == 0 and gpt_bak.is_file():
        ctx.log(f"Saved GPT backup -> {gpt_bak}", "OK")

    tail = []
    for p in parts:
        if p["name"].lower() in ("userdata", "esp", "win"):
            tail.append(p)
    if not tail:
        raise RuntimeError("Could not locate userdata/esp/win on /dev/block/sda. Aborting without modifying GPT.")
    region_start = min(p["start"] for p in tail)
    region_end = max(p["end"] for p in tail)
    max_end = max(p["end"] for p in parts)
    if region_end < max_end:
        raise RuntimeError(f"Unexpected partition(s) after userdata/esp/win (region_end={region_end} < max_end={max_end}). Aborting.")

    remove_nums = sorted([p["number"] for p in tail], reverse=True)
    for rn in remove_nums:
        nm = next(p["name"] for p in parts if p["number"] == rn)
        if nm.lower() not in ("userdata", "esp", "win"):
            raise RuntimeError(f"Safety abort: refusing to remove p{rn} ('{nm}').")

    align = 256  # 1 MiB on 4096-byte sectors
    esp_sec = 262144  # 1 GiB
    r_start = ((region_start + align - 1) // align) * align
    r_end = region_end
    total_bytes = (r_end - r_start + 1) * 4096
    eff_mode = "WindowsOnly" if mode == "Auto" else mode

    kept_nums = [p["number"] for p in parts if p["number"] not in remove_nums]
    next_num = (max(kept_nums) + 1) if kept_nums else 34

    cmds = [
        "setenforce 0 2>/dev/null || true",
        "umount -l /data 2>/dev/null || true",
        "umount -l /sdcard 2>/dev/null || true",
        "sgdisk --resize-table 64 /dev/block/sda",
    ]
    for rn in remove_nums:
        cmds.append(f"parted -s /dev/block/sda rm {rn}")

    if eff_mode == "WindowsOnly":
        if total_bytes < 34 * 1024**3:
            raise RuntimeError(f"Insufficient space ({total_bytes/1024**3:.1f} GiB) for esp (1 GiB) + Windows (>=33 GiB).")
        esp_start, esp_end = r_start, r_start + esp_sec - 1
        win_start, win_end = esp_end + 1, r_end
        esp_num, win_num = next_num, next_num + 1
        ctx.log(f"Creating Windows-Only layout: p{esp_num} esp (1.0 GiB), p{win_num} win ({(win_end-win_start+1)*4096/1024**3:.1f} GiB)", "STEP")
        cmds += [
            f"parted -s /dev/block/sda mkpart esp fat32 {esp_start}s {esp_end}s",
            f"parted -s /dev/block/sda mkpart win ntfs {win_start}s {win_end}s",
            f"parted -s /dev/block/sda set {esp_num} esp on",
        ]
    else:
        if dual_win_gib < 32:
            raise RuntimeError("Windows size for Dual Boot must be at least 32 GiB.")
        win_sec = dual_win_gib * 262144
        esp_start = ((r_end + 1 - win_sec - esp_sec) // align) * align
        user_end = esp_start - 1
        if (user_end - r_start + 1) < 16 * 262144:
            raise RuntimeError(f"Requested {dual_win_gib} GiB leaves < 16 GiB for Android userdata.")
        esp_end = esp_start + esp_sec - 1
        win_start, win_end = esp_end + 1, r_end
        u_num, esp_num, win_num = next_num, next_num + 1, next_num + 2
        ctx.log(
            f"Creating Dual-Boot layout: p{u_num} userdata ({(user_end-r_start+1)*4096/1024**3:.1f} GiB), "
            f"p{esp_num} esp (1.0 GiB), p{win_num} win ({(win_end-win_start+1)*4096/1024**3:.1f} GiB)",
            "STEP",
        )
        cmds += [
            f"parted -s /dev/block/sda mkpart userdata ext4 {r_start}s {user_end}s",
            f"parted -s /dev/block/sda mkpart esp fat32 {esp_start}s {esp_end}s",
            f"parted -s /dev/block/sda mkpart win ntfs {win_start}s {win_end}s",
            f"parted -s /dev/block/sda set {esp_num} esp on",
        ]

    cmds += ["sync", "partprobe /dev/block/sda 2>/dev/null || blockdev --rereadpt /dev/block/sda 2>/dev/null || true"]
    ctx.progress(50, "Partitioning /dev/block/sda...")
    res = run_cmd([adb, "shell", "; ".join(cmds)], timeout=60)
    if res.returncode != 0:
        raise RuntimeError(f"Auto-partitioning failed: {res.stdout} {res.stderr}\nGPT backup: {gpt_bak}")

    if eff_mode == "DualBoot":
        run_cmd([adb, "shell", "twrp format data 2>/dev/null || true"], timeout=60)

    after = _parse_parted_sda(adb)
    new_esp = next((p for p in after["partitions"] if p["name"].lower() == "esp"), None)
    new_win = next((p for p in after["partitions"] if p["name"].lower() == "win"), None)
    if not new_esp or not new_win:
        raise RuntimeError(f"Post-partition verification failed! GPT backup: {gpt_bak}")
    (backup_dir / f"sda_parted_after_{stamp}.txt").write_text(after["raw"], encoding="utf-8")
    ctx.log(f"Verified GPT: esp=p{new_esp['number']}, win=p{new_win['number']}", "OK")
    ctx.progress(100, "Partitioning complete")
    return {"partitioned": True, "mode": eff_mode, "esp_num": new_esp["number"], "win_num": new_win["number"]}


def start_twrp_mass_storage(ctx: TaskContext, wait_s: int = 60) -> UfsDiskInfo:
    disks = find_pipa_ufs_disks()
    if disks and disks[0].is_gpt:
        return disks[0]
    adb = shutil.which("adb")
    if not adb:
        raise RuntimeError("adb not found.")
    msc = CORE_DIR / "msc_sda.sh"
    if not msc.is_file():
        raise FileNotFoundError(f"Missing {msc}")
    ctx.log("Pushing core/msc_sda.sh to TWRP to export whole UFS LUN0 (sda)...", "STEP")
    run_cmd([adb, "push", str(msc), "/tmp/msc_sda.sh"], timeout=15, check=True)
    run_cmd([adb, "shell", "chmod 755 /tmp/msc_sda.sh && nohup sh /tmp/msc_sda.sh > /tmp/msc.log 2>&1 &"], timeout=15)
    ctx.log("Waiting for tablet UFS 4096-byte GPT disk over USB...", "INFO")
    deadline = time.time() + wait_s
    while time.time() < deadline:
        ctx.check_cancel()
        time.sleep(2)
        disks = find_pipa_ufs_disks()
        if disks and disks[0].is_gpt:
            ctx.log(f"Detected tablet disk {disks[0].path}: {disks[0].model} ({disks[0].size_gib} GiB, GPT)", "OK")
            return disks[0]
    raise TimeoutError("Tablet UFS did not appear as a USB 4096-byte GPT disk.")


# ---------------------------------------------------------------------------
# Windows image, unattend, offline registry, driver staging & firmware deploy
# ---------------------------------------------------------------------------

def resolve_windows_image_source(source_path: str, tmp_root: Path, ctx: TaskContext) -> dict:
    src = Path(source_path)
    if not src.is_file():
        raise FileNotFoundError(f"Windows source not found: {src}")
    ext = src.suffix.lower()
    if ext in (".wim", ".esd"):
        return {"wim_path": str(src), "mounted_dir": None}
    if ext == ".iso":
        mnt = tmp_root / "iso_mnt"
        mnt.mkdir(parents=True, exist_ok=True)
        r = run_cmd(["mount", "-o", "loop,ro", str(src), str(mnt)], timeout=30)
        if r.returncode == 0:
            for rel in ("sources/install.wim", "sources/install.esd"):
                cand = _find_ci(mnt, rel)
                if cand:
                    return {"wim_path": str(cand), "mounted_dir": str(mnt)}
            run_cmd(["umount", str(mnt)], timeout=15)
            raise RuntimeError(f"No sources/install.wim or install.esd inside ISO: {src}")
        # Non-root fallback via 7z
        seven = shutil.which("7z")
        if seven:
            out_dir = tmp_root / "iso_extract"
            out_dir.mkdir(parents=True, exist_ok=True)
            ctx.log("Loop mount unavailable; extracting install.wim/esd via 7z...", "INFO")
            run_cmd([seven, "x", "-y", str(src), "sources/install.wim", "sources/install.esd", f"-o{out_dir}"], timeout=600, check=True)
            for rel in ("sources/install.wim", "sources/install.esd"):
                cand = _find_ci(out_dir, rel)
                if cand:
                    return {"wim_path": str(cand), "mounted_dir": None}
        raise RuntimeError(f"Failed to mount ISO (run with sudo/root or install p7zip-full): {r.stderr.strip()}")
    raise ValueError(f"Unsupported Windows image format '{ext}' (expected .iso, .wim, or .esd).")


def _find_ci(base: Path, rel: str) -> Optional[Path]:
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
        match = next((c for c in cur.iterdir() if c.name.lower() == part.lower()), None)
        if not match:
            return None
        cur = match
    return cur


def scan_wim_editions(wim_path: str) -> list[dict]:
    wl = shutil.which("wimlib-imagex")
    if not wl:
        raise RuntimeError("wimlib-imagex not found. Install wimtools (Debian/Ubuntu) or wimlib (Fedora/Arch).")
    res = run_cmd([wl, "info", wim_path], timeout=60, check=True)
    editions = []
    cur = {}
    for line in res.stdout.splitlines():
        m = re.match(r"^\s*Index:\s*(\d+)", line)
        if m:
            if cur:
                editions.append(cur)
            cur = {"index": int(m.group(1)), "name": "", "arch": "", "build": ""}
        elif cur:
            if line.strip().startswith("Name:"):
                cur["name"] = line.split(":", 1)[1].strip()
            elif line.strip().startswith("Architecture:"):
                cur["arch"] = line.split(":", 1)[1].strip()
            elif line.strip().startswith("Build:"):
                cur["build"] = line.split(":", 1)[1].strip()
    if cur:
        editions.append(cur)
    return editions


def apply_wim_with_progress(wim_path: str, index: int, target_dir: Path, ctx: TaskContext) -> None:
    wl = shutil.which("wimlib-imagex")
    if not wl:
        raise RuntimeError("wimlib-imagex not found. Install wimtools.")
    ctx.log(f"Applying Windows image index {index} -> {target_dir} (usually 15-40 min)...", "STEP")
    ctx.progress(0, "Starting wimlib-imagex apply...")
    proc = subprocess.Popen(
        [wl, "apply", wim_path, str(index), str(target_dir)],
        stdout=subprocess.PIPE,
        stderr=subprocess.STDOUT,
        text=True,
        bufsize=1,
    )
    last_pct = -1
    assert proc.stdout is not None
    buf = ""
    while True:
        if ctx.cancel_event.is_set():
            proc.terminate()
            raise InterruptedError("Cancelled by user.")
        ch = proc.stdout.read(1)
        if not ch:
            break
        if ch in ("\r", "\n"):
            line = buf.strip()
            buf = ""
            m = re.search(r"(\d{1,3})%\s*done", line, re.I)
            if m:
                pct = int(m.group(1))
                if pct != last_pct:
                    last_pct = pct
                    ctx.progress(pct, f"Applying Windows image: {pct}%")
                    if pct % 10 == 0:
                        ctx.log(f"wimlib apply progress: {pct}%", "INFO")
            elif line and ("error" in line.lower() or "done" in line.lower()):
                ctx.log(f"wimlib: {line}", "ERROR" if "error" in line.lower() else "INFO")
        else:
            buf += ch
    rc = proc.wait()
    if rc != 0:
        raise RuntimeError(f"wimlib-imagex apply failed with exit code {rc}.")
    ctx.progress(100, "Windows image applied")
    ctx.log("Windows image applied successfully.", "OK")


def write_linux_postinstall_script(
    win_root: Path,
    has_kona: bool,
    has_extra: bool,
    has_dp: bool,
    run_firstboot: bool,
    has_qcsmmu: bool = False,
) -> Path:
    """Create C:\\pipa\\linux_postinstall.ps1 to install staged drivers via pnputil on first desktop logon."""
    pipa_dir = win_root / "pipa"
    pipa_dir.mkdir(parents=True, exist_ok=True)
    ps_path = pipa_dir / "linux_postinstall.ps1"
    qcsmmu_block = ""
    if has_qcsmmu:
        qcsmmu_block = """
# 2b. Bind locally patched qcsmmu8250 (service pre-seeded with OFFI[5]=0xFF + pipagpu.sys) to ACPI\\QCOM2509
$smmuDevReg = 'C:\\pipa\\drivers\\qcsmmu_patched\\qcsmmu_dev.reg'
if (Test-Path $smmuDevReg) {
    Add-Type @'
using System;
using System.Runtime.InteropServices;
using System.Text;
public static class PipaSmmuBind {
    [StructLayout(LayoutKind.Sequential)]
    public struct SP_DEVINFO_DATA { public uint cbSize; public Guid ClassGuid; public uint DevInst; public IntPtr Reserved; }
    [DllImport("setupapi.dll", SetLastError=true, CharSet=CharSet.Unicode)]
    static extern IntPtr SetupDiGetClassDevsW(IntPtr ClassGuid, string Enumerator, IntPtr hwndParent, uint Flags);
    [DllImport("setupapi.dll", SetLastError=true)]
    static extern bool SetupDiEnumDeviceInfo(IntPtr DevInfoSet, uint MemberIndex, ref SP_DEVINFO_DATA DevInfoData);
    [DllImport("setupapi.dll", SetLastError=true, CharSet=CharSet.Unicode)]
    static extern bool SetupDiGetDeviceInstanceIdW(IntPtr DevInfoSet, ref SP_DEVINFO_DATA DevInfoData, StringBuilder Id, uint Size, out uint Req);
    [DllImport("setupapi.dll", SetLastError=true, CharSet=CharSet.Unicode)]
    static extern bool SetupDiSetDeviceRegistryPropertyW(IntPtr DevInfoSet, ref SP_DEVINFO_DATA DevInfoData, uint Property, byte[] Buffer, uint Size);
    [DllImport("setupapi.dll", SetLastError=true)]
    static extern bool SetupDiDestroyDeviceInfoList(IntPtr DevInfoSet);
    public static string[] BindService(string hwidPrefix, string serviceName) {
        var found = new System.Collections.Generic.List<string>();
        IntPtr set = SetupDiGetClassDevsW(IntPtr.Zero, "ACPI", IntPtr.Zero, 0x06u); // PRESENT | ALLCLASSES
        if (set == new IntPtr(-1)) return found.ToArray();
        try {
            byte[] svc = Encoding.Unicode.GetBytes(serviceName + "\\0");
            byte[] cls = Encoding.Unicode.GetBytes("System\\0");
            byte[] cgd = Encoding.Unicode.GetBytes("{4d36e97d-e325-11ce-bfc1-08002be10318}\\0");
            byte[] cfg0 = BitConverter.GetBytes(0u);
            uint idx = 0;
            while (true) {
                var dd = new SP_DEVINFO_DATA(); dd.cbSize = (uint)Marshal.SizeOf(dd);
                if (!SetupDiEnumDeviceInfo(set, idx++, ref dd)) break;
                var sb = new StringBuilder(512); uint req = 0;
                if (!SetupDiGetDeviceInstanceIdW(set, ref dd, sb, (uint)sb.Capacity, out req)) continue;
                string id = sb.ToString();
                if (!id.StartsWith(hwidPrefix, StringComparison.OrdinalIgnoreCase)) continue;
                bool okSvc = SetupDiSetDeviceRegistryPropertyW(set, ref dd, 4u, svc, (uint)svc.Length);    // SPDRP_SERVICE
                int errSvc = okSvc ? 0 : Marshal.GetLastWin32Error();
                bool okCls = SetupDiSetDeviceRegistryPropertyW(set, ref dd, 7u, cls, (uint)cls.Length);    // SPDRP_CLASS
                bool okCgd = SetupDiSetDeviceRegistryPropertyW(set, ref dd, 8u, cgd, (uint)cgd.Length);    // SPDRP_CLASSGUID
                bool okCfg = SetupDiSetDeviceRegistryPropertyW(set, ref dd, 10u, cfg0, (uint)cfg0.Length); // SPDRP_CONFIGFLAGS = 0
                int errCfg = okCfg ? 0 : Marshal.GetLastWin32Error();
                Console.WriteLine("PipaSmmuBind {0}: svc={1}(err={2}) cls={3} cgd={4} cfg0={5}(err={6})", id, okSvc, errSvc, okCls, okCgd, okCfg, errCfg);
                found.Add(id);
            }
        } finally {
            SetupDiDestroyDeviceInfoList(set);
        }
        return found.ToArray();
    }
}
'@
    $smmuSys = 'C:\\Windows\\System32\\drivers\\qcsmmu8250.sys'
    if (Test-Path $smmuSys) {
        $existingSig = Get-AuthenticodeSignature -LiteralPath $smmuSys -ErrorAction SilentlyContinue
        if (-not $existingSig -or -not $existingSig.SignerCertificate) {
            $tmpCert = $null
            $tmpCer = Join-Path $env:TEMP 'pipa-local-smmu.cer'
            try {
                $tmpCert = New-SelfSignedCertificate -Type CodeSigningCert -Subject 'CN=pipa-local-smmu-test' -CertStoreLocation 'Cert:\\CurrentUser\\My' -NotAfter (Get-Date).AddYears(10) -HashAlgorithm 'SHA256'
                Export-Certificate -Cert $tmpCert -FilePath $tmpCer -Force | Out-Null
                certutil -addstore -f Root $tmpCer | Out-Null
                certutil -addstore -f TrustedPublisher $tmpCer | Out-Null
                $sigRes = Set-AuthenticodeSignature -LiteralPath $smmuSys -Certificate $tmpCert -HashAlgorithm 'SHA256'
                Write-Output "Locally test-signed qcsmmu8250.sys ($($sigRes.Status), Thumbprint=$($tmpCert.Thumbprint))"
            } catch {
                Write-Output "WARN: local test-sign skipped for qcsmmu8250.sys: $($_.Exception.Message)"
            } finally {
                Remove-Item -LiteralPath $tmpCer -Force -ErrorAction SilentlyContinue
                if ($tmpCert) { Remove-Item -LiteralPath "Cert:\\CurrentUser\\My\\$($tmpCert.Thumbprint)" -Force -ErrorAction SilentlyContinue }
            }
        }
    }
    $mmuIds = [PipaSmmuBind]::BindService('ACPI\\VEN_QCOM&DEV_2509', 'qcsmmu')
    if (-not $mmuIds -or $mmuIds.Count -eq 0) {
        $mmuIds = [PipaSmmuBind]::BindService('ACPI\\QCOM2509', 'qcsmmu')
    }
    if (-not $mmuIds -or $mmuIds.Count -eq 0) {
        Write-Output 'WARN: No ACPI\\QCOM2509 device found to bind qcsmmu!'
    }
    $tpl = Get-Content -LiteralPath $smmuDevReg -Raw -Encoding UTF8
    foreach ($id in $mmuIds) {
        $devKey = "HKEY_LOCAL_MACHINE\\SYSTEM\\CurrentControlSet\\Enum\\$id\\Device Parameters"
        $tmpReg = Join-Path $env:TEMP ('qcsmmu_' + ($id -replace '[^A-Za-z0-9]','_') + '.reg')
        [IO.File]::WriteAllText($tmpReg, $tpl.Replace('__DEVKEY__', $devKey), (New-Object Text.UTF8Encoding($false)))
        reg.exe import $tmpReg
        Write-Output "reg import $id exit=$LASTEXITCODE"
        Remove-Item -LiteralPath $tmpReg -Force -ErrorAction SilentlyContinue
        pnputil /restart-device "$id"
        pnputil /enum-devices /instanceid "$id" /drivers
    }
    sc.exe query qcsmmu
}
"""
    script = f"""# Generated by woa-pipa-installer (Linux edition)
# Installs staged Kona BSP + driverpack INF drivers, swaps Wi-Fi BDF, runs firstboot.ps1, and reboots once.
$ErrorActionPreference = 'Continue'
$logDir = 'C:\\pipa-logs'
New-Item -ItemType Directory -Force $logDir | Out-Null
Start-Transcript -Path "$logDir\\postinstall.log" -Append | Out-Null

$marker = 'C:\\pipa\\postinstall.done'
if (Test-Path $marker) {{
    Write-Output 'linux_postinstall already completed.'
    Stop-Transcript | Out-Null
    exit 0
}}

# 1. Trust pipa test signing certificate
$cer = 'C:\\pipa\\pipa-test.cer'
if (Test-Path $cer) {{
    certutil -addstore -f Root $cer
    certutil -addstore -f TrustedPublisher $cer
}}

# 2. Install staged INF driver trees in safe order
$trees = @()
{"$trees += 'C:\\pipa\\drivers\\kona'" if has_kona else ""}
{"$trees += 'C:\\pipa\\drivers\\extra'" if has_extra else ""}
{"$trees += 'C:\\pipa\\drivers\\driverpack_inf'" if has_dp else ""}
foreach ($t in $trees) {{
    if (Test-Path $t) {{
        Write-Output "Installing drivers from $t ..."
        pnputil /add-driver "$t\\*.inf" /subdirs /install
    }}
}}
{qcsmmu_block}
# 3. Swap Wi-Fi BDF (bd_pipa255.elf -> bdwlan.* with backup)
$bdf = 'C:\\pipa\\bd_pipa255.elf'
if (Test-Path $bdf) {{
    $bk = 'C:\\pipa\\bdf_backup'
    New-Item -ItemType Directory -Force $bk | Out-Null
    $drv = 'C:\\Windows\\System32\\drivers'
    foreach ($n in @('bdwlan.elf','bdwlan.e11','bdwlan.e12','bdwlan.e13','bdwlan.e14','bdwlan.e15','bdwlan.e16','bdwlan.e17','bdwlan.e18')) {{
        $f = Join-Path $drv $n
        if (Test-Path $f) {{
            if (-not (Test-Path (Join-Path $bk $n))) {{ Copy-Item $f (Join-Path $bk $n) -Force }}
            takeown /f $f | Out-Null
            icacls $f /grant '*S-1-5-32-544:F' | Out-Null
            Copy-Item $bdf $f -Force
            Write-Output "Swapped $n with bd_pipa255.elf"
        }}
    }}
}}

# 4. Run driverpack firstboot.ps1 (ROOT\\PIPASNS, dby-sensors, pipavcam_setup.exe)
{"if (Test-Path 'C:\\pipa\\firstboot.ps1') { & powershell.exe -NoProfile -ExecutionPolicy Bypass -File 'C:\\pipa\\firstboot.ps1' }" if run_firstboot else "# firstboot.ps1 skipped by user"}

New-Item -ItemType File -Force $marker | Out-Null
Write-Output 'linux_postinstall finished. Restarting once to activate all drivers...'
Stop-Transcript | Out-Null
shutdown /r /t 10 /c "Xiaomi Pad 6 (pipa): finishing driver installation..."
"""
    ps_path.write_text(script.replace("\n", "\r\n"), encoding="utf-8")
    return ps_path


def write_unattend_xml(
    output_path: Path,
    username: str,
    password: str,
    computer_name: str = "PIPA",
    time_zone: str = "India Standard Time",
    auto_logon: bool = True,
    auto_postinstall: bool = True,
) -> None:
    if not username.strip():
        raise ValueError("Username cannot be empty.")
    if not password:
        raise ValueError("Password cannot be empty.")
    u = xmlutils.escape(username.strip())
    p = xmlutils.escape(password)
    c = xmlutils.escape(computer_name.strip() or "PIPA")
    tz = xmlutils.escape(time_zone.strip() or "India Standard Time")
    al = "true" if auto_logon else "false"
    fb_cmd = ""
    if auto_postinstall:
        fb_cmd = (
            "\r\n        <SynchronousCommand wcm:action=\"add\"><Order>3</Order>"
            "<CommandLine>powershell.exe -NoProfile -ExecutionPolicy Bypass -File C:\\pipa\\linux_postinstall.ps1</CommandLine>"
            "</SynchronousCommand>"
        )
    xml = f"""<?xml version="1.0" encoding="utf-8"?>
<!-- Generated by woa-pipa-installer (Linux edition) -->
<unattend xmlns="urn:schemas-microsoft-com:unattend" xmlns:wcm="http://schemas.microsoft.com/WMIConfig/2002/State">
  <settings pass="specialize">
    <component name="Microsoft-Windows-Shell-Setup" processorArchitecture="arm64" publicKeyToken="31bf3856ad364e35" language="neutral" versionScope="nonSxS">
      <ComputerName>{c}</ComputerName>
      <TimeZone>{tz}</TimeZone>
    </component>
    <component name="Microsoft-Windows-Deployment" processorArchitecture="arm64" publicKeyToken="31bf3856ad364e35" language="neutral" versionScope="nonSxS">
      <RunSynchronous>
        <RunSynchronousCommand wcm:action="add"><Order>1</Order><Path>reg add HKLM\\SOFTWARE\\Microsoft\\Windows\\CurrentVersion\\OOBE /v BypassNRO /t REG_DWORD /d 1 /f</Path></RunSynchronousCommand>
        <RunSynchronousCommand wcm:action="add"><Order>2</Order><Path>reg add HKLM\\SYSTEM\\CurrentControlSet\\Control\\BitLocker /v PreventDeviceEncryption /t REG_DWORD /d 1 /f</Path></RunSynchronousCommand>
        <RunSynchronousCommand wcm:action="add"><Order>3</Order><Path>reg add HKLM\\SYSTEM\\CurrentControlSet\\Control\\USB /v OsDefaultRoleSwitchMode /t REG_DWORD /d 1 /f</Path></RunSynchronousCommand>
      </RunSynchronous>
    </component>
  </settings>
  <settings pass="oobeSystem">
    <component name="Microsoft-Windows-International-Core" processorArchitecture="arm64" publicKeyToken="31bf3856ad364e35" language="neutral" versionScope="nonSxS">
      <InputLocale>en-US</InputLocale><SystemLocale>en-US</SystemLocale><UILanguage>en-US</UILanguage><UserLocale>en-US</UserLocale>
    </component>
    <component name="Microsoft-Windows-Shell-Setup" processorArchitecture="arm64" publicKeyToken="31bf3856ad364e35" language="neutral" versionScope="nonSxS">
      <OOBE>
        <HideEULAPage>true</HideEULAPage>
        <HideOEMRegistrationScreen>true</HideOEMRegistrationScreen>
        <HideOnlineAccountScreens>true</HideOnlineAccountScreens>
        <HideWirelessSetupInOOBE>true</HideWirelessSetupInOOBE>
        <HideLocalAccountScreen>true</HideLocalAccountScreen>
        <ProtectYourPC>3</ProtectYourPC>
        <SkipMachineOOBE>true</SkipMachineOOBE>
        <SkipUserOOBE>true</SkipUserOOBE>
      </OOBE>
      <UserAccounts>
        <LocalAccounts>
          <LocalAccount wcm:action="add">
            <Name>{u}</Name><Group>Administrators</Group><DisplayName>{u}</DisplayName>
            <Password><Value>{p}</Value><PlainText>true</PlainText></Password>
          </LocalAccount>
        </LocalAccounts>
      </UserAccounts>
      <AutoLogon>
        <Enabled>{al}</Enabled><Username>{u}</Username><LogonCount>9999</LogonCount>
        <Password><Value>{p}</Value><PlainText>true</PlainText></Password>
      </AutoLogon>
      <FirstLogonCommands>
        <SynchronousCommand wcm:action="add"><Order>1</Order><CommandLine>cmd /c mkdir C:\\pipa-logs &amp; pnputil /enum-devices /problem &gt; C:\\pipa-logs\\problem-devices.txt &amp; pnputil /enum-devices &gt; C:\\pipa-logs\\all-devices.txt</CommandLine></SynchronousCommand>
        <SynchronousCommand wcm:action="add"><Order>2</Order><CommandLine>powercfg /hibernate off</CommandLine></SynchronousCommand>{fb_cmd}
      </FirstLogonCommands>
    </component>
  </settings>
</unattend>
"""
    output_path.parent.mkdir(parents=True, exist_ok=True)
    output_path.write_text(xml, encoding="utf-8")


def _convert_pipaoff_reg_to_hklm(reg_bytes: bytes) -> str:
    """Decode UTF-16LE/UTF-8 .reg file and rewrite HKLM\\PIPAOFF\\ -> HKLM\\ for hivexregedit."""
    if reg_bytes.startswith(b"\xff\xfe") or reg_bytes.startswith(b"\xfe\xff"):
        txt = reg_bytes.decode("utf-16")
    else:
        try:
            txt = reg_bytes.decode("utf-8-sig")
        except UnicodeDecodeError:
            txt = reg_bytes.decode("latin1")
    txt = re.sub(r"HKEY_LOCAL_MACHINE\\PIPAOFF\\", r"HKEY_LOCAL_MACHINE\\", txt, flags=re.I)
    txt = re.sub(r"HKLM\\PIPAOFF\\", r"HKEY_LOCAL_MACHINE\\", txt, flags=re.I)
    return txt


def apply_offline_base_registry(win_root: Path, ctx: TaskContext) -> None:
    hr = shutil.which("hivexregedit")
    if not hr:
        raise RuntimeError("hivexregedit not found (install libhivex-bin / hivex).")
    sys_hive = _find_ci(win_root, "Windows/System32/config/SYSTEM")
    sw_hive = _find_ci(win_root, "Windows/System32/config/SOFTWARE")
    if not sys_hive or not sw_hive:
        raise FileNotFoundError(f"Offline registry hives not found under {win_root}")

    ctx.log("Configuring offline SYSTEM & SOFTWARE registry via hivexregedit...", "INFO")
    sys_reg = "\r\n".join(
        [
            "Windows Registry Editor Version 5.00",
            "",
            r"[HKEY_LOCAL_MACHINE\ControlSet001\Control\USB]",
            '"OsDefaultRoleSwitchMode"=dword:00000001',
            "",
            r"[HKEY_LOCAL_MACHINE\ControlSet001\Control\BitLocker]",
            '"PreventDeviceEncryption"=dword:00000001',
            "",
            r"[HKEY_LOCAL_MACHINE\ControlSet001\Control\CrashControl]",
            '"AutoReboot"=dword:00000000',
            '"CrashDumpEnabled"=dword:00000003',
            '"DisplayParameters"=dword:00000001',
            "",
        ]
    )
    sw_reg = "\r\n".join(
        [
            "Windows Registry Editor Version 5.00",
            "",
            r"[HKEY_LOCAL_MACHINE\Microsoft\Windows\CurrentVersion\Run]",
            '"PipaLogs"="cmd /c C:\\\\pipa-logs\\\\dump.cmd"',
            "",
        ]
    )
    logs_dir = win_root / "pipa-logs"
    logs_dir.mkdir(parents=True, exist_ok=True)
    (logs_dir / "dump.cmd").write_text(
        "@echo off\r\npnputil /enum-devices /problem > C:\\pipa-logs\\problem-devices.txt 2>&1\r\n"
        "pnputil /enum-devices /drivers > C:\\pipa-logs\\all-devices.txt 2>&1\r\n"
        "echo %date% %time% > C:\\pipa-logs\\last-run.txt\r\n",
        encoding="ascii",
    )
    for hive, content, label in ((sys_hive, sys_reg, "SYSTEM"), (sw_hive, sw_reg, "SOFTWARE")):
        with tempfile.NamedTemporaryFile("w", suffix=".reg", encoding="utf-8", delete=False) as tf:
            tf.write(content)
            rpath = tf.name
        try:
            run_cmd([hr, "--merge", "--prefix=HKEY_LOCAL_MACHINE", str(hive), rpath], timeout=30, check=True)
        finally:
            os.unlink(rpath)
        ctx.log(f"  patched offline {label} hive", "OK")


def save_registry_snapshot(win_root: Path, backup_root: Path, ctx: TaskContext) -> Path:
    cfg = _find_ci(win_root, "Windows/System32/config")
    if not cfg or not (_find_ci(cfg, "SYSTEM")):
        raise FileNotFoundError(f"SYSTEM hive not found under {win_root}")
    stamp = datetime.datetime.now().strftime("%Y%m%d_%H%M%S")
    dest = backup_root / f"config_snapshot_{stamp}"
    shutil.copytree(cfg, dest, dirs_exist_ok=True)
    (backup_root / "LAST_CONFIG_SNAPSHOT.txt").write_text(str(dest), encoding="utf-8")
    ctx.log(f"Saved registry snapshot -> {dest}", "OK")
    return dest


def restore_registry_snapshot(win_root: Path, snapshot_dir: Path, ctx: TaskContext) -> None:
    if not (snapshot_dir / "SYSTEM").is_file():
        raise FileNotFoundError(f"No SYSTEM hive in snapshot: {snapshot_dir}")
    cfg = _find_ci(win_root, "Windows/System32/config")
    if not cfg:
        raise FileNotFoundError(f"config/ folder not found under {win_root}")
    shutil.copytree(snapshot_dir, cfg, dirs_exist_ok=True)
    ctx.log(f"Restored registry snapshot from {snapshot_dir}", "OK")


def fetch_pipagpu_sys(out_dir: Path, ctx: TaskContext) -> Path:
    """Download open-source boot-start pipagpu.sys from GitHub Release pipagpu-v1.0.0."""
    out_dir.mkdir(parents=True, exist_ok=True)
    dest = out_dir / "pipagpu.sys"
    dl_url = CONST["pipagpu_fallback_url"]
    expected_sha = CONST["pipagpu_fallback_sha256"]
    try:
        req = urllib.request.Request(CONST["pipagpu_release_api"], headers={"User-Agent": "woa-pipa-installer"})
        with urllib.request.urlopen(req, timeout=25) as resp:
            rel = json.loads(resp.read().decode("utf-8"))
        assets = rel.get("assets") or []
        for a in assets:
            if a.get("name") == "pipagpu.sys":
                dl_url = a.get("browser_download_url") or dl_url
                dg = a.get("digest") or ""
                if dg.startswith("sha256:"):
                    expected_sha = dg[7:].lower()
        if not expected_sha:
            for a in assets:
                if a.get("name") == "pipagpu.sys.sha256":
                    sreq = urllib.request.Request(a["browser_download_url"], headers={"User-Agent": "woa-pipa-installer"})
                    with urllib.request.urlopen(sreq, timeout=20) as sr:
                        m = re.search(r"([0-9a-fA-F]{64})", sr.read().decode("ascii", errors="ignore"))
                        if m:
                            expected_sha = m.group(1).lower()
    except Exception as exc:
        ctx.log(f"GitHub release lookup for pipagpu.sys failed ({exc}); trying direct URL.", "WARN")

    if dest.is_file() and expected_sha and sha256_file(dest).lower() == expected_sha:
        ctx.log(f"Cached pipagpu.sys verified ({expected_sha}).", "OK")
        return dest

    _download_file(dl_url, dest, ctx, "pipagpu.sys", timeout=60)
    actual_sha = sha256_file(dest).lower()
    if expected_sha and actual_sha != expected_sha:
        dest.unlink(missing_ok=True)
        raise ValueError(f"pipagpu.sys SHA256 mismatch! Expected {expected_sha}, got {actual_sha}.")
    ctx.log(f"pipagpu.sys ready ({actual_sha}).", "OK")
    return dest


def install_pipagpu_and_qcsmmu_offline(
    win_root: Path,
    kona_drivers_dir: Optional[Path],
    work_dir: Path,
    ctx: TaskContext,
) -> bool:
    """Install boot-start pipagpu.sys + locally patch/pre-seed Kona BSP qcsmmu8250 (never raw stock)."""
    if not kona_drivers_dir or not kona_drivers_dir.is_dir():
        return False
    smmu_src = _find_ci(kona_drivers_dir, "SOC/SMMU")
    if not smmu_src or not smmu_src.is_dir():
        ctx.log("Kona BSP SOC/SMMU not found; skipping GPU SMMU setup.", "WARN")
        return False

    try:
        hr = shutil.which("hivexregedit")
        sys_hive = _find_ci(win_root, "Windows/System32/config/SYSTEM")
        drv_dir = _find_ci(win_root, "Windows/System32/drivers") or (win_root / "Windows" / "System32" / "drivers")
        if not hr or not sys_hive:
            ctx.log("hivexregedit or offline SYSTEM hive missing; skipping GPU SMMU setup.", "WARN")
            return False

        # 1. Install open-source boot-start pipagpu.sys (Group=Base, Start=0)
        pipagpu_sys = fetch_pipagpu_sys(work_dir / "pipagpu", ctx)
        shutil.copy2(pipagpu_sys, drv_dir / "pipagpu.sys")
        pipagpu_reg = (
            "Windows Registry Editor Version 5.00\r\n\r\n"
            "[HKEY_LOCAL_MACHINE\\ControlSet001\\Services\\pipagpu]\r\n"
            '"Type"=dword:00000001\r\n'
            '"Start"=dword:00000000\r\n'
            '"ErrorControl"=dword:00000000\r\n'
            '"Group"="Base"\r\n'
            '"ImagePath"=hex(2):53,00,79,00,73,00,74,00,65,00,6d,00,33,00,32,00,5c,00,64,00,72,00,69,00,76,00,65,00,72,00,73,00,5c,00,70,00,69,00,70,00,61,00,67,00,70,00,75,00,2e,00,73,00,79,00,73,00,00,00\r\n'
        )
        with tempfile.NamedTemporaryFile("w", suffix=".reg", encoding="utf-8", delete=False) as tf:
            tf.write(pipagpu_reg)
            tpath = tf.name
        try:
            run_cmd([hr, "--merge", "--prefix=HKEY_LOCAL_MACHINE", str(sys_hive), tpath], timeout=30, check=True)
        finally:
            os.unlink(tpath)
        ctx.log("Installed boot-start pipagpu.sys helper (Group=Base, Start=0).", "OK")

        # 2. Locally patch user's Kona BSP SOC/SMMU via tools/patch_qcsmmu.py
        import sys as _sys
        tools_dir = str(REPO_ROOT / "tools")
        if tools_dir not in _sys.path:
            _sys.path.insert(0, tools_dir)
        import patch_qcsmmu  # type: ignore

        patched_dir = win_root / "pipa" / "drivers" / "qcsmmu_patched"
        notes = patch_qcsmmu.patch_smmu_dir(smmu_src, patched_dir, emit_reg=True)
        for n in notes:
            ctx.log(f"  qcsmmu: {n}", "INFO")

        shutil.copy2(patched_dir / "qcsmmu8250.sys", drv_dir / "qcsmmu8250.sys")
        smmc = _find_ci(patched_dir, "SMMC.bin")
        if smmc and smmc.is_file():
            shutil.copy2(smmc, drv_dir / "SMMC.bin")

        svc_reg = patched_dir / "qcsmmu_service.reg"
        run_cmd([hr, "--merge", "--prefix=HKEY_LOCAL_MACHINE", str(sys_hive), str(svc_reg)], timeout=30, check=True)
        ctx.log("Pre-seeded patched qcsmmu8250 service (OFFI[5]=0xFF); first-boot script will bind ACPI\\QCOM2509.", "OK")
        return True
    except Exception as exc:
        ctx.log(f"GPU SMMU auto-setup skipped: {exc}", "WARN")
        ctx.log("DO NOT install stock unpatched qcsmmu8250 manually (writes 0x3DA6008 and hangs pipa).", "WARN")
        return False


def stage_driverpack_and_kona(
    win_root: Path,
    driverpack_dir: Optional[Path],
    kona_drivers_dir: Optional[Path],
    extra_dir: Optional[Path],
    use_full_kona: bool,
    backup_root: Optional[Path],
    ctx: TaskContext,
) -> tuple[bool, bool, bool]:
    has_kona = False
    has_extra = False
    has_dp = False

    if backup_root:
        save_registry_snapshot(win_root, backup_root, ctx)

    # 1. Stage Kona BSP packages listed in batch_full.txt / batch_base.txt
    if kona_drivers_dir and kona_drivers_dir.is_dir():
        batch_file = CORE_DIR / ("batch_full.txt" if use_full_kona else "batch_base.txt")
        if batch_file.is_file():
            dst_kona = win_root / "pipa" / "drivers" / "kona"
            dst_kona.mkdir(parents=True, exist_ok=True)
            lines = [l.strip() for l in batch_file.read_text(encoding="utf-8").splitlines() if l.strip() and not l.strip().startswith("#")]
            copied = 0
            for rel in lines:
                src = _find_ci(kona_drivers_dir, rel)
                if src and src.is_dir():
                    target = dst_kona / rel.replace("\\", "/")
                    target.parent.mkdir(parents=True, exist_ok=True)
                    shutil.copytree(src, target, dirs_exist_ok=True)
                    copied += 1
            ctx.log(f"Staged {copied}/{len(lines)} Kona BSP packages -> C:\\pipa\\drivers\\kona\\", "OK")
            has_kona = copied > 0

    # 2. Stage optional Extra drivers (e.g. qcpep8250)
    if extra_dir and extra_dir.is_dir():
        dst_extra = win_root / "pipa" / "drivers" / "extra"
        shutil.copytree(extra_dir, dst_extra, dirs_exist_ok=True)
        ctx.log("Staged Extra drivers -> C:\\pipa\\drivers\\extra\\", "OK")
        has_extra = True

    # 3. Stage driverpack INF + copy standalone .sys / .dll / firstboot + merge sys/*.reg
    if driverpack_dir and (driverpack_dir / "inf").is_dir():
        dst_inf = win_root / "pipa" / "drivers" / "driverpack_inf"
        shutil.copytree(driverpack_dir / "inf", dst_inf, dirs_exist_ok=True)
        has_dp = True
        ctx.log("Staged driverpack/inf -> C:\\pipa\\drivers\\driverpack_inf\\", "OK")

        drv_dir = _find_ci(win_root, "Windows/System32/drivers") or (win_root / "Windows" / "System32" / "drivers")
        sys32_dir = _find_ci(win_root, "Windows/System32") or (win_root / "Windows" / "System32")
        pipa_dir = win_root / "pipa"
        pipa_dir.mkdir(parents=True, exist_ok=True)

        sys_src = driverpack_dir / "sys"
        if sys_src.is_dir():
            for f in sys_src.glob("*.sys"):
                shutil.copy2(f, drv_dir / f.name)
            ctx.log("Copied standalone kernel drivers (sys/*.sys -> System32/drivers/).", "OK")
            hr = shutil.which("hivexregedit")
            sys_hive = _find_ci(win_root, "Windows/System32/config/SYSTEM")
            reg_files = sorted(sys_src.glob("*.reg"))
            if reg_files and hr and sys_hive:
                ctx.log(f"Merging {len(reg_files)} service .reg file(s) into offline SYSTEM hive...", "INFO")
                for rf in reg_files:
                    converted = _convert_pipaoff_reg_to_hklm(rf.read_bytes())
                    with tempfile.NamedTemporaryFile("w", suffix=".reg", encoding="utf-8", delete=False) as tf:
                        tf.write(converted)
                        tpath = tf.name
                    try:
                        run_cmd([hr, "--merge", "--prefix=HKEY_LOCAL_MACHINE", str(sys_hive), tpath], timeout=30, check=True)
                    finally:
                        os.unlink(tpath)
                    ctx.log(f"  merged {rf.name}", "OK")

        vcam_dll = driverpack_dir / "app" / "pipavcam.dll"
        if vcam_dll.is_file():
            shutil.copy2(vcam_dll, sys32_dir / "pipavcam.dll")
        for f in (
            driverpack_dir / "app" / "pipavcam_setup.exe",
            driverpack_dir / "pipa-test.cer",
            driverpack_dir / "firstboot" / "firstboot.ps1",
        ):
            if f.is_file():
                shutil.copy2(f, pipa_dir / f.name)
        ctx.log("Copied firstboot.ps1, pipa-test.cer, pipavcam_setup.exe -> C:\\pipa\\", "OK")
        for sub in ("svc", "usb"):
            sub_src = driverpack_dir / "app" / sub
            if sub_src.is_dir():
                shutil.copytree(sub_src, pipa_dir / sub, dirs_exist_ok=True)
                ctx.log(f"Staged app/{sub} -> C:\\pipa\\{sub}\\ (set up by firstboot.ps1)", "OK")

    return has_kona, has_extra, has_dp


def _copy_matching(src_dir: Path, pattern: str, dst_dir: Path) -> int:
    if not src_dir.is_dir():
        return 0
    rx = re.compile(pattern, re.I)
    items = [p for p in src_dir.iterdir() if p.is_file() and rx.search(p.name)]
    if not items:
        return 0
    dst_dir.mkdir(parents=True, exist_ok=True)
    for it in items:
        shutil.copy2(it, dst_dir / it.name)
    return len(items)


def deploy_firmware_offline(win_root: Path, fw_dir: Path, ctx: TaskContext) -> None:
    if not fw_dir.is_dir():
        ctx.log(f"Firmware folder not found: {fw_dir} (skipping firmware deploy).", "WARN")
        return
    ctx.log(f"Deploying pipa firmware from {fw_dir} to exact driver locations...", "STEP")
    win = _find_ci(win_root, "Windows") or (win_root / "Windows")
    drv = _find_ci(win, "System32/drivers") or (win / "System32" / "drivers")

    n = _copy_matching(fw_dir, r"^(a650_gmu\.bin|a650_sqe\.fw|a650_zap\.(elf|mdt|b\d\d))$", win / "pipagpu")
    ctx.log(f"  GPU firmware -> C:\\Windows\\pipagpu\\ ({n} files)", "OK" if n >= 3 else "WARN")

    n = _copy_matching(fw_dir, r"^nt36532_(csot|tianma)\.bin$", drv)
    ctx.log(f"  Touch firmware -> C:\\Windows\\System32\\drivers\\ ({n} files)", "OK" if n >= 2 else "WARN")

    n = _copy_matching(fw_dir, r"^ht(btfw20\.tlv|nv20\.bin)$", drv)
    ctx.log(f"  Bluetooth firmware -> C:\\Windows\\System32\\drivers\\ ({n} files)", "OK" if n >= 2 else "WARN")

    n = _copy_matching(fw_dir, r"^venus\.(mdt|b\d\d)$", drv / "dby_venus")
    ctx.log(f"  Venus video firmware -> C:\\Windows\\System32\\drivers\\dby_venus\\ ({n} files)", "OK" if n >= 1 else "WARN")

    n = _copy_matching(fw_dir, r"^slpi\.(mdt|b\d\d)$", drv / "dby-sensors")
    ctx.log(f"  SLPI sensors firmware -> C:\\Windows\\System32\\drivers\\dby-sensors\\ ({n} files)", "OK" if n >= 1 else "WARN")

    ps_src = fw_dir / "persist_sensors"
    if ps_src.is_dir():
        shutil.copytree(ps_src, drv / "dby-sensors" / "persist_sensors", dirs_exist_ok=True)
        ctx.log("  Sensor calibration -> C:\\Windows\\System32\\drivers\\dby-sensors\\persist_sensors\\", "OK")

    n = _copy_matching(fw_dir, r"^(adsp\.(mdt|b\d\d)|aw88230_2113_pipa\.bin)$", drv / "pipa-audio")
    ctx.log(f"  Speakers firmware -> C:\\Windows\\System32\\drivers\\pipa-audio\\ ({n} files)", "OK" if n >= 2 else "WARN")

    # Stage bd_pipa255.elf for linux_postinstall.ps1 AND swap any already-present bdwlan.*
    bdf = fw_dir / "bd_pipa255.elf"
    if bdf.is_file():
        pipa_dir = win_root / "pipa"
        pipa_dir.mkdir(parents=True, exist_ok=True)
        shutil.copy2(bdf, pipa_dir / "bd_pipa255.elf")
        swapped = swap_wifi_bdf_offline(win_root, bdf, ctx)
        if swapped == 0:
            ctx.log("  Staged bd_pipa255.elf -> C:\\pipa\\bd_pipa255.elf (first-boot script will swap bdwlan.* after WLAN driver installs)", "INFO")


def swap_wifi_bdf_offline(win_root: Path, bdf_path: Path, ctx: TaskContext) -> int:
    if not bdf_path.is_file():
        ctx.log(f"Wi-Fi BDF not found: {bdf_path}", "WARN")
        return 0
    drv = _find_ci(win_root, "Windows/System32/drivers")
    if not drv:
        return 0
    bk = win_root / "pipa" / "bdf_backup"
    bk.mkdir(parents=True, exist_ok=True)
    src_md5 = md5_file(bdf_path)
    count = 0
    for name in ("bdwlan.elf", "bdwlan.e11", "bdwlan.e12", "bdwlan.e13", "bdwlan.e14", "bdwlan.e15", "bdwlan.e16", "bdwlan.e17", "bdwlan.e18"):
        f = _find_ci(drv, name)
        if f and f.is_file():
            bk_file = bk / f.name
            if not bk_file.exists():
                shutil.copy2(f, bk_file)
            shutil.copy2(bdf_path, f)
            count += 1
            ctx.log(f"  swapped {f.name} -> md5 {src_md5}", "OK")
    return count


def fastboot_boot_uefi(img_path: Path, ctx: TaskContext) -> None:
    fb_bin = shutil.which("fastboot")
    if not fb_bin:
        raise RuntimeError("fastboot not found.")
    info = validate_android_img(img_path)
    ctx.log(f"Safe temporary boot: {info['path']} ({info['size_mib']} MiB, MD5 {info['md5']})", "STEP")
    fb = wait_for_fastboot(ctx)
    if not fb.is_pipa:
        raise RuntimeError(f"Connected fastboot device is '{fb.product}', NOT 'pipa'!")
    if not fb.unlocked:
        raise RuntimeError(f"Bootloader is NOT unlocked ({fb.unlocked_raw}).")
    res = run_cmd([fb_bin, "boot", info["path"]], timeout=60)
    ctx.log((res.stdout + " " + res.stderr).strip(), "OK" if res.returncode == 0 else "ERROR")
    if res.returncode != 0:
        raise RuntimeError(f"fastboot boot failed (exit {res.returncode}).")
    ctx.log("UEFI boot command sent! Nothing on the tablet was overwritten.", "OK")


def fastboot_flash_boot_a(img_path: Path, ctx: TaskContext, is_restore: bool = False) -> None:
    fb_bin = shutil.which("fastboot")
    if not fb_bin:
        raise RuntimeError("fastboot not found.")
    info = validate_android_img(img_path)
    label = "RESTORE original boot_a backup" if is_restore else "FLASH UEFI into boot_a"
    ctx.log(f"{label}: {info['path']} ({info['size_mib']} MiB, MD5 {info['md5']})", "STEP")
    fb = wait_for_fastboot(ctx)
    if not fb.is_pipa:
        raise RuntimeError(f"Refusing to flash: device product is '{fb.product}', expected 'pipa'.")
    if not fb.unlocked:
        raise RuntimeError(f"Refusing to flash: bootloader is not unlocked ({fb.unlocked_raw}).")
    if fb.current_slot != "a":
        raise RuntimeError(f"Refusing to flash: current-slot is '{fb.current_slot}', expected 'a'.")
    if fb.boot_a_size > 0 and fb.boot_a_size != CONST["max_boot_a_size"]:
        raise RuntimeError(f"Refusing to flash: unexpected boot_a size {fb.boot_a_size}.")
    res = run_cmd([fb_bin, "flash", "boot_a", info["path"]], timeout=90)
    ctx.log((res.stdout + " " + res.stderr).strip(), "OK" if res.returncode == 0 else "ERROR")
    if res.returncode != 0:
        raise RuntimeError("FLASH FAILED! Tablet is still in fastboot. Use Emergency Restore boot_a.img immediately.")
    run_cmd([fb_bin, "reboot"], timeout=20)
    ctx.log("boot_a flashed successfully. Rebooting tablet...", "OK")


def collect_tablet_logs(win_root: Path, out_root: Path, ctx: TaskContext) -> Path:
    stamp = datetime.datetime.now().strftime("%Y%m%d_%H%M%S")
    out = out_root / f"windows_logs_{stamp}"
    out.mkdir(parents=True, exist_ok=True)
    ctx.log(f"Collecting tablet Windows logs -> {out} ...", "STEP")
    rel_items = [
        "pipa-logs",
        "Windows/INF/setupapi.dev.log",
        "Windows/INF/setupapi.offline.log",
        "Windows/System32/winevt/Logs/System.evtx",
        "Windows/Panther/setupact.log",
        "Windows/Panther/UnattendGC/setupact.log",
        "Windows/Temp/pipa-audio.log",
        "Windows/Minidump",
    ]
    for rel in rel_items:
        src = _find_ci(win_root, rel)
        if not src:
            continue
        dst = out / src.name
        if src.is_dir():
            shutil.copytree(src, dst, dirs_exist_ok=True)
        else:
            shutil.copy2(src, dst)
    ctx.log(f"Logs collected to {out}", "OK")
    return out


class MountGuard:
    """Context manager to mount/unmount a block partition safely on Linux."""

    def __init__(self, dev_path: str, mnt_dir: Path, fstype: Optional[str] = None):
        self.dev_path = dev_path
        self.mnt_dir = mnt_dir
        self.fstype = fstype
        self.mounted_by_us = False

    def __enter__(self) -> Path:
        self.mnt_dir.mkdir(parents=True, exist_ok=True)
        cmd = ["mount"]
        if self.fstype:
            cmd += ["-t", self.fstype]
        cmd += [self.dev_path, str(self.mnt_dir)]
        res = run_cmd(cmd, timeout=30)
        if res.returncode != 0:
            raise RuntimeError(f"Failed to mount {self.dev_path} -> {self.mnt_dir}: {res.stderr.strip()}")
        self.mounted_by_us = True
        return self.mnt_dir

    def __exit__(self, exc_type, exc, tb) -> None:
        if self.mounted_by_us:
            run_cmd(["sync"], timeout=60)
            run_cmd(["umount", str(self.mnt_dir)], timeout=30)


def run_full_install(cfg: dict, ctx: TaskContext) -> None:
    """Execute the full 11-step unlocked-bootloader-only pipa Windows 11 install on Linux."""
    if os.geteuid() != 0:
        raise PermissionError("Full install requires root privileges (launch with ./launch-pipa-installer.sh or sudo -E).")

    work_dir = Path(cfg["work_dir"]).expanduser()
    backup_dir = work_dir / "backup"
    rec_dir = work_dir / "recovery"
    uefi_dir = work_dir / "uefi"
    fw_dir = Path(cfg["firmware_dir"]).expanduser() if cfg.get("firmware_dir") else (work_dir / "firmware")
    for d in (work_dir, backup_dir, rec_dir, uefi_dir, fw_dir):
        d.mkdir(parents=True, exist_ok=True)

    # 0. Auto-fetch missing prerequisites
    dp_dir = Path(cfg["driverpack_dir"]).expanduser() if cfg.get("driverpack_dir") else (REPO_ROOT / "driverpack")
    if not (dp_dir / "inf").is_dir():
        ctx.log("driverpack not selected - downloading latest verified release from GitHub...", "STEP")
        dp_dir = fetch_driverpack_release(dp_dir, ctx)

    kona_dir = Path(cfg["kona_bsp_dir"]).expanduser() if cfg.get("kona_bsp_dir") else None
    if not kona_dir or not kona_dir.is_dir():
        ctx.log("Kona BSP not selected - downloading WOA-Project/windows_silicon_qcom_kona...", "STEP")
        kona_dir = fetch_kona_bsp(work_dir, ctx)

    extra_dir = Path(cfg["extra_drivers_dir"]).expanduser() if cfg.get("extra_drivers_dir") else None
    part_mode = cfg.get("partition_mode", "Auto")
    dual_gib = int(cfg.get("dual_boot_win_gib", 120))

    with tempfile.TemporaryDirectory(prefix="pipa_mnt_") as td:
        tmp_root = Path(td)
        iso_mnt_dir: Optional[str] = None
        try:
            # 1. Resolve Windows image
            ctx.log("=== Step 1/11: Checking Windows 11 ARM64 image ===", "STEP")
            src_info = resolve_windows_image_source(cfg["win_source_path"], tmp_root, ctx)
            iso_mnt_dir = src_info["mounted_dir"]
            wim_path = src_info["wim_path"]
            wim_idx = int(cfg.get("wim_index", 1))
            editions = scan_wim_editions(wim_path)
            sel = next((e for e in editions if e["index"] == wim_idx), None)
            if sel:
                ctx.log(f"Image: {sel['name']} ({sel['arch']}, build {sel['build']}, index {wim_idx})", "INFO")
                if sel["arch"] and "arm64" not in sel["arch"].lower():
                    ctx.log(f"Warning: architecture reported as '{sel['arch']}' (expected ARM64)!", "WARN")

            # 2. Pre-wipe Android /vendor/firmware & persist pull
            adb_info = get_adb_info()
            if cfg.get("do_extract_fw", True) and adb_info and adb_info.mode == "device":
                ctx.log("=== Step 2/11: Pulling Android /vendor/firmware & persist sensors (pre-wipe) ===", "STEP")
                pull_vendor_firmware_adb(fw_dir, ctx)

            # 3. Auto-download & boot TWRP recovery
            existing_disks = find_pipa_ufs_disks()
            need_rec = (
                part_mode != "Skip"
                or cfg.get("do_backup", True)
                or (cfg.get("do_extract_fw", True) and not (backup_dir / "modem_a.img").is_file())
                or not existing_disks
            )
            if need_rec:
                ctx.log("=== Step 3/11: Entering TWRP recovery (auto-download + temporary fastboot boot) ===", "STEP")
                enter_twrp_recovery(rec_dir, ctx, custom_recovery_path=cfg.get("recovery_image_path", ""))
                if cfg.get("do_extract_fw", True):
                    pull_vendor_firmware_adb(fw_dir, ctx)

            # 4. MD5-verified backup
            if cfg.get("do_backup", True):
                ctx.log("=== Step 4/11: Backing up critical partitions (MD5 verified) ===", "STEP")
                backup_partitions_md5(backup_dir, ctx)
            else:
                ctx.log("=== Step 4/11: Partition backup skipped by user ===", "WARN")

            # 5. Extract firmware from modem_a / bluetooth_a + download GPU fw
            if cfg.get("do_extract_fw", True):
                ctx.log("=== Step 5/11: Extracting modem_a/bluetooth_a firmware ===", "STEP")
                extract_firmware_from_backups(backup_dir, fw_dir, ctx)
                if cfg.get("download_gpu_fw", True):
                    fetch_redistributable_gpu_fw(fw_dir, ctx)

            # 6. Auto-partition UFS LUN0 (/dev/block/sda)
            ctx.log(f"=== Step 6/11: Storage partitioning (mode: {part_mode}) ===", "STEP")
            part_res = auto_partition_sda(backup_dir, part_mode, dual_gib, ctx)

            # 7. Export whole UFS LUN0 via USB Mass Storage
            ctx.log("=== Step 7/11: Connecting to tablet UFS LUN0 (GPT) over USB Mass Storage ===", "STEP")
            disk = start_twrp_mass_storage(ctx) if (part_res["partitioned"] or not find_pipa_ufs_disks()) else find_pipa_ufs_disks()[0]
            if not disk.is_gpt:
                raise RuntimeError(f"Tablet disk {disk.path} is not GPT!")
            if not disk.esp_part or not disk.win_part:
                raise RuntimeError(f"Could not locate both esp and win partitions on {disk.path}.")

            # Ensure target partitions are not mounted
            for p in (disk.esp_part, disk.win_part):
                if p.mountpoint:
                    run_cmd(["umount", p.path], timeout=20)

            # 8. Format ESP (FAT32) & Windows (NTFS)
            ctx.log(f"=== Step 8/11: Formatting {disk.esp_part.path} (FAT32 ESP) and {disk.win_part.path} (NTFS Windows) ===", "STEP")
            run_cmd(["mkfs.vfat", "-F", "32", "-n", "ESP", disk.esp_part.path], timeout=120, check=True)
            run_cmd(["mkfs.ntfs", "-f", "-L", "Windows", disk.win_part.path], timeout=180, check=True)
            ctx.log("Formatted ESP (FAT32) and Windows (NTFS).", "OK")

            # Read GPT Disk GUID + Partition GUIDs directly from disk header
            gpt = parse_gpt_from_path(disk.path, sector_size=4096)
            esp_gpt = gpt.find_by_name("esp")
            win_gpt = gpt.find_by_name("win")
            if not esp_gpt or not win_gpt:
                raise RuntimeError("Failed to read esp/win GUIDs from GPT header after formatting.")

            # 9-10. Mount, apply WIM, unattend, registry, BCD, stage drivers & firmware
            with MountGuard(disk.win_part.path, tmp_root / "win", fstype="ntfs3") if Path("/sys/module/ntfs3").exists() else MountGuard(disk.win_part.path, tmp_root / "win", fstype="ntfs-3g") as win_mnt:
                ctx.log("=== Step 9/11: Applying Windows 11 ARM64 image ===", "STEP")
                apply_wim_with_progress(wim_path, wim_idx, win_mnt, ctx)

                ctx.log("=== Step 10/11: Configuring unattend, registry, BCD, drivers & firmware ===", "STEP")
                has_kona, has_extra, has_dp = stage_driverpack_and_kona(
                    win_mnt, dp_dir, kona_dir, extra_dir, bool(cfg.get("use_full_kona", True)), work_dir, ctx
                )
                has_qcsmmu = install_pipagpu_and_qcsmmu_offline(win_mnt, kona_dir, work_dir, ctx)
                deploy_firmware_offline(win_mnt, fw_dir, ctx)
                auto_fb = bool(cfg.get("auto_firstboot", True))
                write_linux_postinstall_script(win_mnt, has_kona, has_extra, has_dp, auto_fb, has_qcsmmu=has_qcsmmu)
                write_unattend_xml(
                    win_mnt / "Windows" / "Panther" / "unattend.xml",
                    username=cfg["username"],
                    password=cfg["password"],
                    computer_name=cfg.get("computer_name", "PIPA"),
                    time_zone=cfg.get("time_zone", "India Standard Time"),
                    auto_logon=bool(cfg.get("auto_logon", True)),
                    auto_postinstall=auto_fb,
                )
                apply_offline_base_registry(win_mnt, ctx)

                with MountGuard(disk.esp_part.path, tmp_root / "esp", fstype="vfat") as esp_mnt:
                    install_efi_boot_files(
                        win_root=win_mnt,
                        esp_root=esp_mnt,
                        disk_guid=gpt.disk_guid,
                        esp_part_guid=esp_gpt.unique_guid,
                        win_part_guid=win_gpt.unique_guid,
                        enable_debug=bool(cfg.get("enable_kdnet", False)),
                        log=ctx.log,
                    )

            # 11. Boot / Flash UEFI (auto-downloads verified Mu-pipa.img if blank)
            ctx.log("=== Step 11/11: UEFI Boot / Flash ===", "STEP")
            if cfg.get("safe_fastboot_boot", True) or cfg.get("flash_boot_a", False):
                uefi_img = fetch_release_image("uefi", uefi_dir, ctx, custom_path=cfg.get("uefi_image_path", ""))
                if cfg.get("flash_boot_a", False):
                    fastboot_flash_boot_a(uefi_img, ctx)
                else:
                    fastboot_boot_uefi(uefi_img, ctx)
            else:
                ctx.log("No boot action selected; installation complete.", "INFO")

            ctx.progress(100, "Installation complete!")
            ctx.log("INSTALL COMPLETE! On first desktop boot, linux_postinstall.ps1 installs all staged drivers, swaps Wi-Fi BDF, runs firstboot.ps1, and reboots once.", "OK")
        finally:
            if iso_mnt_dir:
                run_cmd(["umount", iso_mnt_dir], timeout=15)
