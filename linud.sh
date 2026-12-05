#!/bin/sh
# LINUD_SCRIPT_MARKER
# All-in-one CLI Manager untuk Instalasi Windows & Linux di VPS Linode
# Menggunakan engine https://github.com/bin456789/reinstall
# Kompatibel dengan: Linode Rescue Mode (Finnix), Linux Normal (Direct Disk), dan Alpine Installer (ash)

set -u

LINUD_REPO_RAW="https://raw.githubusercontent.com/Khoiru-rozikin19/Linud/main"
REINSTALL_SH_URL="https://raw.githubusercontent.com/bin456789/reinstall/main/reinstall.sh"

# === WARNA ANSI ===
if [ -t 1 ]; then
    C_RESET=$(printf '\033[0m')
    C_BOLD=$(printf '\033[1m')
    C_DIM=$(printf '\033[2m')
    C_RED=$(printf '\033[1;31m')
    C_GREEN=$(printf '\033[1;32m')
    C_YELLOW=$(printf '\033[1;33m')
    C_BLUE=$(printf '\033[1;34m')
    C_CYAN=$(printf '\033[1;36m')
    C_WHITE=$(printf '\033[1;37m')
else
    C_RESET="" C_BOLD="" C_DIM="" C_RED="" C_GREEN="" C_YELLOW="" C_BLUE="" C_CYAN="" C_WHITE=""
fi

# === HELPER TAMPILAN ===
hr() {
    printf "%s\n" "${C_DIM}────────────────────────────────────────────────────────────────────────${C_RESET}"
}

pause_prompt() {
    printf "\n%sTekan [Enter] untuk kembali ke menu...%s" "$C_CYAN" "$C_RESET"
    read -r _dummy
}

msg_info() {
    printf "%s[INFO]%s %s\n" "$C_BLUE" "$C_RESET" "$1"
}

msg_ok() {
    printf "%s[OK]%s %s\n" "$C_GREEN" "$C_RESET" "$1"
}

msg_warn() {
    printf "%s[WARN]%s %s\n" "$C_YELLOW" "$C_RESET" "$1"
}

msg_err() {
    printf "%s[ERROR]%s %s\n" "$C_RED" "$C_RESET" "$1"
}

show_done_banner() {
    title="$1"
    line1="$2"
    line2="${3:-}"
    line3="${4:-}"
    line4="${5:-}"
    printf "\n%s" "$C_GREEN"
    printf "╔══════════════════════════════════════════════════════════════════════╗\n"
    printf "║  [✓] %-64s║\n" "$title"
    printf "╠══════════════════════════════════════════════════════════════════════╣\n"
    printf "║  %-68s║\n" "$line1"
    [ -n "$line2" ] && printf "║  %-68s║\n" "$line2"
    [ -n "$line3" ] && printf "║  %-68s║\n" "$line3"
    [ -n "$line4" ] && printf "║  %-68s║\n" "$line4"
    printf "╚══════════════════════════════════════════════════════════════════════╝\n"
    printf "%s\n" "$C_RESET"
}

# === DETEKSI LINGKUNGAN ===
detect_env() {
    if [ -f /trans.sh ]; then
        ENV_MODE="ALPINE_INSTALLER"
        ENV_LABEL="Alpine Installer (/trans.sh terdeteksi)"
    elif [ -d /run/live/medium ] || grep -qi 'finnix' /etc/os-release 2>/dev/null; then
        ENV_MODE="RESCUE_MODE"
        ENV_LABEL="Linode Rescue Mode (Finnix)"
    else
        ENV_MODE="NORMAL_LINUX"
        ENV_LABEL="Linux Normal (VPS Terinstal)"
    fi
}

get_rescue_disk() {
    lsblk -dn -b -o NAME,SIZE,TYPE 2>/dev/null | \
        awk '$3 == "disk" && $1 !~ /^(zram|loop|sr)/ && $2 > 1073741824 {print "/dev/" $1; exit}'
}

is_intel_e1000_nic() {
    for d in /sys/class/net/e*; do
        [ -f "$d/device/vendor" ] || continue
        v=$(cat "$d/device/vendor" 2>/dev/null || true)
        dev=$(cat "$d/device/device" 2>/dev/null || true)
        case "$v:$dev" in
            *8086*:*100e*|*8086*:*100E*) return 0 ;;
        esac
    done
    return 1
}

patch_reinstall_intel_nic() {
    rfile="$1"
    if grep -q 'chmod a+x \$initrd_dir/trans.sh' "$rfile"; then
        sed -i '/chmod a+x \$initrd_dir\/trans.sh/a\    sed -i "s/^[[:space:]]*add_driver_intel_nic$/            : # skip add_driver_intel_nic (auto-patched by linud.sh)/" "\$initrd_dir/trans.sh"' "$rfile"
        if grep -q 'auto-patched by linud.sh' "$rfile"; then
            msg_ok "Auto-patch Intel NIC (e1000) berhasil diterapkan ke reinstall.sh (mencegah error Alpine)."
            return 0
        fi
    fi
    msg_warn "Gagal menerapkan auto-patch Intel NIC; jika Alpine error nanti, pakai Menu 6."
    return 0
}

get_primary_ip() {
    ip -4 -o addr show scope global 2>/dev/null | awk '{print $4}' | head -n 1
}

get_root_disk() {
    root_src=$(awk '$2 == "/" {print $1}' /proc/mounts 2>/dev/null | head -n 1)
    if [ -n "$root_src" ] && command -v lsblk >/dev/null 2>&1; then
        lsblk -no PKNAME "$root_src" 2>/dev/null | head -n 1
    fi
}

check_grub_mbr() {
    dev="$1"
    if [ -b "/dev/$dev" ] && head -c 446 "/dev/$dev" 2>/dev/null | tail -c 128 | grep -a -Fq "GRUB"; then
        return 0
    fi
    return 1
}

