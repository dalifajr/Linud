#!/usr/bin/env bash
# Linode API v4 + StackScript Orchestrator untuk proyek Linud
# Mendukung dua mode kerja:
#   1. Zero-LISH Dual-Disk + StackScript (Direkomendasikan):
#      - stackscript-sync : Sinkronkan scripts/stackscript-bootstrap.sh ke akun Linode
#      - deploy           : 1-perintah deploy Windows ke VPS yang ada (tanpa Weblish/Rescue)
#      - create           : 1-perintah buat VPS Linode baru + langsung install Windows
#   2. Rescue Mode API (Cadangan / Manual Control):
#      - prepare-linode, boot-direct, watch-boot, auto-install
#
# Penggunaan cepat:
#   export LINODE_TOKEN="your_personal_access_token"
#   bash scripts/linud-api.sh list
#   bash scripts/linud-api.sh deploy --id 12345678 --image "Windows 11 Pro"
#   bash scripts/linud-api.sh create --region ap-south --type g6-standard-2 --label win11

set -euo pipefail

LINODE_API_BASE="${LINODE_API_BASE:-https://api.linode.com/v4}"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
STACKSCRIPT_FILE="$SCRIPT_DIR/stackscript-bootstrap.sh"

# === WARNA ANSI ===
if [ -t 1 ]; then
    C_RESET=$'\033[0m'
    C_BOLD=$'\033[1m'
    C_DIM=$'\033[2m'
    C_RED=$'\033[1;31m'
    C_GREEN=$'\033[1;32m'
    C_YELLOW=$'\033[1;33m'
    C_BLUE=$'\033[1;34m'
    C_CYAN=$'\033[1;36m'
else
    C_RESET="" C_BOLD="" C_DIM="" C_RED="" C_GREEN="" C_YELLOW="" C_BLUE="" C_CYAN=""
fi

msg_info() { printf "%s[INFO]%s %s\n" "$C_BLUE" "$C_RESET" "$1"; }
msg_ok()   { printf "%s[OK]%s %s\n" "$C_GREEN" "$C_RESET" "$1"; }
msg_warn() { printf "%s[WARN]%s %s\n" "$C_YELLOW" "$C_RESET" "$1"; }
msg_err()  { printf "%s[ERROR]%s %s\n" "$C_RED" "$C_RESET" "$1" >&2; }

# === GLOBAL DEFAULTS ===
DRY_RUN=0
ASSUME_YES=0
LINODE_ID=""
DISK_ID=""
DISK_LABEL="system"
CONFIG_LABEL="Direct Disk (Windows)"
BOOTSTRAP_CONFIG_LABEL="Linud Bootstrap Stage (Temp)"
BOOTSTRAP_IMAGE="linode/debian12"
STACKSCRIPT_LABEL="Linud Auto-Bootstrap (Windows/Linux)"
STACKSCRIPT_ID=""
CONFIG_ID=""
POLL_INTERVAL=10
POLL_TIMEOUT=1800
STAGE1_TIMEOUT=1200
MAX_BOOTS=1
IS_FRESH_INSTANCE=0

# Parameter OS & Create Instance (selaras dengan UDF scripts/stackscript-bootstrap.sh)
REINSTALL_MODE="windows"
WIN_IMAGE="Windows 11 Pro"
CUSTOM_WIN_IMAGE=""
WIN_LANG="en-us"
OS_USER="administrator"
OS_USER_SET=0
OS_PASS=""
ROOT_PASS=""
RDP_PORT=3389
SSH_PORT=22
ALLOW_PING=1
CUSTOM_ISO_URL=""
LINUX_DISTRO="debian"
LINUX_VERSION="12"
LINUX_EXTRA_FLAG="none"
DD_IMG_URL=""
SSH_KEY=""
AUTO_PATCH_NIC=1
AUTO_REBOOT=1
DEBIAN_MIRROR="http://deb.debian.org/debian"
SKIP_PREPARE=0
TARGET_DISK_RESCUE="auto"

CREATE_REGION=""
CREATE_TYPE=""
CREATE_LABEL=""

JSON_BACKEND=""
PY_BIN=""

# === DETEKSI DEPENDENSI ===
detect_json_backend() {
    if [ -n "$JSON_BACKEND" ]; then
        return 0
    fi
    if command -v jq >/dev/null 2>&1 && jq --version >/dev/null 2>&1; then
        JSON_BACKEND="jq"
        return 0
    fi
    for candidate in python3 python; do
        if command -v "$candidate" >/dev/null 2>&1; then
            if "$candidate" -c "import json, sys" >/dev/null 2>&1; then
                JSON_BACKEND="python"
                PY_BIN="$candidate"
                return 0
            fi
        fi
    done
    msg_err "Diperlukan 'jq' atau 'python3'/'python' untuk memproses JSON Linode API."
    return 1
}

check_base_deps() {
    if ! command -v curl >/dev/null 2>&1; then
        msg_err "Perintah 'curl' tidak ditemukan."
        return 1
    fi
    detect_json_backend
}

# === VALIDASI INPUT & SECRET ===
validate_uint() {
    case "$1" in
        ''|*[!0-9]*) return 1 ;;
        *) return 0 ;;
    esac
}

validate_port() {
    validate_uint "$1" || return 1
    [ "$1" -ge 1 ] && [ "$1" -le 65535 ]
}

validate_url_or_magnet() {
    case "$1" in
        http://*|https://*|magnet:*) return 0 ;;
        *) return 1 ;;
    esac
}

is_preset_win_image() {
    case "$1" in
        "Windows 11 Pro"|"Windows 11 Enterprise LTSC 2024"|"Windows 11 IoT Enterprise LTSC 2024"|\
        "Windows 10 Pro"|"Windows 10 Enterprise LTSC 2021"|"Windows 10 IoT Enterprise LTSC 2021"|\
        "Windows Server 2025 ServerStandard"|"Windows Server 2025 ServerDatacenter"|\
        "Windows Server 2022 ServerStandard"|"Windows Server 2022 ServerDatacenter"|\
        "Windows Server 2019 ServerStandard"|"Windows Server 2016 ServerStandard")
            return 0 ;;
        *) return 1 ;;
    esac
}

is_preset_win_lang() {
    case "$1" in
        en-us|en-gb|ja-jp|zh-cn|zh-tw|de-de|fr-fr|es-es|ko-kr|ru-ru) return 0 ;;
        *) return 1 ;;
    esac
}

is_preset_linux_distro() {
    case "$1" in
        debian|ubuntu|alpine|rocky|almalinux|centos|fedora|arch|kali|opensuse) return 0 ;;
        *) return 1 ;;
    esac
}

validate_reinstall_options() {
    case "$REINSTALL_MODE" in
        windows|windows-iso|linux|dd) ;;
        *)
            msg_err "Mode reinstall tidak valid: '$REINSTALL_MODE' (pilih: windows, windows-iso, linux, dd)."
            return 1
            ;;
    esac

    if ! validate_port "$RDP_PORT" || ! validate_port "$SSH_PORT"; then
        msg_err "Port RDP ($RDP_PORT) atau SSH ($SSH_PORT) tidak valid (1-65535)."
        return 1
    fi

    if ! is_preset_win_lang "$WIN_LANG"; then
        msg_err "Bahasa '$WIN_LANG' tidak ada dalam daftar preset UDF oneOf (en-us, en-gb, ja-jp, zh-cn, zh-tw, de-de, fr-fr, es-es, ko-kr, ru-ru)."
        return 1
    fi

    if [ "$REINSTALL_MODE" = "linux" ]; then
        if ! is_preset_linux_distro "$LINUX_DISTRO"; then
            msg_err "Distro '$LINUX_DISTRO' tidak ada dalam daftar preset UDF oneOf (debian, ubuntu, alpine, rocky, almalinux, centos, fedora, arch, kali, opensuse)."
            return 1
        fi
        case "$LINUX_EXTRA_FLAG" in
            none|--minimal|"") [ -z "$LINUX_EXTRA_FLAG" ] && LINUX_EXTRA_FLAG="none" ;;
            *)
                msg_err "--distro-flag harus 'none' atau '--minimal'."
                return 1
                ;;
        esac
        if [ "$OS_USER_SET" = "0" ] && [ "$OS_USER" = "administrator" ]; then
            OS_USER="root"
        fi
    fi

    if [ "$REINSTALL_MODE" = "windows-iso" ]; then
        if [ -z "$CUSTOM_ISO_URL" ]; then
            msg_err "Mode 'windows-iso' mewajibkan --custom-iso <URL/magnet>."
            return 1
        fi
        if ! validate_url_or_magnet "$CUSTOM_ISO_URL"; then
            msg_err "Format --custom-iso tidak valid (harus diawali http://, https://, atau magnet:)."
            return 1
        fi
    fi

    if [ "$REINSTALL_MODE" = "dd" ]; then
        if [ -z "$DD_IMG_URL" ]; then
            msg_err "Mode 'dd' mewajibkan --dd-img <URL/magnet>."
            return 1
        fi
        if ! validate_url_or_magnet "$DD_IMG_URL"; then
            msg_err "Format --dd-img tidak valid (harus diawali http://, https://, atau magnet:)."
            return 1
        fi
    fi

    # Jika --image tidak ada di preset oneOf UDF win_image, otomatis alihkan ke custom_win_image
    # agar Linode API tidak menolak stackscript_data dengan HTTP 400.
    if [ -z "$CUSTOM_WIN_IMAGE" ] && ! is_preset_win_image "$WIN_IMAGE"; then
        CUSTOM_WIN_IMAGE="$WIN_IMAGE"
        WIN_IMAGE="Windows 11 Pro"
    fi
}

read_secret() {
    local prompt="$1"
    local var_name="$2"
    local val=""
    printf "%s" "$prompt" >&2
    if [ -t 0 ]; then
        IFS= read -rs val
        printf "\n" >&2
    else
        IFS= read -r val
    fi
    printf -v "$var_name" '%s' "$val"
}

generate_strong_password() {
    if [ "$JSON_BACKEND" = "python" ]; then
        "$PY_BIN" -c '
import secrets, string
alphabet = string.ascii_letters + string.digits + "@#%+=-"
# Pastikan memenuhi kompleksitas password root Linode
req = [
    secrets.choice(string.ascii_uppercase),
    secrets.choice(string.ascii_lowercase),
    secrets.choice(string.digits),
    secrets.choice("@#%+=-"),
]
rest = [secrets.choice(alphabet) for _ in range(14)]
pwd = req + rest
secrets.SystemRandom().shuffle(pwd)
print("".join(pwd))
'
    else
        # Fallback POSIX/urandom dengan jaminan karakter huruf besar, kecil, angka, simbol
        local rand_part
        rand_part=$(LC_ALL=C tr -dc 'A-Za-z0-9' </dev/urandom 2>/dev/null | head -c 14 || date +%s%N)
        printf 'Ln9@%s' "$rand_part"
    fi
}

ensure_token() {
    if [ -n "${LINODE_TOKEN:-}" ]; then
        return 0
    fi
    if [ "$DRY_RUN" = "1" ]; then
        msg_warn "LINODE_TOKEN tidak diset; menjalankan --dry-run dalam mode simulasi offline."
        return 0
    fi
    read_secret "Masukkan Linode Personal Access Token (LINODE_TOKEN): " LINODE_TOKEN
    if [ -z "${LINODE_TOKEN:-}" ]; then
        msg_err "LINODE_TOKEN tidak boleh kosong."
        return 1
    fi
    export LINODE_TOKEN
}

confirm_destructive() {
    local prompt="$1"
    local expected="${2:-YA}"
    if [ "$ASSUME_YES" = "1" ]; then
        return 0
    fi
    printf "%s%s%s\n" "$C_YELLOW" "$prompt" "$C_RESET"
    printf "Ketik '%s%s%s' untuk melanjutkan: " "$C_RED" "$expected" "$C_RESET"
    local ans=""
    IFS= read -r ans
    [ "$ans" = "$expected" ]
}

# === JSON HELPERS (jq / python) ===
json_extract_errors() {
    if [ "$JSON_BACKEND" = "jq" ]; then
        jq -r 'if .errors then [.errors[] | (.field // "api") + ": " + (.reason // "unknown")] | join("; ") else empty end' 2>/dev/null || true
    else
        "$PY_BIN" -c '
import json, sys
try:
    d = json.load(sys.stdin)
    errs = d.get("errors") or []
    parts = []
    for e in errs:
        parts.append(str(e.get("field", "api")) + ": " + str(e.get("reason", "unknown")))
    print("; ".join(parts))
except Exception:
    pass
' 2>/dev/null || true
    fi
}

json_field() {
    local field="$1"
    if [ "$JSON_BACKEND" = "jq" ]; then
        jq -r ".${field} // empty"
    else
        "$PY_BIN" -c '
import json, sys
path = sys.argv[1].split(".")
d = json.load(sys.stdin)
for p in path:
    if isinstance(d, list) and p.isdigit():
        idx = int(p)
        d = d[idx] if idx < len(d) else None
    elif isinstance(d, dict):
        d = d.get(p)
    else:
        d = None
    if d is None:
        break
if d is not None:
    if isinstance(d, bool):
        print("true" if d else "false")
    elif isinstance(d, (dict, list)):
        print(json.dumps(d))
    else:
        print(d)
' "$field"
    fi
}

