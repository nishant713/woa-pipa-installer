#!/usr/bin/env bash
# Linux launcher for Xiaomi Pad 6 (pipa) Windows 11 ARM64 One-Click Installer.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
APP_PY="$SCRIPT_DIR/pipa_installer_gui.py"

MISSING=()
check_bin() {
    command -v "$1" >/dev/null 2>&1 || MISSING+=("$2")
}

check_bin python3 "python3"
if ! python3 -c "import tkinter" >/dev/null 2>&1; then
    MISSING+=("tkinter")
fi
check_bin adb "android-tools-adb"
check_bin fastboot "android-tools-fastboot"
check_bin wimlib-imagex "wimtools"
check_bin mkfs.vfat "dosfstools"
check_bin mkfs.ntfs "ntfs-3g"
check_bin hivexregedit "libhivex-bin"
check_bin sgdisk "gdisk"
check_bin parted "parted"

# Deduplicate
if [ ${#MISSING[@]} -gt 0 ]; then
    echo "================================================================"
    echo "Missing recommended Linux packages for pipa Windows 11 Installer:"
    printf '  - %s\n' "${MISSING[@]}"
    echo "================================================================"
    if command -v apt-get >/dev/null 2>&1; then
        echo "Debian / Ubuntu install command:"
        echo "  sudo apt-get update && sudo apt-get install -y python3-tk android-sdk-platform-tools wimtools dosfstools ntfs-3g libhivex-bin gdisk parted p7zip-full"
    elif command -v dnf >/dev/null 2>&1; then
        echo "Fedora install command:"
        echo "  sudo dnf install -y python3-tkinter android-tools wimlib-utils dosfstools ntfs-3g hivex gdisk parted p7zip"
    elif command -v pacman >/dev/null 2>&1; then
        echo "Arch Linux install command:"
        echo "  sudo pacman -S --needed tk android-tools wimlib dosfstools ntfs-3g hivex gptfdisk parted p7zip"
    fi
    echo
    echo "You can still launch the UI now to browse files, download release assets, or inspect logs."
fi

NO_ROOT=0
PASS_ARGS=()
for a in "$@"; do
    if [ "$a" = "--no-root" ]; then
        NO_ROOT=1
    elif [ "$a" = "--self-check" ]; then
        exec python3 "$APP_PY" --self-check
    else
        PASS_ARGS+=("$a")
    fi
done

if [ "$NO_ROOT" -eq 0 ] && [ "$(id -u)" -ne 0 ]; then
    if [ -n "${DISPLAY:-}" ] || [ -n "${WAYLAND_DISPLAY:-}" ]; then
        if command -v sudo >/dev/null 2>&1; then
            echo "[INFO] Elevating with sudo -E so formatting, mounting, and USB access work..."
            exec sudo -E env \
                "DISPLAY=${DISPLAY:-}" \
                "WAYLAND_DISPLAY=${WAYLAND_DISPLAY:-}" \
                "XAUTHORITY=${XAUTHORITY:-}" \
                "XDG_RUNTIME_DIR=${XDG_RUNTIME_DIR:-}" \
                "HOME=${HOME:-}" \
                "PATH=$PATH" \
                python3 "$APP_PY" "${PASS_ARGS[@]}"
        elif command -v pkexec >/dev/null 2>&1; then
            exec pkexec env \
                "DISPLAY=${DISPLAY:-}" \
                "WAYLAND_DISPLAY=${WAYLAND_DISPLAY:-}" \
                "XAUTHORITY=${XAUTHORITY:-}" \
                python3 "$APP_PY" "${PASS_ARGS[@]}"
        fi
    fi
    echo "[WARN] Running without root privileges (disk formatting/mounting steps will require root)."
fi

exec python3 "$APP_PY" "${PASS_ARGS[@]}"