show_header() {
    detect_env
    cur_ip=$(get_primary_ip)
    [ -z "$cur_ip" ] && cur_ip="-"
    ram_total=$(free -h 2>/dev/null | awk '/^Mem:/ {print $2}')
    [ -z "$ram_total" ] && ram_total="-"

    boot_mode="BIOS"
    [ -d /sys/firmware/efi ] && boot_mode="EFI"

    disk_info="-"
    if [ "$ENV_MODE" = "RESCUE_MODE" ]; then
        r_disk=$(get_rescue_disk)
        if [ -n "$r_disk" ]; then
            r_sz=$(lsblk -dn -o SIZE "$r_disk" 2>/dev/null | tr -d ' ')
            disk_info="$r_disk ($r_sz)"
        else
            disk_info="Tidak ada disk >1GB terdeteksi (cek form Rescue Linode)"
        fi
    else
        rdev=$(get_root_disk)
        if [ -n "$rdev" ]; then
            if check_grub_mbr "$rdev"; then
                disk_info="/dev/$rdev (GRUB MBR: OK)"
            else
                disk_info="/dev/$rdev (GRUB MBR: TIDAK ADA)"
            fi
        fi
    fi

    clear 2>/dev/null || true
    printf "%s" "$C_CYAN"
    printf "╔══════════════════════════════════════════════════════════════════════╗\n"
    printf "║             LINUD CLI — Linode Windows & Linux Installer             ║\n"
    printf "║                Powered by bin456789/reinstall                        ║\n"
    printf "╚══════════════════════════════════════════════════════════════════════╝\n"
    printf "%s" "$C_RESET"
    printf "  %sLingkungan :%s %s\n" "$C_BOLD" "$C_RESET" "$ENV_LABEL"
    printf "  %sIP / Boot  :%s %s (%s)   %sRAM:%s %s\n" "$C_BOLD" "$C_RESET" "$cur_ip" "$boot_mode" "$C_BOLD" "$C_RESET" "$ram_total"
    printf "  %sDisk Utama :%s %s\n" "$C_BOLD" "$C_RESET" "$disk_info"
    hr
}

require_root() {
    if [ "$(id -u)" -ne 0 ]; then
        msg_err "Menu ini harus dijalankan sebagai root (atau gunakan sudo)."
        return 1
    fi
    return 0
}

confirm_yes() {
    prompt_text="$1"
    printf "%s%s [y/N]: %s" "$C_YELLOW" "$prompt_text" "$C_RESET"
    read -r ans
    case "$ans" in
        y|Y|yes|YES) return 0 ;;
        *) return 1 ;;
    esac
}

# === MENU 1: CEK SISTEM ===
action_check_system() {
    printf "\n%s=== STATUS DISK, JARINGAN & BOOTLOADER ===%s\n\n" "$C_CYAN" "$C_RESET"
    printf "%s[1] OS & Kernel:%s\n" "$C_BOLD" "$C_RESET"
    uname -a
    [ -f /etc/os-release ] && grep -E "^(PRETTY_NAME|VERSION_ID)=" /etc/os-release || true

    printf "\n%s[2] Daftar Disk & Partisi (lsblk):%s\n" "$C_BOLD" "$C_RESET"
    lsblk -o NAME,SIZE,TYPE,FSTYPE,LABEL,MOUNTPOINTS 2>/dev/null || lsblk

    printf "\n%s[3] Status GRUB MBR:%s\n" "$C_BOLD" "$C_RESET"
    for d in sda sdb sdc vda nvme0n1; do
        if [ -b "/dev/$d" ]; then
            if check_grub_mbr "$d"; then
                msg_ok "/dev/$d memiliki GRUB di MBR"
            else
                msg_warn "/dev/$d tidak memiliki GRUB di MBR"
            fi
        fi
    done

    printf "\n%s[4] Antarmuka Jaringan & Route:%s\n" "$C_BOLD" "$C_RESET"
    ip -br addr 2>/dev/null || ip addr
    ip route 2>/dev/null | head -n 5

    pause_prompt
}

# === MENU 2: AKTIFKAN SSH DI RESCUE MODE ===
action_rescue_ssh() {
    require_root || { pause_prompt; return; }
    printf "\n%s=== AKTIFKAN SSH DI RESCUE MODE ===%s\n\n" "$C_CYAN" "$C_RESET"
    msg_info "Anda akan diminta mengatur password root sementara untuk login SSH."
    passwd || { msg_err "Gagal mengubah password root."; pause_prompt; return; }

    if [ -f /etc/ssh/sshd_config ]; then
        sed -i 's/^#*PermitRootLogin.*/PermitRootLogin yes/' /etc/ssh/sshd_config
        sed -i 's/^#*PasswordAuthentication.*/PasswordAuthentication yes/' /etc/ssh/sshd_config
    fi

    if command -v service >/dev/null 2>&1; then
        service ssh restart 2>/dev/null || service ssh start 2>/dev/null || systemctl restart ssh 2>/dev/null || systemctl start ssh 2>/dev/null || true
    elif command -v systemctl >/dev/null 2>&1; then
        systemctl restart ssh 2>/dev/null || systemctl start ssh 2>/dev/null || true
    fi

    cur_ip=$(get_primary_ip | cut -d/ -f1)
    [ -z "$cur_ip" ] && cur_ip="<IP_VPS>"
    show_done_banner \
        "SSH RESCUE MODE AKTIF" \
        "Login SSH : ssh root@$cur_ip" \
        "Status    : PermitRootLogin yes sudah diaktifkan" \
        "Lanjut    : Bisa teruskan dari terminal lokal atau menu ini"
    pause_prompt
}