json_format_instances_table() {
    if [ "$JSON_BACKEND" = "jq" ]; then
        jq -r '.data[]? | "\(.id)\t\(.label)\t\(.status)\t\(.region)\t\(.specs.disk)MiB\t\(.ipv4[0] // "-")"'
    else
        "$PY_BIN" -c '
import json, sys
d = json.load(sys.stdin)
for item in d.get("data", []):
    ipv4 = (item.get("ipv4") or ["-"])[0]
    disk = (item.get("specs") or {}).get("disk", "-")
    print("\t".join([
        str(item.get("id", "")),
        str(item.get("label", "")),
        str(item.get("status", "")),
        str(item.get("region", "")),
        str(disk) + "MiB",
        str(ipv4),
    ]))
'
    fi
}

json_format_disks_table() {
    if [ "$JSON_BACKEND" = "jq" ]; then
        jq -r '.data[]? | "\(.id)\t\(.label)\t\(.filesystem)\t\(.size)MiB\t\(.status)"'
    else
        "$PY_BIN" -c '
import json, sys
d = json.load(sys.stdin)
for item in d.get("data", []):
    print("\t".join([
        str(item.get("id", "")),
        str(item.get("label", "")),
        str(item.get("filesystem", "")),
        str(item.get("size", "")) + "MiB",
        str(item.get("status", "")),
    ]))
'
    fi
}

json_disk_ids() {
    if [ "$JSON_BACKEND" = "jq" ]; then
        jq -r '.data[]?.id'
    else
        "$PY_BIN" -c '
import json, sys
d = json.load(sys.stdin)
for item in d.get("data", []):
    if "id" in item:
        print(item["id"])
'
    fi
}

json_format_configs_table() {
    if [ "$JSON_BACKEND" = "jq" ]; then
        jq -r '.data[]? | "\(.id)\t\(.label)\t\(.kernel)\t\(.virt_mode)\t\(.root_device)\tsda:\(.devices.sda.disk_id // "-")"'
    else
        "$PY_BIN" -c '
import json, sys
d = json.load(sys.stdin)
for item in d.get("data", []):
    sda = ((item.get("devices") or {}).get("sda") or {}).get("disk_id", "-")
    print("\t".join([
        str(item.get("id", "")),
        str(item.get("label", "")),
        str(item.get("kernel", "")),
        str(item.get("virt_mode", "")),
        str(item.get("root_device", "")),
        "sda:" + str(sda),
    ]))
'
    fi
}

json_find_direct_disk_config_id() {
    if [ "$JSON_BACKEND" = "jq" ]; then
        jq -r '
            ([.data[]? | select(.kernel == "linode/direct-disk" and .virt_mode == "fullvirt") | .id][0])
            // ([.data[]? | select(.kernel == "linode/direct-disk") | .id][0])
            // empty
        '
    else
        "$PY_BIN" -c '
import json, sys
d = json.load(sys.stdin)
configs = d.get("data", [])
exact = [c["id"] for c in configs if c.get("kernel") == "linode/direct-disk" and c.get("virt_mode") == "fullvirt"]
fallback = [c["id"] for c in configs if c.get("kernel") == "linode/direct-disk"]
chosen = exact[0] if exact else (fallback[0] if fallback else None)
if chosen is not None:
    print(chosen)
'
    fi
}

json_find_primary_config_id() {
    local exclude_label="${1:-$BOOTSTRAP_CONFIG_LABEL}"
    if [ "$JSON_BACKEND" = "jq" ]; then
        jq -r --arg ex "$exclude_label" '
            ([.data[]? | select(.kernel == "linode/direct-disk" and .virt_mode == "fullvirt" and .label != $ex) | .id][0])
            // ([.data[]? | select(.kernel == "linode/direct-disk" and .label != $ex) | .id][0])
            // ([.data[]? | select(.label != $ex) | .id][0])
            // empty
        '
    else
        "$PY_BIN" -c '
import json, sys
d = json.load(sys.stdin)
ex = sys.argv[1]
configs = [c for c in d.get("data", []) if c.get("label") != ex]
exact = [c["id"] for c in configs if c.get("kernel") == "linode/direct-disk" and c.get("virt_mode") == "fullvirt"]
direct = [c["id"] for c in configs if c.get("kernel") == "linode/direct-disk"]
any_cfg = [c["id"] for c in configs if "id" in c]
chosen = exact[0] if exact else (direct[0] if direct else (any_cfg[0] if any_cfg else None))
if chosen is not None:
    print(chosen)
' "$exclude_label"
    fi
}

json_find_raw_disk_id() {
    if [ "$JSON_BACKEND" = "jq" ]; then
        jq -r '([.data[]? | select(.filesystem == "raw") | .id][0]) // empty'
    else
        "$PY_BIN" -c '
import json, sys
d = json.load(sys.stdin)
for item in d.get("data", []):
    if item.get("filesystem") == "raw" and "id" in item:
        print(item["id"])
        break
'
    fi
}

json_find_config_ids_by_label() {
    local target_label="$1"
    if [ "$JSON_BACKEND" = "jq" ]; then
        jq -r --arg lbl "$target_label" '.data[]? | select(.label == $lbl) | .id'
    else
        "$PY_BIN" -c '
import json, sys
d = json.load(sys.stdin)
lbl = sys.argv[1]
for c in d.get("data", []):
    if c.get("label") == lbl and "id" in c:
        print(c["id"])
' "$target_label"
    fi
}

json_find_stackscript_id_by_label() {
    local target_label="$1"
    if [ "$JSON_BACKEND" = "jq" ]; then
        jq -r --arg lbl "$target_label" '[.data[]? | select(.label == $lbl) | .id][0] // empty'
    else
        "$PY_BIN" -c '
import json, sys
d = json.load(sys.stdin)
lbl = sys.argv[1]
for s in d.get("data", []):
    if s.get("label") == lbl and "id" in s:
        print(s["id"])
        break
' "$target_label"
    fi
}

json_format_regions_brief() {
    if [ "$JSON_BACKEND" = "jq" ]; then
        jq -r '.data[]? | select(.status == "ok") | "\(.id)\t\(.label // .country)"' | head -n 25
    else
        "$PY_BIN" -c '
import json, sys
d = json.load(sys.stdin)
count = 0
for r in d.get("data", []):
    if r.get("status") == "ok":
        rid = str(r.get("id", ""))
        rlbl = str(r.get("label") or r.get("country", ""))
        print(rid + "\t" + rlbl)
        count += 1
        if count >= 25:
            break
'
    fi
}

json_format_types_brief() {
    if [ "$JSON_BACKEND" = "jq" ]; then
        jq -r '.data[]? | select(.class == "nanode" or .class == "standard" or .class == "dedicated") | select(.disk >= 25600) | "\(.id)\t\(.label)\tRAM:\(.memory)MiB\tDisk:\(.disk)MiB\t$\(.price.monthly)/mo"' | head -n 20
    else
        "$PY_BIN" -c '
import json, sys
d = json.load(sys.stdin)
count = 0
for t in d.get("data", []):
    if t.get("class") in ("nanode", "standard", "dedicated") and int(t.get("disk", 0)) >= 25600:
        price = (t.get("price") or {}).get("monthly", "?")
        print("\t".join([
            str(t.get("id", "")),
            str(t.get("label", "")),
            "RAM:" + str(t.get("memory", "")) + "MiB",
            "Disk:" + str(t.get("disk", "")) + "MiB",
            "$" + str(price) + "/mo",
        ]))
        count += 1
        if count >= 20:
            break
'
    fi
}

# === JSON PAYLOAD BUILDERS ===
json_build_stackscript_payload() {
    local label="$1"
    local script_file="$2"
    local image="$3"
    local rev_note="Synced by linud-api.sh"
    local desc="Linud Zero-LISH Dual-Disk Bootstrap (Stage 1: MBR Debian + GRUB + Stage 2 auto-reinstall)"

    # Baca isi script via stdin agar aman lintas OS (Linux/macOS/WSL/Git Bash + Windows python.exe)
    if [ "$JSON_BACKEND" = "jq" ]; then
        jq -Rs \
            --arg label "$label" \
            --arg desc "$desc" \
            --arg image "$image" \
            --arg rev "$rev_note" \
            '{label: $label, description: $desc, images: ([$image, "linode/ubuntu24.04"] | unique), is_public: false, rev_note: $rev, script: .}' \
            < "$script_file"
    else
        "$PY_BIN" -c '
import json, sys
script_content = sys.stdin.read()
imgs = [sys.argv[3]]
if "linode/ubuntu24.04" not in imgs:
    imgs.append("linode/ubuntu24.04")
payload = {
    "label": sys.argv[1],
    "description": sys.argv[2],
    "images": imgs,
    "is_public": False,
    "rev_note": sys.argv[4],
    "script": script_content,
}
print(json.dumps(payload))
' "$label" "$desc" "$image" "$rev_note" < "$script_file"
    fi
}

json_build_disk_payload() {
    local label="$1"
    local size_mib="$2"
    if [ "$JSON_BACKEND" = "jq" ]; then
        jq -n --arg label "$label" --argjson size "$size_mib" \
            '{label: $label, filesystem: "raw", size: $size}'
    else
        "$PY_BIN" -c '
import json, sys
print(json.dumps({"label": sys.argv[1], "filesystem": "raw", "size": int(sys.argv[2])}))
' "$label" "$size_mib"
    fi
}

json_build_bootstrap_disk_payload() {
    local label="$1"
    local size_mib="$2"
    local image="$3"
    local ss_id="$4"

    if [ "$JSON_BACKEND" = "jq" ]; then
        jq -n \
            --arg label "$label" \
            --argjson size "$size_mib" \
            --arg image "$image" \
            --argjson ss_id "$ss_id" \
            --arg root_pass "$ROOT_PASS" \
            --arg reinstall_mode "$REINSTALL_MODE" \
            --arg win_image "$WIN_IMAGE" \
            --arg custom_win_image "$CUSTOM_WIN_IMAGE" \
            --arg win_lang "$WIN_LANG" \
            --arg os_user "$OS_USER" \
            --arg os_pass "$OS_PASS" \
            --arg rdp_port "$RDP_PORT" \
            --arg ssh_port "$SSH_PORT" \
            --arg allow_ping "$ALLOW_PING" \
            --arg custom_iso_url "$CUSTOM_ISO_URL" \
            --arg linux_distro "$LINUX_DISTRO" \
            --arg linux_version "$LINUX_VERSION" \
            --arg linux_extra_flag "$LINUX_EXTRA_FLAG" \
            --arg dd_img_url "$DD_IMG_URL" \
            --arg ssh_key "$SSH_KEY" \
            --arg auto_patch_nic "$AUTO_PATCH_NIC" \
            --arg auto_reboot "$AUTO_REBOOT" \
            --arg debian_mirror "$DEBIAN_MIRROR" '
        {
            label: $label,
            size: $size,
            image: $image,
            root_pass: $root_pass,
            stackscript_id: $ss_id,
            stackscript_data: {
                api_token: "",
                reinstall_mode: $reinstall_mode,
                win_image: $win_image,
                custom_win_image: $custom_win_image,
                win_lang: $win_lang,
                os_user: $os_user,
                os_pass: $os_pass,
                rdp_port: $rdp_port,
                ssh_port: $ssh_port,
                allow_ping: $allow_ping,
                custom_iso_url: $custom_iso_url,
                linux_distro: $linux_distro,
                linux_version: $linux_version,
                linux_extra_flag: $linux_extra_flag,
                dd_img_url: $dd_img_url,
                ssh_key: $ssh_key,
                auto_patch_nic: $auto_patch_nic,
                auto_reboot: $auto_reboot,
                root_pass: $root_pass,
                debian_mirror: $debian_mirror
            }
        }'
    else
        UDF_LABEL="$label" \
        UDF_SIZE="$size_mib" \
        UDF_IMAGE="$image" \
        UDF_SS_ID="$ss_id" \
        UDF_REINSTALL_MODE="$REINSTALL_MODE" \
        UDF_WIN_IMAGE="$WIN_IMAGE" \
        UDF_CUSTOM_WIN_IMAGE="$CUSTOM_WIN_IMAGE" \
        UDF_WIN_LANG="$WIN_LANG" \
        UDF_OS_USER="$OS_USER" \
        UDF_OS_PASS="$OS_PASS" \
        UDF_RDP_PORT="$RDP_PORT" \
        UDF_SSH_PORT="$SSH_PORT" \
        UDF_ALLOW_PING="$ALLOW_PING" \
        UDF_CUSTOM_ISO_URL="$CUSTOM_ISO_URL" \
        UDF_LINUX_DISTRO="$LINUX_DISTRO" \
        UDF_LINUX_VERSION="$LINUX_VERSION" \
        UDF_LINUX_EXTRA_FLAG="$LINUX_EXTRA_FLAG" \
        UDF_DD_IMG_URL="$DD_IMG_URL" \
        UDF_SSH_KEY="$SSH_KEY" \
        UDF_AUTO_PATCH_NIC="$AUTO_PATCH_NIC" \
        UDF_AUTO_REBOOT="$AUTO_REBOOT" \
        UDF_ROOT_PASS="$ROOT_PASS" \
        UDF_DEBIAN_MIRROR="$DEBIAN_MIRROR" \
        "$PY_BIN" -c '
import json, os
e = os.environ
print(json.dumps({
    "label": e["UDF_LABEL"],
    "size": int(e["UDF_SIZE"]),
    "image": e["UDF_IMAGE"],
    "root_pass": e["UDF_ROOT_PASS"],
    "stackscript_id": int(e["UDF_SS_ID"]),
    "stackscript_data": {
        "api_token": "",
        "reinstall_mode": e["UDF_REINSTALL_MODE"],
        "win_image": e["UDF_WIN_IMAGE"],
        "custom_win_image": e["UDF_CUSTOM_WIN_IMAGE"],
        "win_lang": e["UDF_WIN_LANG"],
        "os_user": e["UDF_OS_USER"],
        "os_pass": e["UDF_OS_PASS"],
        "rdp_port": str(e["UDF_RDP_PORT"]),
        "ssh_port": str(e["UDF_SSH_PORT"]),
        "allow_ping": str(e["UDF_ALLOW_PING"]),
        "custom_iso_url": e["UDF_CUSTOM_ISO_URL"],
        "linux_distro": e["UDF_LINUX_DISTRO"],
        "linux_version": e["UDF_LINUX_VERSION"],
        "linux_extra_flag": e["UDF_LINUX_EXTRA_FLAG"],
        "dd_img_url": e["UDF_DD_IMG_URL"],
        "ssh_key": e["UDF_SSH_KEY"],
        "auto_patch_nic": str(e["UDF_AUTO_PATCH_NIC"]),
        "auto_reboot": str(e["UDF_AUTO_REBOOT"]),
        "root_pass": e["UDF_ROOT_PASS"],
        "debian_mirror": e["UDF_DEBIAN_MIRROR"],
    },
}))
'
    fi
}

