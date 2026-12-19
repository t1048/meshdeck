#!/usr/bin/env bash
set -euo pipefail

# MeshDeck CLI for Linux nodes (mirrors pc.ps1)

SCRIPT_PATH="$(readlink -f "$0")"
BRIDGE_ROOT="$(dirname "$SCRIPT_PATH")"
HOSTS_JSON="$BRIDGE_ROOT/config/hosts.json"
RUSTDESK_PW_STORE="$BRIDGE_ROOT/state/rustdesk-passwords.json"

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
  pc doctor [host]
  pc wake <host>
  pc help

Examples:
  pc status
  pc sh hub-pc -- hostname
  pc push ./notes.txt hub-pc:C:\Temp\notes.txt
  pc pull hub-pc:C:\Temp\notes.txt ./notes.txt
  pc agent hub-pc --engine claude --prompt "Summarize git status"
  pc gui hub-pc
  pc gui-pw setup hub-pc
  pc gui-pw list
  pc wake hub-pc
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

tcp_reachable() {
    local addr="$1"
    local port="${2:-22}"
    if [[ -z "$addr" ]]; then
        return 1
    fi
    if timeout 2 bash -c "exec 3<>/dev/tcp/${addr}/${port}" 2>/dev/null; then
        return 0
    fi
    return 1
}