# === MENU 3: SIAPKAN PARTISI + DEBIAN MINIMAL + GRUB DI RESCUE MODE ===
action_rescue_prepare_debian() {
    require_root || { pause_prompt; return; }

    if [ "$ENV_MODE" != "RESCUE_MODE" ]; then
        msg_warn "Saat ini bukan Rescue Mode ($ENV_LABEL)."
        confirm_yes "Tetap lanjutkan? Ini akan MEMFORMAT target disk yang Anda pilih!" || { pause_prompt; return; }
    fi

    for cmd in parted mkfs.ext4 debootstrap blkid chroot; do
        if ! command -v "$cmd" >/dev/null 2>&1; then
            msg_err "Perintah '$cmd' tidak ditemukan. Pastikan dijalankan di Linode Rescue Mode."
            pause_prompt
            return
        fi
    done

    printf "\n%s=== SIAPKAN DISK MBR + DEBIAN 12 MINIMAL + GRUB ===%s\n\n" "$C_CYAN" "$C_RESET"
    lsblk -o NAME,SIZE,TYPE,FSTYPE,LABEL,MOUNTPOINTS 2>/dev/null || lsblk
    printf "\n"

    default_disk=$(get_rescue_disk)
    if [ -z "$default_disk" ]; then
        default_disk="/dev/sdb"
        [ ! -b /dev/sdb ] && [ -b /dev/sdc ] && default_disk="/dev/sdc"
    fi
    printf "Masukkan target disk [%s]: " "$default_disk"
    read -r target_disk
    [ -z "$target_disk" ] && target_disk="$default_disk"

    if [ ! -b "$target_disk" ]; then
        msg_err "Disk '$target_disk' tidak valid atau tidak ditemukan."
        pause_prompt
        return
    fi

    case "$target_disk" in
        *nvme*|*mmcblk*) target_part="${target_disk}p1" ;;
        *) target_part="${target_disk}1" ;;
    esac

    printf "Password root untuk Debian baru [GantiPasswordIni123!]: "
    read -r root_pass
    [ -z "$root_pass" ] && root_pass="GantiPasswordIni123!"

    printf "Hostname Debian [debian]: "
    read -r debian_host
    [ -z "$debian_host" ] && debian_host="debian"

    debian_mirror="http://deb.debian.org/debian"

    printf "\n%sRingkasan Konfigurasi:%s\n" "$C_BOLD" "$C_RESET"
    printf "  Target Disk   : %s (Partisi: %s)\n" "$target_disk" "$target_part"
    printf "  Hostname      : %s\n" "$debian_host"
    printf "  Password Root : %s\n" "$root_pass"
    printf "  Mirror        : %s\n\n" "$debian_mirror"

    msg_warn "SEMUA DATA di $target_disk akan DIHAPUS PERMANEN!"
    printf "Ketik '%sYA%s' untuk melanjutkan: " "$C_RED" "$C_RESET"
    read -r confirm_word
    if [ "$confirm_word" != "YA" ]; then
        msg_info "Dibatalkan oleh pengguna."
        pause_prompt
        return
    fi

    export DEBIAN_FRONTEND=noninteractive

    msg_info "[1/7] Membuat tabel partisi MBR dan partisi ext4 di $target_disk..."
    umount -R /mnt 2>/dev/null || true
    parted -s "$target_disk" mklabel msdos || { msg_err "Gagal mklabel"; pause_prompt; return; }
    parted -s "$target_disk" mkpart primary ext4 1MiB 100% || { msg_err "Gagal mkpart"; pause_prompt; return; }
    parted -s "$target_disk" set 1 boot on || { msg_err "Gagal set boot"; pause_prompt; return; }
    partprobe "$target_disk" 2>/dev/null || true
    udevadm settle 2>/dev/null || sleep 2

    msg_info "[2/7] Memformat $target_part dan mounting ke /mnt..."
    mkfs.ext4 -F -L root "$target_part" || { msg_err "Gagal mkfs.ext4"; pause_prompt; return; }
    mkdir -p /mnt
    mount "$target_part" /mnt || { msg_err "Gagal mount $target_part"; pause_prompt; return; }

    msg_info "[3/7] Menjalankan debootstrap Debian 12 (bookworm)..."
    debootstrap --include=openssh-server,ifupdown,isc-dhcp-client,curl,wget,ca-certificates,locales \
        bookworm /mnt "$debian_mirror" || { msg_err "debootstrap gagal"; umount -R /mnt 2>/dev/null || true; pause_prompt; return; }

    msg_info "[4/7] Menulis konfigurasi fstab (UUID), jaringan DHCP, dan DNS..."
    part_uuid=$(blkid -s UUID -o value "$target_part")
    cat > /mnt/etc/fstab <<EOF
UUID=$part_uuid / ext4 errors=remount-ro 0 1
EOF

    printf "%s\n" "$debian_host" > /mnt/etc/hostname
    cat > /mnt/etc/hosts <<EOF
127.0.0.1 localhost
127.0.1.1 $debian_host
EOF

    printf "nameserver 1.1.1.1\nnameserver 8.8.8.8\n" > /mnt/etc/resolv.conf

    cat > /mnt/etc/network/interfaces <<EOF
source /etc/network/interfaces.d/*

auto lo
iface lo inet loopback

auto eth0
iface eth0 inet dhcp
EOF

    msg_info "[5/7] Menginstal kernel Linux & GRUB MBR di chroot..."
    mount --bind /dev /mnt/dev
    mount --bind /dev/pts /mnt/dev/pts
    mount -t proc /proc /mnt/proc
    mount -t sysfs /sys /mnt/sys
    mount -t tmpfs tmpfs /mnt/run

    chroot /mnt /bin/bash -e <<CHROOT || { msg_err "Konfigurasi chroot gagal"; umount -R /mnt 2>/dev/null || true; pause_prompt; return; }
export DEBIAN_FRONTEND=noninteractive
apt-get update
apt-get install -y linux-image-amd64 grub-pc
echo "root:$root_pass" | chpasswd
sed -i 's/^#\?PermitRootLogin.*/PermitRootLogin yes/' /etc/ssh/sshd_config
sed -i 's/^#\?PasswordAuthentication.*/PasswordAuthentication yes/' /etc/ssh/sshd_config
sed -i 's/^GRUB_CMDLINE_LINUX_DEFAULT=.*/GRUB_CMDLINE_LINUX_DEFAULT="console=ttyS0,19200n8 net.ifnames=0"/' /etc/default/grub
sed -i 's/^#\?GRUB_TERMINAL=.*/GRUB_TERMINAL="console serial"/' /etc/default/grub
echo 'GRUB_SERIAL_COMMAND="serial --speed=19200 --unit=0 --word=8 --parity=no --stop=1"' >> /etc/default/grub
grub-install --target=i386-pc --recheck "$target_disk"
update-grub
CHROOT

    msg_info "[6/7] Menyalin skrip linud.sh ke disk permanen (/root/linud.sh & /usr/local/bin/linud)..."
    if [ -f "$0" ] && grep -q "LINUD_SCRIPT_MARKER" "$0" 2>/dev/null; then
        cp -f "$0" /mnt/root/linud.sh
    else
        curl -fsSL "$LINUD_REPO_RAW/linud.sh" -o /mnt/root/linud.sh || wget -qO /mnt/root/linud.sh "$LINUD_REPO_RAW/linud.sh" || true
    fi
    if [ -f /mnt/root/linud.sh ]; then
        chmod +x /mnt/root/linud.sh
        cp -f /mnt/root/linud.sh /mnt/usr/local/bin/linud
        chmod +x /mnt/usr/local/bin/linud
    fi

    msg_info "[7/7] Memverifikasi GRUB MBR dan melepas mount..."
    disk_short=${target_disk##/dev/}
    if ! check_grub_mbr "$disk_short"; then
        msg_err "GRUB MBR tidak terdeteksi pada $target_disk!"
        umount -R /mnt 2>/dev/null || true
        pause_prompt
        return
    fi

    umount -R /mnt
    sync

    show_done_banner \
        "TAHAP RESCUE MODE SELESAI (GRUB_MBR_OK)" \
        "Disk siap : $target_disk -> $target_part (MBR + Debian 12 + GRUB)" \
        "Skrip     : Tersimpan di /root/linud.sh (perintah cepat: 'linud')" \
        "Langkah   : Reboot biasa di panel Linode (keluar dari Rescue Mode)" \
        "Setelahnya: Login SSH lalu jalankan 'linud' untuk install OS!"
    pause_prompt
}