json_build_bootstrap_config_payload() {
    local label="$1"
    local disk_a_id="$2"
    local disk_b_id="$3"
    if [ "$JSON_BACKEND" = "jq" ]; then
        jq -n --arg label "$label" --argjson da "$disk_a_id" --argjson db "$disk_b_id" '
        {
            label: $label,
            kernel: "linode/grub2",
            virt_mode: "fullvirt",
            root_device: "/dev/sda",
            helpers: {
                updatedb_disabled: true,
                distro: true,
                modules_dep: true,
                network: true,
                devtmpfs_automount: true
            },
            devices: {
                sda: { disk_id: $da },
                sdb: { disk_id: $db },
                sdc: null,
                sdd: null
            }
        }'
    else
        "$PY_BIN" -c '
import json, sys
print(json.dumps({
    "label": sys.argv[1],
    "kernel": "linode/grub2",
    "virt_mode": "fullvirt",
    "root_device": "/dev/sda",
    "helpers": {
        "updatedb_disabled": True,
        "distro": True,
        "modules_dep": True,
        "network": True,
        "devtmpfs_automount": True
    },
    "devices": {
        "sda": {"disk_id": int(sys.argv[2])},
        "sdb": {"disk_id": int(sys.argv[3])},
        "sdc": None,
        "sdd": None
    }
}))
' "$label" "$disk_a_id" "$disk_b_id"
    fi
}

json_build_config_payload() {
    local label="$1"
    local disk_id="$2"
    if [ "$JSON_BACKEND" = "jq" ]; then
        jq -n --arg label "$label" --argjson disk_id "$disk_id" '
        {
            label: $label,
            kernel: "linode/direct-disk",
            virt_mode: "fullvirt",
            run_level: "default",
            memory_limit: 0,
            initrd: null,
            root_device: "/dev/sda",
            helpers: {
                updatedb_disabled: false,
                distro: false,
                modules_dep: false,
                network: false,
                devtmpfs_automount: false
            },
            devices: {
                sda: { disk_id: $disk_id },
                sdb: null,
                sdc: null,
                sdd: null
            }
        }'
    else
        "$PY_BIN" -c '
import json, sys
print(json.dumps({
    "label": sys.argv[1],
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
        "sda": {"disk_id": int(sys.argv[2])},
        "sdb": None,
        "sdc": None,
        "sdd": None
    }
}))
' "$label" "$disk_id"
    fi
}

json_build_rescue_payload() {
    local disk_id="$1"
    if [ "$JSON_BACKEND" = "jq" ]; then
        jq -n --argjson disk_id "$disk_id" '{devices: {sda: {disk_id: $disk_id}, sdb: null}}'
    else
        "$PY_BIN" -c '
import json, sys
print(json.dumps({"devices": {"sda": {"disk_id": int(sys.argv[1])}, "sdb": None}}))
' "$disk_id"
    fi
}

json_build_boot_payload() {
    local cfg_id="$1"
    if [ "$JSON_BACKEND" = "jq" ]; then
        jq -n --argjson config_id "$cfg_id" '{config_id: $config_id}'
    else
        "$PY_BIN" -c '
import json, sys
print(json.dumps({"config_id": int(sys.argv[1])}))
' "$cfg_id"
    fi
}

json_build_resize_payload() {
    local size_mib="$1"
    if [ "$JSON_BACKEND" = "jq" ]; then
        jq -n --argjson size "$size_mib" '{size: $size}'
    else
        "$PY_BIN" -c '
import json, sys
print(json.dumps({"size": int(sys.argv[1])}))
' "$size_mib"
    fi
}

json_build_create_instance_payload() {
    local region="$1"
    local type_id="$2"
    local label="$3"
    if [ "$JSON_BACKEND" = "jq" ]; then
        if [ -n "$label" ]; then
            jq -n --arg region "$region" --arg type "$type_id" --arg label "$label" \
                '{region: $region, type: $type, label: $label, booted: false}'
        else
            jq -n --arg region "$region" --arg type "$type_id" \
                '{region: $region, type: $type, booted: false}'
        fi
    else
        "$PY_BIN" -c '
import json, sys
p = {"region": sys.argv[1], "type": sys.argv[2], "booted": False}
if sys.argv[3]:
    p["label"] = sys.argv[3]
print(json.dumps(p))
' "$region" "$type_id" "$label"
    fi
}

redact_payload_for_display() {
    local payload="$1"
    if [ "$JSON_BACKEND" = "jq" ]; then
        printf "%s" "$payload" | jq -c '
            if has("root_pass") then .root_pass = "***" else . end
            | if has("script") then .script = "<stackscript-bootstrap.sh: " + ((.script | length) | tostring) + " bytes>" else . end
            | if (.stackscript_data? | type) == "object" then
                .stackscript_data |= (
                    (if has("api_token") and (.api_token != "") then .api_token = "***" else . end)
                    | (if has("os_pass") then .os_pass = "***" else . end)
                    | (if has("win_pass") then .win_pass = "***" else . end)
                    | (if has("root_pass") then .root_pass = "***" else . end)
                )
              else . end
        ' 2>/dev/null || printf "<redacted-json>"
    else
        printf "%s" "$payload" | "$PY_BIN" -c '
import json, sys
try:
    d = json.load(sys.stdin)
    if "root_pass" in d:
        d["root_pass"] = "***"
    if "script" in d and isinstance(d["script"], str):
        slen = len(d["script"])
        d["script"] = "<stackscript-bootstrap.sh: " + str(slen) + " bytes>"
    sd = d.get("stackscript_data")
    if isinstance(sd, dict):
        if sd.get("api_token"):
            sd["api_token"] = "***"
        if "os_pass" in sd:
            sd["os_pass"] = "***"
        if "win_pass" in sd:
            sd["win_pass"] = "***"
        if "root_pass" in sd:
            sd["root_pass"] = "***"
    print(json.dumps(d))
except Exception:
    print("<redacted-json>")
' 2>/dev/null || printf "<redacted-json>"
    fi
}

# === HTTP CLIENT ===
api_call() {
    local method="$1"
    local path="$2"
    local body="${3:-}"
    local extra_header="${4:-}"
    local url="${LINODE_API_BASE}${path}"

    if [ "$DRY_RUN" = "1" ] && [ "$method" != "GET" ]; then
        printf "%s[DRY-RUN]%s %s %s\n" "$C_CYAN" "$C_RESET" "$method" "$url" >&2
        if [ -n "$extra_header" ]; then
            printf "          Header : %s\n" "$extra_header" >&2
        fi
        if [ -n "$body" ]; then
            printf "          Payload: %s\n" "$(redact_payload_for_display "$body")" >&2
        fi
        printf '{"id": 99999999, "status": "ready", "specs": {"disk": 51200}, "ipv4": ["203.0.113.10"]}\n'
        return 0
    fi

    if [ "$DRY_RUN" = "1" ] && [ -z "${LINODE_TOKEN:-}" ]; then
        printf "%s[DRY-RUN]%s %s %s (offline simulation)\n" "$C_CYAN" "$C_RESET" "$method" "$url" >&2
        if [ -n "$extra_header" ]; then
            printf "          Header : %s\n" "$extra_header" >&2
        fi
        printf '{"data": []}\n'
        return 0
    fi

    local curl_args=(
        -sS
        -X "$method"
        -H "Authorization: Bearer ${LINODE_TOKEN}"
        -H "Accept: application/json"
        -w $'\n%{http_code}'
    )
    if [ -n "$extra_header" ]; then
        curl_args+=(-H "$extra_header")
    fi
    if [ -n "$body" ]; then
        curl_args+=(-H "Content-Type: application/json" -d "$body")
    fi

    local raw_resp=""
    if ! raw_resp=$(curl "${curl_args[@]}" "$url"); then
        msg_err "Koneksi ke Linode API gagal ($method $path)."
        return 1
    fi

    local http_code="${raw_resp##*$'\n'}"
    local resp_body="${raw_resp%$'\n'*}"

    if ! validate_uint "$http_code" || [ "$http_code" -ge 400 ]; then
        local err_detail
        err_detail=$(printf "%s" "$resp_body" | json_extract_errors)
        msg_err "Linode API error HTTP $http_code pada $method $path${err_detail:+ — $err_detail}"
        return 1
    fi

    printf "%s" "$resp_body"
}

# === POLLING ===
wait_instance_status() {
    local id="$1"
    local target="$2"
    local timeout="${3:-300}"
    if [ "$DRY_RUN" = "1" ]; then
        msg_info "[DRY-RUN] Menunggu instance #$id berstatus '$target' (timeout ${timeout}s)."
        return 0
    fi
    local elapsed=0
    local cur=""
    while [ "$elapsed" -le "$timeout" ]; do
        cur=$(api_call GET "/linode/instances/$id" | json_field "status")
        if [ "$cur" = "$target" ]; then
            return 0
        fi
        printf "\r  Menunggu status '%s' (saat ini: %-12s, %ds/%ds)..." "$target" "${cur:-?}" "$elapsed" "$timeout" >&2
        sleep "$POLL_INTERVAL"
        elapsed=$((elapsed + POLL_INTERVAL))
    done
    printf "\n" >&2
    msg_err "Timeout menunggu instance #$id mencapai status '$target' (terakhir: $cur)."
    return 1
}

wait_disk_ready() {
    local id="$1"
    local disk_id="$2"
    local timeout="${3:-300}"
    if [ "$DRY_RUN" = "1" ]; then
        msg_info "[DRY-RUN] Menunggu disk #$disk_id berstatus 'ready'."
        return 0
    fi
    local elapsed=0
    local cur=""
    while [ "$elapsed" -le "$timeout" ]; do
        cur=$(api_call GET "/linode/instances/$id/disks/$disk_id" | json_field "status")
        if [ "$cur" = "ready" ]; then
            return 0
        fi
        sleep 3
        elapsed=$((elapsed + 3))
    done
    msg_err "Timeout menunggu disk #$disk_id ready (status: $cur)."
    return 1
}

wait_disks_cleared() {
    local id="$1"
    local timeout="${2:-180}"
    if [ "$DRY_RUN" = "1" ]; then
        return 0
    fi
    local elapsed=0
    local remaining=""
    while [ "$elapsed" -le "$timeout" ]; do
        remaining=$(api_call GET "/linode/instances/$id/disks" | json_disk_ids || true)
        if [ -z "$remaining" ]; then
            return 0
        fi
        sleep 3
        elapsed=$((elapsed + 3))
    done
    msg_err "Timeout menunggu penghapusan disk lama selesai."
    return 1
}

wait_disk_deleted() {
    local id="$1"
    local target_disk_id="$2"
    local timeout="${3:-180}"
    if [ "$DRY_RUN" = "1" ]; then
        return 0
    fi
    local elapsed=0
    local ids=""
    while [ "$elapsed" -le "$timeout" ]; do
        ids=$(api_call GET "/linode/instances/$id/disks" | json_disk_ids || true)
        if ! printf "%s\n" "$ids" | grep -qx "$target_disk_id"; then
            return 0
        fi
        sleep 3
        elapsed=$((elapsed + 3))
    done
    msg_err "Timeout menunggu disk #$target_disk_id terhapus."
    return 1
}

# === HELPER INSTANCE & CONFIG ===
select_linode_id_interactive() {
    cmd_list
    printf "\nMasukkan Linode ID: "
    IFS= read -r LINODE_ID
    if ! validate_uint "$LINODE_ID"; then
        msg_err "Linode ID harus berupa angka."
        return 1
    fi
}

require_linode_id() {
    if [ -z "$LINODE_ID" ]; then
        if [ -t 0 ]; then
            select_linode_id_interactive || return 1
        else
            msg_err "Parameter --id <LINODE_ID> wajib diisi."
            return 1
        fi
    fi
    if ! validate_uint "$LINODE_ID"; then
        msg_err "LINODE_ID '$LINODE_ID' tidak valid (harus angka)."
        return 1
    fi
}

resolve_direct_disk_config() {
    local id="$1"
    if [ -n "$CONFIG_ID" ]; then
        printf "%s" "$CONFIG_ID"
        return 0
    fi
    if [ "$DRY_RUN" = "1" ] && [ -z "${LINODE_TOKEN:-}" ]; then
        printf "99999999"
        return 0
    fi
    local cfg_json
    cfg_json=$(api_call GET "/linode/instances/$id/configs")
    local found_id
    found_id=$(printf "%s" "$cfg_json" | json_find_direct_disk_config_id)
    if [ -z "$found_id" ]; then
        msg_err "Tidak ditemukan Configuration Profile dengan kernel 'linode/direct-disk' pada instance #$id."
        return 1
    fi
    printf "%s" "$found_id"
}

