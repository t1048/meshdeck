#!/usr/bin/env bash
set -euo pipefail

# MeshDeck CLI for Linux nodes (mirrors pc.ps1)

SCRIPT_PATH="$(readlink -f "${BASH_SOURCE[0]}")"
BRIDGE_ROOT="$(dirname "$SCRIPT_PATH")"
HOSTS_JSON="$BRIDGE_ROOT/config/hosts.json"
STATE_DIR="$BRIDGE_ROOT/state"
RUSTDESK_PW_STORE="$STATE_DIR/rustdesk-passwords.json"
DEFAULT_DASHBOARD_PORT=8766
RUSTDESK_PW_HELPER="/usr/local/bin/meshdeck-set-rustdesk-pw"
# MIGRATION(legacy-rustdesk-helper): helper name before the MeshDeck rename; tried once when the new one fails.
LEGACY_RUSTDESK_PW_HELPER="/usr/local/bin/pc-bridge-set-rustdesk-pw"

print_help() {
    cat <<'EOF'
MeshDeck CLI (pc.sh)

Usage:
  pc status
  pc sh <host> [-- <cmd...>]
  pc push <local> <host>:<remote>
  pc pull <host>:<remote> <local>
  pc agent <host> --engine <agy|claude|cursor> --prompt <text> [--cwd <path>] [--allow-write]
  pc gui <host> [--force] [--no-auto-provision]
  pc gui-pw setup <host> [--rotate] [--password <pw>]
  pc gui-pw show <host> [--copy]
  pc gui-pw list
  pc msg send <to> <text> [--kind chat] [--meta '<json>'] [--meta-file <path>] [--text-file <path>]
  pc msg inbox [--since <n>] [--all] [--everyone] [--limit 100] [--json]
  pc msg wait [--since <n>] [--timeout 120] [--poll-sec 2] [--everyone] [--json]
  pc msg login <hubUrl> <msgToken> [--host-id <id>]
  pc msg whoami
  pc doctor [host]
  pc wake <host>
  pc help

Examples:
  pc status
  pc sh hub-pc -- hostname
  pc sh linux-peer -- uname -a
  pc push ./notes.txt win-peer:C:\Temp\notes.txt
  pc pull linux-peer:/tmp/notes.txt ./notes.txt
  pc agent linux-peer --engine claude --prompt "Summarize git status"
  pc gui win-peer
  pc gui-pw setup win-peer
  pc gui-pw list
  pc msg send hub-pc "build finished" --kind done
  pc msg wait --timeout 600 --poll-sec 5
  pc msg inbox --since 40
  pc doctor linux-peer
  pc wake win-peer
EOF
}

require_jq() {
    if ! command -v jq >/dev/null 2>&1; then
        echo "ERROR: jq is required but not installed." >&2
        exit 1
    fi
    if [[ ! -f "$HOSTS_JSON" ]]; then
        echo "ERROR: hosts.json not found at $HOSTS_JSON" >&2
        exit 1
    fi
}

to_lower() {
    printf '%s' "$1" | tr '[:upper:]' '[:lower:]'
}

trim() {
    local s="$1"
    s="${s#"${s%%[![:space:]]*}"}"
    s="${s%"${s##*[![:space:]]}"}"
    printf '%s' "$s"
}

# POSIX single-quote a value (' becomes '\''). $(...), backticks, &, |, ; and quotes stay literal.
sh_quote() {
    local s="${1//\'/\'\\\'\'}"
    printf "'%s'" "$s"
}

b64_encode() {
    printf '%s' "$1" | base64 | tr -d '\n'
}

# Builds "<interp> '<script>' <name> '<arg1>' ..." (interp is "sh -c" or "bash -lc") for the remote login shell. The script is a fixed
# string and every value travels as a single-quoted positional argument ($1, $2, ...), so remote paths,
# file names and prompts are never parsed as shell code.
build_remote_cmd() {
    local interp="$1" script="$2"
    shift 2
    local out
    out="$interp $(sh_quote "$script") meshdeck"
    local a
    for a in "$@"; do
        out+=" $(sh_quote "$a")"
    done
    printf '%s' "$out"
}

# PowerShell expression that decodes a value passed as base64 (the base64 alphabet is safe inside '...').
ps_b64_expr() {
    printf "([Text.Encoding]::UTF8.GetString([Convert]::FromBase64String('%s')))" "$(b64_encode "$1")"
}

# Builds "powershell ... -EncodedCommand <utf16le-base64>". Full-line comments and leading indentation are
# dropped to keep the command line short (cmd.exe limit 8191 chars). Scripts must not use here-strings.
build_ps_encoded_cmd() {
    local enc
    # Progress records would reach stderr as CLIXML when stderr is not a console; switch them off.
    enc="$( { printf '%s\n' "\$ProgressPreference = 'SilentlyContinue'"; { printf '%s' "$1" | grep -v '^[[:space:]]*#' | sed 's/^[[:space:]]*//' || true; }; } | iconv -f UTF-8 -t UTF-16LE | base64 | tr -d '\n')"
    printf 'powershell -NoProfile -NonInteractive -ExecutionPolicy Bypass -EncodedCommand %s' "$enc"
}

local_short_hostname() {
    local h
    h="$(hostname -s 2>/dev/null || true)"
    if [[ -z "$h" ]]; then h="$(hostname 2>/dev/null || true)"; fi
    printf '%s' "$h"
}

# ---------------------------------------------------------------------------
# Hub resolution (design 1.2 / 1.3, H1-H10). Same rules as Get-HubHost in lib/Capability.psm1.
# hub_resolve sets HUB_STATUS (ok|legacy|none|ambiguous), HUB_ID, HUB_CANDIDATES, HUB_MESSAGE and
# prints each warning once per process. Call it in the current shell (not inside $(...)) to keep the cache.
# ---------------------------------------------------------------------------
HUB_RESOLVED=0
HUB_STATUS=""
HUB_ID=""
HUB_CANDIDATES=""
HUB_MESSAGE=""

hub_resolve() {
    if [[ "$HUB_RESOLVED" -eq 1 ]]; then
        return 0
    fi
    HUB_RESOLVED=1
    HUB_STATUS="none"
    HUB_ID=""
    HUB_CANDIDATES=""
    local not_configured='hub not configured (set "role":"hub" in config/hosts.json)'
    HUB_MESSAGE="$not_configured"
    if ! command -v jq >/dev/null 2>&1; then
        HUB_MESSAGE="$not_configured; jq is required but not installed"
        return 0
    fi
    if [[ ! -f "$HOSTS_JSON" ]]; then
        # H9
        HUB_MESSAGE="$not_configured; hosts.json not found at $HOSTS_JSON"
        return 0
    fi
    local scan
    # One line per host: <id> TAB <normalized role>. Missing / null / blank role -> "".
    if ! scan="$(jq -r '
        (.hosts // {}) |
        if type == "object" then
            to_entries[] |
            [ .key,
              ( if (.value | type) != "object" then ""
                else ((.value.role // "") | tostring | gsub("^\\s+|\\s+$"; "") | ascii_downcase) end ) ] |
            @tsv
        else empty end
    ' "$HOSTS_JSON" 2>/dev/null)"; then
        # H9: invalid JSON
        HUB_MESSAGE="$not_configured; hosts.json could not be read: $HOSTS_JSON"
        return 0
    fi
    local id role legacy=0
    local -a hubs=()
    while IFS=$'\t' read -r id role; do
        if [[ -z "$id" ]]; then continue; fi
        case "$role" in
            hub) hubs+=("$id") ;;
            peer|"") ;;
            *) echo "WARNING: host '$id' has unknown role '$role'; treated as peer" >&2 ;;
        esac
        # MIGRATION(legacy-hub-id): treat role-less 'new-pc' as the hub. Remove once hosts.json has role:"hub".
        if [[ "$id" == "new-pc" && -z "$role" ]]; then legacy=1; fi
    done <<< "$scan"

    if [[ "${#hubs[@]}" -eq 1 ]]; then
        # H1 / H6 / H7
        HUB_STATUS="ok"
        HUB_ID="${hubs[0]}"
        HUB_MESSAGE="hub is '$HUB_ID'"
        return 0
    fi
    if [[ "${#hubs[@]}" -gt 1 ]]; then
        # H5
        HUB_STATUS="ambiguous"
        local joined
        joined="$(printf '%s, ' "${hubs[@]}")"
        HUB_CANDIDATES="${joined%, }"
        HUB_MESSAGE="multiple hosts have \"role\":\"hub\" in config/hosts.json: $HUB_CANDIDATES"
        return 0
    fi
    if [[ "$legacy" -eq 1 ]]; then
        # MIGRATION(legacy-hub-id): H2. The only place where the legacy hub id is accepted.
        HUB_ID="new-pc"
        HUB_STATUS="legacy"
        HUB_MESSAGE="hub resolved by legacy id '$HUB_ID'; add \"role\":\"hub\""
        echo "WARNING: $HUB_MESSAGE" >&2
        return 0
    fi
    # H3 / H4 / H10
    return 0
}

# Prints the hub host ID. Exit status: 0 = ok/legacy, 3 = none, 4 = ambiguous (design 1.2).
resolve_hub_host() {
    hub_resolve
    case "$HUB_STATUS" in
        ok|legacy) printf '%s' "$HUB_ID"; return 0 ;;
        ambiguous) return 4 ;;
        *) return 3 ;;
    esac
}

# dashboardPort of a host entry (integer 1..65535), otherwise 8766.
hub_dashboard_port() {
    local host_id="$1" p=""
    if [[ -n "$host_id" && -f "$HOSTS_JSON" ]]; then
        p="$(jq -r --arg id "$host_id" '(.hosts[$id].dashboardPort // "") | tostring' "$HOSTS_JSON" 2>/dev/null || true)"
    fi
    if valid_port "$p"; then
        printf '%s' "$((10#$p))"
    else
        printf '%s' "$DEFAULT_DASHBOARD_PORT"
    fi
}

