#!/usr/bin/env python3
"""Dark-themed tkinter GUI for Xiaomi Pad 6 (pipa) Windows 11 ARM64 One-Click Installer (Linux).

Run via ./launch-pipa-installer.sh (auto-checks deps & preserves display under sudo).
Supports --self-check for headless CI validation.
"""

from __future__ import annotations

import datetime
import os
import queue
import shutil
import subprocess
import sys
import tempfile
import threading
import time
import xml.etree.ElementTree as ET
from pathlib import Path
from typing import Any, Callable, Optional

# Ensure sibling imports work regardless of CWD
THIS_DIR = Path(__file__).resolve().parent
if str(THIS_DIR) not in sys.path:
    sys.path.insert(0, str(THIS_DIR))

import pipa_bcd
import pipa_core as core


def run_self_check() -> int:
    """Headless validation usable in CI without an X11 display."""
    pipa_bcd._self_test()

    # Validate FAT12/16 extractor on synthetic image? Also verify unattend.xml & linux_postinstall.ps1
    with tempfile.TemporaryDirectory(prefix="pipa_sc_") as td:
        tdir = Path(td)
        xml_path = tdir / "unattend.xml"
        core.write_unattend_xml(xml_path, "pipa", "P@ss<&>123!", "PIPA", "India Standard Time", True, True)
        ET.parse(xml_path)

        ps_path = core.write_linux_postinstall_script(tdir, True, True, True, True)
        ps_txt = ps_path.read_text(encoding="utf-8")
        assert "pnputil /add-driver" in ps_txt and "firstboot.ps1" in ps_txt

        # Verify PIPAOFF rewrite helper
        reg_u16 = (
            "Windows Registry Editor Version 5.00\r\n"
            "[HKEY_LOCAL_MACHINE\\PIPAOFF\\ControlSet001\\Services\\pipacam]\r\n"
        ).encode("utf-16")
        rewritten = core._convert_pipaoff_reg_to_hklm(reg_u16)
        assert "PIPAOFF" not in rewritten.upper()
        assert r"HKEY_LOCAL_MACHINE\ControlSet001\Services\pipacam" in rewritten

        # Verify synthetic FAT16 extraction
        fat_img = _build_synthetic_fat16(tdir / "modem_a.img", b"TEST_HTBTFW", "HTBTFW20TLV")
        ext = core.extract_fat_firmware_from_image(fat_img, tdir / "fw")
        assert any(name.lower() == "htbtfw20.tlv" and sz == 11 for name, sz in ext), f"Unexpected FAT extract: {ext}"
        assert (tdir / "fw" / "htbtfw20.tlv").read_bytes() == b"TEST_HTBTFW"

    # Verify tkinter imports cleanly (no display required to import module)
    import tkinter  # noqa: F401
    print("[OK] Linux GUI self-check passed (unattend.xml, postinstall.ps1, PIPAOFF .reg, FAT16 extract, tkinter import)")
    return 0


