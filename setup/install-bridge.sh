#!/usr/bin/env bash
set -euo pipefail

# MeshDeck Installer for Linux Mint (Xfce) / Ubuntu / Debian
# Usage:
#   ./install-bridge.sh [--host-id <id>] [--enroll-token <tok>] [--peer-pubkey <path>] [--install-tailscale] [--skip-packages] [--lockdown-ssh] [--enable-ufw] [--no-sleep] [--allow-bridge-sudo] [--repair-rustdesk] [--rustdesk-password <pw>] [--hub-url <url>] [--report-only]
#
# The helper functions can be sourced for tests (`source install-bridge.sh`): the main flow does not run then.

HOST_ID_ARG=""
ENROLL_TOKEN="${MESHDECK_ENROLL_TOKEN:-}"
PEER_PUBKEY=""
INSTALL_TAILSCALE=0
SKIP_PACKAGES=0
LOCKDOWN_SSH=0
ENABLE_UFW=0
NO_SLEEP=0
ALLOW_BRIDGE_SUDO=0
REPAIR_RUSTDESK=0
# MIGRATION(env-var): the legacy PC_BRIDGE_RUSTDESK_PASSWORD is read only when MESHDECK_RUSTDESK_PASSWORD is unset.
RUSTDESK_PASSWORD="${MESHDECK_RUSTDESK_PASSWORD:-${PC_BRIDGE_RUSTDESK_PASSWORD:-}}"
HUB_URL=""
REPORT_ONLY=0

# Spec 2.3 / 3.7: host ID and enrollment token formats.
HOST_ID_PATTERN='^[a-z0-9][a-z0-9-]{1,31}$'
ENROLL_TOKEN_PATTERN='^enr_[A-Za-z0-9_-]{43}$'
# Spec 2.4: values written to ~/.ssh/config (no whitespace, control characters, '%' or wildcards).
SSH_ALIAS_PATTERN='^[A-Za-z0-9][A-Za-z0-9._-]{0,63}$'
SSH_HOSTNAME_PATTERN='^[A-Za-z0-9][A-Za-z0-9._-]{0,62}$'
SSH_TARGET_PATTERN='^[A-Za-z0-9][A-Za-z0-9.:-]{0,252}$'
SSH_USER_PATTERN='^[A-Za-z0-9._-]{1,32}$'
TAILSCALE_LABEL_PATTERN='^[A-Za-z0-9][A-Za-z0-9-]{0,62}$'

print_help() {
    cat <<'EOF'
MeshDeck Installer (Linux Mint / Ubuntu / Debian)

Usage:
  install-bridge.sh [options]

Options:
  --host-id <id>            This PC's MeshDeck host ID (^[a-z0-9][a-z0-9-]{1,31}$). Default: state/hub-link.json,
                            state/self.json, the hosts.json entry matching this hostname, else derived from 'hostname -s'
  --enroll-token <tok>      Enrollment token for /api/enroll (env: MESHDECK_ENROLL_TOKEN)
  --peer-pubkey <path>      Append peer SSH public key to ~/.ssh/authorized_keys
  --install-tailscale       Install Tailscale (not installed by default; LAN-only hub mode)
  --skip-packages           Skip optional package installation (RustDesk and Tailscale)
  --lockdown-ssh            Set PasswordAuthentication no in /etc/ssh/sshd_config.d/99-meshdeck.conf
  --enable-ufw              Add LAN/Tailscale allow rules and enable ufw
  --no-sleep                Disable sleep/suspend and lid-close suspend on AC power (battery settings untouched)
  --allow-bridge-sudo       Install narrow NOPASSWD sudoers rules (/etc/sudoers.d/99-meshdeck) for MeshDeck maintenance
  --repair-rustdesk         Only repair RustDesk Direct IP (root+user RustDesk2.toml), UFW ports, restart, and verify TCP 21118
  --rustdesk-password <pw>  Set RustDesk permanent password (12-64 ASCII alphanumeric; env: MESHDECK_RUSTDESK_PASSWORD)
  --hub-url <url>           Hub dashboard base URL (e.g. http://192.0.2.10:8766); auto-POST node info to /api/enroll
  --report-only             Skip Steps 0-9 and only collect/print node info (and POST to --hub-url if provided)
  -h, --help                Show this help message
EOF
}

parse_args() {
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --host-id)
                if [[ $# -lt 2 ]]; then
                    echo "ERROR: --host-id requires an ID." >&2
                    exit 2
                fi
                HOST_ID_ARG="$2"
                shift 2
                ;;
            --enroll-token)
                if [[ $# -lt 2 ]]; then
                    echo "ERROR: --enroll-token requires a token." >&2
                    exit 2
                fi
                ENROLL_TOKEN="$2"
                shift 2
                ;;
            --peer-pubkey)
                if [[ $# -lt 2 ]]; then
                    echo "ERROR: --peer-pubkey requires a file path." >&2
                    exit 1
                fi
                PEER_PUBKEY="$2"
                shift 2
                ;;
            --install-tailscale)
                INSTALL_TAILSCALE=1
                shift
                ;;
            --skip-packages)
                SKIP_PACKAGES=1
                shift
                ;;
            --lockdown-ssh)
                LOCKDOWN_SSH=1
                shift
                ;;
            --enable-ufw)
                ENABLE_UFW=1
                shift
                ;;
            --no-sleep)
                NO_SLEEP=1
                shift
                ;;
            --allow-bridge-sudo)
                ALLOW_BRIDGE_SUDO=1
                shift
                ;;
            --repair-rustdesk)
                REPAIR_RUSTDESK=1
                shift
                ;;
            --rustdesk-password)
                if [[ $# -lt 2 ]]; then
                    echo "ERROR: --rustdesk-password requires a password value." >&2
                    exit 1
                fi
                RUSTDESK_PASSWORD="$2"
                shift 2
                ;;
            --hub-url)
                if [[ $# -lt 2 ]]; then
                    echo "ERROR: --hub-url requires a URL." >&2
                    exit 1
                fi
                HUB_URL="$2"
                shift 2
                ;;
            --report-only)
                REPORT_ONLY=1
                shift
                ;;
            -h|--help)
                print_help
                exit 0
                ;;
            *)
                echo "ERROR: Unknown option: $1" >&2
                print_help >&2
                exit 1
                ;;
        esac
    done

    if [[ -n "$RUSTDESK_PASSWORD" && ! "$RUSTDESK_PASSWORD" =~ ^[A-Za-z0-9]{12,64}$ ]]; then
        echo "ERROR: RustDesk password must match ^[A-Za-z0-9]{12,64}$ (12-64 ASCII alphanumeric characters)." >&2
        exit 1
    fi

    if [[ -n "$HOST_ID_ARG" && ! "$HOST_ID_ARG" =~ $HOST_ID_PATTERN ]]; then
        echo "ERROR: --host-id must match ^[a-z0-9][a-z0-9-]{1,31}\$ (got '$HOST_ID_ARG')." >&2
        exit 2
    fi
    if [[ -n "$ENROLL_TOKEN" && ! "$ENROLL_TOKEN" =~ $ENROLL_TOKEN_PATTERN ]]; then
        echo "ERROR: --enroll-token / MESHDECK_ENROLL_TOKEN is not a valid enrollment token (expected enr_ + 43 base64url characters)." >&2
        exit 2
    fi
}

log_step() { printf '\n==> %s\n' "$1"; }
log_ok()   { printf '  [OK]   %s\n' "$1"; }
log_info() { printf '  [INFO] %s\n' "$1"; }
log_warn() { printf '  [WARN] %s\n' "$1"; }

# ---------------------------------------------------------------------------
# Host ID, JSON and migration helpers (spec 2.2, 2.3, 2.4, 3.6, 6.1)
# ---------------------------------------------------------------------------

random_hex6() {
    local hex=""
    if [[ -r /dev/urandom ]] && command -v od >/dev/null 2>&1; then
        hex="$(od -An -N3 -tx1 /dev/urandom 2>/dev/null | tr -d ' \n' || true)"
    fi
    if [[ ! "$hex" =~ ^[0-9a-f]{6}$ ]]; then
        hex="$(printf '%06x' $(( ((RANDOM << 9) ^ RANDOM) & 0xFFFFFF )))"
    fi
    printf '%s' "$hex"
}

