#!/usr/bin/env bash
set -euo pipefail

# PC Bridge Installer for Linux Mint (Xfce) / Ubuntu / Debian
# Usage:
#   ./install-bridge.sh [--peer-pubkey <path>] [--install-tailscale] [--skip-packages] [--lockdown-ssh] [--enable-ufw] [--no-sleep] [--allow-bridge-sudo] [--repair-rustdesk] [--rustdesk-password <pw>] [--hub-url <url>] [--report-only]

PEER_PUBKEY=""
INSTALL_TAILSCALE=0
SKIP_PACKAGES=0
LOCKDOWN_SSH=0
ENABLE_UFW=0
NO_SLEEP=0
ALLOW_BRIDGE_SUDO=0
REPAIR_RUSTDESK=0
RUSTDESK_PASSWORD="${PC_BRIDGE_RUSTDESK_PASSWORD:-}"
HUB_URL=""
REPORT_ONLY=0

print_help() {
    cat <<'EOF'
PC Bridge Installer (Linux Mint / Ubuntu / Debian)

Usage:
  install-bridge.sh [options]

Options:
  --peer-pubkey <path>      Append peer SSH public key to ~/.ssh/authorized_keys
  --install-tailscale       Install Tailscale (not installed by default; LAN-only hub mode)
  --skip-packages           Skip optional package installation (RustDesk and Tailscale)
  --lockdown-ssh            Set PasswordAuthentication no in 99-pc-bridge.conf
  --enable-ufw              Add LAN/Tailscale allow rules and enable ufw
  --no-sleep                Disable sleep/suspend and lid-close suspend on AC power (battery settings untouched)
  --allow-bridge-sudo       Install narrow NOPASSWD sudoers rules (/etc/sudoers.d/99-pc-bridge) for bridge maintenance
  --repair-rustdesk         Only repair RustDesk Direct IP (root+user RustDesk2.toml), UFW ports, restart, and verify TCP 21118
  --rustdesk-password <pw>  Set RustDesk permanent password (12-64 ASCII alphanumeric; env: PC_BRIDGE_RUSTDESK_PASSWORD)
  --hub-url <url>           Hub dashboard base URL (e.g. http://192.0.2.10:8766); auto-POST node info to /api/enroll
  --report-only             Skip Steps 1-9 and only collect/print node info (and POST to --hub-url if provided)
  -h, --help                Show this help message
EOF
}

while [[ $# -gt 0 ]]; do
    case "$1" in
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

SCRIPT_PATH="$(readlink -f "$0")"
SCRIPT_DIR="$(dirname "$SCRIPT_PATH")"
BRIDGE_ROOT="$(dirname "$SCRIPT_DIR")"
HOSTS_JSON="$BRIDGE_ROOT/config/hosts.json"

log_step() { printf '\n==> %s\n' "$1"; }
log_ok()   { printf '  [OK]   %s\n' "$1"; }
log_info() { printf '  [INFO] %s\n' "$1"; }
log_warn() { printf '  [WARN] %s\n' "$1"; }

echo "PC Bridge Installer (Linux)"
echo "BridgeRoot: $BRIDGE_ROOT"

SSH_DIR="$HOME/.ssh"
KEY_PATH="$SSH_DIR/id_ed25519_bridge"
PUB_KEY_PATH="$KEY_PATH.pub"
LOCAL_HOSTNAME="$(hostname)"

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
        local cidr
        for cidr in 192.168.0.0/16 10.0.0.0/8 172.16.0.0/12 100.64.0.0/10; do
            sudo ufw allow from "$cidr" to any port 22 proto tcp comment "PC Bridge SSH" >/dev/null
            sudo ufw allow from "$cidr" to any port 21118 proto tcp comment "PC Bridge RustDesk Direct TCP" >/dev/null
            sudo ufw allow from "$cidr" to any port 21118 proto udp comment "PC Bridge RustDesk Direct UDP" >/dev/null
            sudo ufw allow from "$cidr" to any port 21119 proto udp comment "PC Bridge RustDesk Discovery UDP" >/dev/null
        done
        log_ok "Configured UFW allow rules for 22/tcp, 21118/tcp, 21118/udp, 21119/udp (LAN + Tailscale)."
        if [[ "$ENABLE_UFW" -eq 1 && "$ufw_active" -eq 0 ]]; then
            sudo ufw --force enable >/dev/null
            log_ok "Enabled UFW (--enable-ufw)."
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
    local wrapper_path="/usr/local/bin/pc-bridge-set-rustdesk-pw"
    local tmp_wrapper
    tmp_wrapper="$(mktemp /tmp/pc-bridge-set-rustdesk-pw.XXXXXX)"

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

    local sudoers_file="/etc/sudoers.d/99-pc-bridge"
    local tmp_sudoers
    tmp_sudoers="$(mktemp /tmp/99-pc-bridge-sudoers.XXXXXX)"

    cat > "$tmp_sudoers" <<EOF
# Managed by PC Bridge install-bridge.sh (--allow-bridge-sudo)
# Narrow NOPASSWD rules for bridge maintenance only.
Defaults:${target_user} !requiretty
${target_user} ALL=(root) NOPASSWD: /usr/bin/systemctl start rustdesk, /usr/bin/systemctl stop rustdesk, /usr/bin/systemctl restart rustdesk, /usr/bin/systemctl enable --now rustdesk, /usr/bin/systemctl reload ssh, /usr/bin/systemctl reload sshd, /usr/bin/systemctl reload systemd-logind, /usr/sbin/ufw status, /usr/sbin/ufw status verbose, /usr/sbin/sshd -t, /usr/local/bin/pc-bridge-set-rustdesk-pw, /usr/local/bin/pc-bridge-set-rustdesk-pw *
EOF

    if command -v visudo >/dev/null 2>&1; then
        if ! sudo visudo -cf "$tmp_sudoers" >/dev/null; then
            echo "ERROR: Generated sudoers file failed visudo -cf validation! Aborting." >&2
            rm -f "$tmp_sudoers"
            return 1
        fi
    fi

    sudo install -m 440 -o root -g root "$tmp_sudoers" "$sudoers_file"
    rm -f "$tmp_sudoers"
    log_ok "Installed narrow NOPASSWD sudoers rules at $sudoers_file for $target_user."
}

if [[ "$REPAIR_RUSTDESK" -eq 1 ]]; then
    log_step "Repair mode: RustDesk Direct IP + UFW + verification"
    configure_and_verify_rustdesk 1
    configure_ufw_rules
    if [[ "$ALLOW_BRIDGE_SUDO" -eq 1 ]]; then
        log_step "Installing narrow bridge sudoers rules (--allow-bridge-sudo)"
        install_bridge_sudoers
    fi
    exit 0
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
        RD_JSON="$(curl -fsSL -H 'User-Agent: PC-Bridge-Installer' https://api.github.com/repos/rustdesk/rustdesk/releases/latest 2>/dev/null || true)"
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
# Step 3: Write and validate /etc/ssh/sshd_config.d/99-pc-bridge.conf
# ---------------------------------------------------------------------------
log_step "Step 3: Configuring OpenSSH server drop-in"
SSHD_DROPIN_DIR="/etc/ssh/sshd_config.d"
SSHD_DROPIN="$SSHD_DROPIN_DIR/99-pc-bridge.conf"
SSHD_BACKUP=""

sudo mkdir -p "$SSHD_DROPIN_DIR"
if sudo test -f "$SSHD_DROPIN"; then
    SSHD_BACKUP="$(mktemp /tmp/99-pc-bridge.conf.XXXXXX)"
    sudo cp "$SSHD_DROPIN" "$SSHD_BACKUP"
fi

{
    echo "# Managed by PC Bridge install-bridge.sh"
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
    LOGIND_CONF="$LOGIND_DIR/99-pc-bridge.conf"
    sudo mkdir -p "$LOGIND_DIR"
    sudo tee "$LOGIND_CONF" >/dev/null <<'EOF'
# Managed by PC Bridge install-bridge.sh (--no-sleep)
# AC-only: battery lid/sleep settings are intentionally not modified.
[Login]
HandleLidSwitchExternalPower=ignore
HandleLidSwitchDocked=ignore
IdleAction=ignore
EOF
    log_ok "Wrote $LOGIND_CONF (HandleLidSwitchExternalPower=ignore, HandleLidSwitchDocked=ignore, IdleAction=ignore)."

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
if [[ -f "$HOSTS_JSON" ]] && command -v jq >/dev/null 2>&1; then
    TMP_CFG="$(mktemp /tmp/ssh_config.XXXXXX)"
    if [[ -f "$SSH_CONFIG" ]]; then
        awk '
            /^[[:space:]]*#[[:space:]]*BEGIN (PC-BRIDGE|TWO-PC-BRIDGE)[[:space:]]*$/ { skip=1; next }
            /^[[:space:]]*#[[:space:]]*END (PC-BRIDGE|TWO-PC-BRIDGE)[[:space:]]*$/   { skip=0; next }
            !skip { print }
        ' "$SSH_CONFIG" > "$TMP_CFG"
    else
        : > "$TMP_CFG"
    fi

    # Strip trailing blank lines
    sed -i -e :a -e '/^\n*$/{$d;N;ba' -e '}' "$TMP_CFG" 2>/dev/null || true

    if [[ -s "$TMP_CFG" ]]; then
        printf '\n' >> "$TMP_CFG"
    fi

    LOCAL_HOST_LOWER="$(printf '%s' "$LOCAL_HOSTNAME" | tr '[:upper:]' '[:lower:]')"
    {
        echo "# BEGIN PC-BRIDGE"
        FIRST_ENTRY=1
        while IFS= read -r ID; do
            HNAME="$(jq -r --arg id "$ID" '.hosts[$id].hostname // ""' "$HOSTS_JSON")"
            HUSER="$(jq -r --arg id "$ID" '.hosts[$id].user // ""' "$HOSTS_JSON")"
            HLAN="$(jq -r --arg id "$ID" '.hosts[$id].lan // ""' "$HOSTS_JSON")"
            HTS="$(jq -r --arg id "$ID" '.hosts[$id].tailscale // ""' "$HOSTS_JSON")"
            HNAME_LOWER="$(printf '%s' "$HNAME" | tr '[:upper:]' '[:lower:]')"
            if [[ -n "$HNAME_LOWER" && "$HNAME_LOWER" == "$LOCAL_HOST_LOWER" ]]; then
                continue
            fi
            if [[ -n "$HLAN" ]]; then
                if [[ "$FIRST_ENTRY" -eq 0 ]]; then echo ""; fi
                echo "Host $ID"
                echo "    HostName $HLAN"
                if [[ -n "$HUSER" ]]; then echo "    User $HUSER"; fi
                echo "    IdentityFile ~/.ssh/id_ed25519_bridge"
                echo "    IdentitiesOnly yes"
                echo "    ServerAliveInterval 30"
                echo "    StrictHostKeyChecking accept-new"
                FIRST_ENTRY=0
            fi
            if [[ -n "$HTS" ]]; then
                if [[ "$FIRST_ENTRY" -eq 0 ]]; then echo ""; fi
                echo "Host ${ID}-ts"
                echo "    HostName $HTS"
                if [[ -n "$HUSER" ]]; then echo "    User $HUSER"; fi
                echo "    IdentityFile ~/.ssh/id_ed25519_bridge"
                echo "    IdentitiesOnly yes"
                echo "    ServerAliveInterval 30"
                echo "    StrictHostKeyChecking accept-new"
                FIRST_ENTRY=0
            fi
        done < <(jq -r '.hosts | keys[]' "$HOSTS_JSON")
        echo "# END PC-BRIDGE"
    } >> "$TMP_CFG"

    mv "$TMP_CFG" "$SSH_CONFIG"
    chmod 600 "$SSH_CONFIG"
    log_ok "Updated $SSH_CONFIG from $HOSTS_JSON."
else
    log_warn "Skipped ~/.ssh/config update (missing $HOSTS_JSON or jq)."
fi

# ---------------------------------------------------------------------------
# Step 9: Symlink pc CLI and install skill doc
# ---------------------------------------------------------------------------
log_step "Step 9: Installing pc CLI symlink and skill document"
if [[ -f "$BRIDGE_ROOT/pc.sh" ]]; then
    chmod +x "$BRIDGE_ROOT/pc.sh"
    mkdir -p "$HOME/.local/bin"
    ln -sf "$BRIDGE_ROOT/pc.sh" "$HOME/.local/bin/pc"
    log_ok "Symlinked $HOME/.local/bin/pc -> $BRIDGE_ROOT/pc.sh"
    case ":$PATH:" in
        *":$HOME/.local/bin:"*) ;;
        *) log_warn "$HOME/.local/bin is not in PATH. Add 'export PATH=\"\$HOME/.local/bin:\$PATH\"' to ~/.bashrc." ;;
    esac
else
    log_warn "$BRIDGE_ROOT/pc.sh not found; skipped symlink."
fi

SKILL_SRC="$BRIDGE_ROOT/docs/two-pc-bridge-SKILL.md"
SKILL_DST_DIR="$HOME/.gemini/config/skills/two-pc-bridge"
if [[ -f "$SKILL_SRC" ]]; then
    mkdir -p "$SKILL_DST_DIR"
    cp "$SKILL_SRC" "$SKILL_DST_DIR/SKILL.md"
    log_ok "Copied skill doc to $SKILL_DST_DIR/SKILL.md"
fi
if [[ "$ALLOW_BRIDGE_SUDO" -eq 1 ]]; then
    log_step "Step 9b: Installing narrow bridge sudoers rules (--allow-bridge-sudo)"
    install_bridge_sudoers
fi

fi

# ---------------------------------------------------------------------------
# Step 10: Registration Summary Box & Auto-Report
# ---------------------------------------------------------------------------
NODE_USER="${USER:-$(id -un)}"
LAN_IP="$(hostname -I 2>/dev/null | awk '{print $1}' || true)"
TS_HOST=""
if command -v tailscale >/dev/null 2>&1 && command -v jq >/dev/null 2>&1; then
    TS_HOST="$(tailscale status --json 2>/dev/null | jq -r '.Self.HostName // ""' 2>/dev/null || true)"
fi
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
echo "  PC BRIDGE NODE REGISTRATION SUMMARY"
echo "========================================================================"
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
            --arg hostname "$LOCAL_HOSTNAME" \
            --arg user "$NODE_USER" \
            --arg lan "${LAN_IP:-}" \
            --arg tailscale "${TS_HOST:-}" \
            --arg mac "$MAC_CLEAN" \
            --arg os "$OS_PRETTY" \
            --arg publicKey "$PUB_KEY_CLEAN" \
            '{platform:$platform, hostname:$hostname, user:$user, lan:$lan, tailscale:$tailscale, mac:$mac, os:$os, publicKey:$publicKey}')"
    elif command -v python3 >/dev/null 2>&1; then
        PAYLOAD="$(python3 -c 'import json, sys; print(json.dumps({"platform": "linux", "hostname": sys.argv[1], "user": sys.argv[2], "lan": sys.argv[3], "tailscale": sys.argv[4], "mac": sys.argv[5], "os": sys.argv[6], "publicKey": sys.argv[7]}))' \
            "$LOCAL_HOSTNAME" "$NODE_USER" "${LAN_IP:-}" "${TS_HOST:-}" "$MAC_CLEAN" "$OS_PRETTY" "$PUB_KEY_CLEAN")"
    fi

    log_step "Reporting node info to hub ($ENROLL_URL)"
    if [[ -z "$PAYLOAD" ]]; then
        log_warn "jq / python3 が見つからないため JSON ペイロードを作成できませんでした。上記のサマリー情報を使って手動登録してください。"
    elif curl -fsS -m 10 -X POST "$ENROLL_URL" -H "Content-Type: application/json" -d "$PAYLOAD" >/dev/null; then
        log_ok "ハブへ自動登録リクエストを送信しました。ブラウザで ${HUB_BASE}/ を開き、『承認して登録』をクリックしてください。"
    else
        log_warn "ハブ (${ENROLL_URL}) への自動登録リクエスト送信に失敗しました（別LAN・ハブ未起動など）。"
        log_info "ハブと通信できる状態（同一LAN または Tailscale 接続後）になったら、以下のコマンドで自動登録を再実行できます:"
        log_info "  ~/PCsetup/bridge/setup/install-bridge.sh --report-only --hub-url <hub-url>"
        log_info "  ※ <hub-url> には接続先の LAN URL または Tailscale URL を指定してください（今回指定: ${HUB_BASE}）。"
        log_info "または上記のサマリー情報を使って PC Bridge Dashboard から手動登録してください。"
    fi
else
    echo "Register this Linux node in PC Bridge Dashboard using the details above."
fi

if [[ "$REPORT_ONLY" -eq 0 && "$LOCKDOWN_SSH" -ne 1 ]]; then
    echo "After verifying SSH key auth from the hub, re-run with --lockdown-ssh."
fi
echo ""