# === HELPER PILIH BAHASA WINDOWS ===
select_windows_lang() {
    printf "\n%sPilih Bahasa Windows (--lang):%s\n" "$C_BOLD" "$C_RESET"
    printf "  1) en-us  (English - United States) [Default]\n"
    printf "  2) en-gb  (English - International)\n"
    printf "  3) ja-jp  (Japanese)\n"
    printf "  4) zh-cn  (Chinese Simplified)\n"
    printf "  5) zh-tw  (Chinese Traditional)\n"
    printf "  6) de-de  (German)\n"
    printf "  7) fr-fr  (French)\n"
    printf "  8) es-es  (Spanish)\n"
    printf "  9) ko-kr  (Korean)\n"
    printf " 10) ru-ru  (Russian)\n"
    printf " 11) Input kode bahasa lain secara manual (mis: pt-br, nl-nl, ar-sa)\n"
    printf "Pilihan [1]: "
    read -r lang_opt
    case "$lang_opt" in
        ""|1) WIN_LANG="en-us" ;;
        2) WIN_LANG="en-gb" ;;
        3) WIN_LANG="ja-jp" ;;
        4) WIN_LANG="zh-cn" ;;
        5) WIN_LANG="zh-tw" ;;
        6) WIN_LANG="de-de" ;;
        7) WIN_LANG="fr-fr" ;;
        8) WIN_LANG="es-es" ;;
        9) WIN_LANG="ko-kr" ;;
        10) WIN_LANG="ru-ru" ;;
        11)
            printf "Masukkan kode bahasa (format xx-xx): "
            read -r WIN_LANG
            [ -z "$WIN_LANG" ] && WIN_LANG="en-us"
            ;;
        *) WIN_LANG="en-us" ;;
    esac
}

# === HELPER RUN REINSTALL.SH UNTUK WINDOWS ===
run_windows_install() {
    win_image="$1"
    custom_iso="${2:-}"

    if [ -z "$custom_iso" ]; then
        select_windows_lang
    else
        WIN_LANG=""
    fi

    printf "Username Windows [administrator]: "
    read -r win_user
    [ -z "$win_user" ] && win_user="administrator"

    printf "Password Administrator Windows (kosong = random dari skrip): "
    read -r win_pass

    printf "Port RDP [3389]: "
    read -r rdp_port
    [ -z "$rdp_port" ] && rdp_port="3389"

    printf "Port SSH sementara selama instalasi [22]: "
    read -r ssh_port
    [ -z "$ssh_port" ] && ssh_port="22"

    allow_ping="1"
    printf "Izinkan Ping (ICMP) di Windows Firewall? [Y/n]: "
    read -r ping_ans
    case "$ping_ans" in
        n|N|no|NO) allow_ping="0" ;;
    esac

    printf "\n%s=== RINGKASAN INSTALASI WINDOWS ===%s\n" "$C_CYAN" "$C_RESET"
    printf "  Edisi (--image-name) : %s\n" "$win_image"
    [ -n "$custom_iso" ] && printf "  ISO (--iso)          : %s\n" "$custom_iso"
    [ -n "$WIN_LANG" ] && printf "  Bahasa (--lang)      : %s\n" "$WIN_LANG"
    printf "  Username             : %s\n" "$win_user"
    if [ -n "$win_pass" ]; then
        printf "  Password             : %s\n" "$win_pass"
    else
        printf "  Password             : (Otomatis acak oleh reinstall.sh)\n"
    fi
    printf "  RDP Port             : %s\n" "$rdp_port"
    printf "  SSH Monitor Port     : %s\n" "$ssh_port"
    printf "  Allow Ping           : %s\n\n" "$allow_ping"

    msg_warn "PERINGATAN: Reboot setelah ini akan MENGHAPUS SELURUH DATA di disk utama!"
    confirm_yes "Download reinstall.sh dan jalankan persiapan instalasi sekarang?" || return

    ensure_reinstall_deps || return

    cd /root || return
    msg_info "Mengunduh reinstall.sh terbaru dari bin456789/reinstall..."
    curl -fsSLO "$REINSTALL_SH_URL" || { msg_err "Gagal mengunduh reinstall.sh"; pause_prompt; return; }

    if is_intel_e1000_nic; then
        msg_info "Terdeteksi NIC Intel e1000 (0x8086:0x100e). Menerapkan auto-patch agar tidak gagal scrape Intel..."
        patch_reinstall_intel_nic /root/reinstall.sh
    elif grep -iq 8086 /sys/class/net/e*/device/vendor 2>/dev/null; then
        if confirm_yes "Terdeteksi NIC Intel (8086). Terapkan patch skip download driver Intel (hindari error scrape)?"; then
            patch_reinstall_intel_nic /root/reinstall.sh
        fi
    fi

    # Bangun argumen dengan aman tanpa eval
    set -- reinstall.sh windows --image-name "$win_image" --username "$win_user" --rdp-port "$rdp_port" --ssh-port "$ssh_port"
    [ -n "$custom_iso" ] && set -- "$@" --iso "$custom_iso"
    [ -n "$WIN_LANG" ] && set -- "$@" --lang "$WIN_LANG"
    [ -n "$win_pass" ] && set -- "$@" --password "$win_pass"
    [ "$allow_ping" = "1" ] && set -- "$@" --allow-ping

    if bash "$@"; then
        cur_ip=$(get_primary_ip | cut -d/ -f1)
        [ -z "$cur_ip" ] && cur_ip="<IP_VPS>"
        show_done_banner \
            "PERSIAPAN INSTALASI WINDOWS SELESAI" \
            "Target OS : $win_image" \
            "RDP Nanti : $cur_ip:$rdp_port (User: $win_user)" \
            "Catatan   : Jika di Alpine nanti kena error INTEL NIC, jalankan 'linud'!" \
            "Lanjut    : Reboot untuk mulai install (atau 'bash reinstall.sh reset')"
        if confirm_yes "Reboot VPS sekarang untuk memulai instalasi Windows?"; then
            reboot
        fi
    else
        msg_err "reinstall.sh berhenti dengan error. Periksa pesan di atas."
    fi
    pause_prompt
}

