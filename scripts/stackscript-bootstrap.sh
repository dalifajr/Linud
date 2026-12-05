#!/bin/bash
# <UDF name="api_token" label="Linode API Token (Personal Access Token, optional)" default="" example="Optional: configure Direct Disk via API" />
# <UDF name="reinstall_mode" label="OS Install Mode" oneOf="windows,windows-iso,linux,dd" default="windows" />
# <UDF name="win_image" label="Windows Edition (Preset)" oneOf="Windows 11 Pro,Windows 11 Enterprise LTSC 2024,Windows 11 IoT Enterprise LTSC 2024,Windows 10 Pro,Windows 10 Enterprise LTSC 2021,Windows 10 IoT Enterprise LTSC 2021,Windows Server 2025 ServerStandard,Windows Server 2025 ServerDatacenter,Windows Server 2022 ServerStandard,Windows Server 2022 ServerDatacenter,Windows Server 2019 ServerStandard,Windows Server 2016 ServerStandard" default="Windows 11 Pro" />
# <UDF name="custom_win_image" label="Custom Windows Edition Name (Overrides Preset if filled)" default="" example="Windows 11 Pro for Workstations" />
# <UDF name="win_lang" label="Windows Language (--lang)" oneOf="en-us,en-gb,ja-jp,zh-cn,zh-tw,de-de,fr-fr,es-es,ko-kr,ru-ru" default="en-us" />
# <UDF name="os_user" label="Target OS Username (--username, e.g. administrator or root)" default="administrator" example="administrator" />
# <UDF name="os_pass" label="Target OS Password (--password, also Alpine SSH pass)" example="StrongPass123!" />
# <UDF name="rdp_port" label="Windows RDP Port (--rdp-port)" default="3389" example="3389" />
# <UDF name="ssh_port" label="SSH Port / Alpine Temp SSH (--ssh-port)" default="22" example="22" />
# <UDF name="allow_ping" label="Allow ICMP Ping in Windows Firewall" oneOf="1,0" default="1" />
# <UDF name="custom_iso_url" label="Custom Windows ISO / Magnet URL (for windows-iso mode)" default="" example="https://example.com/win11.iso" />
# <UDF name="linux_distro" label="Linux Distro (for linux mode)" oneOf="debian,ubuntu,alpine,rocky,almalinux,centos,fedora,arch,kali,opensuse" default="debian" />
# <UDF name="linux_version" label="Linux Version (for linux mode, blank=latest)" default="12" example="12, 24.04, 9" />
# <UDF name="linux_extra_flag" label="Linux Extra Flag" oneOf="none,--minimal" default="none" />
# <UDF name="dd_img_url" label="Custom DD Image URL / Magnet (for dd mode)" default="" example="https://example.com/disk.raw.gz" />
# <UDF name="ssh_key" label="SSH Public Key (optional, for Linux mode & Debian Stage 2)" default="" example="ssh-ed25519 AAAA..." />
# <UDF name="auto_patch_nic" label="Auto-Patch Intel e1000 NIC in reinstall.sh" oneOf="1,0" default="1" />
# <UDF name="auto_reboot" label="Auto-Reboot to Alpine Installer after reinstall.sh" oneOf="1,0" default="1" />
# <UDF name="root_pass" label="Temporary Debian Bootstrap Root Password (blank=auto)" default="" example="Leave blank to auto-generate" />
# <UDF name="debian_mirror" label="Debian APT Mirror" default="http://deb.debian.org/debian" />

# Linud Zero-LISH Dual-Disk Bootstrap StackScript (Stage 1)
# Mendukung seluruh mode bin456789/reinstall (windows, windows-iso, linux, dd) via UDF:
#   - Mode A (Dual-Disk via linud-api.sh deploy/create - /dev/sdb raw terdeteksi):
#     1. Partisi MBR + Debian 12 minimal + GRUB MBR di Disk B (/dev/sdb)
#     2. Tanam systemd oneshot 'linud-stage2.service' berisi seluruh konfigurasi UDF reinstall.sh
#     3. Verifikasi GRUB_MBR_OK -> unmount bersih -> poweroff (atau auto-config Direct Disk + reboot jika api_token diisi)
#   - Mode B (Single-Disk launch langsung dari Linode Cloud Manager UI):
#     Menyimpan konfigurasi UDF ke /root/.linud-reinstall.conf + pasang /usr/local/bin/linud
#     tanpa crash, disertai instruksi lanjutan.
#
# Jika terjadi kegagalan pada Mode A, skrip TIDAK akan memanggil poweroff agar log dapat diperiksa di:
#   /var/log/linud-bootstrap.log

