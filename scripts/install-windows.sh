#!/usr/bin/env bash
# Jalankan skrip ini di VPS DEBIAN BIASA (setelah keluar dari Rescue Mode dengan Direct Disk).
# Fungsi: mengunduh bin456789/reinstall dan menyiapkan instalasi Windows 11 Pro.

set -euo pipefail

# === KONFIGURASI WINDOWS ===
WINDOWS_IMAGE="${WINDOWS_IMAGE:-Windows 11 Pro}"
WINDOWS_LANG="${WINDOWS_LANG:-en-us}"
WINDOWS_USER="${WINDOWS_USER:-administrator}"
WINDOWS_PASS="${WINDOWS_PASS:-GantiPasswordWindows123@}"
WINDOWS_RDP_PORT="${WINDOWS_RDP_PORT:-3389}"
WINDOWS_SSH_PORT="${WINDOWS_SSH_PORT:-22}"
WINDOWS_ALLOW_PING="${WINDOWS_ALLOW_PING:-1}"

echo ">>> Memverifikasi kondisi disk dan GRUB MBR..."
lsblk
if ! head -c 446 /dev/sda | tail -c 128 | grep -a -Fq GRUB; then
    echo "Error: GRUB tidak ditemukan di MBR /dev/sda. Pastikan tahap Rescue Mode selesai." >&2
    exit 1
fi

echo ">>> Mengunduh reinstall.sh dari bin456789/reinstall..."
cd /root
curl -fsSLO https://raw.githubusercontent.com/bin456789/reinstall/main/reinstall.sh

# Auto-patch Intel NIC e1000 (0x8086:0x100e) agar tidak gagal scrape Intel di Alpine Installer
is_intel_e1000=0
for dev_dir in /sys/class/net/e*/device; do
    [ -r "$dev_dir/vendor" ] && [ -r "$dev_dir/device" ] || continue
    v="$(cat "$dev_dir/vendor" 2>/dev/null || true)"
    d="$(cat "$dev_dir/device" 2>/dev/null || true)"
    case "$v:$d" in
        *8086*:*100e*|*8086*:*100E*) is_intel_e1000=1 ;;
    esac
done
if [ "$is_intel_e1000" -eq 1 ] && grep -q 'chmod a+x \$initrd_dir/trans.sh' /root/reinstall.sh; then
    echo ">>> Terdeteksi NIC Intel e1000 (0x8086:0x100e). Menerapkan auto-patch ke reinstall.sh..."
    sed -i '/chmod a+x \$initrd_dir\/trans.sh/a\    sed -i "s/^[[:space:]]*add_driver_intel_nic$/            : # skip add_driver_intel_nic (auto-patched by linud)/" "\$initrd_dir/trans.sh"' /root/reinstall.sh
    if grep -q 'auto-patched by linud' /root/reinstall.sh; then
        echo ">>> Auto-patch Intel NIC berhasil diterapkan."
    fi
fi

echo ">>> Menyiapkan instalasi $WINDOWS_IMAGE ($WINDOWS_LANG)..."
reinstall_args=(
    windows
    --image-name "$WINDOWS_IMAGE"
    --lang "$WINDOWS_LANG"
    --username "$WINDOWS_USER"
    --password "$WINDOWS_PASS"
    --rdp-port "$WINDOWS_RDP_PORT"
    --ssh-port "$WINDOWS_SSH_PORT"
)
if [ "$WINDOWS_ALLOW_PING" = "1" ]; then
    reinstall_args+=(--allow-ping)
fi

bash reinstall.sh "${reinstall_args[@]}"

echo ">>> Persiapan selesai. Jalankan 'reboot' untuk memulai instalasi Windows."