# === SUBCOMMAND: STACKSCRIPT-SYNC ===
sync_stackscript_internal() {
    if [ ! -f "$STACKSCRIPT_FILE" ]; then
        msg_err "File StackScript tidak ditemukan: $STACKSCRIPT_FILE"
        return 1
    fi

    local payload existing_id="" resp=""
    payload=$(json_build_stackscript_payload "$STACKSCRIPT_LABEL" "$STACKSCRIPT_FILE" "$BOOTSTRAP_IMAGE")

    if [ "$DRY_RUN" != "1" ] || [ -n "${LINODE_TOKEN:-}" ]; then
        local list_json
        list_json=$(api_call GET "/linode/stackscripts?page_size=100" "" 'X-Filter: {"mine": true}')
        existing_id=$(printf "%s" "$list_json" | json_find_stackscript_id_by_label "$STACKSCRIPT_LABEL" || true)
    fi

    if [ -n "$existing_id" ]; then
        msg_info "Memperbarui StackScript '$STACKSCRIPT_LABEL' (#$existing_id)..."
        resp=$(api_call PUT "/linode/stackscripts/$existing_id" "$payload")
        STACKSCRIPT_ID="$existing_id"
    else
        msg_info "Membuat StackScript privat baru '$STACKSCRIPT_LABEL'..."
        resp=$(api_call POST "/linode/stackscripts" "$payload")
        STACKSCRIPT_ID=$(printf "%s" "$resp" | json_field "id")
    fi

    if ! validate_uint "$STACKSCRIPT_ID"; then
        msg_err "Gagal mendapatkan StackScript ID dari respons Linode API."
        return 1
    fi
    msg_ok "StackScript siap digunakan: #$STACKSCRIPT_ID ($STACKSCRIPT_LABEL)"
}

cmd_stackscript_sync() {
    check_base_deps
    ensure_token
    sync_stackscript_internal
}

# === SUBCOMMAND: LIST ===
cmd_list() {
    check_base_deps
    ensure_token
    printf "\n%s=== DAFTAR LINODE INSTANCES ===%s\n" "$C_CYAN" "$C_RESET"
    if [ "$DRY_RUN" = "1" ] && [ -z "${LINODE_TOKEN:-}" ]; then
        api_call GET "/linode/instances" >/dev/null
        return 0
    fi
    local resp
    resp=$(api_call GET "/linode/instances?page_size=100")
    printf "%-10s %-24s %-12s %-14s %-10s %s\n" "ID" "LABEL" "STATUS" "REGION" "DISK" "IPv4"
    printf "%s\n" "--------------------------------------------------------------------------------"
    printf "%s" "$resp" | json_format_instances_table | while IFS=$'\t' read -r id label status region disk ip; do
        printf "%-10s %-24s %-12s %-14s %-10s %s\n" "$id" "$label" "$status" "$region" "$disk" "$ip"
    done
}

# === SUBCOMMAND: INSPECT ===
cmd_inspect() {
    check_base_deps
    ensure_token
    require_linode_id

    if [ "$DRY_RUN" = "1" ] && [ -z "${LINODE_TOKEN:-}" ]; then
        api_call GET "/linode/instances/$LINODE_ID" >/dev/null
        api_call GET "/linode/instances/$LINODE_ID/disks" >/dev/null
        api_call GET "/linode/instances/$LINODE_ID/configs" >/dev/null
        return 0
    fi

    local inst disks configs
    inst=$(api_call GET "/linode/instances/$LINODE_ID")
    disks=$(api_call GET "/linode/instances/$LINODE_ID/disks")
    configs=$(api_call GET "/linode/instances/$LINODE_ID/configs")

    printf "\n%s=== DETAIL INSTANCE #%s ===%s\n" "$C_CYAN" "$LINODE_ID" "$C_RESET"
    printf "  Label   : %s\n" "$(printf "%s" "$inst" | json_field "label")"
    printf "  Status  : %s\n" "$(printf "%s" "$inst" | json_field "status")"
    printf "  Region  : %s\n" "$(printf "%s" "$inst" | json_field "region")"
    printf "  Type    : %s\n" "$(printf "%s" "$inst" | json_field "type")"
    printf "  Max Disk: %s MiB\n" "$(printf "%s" "$inst" | json_field "specs.disk")"
    printf "  IPv4    : %s\n" "$(printf "%s" "$inst" | json_field "ipv4.0")"

    printf "\n%s[Disks]%s\n" "$C_BOLD" "$C_RESET"
    printf "%s" "$disks" | json_format_disks_table | while IFS=$'\t' read -r did dlabel dfs dsize dstat; do
        printf "  #%s | %-20s | fs=%-6s | %-10s | %s\n" "$did" "$dlabel" "$dfs" "$dsize" "$dstat"
    done

    printf "\n%s[Configuration Profiles]%s\n" "$C_BOLD" "$C_RESET"
    printf "%s" "$configs" | json_format_configs_table | while IFS=$'\t' read -r cid clabel ckern cvirt croot csda; do
        printf "  #%s | %-28s | kernel=%-18s | virt=%-8s | root=%-8s | %s\n" "$cid" "$clabel" "$ckern" "$cvirt" "$croot" "$csda"
    done
}

# === WIZARD KONFIGURASI REINSTALL.SH (INTERAKTIF) ===
prompt_reinstall_config_interactive() {
    printf "\n%s=== KONFIGURASI REINSTALL.SH (OPSI STACKSCRIPT UDF) ===%s\n" "$C_CYAN" "$C_RESET"
    printf "  1) Windows (ISO Resmi Microsoft — Preset Edisi)\n"
    printf "  2) Windows Custom ISO (--iso URL/Magnet)\n"
    printf "  3) Linux Distro (Debian, Ubuntu, Alpine, Rocky, Alma, dll.)\n"
    printf "  4) Custom DD Image (RAW / VHD / .gz / .xz / .zst)\n"
    printf "Pilih mode instalasi [1]: "
    local m_ch=""
    IFS= read -r m_ch
    case "$m_ch" in
        ""|1) REINSTALL_MODE="windows" ;;
        2)    REINSTALL_MODE="windows-iso" ;;
        3)    REINSTALL_MODE="linux" ;;
        4)    REINSTALL_MODE="dd" ;;
        *)    REINSTALL_MODE="windows" ;;
    esac

    case "$REINSTALL_MODE" in
        windows|windows-iso)
            printf "\nPilih Edisi Windows:\n"
            printf "  1) Windows 11 Pro [Default]\n"
            printf "  2) Windows 11 Enterprise LTSC 2024\n"
            printf "  3) Windows 11 IoT Enterprise LTSC 2024\n"
            printf "  4) Windows 10 Pro\n"
            printf "  5) Windows 10 Enterprise LTSC 2021\n"
            printf "  6) Windows Server 2025 ServerStandard\n"
            printf "  7) Windows Server 2022 ServerStandard\n"
            printf "  8) Windows Server 2019 ServerStandard\n"
            printf "  9) Input nama edisi kustom secara manual\n"
            printf "Pilihan [1]: "
            local w_ch=""
            IFS= read -r w_ch
            CUSTOM_WIN_IMAGE=""
            case "$w_ch" in
                ""|1) WIN_IMAGE="Windows 11 Pro" ;;
                2)    WIN_IMAGE="Windows 11 Enterprise LTSC 2024" ;;
                3)    WIN_IMAGE="Windows 11 IoT Enterprise LTSC 2024" ;;
                4)    WIN_IMAGE="Windows 10 Pro" ;;
                5)    WIN_IMAGE="Windows 10 Enterprise LTSC 2021" ;;
                6)    WIN_IMAGE="Windows Server 2025 ServerStandard" ;;
                7)    WIN_IMAGE="Windows Server 2022 ServerStandard" ;;
                8)    WIN_IMAGE="Windows Server 2019 ServerStandard" ;;
                9)
                    printf "Nama edisi Windows (--image-name): "
                    IFS= read -r CUSTOM_WIN_IMAGE
                    WIN_IMAGE="Windows 11 Pro"
                    ;;
                *)    WIN_IMAGE="Windows 11 Pro" ;;
            esac
            if [ "$REINSTALL_MODE" = "windows-iso" ]; then
                printf "URL / Magnet ISO Windows (--iso): "
                IFS= read -r CUSTOM_ISO_URL
            else
                printf "Bahasa Windows (en-us/en-gb/ja-jp/zh-cn/de-de/fr-fr/es-es/ko-kr/ru-ru) [en-us]: "
                local lang_in=""
                IFS= read -r lang_in
                WIN_LANG="${lang_in:-en-us}"
            fi
            printf "Username Windows [administrator]: "
            local u_in=""
            IFS= read -r u_in
            OS_USER="${u_in:-administrator}"
            OS_USER_SET=1
            printf "Port RDP [3389]: "
            local rp_in=""
            IFS= read -r rp_in
            RDP_PORT="${rp_in:-3389}"
            printf "Port SSH sementara Alpine [22]: "
            local sp_in=""
            IFS= read -r sp_in
            SSH_PORT="${sp_in:-22}"
            printf "Izinkan Ping (ICMP) di Firewall Windows? [Y/n]: "
            local p_in=""
            IFS= read -r p_in
            case "$p_in" in n|N|no|NO) ALLOW_PING=0 ;; *) ALLOW_PING=1 ;; esac
            ;;
        linux)
            printf "Distro Linux (debian/ubuntu/alpine/rocky/almalinux/centos/fedora/arch/kali/opensuse) [debian]: "
            local d_in=""
            IFS= read -r d_in
            LINUX_DISTRO="${d_in:-debian}"
            printf "Versi Distro (mis: 12, 24.04, 9, kosong=terbaru) [12]: "
            local v_in=""
            IFS= read -r v_in
            LINUX_VERSION="${v_in:-12}"
            printf "Username Linux [root]: "
            local u_in=""
            IFS= read -r u_in
            OS_USER="${u_in:-root}"
            OS_USER_SET=1
            printf "Port SSH [22]: "
            local sp_in=""
            IFS= read -r sp_in
            SSH_PORT="${sp_in:-22}"
            printf "SSH Public Key (opsional, kosongkan jika pakai password): "
            IFS= read -r SSH_KEY
            ;;
        dd)
            printf "URL / Magnet DD Image (--img): "
            IFS= read -r DD_IMG_URL
            printf "Port RDP (jika DD Windows) [3389]: "
            local rp_in=""
            IFS= read -r rp_in
            RDP_PORT="${rp_in:-3389}"
            ;;
    esac

    OS_PASS=""
    read_secret "Masukkan Password OS (juga dipakai SSH sementara Alpine): " OS_PASS
    printf "Auto-patch Intel NIC e1000 di reinstall.sh? [Y/n]: "
    local nic_in=""
    IFS= read -r nic_in
    case "$nic_in" in n|N|no|NO) AUTO_PATCH_NIC=0 ;; *) AUTO_PATCH_NIC=1 ;; esac
    printf "Auto-reboot ke Alpine Installer setelah reinstall.sh selesai? [Y/n]: "
    local rb_in=""
    IFS= read -r rb_in
    case "$rb_in" in n|N|no|NO) AUTO_REBOOT=0 ;; *) AUTO_REBOOT=1 ;; esac
}