set -euo pipefail
export DEBIAN_FRONTEND=noninteractive

LOG_FILE="/var/log/linud-bootstrap.log"
exec > >(tee -a "$LOG_FILE") 2>&1

LINUD_REPO_RAW="https://raw.githubusercontent.com/dalifajr/Linud/main"
TARGET_DISK="${TARGET_DISK:-/dev/sdb}"

# Nilai UDF (Linode mengekspor nama UDF dalam HURUF BESAR)
API_TOKEN="${API_TOKEN:-${LINODE_API_TOKEN:-}}"
REINSTALL_MODE="${REINSTALL_MODE:-windows}"
WIN_IMAGE="${WIN_IMAGE:-Windows 11 Pro}"
CUSTOM_WIN_IMAGE="${CUSTOM_WIN_IMAGE:-}"
WIN_LANG="${WIN_LANG:-en-us}"
OS_USER="${OS_USER:-administrator}"
OS_PASS="${OS_PASS:-${WIN_PASS:-}}"
RDP_PORT="${RDP_PORT:-3389}"
SSH_PORT="${SSH_PORT:-22}"
ALLOW_PING="${ALLOW_PING:-1}"
CUSTOM_ISO_URL="${CUSTOM_ISO_URL:-}"
LINUX_DISTRO="${LINUX_DISTRO:-debian}"
LINUX_VERSION="${LINUX_VERSION:-12}"
LINUX_EXTRA_FLAG="${LINUX_EXTRA_FLAG:-none}"
DD_IMG_URL="${DD_IMG_URL:-}"
SSH_KEY="${SSH_KEY:-}"
AUTO_PATCH_NIC="${AUTO_PATCH_NIC:-1}"
AUTO_REBOOT="${AUTO_REBOOT:-1}"
ROOT_PASS="${ROOT_PASS:-}"
DEBIAN_MIRROR="${DEBIAN_MIRROR:-http://deb.debian.org/debian}"

FINAL_WIN_IMAGE="${CUSTOM_WIN_IMAGE:-$WIN_IMAGE}"

log() {
    printf "[%s] %s\n" "$(date -u '+%Y-%m-%d %H:%M:%S UTC')" "$1"
}

detect_self_linode_id() {
    # Prioritas 1: variabel bawaan Linode StackScript ($LINODE_ID)
    if [ -n "${LINODE_ID:-}" ]; then
        printf "%s\n" "$LINODE_ID"
        return 0
    fi
    [ -n "${API_TOKEN:-}" ] || return 1
    command -v curl >/dev/null 2>&1 || return 1
    command -v python3 >/dev/null 2>&1 || return 1
    local my_ips
    my_ips="$(ip -4 -o addr show scope global 2>/dev/null | awk '{print $4}' | cut -d/ -f1 | tr '\n' ' ')"
    [ -n "$my_ips" ] || return 1
    local resp
    resp="$(curl -fsS -H "Authorization: Bearer ${API_TOKEN}" "https://api.linode.com/v4/linode/instances?page_size=500" 2>/dev/null || true)"
    [ -n "$resp" ] || return 1
    printf "%s" "$resp" | MY_IPS="$my_ips" python3 -c '
import json, os, sys
ips = set(os.environ.get("MY_IPS", "").split())
try:
    d = json.load(sys.stdin)
    for item in d.get("data", []):
        if any(ip in ips for ip in (item.get("ipv4") or [])):
            print(item["id"])
            break
except Exception:
    pass
' 2>/dev/null || true
}

