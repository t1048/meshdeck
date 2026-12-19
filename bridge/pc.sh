#!/usr/bin/env bash
set -euo pipefail

# PC Bridge CLI for Linux nodes (mirrors pc.ps1)

SCRIPT_PATH="$(readlink -f "$0")"
BRIDGE_ROOT="$(dirname "$SCRIPT_PATH")"
HOSTS_JSON="$BRIDGE_ROOT/config/hosts.json"

print_help() {
    cat <<'EOF'
PC Bridge CLI (pc.sh)

Usage:
  pc status
  pc sh <host> [-- <cmd...>]
  pc push <local> <host>:<remote>
  pc pull <host>:<remote> <local>
  pc agent <host> --engine <agy|claude|cursor> --prompt <text> [--cwd <path>] [--allow-write]
  pc gui <host> [--force]
  pc doctor [host]
  pc wake <host>
  pc help

Examples:
  pc status
  pc sh new-pc -- hostname
  pc push ./notes.txt new-pc:C:\Temp\notes.txt
  pc pull new-pc:C:\Temp\notes.txt ./notes.txt
  pc agent new-pc --engine claude --prompt "Summarize git status"
  pc gui new-pc
  pc wake new-pc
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

cmd_gui() {
    require_jq
    if [[ $# -lt 1 ]]; then
        echo "Usage: pc gui <host> [--force]" >&2
        exit 1
    fi
    local target="$1"
    local force=0
    shift
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --force|-Force) force=1 ;;
        esac
        shift
    done
    local info alias addr transport reachable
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
    nohup rustdesk --connect "$addr" >/dev/null 2>&1 &
    echo "Launched RustDesk -> $addr"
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
    doctor) cmd_doctor "$@" ;;
    wake)   cmd_wake "$@" ;;
    help|-h|--help) print_help ;;
    *)
        echo "ERROR: Unknown command: $COMMAND" >&2
        print_help >&2
        exit 1
        ;;
esac