# === SUBCOMMAND: DEPLOY (ZERO-LISH DUAL-DISK + STACKSCRIPT + API) ===
cmd_deploy() {
    check_base_deps
    ensure_token
    require_linode_id
    validate_reinstall_options || return 1

    if [ -z "$OS_PASS" ]; then
        if [ "$DRY_RUN" = "1" ]; then
            OS_PASS="DryRunWinPass123!"
        elif [ "$REINSTALL_MODE" = "linux" ] && [ -n "$SSH_KEY" ]; then
            : # Mode linux dengan SSH key boleh tanpa password
        elif [ "$REINSTALL_MODE" = "dd" ]; then
            OS_PASS=$(generate_strong_password)
            msg_info "Password SSH sementara Alpine (mode DD) dibuat otomatis."
        else
            read_secret "Masukkan password Target OS (juga dipakai SSH Alpine): " OS_PASS
            [ -z "$OS_PASS" ] && { msg_err "Password OS wajib diisi."; return 1; }
        fi
    fi

    if [ -z "$ROOT_PASS" ]; then
        ROOT_PASS=$(generate_strong_password)
        msg_info "Password root sementara untuk bootstrap Debian dibuat otomatis."
    fi

    # 1. Sinkronkan StackScript jika --stackscript-id belum diberikan
    if [ -z "$STACKSCRIPT_ID" ]; then
        sync_stackscript_internal
    elif ! validate_uint "$STACKSCRIPT_ID"; then
        msg_err "--stackscript-id harus berupa angka."
        return 1
    fi

    # 2. Ambil info instance, disk, config, dan ukuran minimal image Debian 12
    local inst_label="" inst_status="" max_disk="" inst_ip=""
    local disk_ids="" existing_direct_cfg="" old_bootstrap_cfgs="" img_min_size=1500

    if [ "$DRY_RUN" = "1" ] && [ -z "${LINODE_TOKEN:-}" ]; then
        inst_label="${CREATE_LABEL:-simulasi-vps}"
        inst_status="offline"
        max_disk="51200"
        inst_ip="203.0.113.10"
        if [ "$IS_FRESH_INSTANCE" = "0" ]; then
            inst_status="running"
            disk_ids="11111111"
        fi
    else
        local inst disks configs img_json fetched_img_sz
        inst=$(api_call GET "/linode/instances/$LINODE_ID")
        inst_label=$(printf "%s" "$inst" | json_field "label")
        inst_status=$(printf "%s" "$inst" | json_field "status")
        max_disk=$(printf "%s" "$inst" | json_field "specs.disk")
        inst_ip=$(printf "%s" "$inst" | json_field "ipv4.0")

        disks=$(api_call GET "/linode/instances/$LINODE_ID/disks")
        disk_ids=$(printf "%s" "$disks" | json_disk_ids || true)

        configs=$(api_call GET "/linode/instances/$LINODE_ID/configs")
        existing_direct_cfg=$(printf "%s" "$configs" | json_find_primary_config_id "$BOOTSTRAP_CONFIG_LABEL" || true)
        old_bootstrap_cfgs=$(printf "%s" "$configs" | json_find_config_ids_by_label "$BOOTSTRAP_CONFIG_LABEL" || true)

        img_json=$(api_call GET "/images/$BOOTSTRAP_IMAGE" 2>/dev/null || true)
        fetched_img_sz=$(printf "%s" "$img_json" | json_field "size" 2>/dev/null || true)
        if validate_uint "$fetched_img_sz" && [ "$fetched_img_sz" -gt 0 ]; then
            img_min_size="$fetched_img_sz"
        fi
    fi

    local min_required_disk=25600
    if [ "$REINSTALL_MODE" = "linux" ] || [ "$REINSTALL_MODE" = "dd" ]; then
        min_required_disk=10240
    fi
    if ! validate_uint "$max_disk" || [ "$max_disk" -lt "$min_required_disk" ]; then
        msg_err "Kapasitas disk instance #$LINODE_ID (${max_disk:-?} MiB) kurang dari batas minimal mode '$REINSTALL_MODE' (${min_required_disk} MiB)."
        return 1
    fi

    local disk_a_size=$((img_min_size + 2048))
    [ "$disk_a_size" -lt 4096 ] && disk_a_size=4096
    local disk_b_size=$((max_disk - disk_a_size))
    if [ "$disk_b_size" -lt 6144 ]; then
        msg_err "Sisa kapasitas untuk Disk B ($disk_b_size MiB) terlalu kecil."
        return 1
    fi

    local effective_os_label="${CUSTOM_WIN_IMAGE:-$WIN_IMAGE} ($WIN_LANG)"
    case "$REINSTALL_MODE" in
        windows-iso) effective_os_label="${CUSTOM_WIN_IMAGE:-$WIN_IMAGE} [ISO: $CUSTOM_ISO_URL]" ;;
        linux)       effective_os_label="$LINUX_DISTRO ${LINUX_VERSION:-latest} ($LINUX_EXTRA_FLAG)" ;;
        dd)          effective_os_label="Custom DD [$DD_IMG_URL]" ;;
    esac

    printf "\n%s=== RINGKASAN ZERO-LISH DEPLOY (STACKSCRIPT + LINODE API v4) ===%s\n" "$C_CYAN" "$C_RESET"
    printf "  Instance      : #%s (%s) [%s]\n" "$LINODE_ID" "$inst_label" "$inst_ip"
    printf "  StackScript   : #%s (%s)\n" "$STACKSCRIPT_ID" "$STACKSCRIPT_LABEL"
    printf "  Disk A (Temp) : %s MiB (%s + StackScript -> dihapus otomatis pasca Stage 1)\n" "$disk_a_size" "$BOOTSTRAP_IMAGE"
    printf "  Disk B (OS)   : %s MiB (raw) -> diperluas otomatis ke 100%% (%s MiB)\n" "$disk_b_size" "$max_disk"
    printf "  Mode / OS     : [%s] %s\n" "$REINSTALL_MODE" "$effective_os_label"
    printf "  User / Ports  : user=%s, pass=********, RDP=%s, SSH=%s, Ping=%s\n" "$OS_USER" "$RDP_PORT" "$SSH_PORT" "$ALLOW_PING"
    printf "  Opsi Stage 2  : auto_patch_nic=%s, auto_reboot=%s\n\n" "$AUTO_PATCH_NIC" "$AUTO_REBOOT"

    if [ "$IS_FRESH_INSTANCE" != "1" ]; then
        confirm_destructive "PERINGATAN: SEMUA DISK LAMA pada instance #$LINODE_ID ($inst_label) akan DIHAPUS PERMANEN!" "$LINODE_ID" || {
            msg_info "Dibatalkan oleh pengguna."
            return 1
        }
    fi

    # [1/9] Pastikan instance offline
    if [ "$inst_status" != "offline" ]; then
        msg_info "[1/9] Mematikan instance #$LINODE_ID..."
        api_call POST "/linode/instances/$LINODE_ID/shutdown" "{}" >/dev/null
        wait_instance_status "$LINODE_ID" "offline" 300
        printf "\n" >&2
    else
        msg_info "[1/9] Instance #$LINODE_ID sudah offline."
    fi

    # [2/9] Hapus disk lama & sisa config bootstrap lama
    msg_info "[2/9] Membersihkan disk lama dan config bootstrap lama..."
    if [ -n "$old_bootstrap_cfgs" ]; then
        for cid in $old_bootstrap_cfgs; do
            [ -z "$cid" ] && continue
            api_call DELETE "/linode/instances/$LINODE_ID/configs/$cid" >/dev/null || true
        done
    fi
    if [ -n "$disk_ids" ]; then
        for did in $disk_ids; do
            [ -z "$did" ] && continue
            msg_info "  Menghapus disk #$did..."
            api_call DELETE "/linode/instances/$LINODE_ID/disks/$did" >/dev/null
        done
        wait_disks_cleared "$LINODE_ID" 180
    fi

    # [3/9] Buat Disk A (Debian 12 + StackScript) & Disk B (raw)
    msg_info "[3/9] Membuat Disk A (Debian 12 + StackScript, ${disk_a_size} MiB) dan Disk B (raw, ${disk_b_size} MiB)..."
    local disk_a_payload disk_a_resp disk_a_id
    disk_a_payload=$(json_build_bootstrap_disk_payload "linud-bootstrap-temp" "$disk_a_size" "$BOOTSTRAP_IMAGE" "$STACKSCRIPT_ID")
    disk_a_resp=$(api_call POST "/linode/instances/$LINODE_ID/disks" "$disk_a_payload")
    disk_a_id=$(printf "%s" "$disk_a_resp" | json_field "id")

    local disk_b_payload disk_b_resp disk_b_id
    disk_b_payload=$(json_build_disk_payload "$DISK_LABEL" "$disk_b_size")
    disk_b_resp=$(api_call POST "/linode/instances/$LINODE_ID/disks" "$disk_b_payload")
    disk_b_id=$(printf "%s" "$disk_b_resp" | json_field "id")

    if ! validate_uint "$disk_a_id" || ! validate_uint "$disk_b_id"; then
        msg_err "Gagal mendapatkan ID Disk A atau Disk B dari API."
        return 1
    fi

    wait_disk_ready "$LINODE_ID" "$disk_a_id" 300
    wait_disk_ready "$LINODE_ID" "$disk_b_id" 300
    msg_ok "Disk A (#$disk_a_id) dan Disk B (#$disk_b_id) siap."

    # [4/9] Buat Config 1 (Bootstrap Stage) & Config 2 (Direct Disk Windows)
    msg_info "[4/9] Membuat Configuration Profile Bootstrap (#1) dan Direct Disk (#2)..."
    local cfg1_payload cfg1_resp cfg1_id
    cfg1_payload=$(json_build_bootstrap_config_payload "$BOOTSTRAP_CONFIG_LABEL" "$disk_a_id" "$disk_b_id")
    cfg1_resp=$(api_call POST "/linode/instances/$LINODE_ID/configs" "$cfg1_payload")
    cfg1_id=$(printf "%s" "$cfg1_resp" | json_field "id")

    local cfg2_payload cfg2_resp cfg2_id
    cfg2_payload=$(json_build_config_payload "$CONFIG_LABEL" "$disk_b_id")
    if [ -n "$existing_direct_cfg" ]; then
        cfg2_resp=$(api_call PUT "/linode/instances/$LINODE_ID/configs/$existing_direct_cfg" "$cfg2_payload")
        cfg2_id="$existing_direct_cfg"
    else
        cfg2_resp=$(api_call POST "/linode/instances/$LINODE_ID/configs" "$cfg2_payload")
        cfg2_id=$(printf "%s" "$cfg2_resp" | json_field "id")
    fi

    if ! validate_uint "$cfg1_id" || ! validate_uint "$cfg2_id"; then
        msg_err "Gagal membuat Configuration Profile Bootstrap atau Direct Disk."
        return 1
    fi
    msg_ok "Config Bootstrap (#$cfg1_id) dan Config Direct Disk (#$cfg2_id) tersimpan."

    # [5/9] Boot Config 1 (StackScript Stage 1 berjalan otomatis)
    msg_info "[5/9] Mem-boot Config Bootstrap (#$cfg1_id) — StackScript Stage 1 akan berjalan otomatis..."
    api_call POST "/linode/instances/$LINODE_ID/boot" "$(json_build_boot_payload "$cfg1_id")" >/dev/null
    wait_instance_status "$LINODE_ID" "running" 300
    printf "\n" >&2

    # [6/9] Tunggu StackScript selesai & mematikan VPS (poweroff -> offline)
    msg_info "[6/9] Menunggu StackScript selesai menyiapkan MBR + Debian + GRUB + Stage-2 di Disk B..."
    msg_info "      (Biasanya 3-7 menit; instance otomatis poweroff saat selesai. Log di VPS: /var/log/linud-bootstrap.log)"
    [ "$DRY_RUN" = "1" ] || sleep 15
    if ! wait_instance_status "$LINODE_ID" "offline" "$STAGE1_TIMEOUT"; then
        msg_err "Stage 1 belum mematikan instance dalam ${STAGE1_TIMEOUT}s. Disk A (#$disk_a_id) sengaja TIDAK dihapus agar Anda bisa mengecek /var/log/linud-bootstrap.log via SSH/LISH."
        return 1
    fi
    printf "\n" >&2
    msg_ok "StackScript Stage 1 selesai! Instance sudah offline dengan bersih."

    # [7/9] Hapus Config 1 & Disk A (4 GiB temp)
    msg_info "[7/9] Menghapus Config Bootstrap (#$cfg1_id) dan Disk A sementara (#$disk_a_id)..."
    api_call DELETE "/linode/instances/$LINODE_ID/configs/$cfg1_id" >/dev/null
    api_call DELETE "/linode/instances/$LINODE_ID/disks/$disk_a_id" >/dev/null
    wait_disk_deleted "$LINODE_ID" "$disk_a_id" 180
    msg_ok "Disk A sementara terhapus."

    # [8/9] Perluas Disk B (raw) ke 100% kapasitas specs.disk
    msg_info "[8/9] Memperluas Disk B (#$disk_b_id) ke 100% kapasitas (${max_disk} MiB)..."
    api_call POST "/linode/instances/$LINODE_ID/disks/$disk_b_id/resize" "$(json_build_resize_payload "$max_disk")" >/dev/null
    wait_disk_ready "$LINODE_ID" "$disk_b_id" 300
    msg_ok "Disk B (#$disk_b_id) kini berkapasitas penuh ${max_disk} MiB."

    # [9/9] Boot Config 2 (Direct Disk) -> Stage 2 -> Alpine -> watch-boot
    msg_info "[9/9] Mem-boot Config Direct Disk (#$cfg2_id) — Stage 2 akan menjalankan reinstall.sh secara otomatis..."
    CONFIG_ID="$cfg2_id"
    api_call POST "/linode/instances/$LINODE_ID/boot" "$(json_build_boot_payload "$cfg2_id")" >/dev/null
    wait_instance_status "$LINODE_ID" "running" 300
    printf "\n" >&2

    if [ "$AUTO_REBOOT" = "1" ]; then
        msg_info "Menjalankan pemantauan Auto Power On (watch-boot) untuk transisi pasca-Alpine..."
        [ "$DRY_RUN" = "1" ] || sleep 20
        cmd_watch_boot
        if [ "$REINSTALL_MODE" = "linux" ]; then
            msg_ok "Zero-LISH Deploy selesai! Login SSH ke ${OS_USER}@${inst_ip} -p ${SSH_PORT}."
        else
            msg_ok "Zero-LISH Deploy selesai! Pantau Windows/OS Setup di tab Glish (10-20 menit), lalu login RDP ke ${inst_ip}:${RDP_PORT} (user: ${OS_USER})."
        fi
    else
        msg_ok "Stage 2 disiapkan dengan AUTO_REBOOT=0. Login SSH ke root@${inst_ip} untuk memeriksa /var/log/linud-stage2.log lalu jalankan 'reboot' manual."
    fi
}