configure_direct_disk_and_reboot_via_api() {
    local lid="$1"
    [ -n "$lid" ] && [ -n "${API_TOKEN:-}" ] || return 1
    command -v python3 >/dev/null 2>&1 || return 1

    local disks_json raw_disk_id
    disks_json="$(curl -fsS -H "Authorization: Bearer ${API_TOKEN}" "https://api.linode.com/v4/linode/instances/${lid}/disks" 2>/dev/null || true)"
    raw_disk_id="$(printf "%s" "$disks_json" | python3 -c '
import json, sys
try:
    d = json.load(sys.stdin)
    for item in d.get("data", []):
        if item.get("filesystem") == "raw" and "id" in item:
            print(item["id"])
            break
except Exception:
    pass
' 2>/dev/null || true)"
    [ -n "$raw_disk_id" ] || { log "WARN: Disk RAW tidak ditemukan via API untuk instance #$lid."; return 1; }

    local cfgs_json primary_cfg_id
    cfgs_json="$(curl -fsS -H "Authorization: Bearer ${API_TOKEN}" "https://api.linode.com/v4/linode/instances/${lid}/configs" 2>/dev/null || true)"
    primary_cfg_id="$(printf "%s" "$cfgs_json" | python3 -c '
import json, sys
try:
    d = json.load(sys.stdin)
    cfgs = d.get("data", [])
    direct = [c["id"] for c in cfgs if c.get("kernel") == "linode/direct-disk"]
    chosen = direct[0] if direct else (cfgs[0]["id"] if cfgs else None)
    if chosen is not None:
        print(chosen)
except Exception:
    pass
' 2>/dev/null || true)"

    local cfg_payload
    cfg_payload="$(RAW_DISK_ID="$raw_disk_id" python3 -c '
import json, os
print(json.dumps({
    "label": "Direct Disk (Windows)",
    "kernel": "linode/direct-disk",
    "virt_mode": "fullvirt",
    "run_level": "default",
    "memory_limit": 0,
    "initrd": None,
    "root_device": "/dev/sda",
    "helpers": {
        "updatedb_disabled": False,
        "distro": False,
        "modules_dep": False,
        "network": False,
        "devtmpfs_automount": False
    },
    "devices": {
        "sda": {"disk_id": int(os.environ["RAW_DISK_ID"])},
        "sdb": None,
        "sdc": None,
        "sdd": None
    }
}))
')"

    local final_cfg_id=""
    if [ -n "$primary_cfg_id" ]; then
        curl -fsS -X PUT \
            -H "Authorization: Bearer ${API_TOKEN}" \
            -H "Content-Type: application/json" \
            -d "$cfg_payload" \
            "https://api.linode.com/v4/linode/instances/${lid}/configs/${primary_cfg_id}" >/dev/null || return 1
        final_cfg_id="$primary_cfg_id"
    else
        local cfg_resp
        cfg_resp="$(curl -fsS -X POST \
            -H "Authorization: Bearer ${API_TOKEN}" \
            -H "Content-Type: application/json" \
            -d "$cfg_payload" \
            "https://api.linode.com/v4/linode/instances/${lid}/configs" || true)"
        final_cfg_id="$(printf "%s" "$cfg_resp" | python3 -c 'import json,sys; d=json.load(sys.stdin); print(d.get("id",""))' 2>/dev/null || true)"
    fi
    [ -n "$final_cfg_id" ] || return 1

    log "Configuration Profile #$final_cfg_id (Direct Disk, Full Virtualization, Helpers OFF) berhasil diatur via API."
    local reboot_payload
    reboot_payload="$(CFG_ID="$final_cfg_id" python3 -c 'import json,os; print(json.dumps({"config_id": int(os.environ["CFG_ID"])}))')"
    curl -fsS -X POST \
        -H "Authorization: Bearer ${API_TOKEN}" \
        -H "Content-Type: application/json" \
        -d "$reboot_payload" \
        "https://api.linode.com/v4/linode/instances/${lid}/reboot" >/dev/null || return 1
    log "Perintah reboot ke Direct Disk (#$final_cfg_id) dikirim ke Linode API."
    return 0
}

cleanup_mounts() {
    set +e
    if mountpoint -q /mnt 2>/dev/null || grep -q ' /mnt' /proc/mounts 2>/dev/null; then
        log "Melepas mount pada /mnt..."
        umount -R /mnt 2>/dev/null || true
    fi
}
trap cleanup_mounts EXIT INT TERM

