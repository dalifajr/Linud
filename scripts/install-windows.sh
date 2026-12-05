#!/usr/bin/env bash
# Jalankan skrip ini di VPS DEBIAN BIASA (setelah keluar dari Rescue Mode dengan Direct Disk).
# Fungsi: mengunduh bin456789/reinstall dan menyiapkan instalasi Windows 11 Pro.

set -euo pipefail

# === KONFIGURASI WINDOWS ===
WINDOWS_IMAGE="${WINDOWS_IMAGE:-Windows 11 Pro}"
WINDOWS_LANG="${WINDOWS_LANG:-en-us}"
WINDOWS_USER="${WINDOWS_USER:-administrator}"
WINDOWS_PASS="${WINDOWS_PASS:-GantiPasswordWindows123@}"

echo ">>> Memverifikasi kondisi disk dan GRUB MBR..."
lsblk
if ! head -c 446 /dev/sda | tail -c 128 | grep -a -Fq GRUB; then
    echo "Error: GRUB tidak ditemukan di MBR /dev/sda. Pastikan tahap Rescue Mode selesai." >&2
    exit 1
fi

echo ">>> Mengunduh reinstall.sh dari bin456789/reinstall..."
cd /root
curl -fsSLO https://raw.githubusercontent.com/bin456789/reinstall/main/reinstall.sh

echo ">>> Menyiapkan instalasi $WINDOWS_IMAGE ($WINDOWS_LANG)..."
bash reinstall.sh windows \
    --image-name "$WINDOWS_IMAGE" \
    --lang "$WINDOWS_LANG" \
    --username "$WINDOWS_USER" \
    --password "$WINDOWS_PASS" \
    --allow-ping

echo ">>> Persiapan selesai. Jalankan 'reboot' untuk memulai instalasi Windows."