def _build_synthetic_fat16(path: Path, payload: bytes, name83: str) -> Path:
    """Create a tiny valid FAT16 image containing one 8.3 file for self-testing."""
    import struct

    bps, spc, res, nf, rootn, tot = 512, 1, 1, 2, 16, 4200
    fsz = 17  # enough FAT16 entries for 4200 clusters
    img = bytearray(tot * bps)
    # BPB
    img[0:3] = b"\xeb\x3c\x90"
    img[3:11] = b"MSDOS5.0"
    struct.pack_into("<HBHBHH", img, 11, bps, spc, res, nf, rootn, tot)
    img[21] = 0xF8
    struct.pack_into("<H", img, 22, fsz)
    # FAT1 & FAT2 entries 0,1,2(EOF)
    for fi in range(nf):
        foff = (res + fi * fsz) * bps
        struct.pack_into("<HHH", img, foff, 0xFFF8, 0xFFFF, 0xFFFF)
    # Root dir entry 0
    roff = (res + nf * fsz) * bps
    img[roff : roff + 11] = name83.encode("ascii").ljust(11)[:11]
    img[roff + 11] = 0x20
    struct.pack_into("<H", img, roff + 26, 2)
    struct.pack_into("<I", img, roff + 28, len(payload))
    # Data cluster 2
    doff = roff + ((rootn * 32 + bps - 1) // bps) * bps
    img[doff : doff + len(payload)] = payload
    path.write_bytes(img)
    return path


# ---------------------------------------------------------------------------
# GUI Application
# ---------------------------------------------------------------------------

BG_BASE = "#0D1117"
BG_SIDE = "#11161F"
BG_CARD = "#161C27"
BG_INPUT = "#0F141C"
BORDER = "#263042"
ACCENT = "#2563EB"
ACCENT_HOVER = "#1D4ED8"
DANGER = "#991B1B"
TEXT_MAIN = "#E6EDF3"
TEXT_MUTED = "#8B98AD"
OK_BG, OK_FG = "#0F2E1E", "#86EFAC"
WARN_BG, WARN_FG = "#33240D", "#FDE68A"


def launch_gui() -> int:
    import tkinter as tk
    from tkinter import filedialog, messagebox, scrolledtext, ttk

    class PipaLinuxApp:
        def __init__(self, root: tk.Tk) -> None:
            self.root = root
            self.root.title("Xiaomi Pad 6 (pipa) - Windows 11 One-Click Installer (Linux)")
            self.root.geometry("1160x780")
            self.root.minsize(1020, 680)
            self.root.configure(bg=BG_BASE)

            self.default_work = Path.home() / "pipa-installer-work"
            self.default_dp = core.REPO_ROOT / "driverpack" if (core.REPO_ROOT / "driverpack" / "inf").is_dir() else Path("")

            self.log_queue: queue.Queue[tuple[str, str]] = queue.Queue()
            self.prog_state: dict[str, Any] = {"pct": 0.0, "status": "Ready", "running": False, "start": 0.0, "error": None, "done": False}
            self.cancel_event = threading.Event()
            self.busy_buttons: list[tk.Widget] = []

            self._init_styles()
            self._build_vars()
            self._build_layout()
            self._show_view("install")
            self.root.after(150, self._pump_events)
            self.root.after(300, self.refresh_status)

        def _init_styles(self) -> None:
            st = ttk.Style(self.root)
            try:
                st.theme_use("clam")
            except tk.TclError:
                pass
            st.configure(".", background=BG_BASE, foreground=TEXT_MAIN, font=("DejaVu Sans", 10))
            st.configure("Card.TFrame", background=BG_CARD)
            st.configure("Side.TFrame", background=BG_SIDE)
            st.configure("Base.TFrame", background=BG_BASE)
            st.configure("TProgressbar", troughcolor="#1E293B", background="#3B82F6", thickness=10, borderwidth=0)
            st.configure("Treeview", background=BG_INPUT, fieldbackground=BG_INPUT, foreground=TEXT_MAIN, rowheight=24, borderwidth=0)
            st.configure("Treeview.Heading", background="#1E293B", foreground=TEXT_MAIN, relief="flat")
            st.map("Treeview", background=[("selected", "#1E3A8A")])
            st.configure("TCheckbutton", background=BG_CARD, foreground="#CBD5E1")
            st.map("TCheckbutton", background=[("active", BG_CARD)])
            st.configure("TRadiobutton", background=BG_CARD, foreground="#CBD5E1")
            st.map("TRadiobutton", background=[("active", BG_CARD)])
            st.configure("TCombobox", fieldbackground=BG_INPUT, background="#1F2937", foreground=TEXT_MAIN)

        def _build_vars(self) -> None:
            self.v_win = tk.StringVar()
            self.v_edition = tk.StringVar()
            self.v_dp = tk.StringVar(value=str(self.default_dp) if str(self.default_dp) != "." else "")
            self.v_kona = tk.StringVar()
            self.v_extra = tk.StringVar()
            self.v_fw = tk.StringVar(value=str(self.default_work / "firmware"))
            self.v_uefi = tk.StringVar()
            self.v_rec = tk.StringVar()
            self.v_work = tk.StringVar(value=str(self.default_work))
            self.v_user = tk.StringVar(value="pipa")
            self.v_pwd = tk.StringVar()
            self.v_pc = tk.StringVar(value="PIPA")
            self.v_tz = tk.StringVar(value="India Standard Time")
            self.v_autologon = tk.BooleanVar(value=True)
            self.v_autofb = tk.BooleanVar(value=True)
            self.v_kdnet = tk.BooleanVar(value=False)
            self.v_backup = tk.BooleanVar(value=True)
            self.v_extfw = tk.BooleanVar(value=True)
            self.v_gpufw = tk.BooleanVar(value=True)
            self.v_fullkona = tk.BooleanVar(value=True)
            self.v_partmode = tk.StringVar(value="Auto")
            self.v_dualgib = tk.StringVar(value="120")
            self.v_bootmode = tk.StringVar(value="safe")
            self.v_status = tk.StringVar(value="Ready")
            self.v_elapsed = tk.StringVar(value="")

        def _btn(self, parent: tk.Widget, text: str, cmd: Callable, kind: str = "sec", track_busy: bool = False, **kw: Any) -> tk.Button:
            if kind == "primary":
                bg, fg, abg = ACCENT, "white", ACCENT_HOVER
            elif kind == "danger":
                bg, fg, abg = "#7F1D1D", "white", DANGER
            elif kind == "nav":
                bg, fg, abg = BG_SIDE, "#9AA7BA", "#1A2230"
            else:
                bg, fg, abg = "#1F2937", TEXT_MAIN, "#2B374A"
            b = tk.Button(
                parent,
                text=text,
                command=cmd,
                bg=bg,
                fg=fg,
                activebackground=abg,
                activeforeground="white",
                disabledforeground="#64748B",
                relief="flat",
                bd=0,
                padx=kw.pop("padx", 12),
                pady=kw.pop("pady", 6),
                cursor="hand2",
                font=kw.pop("font", ("DejaVu Sans", 9.5, "bold" if kind == "primary" else "normal")),
                **kw,
            )
            if track_busy:
                self.busy_buttons.append(b)
            return b

        def _entry(self, parent: tk.Widget, var: tk.StringVar, show: str = "") -> tk.Entry:
            return tk.Entry(
                parent,
                textvariable=var,
                show=show,
                bg=BG_INPUT,
                fg=TEXT_MAIN,
                insertbackground=TEXT_MAIN,
                relief="flat",
                highlightthickness=1,
                highlightbackground=BORDER,
                highlightcolor="#3B82F6",
                font=("DejaVu Sans", 9.5),
            )

        def _card(self, parent: tk.Widget, title: str) -> tk.Frame:
            outer = tk.Frame(parent, bg=BG_CARD, highlightthickness=1, highlightbackground=BORDER, padx=14, pady=12)
            outer.pack(fill="x", pady=(0, 11))
            tk.Label(outer, text=title, bg=BG_CARD, fg="#F1F5F9", font=("DejaVu Sans", 11, "bold"), anchor="w").pack(fill="x", pady=(0, 8))
            return outer

        def _build_layout(self) -> None:
            # Header
            hdr = tk.Frame(self.root, bg=BG_SIDE, height=62, highlightthickness=1, highlightbackground=BORDER)
            hdr.pack(fill="x", side="top")
            hdr.pack_propagate(False)

            left_hdr = tk.Frame(hdr, bg=BG_SIDE)
            left_hdr.pack(side="left", padx=16, pady=10)
            badge = tk.Label(left_hdr, text="W", bg=ACCENT, fg="white", width=3, height=1, font=("DejaVu Sans", 13, "bold"))
            badge.pack(side="left", padx=(0, 10), ipady=3)
            title_box = tk.Frame(left_hdr, bg=BG_SIDE)
            title_box.pack(side="left")
            tk.Label(title_box, text="Xiaomi Pad 6 (pipa) Windows 11 Installer — Linux", bg=BG_SIDE, fg="#F1F5F9", font=("DejaVu Sans", 12, "bold"), anchor="w").pack(fill="x")
            tk.Label(title_box, text="Snapdragon 870 (SM8250-AC) • Auto TWRP & GPT • Mu-pipa.img Release • Offline DriverPack", bg=BG_SIDE, fg=TEXT_MUTED, font=("DejaVu Sans", 8.5), anchor="w").pack(fill="x")

            right_hdr = tk.Frame(hdr, bg=BG_SIDE)
            right_hdr.pack(side="right", padx=16)
            self.lbl_adb = tk.Label(right_hdr, text="ADB: Checking", bg="#1E293B", fg="#94A3B8", padx=9, pady=4, font=("DejaVu Sans", 8.5))
            self.lbl_adb.pack(side="left", padx=4)
            self.lbl_fb = tk.Label(right_hdr, text="Fastboot: -", bg="#1E293B", fg="#94A3B8", padx=9, pady=4, font=("DejaVu Sans", 8.5))
            self.lbl_fb.pack(side="left", padx=4)
            self.lbl_disk = tk.Label(right_hdr, text="UFS: -", bg="#1E293B", fg="#94A3B8", padx=9, pady=4, font=("DejaVu Sans", 8.5))
            self.lbl_disk.pack(side="left", padx=4)
            self._btn(right_hdr, "Refresh", self.refresh_status, padx=10, pady=4).pack(side="left", padx=(6, 0))

            # Bottom progress bar
            ftr = tk.Frame(self.root, bg=BG_SIDE, height=50, highlightthickness=1, highlightbackground=BORDER)
            ftr.pack(fill="x", side="bottom")
            ftr.pack_propagate(False)
            tk.Label(ftr, textvariable=self.v_status, bg=BG_SIDE, fg="#CBD5E1", anchor="w", font=("DejaVu Sans", 9.5)).pack(side="left", padx=16, fill="x", expand=True)
            self.prog = ttk.Progressbar(ftr, orient="horizontal", mode="determinate", length=260, maximum=100)
            self.prog.pack(side="left", padx=10)
            tk.Label(ftr, textvariable=self.v_elapsed, bg=BG_SIDE, fg=TEXT_MUTED, width=8, anchor="e").pack(side="right", padx=16)

            # Body
            body = tk.Frame(self.root, bg=BG_BASE)
            body.pack(fill="both", expand=True)

            side = tk.Frame(body, bg=BG_SIDE, width=210, highlightthickness=1, highlightbackground=BORDER)
            side.pack(side="left", fill="y")
            side.pack_propagate(False)
            tk.Label(side, text="WORKFLOW", bg=BG_SIDE, fg="#64748B", font=("DejaVu Sans", 8, "bold"), anchor="w").pack(fill="x", padx=16, pady=(16, 6))
            self.nav_btns: dict[str, tk.Button] = {}
            for key, label in (
                ("install", "  One-Click Install"),
                ("firmware", "  Firmware & UEFI"),
                ("tools", "  Tools & Recovery"),
                ("log", "  Live Log"),
            ):
                b = self._btn(side, label, lambda k=key: self._show_view(k), kind="nav", anchor="w", padx=14, pady=9)
                b.pack(fill="x", padx=8, pady=2)
                self.nav_btns[key] = b

            note = tk.Frame(side, bg="#1F1912", highlightthickness=1, highlightbackground="#5C3D12", padx=10, pady=10)
            note.pack(side="bottom", fill="x", padx=10, pady=12)
            tk.Label(note, text="LINUX NOTE", bg="#1F1912", fg="#F59E0B", font=("DejaVu Sans", 8, "bold"), anchor="w").pack(fill="x")
            tk.Label(
                note,
                text="Drivers & Wi-Fi BDF are staged into C:\\pipa\\ and installed automatically on first Windows desktop logon via pnputil.",
                bg="#1F1912",
                fg="#FDE68A",
                font=("DejaVu Sans", 8),
                wraplength=165,
                justify="left",
            ).pack(fill="x", pady=(3, 0))

            self.content = tk.Frame(body, bg=BG_BASE)
            self.content.pack(side="left", fill="both", expand=True)

            self.views: dict[str, tk.Widget] = {
                "install": self._build_install_view(self.content),
                "firmware": self._build_firmware_view(self.content),
                "tools": self._build_tools_view(self.content),
                "log": self._build_log_view(self.content),
            }

        def _build_scrollable(self, parent: tk.Widget) -> tk.Frame:
            wrap = tk.Frame(parent, bg=BG_BASE)
            canvas = tk.Canvas(wrap, bg=BG_BASE, highlightthickness=0)
            vsb = tk.Scrollbar(wrap, orient="vertical", command=canvas.yview)
            inner = tk.Frame(canvas, bg=BG_BASE, padx=20, pady=16)
            inner.bind("<Configure>", lambda e: canvas.configure(scrollregion=canvas.bbox("all")))
            win_id = canvas.create_window((0, 0), window=inner, anchor="nw")
            canvas.bind("<Configure>", lambda e: canvas.itemconfigure(win_id, width=e.width))
            canvas.configure(yscrollcommand=vsb.set)
            canvas.pack(side="left", fill="both", expand=True)
            vsb.pack(side="right", fill="y")
            wrap._inner = inner  # type: ignore[attr-defined]
            return wrap

        def _path_row(
            self,
            card: tk.Frame,
            label: str,
            var: tk.StringVar,
            browse_cmd: Callable,
            extra_btn: Optional[tuple[str, Callable]] = None,
        ) -> None:
            row = tk.Frame(card, bg=BG_CARD)
            row.pack(fill="x", pady=3)
            tk.Label(row, text=label, bg=BG_CARD, fg="#9AA7BA", width=21, anchor="w", font=("DejaVu Sans", 9.5)).pack(side="left")
            self._entry(row, var).pack(side="left", fill="x", expand=True, padx=(0, 6), ipady=4)
            if extra_btn:
                self._btn(row, extra_btn[0], extra_btn[1], track_busy=True, padx=10, pady=4).pack(side="left", padx=(0, 6))
            self._btn(row, "Browse...", browse_cmd, padx=10, pady=4).pack(side="left")

        def _build_install_view(self, parent: tk.Widget) -> tk.Widget:
            wrap = self._build_scrollable(parent)
            f: tk.Frame = wrap._inner  # type: ignore[attr-defined]

            # Dependency / prerequisite banner
            deps = core.check_linux_dependencies()
            missing = [k for k, v in deps.items() if not v and k != "7z"]
            banner_bg = "#172033" if not missing else "#2A1F10"
            banner_bd = "#2B3E5E" if not missing else "#784911"
            banner_fg = "#93C5FD" if not missing else "#FCD34D"
            b = tk.Frame(f, bg=banner_bg, highlightthickness=1, highlightbackground=banner_bd, padx=12, pady=9)
            b.pack(fill="x", pady=(0, 12))
            if not missing:
                msg_title = "Only Prerequisite: Unlocked Bootloader — All Linux tools detected"
                msg_sub = "Connect your unlocked Xiaomi Pad 6 in fastboot, Android, or TWRP. Release assets (driverpack, TWRP, Mu-pipa.img, Kona BSP) download automatically."
            else:
                msg_title = f"Missing Linux tools: {', '.join(missing)}"
                msg_sub = "Install via apt/dnf/pacman (see launcher output). You can still download release assets and prepare files now."
            tk.Label(b, text=msg_title, bg=banner_bg, fg=banner_fg, font=("DejaVu Sans", 9.5, "bold"), anchor="w").pack(fill="x")
            tk.Label(b, text=msg_sub, bg=banner_bg, fg="#CBD5E1", font=("DejaVu Sans", 8.5), anchor="w", wraplength=820, justify="left").pack(fill="x", pady=(2, 0))

            # Card 1: Windows Image
            c1 = self._card(f, "1. Windows 11 ARM64 Image")
            self._path_row(c1, "ISO / WIM / ESD:", self.v_win, self._browse_win)
            row_ed = tk.Frame(c1, bg=BG_CARD)
            row_ed.pack(fill="x", pady=3)
            tk.Label(row_ed, text="Edition Index:", bg=BG_CARD, fg="#9AA7BA", width=21, anchor="w").pack(side="left")
            self.cmb_edition = ttk.Combobox(row_ed, textvariable=self.v_edition, state="readonly")
            self.cmb_edition.pack(side="left", fill="x", expand=True, padx=(0, 6))
            self._btn(row_ed, "Scan Editions", self._scan_wim, padx=10, pady=4).pack(side="left")

            # Card 2: Drivers, Firmware, UEFI & TWRP
            c2 = self._card(f, "2. Drivers, Firmware, UEFI & TWRP Recovery")
            self._path_row(c2, "woa-pipa DriverPack:", self.v_dp, lambda: self._pick_dir(self.v_dp), ("Fetch Release", self._fetch_dp))
            self._path_row(c2, "Kona BSP Drivers:", self.v_kona, lambda: self._pick_dir(self.v_kona), ("Download", self._fetch_kona))
            self._path_row(c2, "Extra Drivers:", self.v_extra, lambda: self._pick_dir(self.v_extra))
            self._path_row(c2, "Firmware Folder:", self.v_fw, lambda: self._pick_dir(self.v_fw))
            self._path_row(c2, "UEFI Image (.img):", self.v_uefi, lambda: self._pick_img(self.v_uefi), ("Download", self._fetch_uefi))
            self._path_row(c2, "TWRP Recovery (opt):", self.v_rec, lambda: self._pick_img(self.v_rec), ("Download", self._fetch_rec))

            # Card 3: Account
            c3 = self._card(f, "3. Windows Account & OOBE Bypass (Unattend)")
            r_acc = tk.Frame(c3, bg=BG_CARD)
            r_acc.pack(fill="x", pady=3)
            tk.Label(r_acc, text="Username:", bg=BG_CARD, fg="#9AA7BA", width=13, anchor="w").pack(side="left")
            self._entry(r_acc, self.v_user).pack(side="left", fill="x", expand=True, padx=(0, 14), ipady=4)
            tk.Label(r_acc, text="Password:", bg=BG_CARD, fg="#9AA7BA", width=13, anchor="w").pack(side="left")
            self._entry(r_acc, self.v_pwd, show="*").pack(side="left", fill="x", expand=True, ipady=4)

            r_pc = tk.Frame(c3, bg=BG_CARD)
            r_pc.pack(fill="x", pady=3)
            tk.Label(r_pc, text="PC Name:", bg=BG_CARD, fg="#9AA7BA", width=13, anchor="w").pack(side="left")
            self._entry(r_pc, self.v_pc).pack(side="left", fill="x", expand=True, padx=(0, 14), ipady=4)
            tk.Label(r_pc, text="Time Zone:", bg=BG_CARD, fg="#9AA7BA", width=13, anchor="w").pack(side="left")
            self._entry(r_pc, self.v_tz).pack(side="left", fill="x", expand=True, ipady=4)

            r_chk1 = tk.Frame(c3, bg=BG_CARD)
            r_chk1.pack(fill="x", pady=(6, 0))
            ttk.Checkbutton(r_chk1, text="Auto-logon to desktop", variable=self.v_autologon).pack(side="left", padx=(0, 14))
            ttk.Checkbutton(r_chk1, text="Auto-install drivers & firstboot.ps1 on first logon", variable=self.v_autofb).pack(side="left", padx=(0, 14))
            ttk.Checkbutton(r_chk1, text="Enable kernel debug flag (BCD)", variable=self.v_kdnet).pack(side="left")

            # Card 4: Pipeline & Partitioning
            c4 = self._card(f, "4. Install Pipeline, Storage Layout & Boot Mode")
            self._path_row(c4, "Workspace / Backups:", self.v_work, lambda: self._pick_dir(self.v_work))
            r_opt = tk.Frame(c4, bg=BG_CARD)
            r_opt.pack(fill="x", pady=(5, 3))
            ttk.Checkbutton(r_opt, text="MD5-verified backup (<=512 MiB)", variable=self.v_backup).pack(side="left", padx=(0, 12))
            ttk.Checkbutton(r_opt, text="Auto-extract firmware", variable=self.v_extfw).pack(side="left", padx=(0, 12))
            ttk.Checkbutton(r_opt, text="Download GPU fw (linux-firmware)", variable=self.v_gpufw).pack(side="left", padx=(0, 12))
            ttk.Checkbutton(r_opt, text="Full Kona peripherals", variable=self.v_fullkona).pack(side="left")

            r_pm = tk.Frame(c4, bg=BG_CARD)
            r_pm.pack(fill="x", pady=4)
            tk.Label(r_pm, text="Storage Layout:", bg=BG_CARD, fg="#9AA7BA", width=15, anchor="w").pack(side="left")
            for val, txt in (
                ("Auto", "Auto"),
                ("WindowsOnly", "Windows only (replace userdata)"),
                ("DualBoot", "Dual boot (shrink userdata)"),
                ("Skip", "Skip"),
            ):
                ttk.Radiobutton(r_pm, text=txt, value=val, variable=self.v_partmode).pack(side="left", padx=(0, 10))
            tk.Label(r_pm, text="Win GiB:", bg=BG_CARD, fg="#9AA7BA").pack(side="left", padx=(4, 4))
            e_gib = self._entry(r_pm, self.v_dualgib)
            e_gib.configure(width=5)
            e_gib.pack(side="left", ipady=2)

            r_bm = tk.Frame(c4, bg=BG_CARD)
            r_bm.pack(fill="x", pady=(4, 0))
            tk.Label(r_bm, text="After Install:", bg=BG_CARD, fg="#9AA7BA", width=15, anchor="w").pack(side="left")
            ttk.Radiobutton(r_bm, text="Safe fastboot boot (recommended)", value="safe", variable=self.v_bootmode).pack(side="left", padx=(0, 12))
            ttk.Radiobutton(r_bm, text="Flash UEFI to boot_a (FLASH)", value="flash", variable=self.v_bootmode).pack(side="left", padx=(0, 12))
            ttk.Radiobutton(r_bm, text="Do not boot yet", value="none", variable=self.v_bootmode).pack(side="left")

            # Action Row
            act = tk.Frame(f, bg=BG_BASE)
            act.pack(fill="x", pady=(4, 8))
            tk.Label(
                act,
                text="Only prerequisite: unlocked bootloader. Select your Windows 11 ARM64 image + password and click Install.",
                bg=BG_BASE,
                fg=TEXT_MUTED,
                font=("DejaVu Sans", 9),
                anchor="w",
            ).pack(side="left", fill="x", expand=True)
            self.btn_cancel = self._btn(act, "Stop", self._request_cancel, kind="danger", padx=14, pady=9)
            self.btn_cancel.configure(state="disabled")
            self.btn_cancel.pack(side="right", padx=(8, 0))
            self.btn_start = self._btn(act, "One-Click Install Windows 11", self._start_full_install, kind="primary", track_busy=True, padx=18, pady=9)
            self.btn_start.pack(side="right")

            return wrap

        def _build_firmware_view(self, parent: tk.Widget) -> tk.Widget:
            wrap = self._build_scrollable(parent)
            f: tk.Frame = wrap._inner  # type: ignore[attr-defined]
            c = self._card(f, "Tablet Firmware Manager")
            tk.Label(
                c,
                text="Proprietary firmware is extracted from your own Xiaomi Pad 6 partitions. Only a650_gmu.bin and a650_sqe.fw download from linux-firmware.",
                bg=BG_CARD,
                fg=TEXT_MUTED,
                anchor="w",
                wraplength=820,
            ).pack(fill="x", pady=(0, 10))
            btns = tk.Frame(c, bg=BG_CARD)
            btns.pack(fill="x", pady=(0, 10))
            self._btn(btns, "Backup Partitions (MD5)", self._tool_backup, track_busy=True).pack(side="left", padx=(0, 6))
            self._btn(btns, "Pull /vendor/firmware (adb)", self._tool_pull_vendor, track_busy=True).pack(side="left", padx=(0, 6))
            self._btn(btns, "Extract modem_a/bluetooth_a", self._tool_extract_fw, track_busy=True).pack(side="left", padx=(0, 6))
            self._btn(btns, "Download GPU FW", self._tool_dl_gpu, track_busy=True).pack(side="left", padx=(0, 6))
            self._btn(btns, "Verify Checklist", self.refresh_fw_list, kind="primary", pady=6).pack(side="left")

            cols = ("status", "name", "file", "req")
            self.fw_tree = ttk.Treeview(c, columns=cols, show="headings", height=13)
            for col, heading, width in (
                ("status", "Status", 95),
                ("name", "Component", 270),
                ("file", "File", 200),
                ("req", "Required For", 190),
            ):
                self.fw_tree.heading(col, text=heading)
                self.fw_tree.column(col, width=width, anchor="w")
            self.fw_tree.pack(fill="x")

            c2 = self._card(f, "Prebuilt Verified Release Assets (this release)")
            b2 = tk.Frame(c2, bg=BG_CARD)
            b2.pack(fill="x")
            self._btn(b2, "Download Mu-pipa.img", self._fetch_uefi, track_busy=True).pack(side="left", padx=(0, 8))
            self._btn(b2, "Download boot_partitions.img (TWRP)", self._fetch_rec, track_busy=True).pack(side="left", padx=(0, 8))
            self._btn(b2, "Download pipa-driverpack", self._fetch_dp, track_busy=True).pack(side="left")
            return wrap

        def _build_tools_view(self, parent: tk.Widget) -> tk.Widget:
            wrap = self._build_scrollable(parent)
            f: tk.Frame = wrap._inner  # type: ignore[attr-defined]
            c1 = self._card(f, "Offline Windows Maintenance (TWRP / UEFI Mass Storage)")
            r1 = tk.Frame(c1, bg=BG_CARD)
            r1.pack(fill="x", pady=3)
            self._btn(r1, "Download & Boot TWRP", self._tool_boot_twrp, track_busy=True).pack(side="left", padx=(0, 6))
            self._btn(r1, "Auto-Partition Storage (GPT)", self._tool_partition, track_busy=True).pack(side="left", padx=(0, 6))
            self._btn(r1, "Start TWRP Mass Storage (sda)", self._tool_msc, track_busy=True).pack(side="left", padx=(0, 6))
            self._btn(r1, "Collect Tablet Logs", self._tool_logs, track_busy=True).pack(side="left")

            r2 = tk.Frame(c1, bg=BG_CARD)
            r2.pack(fill="x", pady=(6, 0))
            self._btn(r2, "Stage driverpack + Firmware (with snapshot)", self._tool_update_dp, track_busy=True).pack(side="left", padx=(0, 6))
            self._btn(r2, "Undo Registry Snapshot", self._tool_undo_reg, track_busy=True).pack(side="left", padx=(0, 6))
            self._btn(r2, "Swap Wi-Fi BDF", self._tool_wifi_bdf, track_busy=True).pack(side="left", padx=(0, 6))
            self._btn(r2, "BCD Debug ON", lambda: self._tool_bcd_debug(True), track_busy=True).pack(side="left", padx=(0, 6))
            self._btn(r2, "BCD Debug OFF", lambda: self._tool_bcd_debug(False), track_busy=True).pack(side="left")

            c2 = self._card(f, "Fastboot & UEFI Recovery")
            tk.Label(c2, text="Power + Volume Down always reaches fastboot (fastboot itself is never modified by this tool).", bg=BG_CARD, fg=TEXT_MUTED, anchor="w").pack(fill="x", pady=(0, 8))
            r3 = tk.Frame(c2, bg=BG_CARD)
            r3.pack(fill="x")
            self._btn(r3, "Safe Boot UEFI (fastboot boot)", self._tool_safe_boot, kind="primary", track_busy=True, pady=7).pack(side="left", padx=(0, 8))
            self._btn(r3, "Flash UEFI to boot_a...", self._tool_flash_a, kind="danger", track_busy=True, pady=7).pack(side="left", padx=(0, 8))
            self._btn(r3, "Emergency Restore boot_a.img...", self._tool_restore_a, kind="danger", track_busy=True, pady=7).pack(side="left")
            return wrap

        def _build_log_view(self, parent: tk.Widget) -> tk.Widget:
            wrap = tk.Frame(parent, bg=BG_BASE, padx=18, pady=14)
            top = tk.Frame(wrap, bg=BG_BASE)
            top.pack(fill="x", pady=(0, 8))
            tk.Label(top, text="Live Installer Output", bg=BG_BASE, fg="#F1F5F9", font=("DejaVu Sans", 11.5, "bold")).pack(side="left")
            self._btn(top, "Clear", self._clear_log).pack(side="right")
            self._btn(top, "Open Logs Folder", self._open_logs).pack(side="right", padx=(0, 6))
            self._btn(top, "Copy Log", self._copy_log).pack(side="right", padx=(0, 6))
            self.txt_log = scrolledtext.ScrolledText(
                wrap,
                bg="#0A0E14",
                fg="#CBD5E1",
                insertbackground="#CBD5E1",
                font=("DejaVu Sans Mono", 9),
                relief="flat",
                highlightthickness=1,
                highlightbackground=BORDER,
                wrap="word",
            )
            self.txt_log.pack(fill="both", expand=True)
            self.txt_log.configure(state="disabled")
            return wrap

        # --- Navigation & UI helpers ---

        def _show_view(self, target: str) -> None:
            for k, w in self.views.items():
                if k == target:
                    w.pack(fill="both", expand=True)
                    self.nav_btns[k].configure(bg="#1E293B", fg="#F8FAFC")
                else:
                    w.pack_forget()
                    self.nav_btns[k].configure(bg=BG_SIDE, fg="#9AA7BA")
            if target == "firmware":
                self.refresh_fw_list()

        def _append_log(self, line: str) -> None:
            self.txt_log.configure(state="normal")
            self.txt_log.insert("end", line + "\n")
            self.txt_log.see("end")
            self.txt_log.configure(state="disabled")

        def _clear_log(self) -> None:
            self.txt_log.configure(state="normal")
            self.txt_log.delete("1.0", "end")
            self.txt_log.configure(state="disabled")

        def _copy_log(self) -> None:
            self.root.clipboard_clear()
            self.root.clipboard_append(self.txt_log.get("1.0", "end"))

        def _open_logs(self) -> None:
            d = Path(self.v_work.get().strip() or self.default_work) / "logs"
            d.mkdir(parents=True, exist_ok=True)
            if shutil.which("xdg-open"):
                subprocess.Popen(["xdg-open", str(d)])

        def _pick_dir(self, var: tk.StringVar) -> None:
            p = filedialog.askdirectory(initialdir=var.get() or str(Path.home()))
            if p:
                var.set(p)
                if var is self.v_fw:
                    self.refresh_fw_list()

        def _pick_img(self, var: tk.StringVar) -> None:
            p = filedialog.askopenfilename(filetypes=[("Boot Images", "*.img"), ("All files", "*.*")])
            if p:
                var.set(p)

        def _browse_win(self) -> None:
            p = filedialog.askopenfilename(filetypes=[("Windows Images", "*.iso *.wim *.esd"), ("All files", "*.*")])
            if p:
                self.v_win.set(p)
                self._scan_wim()

        def _scan_wim(self) -> None:
            src = self.v_win.get().strip()
            if not src or not Path(src).is_file():
                messagebox.showwarning("Missing Image", "Select a valid Windows 11 ARM64 .iso, .wim, or .esd file first.")
                return
            try:
                with tempfile.TemporaryDirectory(prefix="pipa_scan_") as td:
                    ctx = core.TaskContext(log_fn=lambda m, l="INFO": self.log_queue.put((m, l)))
                    sinfo = core.resolve_windows_image_source(src, Path(td), ctx)
                    try:
                        eds = core.scan_wim_editions(sinfo["wim_path"])
                    finally:
                        if sinfo["mounted_dir"]:
                            core.run_cmd(["umount", sinfo["mounted_dir"]], timeout=15)
                vals = [f"{e['index']} - {e['name']} ({e['arch']})" for e in eds]
                self.cmb_edition["values"] = vals
                sel = 0
                for i, e in enumerate(eds):
                    if e["name"].endswith("Windows 11 Pro"):
                        sel = i
                if vals:
                    self.cmb_edition.current(sel)
                self.v_status.set(f"Found {len(eds)} edition(s).")
            except Exception as e:
                messagebox.showerror("Scan Failed", str(e))

        def _confirm_typed(self, title: str, body: str, required: str) -> bool:
            dlg = tk.Toplevel(self.root)
            dlg.title(title)
            dlg.configure(bg=BG_SIDE)
            dlg.transient(self.root)
            dlg.grab_set()
            dlg.resizable(False, False)
            res = {"ok": False}

            tk.Label(dlg, text=title, bg=BG_SIDE, fg="#F59E0B", font=("DejaVu Sans", 12, "bold"), anchor="w").pack(fill="x", padx=18, pady=(16, 8))
            tk.Label(dlg, text=body, bg=BG_SIDE, fg="#CBD5E1", justify="left", wraplength=450, anchor="w").pack(fill="x", padx=18, pady=(0, 10))
            tk.Label(dlg, text=f"Type {required} below to confirm:", bg=BG_SIDE, fg="#94A3B8", anchor="w").pack(fill="x", padx=18)
            var = tk.StringVar()
            ent = self._entry(dlg, var)
            ent.pack(fill="x", padx=18, pady=(4, 12), ipady=4)
            ent.focus_set()

            btns = tk.Frame(dlg, bg=BG_SIDE)
            btns.pack(fill="x", padx=18, pady=(0, 16))

            def on_ok() -> None:
                if var.get() == required:
                    res["ok"] = True
                    dlg.destroy()
                else:
                    messagebox.showwarning("Confirmation Required", f"Please type exactly: {required}", parent=dlg)

            self._btn(btns, "Confirm", on_ok, kind="danger").pack(side="right")
            self._btn(btns, "Cancel", dlg.destroy).pack(side="right", padx=(0, 8))
            dlg.bind("<Return>", lambda e: on_ok())
            self.root.wait_window(dlg)
            return res["ok"]

        def _set_busy(self, busy: bool) -> None:
            for b in self.busy_buttons:
                b.configure(state="disabled" if busy else "normal")
            self.btn_cancel.configure(state="normal" if busy else "disabled")

        def _run_task(self, name: str, fn: Callable[[core.TaskContext], Any]) -> None:
            if self.prog_state["running"]:
                messagebox.showinfo("Busy", "Another task is currently running.")
                return
            work = Path(self.v_work.get().strip() or self.default_work)
            log_file = work / "logs" / f"pipa_linux_{datetime.datetime.now().strftime('%Y%m%d_%H%M%S')}.log"
            self.cancel_event.clear()
            self.prog_state.update({"pct": 0.0, "status": f"Starting: {name}...", "running": True, "start": time.time(), "error": None, "done": False})
            self._set_busy(True)
            self._show_view("log")
            self._append_log(f"===== {name} =====")

            ctx = core.TaskContext(
                log_fn=lambda line, lvl: self.log_queue.put((line, lvl)),
                prog_fn=lambda pct, status="": self.prog_state.update({k: v for k, v in (("pct", pct if pct >= 0 else None), ("status", status or None)) if v is not None}),
                log_file=log_file,
                cancel_event=self.cancel_event,
            )

            def worker() -> None:
                try:
                    fn(ctx)
                except Exception as exc:
                    self.prog_state["error"] = str(exc)
                    ctx.log(str(exc), "ERROR")
                finally:
                    self.prog_state["done"] = True

            threading.Thread(target=worker, daemon=True).start()

        def _request_cancel(self) -> None:
            self.cancel_event.set()
            self._append_log("[WARN] Stop requested by user (waiting for current operation to yield)...")

        def _pump_events(self) -> None:
            while True:
                try:
                    line, _ = self.log_queue.get_nowait()
                    self._append_log(line)
                except queue.Empty:
                    break
            if self.prog_state["running"]:
                self.prog["value"] = max(0, min(100, self.prog_state["pct"]))
                self.v_status.set(self.prog_state["status"])
                el = int(time.time() - self.prog_state["start"])
                self.v_elapsed.set(f"{el // 60:02d}:{el % 60:02d}")
                if self.prog_state["done"]:
                    self.prog_state["running"] = False
                    self._set_busy(False)
                    if self.prog_state["error"]:
                        self.v_status.set(f"Failed: {self.prog_state['error']}")
                        messagebox.showerror("Task Failed", self.prog_state["error"])
                    else:
                        self.prog["value"] = 100
                        self.v_status.set("Completed successfully.")
                    self.refresh_status()
                    self.refresh_fw_list()
            self.root.after(150, self._pump_events)

        def refresh_status(self) -> None:
            adb = core.get_adb_info()
            if adb:
                self.lbl_adb.configure(text=f"ADB: {adb.mode} ({adb.product})", bg=OK_BG, fg=OK_FG)
            else:
                self.lbl_adb.configure(text="ADB: Waiting", bg="#1E293B", fg="#94A3B8")

            fb = core.get_fastboot_info()
            if fb:
                tag = "pipa" if fb.is_pipa else fb.product
                self.lbl_fb.configure(text=f"Fastboot: {tag} (slot {fb.current_slot})", bg=OK_BG, fg=OK_FG)
            else:
                self.lbl_fb.configure(text="Fastboot: -", bg="#1E293B", fg="#94A3B8")

            disks = core.find_pipa_ufs_disks()
            if disks:
                d = disks[0]
                ok = d.is_gpt and d.esp_part and d.win_part
                self.lbl_disk.configure(
                    text=f"UFS: {d.path} ({d.size_gib} GiB {'GPT' if d.is_gpt else 'NON-GPT'})",
                    bg=OK_BG if ok else WARN_BG,
                    fg=OK_FG if ok else WARN_FG,
                )
            else:
                self.lbl_disk.configure(text="UFS: -", bg="#1E293B", fg="#94A3B8")

        def refresh_fw_list(self) -> None:
            for item in self.fw_tree.get_children():
                self.fw_tree.delete(item)
            fw = Path(self.v_fw.get().strip() or (self.default_work / "firmware"))
            for row in core.firmware_checklist(fw):
                self.fw_tree.insert("", "end", values=("OK" if row["present"] else "Missing", row["name"], row["file"], row["required_for"]))

        # --- Action handlers ---

        def _fetch_dp(self) -> None:
            dest = core.REPO_ROOT / "driverpack"
            self.v_dp.set(str(dest))
            self._run_task("Fetch pipa-driverpack release", lambda ctx: core.fetch_driverpack_release(dest, ctx))

        def _fetch_kona(self) -> None:
            parent = Path(self.v_work.get().strip() or self.default_work)
            self.v_kona.set(str(parent / "windows_silicon_qcom_kona" / "Drivers"))
            self._run_task("Download WOA-Project Kona BSP", lambda ctx: core.fetch_kona_bsp(parent, ctx))

        def _fetch_uefi(self) -> None:
            out = Path(self.v_work.get().strip() or self.default_work) / "uefi"
            self.v_uefi.set(str(out / "Mu-pipa.img"))
            self._run_task("Download Mu-pipa.img UEFI", lambda ctx: core.fetch_release_image("uefi", out, ctx))

        def _fetch_rec(self) -> None:
            out = Path(self.v_work.get().strip() or self.default_work) / "recovery"
            self.v_rec.set(str(out / "twrp-pipa.img"))
            self._run_task("Download boot_partitions.img (TWRP)", lambda ctx: core.fetch_release_image("recovery", out, ctx))

        def _start_full_install(self) -> None:
            win_src = self.v_win.get().strip()
            pwd = self.v_pwd.get()
            if not win_src or not Path(win_src).is_file():
                messagebox.showwarning("Missing Windows Image", "Select a valid Windows 11 ARM64 .iso, .wim, or .esd image first.")
                return
            if not pwd:
                messagebox.showwarning("Password Required", "Enter a local Windows account password.")
                return
            if os.geteuid() != 0:
                messagebox.showwarning("Root Required", "Run ./launch-pipa-installer.sh (with sudo) to format, mount, and deploy to UFS storage.")
                return
            sel_txt = self.v_edition.get()
            wim_idx = int(sel_txt.split()[0]) if sel_txt and sel_txt.split()[0].isdigit() else 1
            part_mode = self.v_partmode.get()
            try:
                dual_gib = max(32, int(self.v_dualgib.get().strip() or "120"))
            except ValueError:
                dual_gib = 120

            body = (
                f"PARTITIONING: {part_mode}"
                + (f" (Windows={dual_gib} GiB)" if part_mode == "DualBoot" else "")
                + "\n\nThen FORMAT esp (FAT32) & win (NTFS) on the connected Xiaomi Pad 6 (4096-byte USB GPT disk).\n\n"
                "Backups (MD5-verified + GPT table) run automatically first. Android userdata / existing Windows data will be erased."
            )
            if not self._confirm_typed("Confirm Partition & Format", body, "YES"):
                return

            bm = self.v_bootmode.get()
            if bm == "flash":
                u = self.v_uefi.get().strip() or "latest verified Mu-pipa.img (auto-downloaded)"
                if not self._confirm_typed("Confirm boot_a Flash", f"After install finishes, FLASH {u} to boot_a (slot a only)?", "FLASH"):
                    return

            cfg = {
                "work_dir": self.v_work.get().strip() or str(self.default_work),
                "win_source_path": win_src,
                "wim_index": wim_idx,
                "driverpack_dir": self.v_dp.get().strip(),
                "kona_bsp_dir": self.v_kona.get().strip(),
                "extra_drivers_dir": self.v_extra.get().strip(),
                "firmware_dir": self.v_fw.get().strip(),
                "uefi_image_path": self.v_uefi.get().strip(),
                "recovery_image_path": self.v_rec.get().strip(),
                "partition_mode": part_mode,
                "dual_boot_win_gib": dual_gib,
                "username": self.v_user.get().strip() or "pipa",
                "password": pwd,
                "computer_name": self.v_pc.get().strip() or "PIPA",
                "time_zone": self.v_tz.get().strip() or "India Standard Time",
                "auto_logon": self.v_autologon.get(),
                "auto_firstboot": self.v_autofb.get(),
                "enable_kdnet": self.v_kdnet.get(),
                "do_backup": self.v_backup.get(),
                "do_extract_fw": self.v_extfw.get(),
                "download_gpu_fw": self.v_gpufw.get(),
                "use_full_kona": self.v_fullkona.get(),
                "safe_fastboot_boot": (bm == "safe"),
                "flash_boot_a": (bm == "flash"),
            }
            self._run_task("One-Click Windows 11 ARM64 Install (Linux)", lambda ctx: core.run_full_install(cfg, ctx))

        def _tool_backup(self) -> None:
            bk = Path(self.v_work.get().strip() or self.default_work) / "backup"
            self._run_task("Read-Only Partition Backup (MD5)", lambda ctx: core.backup_partitions_md5(bk, ctx))

        def _tool_pull_vendor(self) -> None:
            fw = Path(self.v_fw.get().strip() or (self.default_work / "firmware"))
            self._run_task("Pull /vendor/firmware & persist sensors", lambda ctx: core.pull_vendor_firmware_adb(fw, ctx))

        def _tool_extract_fw(self) -> None:
            w = Path(self.v_work.get().strip() or self.default_work)
            fw = Path(self.v_fw.get().strip() or (w / "firmware"))
            self._run_task("Extract firmware from modem_a/bluetooth_a", lambda ctx: core.extract_firmware_from_backups(w / "backup", fw, ctx))

        def _tool_dl_gpu(self) -> None:
            fw = Path(self.v_fw.get().strip() or (self.default_work / "firmware"))
            self._run_task("Download redistributable GPU firmware", lambda ctx: core.fetch_redistributable_gpu_fw(fw, ctx))

        def _tool_boot_twrp(self) -> None:
            rec_dir = Path(self.v_work.get().strip() or self.default_work) / "recovery"
            cust = self.v_rec.get().strip()
            self._run_task("Download & Boot TWRP Recovery", lambda ctx: core.enter_twrp_recovery(rec_dir, ctx, custom_recovery_path=cust))

        def _tool_partition(self) -> None:
            mode = self.v_partmode.get()
            if mode == "Skip":
                mode = "Auto"
            try:
                gib = max(32, int(self.v_dualgib.get().strip() or "120"))
            except ValueError:
                gib = 120
            if not self._confirm_typed("Confirm Auto-Partition", f"Run auto-partition ({mode}) on /dev/block/sda?\nGPT backup is saved first.", "YES"):
                return
            w = Path(self.v_work.get().strip() or self.default_work)
            cust = self.v_rec.get().strip()
            def job(ctx: core.TaskContext) -> None:
                core.enter_twrp_recovery(w / "recovery", ctx, custom_recovery_path=cust)
                core.auto_partition_sda(w / "backup", mode, gib, ctx)
            self._run_task(f"Auto-Partition Storage ({mode})", job)

        def _tool_msc(self) -> None:
            self._run_task("Start TWRP Mass Storage (whole sda)", lambda ctx: core.start_twrp_mass_storage(ctx))

        def _mount_win_and_run(self, name: str, fn: Callable[[Path, core.TaskContext], Any]) -> None:
            def job(ctx: core.TaskContext) -> None:
                if os.geteuid() != 0:
                    raise PermissionError("Root required (launch via ./launch-pipa-installer.sh).")
                disks = core.find_pipa_ufs_disks()
                if not disks or not disks[0].win_part:
                    raise RuntimeError("Tablet GPT disk / Windows partition not found (enable Mass Storage first).")
                fs = "ntfs3" if Path("/sys/module/ntfs3").exists() else "ntfs-3g"
                with tempfile.TemporaryDirectory(prefix="pipa_op_") as td:
                    with core.MountGuard(disks[0].win_part.path, Path(td) / "win", fstype=fs) as wmnt:
                        fn(wmnt, ctx)
            self._run_task(name, job)

        def _tool_logs(self) -> None:
            out = Path(self.v_work.get().strip() or self.default_work) / "logs"
            self._mount_win_and_run("Collect Tablet Logs", lambda wmnt, ctx: core.collect_tablet_logs(wmnt, out, ctx))

        def _tool_update_dp(self) -> None:
            w = Path(self.v_work.get().strip() or self.default_work)
            dp = Path(self.v_dp.get().strip()) if self.v_dp.get().strip() else None
            kona = Path(self.v_kona.get().strip()) if self.v_kona.get().strip() else None
            extra = Path(self.v_extra.get().strip()) if self.v_extra.get().strip() else None
            fw = Path(self.v_fw.get().strip() or (w / "firmware"))
            def op(wmnt: Path, ctx: core.TaskContext) -> None:
                hk, he, hd = core.stage_driverpack_and_kona(wmnt, dp, kona, extra, self.v_fullkona.get(), w, ctx)
                hs = core.install_pipagpu_and_qcsmmu_offline(wmnt, kona, w, ctx)
                core.deploy_firmware_offline(wmnt, fw, ctx)
                core.write_linux_postinstall_script(wmnt, hk, he, hd, self.v_autofb.get(), has_qcsmmu=hs)
            self._mount_win_and_run("Stage driverpack + Firmware (with snapshot)", op)

        def _tool_undo_reg(self) -> None:
            ptr = Path(self.v_work.get().strip() or self.default_work) / "LAST_CONFIG_SNAPSHOT.txt"
            if not ptr.is_file():
                messagebox.showwarning("No Snapshot", f"No snapshot pointer found at {ptr}")
                return
            snap = Path(ptr.read_text(encoding="utf-8").strip())
            self._mount_win_and_run("Undo Registry Snapshot", lambda wmnt, ctx: core.restore_registry_snapshot(wmnt, snap, ctx))

        def _tool_wifi_bdf(self) -> None:
            bdf = Path(self.v_fw.get().strip() or (self.default_work / "firmware")) / "bd_pipa255.elf"
            self._mount_win_and_run("Swap Wi-Fi BDF (bd_pipa255.elf)", lambda wmnt, ctx: core.swap_wifi_bdf_offline(wmnt, bdf, ctx))

        def _tool_bcd_debug(self, enable: bool) -> None:
            def job(ctx: core.TaskContext) -> None:
                if os.geteuid() != 0:
                    raise PermissionError("Root required.")
                disks = core.find_pipa_ufs_disks()
                if not disks or not disks[0].esp_part:
                    raise RuntimeError("Tablet GPT disk / ESP partition not found.")
                with tempfile.TemporaryDirectory(prefix="pipa_bcd_") as td:
                    with core.MountGuard(disks[0].esp_part.path, Path(td) / "esp", fstype="vfat") as emnt:
                        bcd = core._find_ci(emnt, "EFI/Microsoft/Boot/BCD")
                        if not bcd:
                            raise FileNotFoundError("BCD store not found on ESP.")
                        pipa_bcd.set_bcd_debug_flag(bcd, enable)
                        ctx.log(f"Set BCD kernel debug flag -> {'ON' if enable else 'OFF'}", "OK")
            self._run_task(f"BCD Kernel Debug {'ON' if enable else 'OFF'}", job)

        def _tool_safe_boot(self) -> None:
            u = self.v_uefi.get().strip()
            out = Path(self.v_work.get().strip() or self.default_work) / "uefi"
            def job(ctx: core.TaskContext) -> None:
                img = core.fetch_release_image("uefi", out, ctx, custom_path=u)
                core.fastboot_boot_uefi(img, ctx)
            self._run_task("Safe Temporary Boot (fastboot boot)", job)

        def _tool_flash_a(self) -> None:
            u = self.v_uefi.get().strip()
            out = Path(self.v_work.get().strip() or self.default_work) / "uefi"
            desc = u if (u and Path(u).is_file()) else "latest verified Mu-pipa.img (auto-downloaded)"
            if not self._confirm_typed("Confirm boot_a Flash", f"Flash {desc} into boot_a (slot a only)?\nboot_b, vbmeta, and fastboot stay untouched.", "FLASH"):
                return
            def job(ctx: core.TaskContext) -> None:
                img = core.fetch_release_image("uefi", out, ctx, custom_path=u)
                core.fastboot_flash_boot_a(img, ctx)
            self._run_task("Flash UEFI to boot_a", job)

        def _tool_restore_a(self) -> None:
            bk = Path(self.v_work.get().strip() or self.default_work) / "backup" / "boot_a.img"
            if not bk.is_file():
                p = filedialog.askopenfilename(title="Select original boot_a.img backup", filetypes=[("Boot Image", "*.img")])
                if not p:
                    return
                bk = Path(p)
            if not self._confirm_typed("Restore Original boot_a", f"Restore original backup:\n{bk}\nback into boot_a (slot a only)?", "FLASH"):
                return
            self._run_task("Emergency Restore boot_a.img", lambda ctx: core.fastboot_flash_boot_a(bk, ctx, is_restore=True))

    root = tk.Tk()
    PipaLinuxApp(root)
    root.mainloop()
    return 0


if __name__ == "__main__":
    if "--self-check" in sys.argv:
        raise SystemExit(run_self_check())
    raise SystemExit(launch_gui())