write_stage2_env() {
    local dest="$1"
    umask 077
    {
        printf 'REINSTALL_MODE=%q\n' "$REINSTALL_MODE"
        printf 'WIN_IMAGE=%q\n' "$FINAL_WIN_IMAGE"
        printf 'WIN_LANG=%q\n' "$WIN_LANG"
        printf 'OS_USER=%q\n' "$OS_USER"
        printf 'OS_PASS=%q\n' "$OS_PASS"
        printf 'RDP_PORT=%q\n' "$RDP_PORT"
        printf 'SSH_PORT=%q\n' "$SSH_PORT"
        printf 'ALLOW_PING=%q\n' "$ALLOW_PING"
        printf 'CUSTOM_ISO_URL=%q\n' "$CUSTOM_ISO_URL"
        printf 'LINUX_DISTRO=%q\n' "$LINUX_DISTRO"
        printf 'LINUX_VERSION=%q\n' "$LINUX_VERSION"
        printf 'LINUX_EXTRA_FLAG=%q\n' "$LINUX_EXTRA_FLAG"
        printf 'DD_IMG_URL=%q\n' "$DD_IMG_URL"
        printf 'SSH_KEY=%q\n' "$SSH_KEY"
        printf 'AUTO_PATCH_NIC=%q\n' "$AUTO_PATCH_NIC"
        printf 'AUTO_REBOOT=%q\n' "$AUTO_REBOOT"
    } > "$dest"
    chmod 600 "$dest"
    umask 022
}

log "=== LINUD STACKSCRIPT BOOTSTRAP (STAGE 1) DIMULAI ==="
log "Mode reinstall: $REINSTALL_MODE | Target OS: $([ "$REINSTALL_MODE" = "linux" ] && echo "$LINUX_DISTRO $LINUX_VERSION" || echo "$FINAL_WIN_IMAGE")"

# Validasi parameter per mode
case "$REINSTALL_MODE" in
    windows)
        if [ -z "$OS_PASS" ]; then
            log "ERROR: OS_PASS wajib diisi untuk mode 'windows'."
            exit 1
        fi
        ;;
    windows-iso)
        if [ -z "$CUSTOM_ISO_URL" ] || [ -z "$OS_PASS" ]; then
            log "ERROR: CUSTOM_ISO_URL dan OS_PASS wajib diisi untuk mode 'windows-iso'."
            exit 1
        fi
        ;;
    linux)
        if [ -z "$OS_PASS" ] && [ -z "$SSH_KEY" ]; then
            log "ERROR: Minimal salah satu dari OS_PASS atau SSH_KEY wajib diisi untuk mode 'linux'."
            exit 1
        fi
        ;;
    dd)
        if [ -z "$DD_IMG_URL" ]; then
            log "ERROR: DD_IMG_URL wajib diisi untuk mode 'dd'."
            exit 1
        fi
        ;;
    *)
        log "ERROR: REINSTALL_MODE '$REINSTALL_MODE' tidak valid (harus windows, windows-iso, linux, atau dd)."
        exit 1
        ;;
esac

if [ -z "$ROOT_PASS" ]; then
    ROOT_PASS="Ln9@$(LC_ALL=C tr -dc 'A-Za-z0-9' </dev/urandom 2>/dev/null | head -c 14 || date +%s)"
    log "ROOT_PASS kosong; password root sementara Debian dibuat otomatis."
fi

# Deteksi apakah berjalan dalam Mode A (Dual-Disk: Disk B /dev/sdb raw tersedia)
# atau Mode B (Single-Disk: di-launch langsung dari Cloud Manager UI)
ROOT_SRC="$(findmnt -no SOURCE / 2>/dev/null || awk '$2 == "/" {print $1; exit}' /proc/mounts)"
ROOT_DISK_NAME="$(lsblk -no PKNAME "$ROOT_SRC" 2>/dev/null | head -n 1 || true)"
[ -z "$ROOT_DISK_NAME" ] && ROOT_DISK_NAME="$(basename "$ROOT_SRC" | sed 's/[0-9]*$//')"
TARGET_DISK_NAME="$(basename "$TARGET_DISK")"

