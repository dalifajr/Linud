# Panduan Lengkap Install Windows di VPS Linode (via `bin456789/reinstall`)

Dokumentasi lengkap langkah demi langkah untuk menginstal **Windows 11 Pro** (atau versi Windows lainnya) di VPS **Linode / Akamai Connected Cloud** menggunakan skrip [`bin456789/reinstall`](https://github.com/bin456789/reinstall).

> **Peringatan:** Seluruh proses ini akan **menghapus seluruh isi disk VPS**. Pastikan Anda sudah mem-backup semua data penting sebelum memulai.

---

## Daftar Isi

- [Cara Cepat (Pakai Script CLI Otomatis `linud.sh`)](#cara-cepat-pakai-script-cli-otomatis-linudsh)
- [Otomatisasi Penuh via StackScript + Linode API v4 (`scripts/linud-api.sh`)](#otomatisasi-penuh-via-stackscript--linode-api-v4-scriptslinud-apish)
- [Mengapa File dari Rescue Mode Bisa Dipakai di Mode Biasa?](#mengapa-file-dari-rescue-mode-bisa-dipakai-di-mode-biasa)
- [Mengapa Tidak Bisa Langsung Menjalankan `reinstall.sh` di Linode?](#mengapa-tidak-bisa-langsung-menjalankan-reinstallsh-di-linode)
- [Prasyarat](#prasyarat)
- [Tahap 1: Konfigurasi Disk & Profile di Panel Linode](#tahap-1-konfigurasi-disk--profile-di-panel-linode)
- [Tahap 2: Masuk Rescue Mode & Aktifkan SSH](#tahap-2-masuk-rescue-mode--aktifkan-ssh)
- [Tahap 3: Buat Partisi MBR + Debian Minimal + GRUB (di Rescue Mode)](#tahap-3-buat-partisi-mbr--debian-minimal--grub-di-rescue-mode)
- [Tahap 4: Keluar dari Rescue Mode (Boot `Direct Disk`)](#tahap-4-keluar-dari-rescue-mode-boot-direct-disk)
- [Tahap 5: Jalankan `bin456789/reinstall` (di VPS Debian Biasa)](#tahap-5-jalankan-bin456789reinstall-di-vps-debian-biasa)
- [Tahap 6: Mengatasi Error `ADD DRIVERS: INTEL NIC` di Alpine Installer](#tahap-6-mengatasi-error-add-drivers-intel-nic-di-alpine-installer)
- [Tahap 7: Pantau Windows Setup (Glish) & Login RDP](#tahap-7-pantau-windows-setup-glish--login-rdp)
- [Struktur File Proyek](#struktur-file-proyek)
- [Troubleshooting Singkat](#troubleshooting-singkat)

---

## Cara Cepat (Pakai Script CLI Otomatis `linud.sh`)

Repositori ini menyediakan satu skrip CLI interaktif **[`linud.sh`](linud.sh)** yang otomatis mendeteksi lingkungan Anda (**Rescue Mode**, **Linux Normal**, atau **Alpine Installer**) dan menyediakan menu untuk seluruh proses dari awal sampai akhir — termasuk pilihan puluhan edisi **Windows** (Windows 11, 10, Server 2008 R2–2025, 8.1/8/7, Custom ISO) dan **Linux** (Debian, Ubuntu, Alpine, Rocky, Alma, CentOS, Fedora, Arch, Kali, openSUSE, dll.).

Setelah selesai [Tahap 1](#tahap-1-konfigurasi-disk--profile-di-panel-linode) dan masuk **Rescue Mode** ([Tahap 2](#tahap-2-masuk-rescue-mode--aktifkan-ssh)), cukup jalankan:

```sh
curl -fsSLO https://raw.githubusercontent.com/dalifajr/Linud/main/linud.sh
sh linud.sh
```

Alur pemakaiannya menggunakan skrip yang sama:
1. **Di Rescue Mode:** pilih **Menu 3** (`Siapkan Partisi MBR + Debian 12 + GRUB`). Skrip otomatis mendeteksi disk yang terpasang (`/dev/sdb` atau `/dev/sdc`), mempartisi disk tersebut, menginstal Debian 12 + GRUB MBR, sekaligus **menyalin dirinya sendiri ke `/root/linud.sh` dan `/usr/local/bin/linud`** di dalam disk permanen sebelum unmount.
2. **Reboot keluar dari Rescue Mode (`Direct Disk`):** login SSH ke Debian baru, lalu cukup ketik **`linud`** (tanpa perlu download ulang!) dan pilih **Menu 4** untuk memilih OS (Windows 11 / 10 / Server / Linux). Skrip juga **otomatis mem-patch `reinstall.sh`** apabila terdeteksi NIC Intel `e1000` (`0x8086:0x100e`) sehingga tidak akan berhenti error di Alpine Installer.
3. *(Cadangan jika pernah menjalankan `reinstall.sh` manual tanpa `linud` dan kena error `INTEL NIC` di Alpine Installer)*: login SSH/Weblish sebagai `administrator`, jalankan `wget -O linud.sh https://raw.githubusercontent.com/dalifajr/Linud/main/linud.sh && sh linud.sh`, lalu pilih **Menu 6**.

---

## Otomatisasi Penuh via StackScript + Linode API v4 (`scripts/linud-api.sh`)

Jika Anda memiliki **Linode Personal Access Token** (scope **Linodes: Read/Write** dan **StackScripts: Read/Write**), Anda dapat menjalankan [`scripts/linud-api.sh`](scripts/linud-api.sh) dari komputer lokal (Linux / macOS / WSL / Git Bash) untuk memasang Windows **dalam 1 perintah tanpa membuka Weblish/LISH dan tanpa Rescue Mode manual**.

### Cara Kerja Mode Zero-LISH Dual-Disk + StackScript (`deploy` / `create`)
1. **Sinkronisasi StackScript (`stackscript-sync`):** mengunggah [`scripts/stackscript-bootstrap.sh`](scripts/stackscript-bootstrap.sh) (lengkap dengan UDF) sebagai StackScript privat di akun Linode Anda.
2. **Bootstrap Dual-Disk Otomatis:** API membuat **Disk A** (`linode/debian12` ~4 GiB + StackScript UDF) dan **Disk B** (`raw`). Saat Disk A menyala, StackScript otomatis membangun partisi MBR + Debian 12 + GRUB + `linud-stage2.service` (dengan auto-patch Intel NIC `e1000`) ke Disk B lalu `poweroff`.
3. **Cleanup & Ekspansi 100% Kapasitas:** begitu API mendeteksi VPS `offline`, `linud-api.sh` otomatis **menghapus Disk A sementara** dan **memperluas Disk B (`raw`) ke 100% kapasitas `specs.disk`**, lalu mem-boot ke profile `Direct Disk`.
4. **Stage 2 → Alpine → Auto Power On (`watch-boot`):** `linud-stage2.service` otomatis menjalankan `reinstall.sh` yang sudah di-patch lalu reboot ke Alpine Installer. Begitu Alpine selesai dan instance berhenti di `offline`, `linud-api.sh` otomatis memicu **Power On** ke Windows Setup.

> **Keamanan Kredensial:** `LINODE_TOKEN` **tidak pernah** dikirim ke VPS atau disimpan di UDF; token tetap berada di PC lokal Anda. Disk A dihapus segera setelah Stage 1 selesai, dan file `/root/.linud-stage2.env` di Disk B dihapus sebelum reboot ke Alpine.

### Contoh Penggunaan `linud-api.sh` (Linux/macOS/Git Bash) & `linud-api.ps1` (Windows PowerShell)

**Prasyarat di komputer lokal:** `bash` (Git Bash di Windows), `curl`, `ssh`, serta `jq` atau `python3`/`python`.

```bash
export LINODE_TOKEN="isi_token_api_linode_anda"

# 1. Lihat daftar VPS & Linode ID
bash scripts/linud-api.sh list

# 2. Sinkronkan StackScript (termasuk seluruh form UDF reinstall.sh) ke Cloud Manager Anda
bash scripts/linud-api.sh stackscript-sync

# 3. Simulasi aman (--dry-run) sebelum eksekusi nyata
bash scripts/linud-api.sh deploy --id 12345678 --mode windows --image "Windows 11 Pro" --dry-run

# 4. [Zero-LISH] Deploy Windows (atau Windows Custom ISO / Linux / DD) ke VPS yang ada
bash scripts/linud-api.sh deploy --id 12345678 --mode windows --image "Windows 11 Enterprise LTSC 2024" --rdp-port 3389
bash scripts/linud-api.sh deploy --id 12345678 --mode windows-iso --custom-iso "https://example.com/win11.iso" --image "Windows 11 Pro"
bash scripts/linud-api.sh deploy --id 12345678 --mode linux --distro ubuntu --distro-ver 24.04
bash scripts/linud-api.sh deploy --id 12345678 --mode dd --dd-img "https://example.com/disk.raw.gz"

# 5. [Zero-LISH] Buat VPS Linode baru + langsung install Windows dalam 1 perintah
bash scripts/linud-api.sh create --region ap-south --type g6-standard-2 --label win11 --mode windows --image "Windows 11 Pro"

# 6. Menu interaktif (Launch Wizard lengkap):
bash scripts/linud-api.sh
```

**Di Windows PowerShell**, cukup gunakan launcher [`linud-api.ps1`](linud-api.ps1) (otomatis mendeteksi Git Bash):

```powershell
$env:LINODE_TOKEN = "isi_token_api_linode_anda"
.\linud-api.ps1 stackscript-sync
.\linud-api.ps1 deploy --id 12345678 --mode windows --image "Windows 11 Pro" --dry-run
.\linud-api.ps1
```

### Daftar Opsi UDF StackScript (`scripts/stackscript-bootstrap.sh`)

Seluruh opsi konfigurasi `bin456789/reinstall` sudah tersedia sebagai form UDF saat Anda membuka StackScript di **Linode Cloud Manager** maupun dikirim otomatis melalui `linud-api.sh`:

| Nama UDF | Default | Keterangan |
| :--- | :--- | :--- |
| `api_token` | *(kosong / opsional)* | Personal Access Token Linode (opsional: auto-config `Direct Disk` + reboot pada mode Dual-Disk; tidak pernah disimpan ke file disk) |
| `reinstall_mode` | `windows` | Dropdown: `windows`, `windows-iso`, `linux`, `dd` |
| `win_image` | `Windows 11 Pro` | Dropdown preset Windows 11/10/LTSC/Server 2016–2025 |
| `custom_win_image` | *(kosong)* | Override nama edisi Windows manual (jika tidak ada di preset) |
| `win_lang` | `en-us` | Dropdown bahasa (`en-us`, `en-gb`, `ja-jp`, `zh-cn`, dll.) |
| `os_user` / `os_pass` | `administrator` / *(wajib)* | Username & password OS target (sekaligus SSH sementara Alpine) |
| `rdp_port` / `ssh_port` | `3389` / `22` | Port RDP Windows & port SSH / Alpine SSH |
| `allow_ping` | `1` | Izinkan ICMP Ping di Windows Firewall (`1` / `0`) |
| `custom_iso_url` | *(kosong)* | Link `.iso` / magnet untuk mode `windows-iso` |
| `linux_distro` / `linux_version` / `linux_extra_flag` | `debian` / `12` / `none` | Distro, versi, dan flag (`none` / `--minimal`) untuk mode `linux` |
| `dd_img_url` | *(kosong)* | Link image RAW/VHD/`.gz`/`.xz`/`.zst` untuk mode `dd` |
| `ssh_key` | *(kosong)* | SSH Public Key opsional (mode `linux` & akses darurat Debian Stage 2) |
| `auto_patch_nic` / `auto_reboot` | `1` / `1` | Auto-patch Intel NIC `e1000` & auto-reboot ke Alpine Installer |
| `root_pass` / `debian_mirror` | *(auto)* / `deb.debian.org` | Password root sementara bootstrap & mirror APT Debian |

> **Catatan Launch Langsung dari Cloud Manager UI:** Jika StackScript di-launch langsung dari tombol *Create Linode* di browser (single-disk `ext4` tanpa Disk B `raw`), StackScript akan otomatis mendeteksi mode single-disk secara aman (tidak error), menyimpan seluruh konfigurasi UDF ke `/root/.linud-reinstall.conf`, memasang `/usr/local/bin/linud`, dan menampilkan panduan lanjutan.

*(Mode kontrol granular & Rescue Mode juga tersedia melalui subcommand: `disks-reset-raw` [hapus disk lama + buat disk `raw` 100%], `config-direct` [Full Virtualization + `Direct Disk` + `/dev/sda` + semua Helpers OFF], `rescue` [boot Finnix pada disk `raw` di `/dev/sda`], `prepare-linode` [gabungan ketiganya], `boot-direct`, `watch-boot`, dan `auto-install`.)*

---

## Mengapa File dari Rescue Mode Bisa Dipakai di Mode Biasa?

- File yang disimpan di folder live/RAM Rescue Mode (misalnya `/root` atau `/tmp` milik Finnix) **akan hilang** setelah reboot ke mode biasa.
- File yang disimpan **ke dalam partisi disk yang sudah di-mount** (misalnya `/mnt/root/linud.sh` saat `/dev/sdc1` di-mount ke `/mnt`) **tetap ada dan bisa langsung dijalankan** (`/root/linud.sh`) setelah reboot ke OS pada disk tersebut.

---

## Mengapa Tidak Bisa Langsung Menjalankan `reinstall.sh` di Linode?

Image Linux bawaan Linode memiliki struktur khusus yang tidak cocok langsung dengan `bin456789/reinstall`:

1. **Disk tanpa tabel partisi & tanpa GRUB MBR:**
   Secara default Linode mem-boot VPS memakai GRUB2 eksternal milik Linode, dengan disk utama berada di `/dev/sdb` (raw `ext4` tanpa tabel partisi) dan `/dev/sda` berisi `swap`. `reinstall.sh` akan langsung gagal dengan error `Unknown bootloader type.` karena tidak menemukan string `GRUB` di MBR disk utama.
2. **Linux bawaan tidak boleh dipaksa `grub-install`:**
   Karena `ext4` dimulai tepat di awal raw disk (tanpa offset partisi 1 MiB), menjalankan `grub-install` langsung ke `/dev/sdb` dapat merusak superblock filesystem.
3. **Syarat boot Windows di Linode:**
   Linode hanya bisa mem-boot Windows apabila:
   - **Kernel** pada Configuration Profile diset ke **`Direct Disk`**
   - **VM Mode** diset ke **`Full Virtualization`**
   - Disk target Windows terpasang di slot **`/dev/sda`**
   - Semua **Filesystem/Boot Helpers** dimatikan

Solusinya adalah menyiapkan **1 disk `raw` di `/dev/sda`** (`Direct Disk`), mengisi partisi MBR + Debian minimal + GRUB lewat **Rescue Mode**, lalu menjalankan `reinstall.sh` dari Debian tersebut.

---

## Prasyarat

- VPS Linode arsitektur `x86_64` (KVM), RAM minimal **1 GB** (disarankan ≥ 2–4 GB untuk Windows 10/11), disk minimal **25 GB**.
- Akses ke **Linode Cloud Manager** (termasuk **LISH / Glish Console**).
- Klien **Remote Desktop (RDP)** di komputer lokal untuk login setelah Windows terpasang.

---

## Tahap 1: Konfigurasi Disk & Profile di Panel Linode

### 1.1 Buat Disk `raw` di Tab **Storage**
1. Buka halaman VPS Anda di panel Linode, klik **Power Off** dan tunggu hingga status menjadi **Offline**.
2. Buka tab **Storage**.
3. Hapus seluruh disk yang ada (misalnya `swap` dan disk utama lama) melalui menu aksi (`...` -> **Delete**).
4. Klik **Add a Disk** -> **Create Empty Disk**:
   - **Label:** bebas (misalnya `windows`)
   - **Filesystem:** **`raw`**
   - **Size:** isi dengan kapasitas maksimal yang tersedia
5. Klik **Create**.

### 1.2 Atur Configuration Profile ke **Direct Disk**
1. Buka tab **Configurations**.
2. Klik **Edit** pada Configuration Profile yang ada (atau **Add Configuration** jika kosong).
3. Atur nilai berikut:
   - **VM Mode:** `Full Virtualization`
   - **Boot Settings -> Kernel:** **`Direct Disk`**
   - **Block Device Assignment:**
     - **`/dev/sda`:** pilih disk `raw` yang baru dibuat
     - **`/dev/sdb`** (dan slot lainnya): **None** (kosong)
     - **Root / Boot Device:** `Standard` (`/dev/sda`)
   - **Filesystem/Boot Helpers** (bagian bawah): ubah semua toggle ke **Off**.
4. Klik **Save Changes** *(jangan Power On dulu)*.

---

## Tahap 2: Masuk Rescue Mode & Aktifkan SSH

1. Di halaman VPS panel Linode, klik menu **Rescue**.
2. Pada slot **`/dev/sda`**, pilih disk `raw` Anda (slot lain biarkan kosong), lalu klik **Reboot into Rescue Mode**.
3. Tunggu sampai status **Running**, lalu klik **Launch LISH Console** (tab **Weblish**).
4. Setelah prompt Finnix muncul (tekan Enter jika layar kosong), jalankan perintah berikut di LISH untuk mengaktifkan SSH:

```bash
# Set password root sementara untuk Rescue Mode
passwd

# Izinkan login root via SSH dan jalankan sshd
sed -i 's/^#*PermitRootLogin.*/PermitRootLogin yes/' /etc/ssh/sshd_config
service ssh start || systemctl start ssh
```

Sekarang Anda dapat login SSH dari komputer lokal ke `root@<IP_VPS>`.

---

## Tahap 3: Buat Partisi MBR + Debian Minimal + GRUB (di Rescue Mode)

> **Catatan Penting:** Di dalam Linode Rescue Mode (Finnix), disk utama Anda terdeteksi sebagai **`/dev/sdc`** (bukan `/dev/sda`). Pastikan dengan perintah `lsblk` sebelum memformat.

Anda bisa menjalankan skrip otomatis [`scripts/rescue-prepare-debian.sh`](scripts/rescue-prepare-debian.sh) atau menjalankan perintah lengkap di bawah ini satu per satu di **Rescue Mode**:

```bash
# 1. Pastikan disk target (/dev/sdc berukuran penuh, misal 320G)
lsblk

# 2. Buat tabel partisi MBR (msdos) + 1 partisi primary mulai offset 1MiB
parted -s /dev/sdc mklabel msdos
parted -s /dev/sdc mkpart primary ext4 1MiB 100%
parted -s /dev/sdc set 1 boot on
partprobe /dev/sdc || true
udevadm settle || sleep 2

# 3. Format ext4 dan mount ke /mnt
mkfs.ext4 -F -L root /dev/sdc1
mount /dev/sdc1 /mnt

# 4. Install sistem dasar Debian 12 (Bookworm)
debootstrap --include=openssh-server,ifupdown,isc-dhcp-client,curl,wget,ca-certificates,locales \
  bookworm /mnt http://deb.debian.org/debian

# 5. Buat fstab berbasis UUID (wajib UUID karena saat boot normal sdc menjadi sda)
UUID=$(blkid -s UUID -o value /dev/sdc1)
cat > /mnt/etc/fstab <<EOF
UUID=$UUID / ext4 errors=remount-ro 0 1
EOF

# 6. Konfigurasi hostname, DNS, dan DHCP eth0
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

# 7. Mount pseudo-filesystem untuk chroot
mount --bind /dev /mnt/dev
mount --bind /dev/pts /mnt/dev/pts
mount -t proc /proc /mnt/proc
mount -t sysfs /sys /mnt/sys
mount -t tmpfs tmpfs /mnt/run

# 8. Masuk chroot: install kernel + GRUB MBR, aktifkan SSH root, konfigurasi serial LISH
chroot /mnt /bin/bash -e <<'CHROOT'
export DEBIAN_FRONTEND=noninteractive
apt-get update
apt-get install -y linux-image-amd64 grub-pc

# Ganti <PASSWORD_SSH> dengan password root sementara yang Anda inginkan
echo "root:<PASSWORD_SSH>" | chpasswd
sed -i 's/^#\?PermitRootLogin.*/PermitRootLogin yes/' /etc/ssh/sshd_config
sed -i 's/^#\?PasswordAuthentication.*/PasswordAuthentication yes/' /etc/ssh/sshd_config

sed -i 's/^GRUB_CMDLINE_LINUX_DEFAULT=.*/GRUB_CMDLINE_LINUX_DEFAULT="console=ttyS0,19200n8 net.ifnames=0"/' /etc/default/grub
sed -i 's/^#\?GRUB_TERMINAL=.*/GRUB_TERMINAL="console serial"/' /etc/default/grub
echo 'GRUB_SERIAL_COMMAND="serial --speed=19200 --unit=0 --word=8 --parity=no --stop=1"' >> /etc/default/grub

grub-install --target=i386-pc --recheck /dev/sdc
update-grub
CHROOT

# 9. Verifikasi MBR GRUB dan tabel partisi
head -c 446 /dev/sdc | tail -c 128 | grep -a -Fq GRUB && echo "GRUB_MBR_OK" || echo "GRUB_MBR_MISSING"
fdisk -l /dev/sdc

# 10. Unmount dengan rapi sebelum reboot
umount -R /mnt
sync
```

Pastikan output menampilkan **`GRUB_MBR_OK`** dan partisi `/dev/sdc1` berstatus boot (`*`).

---

## Tahap 4: Keluar dari Rescue Mode (Boot `Direct Disk`)

1. Di panel Linode, klik tombol **Reboot** biasa *(bukan Rescue)* agar VPS keluar dari Rescue Mode dan booting menggunakan profile **`Direct Disk`**.
2. Tunggu ~1 menit hingga status **Running** (atau muncul `debian login:` di LISH Console).
3. Login kembali via SSH ke `root@<IP_VPS>` dengan `<PASSWORD_SSH>`, lalu verifikasi kondisi disk dan bootloader dari **VPS Debian biasa**:

```bash
lsblk
head -c 446 /dev/sda | tail -c 128 | grep -a -Fq GRUB && echo "GRUB_MBR_OK"
ip -br addr
```

Output yang diharapkan:
- Disk utama sekarang berada di `/dev/sda` dengan partisi `/dev/sda1` termount di `/`.
- Muncul `GRUB_MBR_OK`.
- `eth0` mendapat IP publik VPS.

*(Jika dari komputer lokal muncul peringatan SSH host key changed, jalankan `ssh-keygen -R <IP_VPS>` terlebih dahulu.)*

---

## Tahap 5: Jalankan `bin456789/reinstall` (di VPS Debian Biasa)

Jalankan perintah berikut pada **VPS Debian biasa** (atau gunakan [`scripts/install-windows.sh`](scripts/install-windows.sh)):

```bash
cd /root
curl -fsSLO https://raw.githubusercontent.com/bin456789/reinstall/main/reinstall.sh

bash reinstall.sh windows \
  --image-name "Windows 11 Pro" \
  --lang en-us \
  --username administrator \
  --password "<PASSWORD_WINDOWS>" \
  --allow-ping
```

> **Penjelasan opsi:**
> - `--image-name "Windows 11 Pro"`: nama edisi di dalam ISO resmi Windows 11.
> - `--lang en-us`: bahasa sistem (`en-us`, `id-id` tidak tersedia untuk ISO otomatis; daftar lengkap ada di repo `bin456789/reinstall`).
> - `--username administrator`: memakai akun bawaan `Administrator` (username ini juga dipakai untuk SSH sementara saat di Alpine Installer).
> - `--password "<PASSWORD_WINDOWS>"`: password Administrator Windows sekaligus password SSH sementara selama proses instalasi.
> - `--allow-ping`: mengizinkan ICMP Ping di Windows Firewall.

Jika `reinstall.sh` selesai tanpa error dan menampilkan pesan peringatan bahwa reboot akan memulai instalasi otomatis, jalankan:

```bash
reboot
```

Setelah reboot:
- VPS akan masuk ke **Alpine Linux Installer** (bisa dipantau di tab **Weblish** LISH Console).
- Skrip akan mengunduh ISO Windows 11 (~8.5 GiB).

---

## Tahap 6: Mengatasi Error `ADD DRIVERS: INTEL NIC` di Alpine Installer *(Otomatis di `linud.sh`, Cadangan jika Manual)*

> **Catatan:** Jika Anda menjalankan instalasi lewat **Menu 4 pada `linud.sh` terbaru**, skrip otomatis mendeteksi NIC Intel `e1000` (`0x8086:0x100e`) dan mem-patch `reinstall.sh` sebelum reboot, sehingga tahap ini tidak perlu dilakukan lagi. Bagian ini tetap disediakan sebagai panduan apabila Anda menjalankan `reinstall.sh` secara manual.

### Masalah yang Terjadi
Pada VM KVM Linode, adapter jaringan terdeteksi sebagai **Intel `e1000`** (`PCI\VEN_8086&DEV_100E`). Ketika `/trans.sh` mendeteksi vendor `8086`, skrip otomatis memanggil fungsi `add_driver_intel_nic` untuk men-scrape halaman download Intel (`727998.html`), yang sering gagal (`***** ERROR ***** Line ... return 1`) karena perubahan/proteksi pada situs Intel.

Padahal, driver untuk `PCI\VEN_8086&DEV_100E` (`nete1g3e.inf` / `E1G6032E.sys`) **sudah tersedia secara bawaan (inbox)** di dalam `install.wim` Windows 11 Pro, dan controller disk Linode menggunakan IDE/ATA standar.

### Solusi (Dijalankan via SSH ke Alpine Installer)

1. Masuk via SSH ke Alpine Installer menggunakan username **`administrator`** (bukan `root`!) dan `<PASSWORD_WINDOWS>`:
   ```bash
   ssh-keygen -R <IP_VPS>
   ssh administrator@<IP_VPS>
   ```
   *(Catatan: di Alpine Installer ini, `sudo` merupakan shim dari `doas` — gunakan `sudo -n`, bukan `sudo -S`.)*

2. (Opsional) Verifikasi perangkat jaringan dan keberadaan driver bawaan di `install.wim`:
   ```sh
   # Cek PCI ID NIC
   cat /sys/class/net/eth0/device/vendor /sys/class/net/eth0/device/device

   # Cek indeks Windows 11 Pro & keberadaan nete1g3e.inf di install.wim
   wimlib-imagex info /iso/sources/install.wim | grep -E "Index:|Name:"
   wimlib-imagex dir /iso/sources/install.wim 5 --path=/Windows/System32/DriverStore/FileRepository | grep -i "nete1g3e"
   ```

3. Nonaktifkan pemanggilan `add_driver_intel_nic` di `/trans.sh`, lalu jalankan ulang `/trans.sh`:
   ```sh
   # Cek baris pemanggilan add_driver_intel_nic
   grep -n "add_driver_intel_nic" /trans.sh

   # Komentari hanya baris pemanggilannya (bukan definisi fungsinya)
   sudo -n sed -i 's/^[[:space:]]*add_driver_intel_nic$/            : # skip add_driver_intel_nic/' /trans.sh

   # Pastikan perubahan sudah benar
   grep -n -C 2 "add_driver_intel_nic" /trans.sh

   # Jalankan ulang instalasi
   sudo -n /trans.sh
   ```
   *(Atau jalankan perintah pada [`scripts/fix-intel-nic-and-retry.sh`](scripts/fix-intel-nic-and-retry.sh).)*

Jika berhasil, proses akan berjalan sampai akhir dan menampilkan:
```text
Installing for i386-pc platform.
Installation finished. No error reported.
***** DONE *****
```
lalu otomatis me-reboot VPS untuk masuk ke **Windows Setup**.

---

## Tahap 7: Pantau Windows Setup (Glish) & Login RDP

1. Buka **Launch LISH Console** di panel Linode dan pilih tab **Glish** (tampilan grafis).
2. **Penting (Khusus Linode):** Jika di Glish muncul pesan *"Please power on your Linode to use Glish"* (atau status VPS di panel menjadi **Offline**) setelah Alpine reboot, klik tombol **Power On** di panel Linode agar VPS booting ke Windows Setup.
3. Tunggu **10–20 menit** hingga Windows Setup selesai (VPS akan reboot otomatis 1–2 kali; **jangan matikan/reboot manual** selama proses ini).
4. Setelah di **Glish** tampil layar login/lock screen Windows 11, login menggunakan **Remote Desktop (RDP)**:
   - **Host / IP:** `<IP_VPS>` (port `3389`)
   - **Username:** `administrator` *(atau `.\administrator`)*
   - **Password:** `<PASSWORD_WINDOWS>`

### Langkah Pasca-Install (Disarankan)
- Cek partisi disk di **Disk Management** (`Win + R` -> `diskmgmt.msc`) jika ada sisa ruang/partisi installer sementara yang bisa dihapus atau digabung ke drive `C:`.
- Ganti password `Administrator` atau atur firewall (batasi port `3389` melalui Windows Firewall / Linode Cloud Firewall).

---

## Struktur File Proyek

| File | Lingkungan Eksekusi | Fungsi |
| :--- | :--- | :--- |
| `README.md` | Referensi utama | Panduan lengkap step-by-step dari panel Linode hingga RDP |
| [`linud.sh`](linud.sh) | **Semua tahap** (Rescue Mode, Linux Normal, Alpine Installer) | CLI menu interaktif all-in-one (otomatisasi Rescue Mode, pilihan lengkap Windows & Linux, fix Intel NIC) |
| [`scripts/linud-api.sh`](scripts/linud-api.sh) | **Komputer Lokal** (Bash + `curl` + `jq`/`python`) | Orchestrator StackScript + Linode API v4 (`deploy` Zero-LISH, `create`, `stackscript-sync`, `watch-boot`, & fallback Rescue) |
| [`linud-api.ps1`](linud-api.ps1) | **Windows PowerShell** | Launcher tipis untuk menjalankan `scripts/linud-api.sh` lewat Git Bash secara otomatis |
| [`scripts/stackscript-bootstrap.sh`](scripts/stackscript-bootstrap.sh) | **Linode StackScript** (`Debian 12` / `Ubuntu 24.04 LTS`) | Stage 1 otomatis (pure ASCII): 20 opsi UDF (`api_token` + seluruh opsi `reinstall.sh`), MBR + Debian + GRUB di Disk B + `linud-stage2.service` |
| [`scripts/rescue-prepare-debian.sh`](scripts/rescue-prepare-debian.sh) | **Linode Rescue Mode** (Finnix) | Membuat partisi MBR `/dev/sdc1`, install Debian 12 minimal + GRUB MBR |
| [`scripts/install-windows.sh`](scripts/install-windows.sh) | **VPS Debian Biasa** (`Direct Disk`) | Download & auto-patch `reinstall.sh` (Intel NIC `e1000`) lalu menyiapkan instalasi Windows |
| [`scripts/fix-intel-nic-and-retry.sh`](scripts/fix-intel-nic-and-retry.sh) | **Alpine Installer** (saat error `add_driver_intel_nic`) | Skip `add_driver_intel_nic` di `/trans.sh` dan jalankan ulang `sudo -n /trans.sh` |

---

## Troubleshooting Singkat

| Masalah | Penyebab | Solusi |
| :--- | :--- | :--- |
| `Permission denied (publickey)` saat SSH awal | `PasswordAuthentication` / `PermitRootLogin` nonaktif di `sshd_config` | Aktifkan lewat LISH Console dan cek `/etc/ssh/sshd_config.d/`, lalu `systemctl restart ssh` |
| `Unknown bootloader type.` saat run `reinstall.sh` | Disk default Linode tanpa partisi & tanpa GRUB MBR | Ikuti **Tahap 1 – Tahap 4** untuk pakai `raw` disk `/dev/sda` + `Direct Disk` + GRUB MBR |
| `***** ERROR *****` di `ADD DRIVERS: INTEL NIC` | Scraping halaman Intel `727998.html` gagal, padahal driver `e1000` sudah ada di `install.wim` | Ikuti **Tahap 6** untuk skip `add_driver_intel_nic` dan ulangi `sudo -n /trans.sh` |
| `sudo: invalid option -- 'S'` di Alpine Installer | `sudo` di Alpine adalah `doas-sudo-shim` | Gunakan `sudo -n <perintah>` |
| Glish tampil *"Please power on your Linode to use Glish"* | Reboot dari Alpine membuat instance Linode berhenti di status Offline | Klik **Power On** di panel Linode (atau pakai `linud-api.sh watch-boot`) lalu buka kembali tab **Glish** |
| Stage 1 `deploy` timeout & instance belum `offline` | `debootstrap` / `grub-install` gagal di Disk A (StackScript sengaja tidak `poweroff`) | Login SSH/LISH ke Disk A dan periksa `/var/log/linud-bootstrap.log` |
| Stage 2 tidak otomatis reboot ke Alpine | `reinstall.sh` gagal di Disk B (service otomatis dinonaktifkan agar tidak boot-loop) | Login SSH/LISH ke Disk B dan periksa `/var/log/linud-stage2.log` |