# Spec 2.3 (sh port of ConvertTo-HostId): lower-case -> [^a-z0-9-] to '-' -> squeeze '-' -> trim '-'
# -> cut to 32 -> trim trailing '-' -> shorter than 2 => 'host-' + 6 random lower-case hex digits.
convert_to_host_id() {
    local id
    id="$(printf '%s' "${1:-}" | LC_ALL=C tr 'A-Z' 'a-z' | LC_ALL=C tr -c 'a-z0-9-' '-' | LC_ALL=C tr -s '-')"
    id="${id#-}"
    id="${id%-}"
    id="${id:0:32}"
    id="${id%-}"
    if (( ${#id} < 2 )); then
        id="host-$(random_hex6)"
    fi
    printf '%s\n' "$id"
}

local_short_hostname() {
    local name
    name="$(hostname -s 2>/dev/null || true)"
    if [[ -z "$name" ]]; then
        name="$(hostname 2>/dev/null || true)"
        name="${name%%.*}"
    fi
    printf '%s\n' "$name"
}

# JSON tool: python3 first (always present on Mint/Ubuntu/Debian), jq second (installed in Step 1).
# MESHDECK_JSON_TOOL=python3|jq forces one (tests).
json_tool() {
    if [[ -n "${MESHDECK_JSON_TOOL:-}" ]]; then
        printf '%s\n' "$MESHDECK_JSON_TOOL"
        return 0
    fi
    if command -v python3 >/dev/null 2>&1; then
        printf 'python3\n'
    elif command -v jq >/dev/null 2>&1; then
        printf 'jq\n'
    else
        return 1
    fi
}

# Prints the top-level string value <key> of a JSON object file (empty when missing or not a string).
json_get_string() {
    local file="$1" key="$2" tool
    tool="$(json_tool)" || return 1
    if [[ "$tool" == "jq" ]]; then
        jq -r --arg k "$key" 'if type == "object" and (.[$k] | type) == "string" then .[$k] else "" end' "$file"
    else
        python3 - "$file" "$key" <<'PY'
import json, sys
try:
    with open(sys.argv[1], encoding="utf-8-sig") as fh:
        data = json.load(fh)
except Exception:
    sys.exit(1)
value = data.get(sys.argv[2]) if isinstance(data, dict) else None
sys.stdout.buffer.write(((value if isinstance(value, str) else "") + "\n").encode("utf-8"))
PY
    fi
}

# Prints one line per host in hosts.json: id, hostname, user, lan, tailscale, sshPort separated by \x1f.
# Values that hold control characters or a backslash (and non-scalar values) become '\INVALID', so a
# hostile value can never break the record layout; callers reject it by pattern. Fails on invalid JSON.
hosts_records() {
    local file="$1" tool
    tool="$(json_tool)" || return 1
    if [[ "$tool" == "jq" ]]; then
        jq -r '
            def s: if . == null then ""
                   elif type == "string" then (if test("[[:cntrl:]\\\\]") then "\\INVALID" else . end)
                   elif type == "number" then tostring
                   else "\\INVALID" end;
            if type != "object" or ((.hosts // {}) | type) != "object" then error("hosts is not an object") else
              (.hosts // {}) | to_entries[]
              | (if (.value | type) == "object" then .value else {hostname: {}} end) as $v
              | [(.key | s), ($v.hostname | s), ($v.user | s), ($v.lan | s), ($v.tailscale | s), ($v.sshPort | s)]
              | join("\u001f")
            end' "$file"
    else
        python3 - "$file" <<'PY'
import json, re, sys
try:
    with open(sys.argv[1], encoding="utf-8-sig") as fh:
        data = json.load(fh)
except Exception as exc:
    sys.stderr.write("invalid JSON: %s\n" % exc)
    sys.exit(2)
hosts = data.get("hosts", {}) if isinstance(data, dict) else None
if hosts is None:
    hosts = {}
if not isinstance(hosts, dict):
    sys.stderr.write("hosts is not an object\n")
    sys.exit(2)
bad = re.compile(r"[\x00-\x1f\x7f\\]")
def s(v):
    if v is None:
        return ""
    if isinstance(v, bool):
        return "\\INVALID"
    if isinstance(v, (int, float)):
        return str(v)
    if isinstance(v, str):
        return "\\INVALID" if bad.search(v) else v
    return "\\INVALID"
out = sys.stdout.buffer
for key, entry in hosts.items():
    if not isinstance(entry, dict):
        entry = {"hostname": {}}
    fields = [s(key)] + [s(entry.get(k)) for k in ("hostname", "user", "lan", "tailscale", "sshPort")]
    out.write(("\x1f".join(fields) + "\n").encode("utf-8"))
PY
    fi
}

# Prints the first hosts.json ID whose hostname equals <hostname> (case-insensitive), or nothing.
hosts_find_by_hostname() {
    local file="$1" name="$2" records id hn _rest
    [[ -n "$name" && -f "$file" ]] || return 0
    records="$(hosts_records "$file" 2>/dev/null)" || return 0
    name="$(printf '%s' "$name" | LC_ALL=C tr 'A-Z' 'a-z')"
    while IFS=$'\x1f' read -r id hn _rest; do
        [[ -n "$id" && -n "$hn" ]] || continue
        if [[ "$(printf '%s' "$hn" | LC_ALL=C tr 'A-Z' 'a-z')" == "$name" ]]; then
            printf '%s\n' "$id"
            return 0
        fi
    done <<< "$records"
}

# Spec 2.2 (resolve_self_host_id): explicit argument, state/hub-link.json hostId, state/self.json hostId,
# the hosts.json entry whose hostname matches `hostname -s` (case-insensitive), else ''.
resolve_self_host_id() {
    local explicit="${1:-}" root="$2" local_host="${3:-}" file id
    if [[ -n "$explicit" ]]; then
        printf '%s\n' "$explicit"
        return 0
    fi
    for file in "$root/state/hub-link.json" "$root/state/self.json"; do
        if [[ -f "$file" ]]; then
            id="$(json_get_string "$file" hostId 2>/dev/null || true)"
            if [[ -n "$id" && "$id" =~ $SSH_ALIAS_PATTERN ]]; then
                printf '%s\n' "$id"
                return 0
            fi
        fi
    done
    id="$(hosts_find_by_hostname "$root/config/hosts.json" "$local_host")"
    if [[ -n "$id" && "$id" =~ $SSH_ALIAS_PATTERN ]]; then
        printf '%s\n' "$id"
        return 0
    fi
    printf '\n'
}

# Spec 6.1 (M-6): legacy install roots, in lookup order.
legacy_root_candidates() {
    local home="${1:-$HOME}"
    # MIGRATION(legacy-root): pre-flattening layout (~/PCsetup/bridge) and flattened repo (~/PCsetup).
    printf '%s\n' "$home/PCsetup/bridge" "$home/PCsetup"
}

# Spec 6.1 (M-6): when <root>/config/hosts.json is missing, copy the first legacy config/hosts.json found.
# Prints the copied source path (nothing when no copy was made).
copy_legacy_hosts_json() {
    local root="$1" dst cand src
    shift
    dst="$root/config/hosts.json"
    if [[ -e "$dst" ]]; then
        return 0
    fi
    for cand in "$@"; do
        src="$cand/config/hosts.json"
        if [[ -f "$src" ]]; then
            mkdir -p "$root/config"
            cp -p "$src" "$dst"
            printf '%s\n' "$src"
            return 0
        fi
    done
}

# Spec 3.6: merge <root>/config/hub-host.json into <root>/config/hosts.json (created when missing).
# The hub entry is added or updated key by key (keys absent from hub-host.json, e.g. mac, are kept);
# any other entry with role "hub" is demoted to "peer" with a warning. Other entries are kept.
# Returns 0 when merged, 1 when hub-host.json is absent, 2 on error (hosts.json is left untouched).
merge_hub_host_json() {
    local root="$1" hub hosts tool out rc=0 line hub_id
    hub="$root/config/hub-host.json"
    hosts="$root/config/hosts.json"
    [[ -f "$hub" ]] || return 1
    tool="$(json_tool)" || { log_warn "Neither python3 nor jq found; skipped config/hub-host.json merge."; return 2; }
    if [[ "$tool" == "jq" ]]; then
        hub_id="$(jq -r 'if type == "object" and (.id | type) == "string" and (.host | type) == "object" then .id else "" end' "$hub" 2>/dev/null || true)"
        if [[ -z "$hub_id" ]]; then
            log_warn "config/hub-host.json is not valid JSON or lacks 'id'/'host'; skipped merge."
            return 2
        fi
        local src_json='{"hosts":{}}'
        if [[ -f "$hosts" ]]; then
            if ! src_json="$(jq -c 'if type == "object" and ((.hosts // {}) | type) == "object" then . else error("bad") end' "$hosts" 2>/dev/null)"; then
                log_warn "config/hosts.json is not valid JSON (or 'hosts' is not an object); skipped hub-host merge to avoid overwriting it."
                return 2
            fi
        fi
        while IFS= read -r line; do
            [[ -n "$line" ]] && log_warn "hosts.json: '$line' had role 'hub'; changed to 'peer' (hub is '$hub_id' from hub-host.json)."
        done < <(printf '%s' "$src_json" | jq -r --arg id "$hub_id" '(.hosts // {}) | to_entries[] | select(.key != $id and (.value | type) == "object" and ((.value.role // "") | tostring | ascii_downcase | gsub("^\\s+|\\s+$"; "")) == "hub") | .key')
        mkdir -p "$root/config"
        if ! printf '%s' "$src_json" | jq --indent 4 --arg id "$hub_id" --slurpfile hub "$hub" '
            .hosts = ((.hosts // {}) | with_entries(if .key != $id and (.value | type) == "object" and ((.value.role // "") | tostring | ascii_downcase | gsub("^\\s+|\\s+$"; "")) == "hub" then .value.role = "peer" else . end))
            | .hosts[$id] = ((if (.hosts[$id] | type) == "object" then .hosts[$id] else {} end) + $hub[0].host)' > "$hosts.tmp"; then
            rm -f "$hosts.tmp"
            log_warn "Could not write config/hosts.json."
            return 2
        fi
        mv -f "$hosts.tmp" "$hosts"
        return 0
    fi
    out="$(python3 - "$hub" "$hosts" <<'PY'
import json, os, sys
hub_path, hosts_path = sys.argv[1], sys.argv[2]
def emit(text):
    sys.stdout.buffer.write((text + "\n").encode("utf-8"))
def load(path):
    with open(path, encoding="utf-8-sig") as fh:
        return json.load(fh)
try:
    hub = load(hub_path)
except Exception as exc:
    emit("ERROR\tconfig/hub-host.json is not valid JSON (%s); skipped merge." % exc)
    sys.exit(2)
hub_id = hub.get("id") if isinstance(hub, dict) else None
host = hub.get("host") if isinstance(hub, dict) else None
if not isinstance(hub_id, str) or not hub_id or not isinstance(host, dict):
    emit("ERROR\tconfig/hub-host.json lacks 'id' or 'host'; skipped merge.")
    sys.exit(2)
data = {"hosts": {}}
if os.path.exists(hosts_path):
    try:
        data = load(hosts_path)
    except Exception as exc:
        emit("ERROR\tconfig/hosts.json is not valid JSON (%s); skipped hub-host merge to avoid overwriting it." % exc)
        sys.exit(2)
if not isinstance(data, dict):
    emit("ERROR\tconfig/hosts.json is not a JSON object; skipped hub-host merge.")
    sys.exit(2)
hosts = data.get("hosts")
if hosts is None:
    hosts = {}
    data["hosts"] = hosts
if not isinstance(hosts, dict):
    emit("ERROR\tconfig/hosts.json 'hosts' is not an object; skipped hub-host merge.")
    sys.exit(2)
for key, entry in hosts.items():
    # m-5: same normalisation as pc.sh / Capability.psm1 (trim + lower case), so "Hub " is demoted too.
    if key != hub_id and isinstance(entry, dict) and str(entry.get("role") or "").strip().lower() == "hub":
        entry["role"] = "peer"
        emit("DEMOTED\t%s\t%s" % (key, hub_id))
current = hosts.get(hub_id)
if isinstance(current, dict):
    current.update(host)
else:
    hosts[hub_id] = dict(host)
os.makedirs(os.path.dirname(hosts_path), exist_ok=True)
tmp = hosts_path + ".tmp"
with open(tmp, "w", encoding="utf-8", newline="\n") as fh:
    json.dump(data, fh, indent=4, ensure_ascii=False)
    fh.write("\n")
os.replace(tmp, hosts_path)
emit("MERGED\t%s" % hub_id)
PY
)" || rc=$?
    while IFS=$'\t' read -r kind a b; do
        case "$kind" in
            DEMOTED) log_warn "hosts.json: '$a' had role 'hub'; changed to 'peer' (hub is '$b' from hub-host.json)." ;;
            ERROR)   log_warn "$a" ;;
        esac
    done <<< "$out"
    if [[ "$rc" -ne 0 ]]; then
        return 2
    fi
    return 0
}

# Spec 2.2: state/self.json = {"version":1,"hostId":"<id>","writtenAt":"<UTC ISO>"}.
write_self_json() {
    local root="$1" id="$2" dir tmp
    if [[ ! "$id" =~ $HOST_ID_PATTERN ]]; then
        log_warn "Host ID '$id' is not valid; state/self.json not written."
        return 1
    fi
    dir="$root/state"
    mkdir -p "$dir"
    tmp="$(mktemp "$dir/.self.json.XXXXXX")"
    printf '{"version":1,"hostId":"%s","writtenAt":"%s"}\n' "$id" "$(date -u +%Y-%m-%dT%H:%M:%SZ)" > "$tmp"
    chmod 644 "$tmp" 2>/dev/null || true
    mv -f "$tmp" "$dir/self.json"
}

lower_path() {
    printf '%s' "$1" | LC_ALL=C tr 'A-Z' 'a-z'
}

# Spec 6.1 (M-6): messages about legacy install roots (one per line). Never deletes anything.
# Silent for a candidate that is the current root, its parent or its child. A candidate holding
# dashboard/token.txt may be the running hub's repository: deletion is not recommended.
legacy_root_notices() {
    local root="$1" root_real cand cand_real
    shift
    root_real="$(readlink -f "$root" 2>/dev/null || printf '%s' "$root")"
    root_real="$(lower_path "${root_real%/}")"
    for cand in "$@"; do
        [[ -d "$cand" ]] || continue
        cand_real="$(readlink -f "$cand" 2>/dev/null || printf '%s' "$cand")"
        cand_real="$(lower_path "${cand_real%/}")"
        if [[ "$cand_real" == "$root_real" || "$root_real" == "$cand_real"/* || "$cand_real" == "$root_real"/* ]]; then
            continue
        fi
        if [[ -f "$cand/dashboard/token.txt" ]]; then
            printf "Legacy location '%s' may be in use as the hub repository (dashboard/token.txt exists); deletion is NOT recommended.\n" "$cand"
        else
            printf "Legacy install '%s' is no longer needed. Verify MeshDeck works from '%s', then delete it manually.\n" "$cand" "$root"
        fi
        if [[ -d "$cand/state" ]]; then
            printf "Legacy state '%s/state' was NOT migrated (copy it manually if needed).\n" "$cand"
        fi
    done
}

# Spec 6.1: print an ssh config file without any managed block (MeshDeck and legacy markers).
# m-4: a BEGIN without its END fails (exit 3) instead of dropping every line after it; callers must not write.
strip_managed_ssh_blocks() {
    # MIGRATION(ssh-config-markers): legacy PC-BRIDGE / TWO-PC-BRIDGE blocks are removed together with MESHDECK blocks.
    awk '
        /^[[:space:]]*#[[:space:]]*BEGIN (MESHDECK|PC-BRIDGE|TWO-PC-BRIDGE)[[:space:]]*$/ { skip=1; begin_line=NR; next }  # MIGRATION(ssh-config-markers)
        /^[[:space:]]*#[[:space:]]*END (MESHDECK|PC-BRIDGE|TWO-PC-BRIDGE)[[:space:]]*$/   { skip=0; next }  # MIGRATION(ssh-config-markers)
        !skip { print }
        END { if (skip) { printf "managed block opened at line %d has no END marker\n", begin_line > "/dev/stderr"; exit 3 } }
    ' "$1"
}

# Spec 2.4: print the "# BEGIN MESHDECK" ... "# END MESHDECK" block for every host in hosts.json except
# this PC (ID match, or hostname match against <local names>, a space separated list). Entries whose ID,
# hostname, user or port is invalid are skipped; an invalid LAN/Tailscale address drops only that alias.
# Warnings go to stderr. Fails when hosts.json cannot be read.
build_ssh_config_block() {
    local hosts_json="$1" self_id="${2:-}" local_names="${3:-}" records
    local id hn user lan ts port id_l hn_l n is_self first=1 alias target
    if ! records="$(hosts_records "$hosts_json")"; then
        log_warn "Could not read $hosts_json (invalid JSON?)." >&2
        return 1
    fi
    if [[ -z "$self_id" ]]; then
        log_warn "Own host ID is unknown; excluding this PC from ~/.ssh/config by hostname only." >&2
    fi
    local_names="$(lower_path "$local_names")"
    self_id="$(lower_path "$self_id")"
    echo "# BEGIN MESHDECK"
    while IFS=$'\x1f' read -r id hn user lan ts port; do
        [[ -n "$id" ]] || continue
        if [[ ! "$id" =~ $SSH_ALIAS_PATTERN ]]; then
            log_warn "hosts.json: skipped host with invalid ID '$id'." >&2
            continue
        fi
        if [[ -n "$hn" && ! "$hn" =~ $SSH_HOSTNAME_PATTERN ]]; then
            log_warn "hosts.json: skipped '$id' (invalid hostname)." >&2
            continue
        fi
        id_l="$(lower_path "$id")"
        hn_l="$(lower_path "$hn")"
        is_self=0
        if [[ -n "$self_id" && "$id_l" == "$self_id" ]]; then
            is_self=1
        elif [[ -n "$hn_l" ]]; then
            for n in $local_names; do
                if [[ "$hn_l" == "$n" ]]; then
                    is_self=1
                    break
                fi
            done
        fi
        if [[ "$is_self" -eq 1 ]]; then
            continue
        fi
        if [[ -n "$user" && ! "$user" =~ $SSH_USER_PATTERN ]]; then
            log_warn "hosts.json: skipped '$id' (invalid user)." >&2
            continue
        fi
        if [[ -n "$port" ]] && { [[ ! "$port" =~ ^[0-9]{1,5}$ ]] || (( 10#$port < 1 || 10#$port > 65535 )); }; then
            log_warn "hosts.json: skipped '$id' (invalid sshPort)." >&2
            continue
        fi
        if [[ -n "$lan" && ! "$lan" =~ $SSH_TARGET_PATTERN ]]; then
            log_warn "hosts.json: '$id' has an invalid lan address; skipped alias '$id'." >&2
            lan=""
        fi
        if [[ -n "$ts" && ! "$ts" =~ $SSH_TARGET_PATTERN ]]; then
            log_warn "hosts.json: '$id' has an invalid tailscale name; skipped alias '$id-ts'." >&2
            ts=""
        fi
        for alias in "$id" "$id-ts"; do
            if [[ "$alias" == "$id" ]]; then target="$lan"; else target="$ts"; fi
            [[ -n "$target" ]] || continue
            if [[ "$first" -eq 0 ]]; then echo ""; fi
            echo "Host $alias"
            echo "    HostName $target"
            if [[ -n "$port" ]]; then echo "    Port $((10#$port))"; fi
            if [[ -n "$user" ]]; then echo "    User $user"; fi
            echo "    IdentityFile ~/.ssh/id_ed25519_bridge"
            echo "    IdentitiesOnly yes"
            echo "    ServerAliveInterval 30"
            echo "    StrictHostKeyChecking accept-new"
            first=0
        done
    done <<< "$records"
    echo "# END MESHDECK"
}

# Spec 2.4 / 6.1: rewrite <ssh config> with the managed block (old MeshDeck and legacy blocks removed first).
update_ssh_config() {
    local cfg="$1" hosts_json="$2" self_id="${3:-}" local_names="${4:-}" tmp block
    if ! block="$(build_ssh_config_block "$hosts_json" "$self_id" "$local_names")"; then
        return 1
    fi
    mkdir -p "$(dirname "$cfg")"
    tmp="$(mktemp "$cfg.XXXXXX")"
    if [[ -f "$cfg" ]]; then
        if ! strip_managed_ssh_blocks "$cfg" > "$tmp"; then
            rm -f "$tmp"
            log_warn "$cfg has a managed block without its END marker; left unchanged. Fix the file by hand and re-run." >&2
            return 1
        fi
    fi
    # Strip trailing blank lines
    sed -i -e :a -e '/^\n*$/{$d;N;ba' -e '}' "$tmp" 2>/dev/null || true
    if [[ -s "$tmp" ]]; then
        printf '\n' >> "$tmp"
    fi
    printf '%s\n' "$block" >> "$tmp"
    chmod 600 "$tmp"
    mv -f "$tmp" "$cfg"
}

# m-9: the Tailscale short name is the first label of Self.DNSName (not Self.HostName).
tailscale_short_name() {
    local dns=""
    command -v tailscale >/dev/null 2>&1 || return 0
    if command -v jq >/dev/null 2>&1; then
        dns="$(tailscale status --json 2>/dev/null | jq -r '.Self.DNSName // ""' 2>/dev/null || true)"
    elif command -v python3 >/dev/null 2>&1; then
        dns="$(tailscale status --json 2>/dev/null | python3 -c 'import json,sys; print((json.load(sys.stdin).get("Self") or {}).get("DNSName") or "")' 2>/dev/null || true)"
    fi
    dns="${dns%%.*}"
    if [[ -n "$dns" && "$dns" =~ $TAILSCALE_LABEL_PATTERN ]]; then
        printf '%s\n' "$dns"
    fi
}

upsert_rustdesk_option() {
    local cfg="$1"
    local key="$2"
    local val="$3"
    local is_root="${4:-0}"
    local tmp_file
    tmp_file="$(mktemp /tmp/RustDesk2.toml.XXXXXX)"

    if [[ "$is_root" -eq 1 ]]; then
        if sudo test -f "$cfg"; then
            sudo cat "$cfg" > "$tmp_file"
        else
            : > "$tmp_file"
        fi
    else
        if [[ -f "$cfg" ]]; then
            cat "$cfg" > "$tmp_file"
        else
            : > "$tmp_file"
        fi
    fi

    local out_file
    out_file="$(mktemp /tmp/RustDesk2.toml.out.XXXXXX)"
    if grep -qE "^[[:space:]]*${key}[[:space:]]*=" "$tmp_file"; then
        awk -v k="$key" -v v="$val" '
            $0 ~ "^[[:space:]]*" k "[[:space:]]*=" && !done {
                print k " = '\''" v "'\''"
                done=1
                next
            }
            { print }
        ' "$tmp_file" > "$out_file"
    elif grep -qE '^[[:space:]]*\[options\][[:space:]]*$' "$tmp_file"; then
        awk -v k="$key" -v v="$val" '
            { print }
            /^[[:space:]]*\[options\][[:space:]]*$/ && !done {
                print k " = '\''" v "'\''"
                done=1
            }
        ' "$tmp_file" > "$out_file"
    else
        cat "$tmp_file" > "$out_file"
        if [[ -s "$out_file" ]]; then
            printf '\n' >> "$out_file"
        fi
        printf "[options]\n%s = '%s'\n" "$key" "$val" >> "$out_file"
    fi

    if [[ "$is_root" -eq 1 ]]; then
        sudo mkdir -p "$(dirname "$cfg")"
        sudo install -m 600 -o root -g root "$out_file" "$cfg"
    else
        mkdir -p "$(dirname "$cfg")"
        install -m 600 "$out_file" "$cfg"
    fi
    rm -f "$tmp_file" "$out_file"
}

check_port_21118_listening() {
    if command -v ss >/dev/null 2>&1; then
        ss -tln 2>/dev/null | grep -qE '[:.]21118[[:space:]]'
    elif command -v netstat >/dev/null 2>&1; then
        netstat -tln 2>/dev/null | grep -qE '[:.]21118[[:space:]]'
    else
        return 1
    fi
}

# Spec 6.1 (m-8), MIGRATION(ufw-comments): delete rules whose comment starts with the legacy "PC Bridge " (highest number first,
# so the remaining numbers stay valid). Only called while ufw is active.
remove_legacy_ufw_rules() {
    local nums n removed=0
    # MIGRATION(ufw-comments): rules added by older installers carry "# PC Bridge ..." comments.
    nums="$(sudo ufw status numbered 2>/dev/null | sed -n 's/^\[ *\([0-9][0-9]*\)\].*# PC Bridge .*$/\1/p' | sort -rn || true)"
    for n in $nums; do
        if sudo ufw --force delete "$n" >/dev/null 2>&1; then
            removed=$((removed + 1))
        fi
    done
    if [[ "$removed" -gt 0 ]]; then
        log_ok "Removed $removed legacy UFW rule(s)."
    fi
}

configure_ufw_rules() {
    if ! command -v ufw >/dev/null 2>&1; then
        log_info "UFW is not installed; skipping firewall rule setup."
        return 0
    fi
    local ufw_status
    ufw_status="$(sudo ufw status 2>/dev/null || true)"
    local ufw_active=0
    if printf '%s\n' "$ufw_status" | grep -q "^Status: active"; then
        ufw_active=1
    fi
    if [[ "$ufw_active" -eq 1 || "$ENABLE_UFW" -eq 1 ]]; then
        if [[ "$ufw_active" -eq 1 ]]; then
            remove_legacy_ufw_rules
        fi
        local cidr
        for cidr in 192.168.0.0/16 10.0.0.0/8 172.16.0.0/12 100.64.0.0/10; do
            sudo ufw allow from "$cidr" to any port 22 proto tcp comment "MeshDeck SSH" >/dev/null
            sudo ufw allow from "$cidr" to any port 21118 proto tcp comment "MeshDeck RustDesk Direct TCP" >/dev/null
            sudo ufw allow from "$cidr" to any port 21118 proto udp comment "MeshDeck RustDesk Direct UDP" >/dev/null
            sudo ufw allow from "$cidr" to any port 21119 proto udp comment "MeshDeck RustDesk Discovery UDP" >/dev/null
        done
        log_ok "Configured UFW allow rules for 22/tcp, 21118/tcp, 21118/udp, 21119/udp (LAN + Tailscale)."
        if [[ "$ENABLE_UFW" -eq 1 && "$ufw_active" -eq 0 ]]; then
            sudo ufw --force enable >/dev/null
            log_ok "Enabled UFW (--enable-ufw)."
            # Rules are listed by 'ufw status numbered' only while ufw is active.
            remove_legacy_ufw_rules
        fi
    else
        log_info "UFW is installed but inactive; leaving unchanged (pass --enable-ufw to enable)."
    fi
}

configure_and_verify_rustdesk() {
    local strict="${1:-0}"
    if ! command -v rustdesk >/dev/null 2>&1; then
        log_warn "rustdesk command not found; skipping RustDesk Direct IP setup."
        if [[ "$strict" -eq 1 ]]; then return 1; fi
        return 0
    fi

    local root_cfg="/root/.config/rustdesk/RustDesk2.toml"
    local user_cfg="$HOME/.config/rustdesk/RustDesk2.toml"

    # Stop service BEFORE editing so 'sync config from root' cannot overwrite our changes.
    # Ignore SIGTERM briefly because rustdesk.service ExecStop runs `pkill -f "rustdesk --"`,
    # which matches CLI invocations like `--repair-rustdesk --allow-bridge-sudo`.
    if systemctl is-active --quiet rustdesk 2>/dev/null; then
        log_info "Stopping rustdesk service before updating configs..."
        trap '' TERM
        sudo systemctl stop rustdesk || log_warn "Could not stop rustdesk service cleanly."
        sleep 1
        trap - TERM
    fi

    upsert_rustdesk_option "$root_cfg" "direct-server" "Y" 1
    upsert_rustdesk_option "$root_cfg" "direct-access-port" "21118" 1
    upsert_rustdesk_option "$root_cfg" "verification-method" "use-both-passwords" 1
    log_ok "Updated $root_cfg (direct-server = 'Y', direct-access-port = '21118', verification-method = 'use-both-passwords')."

    upsert_rustdesk_option "$user_cfg" "direct-server" "Y" 0
    upsert_rustdesk_option "$user_cfg" "direct-access-port" "21118" 0
    upsert_rustdesk_option "$user_cfg" "verification-method" "use-both-passwords" 0
    log_ok "Updated $user_cfg (direct-server = 'Y', direct-access-port = '21118', verification-method = 'use-both-passwords')."

    if ! sudo systemctl enable --now rustdesk 2>/dev/null; then
        log_warn "Could not enable/start rustdesk service automatically."
        if [[ "$strict" -eq 1 ]]; then return 1; fi
        return 0
    fi

    if [[ -n "$RUSTDESK_PASSWORD" ]]; then
        if [[ ! "$RUSTDESK_PASSWORD" =~ ^[A-Za-z0-9]{12,64}$ ]]; then
            echo "ERROR: RustDesk password must match ^[A-Za-z0-9]{12,64}$ (12-64 ASCII alphanumeric characters)." >&2
            return 1
        fi
        # Wait for rustdesk service/IPC to finish starting before invoking --password
        local pw_wait
        for pw_wait in $(seq 1 12); do
            if check_port_21118_listening; then
                break
            fi
            sleep 1
        done
        sleep 1
        if sudo rustdesk --password "$RUSTDESK_PASSWORD" >/dev/null 2>&1; then
            log_ok "Configured RustDesk permanent password via CLI."
            trap '' TERM
            if ! sudo systemctl restart rustdesk 2>/dev/null; then
                trap - TERM
                log_warn "Could not restart rustdesk service after applying password."
                if [[ "$strict" -eq 1 ]]; then return 1; fi
            else
                trap - TERM
                log_ok "Restarted rustdesk service after applying password."
            fi
        else
            log_warn "Failed to apply RustDesk permanent password via CLI."
            if [[ "$strict" -eq 1 ]]; then return 1; fi
        fi
    fi

    # Verify TCP 21118 is listening and direct-server persisted after service start
    local ok_port=0
    local i
    for i in $(seq 1 12); do
        if check_port_21118_listening; then
            ok_port=1
            break
        fi
        sleep 1
    done

    local ok_root=0
    local ok_user=0
    if sudo grep -qE "^[[:space:]]*direct-server[[:space:]]*=[[:space:]]*['\"]Y['\"][[:space:]]*$" "$root_cfg" 2>/dev/null; then
        ok_root=1
    fi
    if grep -qE "^[[:space:]]*direct-server[[:space:]]*=[[:space:]]*['\"]Y['\"][[:space:]]*$" "$user_cfg" 2>/dev/null; then
        ok_user=1
    fi

    if [[ "$ok_root" -eq 1 && "$ok_user" -eq 1 && "$ok_port" -eq 1 ]]; then
        log_ok "Verified RustDesk Direct IP: root=Y, user=Y, TCP 21118 LISTEN."
        return 0
    fi

    log_warn "RustDesk Direct IP verification failed: root_direct=$ok_root user_direct=$ok_user tcp_21118_listen=$ok_port"
    if [[ "$strict" -eq 1 ]]; then
        return 1
    fi
    return 0
}

install_bridge_sudoers() {
    local target_user="${USER:-$(id -un)}"
    local wrapper_path="/usr/local/bin/meshdeck-set-rustdesk-pw"
    # MIGRATION(rustdesk-helper): helper installed by older installers; removed after the new sudoers rules are in place.
    local legacy_wrapper_path="/usr/local/bin/pc-bridge-set-rustdesk-pw"
    local tmp_wrapper
    tmp_wrapper="$(mktemp /tmp/meshdeck-set-rustdesk-pw.XXXXXX)"

    cat > "$tmp_wrapper" <<'WRAPPER_EOF'
#!/usr/bin/env bash
set -euo pipefail

IFS= read -r pw || true
pw="${pw%$'\r'}"

if [[ ! "$pw" =~ ^[A-Za-z0-9]{12,64}$ ]]; then
    echo "ERROR: Invalid password format" >&2
    exit 1
fi

upsert_opt() {
    local cfg="$1"
    local key="$2"
    local val="$3"
    local owner="$4"
    local group="$5"
    local tmp_in tmp_out
    tmp_in="$(mktemp /tmp/rd-pw-in.XXXXXX)"
    tmp_out="$(mktemp /tmp/rd-pw-out.XXXXXX)"

    if [[ -f "$cfg" ]]; then
        cat "$cfg" > "$tmp_in"
    else
        : > "$tmp_in"
    fi

    if grep -qE "^[[:space:]]*${key}[[:space:]]*=" "$tmp_in"; then
        awk -v k="$key" -v v="$val" '
            $0 ~ "^[[:space:]]*" k "[[:space:]]*=" && !done {
                print k " = '\''" v "'\''"
                done=1
                next
            }
            { print }
        ' "$tmp_in" > "$tmp_out"
    elif grep -qE '^[[:space:]]*\[options\][[:space:]]*$' "$tmp_in"; then
        awk -v k="$key" -v v="$val" '
            { print }
            /^[[:space:]]*\[options\][[:space:]]*$/ && !done {
                print k " = '\''" v "'\''"
                done=1
            }
        ' "$tmp_in" > "$tmp_out"
    else
        cat "$tmp_in" > "$tmp_out"
        if [[ -s "$tmp_out" ]]; then
            printf '\n' >> "$tmp_out"
        fi
        printf "[options]\n%s = '%s'\n" "$key" "$val" >> "$tmp_out"
    fi

    local cfg_dir
    cfg_dir="$(dirname "$cfg")"
    mkdir -p "$cfg_dir"
    if [[ "$owner" != "root" ]]; then
        chown "$owner:$group" "$cfg_dir" 2>/dev/null || true
    fi
    install -m 600 -o "$owner" -g "$group" "$tmp_out" "$cfg"
    rm -f "$tmp_in" "$tmp_out"
}

trap '' TERM
if systemctl is-active --quiet rustdesk 2>/dev/null; then
    systemctl stop rustdesk >/dev/null 2>&1 || true
    sleep 1
fi

root_cfg="/root/.config/rustdesk/RustDesk2.toml"
upsert_opt "$root_cfg" "direct-server" "Y" "root" "root"
upsert_opt "$root_cfg" "direct-access-port" "21118" "root" "root"
upsert_opt "$root_cfg" "verification-method" "use-both-passwords" "root" "root"

if [[ $# -ge 1 && -n "${1:-}" ]]; then
    target_usr="$1"
    if [[ "$target_usr" =~ ^[a-z_][a-z0-9_-]*\$?$ ]]; then
        user_home="$(getent passwd "$target_usr" | cut -d: -f6 || true)"
        user_grp="$(id -gn "$target_usr" 2>/dev/null || echo "$target_usr")"
        if [[ -n "$user_home" && -d "$user_home" ]]; then
            user_cfg="${user_home}/.config/rustdesk/RustDesk2.toml"
            upsert_opt "$user_cfg" "direct-server" "Y" "$target_usr" "$user_grp"
            upsert_opt "$user_cfg" "direct-access-port" "21118" "$target_usr" "$user_grp"
            upsert_opt "$user_cfg" "verification-method" "use-both-passwords" "$target_usr" "$user_grp"
        fi
    fi
fi

systemctl enable --now rustdesk >/dev/null 2>&1

# Wait until RustDesk daemon/IPC is ready (TCP 21118 listening) before calling --password
for _i in $(seq 1 15); do
    if ss -tln 2>/dev/null | grep -qE '[:.]21118[[:space:]]'; then
        break
    fi
    sleep 1
done
sleep 1

pw_has_value() {
    local f="$1"
    [[ -f "$f" ]] && grep -qE "^[[:space:]]*password[[:space:]]*=[[:space:]]*'[^']+'" "$f" 2>/dev/null
}

pw_applied=0
for _try in 1 2 3; do
    pw_out="$(rustdesk --password "$pw" 2>&1 || true)"
    sleep 1
    if pw_has_value "/root/.config/rustdesk/RustDesk.toml"; then
        pw_applied=1
        break
    fi
    if [[ -n "${user_home:-}" ]] && pw_has_value "${user_home}/.config/rustdesk/RustDesk.toml"; then
        pw_applied=1
        break
    fi
    sleep 1
done

if [[ "$pw_applied" -ne 1 ]]; then
    trap - TERM
    echo "ERROR: rustdesk --password did not persist a password to RustDesk.toml (detail: ${pw_out:-none})" >&2
    exit 1
fi

systemctl restart rustdesk >/dev/null 2>&1
for _i in $(seq 1 10); do
    if ss -tln 2>/dev/null | grep -qE '[:.]21118[[:space:]]'; then
        break
    fi
    sleep 1
done
trap - TERM
printf 'OK\n'
exit 0
WRAPPER_EOF

    sudo install -m 755 -o root -g root "$tmp_wrapper" "$wrapper_path"
    rm -f "$tmp_wrapper"
    log_ok "Installed RustDesk password wrapper at $wrapper_path (root:root, 755)."

    local sudoers_file="/etc/sudoers.d/99-meshdeck"
    # MIGRATION(linux-sudoers): sudoers file installed by older installers; removed after the new one passes visudo.
    local legacy_sudoers_file="/etc/sudoers.d/99-pc-bridge"
    local tmp_sudoers
    tmp_sudoers="$(mktemp /tmp/99-meshdeck-sudoers.XXXXXX)"

    cat > "$tmp_sudoers" <<EOF
# Managed by MeshDeck install-bridge.sh (--allow-bridge-sudo)
# Narrow NOPASSWD rules for MeshDeck maintenance only.
Defaults:${target_user} !requiretty
${target_user} ALL=(root) NOPASSWD: /usr/bin/systemctl start rustdesk, /usr/bin/systemctl stop rustdesk, /usr/bin/systemctl restart rustdesk, /usr/bin/systemctl enable --now rustdesk, /usr/bin/systemctl reload ssh, /usr/bin/systemctl reload sshd, /usr/bin/systemctl reload systemd-logind, /usr/sbin/ufw status, /usr/sbin/ufw status verbose, /usr/sbin/sshd -t, /usr/local/bin/meshdeck-set-rustdesk-pw, /usr/local/bin/meshdeck-set-rustdesk-pw *
EOF

    if ! command -v visudo >/dev/null 2>&1 && ! sudo sh -c 'command -v visudo' >/dev/null 2>&1; then
        echo "ERROR: visudo not found; the sudoers file cannot be validated. Aborting (nothing changed in /etc/sudoers.d)." >&2
        rm -f "$tmp_sudoers"
        return 1
    fi
    if ! sudo visudo -cf "$tmp_sudoers" >/dev/null; then
        echo "ERROR: Generated sudoers file failed visudo -cf validation! Aborting." >&2
        rm -f "$tmp_sudoers"
        return 1
    fi

    sudo install -m 440 -o root -g root "$tmp_sudoers" "$sudoers_file"
    rm -f "$tmp_sudoers"
    log_ok "Installed narrow NOPASSWD sudoers rules at $sudoers_file for $target_user."

    if sudo test -e "$legacy_sudoers_file"; then
        sudo rm -f "$legacy_sudoers_file"
        log_ok "Removed legacy sudoers file $legacy_sudoers_file."
    fi
    if sudo test -e "$legacy_wrapper_path"; then
        sudo rm -f "$legacy_wrapper_path"
        log_ok "Removed legacy RustDesk password helper $legacy_wrapper_path."
    fi
}

# MIGRATION(linux-sudoers): M-2 / spec 6.1 / AC-23. Older installers left /etc/sudoers.d/99-pc-bridge and
# /usr/local/bin/pc-bridge-set-rustdesk-pw. When either exists the new narrow rules are installed (visudo
# checked) and the old files removed even without --allow-bridge-sudo, so the old NOPASSWD rules do not survive.
legacy_bridge_sudo_present() {
    sudo test -e /etc/sudoers.d/99-pc-bridge || sudo test -e /usr/local/bin/pc-bridge-set-rustdesk-pw  # MIGRATION(linux-sudoers)
}

# ---------------------------------------------------------------------------
# Main flow (not run when this file is sourced for tests)
# ---------------------------------------------------------------------------
if [[ "${BASH_SOURCE[0]}" != "$0" ]]; then
    return 0
fi

parse_args "$@"

SCRIPT_PATH="$(readlink -f "$0")"
SCRIPT_DIR="$(dirname "$SCRIPT_PATH")"
BRIDGE_ROOT="$(dirname "$SCRIPT_DIR")"
HOSTS_JSON="$BRIDGE_ROOT/config/hosts.json"

echo "MeshDeck Installer (Linux)"
echo "BridgeRoot: $BRIDGE_ROOT"

SSH_DIR="$HOME/.ssh"
KEY_PATH="$SSH_DIR/id_ed25519_bridge"
PUB_KEY_PATH="$KEY_PATH.pub"
LOCAL_HOSTNAME="$(hostname)"
LOCAL_SHORT_HOSTNAME="$(local_short_hostname)"

if [[ "$REPAIR_RUSTDESK" -eq 1 ]]; then
    log_step "Repair mode: RustDesk Direct IP + UFW + verification"
    configure_and_verify_rustdesk 1
    configure_ufw_rules
    if [[ "$ALLOW_BRIDGE_SUDO" -eq 1 ]]; then
        log_step "Installing narrow MeshDeck sudoers rules (--allow-bridge-sudo)"
        install_bridge_sudoers
    elif legacy_bridge_sudo_present; then
        # MIGRATION(linux-sudoers): replace the legacy sudoers rules / helper (M-2).
        log_step "Migrating legacy sudoers rules (99-pc-bridge) to the MeshDeck ones"
        install_bridge_sudoers
    fi
    exit 0
fi

# ---------------------------------------------------------------------------
# Step 0: Migrate configuration (hosts.json hand-over, hub-host merge, host ID) - spec 2.2, 3.6, 6.1
# ---------------------------------------------------------------------------
LEGACY_ROOTS=()
while IFS= read -r _legacy_root; do
    LEGACY_ROOTS+=("$_legacy_root")
done < <(legacy_root_candidates "$HOME")

if [[ "$REPORT_ONLY" -eq 0 ]]; then
    log_step "Step 0: Migrating configuration (hosts.json, hub-host.json, host ID)"
    COPIED_FROM="$(copy_legacy_hosts_json "$BRIDGE_ROOT" "${LEGACY_ROOTS[@]}")"
    if [[ -n "$COPIED_FROM" ]]; then
        log_ok "Copied hosts.json from legacy install: $COPIED_FROM"
    fi
    MERGE_RC=0
    merge_hub_host_json "$BRIDGE_ROOT" || MERGE_RC=$?
    case "$MERGE_RC" in
        0) log_ok "Merged config/hub-host.json into config/hosts.json." ;;
        1) log_info "No config/hub-host.json; hosts.json left as is." ;;
        *) log_warn "config/hub-host.json was not merged (see the warning above)." ;;
    esac
fi

HOST_ID="$(resolve_self_host_id "$HOST_ID_ARG" "$BRIDGE_ROOT" "$LOCAL_SHORT_HOSTNAME")"
if [[ -z "$HOST_ID" || ! "$HOST_ID" =~ $HOST_ID_PATTERN ]]; then
    if [[ -n "$HOST_ID" ]]; then
        log_warn "Resolved host ID '$HOST_ID' does not match ^[a-z0-9][a-z0-9-]{1,31}\$; deriving one from the hostname instead (pass --host-id to choose)."
    fi
    HOST_ID="$(convert_to_host_id "$LOCAL_SHORT_HOSTNAME")"
    log_info "Host ID derived from hostname '$LOCAL_SHORT_HOSTNAME': $HOST_ID (pass --host-id <id> to override)."
fi
echo "HostId: $HOST_ID"

if [[ "$REPORT_ONLY" -eq 0 ]]; then
    if write_self_json "$BRIDGE_ROOT" "$HOST_ID"; then
        log_ok "Wrote $BRIDGE_ROOT/state/self.json (hostId=$HOST_ID)."
    fi
    while IFS= read -r _notice; do
        [[ -n "$_notice" ]] && log_warn "$_notice"
    done < <(legacy_root_notices "$BRIDGE_ROOT" "${LEGACY_ROOTS[@]}")
fi

if [[ "$REPORT_ONLY" -eq 0 ]]; then
if ! command -v apt-get >/dev/null 2>&1; then
    echo "ERROR: apt-get not found. This installer targets Linux Mint / Ubuntu / Debian." >&2
    exit 1
fi

# ---------------------------------------------------------------------------
# Step 1: Install base packages and enable OpenSSH server
# ---------------------------------------------------------------------------
log_step "Step 1: Installing base packages and enabling OpenSSH server"
sudo apt-get update
sudo apt-get install -y openssh-server curl jq git tar ca-certificates net-tools

SSH_SVC="ssh"
if ! systemctl list-unit-files ssh.service >/dev/null 2>&1 || ! systemctl status ssh >/dev/null 2>&1; then
    if systemctl list-unit-files sshd.service >/dev/null 2>&1; then
        SSH_SVC="sshd"
    fi
fi

if sudo systemctl enable --now ssh 2>/dev/null; then
    SSH_SVC="ssh"
    log_ok "Enabled and started service 'ssh'."
elif sudo systemctl enable --now sshd 2>/dev/null; then
    SSH_SVC="sshd"
    log_ok "Enabled and started service 'sshd'."
else
    log_warn "Could not enable/start ssh or sshd service automatically."
fi

# ---------------------------------------------------------------------------
# Step 2: Optional RustDesk (default) and Tailscale (--install-tailscale)
# ---------------------------------------------------------------------------
log_step "Step 2: Optional packages (RustDesk / Tailscale)"
if [[ "$SKIP_PACKAGES" -eq 1 ]]; then
    log_info "Skipped optional package installation (--skip-packages)."
else
    if [[ "$INSTALL_TAILSCALE" -eq 1 ]]; then
        if command -v tailscale >/dev/null 2>&1; then
            log_ok "Already installed: tailscale"
        else
            log_info "Installing Tailscale (--install-tailscale)..."
            if curl -fsSL https://tailscale.com/install.sh | sh; then
                log_ok "Installed Tailscale. Run 'sudo tailscale up' to join your tailnet."
            else
                log_warn "Tailscale installation failed (continuing)."
            fi
        fi
    else
        log_info "Tailscale is not installed by default (pass --install-tailscale if needed)."
    fi

    if command -v rustdesk >/dev/null 2>&1; then
        log_ok "Already installed: rustdesk"
    else
        log_info "Checking GitHub releases for latest RustDesk x86_64 .deb..."
        RD_JSON="$(curl -fsSL -H 'User-Agent: MeshDeck-Installer' https://api.github.com/repos/rustdesk/rustdesk/releases/latest 2>/dev/null || true)"
        RD_URL=""
        if [[ -n "$RD_JSON" ]]; then
            RD_URL="$(printf '%s' "$RD_JSON" | jq -r '.assets[] | select(.name | test("^rustdesk-.*-x86_64\\.deb$")) | select(.name | test("sciter") | not) | .browser_download_url' | head -n 1 || true)"
            if [[ -z "$RD_URL" || "$RD_URL" == "null" ]]; then
                RD_URL="$(printf '%s' "$RD_JSON" | jq -r '.assets[] | select(.name | test("^rustdesk-.*-x86_64\\.deb$")) | .browser_download_url' | head -n 1 || true)"
            fi
        fi
        if [[ -n "$RD_URL" && "$RD_URL" != "null" ]]; then
            RD_DEB="/tmp/rustdesk.deb"
            log_info "Downloading $RD_URL -> $RD_DEB"
            if curl -fsSL -L -o "$RD_DEB" "$RD_URL" && sudo apt-get install -y "$RD_DEB"; then
                log_ok "Installed RustDesk from $RD_DEB"
            else
                log_warn "RustDesk download/install failed (continuing)."
            fi
            rm -f "$RD_DEB"
        else
            log_warn "Could not locate RustDesk x86_64 .deb asset from GitHub API (continuing)."
        fi
    fi
fi

if command -v rustdesk >/dev/null 2>&1; then
    configure_and_verify_rustdesk 0
fi

# ---------------------------------------------------------------------------
# Step 3: Write and validate /etc/ssh/sshd_config.d/99-meshdeck.conf
# ---------------------------------------------------------------------------
log_step "Step 3: Configuring OpenSSH server drop-in"
SSHD_DROPIN_DIR="/etc/ssh/sshd_config.d"
SSHD_DROPIN="$SSHD_DROPIN_DIR/99-meshdeck.conf"
# MIGRATION(linux-dropins): drop-in written by older installers; removed once 'sshd -t' accepts the new one.
LEGACY_SSHD_DROPIN="$SSHD_DROPIN_DIR/99-pc-bridge.conf"
SSHD_BACKUP=""

sudo mkdir -p "$SSHD_DROPIN_DIR"
if sudo test -f "$SSHD_DROPIN"; then
    SSHD_BACKUP="$(mktemp /tmp/99-meshdeck.conf.XXXXXX)"
    sudo cp "$SSHD_DROPIN" "$SSHD_BACKUP"
fi

{
    echo "# Managed by MeshDeck install-bridge.sh"
    echo "PubkeyAuthentication yes"
    echo "PermitEmptyPasswords no"
    echo "PermitRootLogin no"
    if [[ "$LOCKDOWN_SSH" -eq 1 ]]; then
        echo "PasswordAuthentication no"
    else
        echo "# PasswordAuthentication no  (enable via --lockdown-ssh after verifying key auth)"
    fi
} | sudo tee "$SSHD_DROPIN" >/dev/null

if [[ "$LOCKDOWN_SSH" -eq 1 ]]; then
    log_ok "PasswordAuthentication set to 'no' (--lockdown-ssh)."
else
    log_warn "PasswordAuthentication left at default. Verify key auth, then re-run with --lockdown-ssh."
fi

if sudo sshd -t; then
    log_ok "Validated sshd configuration with 'sudo sshd -t'."
    sudo rm -f "$SSHD_BACKUP" 2>/dev/null || true
    if sudo test -e "$LEGACY_SSHD_DROPIN"; then
        sudo rm -f "$LEGACY_SSHD_DROPIN"
        log_ok "Removed legacy sshd drop-in $LEGACY_SSHD_DROPIN."
    fi
    if sudo systemctl reload ssh 2>/dev/null || sudo systemctl reload sshd 2>/dev/null; then
        log_ok "Reloaded SSH service ($SSH_SVC)."
    else
        log_warn "Could not reload ssh/sshd service."
    fi
else
    echo "ERROR: 'sudo sshd -t' failed! Rolling back $SSHD_DROPIN." >&2
    if [[ -n "$SSHD_BACKUP" && -f "$SSHD_BACKUP" ]]; then
        sudo cp "$SSHD_BACKUP" "$SSHD_DROPIN"
        rm -f "$SSHD_BACKUP"
    else
        sudo rm -f "$SSHD_DROPIN"
    fi
    exit 1
fi

# ---------------------------------------------------------------------------
# Step 4: Firewall (ufw)
# ---------------------------------------------------------------------------
log_step "Step 4: Checking UFW firewall rules"
configure_ufw_rules

# ---------------------------------------------------------------------------
# Step 5: Optional AC-only no-sleep setting (--no-sleep)
# ---------------------------------------------------------------------------
if [[ "$NO_SLEEP" -eq 1 ]]; then
    log_step "Step 5: Configuring AC-only no-sleep settings (--no-sleep)"
    LOGIND_DIR="/etc/systemd/logind.conf.d"
    LOGIND_CONF="$LOGIND_DIR/99-meshdeck.conf"
    # MIGRATION(linux-dropins): logind drop-in written by older installers; removed after the new one is written.
    LEGACY_LOGIND_CONF="$LOGIND_DIR/99-pc-bridge.conf"
    sudo mkdir -p "$LOGIND_DIR"
    sudo tee "$LOGIND_CONF" >/dev/null <<'EOF'
# Managed by MeshDeck install-bridge.sh (--no-sleep)
# AC-only: battery lid/sleep settings are intentionally not modified.
[Login]
HandleLidSwitchExternalPower=ignore
HandleLidSwitchDocked=ignore
IdleAction=ignore
EOF
    log_ok "Wrote $LOGIND_CONF (HandleLidSwitchExternalPower=ignore, HandleLidSwitchDocked=ignore, IdleAction=ignore)."
    if sudo test -e "$LEGACY_LOGIND_CONF"; then
        sudo rm -f "$LEGACY_LOGIND_CONF"
        log_ok "Removed legacy logind drop-in $LEGACY_LOGIND_CONF."
    fi

    if sudo systemctl reload systemd-logind 2>/dev/null; then
        log_ok "Reloaded systemd-logind (lid/sleep settings applied immediately without reboot)."
    elif sudo systemctl kill -s HUP systemd-logind 2>/dev/null; then
        log_ok "Sent SIGHUP to systemd-logind (lid/sleep settings applied)."
    else
        log_warn "Could not reload systemd-logind automatically; reboot to apply $LOGIND_CONF."
    fi

    SESSION_DBUS="${DBUS_SESSION_BUS_ADDRESS:-}"
    if [[ -z "$SESSION_DBUS" && -e "/run/user/$(id -u)/bus" ]]; then
        SESSION_DBUS="unix:path=/run/user/$(id -u)/bus"
    fi

    if command -v xfconf-query >/dev/null 2>&1; then
        if [[ -n "$SESSION_DBUS" ]] \
            && DBUS_SESSION_BUS_ADDRESS="$SESSION_DBUS" xfconf-query -c xfce4-power-manager -p /xfce4-power-manager/inactivity-on-ac -n -t uint -s 0 2>/dev/null \
            && DBUS_SESSION_BUS_ADDRESS="$SESSION_DBUS" xfconf-query -c xfce4-power-manager -p /xfce4-power-manager/lid-action-on-ac -n -t uint -s 0 2>/dev/null; then
            log_ok "Configured Xfce Power Manager AC settings (inactivity-on-ac=0, lid-action-on-ac=0; battery settings untouched)."
            DPMS_ENABLED="$(DBUS_SESSION_BUS_ADDRESS="$SESSION_DBUS" xfconf-query -c xfce4-power-manager -p /xfce4-power-manager/dpms-enabled 2>/dev/null || echo 'default')"
            LOCK_SUSP="$(DBUS_SESSION_BUS_ADDRESS="$SESSION_DBUS" xfconf-query -c xfce4-power-manager -p /xfce4-power-manager/lock-screen-suspend-hibernate 2>/dev/null || echo 'default')"
            log_info "Xfce screen state: dpms-enabled=$DPMS_ENABLED, lock-screen-suspend-hibernate=$LOCK_SUSP"
        else
            log_warn "Could not apply Xfce Power Manager AC settings (D-Bus session unavailable or xfconf-query failed)."
            log_info "After logging into the GUI session, run manually:"
            log_info "  xfconf-query -c xfce4-power-manager -p /xfce4-power-manager/inactivity-on-ac -n -t uint -s 0"
            log_info "  xfconf-query -c xfce4-power-manager -p /xfce4-power-manager/lid-action-on-ac -n -t uint -s 0"
        fi
    fi

    if command -v gsettings >/dev/null 2>&1; then
        GS_SCHEMAS="$(gsettings list-schemas 2>/dev/null || true)"

        if printf '%s\n' "$GS_SCHEMAS" | grep -qx 'org.cinnamon.settings-daemon.plugins.power'; then
            if [[ -n "$SESSION_DBUS" ]] \
                && DBUS_SESSION_BUS_ADDRESS="$SESSION_DBUS" gsettings set org.cinnamon.settings-daemon.plugins.power sleep-inactive-ac-type 'nothing' 2>/dev/null \
                && DBUS_SESSION_BUS_ADDRESS="$SESSION_DBUS" gsettings set org.cinnamon.settings-daemon.plugins.power sleep-inactive-ac-timeout 0 2>/dev/null \
                && DBUS_SESSION_BUS_ADDRESS="$SESSION_DBUS" gsettings set org.cinnamon.settings-daemon.plugins.power lid-close-ac-action 'nothing' 2>/dev/null; then
                log_ok "Configured Cinnamon AC power settings (sleep-inactive-ac-type=nothing, timeout=0, lid-close-ac-action=nothing)."
            else
                log_warn "Could not apply Cinnamon AC power settings via gsettings (D-Bus session unavailable)."
            fi
        fi

        if printf '%s\n' "$GS_SCHEMAS" | grep -qx 'org.gnome.settings-daemon.plugins.power'; then
            if [[ -n "$SESSION_DBUS" ]] \
                && DBUS_SESSION_BUS_ADDRESS="$SESSION_DBUS" gsettings set org.gnome.settings-daemon.plugins.power sleep-inactive-ac-type 'nothing' 2>/dev/null \
                && DBUS_SESSION_BUS_ADDRESS="$SESSION_DBUS" gsettings set org.gnome.settings-daemon.plugins.power sleep-inactive-ac-timeout 0 2>/dev/null; then
                log_ok "Configured GNOME AC power settings (sleep-inactive-ac-type=nothing, timeout=0)."
            else
                log_warn "Could not apply GNOME AC power settings via gsettings (D-Bus session unavailable)."
            fi
        fi

        if printf '%s\n' "$GS_SCHEMAS" | grep -qx 'org.mate.power-manager'; then
            if [[ -n "$SESSION_DBUS" ]] \
                && DBUS_SESSION_BUS_ADDRESS="$SESSION_DBUS" gsettings set org.mate.power-manager sleep-computer-ac 0 2>/dev/null \
                && DBUS_SESSION_BUS_ADDRESS="$SESSION_DBUS" gsettings set org.mate.power-manager button-lid-ac 'nothing' 2>/dev/null; then
                log_ok "Configured MATE AC power settings (sleep-computer-ac=0, button-lid-ac=nothing)."
            else
                log_warn "Could not apply MATE AC power settings via gsettings (D-Bus session unavailable)."
            fi
        fi
    fi

    log_info "AC-only no-sleep settings configured (battery sleep settings are unchanged)."
else
    log_info "Sleep/lid settings left unchanged (pass --no-sleep to disable sleep/lid suspend on AC power)."
fi

# ---------------------------------------------------------------------------
# Step 6: Generate local bridge SSH key pair
# ---------------------------------------------------------------------------
log_step "Step 6: Ensuring local bridge SSH key pair"
mkdir -p "$SSH_DIR"
chmod 700 "$SSH_DIR"

if [[ ! -f "$KEY_PATH" ]]; then
    ssh-keygen -t ed25519 -N "" -f "$KEY_PATH" -C "${LOCAL_HOSTNAME}-bridge"
    log_ok "Generated SSH key pair: $KEY_PATH"
else
    log_ok "Existing SSH key pair found: $KEY_PATH"
fi

# ---------------------------------------------------------------------------
# Step 7: Authorize peer public key if provided
# ---------------------------------------------------------------------------
if [[ -n "$PEER_PUBKEY" ]]; then
    log_step "Step 7: Registering peer public key"
    if [[ ! -f "$PEER_PUBKEY" ]]; then
        echo "ERROR: --peer-pubkey file not found: $PEER_PUBKEY" >&2
        exit 1
    fi
    KEY_LINE="$(grep -vE '^\s*(#|$)' "$PEER_PUBKEY" | tr -d '\r' | head -n 1 || true)"
    if [[ -z "$KEY_LINE" ]]; then
        echo "ERROR: No valid public key line found in $PEER_PUBKEY" >&2
        exit 1
    fi
    if ! printf '%s\n' "$KEY_LINE" | grep -qE '^(ssh-ed25519|ssh-rsa|ecdsa-sha2-[^ ]+) [A-Za-z0-9+/=]+'; then
        echo "ERROR: Invalid SSH public key format in $PEER_PUBKEY" >&2
        exit 1
    fi
    AUTH_KEYS="$SSH_DIR/authorized_keys"
    touch "$AUTH_KEYS"
    chmod 600 "$AUTH_KEYS"
    KEY_TYPE="$(printf '%s' "$KEY_LINE" | awk '{print $1}')"
    KEY_BLOB="$(printf '%s' "$KEY_LINE" | awk '{print $2}')"
    if grep -qF "${KEY_TYPE} ${KEY_BLOB}" "$AUTH_KEYS"; then
        log_ok "Peer public key already present in $AUTH_KEYS."
    else
        printf '%s\n' "$KEY_LINE" >> "$AUTH_KEYS"
        log_ok "Appended peer public key to $AUTH_KEYS."
    fi
fi

# ---------------------------------------------------------------------------
# Step 8: Update ~/.ssh/config from hosts.json
# ---------------------------------------------------------------------------
log_step "Step 8: Updating ~/.ssh/config"
SSH_CONFIG="$SSH_DIR/config"
if [[ -f "$HOSTS_JSON" ]]; then
    if update_ssh_config "$SSH_CONFIG" "$HOSTS_JSON" "$HOST_ID" "$LOCAL_SHORT_HOSTNAME $LOCAL_HOSTNAME"; then
        log_ok "Updated $SSH_CONFIG from $HOSTS_JSON (# BEGIN MESHDECK block; this PC '$HOST_ID' excluded)."
    else
        log_warn "Skipped ~/.ssh/config update (see the warning above; reading $HOSTS_JSON needs python3 or jq)."
    fi
else
    log_warn "Skipped ~/.ssh/config update (missing $HOSTS_JSON)."
fi

# ---------------------------------------------------------------------------
# Step 9: Symlink pc CLI and install skill doc
# ---------------------------------------------------------------------------
log_step "Step 9: Installing pc CLI symlink and skill document"
if [[ -f "$BRIDGE_ROOT/pc.sh" ]]; then
    chmod +x "$BRIDGE_ROOT/pc.sh"
    mkdir -p "$HOME/.local/bin"
    PC_LINK="$HOME/.local/bin/pc"
    PREV_PC_TARGET=""
    if [[ -L "$PC_LINK" ]]; then
        PREV_PC_TARGET="$(readlink "$PC_LINK" 2>/dev/null || true)"
    fi
    ln -sfn "$BRIDGE_ROOT/pc.sh" "$PC_LINK"
    if [[ -n "$PREV_PC_TARGET" && "$PREV_PC_TARGET" != "$BRIDGE_ROOT/pc.sh" ]]; then
        log_ok "Re-pointed $PC_LINK -> $BRIDGE_ROOT/pc.sh (was $PREV_PC_TARGET)"
    else
        log_ok "Symlinked $PC_LINK -> $BRIDGE_ROOT/pc.sh"
    fi
    case ":$PATH:" in
        *":$HOME/.local/bin:"*) ;;
        *) log_warn "$HOME/.local/bin is not in PATH. Add 'export PATH=\"\$HOME/.local/bin:\$PATH\"' to ~/.bashrc." ;;
    esac
else
    log_warn "$BRIDGE_ROOT/pc.sh not found; skipped symlink."
fi

SKILL_SRC="$BRIDGE_ROOT/docs/agent-skill.md"
SKILL_DST_DIR="$HOME/.gemini/config/skills/meshdeck"
# MIGRATION(skill-dir): skill directory used by older installers; removed after the new copy succeeds.
LEGACY_SKILL_DIR="$HOME/.gemini/config/skills/two-pc-bridge"
if [[ -f "$SKILL_SRC" ]]; then
    mkdir -p "$SKILL_DST_DIR"
    cp "$SKILL_SRC" "$SKILL_DST_DIR/SKILL.md"
    log_ok "Copied skill doc to $SKILL_DST_DIR/SKILL.md"
    if [[ -d "$LEGACY_SKILL_DIR" ]]; then
        rm -rf -- "$LEGACY_SKILL_DIR"
        log_ok "Removed legacy skill directory $LEGACY_SKILL_DIR"
    fi
fi
if [[ "$ALLOW_BRIDGE_SUDO" -eq 1 ]]; then
    log_step "Step 9b: Installing narrow MeshDeck sudoers rules (--allow-bridge-sudo)"
    install_bridge_sudoers
elif legacy_bridge_sudo_present; then
    # MIGRATION(linux-sudoers): replace the legacy sudoers rules / helper (M-2).
    log_step "Step 9b: Migrating legacy sudoers rules (99-pc-bridge) to the MeshDeck ones"
    install_bridge_sudoers
fi

fi

# ---------------------------------------------------------------------------
# Step 10: Registration Summary Box & Auto-Report
# ---------------------------------------------------------------------------
NODE_USER="${USER:-$(id -un)}"
LAN_IP="$(hostname -I 2>/dev/null | awk '{print $1}' || true)"
TS_HOST="$(tailscale_short_name || true)"
DEFAULT_IFACE="$(ip route show default 2>/dev/null | awk '/default/ {for(i=1;i<=NF;i++) if($i=="dev") {print $(i+1); exit}}' || true)"
MAC_ADDR="unknown"
if [[ -n "$DEFAULT_IFACE" ]]; then
    MAC_ADDR="$(ip link show "$DEFAULT_IFACE" 2>/dev/null | awk '/link\/ether/ {print $2; exit}' || echo "unknown")"
fi
OS_PRETTY="Linux"
if [[ -f /etc/os-release ]]; then
    OS_PRETTY="$(. /etc/os-release && printf '%s' "${PRETTY_NAME:-Linux}")"
fi
PUB_KEY_TEXT="$(cat "$PUB_KEY_PATH" 2>/dev/null || echo "(missing)")"

echo ""
echo "========================================================================"
echo "  MESHDECK NODE REGISTRATION SUMMARY"
echo "========================================================================"
echo "  hostId   : $HOST_ID"
echo "  hostname : $LOCAL_HOSTNAME"
echo "  user     : $NODE_USER"
echo "  LAN IP   : ${LAN_IP:-unknown}"
echo "  Tailscale: ${TS_HOST:-none}"
echo "  MAC      : ${MAC_ADDR:-unknown} (iface: ${DEFAULT_IFACE:-unknown})"
echo "  os       : $OS_PRETTY"
echo "  pubkey   :"
echo "    $PUB_KEY_TEXT"
echo "========================================================================"

if [[ -n "$HUB_URL" ]]; then
    HUB_BASE="${HUB_URL%/}"
    ENROLL_URL="${HUB_BASE}/api/enroll"
    MAC_CLEAN="$MAC_ADDR"
    if [[ "$MAC_CLEAN" == "unknown" ]]; then
        MAC_CLEAN=""
    fi
    PUB_KEY_CLEAN=""
    if [[ -f "$PUB_KEY_PATH" ]]; then
        PUB_KEY_CLEAN="$(tr -d '\r\n' < "$PUB_KEY_PATH" 2>/dev/null || true)"
    fi
    PAYLOAD=""
    if command -v jq >/dev/null 2>&1; then
        PAYLOAD="$(jq -n \
            --arg platform "linux" \
            --arg hostId "$HOST_ID" \
            --arg hostname "$LOCAL_HOSTNAME" \
            --arg user "$NODE_USER" \
            --arg lan "${LAN_IP:-}" \
            --arg tailscale "${TS_HOST:-}" \
            --arg mac "$MAC_CLEAN" \
            --arg os "$OS_PRETTY" \
            --arg publicKey "$PUB_KEY_CLEAN" \
            '{platform:$platform, hostId:$hostId, hostname:$hostname, user:$user, lan:$lan, tailscale:$tailscale, mac:$mac, os:$os, publicKey:$publicKey}')"
    elif command -v python3 >/dev/null 2>&1; then
        PAYLOAD="$(python3 -c 'import json, sys; print(json.dumps({"platform": "linux", "hostId": sys.argv[1], "hostname": sys.argv[2], "user": sys.argv[3], "lan": sys.argv[4], "tailscale": sys.argv[5], "mac": sys.argv[6], "os": sys.argv[7], "publicKey": sys.argv[8]}))' \
            "$HOST_ID" "$LOCAL_HOSTNAME" "$NODE_USER" "${LAN_IP:-}" "${TS_HOST:-}" "$MAC_CLEAN" "$OS_PRETTY" "$PUB_KEY_CLEAN")"
    fi

    log_step "Reporting node info to hub ($ENROLL_URL)"
    if [[ -z "$ENROLL_TOKEN" ]]; then
        log_warn "No enrollment token (--enroll-token / MESHDECK_ENROLL_TOKEN); the hub will reject the request. Issue one from the hub dashboard ('+ PC を追加')."
    fi
    if [[ -z "$PAYLOAD" ]]; then
        log_warn "jq / python3 が見つからないため JSON ペイロードを作成できませんでした。上記のサマリー情報を使って手動登録してください。"
    else
        # The token goes in a header file (mode 600), not on the command line.
        ENROLL_HDR="$(mktemp /tmp/meshdeck-enroll-hdr.XXXXXX)"
        chmod 600 "$ENROLL_HDR"
        printf 'Content-Type: application/json\n' > "$ENROLL_HDR"
        if [[ -n "$ENROLL_TOKEN" ]]; then
            printf 'X-MeshDeck-Enroll-Token: %s\n' "$ENROLL_TOKEN" >> "$ENROLL_HDR"
        fi
        ENROLL_OK=0
        if printf '%s' "$PAYLOAD" | curl -fsS -m 10 -X POST "$ENROLL_URL" -H "@$ENROLL_HDR" --data-binary @- >/dev/null; then
            ENROLL_OK=1
        fi
        rm -f "$ENROLL_HDR"
        if [[ "$ENROLL_OK" -eq 1 ]]; then
            log_ok "ハブへ自動登録リクエストを送信しました（hostId: ${HOST_ID}）。ブラウザで ${HUB_BASE}/ を開き、指紋を照合して『承認して登録』をクリックしてください。"
        else
            log_warn "ハブ (${ENROLL_URL}) への自動登録リクエスト送信に失敗しました（別LAN・ハブ未起動・トークンの期限切れや使用済みなど）。"
            log_info "ハブと通信できる状態（同一LAN または Tailscale 接続後）になったら、以下のコマンドで自動登録を再実行できます:"
            log_info "  ${SCRIPT_DIR}/install-bridge.sh --report-only --host-id ${HOST_ID} --hub-url <hub-url> --enroll-token <token>"
            log_info "  ※ <hub-url> には接続先の LAN URL または Tailscale URL を指定してください（今回指定: ${HUB_BASE}）。トークンは使用済みなら再発行してください。"
            log_info "または上記のサマリー情報を使って MeshDeck Dashboard から手動登録してください。"
        fi
    fi
else
    echo "Register this Linux node in MeshDeck Dashboard using the details above."
fi

if [[ "$REPORT_ONLY" -eq 0 && "$LOCKDOWN_SSH" -ne 1 ]]; then
    echo "After verifying SSH key auth from the hub, re-run with --lockdown-ssh."
fi
echo ""
