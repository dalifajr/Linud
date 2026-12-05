#!/bin/bash
# <UDF name="win_image" label="Windows Image Name" default="Windows 11 Pro" example="Windows 11 Pro" />
# <UDF name="win_lang" label="Windows Language" default="en-us" example="en-us" />
# <UDF name="win_user" label="Windows Username" default="administrator" example="administrator" />
# <UDF name="win_pass" label="Windows Administrator Password" example="StrongPass123!" />
# <UDF name="rdp_port" label="Windows RDP Port" default="3389" example="3389" />
# <UDF name="ssh_port" label="Alpine Temporary SSH Port" default="22" example="22" />
# <UDF name="allow_ping" label="Allow ICMP Ping (1=Yes, 0=No)" default="1" oneof="1,0" />
# <UDF name="root_pass" label="Temporary Debian Root Password" example="TempRootPass123!" />
# <UDF name="debian_mirror" label="Debian APT Mirror" default="http://deb.debian.org/debian" />

# Linud Zero-LISH Dual-Disk Bootstrap StackScript (Stage 1)
# Dijalankan otomatis pada Disk A (Debian 12 sementara) untuk menyiapkan Disk B (raw):
#   1. Partisi MBR + Debian 12 minimal + GRUB MBR di Disk B (/dev/sdb)
#   2. Tanam systemd oneshot 'linud-stage2.service' (auto-patch Intel NIC + bin456789/reinstall)
#   3. Verifikasi GRUB_MBR_OK -> unmount bersih -> poweroff (sinyal selesai ke linud-api.sh)
#
# Jika terjadi kegagalan, skrip TIDAK akan memanggil poweroff agar log dapat diperiksa di:
#   /var/log/linud-bootstrap.log

set -euo pipefail
export DEBIAN_FRONTEND=noninteractive

LOG_FILE="/var/log/linud-bootstrap.log"
exec > >(tee -a "$LOG_FILE") 2>&1

LINUD_REPO_RAW="https://raw.githubusercontent.com/dalifajr/Linud/main"
TARGET_DISK="${TARGET_DISK:-/dev/sdb}"
WIN_IMAGE="${WIN_IMAGE:-Windows 11 Pro}"
WIN_LANG="${WIN_LANG:-en-us}"
WIN_USER="${WIN_USER:-administrator}"
WIN_PASS="${WIN_PASS:-}"
RDP_PORT="${RDP_PORT:-3389}"
SSH_PORT="${SSH_PORT:-22}"
ALLOW_PING="${ALLOW_PING:-1}"
ROOT_PASS="${ROOT_PASS:-}"
DEBIAN_MIRROR="${DEBIAN_MIRROR:-http://deb.debian.org/debian}"

log() {
    printf "[%s] %s\n" "$(date -u '+%Y-%m-%d %H:%M:%S UTC')" "$1"
}

cleanup_mounts() {
    set +e
    if mountpoint -q /mnt 2>/dev/null || grep -q ' /mnt' /proc/mounts 2>/dev/null; then
        log "Melepas mount pada /mnt..."
        umount -R /mnt 2>/dev/null || true
    fi
}
trap cleanup_mounts EXIT INT TERM

log "=== LINUD STACKSCRIPT BOOTSTRAP (STAGE 1) DIMULAI ==="

if [ -z "$WIN_PASS" ] || [ -z "$ROOT_PASS" ]; then
    log "ERROR: WIN_PASS dan ROOT_PASS wajib diisi melalui UDF / stackscript_data."
    exit 1
fi

# Pastikan target disk valid dan BUKAN disk root aktif
if [ ! -b "$TARGET_DISK" ]; then
    log "ERROR: Target disk '$TARGET_DISK' tidak ditemukan. Daftar block device:"
    lsblk
    exit 1
fi

ROOT_SRC="$(findmnt -no SOURCE / 2>/dev/null || awk '$2 == "/" {print $1; exit}' /proc/mounts)"
ROOT_DISK_NAME="$(lsblk -no PKNAME "$ROOT_SRC" 2>/dev/null | head -n 1 || true)"
[ -z "$ROOT_DISK_NAME" ] && ROOT_DISK_NAME="$(basename "$ROOT_SRC" | sed 's/[0-9]*$//')"
TARGET_DISK_NAME="$(basename "$TARGET_DISK")"

if [ "$TARGET_DISK_NAME" = "$ROOT_DISK_NAME" ]; then
    log "ERROR: Target disk ($TARGET_DISK) sama dengan disk root aktif ($ROOT_SRC). Dibatalkan demi keamanan!"
    exit 1
fi

case "$TARGET_DISK" in
    *nvme*|*mmcblk*) TARGET_PART="${TARGET_DISK}p1" ;;
    *) TARGET_PART="${TARGET_DISK}1" ;;
