#!/usr/bin/env bash
# Jalankan skrip ini di dalam LINODE RESCUE MODE (Finnix).
# Fungsi: membuat partisi MBR di /dev/sdc, menginstal Debian 12 minimal + GRUB MBR
# agar VPS dapat booting dalam mode Direct Disk dan kompatibel dengan bin456789/reinstall.

set -euo pipefail
export DEBIAN_FRONTEND=noninteractive

# === KONFIGURASI ===
TARGET_DISK="${TARGET_DISK:-/dev/sdc}"
TARGET_PART="${TARGET_PART:-${TARGET_DISK}1}"
ROOT_PASS="${ROOT_PASS:-GantiPasswordIni123!}"
DEBIAN_MIRROR="${DEBIAN_MIRROR:-http://deb.debian.org/debian}"

if [ ! -b "$TARGET_DISK" ]; then
    echo "Error: Disk $TARGET_DISK tidak ditemukan. Cek dengan 'lsblk'." >&2
    exit 1
fi

echo ">>> Membuat tabel partisi MBR dan partisi ext4 di $TARGET_DISK..."
parted -s "$TARGET_DISK" mklabel msdos
parted -s "$TARGET_DISK" mkpart primary ext4 1MiB 100%
parted -s "$TARGET_DISK" set 1 boot on
partprobe "$TARGET_DISK" || true
udevadm settle || sleep 2

echo ">>> Memformat $TARGET_PART sebagai ext4..."
mkfs.ext4 -F -L root "$TARGET_PART"
mount "$TARGET_PART" /mnt

echo ">>> Menginstal Debian 12 (bookworm) minimal ke /mnt..."
debootstrap --include=openssh-server,ifupdown,isc-dhcp-client,curl,wget,ca-certificates,locales \
    bookworm /mnt "$DEBIAN_MIRROR"

UUID=$(blkid -s UUID -o value "$TARGET_PART")
cat > /mnt/etc/fstab <<EOF
UUID=$UUID / ext4 errors=remount-ro 0 1
EOF

echo "debian" > /mnt/etc/hostname
cat > /mnt/etc/hosts <<EOF
127.0.0.1 localhost
127.0.1.1 debian
EOF

printf "nameserver 1.1.1.1\nnameserver 8.8.8.8\n" > /mnt/etc/resolv.conf

cat > /mnt/etc/network/interfaces <<EOF
source /etc/network/interfaces.d/*

auto lo
iface lo inet loopback

auto eth0
iface eth0 inet dhcp
EOF

mount --bind /dev /mnt/dev
mount --bind /dev/pts /mnt/dev/pts
mount -t proc /proc /mnt/proc
mount -t sysfs /sys /mnt/sys
mount -t tmpfs tmpfs /mnt/run

echo ">>> Menginstal kernel Linux dan GRUB MBR di chroot..."
chroot /mnt /bin/bash -e <<CHROOT
export DEBIAN_FRONTEND=noninteractive
apt-get update
apt-get install -y linux-image-amd64 grub-pc
echo "root:$ROOT_PASS" | chpasswd
sed -i 's/^#\?PermitRootLogin.*/PermitRootLogin yes/' /etc/ssh/sshd_config
sed -i 's/^#\?PasswordAuthentication.*/PasswordAuthentication yes/' /etc/ssh/sshd_config
sed -i 's/^GRUB_CMDLINE_LINUX_DEFAULT=.*/GRUB_CMDLINE_LINUX_DEFAULT="console=ttyS0,19200n8 net.ifnames=0"/' /etc/default/grub
sed -i 's/^#\?GRUB_TERMINAL=.*/GRUB_TERMINAL="console serial"/' /etc/default/grub
echo 'GRUB_SERIAL_COMMAND="serial --speed=19200 --unit=0 --word=8 --parity=no --stop=1"' >> /etc/default/grub
grub-install --target=i386-pc --recheck "$TARGET_DISK"
update-grub
CHROOT

echo "=== VERIFIKASI GRUB MBR ==="
head -c 446 "$TARGET_DISK" | tail -c 128 | grep -a -Fq GRUB && echo "GRUB_MBR_OK" || {
    echo "GRUB_MBR_MISSING" >&2
    exit 1
}
fdisk -l "$TARGET_DISK"

umount -R /mnt
sync
echo "=== SELESAI ==="
echo "Sekarang lakukan Reboot biasa di panel Linode (keluar dari Rescue Mode)."