# === HELPER RUN REINSTALL.SH UNTUK LINUX ===
run_linux_install() {
    distro="$1"
    ver="${2:-}"
    extra_flag="${3:-}"

    printf "Username Linux [root]: "
    read -r lx_user
    [ -z "$lx_user" ] && lx_user="root"

    printf "Password Linux (kosong = random / pakai SSH key): "
    read -r lx_pass

    printf "SSH Public Key (opsional, kosongkan jika pakai password): "
    read -r lx_key

    printf "Port SSH [22]: "
    read -r lx_port
    [ -z "$lx_port" ] && lx_port="22"

    printf "\n%s=== RINGKASAN INSTALASI LINUX ===%s\n" "$C_CYAN" "$C_RESET"
    printf "  Distro   : %s %s %s\n" "$distro" "$ver" "$extra_flag"
    printf "  Username : %s\n" "$lx_user"
    printf "  SSH Port : %s\n\n" "$lx_port"

    msg_warn "PERINGATAN: Reboot setelah ini akan MENGHAPUS SELURUH DATA di disk utama!"
    confirm_yes "Download reinstall.sh dan jalankan persiapan instalasi sekarang?" || return

    ensure_reinstall_deps || return

    cd /root || return
    msg_info "Mengunduh reinstall.sh terbaru dari bin456789/reinstall..."
    curl -fsSLO "$REINSTALL_SH_URL" || { msg_err "Gagal mengunduh reinstall.sh"; pause_prompt; return; }

    set -- reinstall.sh "$distro"
    [ -n "$ver" ] && set -- "$@" "$ver"
    [ -n "$extra_flag" ] && set -- "$@" "$extra_flag"
    set -- "$@" --username "$lx_user" --ssh-port "$lx_port"
    [ -n "$lx_pass" ] && set -- "$@" --password "$lx_pass"
    [ -n "$lx_key" ] && set -- "$@" --ssh-key "$lx_key"

    if bash "$@"; then
        cur_ip=$(get_primary_ip | cut -d/ -f1)
        [ -z "$cur_ip" ] && cur_ip="<IP_VPS>"
        show_done_banner \
            "PERSIAPAN INSTALASI LINUX SELESAI" \
            "Target OS : $distro $ver $extra_flag" \
            "SSH Nanti : ssh $lx_user@$cur_ip -p $lx_port" \
            "Batal     : bash reinstall.sh reset (sebelum reboot)"
        if confirm_yes "Reboot VPS sekarang untuk memulai instalasi?"; then
            reboot
        fi
    else
        msg_err "reinstall.sh berhenti dengan error."
    fi
    pause_prompt
}

ensure_reinstall_deps() {
    if ! command -v curl >/dev/null 2>&1 || ! command -v bash >/dev/null 2>&1; then
        msg_info "Menginstal curl dan bash..."
        if command -v apt-get >/dev/null 2>&1; then
            apt-get update && apt-get install -y curl bash
        elif command -v apk >/dev/null 2>&1; then
            apk add curl bash
        elif command -v dnf >/dev/null 2>&1; then
            dnf install -y curl bash
        elif command -v yum >/dev/null 2>&1; then
            yum install -y curl bash
        else
            msg_err "Harap instal 'curl' dan 'bash' terlebih dahulu."
            pause_prompt
            return 1
        fi
    fi

    if [ ! -d /sys/firmware/efi ]; then
        rdev=$(get_root_disk)
        if [ -n "$rdev" ] && ! check_grub_mbr "$rdev"; then
            msg_warn "GRUB MBR tidak terdeteksi di /dev/$rdev! Pada Linode Direct Disk, ini akan gagal."
            confirm_yes "Tetap lanjutkan menjalankan reinstall.sh?" || return 1
        fi
    fi
    return 0
}

# === SUBMENU PILIHAN OS ===
submenu_windows_11() {
    printf "\n%s=== PILIH EDISI WINDOWS 11 ===%s\n" "$C_CYAN" "$C_RESET"
    printf "  1) Windows 11 Pro (Direkomendasikan)\n"
    printf "  2) Windows 11 Enterprise LTSC 2024 (Ringan, tanpa bloatware)\n"
    printf "  3) Windows 11 IoT Enterprise LTSC 2024\n"
    printf "  4) Windows 11 Home\n"
    printf "  5) Windows 11 Home Single Language\n"
    printf "  6) Windows 11 Pro for Workstations\n"
    printf "  7) Windows 11 Pro Education\n"
    printf "  8) Windows 11 Education\n"
    printf "  9) Windows 11 Enterprise\n"
    printf " 10) Windows 11 IoT Enterprise\n"
    printf "  0) Kembali\n"
    printf "Pilihan: "
    read -r ch
    case "$ch" in
        1) run_windows_install "Windows 11 Pro" ;;
        2) run_windows_install "Windows 11 Enterprise LTSC 2024" ;;
        3) run_windows_install "Windows 11 IoT Enterprise LTSC 2024" ;;
        4) run_windows_install "Windows 11 Home" ;;
        5) run_windows_install "Windows 11 Home Single Language" ;;
        6) run_windows_install "Windows 11 Pro for Workstations" ;;
        7) run_windows_install "Windows 11 Pro Education" ;;
        8) run_windows_install "Windows 11 Education" ;;
        9) run_windows_install "Windows 11 Enterprise" ;;
        10) run_windows_install "Windows 11 IoT Enterprise" ;;
        0|"") return ;;
        *) msg_err "Pilihan tidak valid." ; pause_prompt ;;
    esac
}