esac

log "[1/7] Menginstal dependensi bootstrap (parted, debootstrap, curl, ca-certificates)..."
apt-get update
apt-get install -y parted debootstrap curl ca-certificates e2fsprogs util-linux

log "[2/7] Membuat tabel partisi MBR dan partisi ext4 di $TARGET_DISK..."
umount -R /mnt 2>/dev/null || true
parted -s "$TARGET_DISK" mklabel msdos
parted -s "$TARGET_DISK" mkpart primary ext4 1MiB 100%
parted -s "$TARGET_DISK" set 1 boot on
partprobe "$TARGET_DISK" || true
udevadm settle || sleep 2

log "[3/7] Memformat $TARGET_PART dan mounting ke /mnt..."
mkfs.ext4 -F -L root "$TARGET_PART"
mkdir -p /mnt
mount "$TARGET_PART" /mnt

log "[4/7] Menjalankan debootstrap Debian 12 (bookworm) ke /mnt..."
debootstrap --include=openssh-server,ifupdown,isc-dhcp-client,curl,wget,ca-certificates,locales \
    bookworm /mnt "$DEBIAN_MIRROR"

log "[5/7] Menulis konfigurasi fstab (UUID), jaringan DHCP, dan DNS..."
PART_UUID="$(blkid -s UUID -o value "$TARGET_PART")"
if [ -z "$PART_UUID" ]; then
    log "ERROR: Gagal membaca UUID untuk $TARGET_PART."
    exit 1
fi

cat > /mnt/etc/fstab <<EOF
UUID=$PART_UUID / ext4 errors=remount-ro 0 1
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

log "[6/7] Menginstal kernel Linux & GRUB MBR di chroot..."
mount --bind /dev /mnt/dev
mount --bind /dev/pts /mnt/dev/pts
mount -t proc /proc /mnt/proc
mount -t sysfs /sys /mnt/sys
mount -t tmpfs tmpfs /mnt/run

chroot /mnt /usr/bin/env \
    DEBIAN_FRONTEND=noninteractive \
    ROOT_PASS="$ROOT_PASS" \
    TARGET_DISK="$TARGET_DISK" \
    /bin/bash -e <<'CHROOT'
apt-get update
apt-get install -y linux-image-amd64 grub-pc
printf 'root:%s\n' "$ROOT_PASS" | chpasswd
sed -i 's/^#\?PermitRootLogin.*/PermitRootLogin yes/' /etc/ssh/sshd_config
sed -i 's/^#\?PasswordAuthentication.*/PasswordAuthentication yes/' /etc/ssh/sshd_config
sed -i 's/^GRUB_CMDLINE_LINUX_DEFAULT=.*/GRUB_CMDLINE_LINUX_DEFAULT="console=ttyS0,19200n8 net.ifnames=0"/' /etc/default/grub
sed -i 's/^#\?GRUB_TERMINAL=.*/GRUB_TERMINAL="console serial"/' /etc/default/grub
grep -q '^GRUB_SERIAL_COMMAND=' /etc/default/grub || echo 'GRUB_SERIAL_COMMAND="serial --speed=19200 --unit=0 --word=8 --parity=no --stop=1"' >> /etc/default/grub
grub-install --target=i386-pc --recheck "$TARGET_DISK"
update-grub
CHROOT

log "[7/7] Menyalin linud.sh dan menanam linud-stage2.service ke Disk B..."
curl -fsSL "$LINUD_REPO_RAW/linud.sh" -o /mnt/root/linud.sh || true
if [ -f /mnt/root/linud.sh ]; then
    chmod +x /mnt/root/linud.sh
    cp -f /mnt/root/linud.sh /mnt/usr/local/bin/linud
    chmod +x /mnt/usr/local/bin/linud
fi

# Tulis konfigurasi Stage 2 secara aman (quoted) dengan izin 600
umask 077
{
    printf 'WIN_IMAGE=%q\n' "$WIN_IMAGE"
    printf 'WIN_LANG=%q\n' "$WIN_LANG"
    printf 'WIN_USER=%q\n' "$WIN_USER"
    printf 'WIN_PASS=%q\n' "$WIN_PASS"
    printf 'RDP_PORT=%q\n' "$RDP_PORT"
    printf 'SSH_PORT=%q\n' "$SSH_PORT"
    printf 'ALLOW_PING=%q\n' "$ALLOW_PING"
} > /mnt/root/.linud-stage2.env
chmod 600 /mnt/root/.linud-stage2.env
umask 022

mkdir -p /mnt/usr/local/sbin
cat > /mnt/usr/local/sbin/linud-stage2.sh <<'STAGE2'
#!/usr/bin/env bash
set -euo pipefail