if [ ! -b "$TARGET_DISK" ] || [ "$TARGET_DISK_NAME" = "$ROOT_DISK_NAME" ]; then
    log "INFO: Disk B ($TARGET_DISK) tidak ditemukan (terdeteksi mode Single-Disk dari Cloud Manager UI)."
    log "      Linode Cloud Manager membuat 1 disk ext4 aktif tanpa Disk B raw, sehingga konversi ke Direct Disk"
    log "      harus dipicu dari luar VPS menggunakan linud-api.sh (atau via Rescue Mode)."
    write_stage2_env /root/.linud-reinstall.conf
    curl -fsSL "$LINUD_REPO_RAW/linud.sh" -o /root/linud.sh 2>/dev/null || true
    if [ -f /root/linud.sh ]; then
        chmod +x /root/linud.sh
        cp -f /root/linud.sh /usr/local/bin/linud
        chmod +x /usr/local/bin/linud
    fi
    SELF_ID_HINT="<LINODE_ID>"
    DETECTED_ID="$(detect_self_linode_id || true)"
    if [ -n "$DETECTED_ID" ]; then
        SELF_ID_HINT="$DETECTED_ID"
        log "INFO: Linode Instance ID terdeteksi otomatis: #$DETECTED_ID"
    elif [ -n "${API_TOKEN:-}" ]; then
        log "WARN: API_TOKEN diberikan, tetapi gagal mencocokkan Linode ID lewat API."
    fi
    cat > /etc/motd <<MOTD
========================================================================
 LINUD STACKSCRIPT - MODE SINGLE-DISK (CLOUD MANAGER UI LAUNCH)
========================================================================
 Seluruh konfigurasi reinstall.sh dari UDF sudah tersimpan di:
   /root/.linud-reinstall.conf (API_TOKEN tidak disimpan di disk)

 Karena instance dibuat lewat UI Cloud Manager (single ext4 disk tanpa
 Disk B raw), jalankan dari PC lokal Anda untuk otomatisasi penuh 100%:
   bash scripts/linud-api.sh deploy --id $SELF_ID_HINT
   (atau di Windows PowerShell: .\linud-api.ps1 deploy --id $SELF_ID_HINT)

 Atau gunakan Rescue Mode + perintah 'linud' sesuai README.md.
 Log lengkap: /var/log/linud-bootstrap.log
========================================================================
MOTD
    log "Konfigurasi UDF disimpan di /root/.linud-reinstall.conf. Selesai (tidak poweroff)."
    exit 0
fi

# Cek bahwa target disk tidak memiliki partisi yang sedang di-mount
if lsblk -no MOUNTPOINT "$TARGET_DISK" 2>/dev/null | grep -q '[^[:space:]]'; then
    log "ERROR: Target disk $TARGET_DISK memiliki partisi yang sedang di-mount. Dibatalkan demi keamanan!"
    lsblk "$TARGET_DISK"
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

# Tambahkan SSH Public Key opsional ke Debian Stage 2 untuk akses darurat
if [ -n "$SSH_KEY" ]; then
    mkdir -p /mnt/root/.ssh
    chmod 700 /mnt/root/.ssh
    printf '%s\n' "$SSH_KEY" >> /mnt/root/.ssh/authorized_keys
    chmod 600 /mnt/root/.ssh/authorized_keys
fi

log "[7/7] Menyalin linud.sh dan menanam linud-stage2.service ke Disk B..."
curl -fsSL "$LINUD_REPO_RAW/linud.sh" -o /mnt/root/linud.sh || true
if [ -f /mnt/root/linud.sh ]; then
    chmod +x /mnt/root/linud.sh
    cp -f /mnt/root/linud.sh /mnt/usr/local/bin/linud
    chmod +x /mnt/usr/local/bin/linud
fi

write_stage2_env /mnt/root/.linud-stage2.env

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

detect_self_linode_id() {
    # Prioritas 1: variabel bawaan Linode StackScript ($LINODE_ID)
    if [ -n "${LINODE_ID:-}" ]; then
        printf "%s\n" "$LINODE_ID"
        return 0
    fi
    [ -n "${API_TOKEN:-}" ] || return 1
    command -v curl >/dev/null 2>&1 || return 1
    command -v python3 >/dev/null 2>&1 || return 1
    local my_ips
    my_ips="$(ip -4 -o addr show scope global 2>/dev/null | awk '{print $4}' | cut -d/ -f1 | tr '\n' ' ')"
    [ -n "$my_ips" ] || return 1
    local resp
    resp="$(curl -fsS -H "Authorization: Bearer ${API_TOKEN}" "https://api.linode.com/v4/linode/instances?page_size=500" 2>/dev/null || true)"
    [ -n "$resp" ] || return 1
    printf "%s" "$resp" | MY_IPS="$my_ips" python3 -c '
import json, os, sys
ips = set(os.environ.get("MY_IPS", "").split())
try:
    d = json.load(sys.stdin)
    for item in d.get("data", []):
        if any(ip in ips for ip in (item.get("ipv4") or [])):
            print(item["id"])
            break
except Exception:
    pass
' 2>/dev/null || true
}