submenu_windows_10() {
    printf "\n%s=== PILIH EDISI WINDOWS 10 ===%s\n" "$C_CYAN" "$C_RESET"
    printf "  1) Windows 10 Pro\n"
    printf "  2) Windows 10 Enterprise LTSC 2021 (Stabil & ringan)\n"
    printf "  3) Windows 10 IoT Enterprise LTSC 2021\n"
    printf "  4) Windows 10 Enterprise LTSC 2019\n"
    printf "  5) Windows 10 Enterprise 2016 LTSB\n"
    printf "  6) Windows 10 Enterprise 2015 LTSB\n"
    printf "  7) Windows 10 Home\n"
    printf "  8) Windows 10 Home Single Language\n"
    printf "  9) Windows 10 Pro for Workstations\n"
    printf " 10) Windows 10 Pro Education\n"
    printf " 11) Windows 10 Education\n"
    printf " 12) Windows 10 Enterprise\n"
    printf "  0) Kembali\n"
    printf "Pilihan: "
    read -r ch
    case "$ch" in
        1) run_windows_install "Windows 10 Pro" ;;
        2) run_windows_install "Windows 10 Enterprise LTSC 2021" ;;
        3) run_windows_install "Windows 10 IoT Enterprise LTSC 2021" ;;
        4) run_windows_install "Windows 10 Enterprise LTSC 2019" ;;
        5) run_windows_install "Windows 10 Enterprise 2016 LTSB" ;;
        6) run_windows_install "Windows 10 Enterprise 2015 LTSB" ;;
        7) run_windows_install "Windows 10 Home" ;;
        8) run_windows_install "Windows 10 Home Single Language" ;;
        9) run_windows_install "Windows 10 Pro for Workstations" ;;
        10) run_windows_install "Windows 10 Pro Education" ;;
        11) run_windows_install "Windows 10 Education" ;;
        12) run_windows_install "Windows 10 Enterprise" ;;
        0|"") return ;;
        *) msg_err "Pilihan tidak valid." ; pause_prompt ;;
    esac
}

submenu_windows_server() {
    printf "\n%s=== PILIH EDISI WINDOWS SERVER ===%s\n" "$C_CYAN" "$C_RESET"
    printf "  1) Windows Server 2025 Standard (Desktop Experience)\n"
    printf "  2) Windows Server 2025 Datacenter (Desktop Experience)\n"
    printf "  3) Windows Server 2022 Standard (Desktop Experience)\n"
    printf "  4) Windows Server 2022 Datacenter (Desktop Experience)\n"
    printf "  5) Windows Server 2019 Standard (Desktop Experience)\n"
    printf "  6) Windows Server 2019 Datacenter (Desktop Experience)\n"
    printf "  7) Windows Server 2016 Standard (Desktop Experience)\n"
    printf "  8) Windows Server 2016 Datacenter (Desktop Experience)\n"
    printf "  9) Windows Server 2012 R2 Standard (Desktop Experience)\n"
    printf " 10) Windows Server 2012 R2 Datacenter (Desktop Experience)\n"
    printf " 11) Windows Server 2012 Standard\n"
    printf " 12) Windows Server 2008 R2 Standard\n"
    printf " 13) Windows Server 2025 Standard Core (Tanpa GUI)\n"
    printf " 14) Windows Server 2022 Standard Core (Tanpa GUI)\n"
    printf "  0) Kembali\n"
    printf "Pilihan: "
    read -r ch
    case "$ch" in
        1) run_windows_install "Windows Server 2025 ServerStandard" ;;
        2) run_windows_install "Windows Server 2025 ServerDatacenter" ;;
        3) run_windows_install "Windows Server 2022 ServerStandard" ;;
        4) run_windows_install "Windows Server 2022 ServerDatacenter" ;;
        5) run_windows_install "Windows Server 2019 ServerStandard" ;;
        6) run_windows_install "Windows Server 2019 ServerDatacenter" ;;
        7) run_windows_install "Windows Server 2016 ServerStandard" ;;
        8) run_windows_install "Windows Server 2016 ServerDatacenter" ;;
        9) run_windows_install "Windows Server 2012 R2 ServerStandard" ;;
        10) run_windows_install "Windows Server 2012 R2 ServerDatacenter" ;;
        11) run_windows_install "Windows Server 2012 ServerStandard" ;;
        12) run_windows_install "Windows Server 2008 R2 ServerStandard" ;;
        13) run_windows_install "Windows Server 2025 ServerStandardCore" ;;
        14) run_windows_install "Windows Server 2022 ServerStandardCore" ;;
        0|"") return ;;
        *) msg_err "Pilihan tidak valid." ; pause_prompt ;;
    esac
}

submenu_windows_legacy() {
    printf "\n%s=== PILIH EDISI WINDOWS 7 / 8 / 8.1 ===%s\n" "$C_CYAN" "$C_RESET"
    printf "  1) Windows 8.1 Pro\n"
    printf "  2) Windows 8.1 Enterprise\n"
    printf "  3) Windows 8 Pro\n"
    printf "  4) Windows 7 Ultimate\n"
    printf "  5) Windows 7 Professional\n"
    printf "  6) Windows 7 Enterprise\n"
    printf "  7) Windows 7 HomePremium\n"
    printf "  0) Kembali\n"
    printf "Pilihan: "
    read -r ch
    case "$ch" in
        1) run_windows_install "Windows 8.1 Pro" ;;
        2) run_windows_install "Windows 8.1 Enterprise" ;;
        3) run_windows_install "Windows 8 Pro" ;;
        4) run_windows_install "Windows 7 Ultimate" ;;
        5) run_windows_install "Windows 7 Professional" ;;
        6) run_windows_install "Windows 7 Enterprise" ;;
        7) run_windows_install "Windows 7 HomePremium" ;;
        0|"") return ;;
        *) msg_err "Pilihan tidak valid." ; pause_prompt ;;
    esac
}