# Prints "<alias>|<address>|<transport>|<reachable>"
resolve_host() {
    local target="$1"
    local host_id
    host_id="$(lookup_host_id "$target")"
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

is_self_host() {
    local host_id="$1"
    local hname local_hname
    hname="$(get_host_field "$host_id" "hostname" | tr '[:upper:]' '[:lower:]')"
    local_hname="$(hostname | tr '[:upper:]' '[:lower:]')"
    [[ -n "$hname" && "$hname" == "$local_hname" ]]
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
    require_jq
    local local_hname
    local_hname="$(hostname)"
    echo "=== Bridge Hosts (local: $local_hname) ==="
    while IFS= read -r host_id; do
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

get_remote_stats_linux() {
    local alias="$1"
    local rpath="$2"
    local rpath_b64
    rpath_b64="$(printf '%s' "$rpath" | base64 | tr -d '\n')"
    ssh -o BatchMode=yes "$alias" "p=\$(printf '%s' '$rpath_b64' | base64 -d); \
if [ ! -e \"\$p\" ]; then echo MISSING; exit 2; fi; \
if [ -d \"\$p\" ]; then \
  c=\$(find \"\$p\" -type f | wc -l | tr -d ' '); \
  b=\$(find \"\$p\" -type f -exec stat -c %s {} + 2>/dev/null | awk '{s+=\$1} END {print s+0}'); \
  printf '{\"kind\":\"dir\",\"count\":%s,\"bytes\":%s,\"sha256\":\"\"}\n' \"\$c\" \"\$b\"; \
else \
  b=\$(stat -c %s \"\$p\"); \
  h=\$(sha256sum \"\$p\" | awk '{print \$1}'); \
  printf '{\"kind\":\"file\",\"count\":1,\"bytes\":%s,\"sha256\":\"%s\"}\n' \"\$b\" \"\$h\"; \
fi"
}

get_remote_stats_windows() {
    local alias="$1"
    local rpath="$2"
    local rpath_b64 ps enc
    rpath_b64="$(printf '%s' "$rpath" | base64 | tr -d '\n')"
    ps="\$p = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String('$rpath_b64')); if (-not (Test-Path -LiteralPath \$p)) { Write-Output 'MISSING'; exit 2 }; \$it = Get-Item -LiteralPath \$p -Force; if (\$it.PSIsContainer) { \$files = @(Get-ChildItem -LiteralPath \$p -Recurse -File -Force -ErrorAction SilentlyContinue); \$sum = 0L; foreach (\$f in \$files) { \$sum += [int64]\$f.Length }; [PSCustomObject]@{ kind='dir'; count=\$files.Count; bytes=\$sum; sha256='' } | ConvertTo-Json -Compress } else { \$h = (Get-FileHash -LiteralPath \$p -Algorithm SHA256).Hash.ToLowerInvariant(); [PSCustomObject]@{ kind='file'; count=1; bytes=[int64]\$it.Length; sha256=\$h } | ConvertTo-Json -Compress }"
    enc="$(printf '%s' "$ps" | iconv -f UTF-8 -t UTF-16LE | base64 | tr -d '\n')"
    ssh -o BatchMode=yes "$alias" "powershell -NoProfile -NonInteractive -ExecutionPolicy Bypass -EncodedCommand $enc" | grep -E '^\s*\{' | tail -n 1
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
            local rpath_b64
            rpath_b64="$(printf '%s' "$rpath" | base64 | tr -d '\n')"
            ssh -o BatchMode=yes "$alias" "mkdir -p \"\$(printf '%s' '$rpath_b64' | base64 -d)\""
            tar -cf - -C "$local_path" . | ssh -o BatchMode=yes "$alias" "tar -xf - -C \"$rpath\""
            rstats="$(get_remote_stats_linux "$alias" "$rpath")"
        else
            local rpath_b64 ps enc
            rpath_b64="$(printf '%s' "$rpath" | base64 | tr -d '\n')"
            ps="\$p=[Text.Encoding]::UTF8.GetString([Convert]::FromBase64String('$rpath_b64')); if(-not(Test-Path -LiteralPath \$p)){ New-Item -ItemType Directory -Path \$p -Force | Out-Null }"
            enc="$(printf '%s' "$ps" | iconv -f UTF-8 -t UTF-16LE | base64 | tr -d '\n')"
            ssh -o BatchMode=yes "$alias" "powershell -NoProfile -NonInteractive -ExecutionPolicy Bypass -EncodedCommand $enc" >/dev/null
            tar -cf - -C "$local_path" . | ssh -o BatchMode=yes "$alias" "tar.exe -xf - -C \"$rpath\""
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
            ssh -o BatchMode=yes "$alias" "mkdir -p \"$remote_parent\""
            tar -cf - -C "$local_dir" "$local_leaf" | ssh -o BatchMode=yes "$alias" "tar -xf - -C \"$remote_parent\""
            if [[ "$local_leaf" != "$remote_leaf" ]]; then
                ssh -o BatchMode=yes "$alias" "mv -f \"$remote_parent/$local_leaf\" \"$rpath\""
            fi
            rstats="$(get_remote_stats_linux "$alias" "$rpath")"
        else
            local rpath_b64 ps enc
            rpath_b64="$(printf '%s' "$rpath" | base64 | tr -d '\n')"
            remote_parent="$(printf '%s' "$rpath" | sed 's|[/\\][^/\\]*$||')"
            remote_leaf="$(printf '%s' "$rpath" | sed 's|.*[/\\]||')"
            if [[ -z "$remote_parent" ]]; then remote_parent="."; fi
            ps="\$d=[Text.Encoding]::UTF8.GetString([Convert]::FromBase64String('$rpath_b64')); \$p=Split-Path -Parent \$d; if(\$p -and -not(Test-Path -LiteralPath \$p)){ New-Item -ItemType Directory -Path \$p -Force | Out-Null }"
            enc="$(printf '%s' "$ps" | iconv -f UTF-8 -t UTF-16LE | base64 | tr -d '\n')"
            ssh -o BatchMode=yes "$alias" "powershell -NoProfile -NonInteractive -ExecutionPolicy Bypass -EncodedCommand $enc" >/dev/null
            tar -cf - -C "$local_dir" "$local_leaf" | ssh -o BatchMode=yes "$alias" "tar.exe -xf - -C \"$remote_parent\""
            if [[ "$local_leaf" != "$remote_leaf" ]]; then
                ps="\$src=Join-Path (Split-Path -Parent ([Text.Encoding]::UTF8.GetString([Convert]::FromBase64String('$rpath_b64')))) '$local_leaf'; \$dst=[Text.Encoding]::UTF8.GetString([Convert]::FromBase64String('$rpath_b64')); Move-Item -LiteralPath \$src -Destination \$dst -Force"
                enc="$(printf '%s' "$ps" | iconv -f UTF-8 -t UTF-16LE | base64 | tr -d '\n')"
                ssh -o BatchMode=yes "$alias" "powershell -NoProfile -NonInteractive -ExecutionPolicy Bypass -EncodedCommand $enc" >/dev/null
            fi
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
        rstats="$(get_remote_stats_linux "$alias" "$rpath")"
    else
        rstats="$(get_remote_stats_windows "$alias" "$rpath")"
    fi
    if [[ -z "$rstats" || "$rstats" == "MISSING" ]]; then
        echo "ERROR: Remote path not found: $rpath" >&2
        exit 1
    fi

    local rkind
    rkind="$(printf '%s' "$rstats" | jq -r '.kind')"
    if [[ "$rkind" == "dir" ]]; then
        mkdir -p "$local_path"
        local tar_cmd="tar.exe"
        if [[ "$rplat" == "linux" ]]; then tar_cmd="tar"; fi
        ssh -o BatchMode=yes "$alias" "$tar_cmd -cf - -C \"$rpath\" ." | tar -xf - -C "$local_path"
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
        local remote_parent remote_leaf extract_dir final_file tar_cmd
        if [[ "$rplat" == "linux" ]]; then
            remote_parent="$(dirname "$rpath")"
            remote_leaf="$(basename "$rpath")"
            tar_cmd="tar"
        else
            remote_parent="$(printf '%s' "$rpath" | sed 's|[/\\][^/\\]*$||')"
            remote_leaf="$(printf '%s' "$rpath" | sed 's|.*[/\\]||')"
            if [[ -z "$remote_parent" ]]; then remote_parent="."; fi
            tar_cmd="tar.exe"
        fi

        if [[ -d "$local_path" ]]; then
            extract_dir="$local_path"
            final_file="$local_path/$remote_leaf"
        else
            extract_dir="$(dirname "$local_path")"
            mkdir -p "$extract_dir"
            final_file="$local_path"
        fi

        ssh -o BatchMode=yes "$alias" "$tar_cmd -cf - -C \"$remote_parent\" \"$remote_leaf\"" | tar -xf - -C "$extract_dir"
        if [[ "$extract_dir/$remote_leaf" != "$final_file" ]]; then
            mv -f "$extract_dir/$remote_leaf" "$final_file"
        fi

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

    local prompt_b64 cwd_b64 exit_code=0
    prompt_b64="$(printf '%s' "$prompt" | base64 | tr -d '\n')"
    cwd_b64="$(printf '%s' "$cwd" | base64 | tr -d '\n')"

    if is_self_host "$host_id"; then
        if [[ -n "$cwd" ]]; then cd "$cwd"; fi
        set +e
        case "$engine" in
            agy)
                agy -p "$prompt" > "$run_dir/stdout.json" 2> "$run_dir/stderr.log"
                exit_code=$? ;;
            claude)
                if [[ "$allow_write" -eq 1 ]]; then
                    claude -p "$prompt" --dangerously-skip-permissions > "$run_dir/stdout.json" 2> "$run_dir/stderr.log"
                else
                    claude -p "$prompt" > "$run_dir/stdout.json" 2> "$run_dir/stderr.log"
                fi
                exit_code=$? ;;
            cursor)
                cursor-agent -p "$prompt" > "$run_dir/stdout.json" 2> "$run_dir/stderr.log"
                exit_code=$? ;;
            *)
                echo "ERROR: Unsupported engine: $engine (use agy|claude|cursor)" >&2
                exit 1 ;;
        esac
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
            local bin_cmd extra_flags=""
            case "$engine" in
                agy)    bin_cmd="agy" ;;
                claude) bin_cmd="claude"
                        if [[ "$allow_write" -eq 1 ]]; then extra_flags=" --dangerously-skip-permissions"; fi ;;
                cursor) bin_cmd="cursor-agent" ;;
                *)
                    echo "ERROR: Unsupported engine: $engine (use agy|claude|cursor)" >&2
                    exit 1 ;;
            esac
            ssh -o BatchMode=yes "$alias" "p=\$(printf '%s' '$prompt_b64' | base64 -d); d=\$(printf '%s' '$cwd_b64' | base64 -d); if [ -n \"\$d\" ]; then cd \"\$d\"; fi; $bin_cmd -p \"\$p\"$extra_flags" \
                > "$run_dir/stdout.json" 2> "$run_dir/stderr.log"
            exit_code=$?
        else
            local ps_bin ps_flags="" ps enc
            case "$engine" in
                agy)    ps_bin="agy" ;;
                claude) ps_bin="claude"
                        if [[ "$allow_write" -eq 1 ]]; then ps_flags=" --dangerously-skip-permissions"; fi ;;
                cursor) ps_bin="cursor-agent" ;;
                *)
                    echo "ERROR: Unsupported engine: $engine (use agy|claude|cursor)" >&2
                    exit 1 ;;
            esac
            ps="\$p=[Text.Encoding]::UTF8.GetString([Convert]::FromBase64String('$prompt_b64')); \$d=[Text.Encoding]::UTF8.GetString([Convert]::FromBase64String('$cwd_b64')); if(\$d){ Set-Location -LiteralPath \$d }; & $ps_bin -p \$p$ps_flags"
            enc="$(printf '%s' "$ps" | iconv -f UTF-8 -t UTF-16LE | base64 | tr -d '\n')"
            ssh -o BatchMode=yes "$alias" "powershell -NoProfile -NonInteractive -ExecutionPolicy Bypass -EncodedCommand $enc" \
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

