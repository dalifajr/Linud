#!/usr/bin/env bash
# Linode API v4 Orchestrator untuk proyek Linud
# Mengotomatiskan konfigurasi Disk RAW, Profile Direct Disk (Full Virtualization),
# Rescue Mode, Boot Direct Disk, Auto Power On setelah Alpine reboot, dan orkestrasi SSH.
#
# Penggunaan cepat:
#   export LINODE_TOKEN="your_personal_access_token"
#   ./scripts/linud-api.sh list
#   ./scripts/linud-api.sh prepare-linode --id 12345678
#   ./scripts/linud-api.sh boot-direct --id 12345678
#   ./scripts/linud-api.sh watch-boot --id 12345678
#   ./scripts/linud-api.sh auto-install --id 12345678 --image "Windows 11 Pro"

set -euo pipefail

LINODE_API_BASE="${LINODE_API_BASE:-https://api.linode.com/v4}"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"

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
DISK_LABEL="windows"
CONFIG_LABEL="Direct Disk (Windows)"
CONFIG_ID=""
POLL_INTERVAL=10
POLL_TIMEOUT=1800

# Parameter auto-install
WIN_IMAGE="Windows 11 Pro"
WIN_LANG="en-us"
WIN_USER="administrator"
WIN_PASS=""
ROOT_PASS=""
RDP_PORT=3389
SSH_PORT=22
ALLOW_PING=1
SKIP_PREPARE=0
TARGET_DISK_RESCUE="/dev/sdc"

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

# === VALIDASI INPUT ===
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