configure_direct_disk_and_reboot_via_api() {
    local lid="$1"
    [ -n "$lid" ] && [ -n "${API_TOKEN:-}" ] || return 1
    command -v python3 >/dev/null 2>&1 || return 1

    local disks_json raw_disk_id
    disks_json="$(curl -fsS -H "Authorization: Bearer ${API_TOKEN}" "https://api.linode.com/v4/linode/instances/${lid}/disks" 2>/dev/null || true)"
    raw_disk_id="$(printf "%s" "$disks_json" | python3 -c '
import json, sys
try:
    d = json.load(sys.stdin)
    for item in d.get("data", []):
        if item.get("filesystem") == "raw" and "id" in item:
            print(item["id"])
            break
except Exception:
    pass
' 2>/dev/null || true)"
    [ -n "$raw_disk_id" ] || { log "WARN: Disk RAW tidak ditemukan via API untuk instance #$lid."; return 1; }

    local cfgs_json primary_cfg_id
    cfgs_json="$(curl -fsS -H "Authorization: Bearer ${API_TOKEN}" "https://api.linode.com/v4/linode/instances/${lid}/configs" 2>/dev/null || true)"
    primary_cfg_id="$(printf "%s" "$cfgs_json" | python3 -c '
import json, sys
try:
    d = json.load(sys.stdin)
    cfgs = d.get("data", [])
    direct = [c["id"] for c in cfgs if c.get("kernel") == "linode/direct-disk"]
    chosen = direct[0] if direct else (cfgs[0]["id"] if cfgs else None)
    if chosen is not None:
        print(chosen)
except Exception:
    pass
' 2>/dev/null || true)"

    local cfg_payload
    cfg_payload="$(RAW_DISK_ID="$raw_disk_id" python3 -c '
import json, os
print(json.dumps({
    "label": "Direct Disk (Windows)",
    "kernel": "linode/direct-disk",
    "virt_mode": "fullvirt",
    "run_level": "default",
    "memory_limit": 0,
    "initrd": None,
    "root_device": "/dev/sda",
    "helpers": {
        "updatedb_disabled": False,
        "distro": False,
        "modules_dep": False,
        "network": False,
        "devtmpfs_automount": False
    },
    "devices": {
        "sda": {"disk_id": int(os.environ["RAW_DISK_ID"])},
        "sdb": None,
        "sdc": None,
        "sdd": None
    }
}))
')"

    local final_cfg_id=""
    if [ -n "$primary_cfg_id" ]; then
        curl -fsS -X PUT \
            -H "Authorization: Bearer ${API_TOKEN}" \
            -H "Content-Type: application/json" \
            -d "$cfg_payload" \
            "https://api.linode.com/v4/linode/instances/${lid}/configs/${primary_cfg_id}" >/dev/null || return 1
        final_cfg_id="$primary_cfg_id"
    else
        local cfg_resp
        cfg_resp="$(curl -fsS -X POST \
            -H "Authorization: Bearer ${API_TOKEN}" \
            -H "Content-Type: application/json" \
            -d "$cfg_payload" \
            "https://api.linode.com/v4/linode/instances/${lid}/configs" || true)"
        final_cfg_id="$(printf "%s" "$cfg_resp" | python3 -c 'import json,sys; d=json.load(sys.stdin); print(d.get("id",""))' 2>/dev/null || true)"
    fi
    [ -n "$final_cfg_id" ] || return 1

    log "Configuration Profile #$final_cfg_id (Direct Disk, Full Virtualization, Helpers OFF) berhasil diatur via API."
    local reboot_payload
    reboot_payload="$(CFG_ID="$final_cfg_id" python3 -c 'import json,os; print(json.dumps({"config_id": int(os.environ["CFG_ID"])}))')"
    curl -fsS -X POST \
        -H "Authorization: Bearer ${API_TOKEN}" \
        -H "Content-Type: application/json" \
        -d "$reboot_payload" \
        "https://api.linode.com/v4/linode/instances/${lid}/reboot" >/dev/null || return 1
    log "Perintah reboot ke Direct Disk (#$final_cfg_id) dikirim ke Linode API."
    return 0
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
if [ "${AUTO_PATCH_NIC:-1}" = "1" ]; then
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
fi

reinstall_args=()
case "${REINSTALL_MODE:-windows}" in
    windows)
        reinstall_args=(
            windows
            --image-name "$WIN_IMAGE"
            --lang "$WIN_LANG"
            --username "$OS_USER"
            --password "$OS_PASS"
            --rdp-port "$RDP_PORT"
            --ssh-port "$SSH_PORT"
        )
        [ "${ALLOW_PING:-1}" = "1" ] && reinstall_args+=(--allow-ping)
        log "Menjalankan reinstall.sh mode=windows ('$WIN_IMAGE', lang=$WIN_LANG, rdp=$RDP_PORT)..."
        ;;
    windows-iso)
        reinstall_args=(
            windows
            --iso "$CUSTOM_ISO_URL"
            --image-name "$WIN_IMAGE"
            --username "$OS_USER"
            --password "$OS_PASS"
            --rdp-port "$RDP_PORT"
            --ssh-port "$SSH_PORT"
        )
        [ "${ALLOW_PING:-1}" = "1" ] && reinstall_args+=(--allow-ping)
        log "Menjalankan reinstall.sh mode=windows-iso ('$WIN_IMAGE', iso=$CUSTOM_ISO_URL, rdp=$RDP_PORT)..."
        ;;
    linux)
        reinstall_args=("$LINUX_DISTRO")
        [ -n "${LINUX_VERSION:-}" ] && reinstall_args+=("$LINUX_VERSION")
        if [ -n "${LINUX_EXTRA_FLAG:-}" ] && [ "${LINUX_EXTRA_FLAG}" != "none" ]; then
            reinstall_args+=("$LINUX_EXTRA_FLAG")
        fi
        reinstall_args+=(--username "$OS_USER" --ssh-port "$SSH_PORT")
        [ -n "${OS_PASS:-}" ] && reinstall_args+=(--password "$OS_PASS")
        [ -n "${SSH_KEY:-}" ] && reinstall_args+=(--ssh-key "$SSH_KEY")
        log "Menjalankan reinstall.sh mode=linux ('$LINUX_DISTRO ${LINUX_VERSION:-latest}', ssh=$SSH_PORT)..."
        ;;
    dd)
        reinstall_args=(dd --img "$DD_IMG_URL")
        [ -n "${OS_PASS:-}" ] && reinstall_args+=(--password "$OS_PASS")
        [ -n "${RDP_PORT:-}" ] && reinstall_args+=(--rdp-port "$RDP_PORT")
        [ "${ALLOW_PING:-1}" = "1" ] && reinstall_args+=(--allow-ping)
        log "Menjalankan reinstall.sh mode=dd (img=$DD_IMG_URL)..."
        ;;
    *)
        log "ERROR: REINSTALL_MODE '${REINSTALL_MODE:-}' tidak dikenali."
        disable_self
        exit 1
        ;;