get_local_host_id() {
    local local_hname found
    local_hname="$(hostname | tr '[:upper:]' '[:lower:]')"
    found="$(jq -r --arg h "$local_hname" '
        .hosts | to_entries[] |
        select(((.value.hostname // "") | ascii_downcase) == $h) |
        .key
    ' "$HOSTS_JSON" 2>/dev/null | head -n 1 || true)"
    if [[ -n "$found" ]]; then
        normalize_rustdesk_host_id "$found"
    else
        normalize_rustdesk_host_id "$local_hname"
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
                if ! printf '%s\n' "$pw" | sudo -n /usr/local/bin/pc-bridge-set-rustdesk-pw "$cur_user"; then
                    echo "ERROR: Failed to configure local RustDesk password via /usr/local/bin/pc-bridge-set-rustdesk-pw." >&2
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
                    local ruser remote_cmd
                    ruser="$(get_host_field "$host_id" "user")"
                    if [[ -n "$ruser" ]]; then
                        local ruser_q
                        ruser_q="$(printf "'%s'" "${ruser//\'/\'\\\'\'}")"
                        remote_cmd="sudo -n /usr/local/bin/pc-bridge-set-rustdesk-pw $ruser_q"
                    else
                        remote_cmd='sudo -n /usr/local/bin/pc-bridge-set-rustdesk-pw "$(id -un)"'
                    fi
                    if ! printf '%s\n' "$pw" | ssh -o BatchMode=yes -o ConnectTimeout=8 "$alias" "$remote_cmd"; then
                        echo "ERROR: Failed to configure RustDesk password on Linux peer '$host_id'." >&2
                        echo "If the helper wrapper or sudoers rule is missing, run on peer:" >&2
                        echo "  bash ~/PCsetup/setup/install-bridge.sh --repair-rustdesk --allow-bridge-sudo" >&2
                        echo "  (legacy layout: ~/PCsetup/bridge/setup/install-bridge.sh)" >&2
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

cmd_doctor() {
    local fail=0
    echo "=== Local RustDesk / Bridge Checks ==="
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
    if [[ $# -ge 1 && -n "$1" ]]; then
        require_jq
        local info alias addr transport reachable
        info="$(resolve_host "$1")"
        IFS='|' read -r alias addr transport reachable <<< "$info"
        echo "=== Peer Check ($1 -> ${addr:-unknown}) ==="
        if [[ -n "$addr" ]] && check_tcp_21118 "$addr"; then
            echo "[PASS] Peer RustDesk TCP 21118 reachable ($addr:21118)"
        else
            echo "[FAIL] Peer RustDesk TCP 21118 unreachable (${addr:-unknown}:21118)"
            fail=1
        fi
    fi
    exit "$fail"
}

cmd_wake() {
    require_jq
    if [[ $# -lt 1 ]]; then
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

COMMAND="${1:-help}"
if [[ $# -gt 0 ]]; then shift; fi

case "$COMMAND" in
    status) cmd_status "$@" ;;
    sh)     cmd_sh "$@" ;;
    push)   cmd_push "$@" ;;
    pull)   cmd_pull "$@" ;;
    agent)  cmd_agent "$@" ;;
    gui)    cmd_gui "$@" ;;
    gui-pw) cmd_gui_pw "$@" ;;
    doctor) cmd_doctor "$@" ;;
    wake)   cmd_wake "$@" ;;
    help|-h|--help) print_help ;;
    *)
        echo "ERROR: Unknown command: $COMMAND" >&2
        print_help >&2
        exit 1
        ;;
esac