ensure_token() {
    if [ -n "${LINODE_TOKEN:-}" ]; then
        return 0
    fi
    if [ "$DRY_RUN" = "1" ]; then
        msg_warn "LINODE_TOKEN tidak diset; menjalankan --dry-run dalam mode simulasi offline."
        return 0
    fi
    if [ ! -t 0 ]; then
        msg_err "LINODE_TOKEN belum diset pada environment (non-interactive shell)."
        return 1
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
    print("; ".join(f"{e.get(\"field\", \"api\")}: {e.get(\"reason\", \"unknown\")}" for e in errs))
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
    print(f"{item.get(\"id\")}\t{item.get(\"label\")}\t{item.get(\"status\")}\t{item.get(\"region\")}\t{disk}MiB\t{ipv4}")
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
    print(f"{item.get(\"id\")}\t{item.get(\"label\")}\t{item.get(\"filesystem\")}\t{item.get(\"size\")}MiB\t{item.get(\"status\")}")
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
    print(f"{item.get(\"id\")}\t{item.get(\"label\")}\t{item.get(\"kernel\")}\t{item.get(\"virt_mode\")}\t{item.get(\"root_device\")}\tsda:{sda}")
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

json_build_config_payload() {
    local label="$1"
    local disk_id="$2"
    if [ "$JSON_BACKEND" = "jq" ]; then
        jq -n --arg label "$label" --argjson disk_id "$disk_id" '
        {
            label: $label,
            kernel: "linode/direct-disk",
            virt_mode: "fullvirt",
            root_device: "/dev/sda",
            helpers: {
                updatedb_disabled: true,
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
    "root_device": "/dev/sda",
    "helpers": {
        "updatedb_disabled": True,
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
        jq -n --argjson disk_id "$disk_id" '{devices: {sda: {disk_id: $disk_id}}}'
    else
        "$PY_BIN" -c '
import json, sys
print(json.dumps({"devices": {"sda": {"disk_id": int(sys.argv[1])}}}))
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

# === HTTP CLIENT ===
api_call() {
    local method="$1"
    local path="$2"
    local body="${3:-}"
    local url="${LINODE_API_BASE}${path}"

    if [ "$DRY_RUN" = "1" ] && [ "$method" != "GET" ]; then
        printf "%s[DRY-RUN]%s %s %s\n" "$C_CYAN" "$C_RESET" "$method" "$url" >&2
        if [ -n "$body" ]; then
            printf "          Payload: %s\n" "$body" >&2
        fi
        printf '{"id": 99999999, "status": "ready"}\n'
        return 0
    fi

    if [ "$DRY_RUN" = "1" ] && [ -z "${LINODE_TOKEN:-}" ]; then
        printf "%s[DRY-RUN]%s %s %s (offline simulation)\n" "$C_CYAN" "$C_RESET" "$method" "$url" >&2
        printf '{}\n'
        return 0
    fi

    local curl_args=(
        -sS
        -X "$method"
        -H "Authorization: Bearer ${LINODE_TOKEN}"
        -H "Accept: application/json"
        -w $'\n%{http_code}'
    )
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
        msg_info "[DRY-RUN] Menunggu instance #$id berstatus '$target'."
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
    require_linode_id
    ensure_token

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
        printf "  #%s | %-18s | fs=%-6s | %-10s | %s\n" "$did" "$dlabel" "$dfs" "$dsize" "$dstat"
    done

    printf "\n%s[Configuration Profiles]%s\n" "$C_BOLD" "$C_RESET"
    printf "%s" "$configs" | json_format_configs_table | while IFS=$'\t' read -r cid clabel ckern cvirt croot csda; do
        printf "  #%s | %-24s | kernel=%-18s | virt=%-8s | root=%-8s | %s\n" "$cid" "$clabel" "$ckern" "$cvirt" "$croot" "$csda"
    done
}

# === SUBCOMMAND: PREPARE-LINODE (TAHAP 1 & 2) ===
cmd_prepare_linode() {
    check_base_deps
    require_linode_id
    ensure_token

    local inst_label="" inst_status="" max_disk="" inst_ip=""
    local disk_ids="" existing_direct_cfg=""

    if [ "$DRY_RUN" = "1" ] && [ -z "${LINODE_TOKEN:-}" ]; then
        inst_label="simulasi-vps"
        inst_status="running"
        max_disk="51200"
        inst_ip="<IP_VPS>"
        disk_ids="11111111"
    else
        local inst disks configs
        inst=$(api_call GET "/linode/instances/$LINODE_ID")
        inst_label=$(printf "%s" "$inst" | json_field "label")
        inst_status=$(printf "%s" "$inst" | json_field "status")
        max_disk=$(printf "%s" "$inst" | json_field "specs.disk")
        inst_ip=$(printf "%s" "$inst" | json_field "ipv4.0")

        disks=$(api_call GET "/linode/instances/$LINODE_ID/disks")
        disk_ids=$(printf "%s" "$disks" | json_disk_ids || true)

        configs=$(api_call GET "/linode/instances/$LINODE_ID/configs")
        existing_direct_cfg=$(printf "%s" "$configs" | json_find_direct_disk_config_id || true)
    fi

    if ! validate_uint "$max_disk" || [ "$max_disk" -le 0 ]; then
        msg_err "Gagal membaca kapasitas specs.disk untuk instance #$LINODE_ID."
        return 1
    fi

    printf "\n%s=== RINGKASAN PREPARE LINODE (TAHAP 1 & 2) ===%s\n" "$C_CYAN" "$C_RESET"
    printf "  Instance      : #%s (%s) [%s]\n" "$LINODE_ID" "$inst_label" "$inst_ip"
    printf "  Status Awal   : %s\n" "$inst_status"
    printf "  Disk Baru     : label='%s', filesystem='raw', size=%s MiB\n" "$DISK_LABEL" "$max_disk"
    printf "  Profile       : kernel='linode/direct-disk', virt='fullvirt', root='/dev/sda', helpers=OFF\n"
    printf "  Aksi Akhir    : Boot ke Rescue Mode (Finnix) dengan disk raw di /dev/sda\n\n"

    confirm_destructive "PERINGATAN: SEMUA DISK LAMA pada instance #$LINODE_ID ($inst_label) akan DIHAPUS PERMANEN!" "$LINODE_ID" || {
        msg_info "Dibatalkan oleh pengguna."
        return 1
    }

    if [ "$inst_status" != "offline" ]; then
        msg_info "[1/5] Mematikan instance #$LINODE_ID..."
        api_call POST "/linode/instances/$LINODE_ID/shutdown" "{}" >/dev/null
        wait_instance_status "$LINODE_ID" "offline" 300
        printf "\n" >&2
    else
        msg_info "[1/5] Instance #$LINODE_ID sudah dalam kondisi offline."
    fi

    msg_info "[2/5] Menghapus semua disk lama..."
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

    msg_info "[3/5] Membuat disk RAW baru ($max_disk MiB)..."
    local disk_payload disk_resp new_disk_id
    disk_payload=$(json_build_disk_payload "$DISK_LABEL" "$max_disk")
    disk_resp=$(api_call POST "/linode/instances/$LINODE_ID/disks" "$disk_payload")
    new_disk_id=$(printf "%s" "$disk_resp" | json_field "id")
    if ! validate_uint "$new_disk_id"; then
        msg_err "Gagal mendapatkan disk_id baru dari respons API."
        return 1
    fi
    wait_disk_ready "$LINODE_ID" "$new_disk_id" 300
    msg_ok "Disk RAW #$new_disk_id siap."

    msg_info "[4/5] Mengatur Configuration Profile 'linode/direct-disk' + 'fullvirt'..."
    local cfg_payload cfg_resp final_cfg_id
    cfg_payload=$(json_build_config_payload "$CONFIG_LABEL" "$new_disk_id")
    if [ -n "$existing_direct_cfg" ]; then
        cfg_resp=$(api_call PUT "/linode/instances/$LINODE_ID/configs/$existing_direct_cfg" "$cfg_payload")
        final_cfg_id="$existing_direct_cfg"
    else
        cfg_resp=$(api_call POST "/linode/instances/$LINODE_ID/configs" "$cfg_payload")
        final_cfg_id=$(printf "%s" "$cfg_resp" | json_field "id")
    fi
    msg_ok "Configuration Profile #$final_cfg_id tersimpan."

    msg_info "[5/5] Mem-boot instance #$LINODE_ID ke Rescue Mode..."
    local rescue_payload
    rescue_payload=$(json_build_rescue_payload "$new_disk_id")
    api_call POST "/linode/instances/$LINODE_ID/rescue" "$rescue_payload" >/dev/null
    wait_instance_status "$LINODE_ID" "running" 300
    printf "\n" >&2

    msg_ok "Tahap 1 & 2 selesai! Instance #$LINODE_ID ($inst_ip) sekarang berjalan di Rescue Mode."
    printf "\nLangkah berikutnya:\n"
    printf "  1. Buka LISH Console (Weblish) untuk instance #%s di panel Linode,\n" "$LINODE_ID"
    printf "     lalu aktifkan SSH sementara di Finnix:\n"
    printf "       passwd\n"
    printf "       sed -i 's/^#*PermitRootLogin.*/PermitRootLogin yes/' /etc/ssh/sshd_config\n"
    printf "       service ssh start || systemctl start ssh\n"
    printf "  2. Jalankan Menu 3 di linud.sh (atau gunakan subcommand 'auto-install --skip-prepare').\n\n"
}

# === SUBCOMMAND: BOOT-DIRECT (TAHAP 4) ===
cmd_boot_direct() {
    check_base_deps
    require_linode_id
    ensure_token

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
    require_linode_id
    ensure_token

    local target_cfg
    target_cfg=$(resolve_direct_disk_config "$LINODE_ID")

    if [ "$DRY_RUN" = "1" ]; then
        msg_info "[DRY-RUN] Akan memantau status instance #$LINODE_ID setiap ${POLL_INTERVAL}s (maks ${POLL_TIMEOUT}s)."
        msg_info "[DRY-RUN] Jika status menjadi 'offline', otomatis memanggil POST /linode/instances/$LINODE_ID/boot dengan config_id=$target_cfg."
        api_call POST "/linode/instances/$LINODE_ID/boot" "$(json_build_boot_payload "$target_cfg")" >/dev/null
        return 0
    fi

    msg_info "Memantau instance #$LINODE_ID setiap ${POLL_INTERVAL}s (timeout ${POLL_TIMEOUT}s)..."
    msg_info "Jika Alpine Installer selesai reboot dan instance berhenti di 'offline', Power On otomatis dijalankan."

    local elapsed=0
    local cur_status=""
    local saw_non_offline=0
    while [ "$elapsed" -le "$POLL_TIMEOUT" ]; do
        cur_status=$(api_call GET "/linode/instances/$LINODE_ID" | json_field "status")
        if [ "$cur_status" != "offline" ]; then
            saw_non_offline=1
        fi
        if [ "$cur_status" = "offline" ]; then
            printf "\n" >&2
            msg_warn "Instance #$LINODE_ID terdeteksi OFFLINE (saw_active=$saw_non_offline). Memicu Power On Direct Disk (#$target_cfg)..."
            local boot_payload
            boot_payload=$(json_build_boot_payload "$target_cfg")
            api_call POST "/linode/instances/$LINODE_ID/boot" "$boot_payload" >/dev/null
            wait_instance_status "$LINODE_ID" "running" 300
            printf "\n" >&2
            msg_ok "Windows Setup sekarang sedang berjalan! Pantau melalui tab Glish di LISH Console."
            return 0
        fi
        printf "\r  Status saat ini: %-12s (%ds/%ds)..." "${cur_status:-?}" "$elapsed" "$POLL_TIMEOUT" >&2
        sleep "$POLL_INTERVAL"
        elapsed=$((elapsed + POLL_INTERVAL))
    done

    printf "\n" >&2
    msg_err "Timeout memantau instance #$LINODE_ID setelah ${POLL_TIMEOUT}s."
    return 1
}

# === HELPER SSH UNTUK AUTO-INSTALL ===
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

# === SUBCOMMAND: AUTO-INSTALL (ORCHESTRATOR END-TO-END) ===
cmd_auto_install() {
    check_base_deps
    if ! validate_port "$RDP_PORT" || ! validate_port "$SSH_PORT"; then
        msg_err "Port RDP ($RDP_PORT) atau SSH ($SSH_PORT) tidak valid (1-65535)."
        return 1
    fi
    require_linode_id
    ensure_token

    if [ -z "$ROOT_PASS" ]; then
        if [ "$DRY_RUN" = "1" ]; then
            ROOT_PASS="DryRunRootPass!"
        else
            read_secret "Masukkan password root sementara untuk Debian Rescue: " ROOT_PASS
            [ -z "$ROOT_PASS" ] && { msg_err "Password root sementara wajib diisi."; return 1; }
        fi
    fi

    if [ -z "$WIN_PASS" ]; then
        if [ "$DRY_RUN" = "1" ]; then
            WIN_PASS="DryRunWinPass!"
        else
            read_secret "Masukkan password Administrator Windows (juga dipakai SSH Alpine): " WIN_PASS
            [ -z "$WIN_PASS" ] && { msg_err "Password Windows wajib diisi."; return 1; }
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

    msg_info "Menjalankan persiapan partisi MBR + Debian 12 + GRUB di Rescue Mode..."
    local rescue_env
    printf -v rescue_env 'TARGET_DISK=%q ROOT_PASS=%q' "$TARGET_DISK_RESCUE" "$ROOT_PASS"
    upload_and_run_script "$SCRIPT_DIR/rescue-prepare-debian.sh" root "$inst_ip" 22 "" "$rescue_env" "bash"

    msg_info "Mem-boot instance #$LINODE_ID ke profile Direct Disk..."
    cmd_boot_direct
    wait_ssh_ready "$inst_ip" 22 root 240

    msg_info "Menjalankan persiapan bin456789/reinstall di Debian..."
    local win_env
    printf -v win_env 'WINDOWS_IMAGE=%q WINDOWS_LANG=%q WINDOWS_USER=%q WINDOWS_PASS=%q WINDOWS_RDP_PORT=%q WINDOWS_SSH_PORT=%q WINDOWS_ALLOW_PING=%q' \
        "$WIN_IMAGE" "$WIN_LANG" "$WIN_USER" "$WIN_PASS" "$RDP_PORT" "$SSH_PORT" "$ALLOW_PING"
    upload_and_run_script "$SCRIPT_DIR/install-windows.sh" root "$inst_ip" 22 "$ROOT_PASS" "$win_env" "bash"

    msg_info "Me-reboot Debian untuk masuk ke Alpine Installer..."
    run_ssh_cmd root "$inst_ip" 22 "$ROOT_PASS" "reboot" || true

    msg_info "Menunggu Alpine Installer ($WIN_USER@$inst_ip:$SSH_PORT) aktif..."
    [ "$DRY_RUN" = "1" ] || sleep 15
    if wait_ssh_ready "$inst_ip" "$SSH_PORT" "$WIN_USER" 300; then
        msg_info "Memeriksa status /trans.sh di Alpine Installer..."
        if [ "$DRY_RUN" = "1" ]; then
            upload_and_run_script "$SCRIPT_DIR/fix-intel-nic-and-retry.sh" "$WIN_USER" "$inst_ip" "$SSH_PORT" "$WIN_PASS" "" "sh"
        else
            if run_ssh_cmd "$WIN_USER" "$inst_ip" "$SSH_PORT" "$WIN_PASS" "test -f /trans.sh"; then
                if run_ssh_cmd "$WIN_USER" "$inst_ip" "$SSH_PORT" "$WIN_PASS" "ps 2>/dev/null | grep -q '[t]rans.sh'"; then
                    msg_info "/trans.sh sedang berjalan di Alpine. Anda dapat memantau via LISH/SSH."
                elif run_ssh_cmd "$WIN_USER" "$inst_ip" "$SSH_PORT" "$WIN_PASS" "grep -q '^[[:space:]]*add_driver_intel_nic$' /trans.sh"; then
                    msg_warn "/trans.sh ditemukan dalam kondisi tidak aktif dan masih memanggil add_driver_intel_nic."
                    if confirm_destructive "Terapkan fix-intel-nic-and-retry.sh sekarang?" "YA"; then
                        upload_and_run_script "$SCRIPT_DIR/fix-intel-nic-and-retry.sh" "$WIN_USER" "$inst_ip" "$SSH_PORT" "$WIN_PASS" "" "sh"
                    fi
                fi
            fi
        fi
    fi

    msg_info "Mengaktifkan pemantauan Auto Power On (watch-boot) untuk Windows Setup..."
    cmd_watch_boot

    msg_ok "Alur instalasi selesai! Setelah Windows Setup selesai (10-20 menit), login RDP ke ${inst_ip}:${RDP_PORT} (user: ${WIN_USER})."
}

# === HELP & MENU ===
show_usage() {
    cat <<EOF
Linode API v4 Orchestrator (Linud)

Penggunaan:
  $(basename "$0") <subcommand> [opsi]
  $(basename "$0")                      (Menu interaktif)

Subcommand:
  list                                 Tampilkan daftar instance Linode
  inspect        --id <ID>             Detail instance, disk, dan config profile
  prepare-linode --id <ID> [opsi]      Tahap 1 & 2: buat disk RAW + Direct Disk + Rescue Mode
  boot-direct    --id <ID> [opsi]      Tahap 4: boot instance memakai profile Direct Disk
  watch-boot     --id <ID> [opsi]      Tahap 7: pantau & auto Power On saat offline pasca-Alpine
  auto-install   --id <ID> [opsi]      Orkestrasi penuh API + SSH (Rescue -> Windows Setup)

Opsi Umum:
  --id <LINODE_ID>       ID instance Linode target
  --disk-label <LABEL>   Label disk raw baru (default: windows)
  --config-id <CFG_ID>   Gunakan Config ID spesifik untuk boot-direct / watch-boot
  --interval <DETIK>     Interval polling watch-boot (default: 10)
  --timeout <DETIK>      Timeout polling watch-boot (default: 1800)
  --yes                  Lewati konfirmasi interaktif (hati-hati!)
  --dry-run              Tampilkan request API & SSH tanpa mengeksekusi perubahan

Opsi Khusus auto-install:
  --image <NAMA>         Nama image Windows (default: "Windows 11 Pro")
  --lang <KODE>          Bahasa Windows (default: en-us)
  --win-user <USER>      Username Windows (default: administrator)
  --win-pass <PASS>      Password Windows & Alpine SSH
  --root-pass <PASS>     Password root sementara untuk Debian Rescue
  --rdp-port <PORT>      Port RDP Windows (default: 3389)
  --ssh-port <PORT>      Port SSH sementara Alpine (default: 22)
  --no-ping              Nonaktifkan rule ICMP Ping firewall Windows
  --target-disk <DEV>    Target disk di Rescue Mode (default: /dev/sdc)
  --skip-prepare         Lewati prepare-linode (jika sudah di Rescue Mode)

Environment Variable:
  LINODE_TOKEN           Personal Access Token Linode API v4 (scopes: Linodes Read/Write)
EOF
}

interactive_menu() {
    check_base_deps
    ensure_token
    while true; do
        printf "\n%s╔══════════════════════════════════════════════════════════════════╗%s\n" "$C_CYAN" "$C_RESET"
        printf "%s║              LINUD API — Linode API v4 Orchestrator              ║%s\n" "$C_CYAN" "$C_RESET"
        printf "%s╚══════════════════════════════════════════════════════════════════╝%s\n" "$C_CYAN" "$C_RESET"
        printf "  1) Daftar Linode Instances (list)\n"
        printf "  2) Inspeksi Disk & Config Instance (inspect)\n"
        printf "  3) [Tahap 1 & 2] Siapkan Disk RAW + Direct Disk + Rescue Mode\n"
        printf "  4) [Tahap 4]     Boot Instance ke Direct Disk\n"
        printf "  5) [Tahap 7]     Watch & Auto Power On setelah Alpine Reboot\n"
        printf "  6) [Full Auto]   Orkestrasi End-to-End (API + SSH)\n"
        printf "  0) Keluar\n"
        printf "Pilihan [0-6]: "
        local ch=""
        IFS= read -r ch
        case "$ch" in
            1) cmd_list ;;
            2) LINODE_ID=""; cmd_inspect ;;
            3) LINODE_ID=""; cmd_prepare_linode ;;
            4) LINODE_ID=""; cmd_boot_direct ;;
            5) LINODE_ID=""; cmd_watch_boot ;;
            6) LINODE_ID=""; cmd_auto_install ;;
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
            --disk-label)
                require_opt_val "$1" "$#" "${2:-}"; DISK_LABEL="$2"; shift 2 ;;
            --config-id)
                require_opt_val "$1" "$#" "${2:-}"; CONFIG_ID="$2"; shift 2 ;;
            --interval)
                require_opt_val "$1" "$#" "${2:-}"; POLL_INTERVAL="$2"; shift 2 ;;
            --timeout)
                require_opt_val "$1" "$#" "${2:-}"; POLL_TIMEOUT="$2"; shift 2 ;;
            --image)
                require_opt_val "$1" "$#" "${2:-}"; WIN_IMAGE="$2"; shift 2 ;;
            --lang)
                require_opt_val "$1" "$#" "${2:-}"; WIN_LANG="$2"; shift 2 ;;
            --win-user)
                require_opt_val "$1" "$#" "${2:-}"; WIN_USER="$2"; shift 2 ;;
            --win-pass)
                require_opt_val "$1" "$#" "${2:-}"; WIN_PASS="$2"; shift 2 ;;
            --root-pass)
                require_opt_val "$1" "$#" "${2:-}"; ROOT_PASS="$2"; shift 2 ;;
            --rdp-port)
                require_opt_val "$1" "$#" "${2:-}"; RDP_PORT="$2"; shift 2 ;;
            --ssh-port)
                require_opt_val "$1" "$#" "${2:-}"; SSH_PORT="$2"; shift 2 ;;
            --no-ping)
                ALLOW_PING=0; shift ;;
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

    case "$subcmd" in
        list)           cmd_list ;;
        inspect)        cmd_inspect ;;
        prepare-linode) cmd_prepare_linode ;;
        boot-direct)    cmd_boot_direct ;;
        watch-boot)     cmd_watch_boot ;;
        auto-install)   cmd_auto_install ;;
        *)
            msg_err "Subcommand tidak dikenal: $subcmd"
            show_usage
            exit 1
            ;;
    esac
}

main "$@"