# === SUBCOMMAND: CREATE (1-COMMAND BUAT VPS BARU + DEPLOY WINDOWS) ===
cmd_create() {
    check_base_deps
    ensure_token

    if [ -z "$CREATE_REGION" ]; then
        if [ -t 0 ]; then
            if [ "$DRY_RUN" != "1" ] || [ -n "${LINODE_TOKEN:-}" ]; then
                printf "\n%s=== PILIH REGION LINODE ===%s\n" "$C_CYAN" "$C_RESET"
                api_call GET "/regions" | json_format_regions_brief | while IFS=$'\t' read -r rid rlbl; do
                    printf "  %-16s %s\n" "$rid" "$rlbl"
                done
            fi
            printf "Masukkan Region ID [ap-south]: "
            IFS= read -r CREATE_REGION
            [ -z "$CREATE_REGION" ] && CREATE_REGION="ap-south"
        else
            msg_err "Opsi --region <REGION_ID> wajib diisi pada mode non-interaktif."
            return 1
        fi
    fi

    if [ -z "$CREATE_TYPE" ]; then
        if [ -t 0 ]; then
            if [ "$DRY_RUN" != "1" ] || [ -n "${LINODE_TOKEN:-}" ]; then
                printf "\n%s=== PILIH TIPE / PLAN LINODE (MIN 25 GiB DISK) ===%s\n" "$C_CYAN" "$C_RESET"
                api_call GET "/linode/types" | json_format_types_brief | while IFS=$'\t' read -r tid tlbl tram tdisk tprice; do
                    printf "  %-18s %-20s %-12s %-14s %s\n" "$tid" "$tlbl" "$tram" "$tdisk" "$tprice"
                done
            fi
            printf "Masukkan Type ID [g6-standard-2]: "
            IFS= read -r CREATE_TYPE
            [ -z "$CREATE_TYPE" ] && CREATE_TYPE="g6-standard-2"
        else
            msg_err "Opsi --type <TYPE_ID> wajib diisi pada mode non-interaktif."
            return 1
        fi
    fi

    if [ -z "$CREATE_LABEL" ] && [ -t 0 ] && [ "$ASSUME_YES" != "1" ]; then
        printf "Label VPS baru [linud-windows]: "
        IFS= read -r CREATE_LABEL
        [ -z "$CREATE_LABEL" ] && CREATE_LABEL="linud-windows"
    fi

    printf "\n%s=== BUAT INSTANCE LINODE BARU ===%s\n" "$C_CYAN" "$C_RESET"
    printf "  Region : %s\n" "$CREATE_REGION"
    printf "  Type   : %s\n" "$CREATE_TYPE"
    printf "  Label  : %s\n\n" "${CREATE_LABEL:-<otomatis>}"

    confirm_destructive "Konfirmasi pembuatan VPS Linode baru (akan ditagih ke akun Linode Anda)?" "YA" || {
        msg_info "Dibatalkan oleh pengguna."
        return 1
    }

    msg_info "Membuat instance Linode kosong (booted=false)..."
    local create_payload create_resp new_id
    create_payload=$(json_build_create_instance_payload "$CREATE_REGION" "$CREATE_TYPE" "$CREATE_LABEL")
    create_resp=$(api_call POST "/linode/instances" "$create_payload")
    new_id=$(printf "%s" "$create_resp" | json_field "id")

    if ! validate_uint "$new_id"; then
        msg_err "Gagal mendapatkan ID instance baru dari Linode API."
        return 1
    fi

    LINODE_ID="$new_id"
    IS_FRESH_INSTANCE=1
    msg_ok "Instance baru dibuat: #$LINODE_ID. Menunggu provisioning selesai (status offline)..."
    wait_instance_status "$LINODE_ID" "offline" 300
    printf "\n" >&2

    cmd_deploy
}

# === HELPER RESOLVE RAW DISK ===
resolve_raw_disk_id() {
    local id="$1"
    if [ -n "$DISK_ID" ]; then
        if ! validate_uint "$DISK_ID"; then
            msg_err "--disk-id '$DISK_ID' tidak valid (harus angka)."
            return 1
        fi
        printf "%s" "$DISK_ID"
        return 0
    fi
    if [ "$DRY_RUN" = "1" ] && [ -z "${LINODE_TOKEN:-}" ]; then
        printf "99999999"
        return 0
    fi
    local disks_json found_disk
    disks_json=$(api_call GET "/linode/instances/$id/disks")
    found_disk=$(printf "%s" "$disks_json" | json_find_raw_disk_id || true)
    if ! validate_uint "$found_disk"; then
        msg_err "Tidak ditemukan disk bertipe 'raw' pada instance #$id. Jalankan 'disks-reset-raw --id $id' terlebih dahulu atau tentukan --disk-id."
        return 1
    fi
    printf "%s" "$found_disk"
}

# === SUBCOMMAND: DISKS-RESET-RAW (HAPUS DISK LAMA & BUAT DISK RAW PENUH) ===
cmd_disks_reset_raw() {
    check_base_deps
    ensure_token
    require_linode_id

    local inst_label="" inst_status="" max_disk="" inst_ip="" disk_ids=""
    if [ "$DRY_RUN" = "1" ] && [ -z "${LINODE_TOKEN:-}" ]; then
        inst_label="simulasi-vps"
        inst_status="running"
        max_disk="51200"
        inst_ip="<IP_VPS>"
        disk_ids="11111111"
    else
        local inst disks
        inst=$(api_call GET "/linode/instances/$LINODE_ID")
        inst_label=$(printf "%s" "$inst" | json_field "label")
        inst_status=$(printf "%s" "$inst" | json_field "status")
        max_disk=$(printf "%s" "$inst" | json_field "specs.disk")
        inst_ip=$(printf "%s" "$inst" | json_field "ipv4.0")

        disks=$(api_call GET "/linode/instances/$LINODE_ID/disks")
        disk_ids=$(printf "%s" "$disks" | json_disk_ids || true)
    fi

    if ! validate_uint "$max_disk" || [ "$max_disk" -le 0 ]; then
        msg_err "Gagal membaca kapasitas specs.disk untuk instance #$LINODE_ID."
        return 1
    fi

    printf "\n%s=== RESET STORAGE -> 1 DISK RAW PENUH ===%s\n" "$C_CYAN" "$C_RESET"
    printf "  Instance    : #%s (%s) [%s]\n" "$LINODE_ID" "$inst_label" "$inst_ip"
    printf "  Status Awal : %s\n" "$inst_status"
    printf "  Disk Baru   : label='%s', type='raw', size=%s MiB (100%%)\n\n" "$DISK_LABEL" "$max_disk"

    confirm_destructive "PERINGATAN: SEMUA DISK LAMA pada instance #$LINODE_ID ($inst_label) akan DIHAPUS PERMANEN!" "$LINODE_ID" || {
        msg_info "Dibatalkan oleh pengguna."
        return 1
    }

    if [ "$inst_status" != "offline" ]; then
        msg_info "[1/3] Mematikan instance #$LINODE_ID..."
        api_call POST "/linode/instances/$LINODE_ID/shutdown" "{}" >/dev/null
        wait_instance_status "$LINODE_ID" "offline" 300
        printf "\n" >&2
    else
        msg_info "[1/3] Instance #$LINODE_ID sudah offline."
    fi

    msg_info "[2/3] Menghapus semua disk lama..."
    if [ -n "$disk_ids" ]; then
        for did in $disk_ids; do
            [ -z "$did" ] && continue
            msg_info "  Menghapus disk #$did..."
            api_call DELETE "/linode/instances/$LINODE_ID/disks/$did" >/dev/null
        done
        wait_disks_cleared "$LINODE_ID" 180
    else
        msg_info "  Tidak ada disk lama yang perlu dihapus."
    fi

    msg_info "[3/3] Membuat disk RAW baru (label='$DISK_LABEL', size=${max_disk} MiB)..."
    local disk_payload disk_resp new_disk_id
    disk_payload=$(json_build_disk_payload "$DISK_LABEL" "$max_disk")
    disk_resp=$(api_call POST "/linode/instances/$LINODE_ID/disks" "$disk_payload")
    new_disk_id=$(printf "%s" "$disk_resp" | json_field "id")
    if ! validate_uint "$new_disk_id"; then
        msg_err "Gagal mendapatkan disk_id baru dari respons API."
        return 1
    fi
    wait_disk_ready "$LINODE_ID" "$new_disk_id" 300
    DISK_ID="$new_disk_id"
    msg_ok "Disk RAW #$new_disk_id (label='$DISK_LABEL', ${max_disk} MiB) siap."
}

# === SUBCOMMAND: CONFIG-DIRECT (ATUR CONFIGURATION PROFILE DIRECT DISK + HELPERS OFF) ===
cmd_config_direct() {
    check_base_deps
    ensure_token
    require_linode_id

    local target_disk_id
    target_disk_id=$(resolve_raw_disk_id "$LINODE_ID")

    local existing_cfg=""
    if [ -n "$CONFIG_ID" ]; then
        if ! validate_uint "$CONFIG_ID"; then
            msg_err "--config-id '$CONFIG_ID' tidak valid (harus angka)."
            return 1
        fi
        existing_cfg="$CONFIG_ID"
    elif [ "$DRY_RUN" != "1" ] || [ -n "${LINODE_TOKEN:-}" ]; then
        local configs
        configs=$(api_call GET "/linode/instances/$LINODE_ID/configs")
        existing_cfg=$(printf "%s" "$configs" | json_find_primary_config_id "$BOOTSTRAP_CONFIG_LABEL" || true)
    fi

    msg_info "Mengatur Configuration Profile Direct Disk (Full Virtualization, /dev/sda=#$target_disk_id, semua Helpers OFF)..."
    local cfg_payload cfg_resp final_cfg_id
    cfg_payload=$(json_build_config_payload "$CONFIG_LABEL" "$target_disk_id")
    if [ -n "$existing_cfg" ]; then
        cfg_resp=$(api_call PUT "/linode/instances/$LINODE_ID/configs/$existing_cfg" "$cfg_payload")
        final_cfg_id="$existing_cfg"
    else
        cfg_resp=$(api_call POST "/linode/instances/$LINODE_ID/configs" "$cfg_payload")
        final_cfg_id=$(printf "%s" "$cfg_resp" | json_field "id")
    fi
    if ! validate_uint "$final_cfg_id"; then
        msg_err "Gagal menyimpan Configuration Profile Direct Disk."
        return 1
    fi
    CONFIG_ID="$final_cfg_id"
    msg_ok "Configuration Profile #$final_cfg_id tersimpan (Direct Disk, Full Virtualization, /dev/sda=#$target_disk_id, semua Helpers OFF)."
}

# === SUBCOMMAND: RESCUE (BOOT RESCUE MODE DENGAN /dev/sda = DISK RAW) ===
cmd_rescue() {
    check_base_deps
    ensure_token
    require_linode_id

    local target_disk_id
    target_disk_id=$(resolve_raw_disk_id "$LINODE_ID")

    msg_info "Mem-boot instance #$LINODE_ID ke Rescue Mode (Finnix) dengan /dev/sda = disk #$target_disk_id dan /dev/sdb = None..."
    local rescue_payload
    rescue_payload=$(json_build_rescue_payload "$target_disk_id")
    api_call POST "/linode/instances/$LINODE_ID/rescue" "$rescue_payload" >/dev/null
    wait_instance_status "$LINODE_ID" "running" 300
    printf "\n" >&2
    msg_ok "Instance #$LINODE_ID berhasil masuk Rescue Mode dengan disk RAW #$target_disk_id terpasang di /dev/sda."
}

# === SUBCOMMAND: PREPARE-LINODE (GABUNGAN: DISKS-RESET-RAW + CONFIG-DIRECT + RESCUE) ===
cmd_prepare_linode() {
    check_base_deps
    ensure_token
    require_linode_id

    cmd_disks_reset_raw
    cmd_config_direct
    cmd_rescue

    printf "\nTip: Gunakan subcommand 'deploy' jika ingin alur otomatis tanpa Weblish/Rescue Mode.\n\n"
}

# === SUBCOMMAND: BOOT-DIRECT (TAHAP 4) ===
cmd_boot_direct() {
    check_base_deps
    ensure_token
    require_linode_id

    local target_cfg
    target_cfg=$(resolve_direct_disk_config "$LINODE_ID")
    local cur_status="unknown"
    if [ "$DRY_RUN" != "1" ] || [ -n "${LINODE_TOKEN:-}" ]; then
        cur_status=$(api_call GET "/linode/instances/$LINODE_ID" | json_field "status")
    fi

    if [ "$cur_status" != "offline" ]; then
        msg_info "Mematikan instance #$LINODE_ID terlebih dahulu (status saat ini: $cur_status)..."
        api_call POST "/linode/instances/$LINODE_ID/shutdown" "{}" >/dev/null
        wait_instance_status "$LINODE_ID" "offline" 300
        printf "\n" >&2
    fi

    msg_info "Mem-boot instance #$LINODE_ID dengan Direct Disk config #$target_cfg..."
    local boot_payload
    boot_payload=$(json_build_boot_payload "$target_cfg")
    api_call POST "/linode/instances/$LINODE_ID/boot" "$boot_payload" >/dev/null
    wait_instance_status "$LINODE_ID" "running" 300
    printf "\n" >&2
    msg_ok "Instance #$LINODE_ID berhasil booting ke profile Direct Disk (#$target_cfg)."
}