valid_port() {
    [[ "$1" =~ ^[0-9]{1,5}$ ]] && (( 10#$1 >= 1 && 10#$1 <= 65535 ))
}

# Self host ID (design 2.2): explicit -> state/hub-link.json hostId -> state/self.json hostId ->
# hosts.json entry whose hostname equals `hostname -s` (case-insensitive) -> "".
resolve_self_host_id() {
    local explicit
    explicit="$(trim "${1:-}")"
    if [[ -n "$explicit" ]]; then
        printf '%s' "$explicit"
        return 0
    fi
    if ! command -v jq >/dev/null 2>&1; then
        return 0
    fi
    local f id
    for f in "$STATE_DIR/hub-link.json" "$STATE_DIR/self.json"; do
        if [[ ! -f "$f" ]]; then continue; fi
        id="$(jq -r 'if type == "object" then ((.hostId // "") | tostring) else "" end' "$f" 2>/dev/null || true)"
        id="$(trim "$id")"
        if [[ -n "$id" ]]; then
            printf '%s' "$id"
            return 0
        fi
    done
    local hn
    hn="$(to_lower "$(local_short_hostname)")"
    if [[ -z "$hn" || ! -f "$HOSTS_JSON" ]]; then
        return 0
    fi
    id="$(jq -r --arg h "$hn" '
        (.hosts // {}) |
        if type == "object" then
            to_entries[] |
            select((.value | type) == "object" and (((.value.hostname // "") | tostring | ascii_downcase) == $h)) |
            .key
        else empty end
    ' "$HOSTS_JSON" 2>/dev/null | head -n 1 || true)"
    printf '%s' "$id"
}

SELF_ID_RESOLVED=0
SELF_HOST_ID=""
self_id_init() {
    if [[ "$SELF_ID_RESOLVED" -eq 0 ]]; then
        SELF_HOST_ID="$(resolve_self_host_id "")"
        SELF_ID_RESOLVED=1
    fi
}

# Resolve target string to canonical host ID from hosts.json
lookup_host_id() {
    local target="$1"
    local base="${target%-ts}"
    local target_l base_l
    target_l="$(printf '%s' "$target" | tr '[:upper:]' '[:lower:]')"
    base_l="$(printf '%s' "$base" | tr '[:upper:]' '[:lower:]')"

    local found
    found="$(jq -r --arg t "$target_l" --arg b "$base_l" '
        .hosts | to_entries[] |
        select((.key | ascii_downcase) == $t or (.key | ascii_downcase) == $b or ((.value.hostname // "") | ascii_downcase) == $t) |
        .key
    ' "$HOSTS_JSON" | head -n 1 || true)"
    if [[ -n "$found" ]]; then
        printf '%s' "$found"
    else
        printf '%s' "$base"
    fi
}

get_host_field() {
    local host_id="$1"
    local field="$2"
    jq -r --arg id "$host_id" --arg f "$field" '.hosts[$id][$f] // ""' "$HOSTS_JSON" 2>/dev/null || true
}

# TCP connect check. The address and port are passed as arguments (never spliced into code).
tcp_probe() {
    local addr="$1" port="$2" tmo="${3:-2}"
    if [[ -z "$addr" ]] || ! valid_port "$port"; then
        return 1
    fi
    timeout "$tmo" bash -c 'exec 3<>"/dev/tcp/$1/$2"' meshdeck "$addr" "$port" 2>/dev/null
}

tcp_reachable() {
    tcp_probe "$1" "${2:-22}" 2
}

# Host IDs are used as ssh aliases; reject anything that ssh could parse as an option.
validate_host_alias() {
    if [[ ! "$1" =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ ]]; then
        echo "ERROR: Invalid host name: '$1'" >&2
        return 1
    fi
}

# Prints "<alias>|<address>|<transport>|<reachable>"
resolve_host() {
    local target="$1"
    local host_id
    host_id="$(lookup_host_id "$target")"
    validate_host_alias "$host_id" || return 1
    local lan ts
    lan="$(get_host_field "$host_id" "lan")"
    ts="$(get_host_field "$host_id" "tailscale")"

    if [[ -n "$lan" ]] && tcp_reachable "$lan" 22; then
        printf '%s|%s|lan|true' "$host_id" "$lan"
        return 0
    fi
    if [[ -n "$ts" ]] && tcp_reachable "$ts" 22; then
        printf '%s-ts|%s|tailscale|true' "$host_id" "$ts"
        return 0
    fi
    if [[ -n "$lan" ]]; then
        printf '%s|%s|lan|false' "$host_id" "$lan"
    elif [[ -n "$ts" ]]; then
        printf '%s-ts|%s|tailscale|false' "$host_id" "$ts"
    else
        printf '%s||unknown|false' "$host_id"
    fi
}

# Test-IsSelfHost (design 2.2): the ID equals the self host ID, or the hostname matches this machine.
is_self_host() {
    local host_id="$1"
    self_id_init
    if [[ -n "$SELF_HOST_ID" && -n "$host_id" && "$(to_lower "$host_id")" == "$(to_lower "$SELF_HOST_ID")" ]]; then
        return 0
    fi
    local hname short_h full_h
    hname="$(to_lower "$(get_host_field "$host_id" "hostname")")"
    if [[ -z "$hname" ]]; then
        return 1
    fi
    short_h="$(to_lower "$(local_short_hostname)")"
    full_h="$(to_lower "$(hostname 2>/dev/null || true)")"
    [[ "$hname" == "$short_h" || "$hname" == "$full_h" ]]
}

split_remote_spec() {
    local spec="$1"
    if [[ "$spec" =~ ^([A-Za-z0-9._-]+):(.+)$ ]]; then
        printf '%s\n%s\n' "${BASH_REMATCH[1]}" "${BASH_REMATCH[2]}"
        return 0
    fi
    return 1
}

cmd_status() {
    if [[ $# -gt 0 ]]; then
        echo "ERROR: Unknown argument for status: $1" >&2
        exit 1
    fi
    require_jq
    local local_hname
    local_hname="$(hostname)"
    hub_resolve
    self_id_init
    echo "=== MeshDeck Hosts (local: $local_hname, self: ${SELF_HOST_ID:-unknown}, hub: ${HUB_ID:-none} [$HUB_STATUS]) ==="
    while IFS= read -r host_id; do
        # m-7: one invalid ID in hosts.json skips only that row instead of ending `pc status` (set -e).
        if ! validate_host_alias "$host_id" 2>/dev/null; then
            printf '%-12s SKIPPED    invalid host ID in hosts.json (not usable as an ssh alias)\n' "$(printf '%s' "$host_id" | LC_ALL=C tr -cd 'A-Za-z0-9._-' | cut -c1-32)"
            continue
        fi
        local hname huser hlan hplat
        hname="$(get_host_field "$host_id" "hostname")"
        huser="$(get_host_field "$host_id" "user")"
        hlan="$(get_host_field "$host_id" "lan")"
        hplat="$(get_host_field "$host_id" "platform")"
        if [[ -z "$hplat" ]]; then hplat="windows"; fi

        if is_self_host "$host_id"; then
            printf '%-12s LOCAL      addr=%-16s user=%-10s platform=%s hostname=%s\n' "$host_id" "$hlan" "$huser" "$hplat" "$hname"
            continue
        fi

        local info alias addr transport reachable state
        info="$(resolve_host "$host_id")"
        IFS='|' read -r alias addr transport reachable <<< "$info"
        if [[ "$reachable" == "true" ]]; then
            if ssh -o BatchMode=yes -o ConnectTimeout=4 "$alias" "echo OK" 2>/dev/null | grep -q "OK"; then
                state="SSH_OK"
            else
                state="SSH_FAIL"
            fi
        else
            state="OFFLINE"
        fi
        printf '%-12s %-10s alias=%-14s addr=%-16s transport=%-9s platform=%s\n' "$host_id" "$state" "$alias" "$addr" "$transport" "$hplat"
    done < <(jq -r '.hosts | keys[]' "$HOSTS_JSON")
}

cmd_sh() {
    require_jq
    if [[ $# -lt 1 ]]; then
        echo "Usage: pc sh <host> [-- <cmd...>]" >&2
        exit 1
    fi
    local target="$1"
    shift
    if [[ $# -gt 0 && "$1" == "--" ]]; then
        shift
    fi
    local info alias addr transport reachable
    info="$(resolve_host "$target")"
    IFS='|' read -r alias addr transport reachable <<< "$info"
    if [[ "$reachable" != "true" ]]; then
        echo "ERROR: Host unreachable: $target (last tried: $alias / $addr)" >&2
        exit 1
    fi
    if [[ $# -eq 0 ]]; then
        exec ssh "$alias"
    else
        exec ssh -o BatchMode=yes "$alias" "$*"
    fi
}

# ---------------------------------------------------------------------------
# Remote command builders for push / pull. Remote paths and file names are never spliced into shell or
# PowerShell code: Linux gets them as single-quoted positional arguments of a fixed `sh -c` script,
# Windows gets them base64-encoded inside a -EncodedCommand script.
# ---------------------------------------------------------------------------

# Linux: print JSON stats of "$1" (or MISSING with exit 2).
LINUX_STATS_SCRIPT='p=$1
if [ ! -e "$p" ]; then echo MISSING; exit 2; fi
if [ -d "$p" ]; then
  c=$(find "$p" -type f | wc -l | tr -d " ")
  b=$(find "$p" -type f -exec stat -c %s {} + 2>/dev/null | awk "{s+=\$1} END {print s+0}")
  printf "{\"kind\":\"dir\",\"count\":%s,\"bytes\":%s,\"sha256\":\"\"}\n" "$c" "$b"
else
  b=$(stat -c %s "$p")
  h=$(sha256sum "$p" | awk "{print \$1}")
  printf "{\"kind\":\"file\",\"count\":1,\"bytes\":%s,\"sha256\":\"%s\"}\n" "$b" "$h"
fi'

# Linux: create directory "$1" and extract a tar stream from stdin into it.
LINUX_PUSH_DIR_SCRIPT='mkdir -p -- "$1" && tar -xf - -C "$1"'

# Linux: extract a single-file tar stream (entry "$2") into a private temporary folder inside the parent "$1",
# move it onto "$3" (replacing an existing file of that name only) and remove the temporary folder. A file in
# "$1" that has the sent file's own name is never touched (M-1).
LINUX_PUSH_FILE_SCRIPT='mkdir -p -- "$1" || exit $?
t=$(mktemp -d "$1/.meshdeck-push.XXXXXX") || exit $?
rc=0
if tar -xf - -C "$t"; then
  if [ -d "$3" ]; then echo "ERROR: destination is a directory: $3" >&2; rc=1
  elif [ ! -f "$t/$2" ]; then echo "ERROR: pushed entry missing: $2" >&2; rc=1
  else mv -f -- "$t/$2" "$3" || rc=$?
  fi
else rc=$?
fi
rm -rf -- "$t"
exit $rc'

# Linux: write a tar stream of the contents of directory "$1" to stdout.
LINUX_PULL_DIR_SCRIPT='tar -cf - -C "$1" .'

# Linux: write a tar stream of the single entry "$2" in directory "$1" to stdout.
LINUX_PULL_FILE_SCRIPT='tar -cf - -C "$1" "./$2"'

build_linux_stats_cmd() { build_remote_cmd "sh -c" "$LINUX_STATS_SCRIPT" "$1"; }
build_linux_push_dir_cmd() { build_remote_cmd "sh -c" "$LINUX_PUSH_DIR_SCRIPT" "$1"; }
build_linux_push_file_cmd() { build_remote_cmd "sh -c" "$LINUX_PUSH_FILE_SCRIPT" "$1" "$2" "$3"; }
build_linux_pull_dir_cmd() { build_remote_cmd "sh -c" "$LINUX_PULL_DIR_SCRIPT" "$1"; }
build_linux_pull_file_cmd() { build_remote_cmd "sh -c" "$LINUX_PULL_FILE_SCRIPT" "$1" "$2"; }

build_windows_stats_cmd() {
    local ps
    ps="\$p = $(ps_b64_expr "$1"); if (-not (Test-Path -LiteralPath \$p)) { Write-Output 'MISSING'; exit 2 }; \$it = Get-Item -LiteralPath \$p -Force; if (\$it.PSIsContainer) { \$files = @(Get-ChildItem -LiteralPath \$p -Recurse -File -Force -ErrorAction SilentlyContinue); \$sum = 0L; foreach (\$f in \$files) { \$sum += [int64]\$f.Length }; [PSCustomObject]@{ kind='dir'; count=\$files.Count; bytes=\$sum; sha256='' } | ConvertTo-Json -Compress } else { \$h = (Get-FileHash -LiteralPath \$p -Algorithm SHA256).Hash.ToLowerInvariant(); [PSCustomObject]@{ kind='file'; count=1; bytes=[int64]\$it.Length; sha256=\$h } | ConvertTo-Json -Compress }"
    build_ps_encoded_cmd "$ps"
}

# Windows: create directory $1 and extract the tar stream from stdin into it (tar.exe inherits stdin).
build_windows_push_dir_cmd() {
    local ps
    ps="\$p = $(ps_b64_expr "$1"); [void][IO.Directory]::CreateDirectory(\$p); & tar.exe -xf - -C \$p; exit \$LASTEXITCODE"
    build_ps_encoded_cmd "$ps"
}

# Windows: resolve $1 to a full path (relative paths against the session's current folder, '/' accepted),
# extract the single-file tar stream (entry $2) into a private temporary folder inside its parent, copy it
# onto $1 (replacing only that file; a differently cased name is the same file) and remove the temporary
# folder. A file in the parent that has the sent file's own name is never touched (B-1 / M-1).
WINDOWS_PUSH_FILE_PS=$(cat <<'PSEOF'
$d = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($d)
$p = [IO.Path]::GetDirectoryName($d)
if (-not $p) { [Console]::Error.WriteLine("ERROR: destination has no parent folder: $d"); exit 1 }
if ([IO.Directory]::Exists($d)) { [Console]::Error.WriteLine("ERROR: destination is a directory: $d"); exit 1 }
[void][IO.Directory]::CreateDirectory($p)
$t = Join-Path $p ('.meshdeck-push.' + [guid]::NewGuid().ToString('N'))
[void][IO.Directory]::CreateDirectory($t)
$rc = 0
try {
    & tar.exe -xf - -C $t
    $rc = $LASTEXITCODE
    if ($rc -eq 0) {
        $src = Join-Path $t $leaf
        if (-not [IO.File]::Exists($src)) { [Console]::Error.WriteLine("ERROR: pushed entry missing: $leaf"); $rc = 1 }
        elseif ([IO.File]::Exists($d)) { [IO.File]::Copy($src, $d, $true) }
        else { [IO.File]::Move($src, $d) }
    }
} catch {
    [Console]::Error.WriteLine("ERROR: $($_.Exception.Message)")
    $rc = 1
} finally {
    Remove-Item -LiteralPath $t -Recurse -Force -ErrorAction SilentlyContinue
}
exit $rc
PSEOF
)

build_windows_push_file_cmd() {
    local ps
    ps="\$d = $(ps_b64_expr "$1"); \$leaf = $(ps_b64_expr "$2")
$WINDOWS_PUSH_FILE_PS"
    build_ps_encoded_cmd "$ps"
}

# Windows: tar stream of the contents of directory $1 to stdout.
build_windows_pull_dir_cmd() {
    local ps
    ps="\$p = $(ps_b64_expr "$1"); & tar.exe -cf - -C \$p .; exit \$LASTEXITCODE"
    build_ps_encoded_cmd "$ps"
}

# Windows: tar stream of the single file $1 to stdout.
build_windows_pull_file_cmd() {
    local ps
    ps="\$d = $(ps_b64_expr "$1"); \$p = Split-Path -Parent \$d; if (-not \$p) { \$p = '.' }; \$l = Split-Path -Leaf \$d; & tar.exe -cf - -C \$p ('./' + \$l); exit \$LASTEXITCODE"
    build_ps_encoded_cmd "$ps"
}

get_remote_stats_linux() {
    local alias="$1"
    local rpath="$2"
    ssh -o BatchMode=yes "$alias" "$(build_linux_stats_cmd "$rpath")"
}

get_remote_stats_windows() {
    local alias="$1"
    local rpath="$2"
    ssh -o BatchMode=yes "$alias" "$(build_windows_stats_cmd "$rpath")" | grep -E '^\s*\{' | tail -n 1
}

get_local_stats() {
    local lpath="$1"
    if [[ -d "$lpath" ]]; then
        local c b
        c="$(find "$lpath" -type f | wc -l | tr -d ' ')"
        b="$(find "$lpath" -type f -exec stat -c %s {} + 2>/dev/null | awk '{s+=$1} END {print s+0}')"
        printf '{"kind":"dir","count":%s,"bytes":%s,"sha256":""}\n' "$c" "$b"
    else
        local b h
        b="$(stat -c %s "$lpath")"
        h="$(sha256sum "$lpath" | awk '{print $1}')"
        printf '{"kind":"file","count":1,"bytes":%s,"sha256":"%s"}\n' "$b" "$h"
    fi
}

cmd_push() {
    require_jq
    if [[ $# -ne 2 ]]; then
        echo "Usage: pc push <local> <host>:<remote>" >&2
        exit 1
    fi
    local local_path="$1"
    local remote_spec="$2"
    if [[ ! -e "$local_path" ]]; then
        echo "ERROR: Local path not found: $local_path" >&2
        exit 1
    fi
    local rhost rpath
    if ! mapfile -t _parts < <(split_remote_spec "$remote_spec") || [[ "${#_parts[@]}" -lt 2 ]]; then
        echo "ERROR: Destination must be <host>:<remote>" >&2
        exit 1
    fi
    rhost="${_parts[0]}"
    rpath="${_parts[1]}"

    local host_id info alias addr transport reachable rplat
    host_id="$(lookup_host_id "$rhost")"
    rplat="$(get_host_field "$host_id" "platform")"
    if [[ -z "$rplat" ]]; then rplat="windows"; fi
    info="$(resolve_host "$rhost")"
    IFS='|' read -r alias addr transport reachable <<< "$info"
    if [[ "$reachable" != "true" ]]; then
        echo "ERROR: Host unreachable: $rhost" >&2
        exit 1
    fi

    local local_stats rstats
    local_stats="$(get_local_stats "$local_path")"

    if [[ -d "$local_path" ]]; then
        if [[ "$rplat" == "linux" ]]; then
            tar -cf - -C "$local_path" . | ssh -o BatchMode=yes "$alias" "$(build_linux_push_dir_cmd "$rpath")"
            rstats="$(get_remote_stats_linux "$alias" "$rpath")"
        else
            tar -cf - -C "$local_path" . | ssh -o BatchMode=yes "$alias" "$(build_windows_push_dir_cmd "$rpath")"
            rstats="$(get_remote_stats_windows "$alias" "$rpath")"
        fi

        local lc lb rc rb
        lc="$(printf '%s' "$local_stats" | jq -r '.count')"
        lb="$(printf '%s' "$local_stats" | jq -r '.bytes')"
        rc="$(printf '%s' "$rstats" | jq -r '.count')"
        rb="$(printf '%s' "$rstats" | jq -r '.bytes')"
        if [[ "$lc" == "$rc" && "$lb" == "$rb" ]]; then
            echo "PUSH OK (dir verified): files=$rc bytes=$rb"
        else
            echo "ERROR: PUSH VERIFY MISMATCH: local(files=$lc, bytes=$lb) vs remote(files=$rc, bytes=$rb)" >&2
            exit 1
        fi
    else
        local local_dir local_leaf remote_parent remote_leaf
        local_dir="$(dirname "$local_path")"
        local_leaf="$(basename "$local_path")"
        if [[ "$rplat" == "linux" ]]; then
            remote_parent="$(dirname "$rpath")"
            remote_leaf="$(basename "$rpath")"
            tar -cf - -C "$local_dir" "./$local_leaf" | ssh -o BatchMode=yes "$alias" "$(build_linux_push_file_cmd "$remote_parent" "$local_leaf" "$remote_parent/$remote_leaf")"
            rstats="$(get_remote_stats_linux "$alias" "$rpath")"
        else
            tar -cf - -C "$local_dir" "./$local_leaf" | ssh -o BatchMode=yes "$alias" "$(build_windows_push_file_cmd "$rpath" "$local_leaf")"
            rstats="$(get_remote_stats_windows "$alias" "$rpath")"
        fi

        local lh rh rb
        lh="$(printf '%s' "$local_stats" | jq -r '.sha256')"
        rh="$(printf '%s' "$rstats" | jq -r '.sha256')"
        rb="$(printf '%s' "$rstats" | jq -r '.bytes')"
        if [[ "$lh" == "$rh" && -n "$rh" ]]; then
            echo "PUSH OK (SHA-256 verified): $rh bytes=$rb"
        else
            echo "ERROR: PUSH SHA-256 MISMATCH: local=$lh remote=$rh" >&2
            exit 1
        fi
    fi
}

cmd_pull() {
    require_jq
    if [[ $# -ne 2 ]]; then
        echo "Usage: pc pull <host>:<remote> <local>" >&2
        exit 1
    fi
    local remote_spec="$1"
    local local_path="$2"
    local rhost rpath
    if ! mapfile -t _parts < <(split_remote_spec "$remote_spec") || [[ "${#_parts[@]}" -lt 2 ]]; then
        echo "ERROR: Source must be <host>:<remote>" >&2
        exit 1
    fi
    rhost="${_parts[0]}"
    rpath="${_parts[1]}"

    local host_id info alias addr transport reachable rplat
    host_id="$(lookup_host_id "$rhost")"
    rplat="$(get_host_field "$host_id" "platform")"
    if [[ -z "$rplat" ]]; then rplat="windows"; fi
    info="$(resolve_host "$rhost")"
    IFS='|' read -r alias addr transport reachable <<< "$info"
    if [[ "$reachable" != "true" ]]; then
        echo "ERROR: Host unreachable: $rhost" >&2
        exit 1
    fi

    local rstats
    if [[ "$rplat" == "linux" ]]; then
        rstats="$(get_remote_stats_linux "$alias" "$rpath" || true)"
    else
        rstats="$(get_remote_stats_windows "$alias" "$rpath" || true)"
    fi
    if [[ -z "$rstats" || "$rstats" == "MISSING" ]]; then
        echo "ERROR: Remote path not found: $rpath" >&2
        exit 1
    fi

    local rkind
    rkind="$(printf '%s' "$rstats" | jq -r '.kind')"
    if [[ "$rkind" == "dir" ]]; then
        mkdir -p "$local_path"
        if [[ "$rplat" == "linux" ]]; then
            ssh -o BatchMode=yes "$alias" "$(build_linux_pull_dir_cmd "$rpath")" | tar -xf - -C "$local_path"
        else
            ssh -o BatchMode=yes "$alias" "$(build_windows_pull_dir_cmd "$rpath")" | tar -xf - -C "$local_path"
        fi
        local lstats rc rb lc lb
        lstats="$(get_local_stats "$local_path")"
        rc="$(printf '%s' "$rstats" | jq -r '.count')"
        rb="$(printf '%s' "$rstats" | jq -r '.bytes')"
        lc="$(printf '%s' "$lstats" | jq -r '.count')"
        lb="$(printf '%s' "$lstats" | jq -r '.bytes')"
        if [[ "$lc" == "$rc" && "$lb" == "$rb" ]]; then
            echo "PULL OK (dir verified): files=$lc bytes=$lb"
        else
            echo "ERROR: PULL VERIFY MISMATCH: remote(files=$rc, bytes=$rb) vs local(files=$lc, bytes=$lb)" >&2
            exit 1
        fi
    else
        local extract_dir final_file stage
        if [[ -d "$local_path" ]]; then
            extract_dir="$local_path"
        else
            extract_dir="$(dirname "$local_path")"
            mkdir -p "$extract_dir"
        fi
        # Extract into a private staging folder first: the single entry found there is the pulled file,
        # whatever name the remote side gave it.
        stage="$(mktemp -d "$extract_dir/.pc-pull.XXXXXX")"
        if [[ "$rplat" == "linux" ]]; then
            ssh -o BatchMode=yes "$alias" "$(build_linux_pull_file_cmd "$(dirname "$rpath")" "$(basename "$rpath")")" | tar -xf - -C "$stage"
        else
            ssh -o BatchMode=yes "$alias" "$(build_windows_pull_file_cmd "$rpath")" | tar -xf - -C "$stage"
        fi
        local -a got=()
        mapfile -t got < <(find "$stage" -mindepth 1 -maxdepth 1 -type f)
        if [[ "${#got[@]}" -ne 1 ]]; then
            rm -rf "$stage"
            echo "ERROR: PULL failed: expected 1 file from $rhost:$rpath, got ${#got[@]}" >&2
            exit 1
        fi
        if [[ -d "$local_path" ]]; then
            final_file="$local_path/$(basename "${got[0]}")"
        else
            final_file="$local_path"
        fi
        mv -f "${got[0]}" "$final_file"
        rm -rf "$stage"

        local lstats rh lh lb
        lstats="$(get_local_stats "$final_file")"
        rh="$(printf '%s' "$rstats" | jq -r '.sha256')"
        lh="$(printf '%s' "$lstats" | jq -r '.sha256')"
        lb="$(printf '%s' "$lstats" | jq -r '.bytes')"
        if [[ "$lh" == "$rh" && -n "$lh" ]]; then
            echo "PULL OK (SHA-256 verified): $lh bytes=$lb"
        else
            echo "ERROR: PULL SHA-256 MISMATCH: remote=$rh local=$lh" >&2
            exit 1
        fi
    fi
}

# Linux agent: login bash (`bash -lc`) so ~/.profile PATH additions apply, plus an explicit PATH export for
# user-local installs (~/.local/bin, npm global). Prompt, cwd, binary and flags are positional arguments.
LINUX_AGENT_SCRIPT='export PATH="$HOME/.local/bin:$HOME/.npm-global/bin:/usr/local/bin:$PATH"
p=$1; d=$2; b=$3; shift 3
if [ -n "$d" ]; then cd -- "$d" || exit 1; fi
exec "$b" -p "$p" "$@"'

build_linux_agent_cmd() {
    local prompt="$1" cwd="$2" bin="$3"
    shift 3
    build_remote_cmd "bash -lc" "$LINUX_AGENT_SCRIPT" "$prompt" "$cwd" "$bin" "$@"
}

# Windows agent (B-2 / M-3): the prompt is NOT on the command line. pc.sh writes it to the ssh stdin (UTF-8,
# no BOM) and the script reads it from its standard input, as pc.ps1 does (Build-AgentCommand -PromptFromStdin).
# - claude: the prompt is piped to `claude -p` (claude reads the prompt from stdin), so no argument quoting at all.
# - agy / cursor-agent take the prompt only as an argument. Windows PowerShell 5.1 does not escape '"' in native
#   arguments, so the script builds the command line itself with the CommandLineToArgvW rules and starts the
#   program through System.Diagnostics.Process. A .cmd/.bat shim is run through cmd.exe with every argument
#   quoted; a prompt containing '"', '%', '!', CR or LF is refused there because cmd.exe cannot carry it safely.
# Values set before this script: $bin, $d (cwd), $flags (array), $mode ('stdin' or 'argv').
WINDOWS_AGENT_PS=$(cat <<'PSEOF'
$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = New-Object System.Text.UTF8Encoding($false)
$ms = New-Object System.IO.MemoryStream
[Console]::OpenStandardInput().CopyTo($ms)
$raw = $ms.ToArray()
$off = 0
if ($raw.Length -ge 3 -and $raw[0] -eq 0xEF -and $raw[1] -eq 0xBB -and $raw[2] -eq 0xBF) { $off = 3 }
$prompt = [System.Text.Encoding]::UTF8.GetString($raw, $off, $raw.Length - $off)
if ($d) { Set-Location -LiteralPath $d }
if ($mode -eq 'stdin') {
    $OutputEncoding = New-Object System.Text.UTF8Encoding($false)
    $prompt | & $bin -p @flags
    exit $LASTEXITCODE
}
function ConvertTo-WinArg([string]$a, [bool]$force) {
    if (-not $force -and $a -ne '' -and $a -notmatch '[\s"]') { return $a }
    $sb = New-Object System.Text.StringBuilder
    [void]$sb.Append('"')
    $n = 0
    foreach ($c in $a.ToCharArray()) {
        if ($c -eq [char]92) { $n++; continue }
        if ($c -eq [char]34) { [void]$sb.Append([string][char]92 * (2 * $n + 1)) }
        elseif ($n -gt 0) { [void]$sb.Append([string][char]92 * $n) }
        [void]$sb.Append($c)
        $n = 0
    }
    [void]$sb.Append([string][char]92 * (2 * $n))
    [void]$sb.Append('"')
    return $sb.ToString()
}
$app = @(Get-Command -Name $bin -CommandType Application -ErrorAction Stop)[0]
$exe = $app.Source
$isBatch = ($exe -match '\.(cmd|bat)$')
if ($isBatch -and $prompt -match '["%!\r\n]') {
    [Console]::Error.WriteLine("ERROR: $bin is a .cmd/.bat shim; a prompt containing a double quote, %, !, or a line break cannot be passed to it safely. Rephrase the prompt or use --engine claude.")
    exit 2
}
$argv = @('-p', $prompt) + @($flags)
$psi = New-Object System.Diagnostics.ProcessStartInfo
$psi.UseShellExecute = $false
if ($isBatch) {
    $psi.FileName = $env:ComSpec
    $psi.Arguments = '/d /s /c "' + ((@($exe) + $argv | ForEach-Object { ConvertTo-WinArg $_ $true }) -join ' ') + '"'
} else {
    $psi.FileName = $exe
    $psi.Arguments = (($argv | ForEach-Object { ConvertTo-WinArg $_ $false }) -join ' ')
}
$proc = [System.Diagnostics.Process]::Start($psi)
$proc.WaitForExit()
exit $proc.ExitCode
PSEOF
)

build_windows_agent_cmd() {
    local cwd="$1" bin="$2" mode="$3"
    shift 3
    local flag flags=""
    for flag in "$@"; do
        flags+="${flags:+, }$(ps_b64_expr "$flag")"
    done
    local ps
    ps="\$bin = $(ps_b64_expr "$bin"); \$d = $(ps_b64_expr "$cwd"); \$flags = @($flags); \$mode = '$mode'
$WINDOWS_AGENT_PS"
    build_ps_encoded_cmd "$ps"
}

cmd_agent() {
    require_jq
    if [[ $# -lt 1 ]]; then
        echo "Usage: pc agent <host> --engine <agy|claude|cursor> --prompt <text> [--cwd <path>] [--allow-write]" >&2
        exit 1
    fi
    local target="$1"
    shift
    local engine="" prompt="" cwd="" allow_write=0
    while [[ $# -gt 0 ]]; do
        local opt_l
        opt_l="$(printf '%s' "$1" | tr '[:upper:]' '[:lower:]')"
        case "$opt_l" in
            --engine|-engine)
                engine="$2"; shift 2 ;;
            --prompt|-prompt)
                prompt="$2"; shift 2 ;;
            --cwd|-cwd)
                cwd="$2"; shift 2 ;;
            --allow-write|-allowwrite)
                allow_write=1; shift ;;
            *)
                echo "ERROR: Unknown option for agent: $1" >&2
                exit 1 ;;
        esac
    done

    if [[ -z "$engine" || -z "$prompt" ]]; then
        echo "ERROR: --engine and --prompt are required." >&2
        exit 1
    fi

    local host_id info alias addr transport reachable rplat
    host_id="$(lookup_host_id "$target")"
    rplat="$(get_host_field "$host_id" "platform")"
    if [[ -z "$rplat" ]]; then rplat="windows"; fi

    local run_id run_dir
    run_id="$(date +%Y%m%d-%H%M%S)-$(od -An -N2 -tx1 /dev/urandom | tr -d ' \n')"
    run_dir="$BRIDGE_ROOT/state/runs/$run_id"
    mkdir -p "$run_dir"

    jq -n \
        --arg runId "$run_id" \
        --arg host "$host_id" \
        --arg engine "$engine" \
        --arg cwd "$cwd" \
        --argjson allowWrite "$([[ "$allow_write" -eq 1 ]] && echo true || echo false)" \
        --arg prompt "$prompt" \
        '{runId:$runId, host:$host, engine:$engine, cwd:$cwd, allowWrite:$allowWrite, prompt:$prompt}' \
        > "$run_dir/request.json"

    local bin_cmd exit_code=0 win_mode="argv"
    # Same flags as Build-AgentCommand (lib/Capability.psm1): --output-format json for every engine (the result
    # is saved as stdout.json); claude: acceptEdits with --allow-write, plan otherwise; cursor: --force with --allow-write.
    local -a engine_flags=(--output-format json)
    case "$engine" in
        agy)    bin_cmd="agy" ;;
        claude) bin_cmd="claude"
                win_mode="stdin"
                if [[ "$allow_write" -eq 1 ]]; then
                    engine_flags+=(--permission-mode acceptEdits)
                else
                    engine_flags+=(--permission-mode plan)
                fi ;;
        cursor) bin_cmd="cursor-agent"
                if [[ "$allow_write" -eq 1 ]]; then
                    engine_flags+=(--force)
                fi ;;
        *)
            echo "ERROR: Unsupported engine: $engine (use agy|claude|cursor)" >&2
            exit 1 ;;
    esac

    if is_self_host "$host_id"; then
        if [[ -n "$cwd" ]]; then cd "$cwd"; fi
        set +e
        "$bin_cmd" -p "$prompt" "${engine_flags[@]}" > "$run_dir/stdout.json" 2> "$run_dir/stderr.log"
        exit_code=$?
        set -e
    else
        info="$(resolve_host "$target")"
        IFS='|' read -r alias addr transport reachable <<< "$info"
        if [[ "$reachable" != "true" ]]; then
            echo "ERROR: Host unreachable: $target" >&2
            exit 1
        fi
        set +e
        if [[ "$rplat" == "linux" ]]; then
            ssh -o BatchMode=yes "$alias" "$(build_linux_agent_cmd "$prompt" "$cwd" "$bin_cmd" "${engine_flags[@]}")" \
                > "$run_dir/stdout.json" 2> "$run_dir/stderr.log"
            exit_code=$?
        else
            # The prompt travels on stdin (UTF-8, no BOM), never on the command line (B-2 / M-3).
            printf '%s' "$prompt" | ssh -o BatchMode=yes "$alias" "$(build_windows_agent_cmd "$cwd" "$bin_cmd" "$win_mode" "${engine_flags[@]}")" \
                > "$run_dir/stdout.json" 2> "$run_dir/stderr.log"
            exit_code=$?
        fi
        set -e
    fi

    printf '%s' "$exit_code" > "$run_dir/exit.txt"
    echo "runId=$run_id exit=$exit_code"
    if [[ -s "$run_dir/stdout.json" ]]; then cat "$run_dir/stdout.json"; fi
    if [[ -s "$run_dir/stderr.log" ]]; then cat "$run_dir/stderr.log" >&2; fi
    exit "$exit_code"
}

check_tcp_21118() {
    local addr="$1"
    if command -v python3 >/dev/null 2>&1; then
        python3 - "$addr" <<'PYEOF'
import socket, sys
s = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
s.settimeout(2.0)
try:
    s.connect((sys.argv[1], 21118))
    sys.exit(0)
except Exception:
    sys.exit(1)
finally:
    s.close()
PYEOF
    elif command -v nc >/dev/null 2>&1; then
        nc -z -w 2 "$addr" 21118 >/dev/null 2>&1
    else
        return 0
    fi
}

require_python3() {
    if ! command -v python3 >/dev/null 2>&1; then
        echo "ERROR: python3 is required for gui-pw operations." >&2
        return 1
    fi
}

normalize_rustdesk_host_id() {
    local raw="$1"
    local norm
    norm="$(printf '%s' "$raw" | tr '[:upper:]' '[:lower:]')"
    if [[ ${#norm} -gt 3 && "$norm" == *-ts ]]; then
        norm="${norm%-ts}"
    fi
    printf '%s' "$norm"
}

# Design 2.2 (m-7): resolve_self_host_id; when empty, the lower-case hostname as before.
get_local_host_id() {
    local found
    found="$(resolve_self_host_id "")"
    if [[ -n "$found" ]]; then
        normalize_rustdesk_host_id "$found"
    else
        normalize_rustdesk_host_id "$(hostname | tr '[:upper:]' '[:lower:]')"
    fi
}

resolve_pw_host_id() {
    local target="$1"
    local target_l
    target_l="$(printf '%s' "$target" | tr '[:upper:]' '[:lower:]')"
    if [[ "$target_l" == "local" ]]; then
        get_local_host_id
        return 0
    fi
    normalize_rustdesk_host_id "$(lookup_host_id "$target")"
}

validate_rustdesk_password() {
    local pw="$1"
    [[ "$pw" =~ ^[A-Za-z0-9]{12,64}$ ]]
}

# Linux peer: read the password from stdin and pass it to the helper ($2); when that fails, try the
# legacy helper ($3) exactly once. $1 is the user (empty -> id -un).
LINUX_RUSTDESK_PW_SCRIPT='u=$1; if [ -z "$u" ]; then u=$(id -un); fi
IFS= read -r pw || [ -n "$pw" ] || exit 1
if printf "%s\n" "$pw" | sudo -n "$2" "$u"; then exit 0; fi
[ -x "$3" ] || exit 1
printf "%s\n" "$pw" | sudo -n "$3" "$u" || exit 1
echo "WARNING: used the legacy RustDesk helper; re-run setup/install-bridge.sh on this peer" >&2'

build_linux_rustdesk_pw_cmd() {
    build_remote_cmd "sh -c" "$LINUX_RUSTDESK_PW_SCRIPT" "$1" "$RUSTDESK_PW_HELPER" "$LEGACY_RUSTDESK_PW_HELPER"
}

# Root candidates of a Linux peer (design 6.1 M-5): (1) hosts.json bridgePath (2) ~/meshdeck
# (3) legacy layouts. "~/" is expanded on the remote side.
linux_peer_root_candidates() {
    local host_id="$1" bp
    bp="$(trim "$(get_host_field "$host_id" "bridgePath")")"
    if [[ -n "$bp" ]]; then printf '%s\n' "$bp"; fi
    printf '%s\n' '~/meshdeck'
    # MIGRATION(legacy-root): un-migrated Linux peers (bridge/ layout, then the flattened repo).
    printf '%s\n' '~/PCsetup/bridge'
    # MIGRATION(legacy-root): flattened layout before the rename.
    printf '%s\n' '~/PCsetup'
}

LINUX_ROOT_PROBE_SCRIPT='for c in "$@"; do
  case "$c" in "~/"*) c="$HOME/${c#"~/"}" ;; esac
  if [ -f "$c/setup/install-bridge.sh" ] || [ -f "$c/pc.sh" ]; then printf "%s\n" "$c"; exit 0; fi
done
exit 1'

# Prints the first root candidate that exists on the peer; the first candidate when none is found.
resolve_linux_peer_root() {
    local alias="$1" host_id="$2" found=""
    local -a cands=()
    mapfile -t cands < <(linux_peer_root_candidates "$host_id")
    found="$(ssh -o BatchMode=yes -o ConnectTimeout=5 "$alias" "$(build_remote_cmd "sh -c" "$LINUX_ROOT_PROBE_SCRIPT" "${cands[@]}")" 2>/dev/null | head -n 1 || true)"
    if [[ -n "$found" ]]; then
        printf '%s' "$found"
    else
        printf '%s' "${cands[0]}"
    fi
}

generate_rustdesk_password() {
    require_python3 || return 1
    python3 - <<'PYEOF'
import secrets, string
alphabet = string.ascii_letters + string.digits
print(''.join(secrets.choice(alphabet) for _ in range(24)))
PYEOF
}

read_stored_rustdesk_password() {
    local host_id
    host_id="$(normalize_rustdesk_host_id "$1")"
    if [[ ! -f "$RUSTDESK_PW_STORE" ]]; then
        return 0
    fi
    if ! command -v python3 >/dev/null 2>&1; then
        return 0
    fi
    python3 - "$RUSTDESK_PW_STORE" "$host_id" <<'PYEOF'
import json, sys
path, host_id = sys.argv[1], sys.argv[2]
try:
    with open(path, 'r', encoding='utf-8') as f:
        data = json.load(f)
except Exception:
    sys.exit(0)
passwords = data.get('passwords') if isinstance(data, dict) else None
if isinstance(passwords, dict):
    for k, v in passwords.items():
        nk = k.strip().lower()
        if len(nk) > 3 and nk.endswith('-ts'):
            nk = nk[:-3]
        if nk == host_id and isinstance(v, dict):
            pw = v.get('password', '')
            if isinstance(pw, str) and pw:
                sys.stdout.write(pw)
                break
PYEOF
}

write_stored_rustdesk_password() {
    local host_id
    host_id="$(normalize_rustdesk_host_id "$1")"
    require_python3 || return 1
    python3 - "$RUSTDESK_PW_STORE" "$host_id" <<'PYEOF'
import datetime, json, os, sys
path, host_id = sys.argv[1], sys.argv[2]
pw = sys.stdin.readline().rstrip('\r\n')
if not pw:
    sys.stderr.write("ERROR: Empty password cannot be stored.\n")
    sys.exit(1)
parent = os.path.dirname(path)
if parent:
    os.makedirs(parent, exist_ok=True)
data = {'version': 1, 'passwords': {}}
if os.path.isfile(path):
    try:
        with open(path, 'r', encoding='utf-8') as f:
            loaded = json.load(f)
        if isinstance(loaded, dict) and isinstance(loaded.get('passwords'), dict):
            cleaned = {}
            for k, v in loaded['passwords'].items():
                nk = k.strip().lower()
                if len(nk) > 3 and nk.endswith('-ts'):
                    nk = nk[:-3]
                if nk and isinstance(v, dict):
                    cleaned[nk] = v
            data['passwords'] = cleaned
    except Exception:
        pass
now_iso = datetime.datetime.now().astimezone().isoformat(timespec='seconds')
data['version'] = 1
data['passwords'][host_id] = {
    'password': pw,
    'updatedAt': now_iso,
    'provisioned': True,
}
tmp_path = path + '.tmp'
with open(tmp_path, 'w', encoding='utf-8') as f:
    json.dump(data, f, indent=2)
    f.write('\n')
os.chmod(tmp_path, 0o600)
os.replace(tmp_path, path)
os.chmod(path, 0o600)
PYEOF
}

cmd_gui_pw() {
    require_jq
    require_python3 || return 1
    if [[ $# -lt 1 ]]; then
        echo "Usage: pc gui-pw <setup <host> [--rotate] [--password <pw>] | show <host> [--copy] | list>" >&2
        return 1
    fi
    local sub
    sub="$(printf '%s' "$1" | tr '[:upper:]' '[:lower:]')"
    shift

    case "$sub" in
        list)
            python3 - "$HOSTS_JSON" "$RUSTDESK_PW_STORE" <<'PYEOF'
import json, os, sys
hosts_path, store_path = sys.argv[1], sys.argv[2]
with open(hosts_path, 'r', encoding='utf-8') as f:
    hosts_data = json.load(f)
hosts = hosts_data.get('hosts', {}) if isinstance(hosts_data, dict) else {}
pw_map = {}
if os.path.isfile(store_path):
    try:
        with open(store_path, 'r', encoding='utf-8') as f:
            store_data = json.load(f)
        raw_pw = store_data.get('passwords', {}) if isinstance(store_data, dict) else {}
        if isinstance(raw_pw, dict):
            for k, v in raw_pw.items():
                nk = k.strip().lower()
                if len(nk) > 3 and nk.endswith('-ts'):
                    nk = nk[:-3]
                if nk and isinstance(v, dict):
                    pw_map[nk] = v
    except Exception:
        pass
print(f"{'HOST':<20} {'PLATFORM':<10} {'STATUS':<12} UPDATED_AT")
for name, cfg in hosts.items():
    if not isinstance(cfg, dict):
        continue
    nk = name.strip().lower()
    if len(nk) > 3 and nk.endswith('-ts'):
        nk = nk[:-3]
    plat = (cfg.get('platform') or 'windows').lower()
    entry = pw_map.get(nk)
    if isinstance(entry, dict) and entry.get('password'):
        status = 'configured'
        updated = entry.get('updatedAt') or '-'
    else:
        status = 'not-set'
        updated = '-'
    print(f"{name:<20} {plat:<10} {status:<12} {updated}")
PYEOF
            return 0
            ;;
        show)
            if [[ $# -lt 1 ]]; then
                echo "Usage: pc gui-pw show <host> [--copy]" >&2
                return 1
            fi
            local target="$1"
            shift
            local copy_mode=0
            while [[ $# -gt 0 ]]; do
                local opt_l
                opt_l="$(printf '%s' "$1" | tr '[:upper:]' '[:lower:]')"
                case "$opt_l" in
                    --copy|-copy) copy_mode=1; shift ;;
                    *) echo "ERROR: Unknown option for gui-pw show: $1" >&2; return 1 ;;
                esac
            done
            local host_id pw
            host_id="$(resolve_pw_host_id "$target")"
            pw="$(read_stored_rustdesk_password "$host_id")"
            if [[ -z "$pw" ]]; then
                echo "ERROR: No stored RustDesk password for host '$host_id'. Run: pc gui-pw setup $host_id" >&2
                return 1
            fi
            if [[ "$copy_mode" -eq 1 ]]; then
                if command -v xclip >/dev/null 2>&1; then
                    printf '%s' "$pw" | xclip -selection clipboard
                elif command -v xsel >/dev/null 2>&1; then
                    printf '%s' "$pw" | xsel --clipboard --input
                elif command -v wl-copy >/dev/null 2>&1; then
                    printf '%s' "$pw" | wl-copy
                else
                    echo "ERROR: No clipboard utility found (xclip, xsel, or wl-copy)." >&2
                    return 1
                fi
                echo "Copied RustDesk password for $host_id to clipboard (********)."
            else
                printf '%s\n' "$pw"
            fi
            return 0
            ;;
        setup)
            if [[ $# -lt 1 ]]; then
                echo "Usage: pc gui-pw setup <host> [--rotate] [--password <pw>]" >&2
                return 1
            fi
            local target="$1"
            shift
            local rotate=0 has_explicit=0 explicit_pw=""
            while [[ $# -gt 0 ]]; do
                local opt_l
                opt_l="$(printf '%s' "$1" | tr '[:upper:]' '[:lower:]')"
                case "$opt_l" in
                    --rotate|-rotate)
                        rotate=1; shift ;;
                    --password|-password)
                        if [[ $# -lt 2 ]]; then
                            echo "ERROR: --password requires a value." >&2
                            return 1
                        fi
                        explicit_pw="$2"
                        has_explicit=1
                        shift 2 ;;
                    *)
                        echo "ERROR: Unknown option for gui-pw setup: $1" >&2
                        return 1 ;;
                esac
            done

            local target_l host_id is_local=0
            target_l="$(printf '%s' "$target" | tr '[:upper:]' '[:lower:]')"
            host_id="$(resolve_pw_host_id "$target")"
            if [[ "$target_l" == "local" ]] || is_self_host "$host_id"; then
                is_local=1
            fi

            local pw=""
            if [[ "$has_explicit" -eq 1 ]]; then
                if ! validate_rustdesk_password "$explicit_pw"; then
                    echo "ERROR: Invalid password format. Must match ^[A-Za-z0-9]{12,64}$." >&2
                    return 1
                fi
                pw="$explicit_pw"
            elif [[ "$rotate" -eq 0 ]]; then
                pw="$(read_stored_rustdesk_password "$host_id")"
                if ! validate_rustdesk_password "$pw"; then
                    pw="$(generate_rustdesk_password)" || return 1
                fi
            else
                pw="$(generate_rustdesk_password)" || return 1
            fi

            if [[ "$is_local" -eq 1 ]]; then
                local cur_user
                cur_user="$(id -un)"
                if printf '%s\n' "$pw" | sudo -n "$RUSTDESK_PW_HELPER" "$cur_user"; then
                    :
                # MIGRATION(legacy-rustdesk-helper): un-migrated install; try the old helper exactly once.
                elif [[ -x "$LEGACY_RUSTDESK_PW_HELPER" ]] && printf '%s\n' "$pw" | sudo -n "$LEGACY_RUSTDESK_PW_HELPER" "$cur_user"; then
                    echo "WARNING: used the legacy RustDesk helper; re-run setup/install-bridge.sh to migrate to $RUSTDESK_PW_HELPER" >&2
                else
                    echo "ERROR: Failed to configure local RustDesk password via $RUSTDESK_PW_HELPER." >&2
                    echo "Run: bash \"$BRIDGE_ROOT/setup/install-bridge.sh\" --repair-rustdesk --allow-bridge-sudo" >&2
                    return 1
                fi
            else
                local info alias addr transport reachable rplat
                info="$(resolve_host "$target")"
                IFS='|' read -r alias addr transport reachable <<< "$info"
                if [[ "$reachable" != "true" ]]; then
                    echo "ERROR: Host unreachable: $target" >&2
                    return 1
                fi
                rplat="$(get_host_field "$host_id" "platform")"
                if [[ -z "$rplat" ]]; then rplat="windows"; fi
                if [[ "$rplat" == "linux" ]]; then
                    local ruser
                    ruser="$(get_host_field "$host_id" "user")"
                    if ! printf '%s\n' "$pw" | ssh -o BatchMode=yes -o ConnectTimeout=8 "$alias" "$(build_linux_rustdesk_pw_cmd "$ruser")"; then
                        local peer_root
                        peer_root="$(resolve_linux_peer_root "$alias" "$host_id")"
                        echo "ERROR: Failed to configure RustDesk password on Linux peer '$host_id'." >&2
                        echo "If the helper wrapper or sudoers rule is missing, run on peer:" >&2
                        echo "  bash $peer_root/setup/install-bridge.sh --repair-rustdesk --allow-bridge-sudo" >&2
                        return 1
                    fi
                else
                    local ps enc ssh_rc=0
                    ps=$(cat <<'PSEOF'
$ErrorActionPreference = 'Stop'
$pw = [Console]::In.ReadLine()
if ($null -eq $pw) { $pw = '' }
$pw = $pw.Trim()
if ($pw -cnotmatch '^[A-Za-z0-9]{12,64}$') { [Console]::Error.WriteLine('INVALID_PASSWORD'); exit 2 }
$rdPath = $null
$rdCmd = Get-Command -Name 'rustdesk.exe' -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
if ($null -ne $rdCmd -and -not [string]::IsNullOrWhiteSpace($rdCmd.Source)) { $rdPath = $rdCmd.Source }
elseif (Test-Path -LiteralPath 'C:\Program Files\RustDesk\rustdesk.exe') { $rdPath = 'C:\Program Files\RustDesk\rustdesk.exe' }
if ([string]::IsNullOrWhiteSpace($rdPath)) { [Console]::Error.WriteLine('RUSTDESK_NOT_FOUND'); exit 3 }
$null = & $rdPath --password $pw 2>&1
if ($LASTEXITCODE -ne 0) { [Console]::Error.WriteLine("RUSTDESK_SET_PW_FAILED:$LASTEXITCODE"); exit 4 }
function Set-TomlOpt {
    param([string]$Path, [string]$Key, [string]$Value)
    $parent = Split-Path -Parent $Path
    if (-not [string]::IsNullOrWhiteSpace($parent) -and -not (Test-Path -LiteralPath $parent)) { [void](New-Item -ItemType Directory -Path $parent -Force) }
    $enc = New-Object System.Text.UTF8Encoding($false)
    $lines = New-Object System.Collections.Generic.List[string]
    if (Test-Path -LiteralPath $Path) { foreach ($ln in [System.IO.File]::ReadAllLines($Path, $enc)) { $lines.Add($ln) } }
    $esc = [regex]::Escape($Key)
    $updated = $false
    for ($i = 0; $i -lt $lines.Count; $i++) { if ($lines[$i] -match "^\s*$esc\s*=") { $lines[$i] = "$Key = '$Value'"; $updated = $true; break } }
    if (-not $updated) {
        $optIdx = -1
        for ($i = 0; $i -lt $lines.Count; $i++) { if ($lines[$i] -match '^\s*\[options\]\s*$') { $optIdx = $i; break } }
        if ($optIdx -ge 0) { $lines.Insert($optIdx + 1, "$Key = '$Value'") }
        else { if ($lines.Count -gt 0 -and -not [string]::IsNullOrWhiteSpace($lines[$lines.Count - 1])) { $lines.Add('') }; $lines.Add('[options]'); $lines.Add("$Key = '$Value'") }
    }
    [System.IO.File]::WriteAllText($Path, (($lines.ToArray()) -join "`n") + "`n", $enc)
}
Set-TomlOpt -Path (Join-Path $env:APPDATA 'RustDesk\config\RustDesk2.toml') -Key 'verification-method' -Value 'use-both-passwords'
try {
    Set-TomlOpt -Path 'C:\Windows\ServiceProfiles\LocalService\AppData\Roaming\RustDesk\config\RustDesk2.toml' -Key 'verification-method' -Value 'use-both-passwords'
    $rdSvc = Get-Service -Name 'RustDesk' -ErrorAction SilentlyContinue
    if ($null -ne $rdSvc) { Restart-Service -Name 'RustDesk' -Force -ErrorAction Stop }
} catch {
    [Console]::Error.WriteLine("ADMIN_REQUIRED: $($_.Exception.Message)")
    exit 5
}
Write-Output 'OK'
PSEOF
)
                    enc="$(printf '%s' "$ps" | iconv -f UTF-8 -t UTF-16LE | base64 | tr -d '\n')"
                    set +e
                    printf '%s\n' "$pw" | ssh -o BatchMode=yes -o ConnectTimeout=8 "$alias" "powershell -NoProfile -NonInteractive -ExecutionPolicy Bypass -EncodedCommand $enc" >/dev/null
                    ssh_rc=$?
                    set -e
                    if [[ "$ssh_rc" -ne 0 ]]; then
                        echo "ERROR: Failed to configure RustDesk password on Windows peer '$host_id' (exit $ssh_rc)." >&2
                        echo "If Administrator privileges are required, run in an Admin PowerShell on '$host_id':" >&2
                        echo "  Install-Bridge.ps1 -RepairRustDesk -RustDeskPassword <password>" >&2
                        return 1
                    fi
                fi
            fi

            printf '%s\n' "$pw" | write_stored_rustdesk_password "$host_id" || return 1
            echo "Configured RustDesk permanent password for $host_id."
            return 0
            ;;
        *)
            echo "ERROR: Unknown gui-pw subcommand: $sub. Usage: pc gui-pw <setup|show|list>" >&2
            return 1
            ;;
    esac
}

cmd_gui() {
    require_jq
    if [[ $# -lt 1 ]]; then
        echo "Usage: pc gui <host> [--force] [--no-auto-provision]" >&2
        exit 1
    fi
    local target="$1"
    local force=0
    local no_auto_provision=0
    shift
    while [[ $# -gt 0 ]]; do
        local opt_l
        opt_l="$(printf '%s' "$1" | tr '[:upper:]' '[:lower:]')"
        case "$opt_l" in
            --force|-force) force=1 ;;
            --no-auto-provision|-noautoprovision|-no-auto-provision) no_auto_provision=1 ;;
            *)
                echo "ERROR: Unknown option for gui: $1" >&2
                echo "Usage: pc gui <host> [--force] [--no-auto-provision]" >&2
                exit 1 ;;
        esac
        shift
    done
    local host_id info alias addr transport reachable
    host_id="$(lookup_host_id "$target")"
    info="$(resolve_host "$target")"
    IFS='|' read -r alias addr transport reachable <<< "$info"
    if [[ -z "$addr" ]]; then
        echo "ERROR: Cannot resolve address for host: $target" >&2
        exit 1
    fi
    if [[ "$force" -eq 0 ]] && ! check_tcp_21118 "$addr"; then
        echo "ERROR: RustDesk Direct IP port 21118 is NOT reachable on $addr ($target)." >&2
        echo "Run 'pc doctor $target' or repair RustDesk on the peer (direct-server = 'Y')." >&2
        echo "(Pass --force to launch RustDesk anyway.)" >&2
        exit 1
    fi
    if ! command -v rustdesk >/dev/null 2>&1; then
        echo "ERROR: rustdesk not found in PATH." >&2
        exit 1
    fi
    local pw=""
    pw="$(read_stored_rustdesk_password "$host_id")"
    if [[ -z "$pw" && "$no_auto_provision" -eq 0 ]]; then
        if ! cmd_gui_pw setup "$host_id"; then
            echo "WARN: Auto-provisioning RustDesk password for $host_id failed; falling back to manual login." >&2
        else
            pw="$(read_stored_rustdesk_password "$host_id")"
        fi
    fi
    if [[ -n "$pw" ]]; then
        nohup rustdesk --connect "$addr" --password "$pw" >/dev/null 2>&1 &
        echo "Launched RustDesk (auto-login) -> $addr"
    else
        nohup rustdesk --connect "$addr" >/dev/null 2>&1 &
        echo "Launched RustDesk -> $addr"
        echo "Tip: Run 'pc gui-pw setup $host_id' to enable auto-login."
    fi
}

# ---------------------------------------------------------------------------
# doctor: legacy name leftovers (design 6.2 step 4) and SSH reachability.
# ---------------------------------------------------------------------------

# MIGRATION(legacy-names): ssh_config marker blocks written before the MeshDeck rename.
LEGACY_SSH_MARKER_RE='^# (BEGIN|END) (TWO-PC-BRIDGE|PC-BRIDGE)'

LEGACY_LINUX_PATHS=(
    "/etc/ssh/sshd_config.d/99-pc-bridge.conf"        # MIGRATION(legacy-names): old sshd drop-in
    "/etc/systemd/logind.conf.d/99-pc-bridge.conf"    # MIGRATION(legacy-names): old logind drop-in
    "/etc/sudoers.d/99-pc-bridge"                     # MIGRATION(legacy-names): old sudoers rule
    "$LEGACY_RUSTDESK_PW_HELPER"
    "~/.gemini/config/skills/two-pc-bridge"           # MIGRATION(legacy-names): old skill folder
    "~/PCsetup/bridge"                                # MIGRATION(legacy-names): old install root
)

# Prints "LEFTOVER <what>" per leftover. $1 = ssh_config marker regex, then paths ("~/" = $HOME).
LINUX_RESIDUE_SCRIPT='m=$1; shift
for c in "$@"; do
  case "$c" in "~/"*) c="$HOME/${c#"~/"}" ;; esac
  if [ -e "$c" ]; then echo "LEFTOVER $c"; fi
done
if [ -f "$HOME/.ssh/config" ] && grep -qE "$m" "$HOME/.ssh/config" 2>/dev/null; then
  echo "LEFTOVER $HOME/.ssh/config (old marker block)"
fi
if [ -L "$HOME/.local/bin/pc" ]; then
  t=$(readlink -f "$HOME/.local/bin/pc" 2>/dev/null)
  case "$t" in */PCsetup/*) echo "LEFTOVER $HOME/.local/bin/pc -> $t (old install path)" ;; esac
fi
exit 0'

build_linux_residue_cmd() {
    build_remote_cmd "sh -c" "$LINUX_RESIDUE_SCRIPT" "$LEGACY_SSH_MARKER_RE" "${LEGACY_LINUX_PATHS[@]}"
}

build_windows_residue_cmd() {
    local ps
    ps=$(cat <<'PSEOF'
$found = New-Object System.Collections.Generic.List[string]
# MIGRATION(legacy-names): scheduled task name before the MeshDeck rename.
foreach ($t in @(Get-ScheduledTask -TaskName 'TwoPC-Bridge-*' -ErrorAction SilentlyContinue)) { $found.Add("scheduled task $($t.TaskName)") }
# MIGRATION(legacy-names): firewall rule names before the MeshDeck rename.
foreach ($r in @(Get-NetFirewallRule -Name 'TwoPC-Bridge-*' -ErrorAction SilentlyContinue)) { $found.Add("firewall rule $($r.Name)") }
# MIGRATION(legacy-names): firewall display names before the MeshDeck rename.
foreach ($r in @(Get-NetFirewallRule -DisplayName 'Two-PC Bridge*' -ErrorAction SilentlyContinue)) { $found.Add("firewall rule $($r.DisplayName)") }
$cfg = Join-Path $env:ProgramData 'ssh\sshd_config'
# MIGRATION(legacy-names): sshd_config marker before the MeshDeck rename.
if ((Test-Path -LiteralPath $cfg) -and (Select-String -LiteralPath $cfg -Pattern 'TWO-PC-BRIDGE' -SimpleMatch -Quiet -ErrorAction SilentlyContinue)) { $found.Add("sshd_config marker in $cfg") }
$sc = Join-Path $env:USERPROFILE '.ssh\config'
# MIGRATION(legacy-names): ssh_config marker blocks before the MeshDeck rename.
if ((Test-Path -LiteralPath $sc) -and (Select-String -LiteralPath $sc -Pattern '^# (BEGIN|END) (TWO-PC-BRIDGE|PC-BRIDGE)' -Quiet -ErrorAction SilentlyContinue)) { $found.Add("old marker block in $sc") }
$up = [Environment]::GetEnvironmentVariable('Path', 'User')
# MIGRATION(legacy-names): user PATH entry of the old install root (...\PCsetup\bridge).
foreach ($e in @(([string]$up) -split ';')) { if ($e -match '[\\/]PCsetup[\\/]bridge[\\/]?$') { $found.Add("user PATH entry $e") } }
foreach ($f in ($found | Sort-Object -Unique)) { Write-Output "LEFTOVER $f" }
exit 0
PSEOF
)
    build_ps_encoded_cmd "$ps"
}

# Prints leftovers as [WARN] lines; returns the number found (capped at 1).
report_leftovers() {
    local label="$1" output="$2" line count=0
    while IFS= read -r line; do
        line="${line%$'\r'}"
        if [[ "$line" == LEFTOVER\ * ]]; then
            echo "[WARN] $label legacy leftover: ${line#LEFTOVER }"
            count=$((count + 1))
        fi
    done <<< "$output"
    if [[ "$count" -eq 0 ]]; then
        echo "[PASS] $label no legacy names found"
    else
        echo "       (re-run the installer to migrate; see docs/design/hub-role-enrollment-messaging.md 6.2)"
    fi
}

cmd_doctor() {
    local target=""
    while [[ $# -gt 0 ]]; do
        case "$1" in
            -*)
                echo "ERROR: Unknown option for doctor: $1" >&2
                echo "Usage: pc doctor [host]" >&2
                exit 1 ;;
            *)
                if [[ -n "$target" ]]; then
                    echo "ERROR: Unexpected argument for doctor: $1" >&2
                    echo "Usage: pc doctor [host]" >&2
                    exit 1
                fi
                target="$1" ;;
        esac
        shift
    done

    local fail=0
    echo "=== Local RustDesk Checks ==="
    if command -v rustdesk >/dev/null 2>&1; then
        if systemctl is-active --quiet rustdesk 2>/dev/null; then
            echo "[PASS] rustdesk service active"
        else
            echo "[FAIL] rustdesk service not active"
            fail=1
        fi
        if ss -tln 2>/dev/null | grep -qE '[:.]21118[[:space:]]'; then
            echo "[PASS] RustDesk TCP 21118 listening"
        else
            echo "[FAIL] RustDesk TCP 21118 NOT listening (run install-bridge.sh --repair-rustdesk)"
            fail=1
        fi
        if grep -qE "^[[:space:]]*direct-server[[:space:]]*=[[:space:]]*['\"]Y['\"]" "$HOME/.config/rustdesk/RustDesk2.toml" 2>/dev/null; then
            echo "[PASS] ~/.config/rustdesk/RustDesk2.toml direct-server = 'Y'"
        else
            echo "[FAIL] ~/.config/rustdesk/RustDesk2.toml missing direct-server = 'Y'"
            fail=1
        fi
    else
        echo "[WARN] rustdesk not installed"
    fi

    echo "=== MeshDeck Configuration ==="
    if ! command -v jq >/dev/null 2>&1; then
        echo "[FAIL] jq not installed"
        fail=1
    elif [[ ! -f "$HOSTS_JSON" ]]; then
        echo "[FAIL] hosts.json not found at $HOSTS_JSON"
        fail=1
    else
        hub_resolve
        case "$HUB_STATUS" in
            ok)        echo "[PASS] hub: $HUB_ID" ;;
            legacy)    echo "[WARN] $HUB_MESSAGE" ;;
            ambiguous) echo "[FAIL] $HUB_MESSAGE"; fail=1 ;;
            *)         echo "[WARN] $HUB_MESSAGE" ;;
        esac
        self_id_init
        if [[ -n "$SELF_HOST_ID" ]]; then
            echo "[PASS] self host id: $SELF_HOST_ID"
        else
            echo "[WARN] self host id unknown (run setup/install-bridge.sh --host-id <id>)"
        fi
    fi

    echo "=== Legacy Name Check (local) ==="
    report_leftovers "local" "$(sh -c "$LINUX_RESIDUE_SCRIPT" meshdeck "$LEGACY_SSH_MARKER_RE" "${LEGACY_LINUX_PATHS[@]}" 2>/dev/null || true)"
    # MIGRATION(legacy-names): old environment variable name (the new one is MESHDECK_RUSTDESK_PASSWORD).
    if [[ -n "${PC_BRIDGE_RUSTDESK_PASSWORD:-}" ]]; then
        echo "[WARN] local legacy leftover: environment variable for the RustDesk password uses the old name; rename it to MESHDECK_RUSTDESK_PASSWORD"
    fi

    if [[ -n "$target" ]]; then
        require_jq
        local host_id info alias addr transport reachable rplat
        host_id="$(lookup_host_id "$target")"
        info="$(resolve_host "$target")"
        IFS='|' read -r alias addr transport reachable <<< "$info"
        rplat="$(get_host_field "$host_id" "platform")"
        if [[ -z "$rplat" ]]; then rplat="windows"; fi
        echo "=== Peer Check ($target -> ${addr:-unknown}, $rplat) ==="
        if [[ "$reachable" == "true" ]]; then
            echo "[PASS] SSH port 22 reachable via $transport ($addr)"
            if ssh -o BatchMode=yes -o ConnectTimeout=5 "$alias" "echo MESHDECK_OK" 2>/dev/null | tr -d '\r' | grep -qx "MESHDECK_OK"; then
                echo "[PASS] SSH login ($alias)"
                local residue="" residue_rc=0
                if [[ "$rplat" == "linux" ]]; then
                    residue="$(ssh -o BatchMode=yes -o ConnectTimeout=5 "$alias" "$(build_linux_residue_cmd)" 2>/dev/null)" || residue_rc=$?
                    echo "[INFO] peer root: $(resolve_linux_peer_root "$alias" "$host_id")"
                else
                    residue="$(ssh -o BatchMode=yes -o ConnectTimeout=5 "$alias" "$(build_windows_residue_cmd)" 2>/dev/null)" || residue_rc=$?
                fi
                # m-6: the check scripts always exit 0; any other code means the check itself did not run.
                if [[ "$residue_rc" -eq 0 ]]; then
                    report_leftovers "peer" "$residue"
                else
                    echo "[WARN] peer legacy-name check failed (exit $residue_rc); leftovers were not checked"
                fi
            else
                echo "[FAIL] SSH login failed ($alias; key or sshd problem)"
                fail=1
            fi
        else
            echo "[FAIL] SSH port 22 unreachable (lan/tailscale: ${addr:-no address in hosts.json})"
            fail=1
        fi
        if [[ -n "$addr" ]] && check_tcp_21118 "$addr"; then
            echo "[PASS] Peer RustDesk TCP 21118 reachable ($addr:21118)"
        else
            echo "[FAIL] Peer RustDesk TCP 21118 unreachable (${addr:-unknown}:21118)"
            fail=1
        fi
    fi
    exit "$fail"
}

# ---------------------------------------------------------------------------
# pc msg (design 5.5 / 5.6). Same options, defaults and exit codes as pc.ps1:
#   0 ok, 1 usage / invalid input (HTTP 400s), 2 wait timed out, 3 hub not configured / unreachable,
#   4 authentication (HTTP 401/403, or no message token).
# ---------------------------------------------------------------------------
MSG_KINDS="chat question answer done manifest status"
MSG_REQUEST_TIMEOUT=35
MSG_PROBE_TIMEOUT=1.2
MSG_TMP=""
declare -A MSG_OPT=()
MSG_POS=()

msg_usage() {
    cat <<'EOF'
Usage:
  pc msg send <to> <text> [--kind chat] [--meta '<json>'] [--meta-file <path>] [--text-file <path>]
  pc msg inbox [--since <n>] [--all] [--everyone] [--limit 100] [--json]
  pc msg wait [--since <n>] [--timeout 120] [--poll-sec 2] [--everyone] [--json]
  pc msg login <hubUrl> <msgToken> [--host-id <id>]
  pc msg whoami
  (--text-file - / --meta-file - read stdin; put -- before a text that starts with '-')
EOF
}

msg_err() {
    echo "ERROR: $*" >&2
}

msg_usage_error() {
    msg_err "$*"
    msg_usage >&2
    exit 1
}

# Parses options into MSG_OPT (lower-case name -> value, "1" for switches) and MSG_POS.
# $1 = value option names, $2 = switch option names (space separated). Returns 1 with a message on error.
msg_parse_args() {
    local value_opts=" $1 " switch_opts=" $2 "
    shift 2
    MSG_OPT=()
    MSG_POS=()
    local end_opts=0 tok name val has_val
    while [[ $# -gt 0 ]]; do
        tok="$1"
        if [[ "$end_opts" -eq 0 && "$tok" == "--" ]]; then
            end_opts=1
            shift
            continue
        fi
        if [[ "$end_opts" -eq 0 && "$tok" == --?* ]]; then
            name="${tok#--}"
            val=""
            has_val=0
            if [[ "$name" == *=* ]]; then
                val="${name#*=}"
                name="${name%%=*}"
                has_val=1
            fi
            name="$(to_lower "$name")"
            if [[ "$value_opts" == *" $name "* ]]; then
                if [[ -n "${MSG_OPT[$name]+x}" ]]; then
                    msg_err "option --$name given more than once"
                    return 1
                fi
                if [[ "$has_val" -eq 0 ]]; then
                    if [[ $# -lt 2 ]]; then
                        msg_err "option --$name requires a value"
                        return 1
                    fi
                    val="$2"
                    shift
                fi
                MSG_OPT[$name]="$val"
                shift
                continue
            fi
            if [[ "$switch_opts" == *" $name "* && "$has_val" -eq 0 ]]; then
                MSG_OPT[$name]=1
                shift
                continue
            fi
            if [[ "$tok" =~ ^--[A-Za-z][A-Za-z-]*(=.*)?$ ]]; then
                msg_err "unknown option: $tok"
                return 1
            fi
        elif [[ "$end_opts" -eq 0 && "$tok" =~ ^-[A-Za-z][A-Za-z-]*$ ]]; then
            msg_err "unknown option: $tok (options are --kebab-case; put -- before a text that starts with '-')"
            return 1
        fi
        MSG_POS+=("$tok")
        shift
    done
    return 0
}

msg_has_opt() {
    [[ -n "${MSG_OPT[$1]+x}" ]]
}

# Validates an integer option value; prints it normalized (no leading zeros).
msg_int() {
    local v name="$2" min="$3" max="$4"
    v="$(trim "$1")"
    if [[ ! "$v" =~ ^[0-9]{1,10}$ ]] || (( 10#$v < min || 10#$v > max )); then
        msg_err "--$name must be an integer between $min and $max"
        return 1
    fi
    printf '%s' "$((10#$v))"
}

msg_require_tools() {
    if ! command -v jq >/dev/null 2>&1; then
        msg_err "jq is required but not installed."
        exit 1
    fi
    if ! command -v curl >/dev/null 2>&1 && ! command -v python3 >/dev/null 2>&1; then
        msg_err "curl or python3 is required for pc msg."
        exit 1
    fi
}

msg_tmp_init() {
    if [[ -z "$MSG_TMP" ]]; then
        MSG_TMP="$(mktemp -d)"
        trap 'rm -rf "$MSG_TMP"' EXIT
    fi
}

hub_base_url() {
    local a="$1" p="$2"
    if [[ "$a" == *:* && "$a" != \[* ]]; then
        a="[$a]"
    fi
    printf 'http://%s:%s' "$a" "$p"
}

# Design 5.6 resolve order. Sets EP_BASE_URL, EP_TOKEN, EP_KIND (admin|msg), EP_HUB_ID, EP_SELF_ID,
# EP_SOURCE (env|hub-local|hub-link|hosts), EP_EXIT (0 ok, 3 not configured / unreachable, 4 no token)
# and EP_ERROR. Call in the current shell.
resolve_hub_endpoint() {
    local explicit_self="${1:-}"
    EP_BASE_URL=""
    EP_TOKEN=""
    EP_KIND=""
    EP_HUB_ID=""
    EP_SELF_ID=""
    EP_SOURCE=""
    EP_EXIT=0
    EP_ERROR=""

    EP_SELF_ID="$(resolve_self_host_id "$explicit_self")"
    hub_resolve
    local hub_ok=0
    if [[ "$HUB_STATUS" == "ok" || "$HUB_STATUS" == "legacy" ]]; then
        hub_ok=1
    fi

    local link="$STATE_DIR/hub-link.json" link_ok=0
    local l_hub="" l_lan="" l_ts="" l_port="" l_token=""
    if [[ -f "$link" ]] && jq -e 'type == "object"' "$link" >/dev/null 2>&1; then
        link_ok=1
        # Unit separator (not a tab): empty fields must not collapse.
        IFS=$'\x1f' read -r l_hub l_lan l_ts l_port l_token < <(jq -r '
            [ ((.hubId // "") | tostring), ((.hubLan // "") | tostring), ((.hubTailscale // "") | tostring),
              ((.dashboardPort // "") | tostring), ((.msgToken // "") | tostring) ] |
            map(gsub("[\\t\\n\\r\u001f]"; "")) | join("\u001f")' "$link" 2>/dev/null) || true
        l_hub="$(trim "$l_hub")"
        l_lan="$(trim "$l_lan")"
        l_ts="$(trim "$l_ts")"
        l_port="$(trim "$l_port")"
        l_token="$(trim "$l_token")"
    fi
    if [[ "$hub_ok" -eq 1 ]]; then
        EP_HUB_ID="$HUB_ID"
    else
        EP_HUB_ID="$l_hub"
    fi

    # 1. environment
    if [[ -n "$(trim "${MESHDECK_HUB_URL:-}")" && -n "$(trim "${MESHDECK_MSG_TOKEN:-}")" ]]; then
        EP_BASE_URL="$(trim "$MESHDECK_HUB_URL")"
        EP_BASE_URL="${EP_BASE_URL%/}"
        EP_TOKEN="$(trim "$MESHDECK_MSG_TOKEN")"
        EP_KIND="admin"
        if [[ "$EP_TOKEN" == msg_* ]]; then EP_KIND="msg"; fi
        EP_SOURCE="env"
        return 0
    fi

    # 2. this host is the hub: local dashboard with the admin token
    if [[ "$hub_ok" -eq 1 && -n "$EP_SELF_ID" && "$(to_lower "$EP_SELF_ID")" == "$(to_lower "$HUB_ID")" ]]; then
        local port token_file="$BRIDGE_ROOT/dashboard/token.txt" tok=""
        port="$(hub_dashboard_port "$HUB_ID")"
        EP_BASE_URL="$(hub_base_url 127.0.0.1 "$port")"
        EP_KIND="admin"
        EP_SOURCE="hub-local"
        if [[ -f "$token_file" ]]; then
            tok="$(trim "$(tr -d '\r\n' < "$token_file" 2>/dev/null || true)")"
        fi
        if [[ -z "$tok" ]]; then
            EP_EXIT=3
            EP_ERROR="admin token not found: $token_file (start the dashboard on this hub first)"
            return 0
        fi
        EP_TOKEN="$tok"
        return 0
    fi

    # 3. state/hub-link.json: hubLan -> hubTailscale, first open TCP port
    if [[ "$link_ok" -eq 1 ]]; then
        local port=""
        if valid_port "$l_port"; then
            port="$((10#$l_port))"
        elif [[ "$hub_ok" -eq 1 ]]; then
            port="$(hub_dashboard_port "$HUB_ID")"
        else
            port="$DEFAULT_DASHBOARD_PORT"
        fi
        local -a addrs=()
        if [[ -n "$l_lan" ]]; then addrs+=("$l_lan"); fi
        if [[ -n "$l_ts" && "$l_ts" != "$l_lan" ]]; then addrs+=("$l_ts"); fi
        EP_SOURCE="hub-link"
        if [[ -z "$l_token" ]]; then
            if [[ "${#addrs[@]}" -gt 0 ]]; then EP_BASE_URL="$(hub_base_url "${addrs[0]}" "$port")"; fi
            EP_EXIT=4
            EP_ERROR="no msgToken in $link; run 'pc msg login <hubUrl> <msgToken>' or reissue the message token on the hub"
            return 0
        fi
        local a tried=""
        for a in "${addrs[@]}"; do
            if tcp_probe "$a" "$port" "$MSG_PROBE_TIMEOUT"; then
                EP_BASE_URL="$(hub_base_url "$a" "$port")"
                EP_TOKEN="$l_token"
                EP_KIND="msg"
                return 0
            fi
            tried+="${tried:+, }$a:$port"
        done
        EP_EXIT=3
        EP_ERROR="hub unreachable: ${tried:-(no hubLan/hubTailscale in hub-link.json)}"
        return 0
    fi

    # 4. config/hosts.json: an address can be found, but there is no token
    if [[ "$hub_ok" -eq 0 ]]; then
        EP_EXIT=3
        EP_ERROR="$HUB_MESSAGE"
        return 0
    fi
    local port a tried=""
    port="$(hub_dashboard_port "$HUB_ID")"
    local -a haddrs=()
    while IFS= read -r a; do
        a="$(trim "${a%$'\r'}")"
        if [[ -n "$a" ]] && [[ " ${haddrs[*]-} " != *" $a "* ]]; then haddrs+=("$a"); fi
    done < <(jq -r --arg id "$HUB_ID" '
        .hosts[$id] | [ (.lan // .lanIp // ""), (.tailscaleHost // .tailscale // ""), (.tailscaleIp // "") ] |
        .[] | tostring' "$HOSTS_JSON" 2>/dev/null)
    EP_SOURCE="hosts"
    for a in "${haddrs[@]}"; do
        if tcp_probe "$a" "$port" "$MSG_PROBE_TIMEOUT"; then
            EP_BASE_URL="$(hub_base_url "$a" "$port")"
            EP_EXIT=4
            EP_ERROR="no message token for this host; run 'pc msg login $EP_BASE_URL <msgToken>' or reissue the message token on the hub"
            return 0
        fi
        tried+="${tried:+, }$a:$port"
    done
    # 5. unreachable
    EP_EXIT=3
    EP_ERROR="hub unreachable: ${tried:-(hub '$HUB_ID' has no lan/tailscale address in hosts.json)}; no message token either (run 'pc msg login <hubUrl> <msgToken>')"
    return 0
}

msg_endpoint_or_exit() {
    resolve_hub_endpoint ""
    if [[ "$EP_EXIT" -ne 0 ]]; then
        msg_err "$EP_ERROR"
        exit "$EP_EXIT"
    fi
}

# One HTTP request to the hub. Sets HTTP_STATUS (0 = no response), HTTP_TRANSIENT (1 = retry makes sense),
# HTTP_ERROR, HTTP_URL; the body is in "$MSG_TMP/resp". The token is never put on a command line.
hub_request_once() {
    local method="$1" path_query="$2" body_file="$3" tmo="$4"
    HTTP_URL="${EP_BASE_URL%/}$path_query"
    HTTP_STATUS=0
    HTTP_TRANSIENT=0
    HTTP_ERROR=""
    : > "$MSG_TMP/resp"
    : > "$MSG_TMP/err"
    local code="" rc=0
    if [[ "${MESHDECK_HTTP_CLIENT:-}" != "python3" ]] && command -v curl >/dev/null 2>&1; then
        local tok_esc="${EP_TOKEN//\\/\\\\}"
        tok_esc="${tok_esc//\"/\\\"}"
        local -a args=(-sS --noproxy '*' -X "$method" -m "$tmo" -o "$MSG_TMP/resp" -w '%{http_code}' -H 'Accept: application/json' -K -)
        if [[ -n "$body_file" ]]; then
            args+=(-H 'Content-Type: application/json' --data-binary "@$body_file")
        fi
        code="$(printf 'header = "X-MeshDeck-Token: %s"\n' "$tok_esc" | curl "${args[@]}" "$HTTP_URL" 2>"$MSG_TMP/err")" || rc=$?
        if [[ "$code" =~ ^[0-9]{3}$ && "$code" != "000" ]]; then
            HTTP_STATUS=$((10#$code))
        fi
        if [[ "$rc" -ne 0 && "$HTTP_STATUS" -eq 0 ]]; then
            HTTP_ERROR="$(head -c 300 "$MSG_TMP/err" | tr '\r\n' '  ')"
            if [[ -z "$HTTP_ERROR" ]]; then HTTP_ERROR="curl exit $rc"; fi
        fi
    else
        code="$(MESHDECK_HTTP_TOKEN="$EP_TOKEN" python3 - "$method" "$HTTP_URL" "$body_file" "$tmo" "$MSG_TMP/resp" 2>"$MSG_TMP/err" <<'PYEOF'
import os, sys, urllib.request, urllib.error
method, url, body_path, tmo, out = sys.argv[1:6]
data = None
if body_path:
    with open(body_path, 'rb') as f:
        data = f.read()
req = urllib.request.Request(url, data=data, method=method)
req.add_header('X-MeshDeck-Token', os.environ.get('MESHDECK_HTTP_TOKEN', ''))
req.add_header('Accept', 'application/json')
if data is not None:
    req.add_header('Content-Type', 'application/json')
opener = urllib.request.build_opener(urllib.request.ProxyHandler({}))
status, body = 0, b''
try:
    with opener.open(req, timeout=float(tmo)) as resp:
        status, body = resp.status, resp.read()
except urllib.error.HTTPError as e:
    status, body = e.code, e.read()
except Exception as e:
    sys.stderr.write(str(e))
with open(out, 'wb') as f:
    f.write(body)
print(status)
PYEOF
)" || rc=$?
        if [[ "$code" =~ ^[0-9]{1,3}$ ]]; then
            HTTP_STATUS=$((10#$code))
        fi
        if [[ "$HTTP_STATUS" -eq 0 ]]; then
            HTTP_ERROR="$(head -c 300 "$MSG_TMP/err" | tr '\r\n' '  ')"
            if [[ -z "$HTTP_ERROR" ]]; then HTTP_ERROR="python3 exit $rc"; fi
        fi
    fi
    if [[ "$HTTP_STATUS" -eq 0 || "$HTTP_STATUS" -ge 500 ]]; then
        HTTP_TRANSIENT=1
    fi
}

# send / inbox: 35 s per request; a transient failure is retried once (U-07).
hub_request_retry() {
    hub_request_once "$1" "$2" "$3" "$MSG_REQUEST_TIMEOUT"
    if [[ "$HTTP_TRANSIENT" -eq 1 ]]; then
        sleep 1
        hub_request_once "$1" "$2" "$3" "$MSG_REQUEST_TIMEOUT"
    fi
}

hub_error_text() {
    if [[ "$HTTP_STATUS" -eq 0 ]]; then
        printf 'hub unreachable (%s): %s' "$HTTP_URL" "$HTTP_ERROR"
        return 0
    fi
    local code="" message="" s
    if jq -e 'type == "object"' "$MSG_TMP/resp" >/dev/null 2>&1; then
        code="$(jq -r '(.error // "") | tostring' "$MSG_TMP/resp" 2>/dev/null || true)"
        message="$(jq -r '(.message // "") | tostring' "$MSG_TMP/resp" 2>/dev/null || true)"
    fi
    s="HTTP $HTTP_STATUS"
    if [[ -n "$code" ]]; then s+=" $code"; fi
    if [[ -n "$message" ]]; then
        s+=": $message"
    elif [[ -z "$code" && -s "$MSG_TMP/resp" ]]; then
        s+=": $(head -c 200 "$MSG_TMP/resp" | tr '\r\n' '  ')"
    fi
    printf '%s' "$s"
}

hub_result_exit_code() {
    if [[ "$HTTP_STATUS" -eq 401 || "$HTTP_STATUS" -eq 403 ]]; then
        printf '4'
    elif [[ "$HTTP_STATUS" -ge 400 && "$HTTP_STATUS" -lt 500 ]]; then
        printf '1'
    else
        printf '3'
    fi
}

# GET /api/messages from $1, following more:true. $2 = limit, $3 = retry|once, $4 = per-request timeout.
# Sets FETCH_OK, FETCH_LAST_SEQ, FETCH_GAP, FETCH_MAX_SEQ; messages (JSON array) in "$MSG_TMP/all.json".
hub_fetch_all() {
    local cur="$1" limit="$2" mode="$3" tmo="$4"
    FETCH_OK=0
    FETCH_LAST_SEQ=0
    FETCH_GAP=0
    FETCH_MAX_SEQ="$cur"
    printf '[]' > "$MSG_TMP/all.json"
    local info last_seq gap more count bmax
    while true; do
        if [[ "$mode" == "once" ]]; then
            hub_request_once GET "/api/messages?since=$cur&limit=$limit" "" "$tmo"
        else
            hub_request_retry GET "/api/messages?since=$cur&limit=$limit" ""
        fi
        if [[ "$HTTP_STATUS" -lt 200 || "$HTTP_STATUS" -ge 300 ]]; then
            return 0
        fi
        if ! info="$(jq -r '
            if type == "object" then
              [ ((.lastSeq // 0) | floor), (if .gap == true then 1 else 0 end), (if .more == true then 1 else 0 end),
                ((.messages // []) | length), ([(.messages // [])[] | ((.seq // 0) | floor)] | max // 0) ] | @tsv
            else error("not an object") end' "$MSG_TMP/resp" 2>/dev/null)"; then
            HTTP_STATUS=502
            HTTP_TRANSIENT=1
            HTTP_ERROR="invalid JSON response"
            return 0
        fi
        IFS=$'\t' read -r last_seq gap more count bmax <<< "$info"
        FETCH_LAST_SEQ="$last_seq"
        if [[ "$gap" -eq 1 ]]; then FETCH_GAP=1; fi
        jq -s '.[0] + (.[1].messages // [])' "$MSG_TMP/all.json" "$MSG_TMP/resp" > "$MSG_TMP/all.next"
        mv -f "$MSG_TMP/all.next" "$MSG_TMP/all.json"
        if (( bmax < cur )); then bmax="$cur"; fi
        if (( bmax > FETCH_MAX_SEQ )); then FETCH_MAX_SEQ="$bmax"; fi
        if [[ "$more" -ne 1 || "$count" -eq 0 ]] || (( bmax <= cur )); then
            break
        fi
        cur="$bmax"
    done
    FETCH_OK=1
}

msg_cursor_path() {
    printf '%s' "$STATE_DIR/msg-cursor.json"
}

# lastSeq for the current hub; 0 when missing, broken, or written for another hub (M-9).
msg_read_cursor() {
    local hub="$1" p v
    p="$(msg_cursor_path)"
    if [[ ! -f "$p" ]]; then
        printf '0'
        return 0
    fi
    v="$(jq -r --arg h "$(to_lower "$hub")" '
        if type == "object" and (((.hubId // "") | tostring | ascii_downcase) == $h) and ((.lastSeq | type) == "number")
        then (.lastSeq | floor) else 0 end' "$p" 2>/dev/null || true)"
    if [[ "$v" =~ ^[0-9]{1,18}$ ]]; then
        printf '%s' "$((10#$v))"
    else
        printf '0'
    fi
}

# Writes a file atomically (temp file in the same folder, then mv). $3 = mode (optional, e.g. 600).
write_state_file() {
    local path="$1" content="$2" mode="${3:-}"
    local dir tmp
    dir="$(dirname "$path")"
    mkdir -p "$dir"
    tmp="$(mktemp "$dir/.$(basename "$path").XXXXXX")"
    printf '%s\n' "$content" > "$tmp"
    if [[ -n "$mode" ]]; then chmod "$mode" "$tmp"; fi
    mv -f "$tmp" "$path"
}

msg_write_cursor() {
    local hub="$1" seq="$2"
    write_state_file "$(msg_cursor_path)" "$(jq -cn --arg h "$hub" --argjson n "$seq" '{version: 1, hubId: $h, lastSeq: $n}')"
}

# Hub-side default filter (m-17): only with the admin token; a message token is already filtered by the hub.
# Reads a JSON array on stdin. $1 = 1 for --everyone.
msg_filter_visible() {
    local everyone="$1"
    if [[ "$everyone" -eq 1 || "$EP_KIND" != "admin" || -z "$EP_SELF_ID" ]]; then
        jq -c '.'
        return 0
    fi
    jq -c --arg s "$(to_lower "$EP_SELF_ID")" '
        map(select(
            (((.to // "") | tostring | ascii_downcase) == "all") or
            (((.to // "") | tostring | ascii_downcase) == $s) or
            (((.from // "") | tostring | ascii_downcase) == $s)))'
}

# m-8: drop terminal control characters (C0 except tab/newline, DEL, and UTF-8 encoded C1 such as U+009B CSI)
# so a message cannot move the cursor, recolour or retitle the terminal. Filter for text, stdin -> stdout.
strip_control_chars() {
    LC_ALL=C tr -d '\000-\010\013-\037\177' | LC_ALL=C sed 's/\xc2[\x80-\x9f]//g'
}

# Prints a JSON array (stdin): `--json` as-is, otherwise one line per message ("> " marks own messages).
msg_print_list() {
    local json="$1"
    if [[ "$json" -eq 1 ]]; then
        jq '.'
        return 0
    fi
    jq -r --arg s "$(to_lower "$EP_SELF_ID")" '
        .[] |
        (if ($s != "" and (((.from // "") | tostring | ascii_downcase) == $s)) then "> " else "" end) +
        "#\(.seq) \(.ts) \(.from) -> \(.to) [\(.kind)] " +
        ((.text // "") | tostring | split("\n")[0] | rtrimstr("\r"))' | strip_control_chars
}

msg_send() {
    msg_parse_args "kind meta meta-file text-file" "" "$@" || { msg_usage >&2; exit 1; }
    if msg_has_opt meta && msg_has_opt meta-file; then msg_usage_error "use either --meta or --meta-file, not both"; fi
    if [[ "${#MSG_POS[@]}" -lt 1 || -z "$(trim "${MSG_POS[0]}")" ]]; then msg_usage_error "missing <to>"; fi
    local to
    to="$(trim "${MSG_POS[0]}")"
    msg_tmp_init
    local text_file="$MSG_TMP/text"
    if msg_has_opt text-file; then
        if [[ "${#MSG_POS[@]}" -gt 1 ]]; then msg_usage_error "use either <text> or --text-file, not both"; fi
        local tf="${MSG_OPT[text-file]}"
        if [[ "$tf" == "-" ]]; then
            cat > "$text_file"
        elif [[ -f "$tf" ]]; then
            cat -- "$tf" > "$text_file"
        else
            msg_usage_error "file not found: $tf"
        fi
    else
        if [[ "${#MSG_POS[@]}" -lt 2 ]]; then msg_usage_error "missing <text> (or --text-file <path>)"; fi
        if [[ "${#MSG_POS[@]}" -gt 2 ]]; then msg_usage_error "too many arguments: ${MSG_POS[*]:2} (quote the text)"; fi
        printf '%s' "${MSG_POS[1]}" > "$text_file"
    fi
    if [[ ! -s "$text_file" ]]; then msg_usage_error "text is empty"; fi

    local kind="chat"
    if msg_has_opt kind; then kind="$(to_lower "$(trim "${MSG_OPT[kind]}")")"; fi
    if [[ " $MSG_KINDS " != *" $kind "* || -z "$kind" ]]; then
        msg_usage_error "invalid --kind '${MSG_OPT[kind]}' (allowed: ${MSG_KINDS// /, })"
    fi

    local meta_file=""
    if msg_has_opt meta; then
        meta_file="$MSG_TMP/meta"
        printf '%s' "${MSG_OPT[meta]}" > "$meta_file"
    elif msg_has_opt meta-file; then
        meta_file="$MSG_TMP/meta"
        local mf="${MSG_OPT[meta-file]}"
        if [[ "$mf" == "-" ]]; then
            cat > "$meta_file"
        elif [[ -f "$mf" ]]; then
            cat -- "$mf" > "$meta_file"
        else
            msg_usage_error "file not found: $mf"
        fi
    fi
    if [[ -n "$meta_file" ]]; then
        # Exactly one JSON value, and it must be an object (jq rejects unquoted keys such as {a:1}).
        if ! jq -e -s 'length == 1 and (.[0] | type) == "object"' "$meta_file" >/dev/null 2>&1; then
            if msg_has_opt meta; then
                msg_usage_error "--meta is not valid JSON (use --meta-file to avoid shell quoting issues)"
            fi
            msg_usage_error "--meta-file does not contain a JSON object: ${MSG_OPT[meta-file]}"
        fi
    fi

    msg_endpoint_or_exit
    local body="$MSG_TMP/body.json"
    if [[ -n "$meta_file" ]]; then
        jq -cn --arg to "$to" --arg kind "$kind" --rawfile text "$text_file" --slurpfile meta "$meta_file" \
            '{to: $to, kind: $kind, text: ($text | ltrimstr("\ufeff")), meta: $meta[0]}' > "$body"
    else
        jq -cn --arg to "$to" --arg kind "$kind" --rawfile text "$text_file" \
            '{to: $to, kind: $kind, text: ($text | ltrimstr("\ufeff"))}' > "$body"
    fi
    hub_request_retry POST "/api/messages" "$body"
    if [[ "$HTTP_STATUS" -ge 200 && "$HTTP_STATUS" -lt 300 ]]; then
        jq -r 'if (.message | type) == "object" then
                 "sent #\(.message.seq) \(.message.from) -> \(.message.to) [\(.message.kind)]"
               else "sent" end' "$MSG_TMP/resp" 2>/dev/null || echo "sent"
        exit 0
    fi
    msg_err "$(hub_error_text)"
    exit "$(hub_result_exit_code)"
}

msg_inbox() {
    msg_parse_args "since limit" "all everyone json" "$@" || { msg_usage >&2; exit 1; }
    if [[ "${#MSG_POS[@]}" -gt 0 ]]; then msg_usage_error "unexpected argument: ${MSG_POS[0]}"; fi
    local since="" limit=100
    if msg_has_opt since; then since="$(msg_int "${MSG_OPT[since]}" since 0 9999999999)" || { msg_usage >&2; exit 1; }; fi
    if msg_has_opt limit; then limit="$(msg_int "${MSG_OPT[limit]}" limit 1 500)" || { msg_usage >&2; exit 1; }; fi
    if msg_has_opt all && [[ -n "$since" ]]; then msg_usage_error "use either --all or --since, not both"; fi
    local everyone=0 json=0 use_cursor=0 from=0
    if msg_has_opt everyone; then everyone=1; fi
    if msg_has_opt json; then json=1; fi
    msg_tmp_init
    msg_endpoint_or_exit

    if [[ -z "$since" ]] && ! msg_has_opt all; then use_cursor=1; fi
    if [[ -n "$since" ]]; then
        from="$since"
    elif [[ "$use_cursor" -eq 1 ]]; then
        from="$(msg_read_cursor "$EP_HUB_ID")"
    fi

    hub_fetch_all "$from" "$limit" retry "$MSG_REQUEST_TIMEOUT"
    if [[ "$FETCH_OK" -eq 1 && "$use_cursor" -eq 1 ]] && (( from > 0 && FETCH_LAST_SEQ < from )); then
        # M-9: the hub's numbering went backwards; read again from 0.
        echo "WARNING: hub lastSeq ($FETCH_LAST_SEQ) is below the read position ($from); reading from 0" >&2
        from=0
        hub_fetch_all 0 "$limit" retry "$MSG_REQUEST_TIMEOUT"
    fi
    if [[ "$FETCH_OK" -ne 1 ]]; then
        msg_err "$(hub_error_text)"
        exit "$(hub_result_exit_code)"
    fi
    if [[ "$FETCH_GAP" -eq 1 ]]; then
        echo "WARNING: some older messages were rotated out on the hub (gap)" >&2
    fi
    msg_filter_visible "$everyone" < "$MSG_TMP/all.json" | msg_print_list "$json"
    if [[ "$use_cursor" -eq 1 ]]; then
        # m-17: the read position advances to the largest seq before filtering.
        msg_write_cursor "$EP_HUB_ID" "$FETCH_MAX_SEQ"
    fi
    exit 0
}

msg_wait() {
    msg_parse_args "since timeout poll-sec" "everyone json" "$@" || { msg_usage >&2; exit 1; }
    if [[ "${#MSG_POS[@]}" -gt 0 ]]; then msg_usage_error "unexpected argument: ${MSG_POS[0]}"; fi
    local since="" timeout_sec=120 poll_sec=2
    if msg_has_opt since; then since="$(msg_int "${MSG_OPT[since]}" since 0 9999999999)" || { msg_usage >&2; exit 1; }; fi
    if msg_has_opt timeout; then timeout_sec="$(msg_int "${MSG_OPT[timeout]}" timeout 1 86400)" || { msg_usage >&2; exit 1; }; fi
    if msg_has_opt poll-sec; then poll_sec="$(msg_int "${MSG_OPT[poll-sec]}" poll-sec 1 60)" || { msg_usage >&2; exit 1; }; fi
    local everyone=0 json=0
    if msg_has_opt everyone; then everyone=1; fi
    if msg_has_opt json; then json=1; fi
    msg_tmp_init
    msg_endpoint_or_exit

    local cursor base use_cursor=0
    cursor="$(msg_read_cursor "$EP_HUB_ID")"
    if [[ -z "$since" ]]; then
        use_cursor=1
        base="$cursor"
    else
        base="$since"
    fi
    local deadline now remain tmo got_response=0 had_error=0
    deadline=$(( $(date +%s) + timeout_sec ))
    while true; do
        now="$(date +%s)"
        remain=$(( deadline - now ))
        if (( remain <= 0 )); then break; fi
        tmo="$MSG_REQUEST_TIMEOUT"
        if (( remain < tmo )); then tmo="$remain"; fi
        hub_fetch_all "$base" 100 once "$tmo"
        if [[ "$FETCH_OK" -eq 1 ]]; then
            got_response=1
            if [[ "$use_cursor" -eq 1 ]] && (( base > 0 && FETCH_LAST_SEQ < base )); then
                # M-9: numbering went backwards on the hub; read again from 0.
                echo "WARNING: hub lastSeq ($FETCH_LAST_SEQ) is below the read position ($base); reading from 0" >&2
                base=0
                cursor=0
                continue
            fi
            msg_filter_visible "$everyone" < "$MSG_TMP/all.json" |
                jq -c --arg s "$(to_lower "$EP_SELF_ID")" 'map(select(((.from // "") | tostring | ascii_downcase) != $s))' \
                > "$MSG_TMP/fresh.json"
            if [[ "$(jq 'length' "$MSG_TMP/fresh.json")" -gt 0 ]]; then
                msg_print_list "$json" < "$MSG_TMP/fresh.json"
                if [[ "$use_cursor" -eq 1 ]] || (( base <= cursor )); then
                    if (( FETCH_MAX_SEQ > cursor )); then msg_write_cursor "$EP_HUB_ID" "$FETCH_MAX_SEQ"; fi
                fi
                exit 0
            fi
            if (( FETCH_MAX_SEQ > base )); then base="$FETCH_MAX_SEQ"; fi
        else
            if [[ "$HTTP_TRANSIENT" -ne 1 ]]; then
                msg_err "$(hub_error_text)"
                exit "$(hub_result_exit_code)"
            fi
            had_error=1
            HTTP_LAST_ERROR="$(hub_error_text)"
        fi
        now="$(date +%s)"
        remain=$(( deadline - now ))
        if (( remain <= 0 )); then break; fi
        if (( remain < poll_sec )); then sleep "$remain"; else sleep "$poll_sec"; fi
    done
    if [[ "$got_response" -eq 0 ]]; then
        if [[ "$had_error" -eq 1 ]]; then
            msg_err "$HTTP_LAST_ERROR"
        else
            msg_err "hub unreachable: $EP_BASE_URL"
        fi
        exit 3
    fi
    exit 2
}

msg_login() {
    msg_parse_args "host-id" "" "$@" || { msg_usage >&2; exit 1; }
    if [[ "${#MSG_POS[@]}" -ne 2 ]]; then msg_usage_error "usage: pc msg login <hubUrl> <msgToken> [--host-id <id>]"; fi
    local url token host_id=""
    url="$(trim "${MSG_POS[0]}")"
    token="$(trim "${MSG_POS[1]}")"
    local url_re='^http://[][A-Za-z0-9.:-]+/?$'
    local tok_re='^msg_[A-Za-z0-9_-]{43}$'
    if [[ ! "$url" =~ $url_re ]]; then msg_usage_error "invalid hub URL: $url (expected http://<host>[:<port>])"; fi
    if [[ ! "$token" =~ $tok_re ]]; then msg_usage_error "invalid message token (expected msg_ followed by 43 base64url characters)"; fi
    if msg_has_opt host-id; then
        host_id="$(trim "${MSG_OPT[host-id]}")"
        if [[ ! "$host_id" =~ ^[a-z0-9][a-z0-9-]{1,31}$ ]]; then msg_usage_error "invalid --host-id: $host_id"; fi
    fi
    local hp="${url#http://}" host_part port=80 rest
    hp="${hp%/}"
    if [[ "$hp" == \[* ]]; then
        if [[ ! "$hp" =~ ^\[([^][]+)\](:([0-9]{1,5}))?$ ]]; then msg_usage_error "invalid hub URL: $url"; fi
        host_part="${BASH_REMATCH[1]}"
        rest="${BASH_REMATCH[3]}"
        if [[ -n "$rest" ]]; then port="$((10#$rest))"; fi
    else
        if [[ "$hp" == *[][]* ]]; then msg_usage_error "invalid hub URL: $url"; fi
        if [[ "$hp" =~ ^([^:]+)(:([0-9]{1,5}))?$ ]]; then
            host_part="${BASH_REMATCH[1]}"
            rest="${BASH_REMATCH[3]}"
            if [[ -n "$rest" ]]; then port="$((10#$rest))"; fi
        else
            msg_usage_error "invalid hub URL: $url"
        fi
    fi
    if [[ -z "$host_part" ]]; then msg_usage_error "invalid hub URL: $url"; fi
    if (( port < 1 || port > 65535 )); then msg_usage_error "invalid port in hub URL: $url"; fi
    if ! command -v jq >/dev/null 2>&1; then
        msg_err "jq is required but not installed."
        exit 1
    fi
    if [[ -z "$host_id" ]]; then
        host_id="$(resolve_self_host_id "")"
    fi
    local link="$STATE_DIR/hub-link.json" content
    content="$(jq -n --arg hostId "$host_id" --arg lan "$host_part" --argjson port "$port" --arg tok "$token" \
        --arg at "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
        '{version: 1, hostId: $hostId, hubId: "", hubLan: $lan, hubTailscale: "", dashboardPort: $port, msgToken: $tok, issuedAt: $at}')"
    # 0600: the file holds the message token.
    if ! (umask 077 && write_state_file "$link" "$content" 600); then
        msg_err "failed to write $link"
        exit 1
    fi
    echo "saved $link (hub $(hub_base_url "$host_part" "$port"), hostId ${host_id:-(unknown; pass --host-id <id>)})"
    exit 0
}

msg_whoami() {
    if [[ $# -gt 0 ]]; then msg_usage_error "unexpected argument: $1"; fi
    if ! command -v jq >/dev/null 2>&1; then
        msg_err "jq is required but not installed."
        exit 1
    fi
    resolve_hub_endpoint ""
    local kind="$EP_KIND"
    if [[ -z "$EP_TOKEN" ]]; then kind="(none)"; fi
    echo "self:   ${EP_SELF_ID:-(unknown)}"
    echo "hub:    ${EP_HUB_ID:-(unknown)}"
    echo "url:    ${EP_BASE_URL:-(unknown)}"
    echo "token:  $kind"
    echo "source: ${EP_SOURCE:-(unknown)}"
    if [[ "$EP_EXIT" -ne 0 ]]; then
        msg_err "$EP_ERROR"
        exit "$EP_EXIT"
    fi
    exit 0
}

cmd_msg() {
    if [[ $# -lt 1 ]]; then
        msg_usage_error "missing subcommand"
    fi
    local sub
    sub="$(to_lower "$1")"
    shift
    case "$sub" in
        send)   msg_require_tools; msg_send "$@" ;;
        inbox)  msg_require_tools; msg_inbox "$@" ;;
        wait)   msg_require_tools; msg_wait "$@" ;;
        login)  msg_login "$@" ;;
        whoami) msg_whoami "$@" ;;
        help|-h|--help) msg_usage; exit 0 ;;
        *) msg_usage_error "unknown msg subcommand: $sub" ;;
    esac
}

cmd_wake() {
    require_jq
    if [[ $# -ne 1 || "$1" == -* ]]; then
        echo "Usage: pc wake <host>" >&2
        exit 1
    fi
    local target="$1"
    local host_id mac lan
    host_id="$(lookup_host_id "$target")"
    mac="$(get_host_field "$host_id" "mac")"
    lan="$(get_host_field "$host_id" "lan")"
    if [[ -z "$mac" ]]; then
        echo "ERROR: No MAC address configured for host: $host_id" >&2
        exit 1
    fi
    if command -v python3 >/dev/null 2>&1; then
        python3 - "$mac" "$lan" "$host_id" <<'PYEOF'
import re, socket, sys
mac, lan, host_id = sys.argv[1], sys.argv[2], sys.argv[3]
hex_mac = re.sub(r'[^0-9A-Fa-f]', '', mac)
if len(hex_mac) != 12:
    sys.stderr.write(f"ERROR: Invalid MAC address for {host_id}: {mac}\n")
    sys.exit(1)
pkt = b'\xff' * 6 + bytes.fromhex(hex_mac) * 16
targets = ['255.255.255.255']
m = re.match(r'^(\d+\.\d+\.\d+)\.\d+$', lan)
if m:
    targets.append(m.group(1) + '.255')
sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
sock.setsockopt(socket.SOL_SOCKET, socket.SO_BROADCAST, 1)
for t in targets:
    sock.sendto(pkt, (t, 9))
    print(f"Sent Wake-on-LAN packet for {host_id} ({mac}) -> {t}:9")
sock.close()
PYEOF
    elif command -v wakeonlan >/dev/null 2>&1; then
        wakeonlan "$mac"
    else
        echo "ERROR: Neither python3 nor wakeonlan is installed." >&2
        exit 1
    fi
}

main() {
    local command="${1:-help}"
    if [[ $# -gt 0 ]]; then shift; fi

    case "$command" in
        status) cmd_status "$@" ;;
        sh)     cmd_sh "$@" ;;
        push)   cmd_push "$@" ;;
        pull)   cmd_pull "$@" ;;
        agent)  cmd_agent "$@" ;;
        gui)    cmd_gui "$@" ;;
        gui-pw) cmd_gui_pw "$@" ;;
        msg)    cmd_msg "$@" ;;
        doctor) cmd_doctor "$@" ;;
        wake)   cmd_wake "$@" ;;
        help|-h|--help) print_help ;;
        *)
            echo "ERROR: Unknown command: $command" >&2
            print_help >&2
            exit 1
            ;;
    esac
}

# Run only when executed (sourcing the file loads the functions, e.g. for unit checks).
if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
    main "$@"
fi