LOG_FILE="/var/log/linud-stage2.log"
ENV_FILE="/root/.linud-stage2.env"
REINSTALL_URL="https://raw.githubusercontent.com/bin456789/reinstall/main/reinstall.sh"

exec > >(tee -a "$LOG_FILE") 2>&1

log() {
    printf "[%s] %s\n" "$(date -u '+%Y-%m-%d %H:%M:%S UTC')" "$1"
}

disable_self() {
    systemctl disable linud-stage2.service 2>/dev/null || true
    rm -f /etc/systemd/system/multi-user.target.wants/linud-stage2.service
}

log "=== LINUD STAGE 2 (DIRECT DISK -> REINSTALL.SH) DIMULAI ==="

if [ ! -f "$ENV_FILE" ]; then
    log "File konfigurasi $ENV_FILE tidak ditemukan; melewati Stage 2."
    disable_self
    exit 0
fi

# shellcheck disable=SC1090
source "$ENV_FILE"

log "Menunggu konektivitas internet..."
net_ok=0
for _ in $(seq 1 30); do
    if curl -fsSLI --max-time 5 "$REINSTALL_URL" >/dev/null 2>&1; then
        net_ok=1
        break
    fi
    sleep 2
done
if [ "$net_ok" -ne 1 ]; then
    log "ERROR: Jaringan tidak siap setelah 60 detik."
    disable_self
    exit 1
fi

cd /root
log "Mengunduh reinstall.sh terbaru..."
curl -fsSLO "$REINSTALL_URL"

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

if [ "$is_intel_e1000" -eq 1 ]; then
    log "Terdeteksi NIC Intel e1000 (0x8086:0x100e). Menerapkan auto-patch ke reinstall.sh..."
    if grep -q 'chmod a+x \$initrd_dir/trans.sh' /root/reinstall.sh; then
        sed -i '/chmod a+x \$initrd_dir\/trans.sh/a\    sed -i "s/^[[:space:]]*add_driver_intel_nic$/            : # skip add_driver_intel_nic (auto-patched by linud)/" "\$initrd_dir/trans.sh"' /root/reinstall.sh
        if grep -q 'auto-patched by linud' /root/reinstall.sh; then
            log "Auto-patch Intel NIC berhasil diterapkan."
        else
            log "WARN: Auto-patch Intel NIC tidak terverifikasi; tetap melanjutkan."
        fi
    fi
fi

reinstall_args=(
    windows
    --image-name "$WIN_IMAGE"
    --lang "$WIN_LANG"
    --username "$WIN_USER"
    --password "$WIN_PASS"
    --rdp-port "$RDP_PORT"
    --ssh-port "$SSH_PORT"
)
if [ "${ALLOW_PING:-1}" = "1" ]; then
    reinstall_args+=(--allow-ping)
fi

log "Menjalankan reinstall.sh untuk '$WIN_IMAGE' ($WIN_LANG, RDP=$RDP_PORT)..."
if bash /root/reinstall.sh "${reinstall_args[@]}"; then
    log "reinstall.sh selesai tanpa error. Membersihkan kredensial sementara & reboot ke Alpine..."
    rm -f "$ENV_FILE"
    disable_self
    sync
    reboot
else
    log "ERROR: reinstall.sh gagal. Menonaktifkan service agar tidak boot-loop; cek $LOG_FILE."
    disable_self
    exit 1
fi
STAGE2
chmod 700 /mnt/usr/local/sbin/linud-stage2.sh

cat > /mnt/etc/systemd/system/linud-stage2.service <<'UNIT'
[Unit]
Description=Linud Stage 2 - Automated bin456789/reinstall bootstrap
After=network-online.target
Wants=network-online.target

[Service]
Type=oneshot
ExecStart=/usr/local/sbin/linud-stage2.sh
StandardOutput=journal+console
StandardError=journal+console

[Install]
WantedBy=multi-user.target
UNIT

mkdir -p /mnt/etc/systemd/system/multi-user.target.wants
ln -sf /etc/systemd/system/linud-stage2.service /mnt/etc/systemd/system/multi-user.target.wants/linud-stage2.service

log "Memverifikasi GRUB MBR pada $TARGET_DISK..."
if ! head -c 446 "$TARGET_DISK" | tail -c 128 | grep -a -Fq GRUB; then
    log "ERROR: GRUB MBR tidak terdeteksi di $TARGET_DISK!"
    exit 1
fi
log "GRUB_MBR_OK terverifikasi pada $TARGET_DISK."

cleanup_mounts
trap - EXIT INT TERM
sync

log "=== STAGE 1 SELESAI DENGAN SUKSES. MEMATIKAN INSTANCE (POWEROFF) UNTUK HANDOFF KE LINUD-API ==="
poweroff