# === SUBCOMMAND: WATCH-BOOT (TAHAP 7 AUTO POWER ON) ===
cmd_watch_boot() {
    check_base_deps
    ensure_token
    require_linode_id

    local target_cfg
    target_cfg=$(resolve_direct_disk_config "$LINODE_ID")

    if [ "$DRY_RUN" = "1" ]; then
        msg_info "[DRY-RUN] Akan memantau status instance #$LINODE_ID setiap ${POLL_INTERVAL}s (maks ${POLL_TIMEOUT}s, max-boots=${MAX_BOOTS})."
        msg_info "[DRY-RUN] Jika status menjadi 'offline', otomatis memanggil POST /linode/instances/$LINODE_ID/boot dengan config_id=$target_cfg."
        api_call POST "/linode/instances/$LINODE_ID/boot" "$(json_build_boot_payload "$target_cfg")" >/dev/null
        return 0
    fi

    msg_info "Memantau instance #$LINODE_ID setiap ${POLL_INTERVAL}s (timeout ${POLL_TIMEOUT}s, max-boots=${MAX_BOOTS})..."
    msg_info "Jika Alpine Installer selesai reboot dan instance berhenti di 'offline', Power On otomatis dijalankan."

    local elapsed=0
    local boots_done=0
    local cur_status=""
    while [ "$elapsed" -le "$POLL_TIMEOUT" ]; do
        cur_status=$(api_call GET "/linode/instances/$LINODE_ID" | json_field "status")
        if [ "$cur_status" = "offline" ]; then
            printf "\n" >&2
            boots_done=$((boots_done + 1))
            msg_warn "Instance #$LINODE_ID terdeteksi OFFLINE (boot #${boots_done}/${MAX_BOOTS}). Memicu Power On Direct Disk (#$target_cfg)..."
            local boot_payload
            boot_payload=$(json_build_boot_payload "$target_cfg")
            api_call POST "/linode/instances/$LINODE_ID/boot" "$boot_payload" >/dev/null
            wait_instance_status "$LINODE_ID" "running" 300
            printf "\n" >&2
            if [ "$boots_done" -ge "$MAX_BOOTS" ]; then
                msg_ok "Windows Setup sekarang sedang berjalan! Pantau melalui tab Glish di LISH Console."
                return 0
            fi
        fi
        printf "\r  Status saat ini: %-12s (%ds/%ds)..." "${cur_status:-?}" "$elapsed" "$POLL_TIMEOUT" >&2
        sleep "$POLL_INTERVAL"
        elapsed=$((elapsed + POLL_INTERVAL))
    done

    printf "\n" >&2
    msg_err "Timeout memantau instance #$LINODE_ID setelah ${POLL_TIMEOUT}s."
    return 1
}

# === HELPER SSH UNTUK FALLBACK AUTO-INSTALL ===
wait_ssh_ready() {
    local host="$1"
    local port="$2"
    local user="$3"
    local timeout="${4:-300}"
    if [ "$DRY_RUN" = "1" ]; then
        msg_info "[DRY-RUN] Menunggu SSH $user@$host:$port siap."
        return 0
    fi
    local elapsed=0
    while [ "$elapsed" -le "$timeout" ]; do
        if timeout 4 bash -c "exec 3<>/dev/tcp/$host/$port" >/dev/null 2>&1; then
            return 0
        fi
        printf "\r  Menunggu port SSH %s:%s terbuka (%ds/%ds)..." "$host" "$port" "$elapsed" "$timeout" >&2
        sleep 5
        elapsed=$((elapsed + 5))
    done
    printf "\n" >&2
    msg_err "Timeout menunggu SSH di $host:$port."
    return 1
}

run_ssh_cmd() {
    local user="$1"
    local host="$2"
    local port="$3"
    local pass="${4:-}"
    local remote_cmd="$5"

    if [ "$DRY_RUN" = "1" ]; then
        printf "%s[DRY-RUN]%s ssh -p %s %s@%s -- %s\n" "$C_CYAN" "$C_RESET" "$port" "$user" "$host" "$remote_cmd" >&2
        return 0
    fi

    local ssh_opts=(
        -p "$port"
        -o StrictHostKeyChecking=accept-new
        -o ConnectTimeout=10
    )

    if [ -n "$pass" ] && command -v sshpass >/dev/null 2>&1; then
        SSHPASS="$pass" sshpass -e ssh "${ssh_opts[@]}" "$user@$host" "$remote_cmd"
    else
        ssh "${ssh_opts[@]}" "$user@$host" "$remote_cmd"
    fi
}

upload_and_run_script() {
    local local_file="$1"
    local user="$2"
    local host="$3"
    local port="$4"
    local pass="${5:-}"
    local env_prefix="$6"
    local runner="${7:-bash}"

    if [ "$DRY_RUN" = "1" ]; then
        printf "%s[DRY-RUN]%s Upload %s -> %s@%s:%s (%s %s ...)\n" "$C_CYAN" "$C_RESET" "$local_file" "$user" "$host" "$port" "$env_prefix" "$runner" >&2
        return 0
    fi

    if [ ! -f "$local_file" ]; then
        msg_err "File skrip lokal tidak ditemukan: $local_file"
        return 1
    fi

    local ssh_opts=(
        -p "$port"
        -o StrictHostKeyChecking=accept-new
        -o ConnectTimeout=10
    )

    local remote_exec="cat > /tmp/linud_remote.sh && chmod +x /tmp/linud_remote.sh && ${env_prefix} ${runner} /tmp/linud_remote.sh"
    if [ -n "$pass" ] && command -v sshpass >/dev/null 2>&1; then
        SSHPASS="$pass" sshpass -e ssh "${ssh_opts[@]}" "$user@$host" "$remote_exec" < "$local_file"
    else
        ssh "${ssh_opts[@]}" "$user@$host" "$remote_exec" < "$local_file"
    fi
}

# === SUBCOMMAND: AUTO-INSTALL (CADANGAN: RESCUE MODE + SSH) ===
cmd_auto_install() {
    check_base_deps
    ensure_token
    require_linode_id

    if ! validate_port "$RDP_PORT" || ! validate_port "$SSH_PORT"; then
        msg_err "Port RDP ($RDP_PORT) atau SSH ($SSH_PORT) tidak valid (1-65535)."
        return 1
    fi

    if [ -z "$ROOT_PASS" ]; then
        if [ "$DRY_RUN" = "1" ]; then
            ROOT_PASS="DryRunRootPass!"
        else
            read_secret "Masukkan password root sementara untuk Debian Rescue: " ROOT_PASS
            [ -z "$ROOT_PASS" ] && { msg_err "Password root sementara wajib diisi."; return 1; }
        fi
    fi

    if [ -z "$OS_PASS" ]; then
        if [ "$DRY_RUN" = "1" ]; then
            OS_PASS="DryRunWinPass!"
        else
            read_secret "Masukkan password Administrator Windows (juga dipakai SSH Alpine): " OS_PASS
            [ -z "$OS_PASS" ] && { msg_err "Password Windows wajib diisi."; return 1; }
        fi
    fi

    if [ "$SKIP_PREPARE" != "1" ]; then
        cmd_prepare_linode
    fi

    local inst_ip="<IP_VPS>"
    if [ "$DRY_RUN" != "1" ] || [ -n "${LINODE_TOKEN:-}" ]; then
        inst_ip=$(api_call GET "/linode/instances/$LINODE_ID" | json_field "ipv4.0")
    fi

    printf "\n%s=== FASE SSH RESCUE MODE ===%s\n" "$C_CYAN" "$C_RESET"
    if [ "$DRY_RUN" != "1" ]; then
        msg_info "Pastikan Anda sudah menyalakan SSH di LISH Console Finnix (passwd + permit root + start ssh)."
        printf "Tekan [Enter] setelah SSH Rescue Mode di %s siap..." "$inst_ip"
        IFS= read -r _dummy
    fi
    wait_ssh_ready "$inst_ip" 22 root 180

    # Auto-deteksi target disk di Rescue Mode (/dev/sdb atau /dev/sdc) jika diset 'auto'
    local resolved_rescue_disk="$TARGET_DISK_RESCUE"
    if [ "$resolved_rescue_disk" = "auto" ]; then
        if [ "$DRY_RUN" = "1" ]; then
            resolved_rescue_disk="/dev/sdb"
        else
            resolved_rescue_disk=$(run_ssh_cmd root "$inst_ip" 22 "" 'if [ -b /dev/sdb ]; then echo /dev/sdb; elif [ -b /dev/sdc ]; then echo /dev/sdc; else echo /dev/sda; fi')
            resolved_rescue_disk="${resolved_rescue_disk//$'\r'/}"
        fi
        msg_info "Target disk Rescue Mode terdeteksi: $resolved_rescue_disk"
    fi

    msg_info "Menjalankan persiapan partisi MBR + Debian 12 + GRUB di Rescue Mode..."
    local rescue_env
    printf -v rescue_env 'TARGET_DISK=%q ROOT_PASS=%q' "$resolved_rescue_disk" "$ROOT_PASS"
    upload_and_run_script "$SCRIPT_DIR/rescue-prepare-debian.sh" root "$inst_ip" 22 "" "$rescue_env" "bash"

    msg_info "Mem-boot instance #$LINODE_ID ke profile Direct Disk..."
    cmd_boot_direct
    wait_ssh_ready "$inst_ip" 22 root 240

    msg_info "Menjalankan persiapan bin456789/reinstall (dengan auto-patch Intel NIC) di Debian..."
    local effective_win_img="${CUSTOM_WIN_IMAGE:-$WIN_IMAGE}"
    local win_env
    printf -v win_env 'WINDOWS_IMAGE=%q WINDOWS_LANG=%q WINDOWS_USER=%q WINDOWS_PASS=%q WINDOWS_RDP_PORT=%q WINDOWS_SSH_PORT=%q WINDOWS_ALLOW_PING=%q' \
        "$effective_win_img" "$WIN_LANG" "$OS_USER" "$OS_PASS" "$RDP_PORT" "$SSH_PORT" "$ALLOW_PING"
    upload_and_run_script "$SCRIPT_DIR/install-windows.sh" root "$inst_ip" 22 "$ROOT_PASS" "$win_env" "bash"

    msg_info "Me-reboot Debian untuk masuk ke Alpine Installer..."
    run_ssh_cmd root "$inst_ip" 22 "$ROOT_PASS" "reboot" || true

    msg_info "Menunggu Alpine Installer ($OS_USER@$inst_ip:$SSH_PORT) aktif..."
    [ "$DRY_RUN" = "1" ] || sleep 15
    if wait_ssh_ready "$inst_ip" "$SSH_PORT" "$OS_USER" 300; then
        msg_info "Memeriksa status /trans.sh di Alpine Installer..."
        if [ "$DRY_RUN" = "1" ]; then
            upload_and_run_script "$SCRIPT_DIR/fix-intel-nic-and-retry.sh" "$OS_USER" "$inst_ip" "$SSH_PORT" "$OS_PASS" "" "sh"
        else
            if run_ssh_cmd "$OS_USER" "$inst_ip" "$SSH_PORT" "$OS_PASS" "test -f /trans.sh"; then
                if run_ssh_cmd "$OS_USER" "$inst_ip" "$SSH_PORT" "$OS_PASS" "ps 2>/dev/null | grep -q '[t]rans.sh'"; then
                    msg_info "/trans.sh sedang berjalan di Alpine. Anda dapat memantau via LISH/SSH."
                elif run_ssh_cmd "$OS_USER" "$inst_ip" "$SSH_PORT" "$OS_PASS" "grep -q '^[[:space:]]*add_driver_intel_nic$' /trans.sh"; then
                    msg_warn "/trans.sh ditemukan tidak aktif dan masih memanggil add_driver_intel_nic."
                    if confirm_destructive "Terapkan fix-intel-nic-and-retry.sh sekarang?" "YA"; then
                        upload_and_run_script "$SCRIPT_DIR/fix-intel-nic-and-retry.sh" "$OS_USER" "$inst_ip" "$SSH_PORT" "$OS_PASS" "" "sh"
                    fi
                fi
            fi
        fi
    fi

    msg_info "Mengaktifkan pemantauan Auto Power On (watch-boot) untuk Windows Setup..."
    cmd_watch_boot

    msg_ok "Alur instalasi selesai! Setelah Windows Setup selesai (10-20 menit), login RDP ke ${inst_ip}:${RDP_PORT} (user: ${OS_USER})."
}