submenu_linux_popular() {
    printf "\n%s=== PILIH DISTRO LINUX POPULER ===%s\n" "$C_CYAN" "$C_RESET"
    printf "  1) Debian 13 (Trixie)         2) Debian 12 (Bookworm)\n"
    printf "  3) Debian 11 (Bullseye)       4) Debian 10 (Buster)\n"
    printf "  5) Ubuntu 26.04 LTS           6) Ubuntu 24.04 LTS\n"
    printf "  7) Ubuntu 22.04 LTS           8) Ubuntu 20.04 LTS\n"
    printf "  9) Ubuntu 24.04 (--minimal)  10) Alpine 3.25\n"
    printf " 11) Alpine 3.24               12) Rocky Linux 10\n"
    printf " 13) Rocky Linux 9             14) AlmaLinux 10\n"
    printf " 15) AlmaLinux 9               16) CentOS Stream 10\n"
    printf " 17) CentOS Stream 9           18) Fedora 45\n"
    printf " 19) Fedora 44                 20) Oracle Linux 10\n"
    printf " 21) Oracle Linux 9\n"
    printf "  0) Kembali\n"
    printf "Pilihan: "
    read -r ch
    case "$ch" in
        1) run_linux_install debian 13 ;;
        2) run_linux_install debian 12 ;;
        3) run_linux_install debian 11 ;;
        4) run_linux_install debian 10 ;;
        5) run_linux_install ubuntu 26.04 ;;
        6) run_linux_install ubuntu 24.04 ;;
        7) run_linux_install ubuntu 22.04 ;;
        8) run_linux_install ubuntu 20.04 ;;
        9) run_linux_install ubuntu 24.04 --minimal ;;
        10) run_linux_install alpine 3.25 ;;
        11) run_linux_install alpine 3.24 ;;
        12) run_linux_install rocky 10 ;;
        13) run_linux_install rocky 9 ;;
        14) run_linux_install almalinux 10 ;;
        15) run_linux_install almalinux 9 ;;
        16) run_linux_install centos 10 ;;
        17) run_linux_install centos 9 ;;
        18) run_linux_install fedora 45 ;;
        19) run_linux_install fedora 44 ;;
        20) run_linux_install oracle 10 ;;
        21) run_linux_install oracle 9 ;;
        0|"") return ;;
        *) msg_err "Pilihan tidak valid." ; pause_prompt ;;
    esac
}

submenu_linux_other() {
    printf "\n%s=== PILIH DISTRO LINUX LAINNYA & MODE KHUSUS ===%s\n" "$C_CYAN" "$C_RESET"
    printf "  1) Arch Linux                 2) Kali Linux (Rolling)\n"
    printf "  3) Kali (Last-Snapshot)       4) openSUSE Tumbleweed\n"
    printf "  5) openSUSE Leap 16.1         6) openSUSE Leap 16.0\n"
    printf "  7) Gentoo                     8) NixOS 26.11\n"
    printf "  9) openEuler 26.09           10) openEuler 24.03\n"
    printf " 11) Anolis 23                 12) OpenCloudOS 23\n"
    printf " 13) AOSC OS                   14) fnOS 1\n"
    printf " 15) FygoOS 1                  16) netboot.xyz (VNC/Glish)\n"
    printf " 17) Talos Maintenance Mode\n"
    printf "  0) Kembali\n"
    printf "Pilihan: "
    read -r ch
    case "$ch" in
        1) run_linux_install arch ;;
        2) run_linux_install kali rolling ;;
        3) run_linux_install kali last-snapshot ;;
        4) run_linux_install opensuse tumbleweed ;;
        5) run_linux_install opensuse 16.1 ;;
        6) run_linux_install opensuse 16.0 ;;
        7) run_linux_install gentoo ;;
        8) run_linux_install nixos 26.11 ;;
        9) run_linux_install openeuler 26.09 ;;
        10) run_linux_install openeuler 24.03 ;;
        11) run_linux_install anolis 23 ;;
        12) run_linux_install opencloudos 23 ;;
        13) run_linux_install aosc ;;
        14) run_linux_install fnos 1 ;;
        15) run_linux_install fygoos 1 ;;
        16) run_linux_install netboot.xyz ;;
        17) run_linux_install talos ;;
        0|"") return ;;
        *) msg_err "Pilihan tidak valid." ; pause_prompt ;;
    esac
}

submenu_custom_dd() {
    printf "\n%s=== INSTALL CUSTOM DD IMAGE (RAW/VHD/.GZ/.XZ/.ZST) ===%s\n" "$C_CYAN" "$C_RESET"
    printf "URL / Magnet Image (--img): "
    read -r dd_img
    if [ -z "$dd_img" ]; then
        msg_err "URL image tidak boleh kosong."
        pause_prompt
        return
    fi

    printf "Apakah image DD ini adalah Windows? [y/N]: "
    read -r is_win_dd
    rdp_port=""
    allow_ping="0"
    if [ "$is_win_dd" = "y" ] || [ "$is_win_dd" = "Y" ]; then
        printf "Port RDP [3389]: "
        read -r rdp_port
        [ -z "$rdp_port" ] && rdp_port="3389"
        printf "Izinkan Ping Firewall? [Y/n]: "
        read -r p_ans
        [ "$p_ans" != "n" ] && [ "$p_ans" != "N" ] && allow_ping="1"
    fi

    printf "Password SSH sementara selama DD (kosong = random): "
    read -r dd_pass

    confirm_yes "Unduh reinstall.sh dan siapkan DD image sekarang?" || return
    ensure_reinstall_deps || return

    cd /root || return
    curl -fsSLO "$REINSTALL_SH_URL" || { msg_err "Gagal unduh reinstall.sh"; pause_prompt; return; }

    set -- reinstall.sh dd --img "$dd_img"
    [ -n "$dd_pass" ] && set -- "$@" --password "$dd_pass"
    [ -n "$rdp_port" ] && set -- "$@" --rdp-port "$rdp_port"
    [ "$allow_ping" = "1" ] && set -- "$@" --allow-ping

    if bash "$@"; then
        show_done_banner \
            "PERSIAPAN DD IMAGE SELESAI" \
            "Source : $dd_img" \
            "Lanjut : Jalankan 'reboot' untuk mulai DD"
        if confirm_yes "Reboot VPS sekarang?"; then
            reboot
        fi
    else
        msg_err "reinstall.sh gagal."
    fi
    pause_prompt
}