esac

if bash /root/reinstall.sh "${reinstall_args[@]}"; then
    log "reinstall.sh selesai tanpa error. Membersihkan kredensial sementara..."
    rm -f "$ENV_FILE"
    disable_self
    sync
    if [ "${AUTO_REBOOT:-1}" = "1" ]; then
        log "AUTO_REBOOT=1 -> Reboot ke Alpine Installer sekarang..."
        reboot
    else
        log "AUTO_REBOOT=0 -> Persiapan selesai; menunggu reboot manual."
    fi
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

if [ -n "${API_TOKEN:-}" ]; then
    SELF_LID="$(detect_self_linode_id || true)"
    if [ -n "$SELF_LID" ]; then
        log "=== STAGE 1 SELESAI. MENGATUR DIRECT DISK & REBOOT VIA LINODE API (#$SELF_LID) ==="
        if configure_direct_disk_and_reboot_via_api "$SELF_LID"; then
            exit 0
        fi
        log "WARN: Gagal reboot via API; fallback ke poweroff untuk handoff manual/linud-api.sh."
    else
        log "WARN: Gagal mendeteksi Linode ID via API_TOKEN; fallback ke poweroff."
    fi
fi

log "=== STAGE 1 SELESAI DENGAN SUKSES. MEMATIKAN INSTANCE (POWEROFF) UNTUK HANDOFF KE LINUD-API ==="
poweroff