# === HELP & MENU ===
show_usage() {
    cat <<EOF
Linode API v4 + StackScript Orchestrator (Linud)

Penggunaan:
  $(basename "$0") <subcommand> [opsi]
  $(basename "$0")                      (Menu interaktif)

Subcommand Utama (Zero-LISH — Direkomendasikan):
  deploy           --id <ID> [opsi]     1-perintah deploy Windows (StackScript + Dual-Disk + Resize 100%)
  create           [opsi]               1-perintah buat VPS Linode baru + langsung deploy Windows
  stackscript-sync                      Upload / perbarui StackScript ke akun Linode Anda
  list                                  Tampilkan daftar instance Linode
  inspect          --id <ID>            Detail instance, disk, dan config profile

Subcommand Cadangan & Kontrol Granular (Storage / Config / Rescue):
  disks-reset-raw  --id <ID> [opsi]     Shutdown -> hapus semua disk lama -> buat 1 disk RAW penuh
  config-direct    --id <ID> [opsi]     Atur Configuration Profile (Full virt, Direct Disk, /dev/sda, semua Helpers OFF)
  rescue           --id <ID> [opsi]     Boot ke Rescue Mode (Finnix) dengan /dev/sda = disk RAW, /dev/sdb = None
  prepare-linode   --id <ID> [opsi]     Jalankan 3 langkah di atas sekaligus (disks-reset-raw + config-direct + rescue)
  boot-direct      --id <ID> [opsi]     Tahap 4: boot instance memakai profile Direct Disk
  watch-boot       --id <ID> [opsi]     Tahap 7: pantau & auto Power On saat offline pasca-Alpine
  auto-install     --id <ID> [opsi]     Orkestrasi Rescue Mode + SSH

Opsi Umum:
  --id <LINODE_ID>       ID instance Linode target
  --disk-id <DISK_ID>    ID disk RAW spesifik untuk config-direct / rescue (default: auto-deteksi disk raw)
  --stackscript-id <ID>  Gunakan StackScript ID spesifik (default: otomatis via stackscript-sync)
  --disk-label <LABEL>   Label disk raw baru (default: system)
  --config-id <CFG_ID>   Gunakan Config ID spesifik untuk config-direct / boot-direct / watch-boot
  --interval <DETIK>     Interval polling (default: 10)
  --timeout <DETIK>      Timeout polling watch-boot (default: 1800)
  --stage1-timeout <S>   Timeout Stage 1 StackScript sebelum gagal (default: 1200)
  --max-boots <N>        Jumlah auto-boot di watch-boot (default: 1)
  --yes                  Lewati konfirmasi interaktif (hati-hati!)
  --dry-run              Tampilkan request API & SSH tanpa mengeksekusi perubahan

Opsi Khusus deploy / create / auto-install (diteruskan ke UDF StackScript):
  --mode <MODE>          Mode reinstall: windows | windows-iso | linux | dd (default: windows)
  --image <NAMA>         Edisi Windows (default: "Windows 11 Pro"; edisi non-preset otomatis masuk custom_win_image)
  --custom-image <NAMA>  Override nama edisi Windows secara eksplisit
  --lang <KODE>          Bahasa Windows (default: en-us)
  --os-user <USER>       Username Target OS (alias: --win-user; default: administrator / root untuk linux)
  --os-pass <PASS>       Password Target OS & Alpine SSH (alias: --win-pass)
  --custom-iso <URL>     URL/Magnet ISO Windows untuk --mode windows-iso
  --distro <DISTRO>      Distro Linux untuk --mode linux (default: debian)
  --distro-ver <VER>     Versi distro Linux (default: 12)
  --distro-flag <FLAG>   Flag tambahan Linux: none | --minimal (default: none)
  --dd-img <URL>         URL/Magnet DD image untuk --mode dd
  --ssh-key <PUBKEY>     SSH Public Key opsional (mode linux & akses darurat Debian Stage 2)
  --root-pass <PASS>     Password root sementara Debian (kosong = random kuat pada deploy)
  --rdp-port <PORT>      Port RDP Windows (default: 3389)
  --ssh-port <PORT>      Port SSH / Alpine SSH (default: 22)
  --no-ping              Nonaktifkan rule ICMP Ping firewall Windows
  --no-patch-nic         Nonaktifkan auto-patch Intel NIC e1000 di reinstall.sh
  --no-auto-reboot       Jangan reboot otomatis setelah reinstall.sh selesai di Stage 2
  --mirror <URL>         Mirror APT Debian (default: http://deb.debian.org/debian)
  --region <ID>          Region Linode untuk 'create' (mis: ap-south, us-east)
  --type <ID>            Plan/Type Linode untuk 'create' (mis: g6-standard-2)
  --label <LABEL>        Label VPS baru untuk 'create'
  --target-disk <DEV>    Target disk Rescue Mode untuk auto-install (default: auto)
  --skip-prepare         Lewati prepare-linode pada auto-install

Environment Variable:
  LINODE_TOKEN           Personal Access Token Linode API v4
                         Scopes diperlukan: Linodes (Read/Write) & StackScripts (Read/Write)
EOF
}

interactive_menu() {
    check_base_deps
    ensure_token
    while true; do
        printf "\n%s╔══════════════════════════════════════════════════════════════════════╗%s\n" "$C_CYAN" "$C_RESET"
        printf "%s║       LINUD API — Linode StackScript & API v4 Orchestrator           ║%s\n" "$C_CYAN" "$C_RESET"
        printf "%s╚══════════════════════════════════════════════════════════════════════╝%s\n" "$C_CYAN" "$C_RESET"
        printf "  %s1)%s [Zero-LISH] Deploy Windows ke VPS yang Ada (StackScript + API)\n" "$C_GREEN" "$C_RESET"
        printf "  %s2)%s [Zero-LISH] Buat VPS Linode Baru + Deploy Windows (1-Command)\n" "$C_GREEN" "$C_RESET"
        printf "  %s3)%s Sinkronkan StackScript ke Akun Linode (stackscript-sync)\n" "$C_CYAN" "$C_RESET"
        printf "  %s4)%s Daftar Linode Instances (list)\n" "$C_CYAN" "$C_RESET"
        printf "  %s5)%s Inspeksi Disk & Config Instance (inspect)\n" "$C_CYAN" "$C_RESET"
        printf "  %s6)%s [Granular]  Hapus Disk Lama & Buat Disk RAW Penuh (disks-reset-raw)\n" "$C_YELLOW" "$C_RESET"
        printf "  %s7)%s [Granular]  Atur Configuration Profile Direct Disk (config-direct)\n" "$C_YELLOW" "$C_RESET"
        printf "  %s8)%s [Granular]  Boot ke Rescue Mode pada Disk RAW (rescue)\n" "$C_YELLOW" "$C_RESET"
        printf "  %s9)%s [Gabungan]  Siapkan Disk RAW + Direct Disk + Rescue Mode (prepare-linode)\n" "$C_YELLOW" "$C_RESET"
        printf " %s10)%s [Kontrol]   Boot Instance ke Direct Disk (boot-direct)\n" "$C_YELLOW" "$C_RESET"
        printf " %s11)%s [Kontrol]   Watch & Auto Power On pasca-Alpine (watch-boot)\n" "$C_YELLOW" "$C_RESET"
        printf " %s12)%s [Cadangan]  Orkestrasi Rescue Mode + SSH (auto-install)\n" "$C_YELLOW" "$C_RESET"
        printf "  %s0)%s Keluar\n" "$C_DIM" "$C_RESET"
        printf "Pilihan [0-12]: "
        local ch=""
        IFS= read -r ch
        case "$ch" in
            1)  LINODE_ID=""; IS_FRESH_INSTANCE=0; prompt_reinstall_config_interactive; cmd_deploy ;;
            2)  LINODE_ID=""; CREATE_REGION=""; CREATE_TYPE=""; CREATE_LABEL=""; prompt_reinstall_config_interactive; cmd_create ;;
            3)  cmd_stackscript_sync ;;
            4)  cmd_list ;;
            5)  LINODE_ID=""; cmd_inspect ;;
            6)  LINODE_ID=""; DISK_ID=""; cmd_disks_reset_raw ;;
            7)  LINODE_ID=""; DISK_ID=""; CONFIG_ID=""; cmd_config_direct ;;
            8)  LINODE_ID=""; DISK_ID=""; cmd_rescue ;;
            9)  LINODE_ID=""; DISK_ID=""; CONFIG_ID=""; cmd_prepare_linode ;;
            10) LINODE_ID=""; CONFIG_ID=""; cmd_boot_direct ;;
            11) LINODE_ID=""; CONFIG_ID=""; cmd_watch_boot ;;
            12) LINODE_ID=""; cmd_auto_install ;;
            0|"") exit 0 ;;
            *) msg_err "Pilihan tidak valid." ;;
        esac
    done
}

require_opt_val() {
    if [ "$2" -lt 2 ] || [ -z "${3:-}" ]; then
        msg_err "Opsi '$1' membutuhkan nilai."
        exit 1
    fi
}

# === PARSER ARGUMEN ===
main() {
    if [ $# -eq 0 ]; then
        interactive_menu
        exit 0
    fi

    local subcmd="$1"
    shift || true

    case "$subcmd" in
        -h|--help|help)
            show_usage
            exit 0
            ;;
    esac

    while [ $# -gt 0 ]; do
        case "$1" in
            --id)
                require_opt_val "$1" "$#" "${2:-}"; LINODE_ID="$2"; shift 2 ;;
            --disk-id)
                require_opt_val "$1" "$#" "${2:-}"; DISK_ID="$2"; shift 2 ;;
            --stackscript-id)
                require_opt_val "$1" "$#" "${2:-}"; STACKSCRIPT_ID="$2"; shift 2 ;;
            --disk-label)
                require_opt_val "$1" "$#" "${2:-}"; DISK_LABEL="$2"; shift 2 ;;
            --config-id)
                require_opt_val "$1" "$#" "${2:-}"; CONFIG_ID="$2"; shift 2 ;;
            --interval)
                require_opt_val "$1" "$#" "${2:-}"; POLL_INTERVAL="$2"; shift 2 ;;
            --timeout)
                require_opt_val "$1" "$#" "${2:-}"; POLL_TIMEOUT="$2"; shift 2 ;;
            --stage1-timeout)
                require_opt_val "$1" "$#" "${2:-}"; STAGE1_TIMEOUT="$2"; shift 2 ;;
            --max-boots)
                require_opt_val "$1" "$#" "${2:-}"; MAX_BOOTS="$2"; shift 2 ;;
            --mode)
                require_opt_val "$1" "$#" "${2:-}"; REINSTALL_MODE="$2"; shift 2 ;;
            --image)
                require_opt_val "$1" "$#" "${2:-}"; WIN_IMAGE="$2"; shift 2 ;;
            --custom-image)
                require_opt_val "$1" "$#" "${2:-}"; CUSTOM_WIN_IMAGE="$2"; shift 2 ;;
            --lang)
                require_opt_val "$1" "$#" "${2:-}"; WIN_LANG="$2"; shift 2 ;;
            --os-user|--win-user)
                require_opt_val "$1" "$#" "${2:-}"; OS_USER="$2"; OS_USER_SET=1; shift 2 ;;
            --os-pass|--win-pass)
                require_opt_val "$1" "$#" "${2:-}"; OS_PASS="$2"; shift 2 ;;
            --custom-iso)
                require_opt_val "$1" "$#" "${2:-}"; CUSTOM_ISO_URL="$2"; shift 2 ;;
            --distro)
                require_opt_val "$1" "$#" "${2:-}"; LINUX_DISTRO="$2"; shift 2 ;;
            --distro-ver)
                require_opt_val "$1" "$#" "${2:-}"; LINUX_VERSION="$2"; shift 2 ;;
            --distro-flag)
                require_opt_val "$1" "$#" "${2:-}"; LINUX_EXTRA_FLAG="$2"; shift 2 ;;
            --dd-img)
                require_opt_val "$1" "$#" "${2:-}"; DD_IMG_URL="$2"; shift 2 ;;
            --ssh-key)
                require_opt_val "$1" "$#" "${2:-}"; SSH_KEY="$2"; shift 2 ;;
            --root-pass)
                require_opt_val "$1" "$#" "${2:-}"; ROOT_PASS="$2"; shift 2 ;;
            --rdp-port)
                require_opt_val "$1" "$#" "${2:-}"; RDP_PORT="$2"; shift 2 ;;
            --ssh-port)
                require_opt_val "$1" "$#" "${2:-}"; SSH_PORT="$2"; shift 2 ;;
            --no-ping)
                ALLOW_PING=0; shift ;;
            --no-patch-nic)
                AUTO_PATCH_NIC=0; shift ;;
            --no-auto-reboot)
                AUTO_REBOOT=0; shift ;;
            --mirror)
                require_opt_val "$1" "$#" "${2:-}"; DEBIAN_MIRROR="$2"; shift 2 ;;
            --region)
                require_opt_val "$1" "$#" "${2:-}"; CREATE_REGION="$2"; shift 2 ;;
            --type)
                require_opt_val "$1" "$#" "${2:-}"; CREATE_TYPE="$2"; shift 2 ;;
            --label)
                require_opt_val "$1" "$#" "${2:-}"; CREATE_LABEL="$2"; shift 2 ;;
            --target-disk)
                require_opt_val "$1" "$#" "${2:-}"; TARGET_DISK_RESCUE="$2"; shift 2 ;;
            --skip-prepare)
                SKIP_PREPARE=1; shift ;;
            --yes|-y)
                ASSUME_YES=1; shift ;;
            --dry-run)
                DRY_RUN=1; shift ;;
            -h|--help)
                show_usage; exit 0 ;;
            *)
                msg_err "Opsi tidak dikenal: $1"
                show_usage
                exit 1
                ;;
        esac
    done

    if ! validate_uint "$POLL_INTERVAL" || [ "$POLL_INTERVAL" -le 0 ]; then
        msg_err "--interval harus bilangan bulat positif."
        exit 1
    fi
    if ! validate_uint "$POLL_TIMEOUT" || [ "$POLL_TIMEOUT" -le 0 ]; then
        msg_err "--timeout harus bilangan bulat positif."
        exit 1
    fi
    if ! validate_uint "$STAGE1_TIMEOUT" || [ "$STAGE1_TIMEOUT" -le 0 ]; then
        msg_err "--stage1-timeout harus bilangan bulat positif."
        exit 1
    fi
    if ! validate_uint "$MAX_BOOTS" || [ "$MAX_BOOTS" -le 0 ]; then
        msg_err "--max-boots harus bilangan bulat positif."
        exit 1
    fi

    case "$subcmd" in
        list)             cmd_list ;;
        inspect)          cmd_inspect ;;
        stackscript-sync) cmd_stackscript_sync ;;
        deploy)           cmd_deploy ;;
        create)           cmd_create ;;
        prepare-linode)   cmd_prepare_linode ;;
        disks-reset-raw)  cmd_disks_reset_raw ;;
        config-direct)    cmd_config_direct ;;
        rescue)           cmd_rescue ;;
        boot-direct)      cmd_boot_direct ;;
        watch-boot)       cmd_watch_boot ;;
        auto-install)     cmd_auto_install ;;
        *)
            msg_err "Subcommand tidak dikenal: $subcmd"
            show_usage
            exit 1
            ;;
    esac
}

main "$@"