# === MENU 4: INSTALL OS VIA REINSTALL.SH ===
action_install_os() {
    require_root || { pause_prompt; return; }
    if [ "$ENV_MODE" = "RESCUE_MODE" ]; then
        msg_err "Anda masih berada di Rescue Mode! Jalankan Menu 3 dulu lalu Reboot ke Debian Normal."
        pause_prompt
        return
    fi
    if [ "$ENV_MODE" = "ALPINE_INSTALLER" ]; then
        msg_warn "Anda berada di Alpine Installer. Gunakan Menu 6 jika terjadi error pada /trans.sh."
        pause_prompt
        return
    fi

    while true; do
        printf "\n%s=== PILIH KATEGORI OS (bin456789/reinstall) ===%s\n" "$C_CYAN" "$C_RESET"
        printf "  1) Windows 11      (Pro, Enterprise LTSC 2024, Home, Education, dll.)\n"
        printf "  2) Windows 10      (Pro, LTSC 2021/2019, LTSB, Home, Education, dll.)\n"
        printf "  3) Windows Server  (2025, 2022, 2019, 2016, 2012 R2, 2008 R2)\n"
        printf "  4) Windows Legacy  (Windows 8.1 / 8 / 7)\n"
        printf "  5) Linux Populer   (Debian, Ubuntu, Alpine, Rocky, Alma, CentOS, Fedora, Oracle)\n"
        printf "  6) Linux Lainnya   (Arch, Kali, openSUSE, Gentoo, NixOS, openEuler, fnOS, dll.)\n"
        printf "  7) Custom Windows ISO (Masukkan link .iso / magnet sendiri)\n"
        printf "  8) Custom DD RAW / VHD Image\n"
        printf "  0) Kembali ke Menu Utama\n"
        printf "Pilihan: "
        read -r cat_choice
        case "$cat_choice" in
            1) submenu_windows_11 ;;
            2) submenu_windows_10 ;;
            3) submenu_windows_server ;;
            4) submenu_windows_legacy ;;
            5) submenu_linux_popular ;;
            6) submenu_linux_other ;;
            7)
                printf "Masukkan URL/Magnet ISO Windows: "
                read -r c_iso
                printf "Masukkan --image-name (mis: Windows 11 Pro): "
                read -r c_name
                if [ -n "$c_iso" ] && [ -n "$c_name" ]; then
                    run_windows_install "$c_name" "$c_iso"
                else
                    msg_err "URL ISO dan Image Name wajib diisi."
                    pause_prompt
                fi
                ;;
            8) submenu_custom_dd ;;
            0|"") return ;;
            *) msg_err "Pilihan tidak valid." ; pause_prompt ;;
        esac
    done
}

# === MENU 5: BATALKAN REINSTALL ===
action_reset_reinstall() {
    require_root || { pause_prompt; return; }
    if [ -f /root/reinstall.sh ]; then
        bash /root/reinstall.sh reset
        msg_ok "Persiapan reinstall dibatalkan."
    elif [ -f ./reinstall.sh ]; then
        bash ./reinstall.sh reset
        msg_ok "Persiapan reinstall dibatalkan."
    else
        msg_warn "File reinstall.sh tidak ditemukan di /root atau direktori saat ini."
    fi
    pause_prompt
}

# === MENU 6: FIX INTEL NIC DI ALPINE INSTALLER ===
action_fix_alpine_intel_nic() {
    printf "\n%s=== PERBAIKI ERROR 'ADD DRIVERS: INTEL NIC' (/trans.sh) ===%s\n\n" "$C_CYAN" "$C_RESET"
    if [ ! -f /trans.sh ]; then
        msg_err "File /trans.sh tidak ditemukan. Menu ini khusus untuk lingkungan Alpine Installer."
        pause_prompt
        return
    fi

    sudo_prefix=""
    if [ "$(id -u)" -ne 0 ]; then
        if command -v sudo >/dev/null 2>&1; then
            sudo_prefix="sudo -n "
        elif command -v doas >/dev/null 2>&1; then
            sudo_prefix="doas "
        else
            msg_err "Tidak punya akses root maupun sudo/doas."
            pause_prompt
            return
        fi
    fi

    if [ -f /iso/sources/install.wim ] && command -v wimlib-imagex >/dev/null 2>&1; then
        msg_info "Mengecek driver Intel PRO/1000 bawaan di install.wim..."
        wimlib-imagex dir /iso/sources/install.wim 1 --path=/Windows/System32/DriverStore/FileRepository 2>/dev/null | grep -i "nete1g3e" || true
    fi

    msg_info "Mem-patch pemanggilan add_driver_intel_nic di /trans.sh..."
    ${sudo_prefix}sed -i 's/^[[:space:]]*add_driver_intel_nic$/            : # skip add_driver_intel_nic/' /trans.sh || {
        msg_err "Gagal mem-patch /trans.sh"
        pause_prompt
        return
    }

    grep -n -C 2 "add_driver_intel_nic" /trans.sh || true
    msg_ok "Patch selesai! Menjalankan ulang /trans.sh..."
    if confirm_yes "Jalankan ulang /trans.sh sekarang?"; then
        exec ${sudo_prefix}/trans.sh
    fi
    pause_prompt
}

# === MENU 7: REBOOT ===
action_reboot() {
    if confirm_yes "Yakin ingin reboot VPS sekarang?"; then
        if [ "$(id -u)" -eq 0 ]; then
            reboot
        elif command -v sudo >/dev/null 2>&1; then
            sudo -n reboot
        else
            msg_err "Butuh akses root untuk reboot."
        fi
    fi
}

# === MAIN LOOP ===
while true; do
    show_header
    printf "%sPilih Menu:%s\n" "$C_BOLD" "$C_RESET"
    printf "  %s1)%s Cek Disk, Jaringan & Status GRUB MBR\n" "$C_CYAN" "$C_RESET"
    printf "  %s2)%s [Rescue Mode] Aktifkan SSH & Password Root\n" "$C_YELLOW" "$C_RESET"
    printf "  %s3)%s [Rescue Mode] Siapkan Partisi MBR + Debian 12 + GRUB (Otomatis)\n" "$C_YELLOW" "$C_RESET"
    printf "  %s4)%s [Mode Biasa]  Install OS via bin456789/reinstall (Windows & Linux)\n" "$C_GREEN" "$C_RESET"
    printf "  %s5)%s [Mode Biasa]  Batalkan Reinstall (reinstall.sh reset)\n" "$C_GREEN" "$C_RESET"
    printf "  %s6)%s [Alpine]      Fix Error INTEL NIC & Jalankan Ulang /trans.sh\n" "$C_BLUE" "$C_RESET"
    printf "  %s7)%s Reboot VPS Sekarang\n" "$C_WHITE" "$C_RESET"
    printf "  %s0)%s Keluar\n" "$C_DIM" "$C_RESET"
    hr
    printf "Masukkan pilihan [0-7]: "
    read -r main_choice

    case "$main_choice" in
        1) action_check_system ;;
        2) action_rescue_ssh ;;
        3) action_rescue_prepare_debian ;;
        4) action_install_os ;;
        5) action_reset_reinstall ;;
        6) action_fix_alpine_intel_nic ;;
        7) action_reboot ;;
        0) printf "Sampai jumpa!\n"; exit 0 ;;
        *) msg_err "Pilihan tidak valid." ; sleep 1 ;;
    esac
done
