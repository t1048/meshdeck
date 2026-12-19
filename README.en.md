# MeshDeck (`meshdeck`)

English | [日本語](README.md)

MeshDeck is a local-first toolkit that lets AI agents (Claude Code / Antigravity / Cursor) and humans operate several Windows and Linux PCs together: agent delegation, quota checks, SSH / Tailscale access, file transfer, GUI connections (RustDesk / RDP), Wake-on-LAN and agent-to-agent messages.

No external server is needed. It runs on a PowerShell dashboard on one "hub" PC plus OpenSSH.

The detailed documents are written in Japanese:

- [Architecture](docs/architecture.md) / [Configuration](docs/configuration.md) / [HTTP API](docs/api.md) / [Security](docs/security.md)
- [Skill document for AI agents](docs/agent-skill.md)

## Terms

- **Hub**: the PC that runs the dashboard. Exactly one entry in `config/hosts.json` has `"role": "hub"`.
- **Peer**: any other PC operated from the hub.
- **Host ID**: a key in `config/hosts.json` (for example `hub-pc`, `win-peer`, `linux-peer`).

## Requirements

| Target | Needed |
|---|---|
| Hub | Windows, Windows PowerShell 5.1 (`powershell.exe`), OpenSSH client (`ssh`, `ssh-keygen`) |
| Windows peer | Windows, administrator rights during setup. The installer tries to install the OpenSSH server, PowerShell 7 and more |
| Linux peer | Linux Mint / Ubuntu / Debian family, `sudo`. `pc.sh` needs `jq`; `gui-pw` uses `python3`; `msg` uses `curl` or `python3` |
| Optional | [Tailscale](https://tailscale.com/) (access from outside the LAN), [RustDesk](https://rustdesk.com/) (GUI access) |

`pc.cmd` uses `pwsh` (PowerShell 7) when available, otherwise `powershell` (5.1).

## Bringing up the hub

1. Get the repository and create the host list.

   ```powershell
   git clone https://github.com/t1048/meshdeck.git
   cd meshdeck
   Copy-Item .\config\hosts.example.json .\config\hosts.json
   ```

2. Edit `config/hosts.json` and put `"role": "hub"` on the hub entry (one hub only). See [Configuration](docs/configuration.md).
3. In an administrator PowerShell, prepare the OS settings and the SSH key (`~/.ssh/id_ed25519_bridge`).

   ```powershell
   powershell -NoProfile -ExecutionPolicy Bypass -File .\setup\Install-Bridge.ps1 -HostId hub-pc
   powershell -NoProfile -ExecutionPolicy Bypass -File .\setup\Register-PeerKey.ps1 -HostId hub-pc
   ```

   The installer changes OS settings (OpenSSH server, firewall, power settings, PATH and more). Read [what it changes and how to undo it](docs/security.md#アンインストールと旧資産の削除) first.
4. Start the dashboard.

   ```powershell
   powershell -NoProfile -ExecutionPolicy Bypass -File .\dashboard\start-dashboard.ps1
   ```

   It starts the server hidden if it is not running and opens `http://127.0.0.1:8766/`. Run `.\dashboard\server.ps1` directly to keep the server in the foreground. The dashboard UI is in Japanese.

## Adding a peer

Enrollment uses a one-time token and a manual SSH key fingerprint check.

1. In the dashboard open **"+ PC を追加"** (Add PC), choose the OS and press **"コマンドを発行"** (Issue command).
2. Run the one-line command on the new PC: in an administrator PowerShell on Windows, in an interactive terminal on Linux.

   ```powershell
   irm "http://<HUB>:8766/download/setup-windows.ps1?t=<token>" | iex
   ```

   ```bash
   curl -fsSL "http://<HUB>:8766/download/setup-linux.sh?t=<token>" | bash
   ```

3. The script prints the hub key fingerprint and asks `Register this key to authorized_keys? [y/N]`. Type `y` **only after it matches the fingerprint shown on the hub**. Any other answer exits without installing anything.
4. On the pending card in the dashboard, check that the fingerprint matches the one printed by the new PC, then approve.

A token works once. Downloading is allowed for 30 minutes after issue and sending the enrollment for 60 minutes. Traffic is plain HTTP, so only do this on a network you trust ([Security](docs/security.md#平文-http-と指紋照合)).

## Migrating an existing peer

A peer on an earlier version (old install locations `Documents\PCsetup` / `~/PCsetup`) can be migrated while keeping its host ID.

1. On the hub open **"+ PC を追加"**, choose **"既存のピアを更新"** (Update an existing peer), pick the ID and issue the command (this sends `POST /api/enroll-tokens` with `hostId` and `"replace": true`).
2. Run the command in an administrator shell on the peer. Files are extracted to the new location (`%USERPROFILE%\meshdeck` / `~/meshdeck`); the installer carries over the old `hosts.json` and removes old-named tasks, firewall rules and config blocks.
3. The pending card is marked as an update of an existing host. Check the fingerprint and approve. The `hosts.json` entry is merged and a message token is issued and delivered.
4. The old location is not deleted automatically. Remove it by hand after checking that everything works.

To migrate by hand, place the files in the new location, run `Install-Bridge.ps1 -HostId <id>` (`setup/install-bridge.sh --host-id <id>` on Linux), then call `POST /api/hosts/msg-token` on the hub. No re-enrollment is needed.

What changed:

- **The inbound firewall rule for the dashboard is now created only on the hub.** It used to be created on every host. The installer removes the stale rule from peers.
- The old `state/` folder (run history, RustDesk data) is not carried over.
- A hub without `"role": "hub"` produces a migration warning. Add the role to the hub entry.
- The scheduled task is now `MeshDeck-AgentRunner` and firewall rules are named `MeshDeck-*`.

## CLI (`pc`)

On Windows `pc` is `pc.cmd` → `pc.ps1`. On Linux it is the symlink `~/.local/bin/pc` to `pc.sh`.

```powershell
pc status
pc quota -Fresh
pc agent auto -Engine auto -Prompt "Summarize the repository layout"
pc push .\notes.txt linux-peer:/tmp/notes.txt
pc msg send hub-pc "build finished" -Kind done
```

### Feature support by platform

| Feature | `pc.ps1` (Windows) | `pc.sh` (Linux) |
|---|---|---|
| `status` | yes | yes |
| `quota [-Fresh] [-Json]` | yes | no |
| `sh <host> [-- <cmd>]` | yes | yes |
| `ps <host> <script>` (Windows peers) | yes | no |
| `push` / `pull` | yes | yes |
| `agent` | yes (`auto` selection, `-Cwd`, `-AllowWrite`, `-Background`, `-UseRunner`, `-Json`, `-TimeoutSec`) | partial (host and engine must be given; `--cwd`, `--allow-write` only; synchronous) |
| `ide <linux-host> [path]` | yes | no |
| `runs` / `wait` / `logs` | yes | no |
| `gui <host>` | yes (`-Rdp`, `-Force`, `-NoAutoProvision`) | partial (`--force`, `--no-auto-provision`; no RDP) |
| `gui-pw setup / show / list` | yes | yes |
| `doctor [host]` | yes | yes |
| `wake <host>` | yes | yes (needs `python3` or `wakeonlan`) |
| `msg send / inbox / wait / login / whoami` | yes | yes |

PowerShell options are written `-Name`, shell options `--kebab-case`. Run `pc help` for the list.

### Agent messages (`pc msg`)

Messages are stored on the hub. A peer only holds its own message token, and the sender ID is derived from that token.

```powershell
pc msg send hub-pc "3 tests failed. Continue?" -Kind question
pc msg wait -Timeout 600
pc msg inbox -All -Json
```

`-Kind` is `chat` (default), `question`, `answer`, `done`, `manifest` or `status`. Text is limited to 16 KiB of UTF-8; `-Meta` is a JSON object of up to 4 KiB. Exit codes: 0 success, 1 usage or input error, 2 `wait` timed out, 3 hub not configured or unreachable, 4 authentication error.

**Quoting notes:**

- `-Meta '<json>'` can lose its double quotes when called from cmd or Windows PowerShell 5.1. Use `-MetaFile <path>`.
- **With Windows PowerShell 5.1 `-File`, passing a lone `-` (stdin) as an argument stops the script from starting (exit code 2).** Write `-MetaFile:-` / `-TextFile:-` instead.

## Tests

```powershell
# Run all (recommended)
powershell -NoProfile -ExecutionPolicy Bypass -File .\tests\run-all.ps1

# Run individually
powershell -NoProfile -ExecutionPolicy Bypass -File .\tests\pc.Tests.ps1
powershell -NoProfile -ExecutionPolicy Bypass -File .\tests\dashboard.Tests.ps1
```

## Security summary

- The dashboard rejects clients outside loopback, private LAN (RFC 1918 / link-local) and Tailscale (`100.64.0.0/10`), and checks Host, Origin and Content-Type.
- Authentication is by header token only, with separate management, enrollment and message tokens. Loopback also needs a token.
- Traffic is not encrypted (HTTP). Do not skip the fingerprint checks.
- By default `pc agent` starts `claude` with `--permission-mode plan` and `cursor` without `--force`. **No read-only flag is passed to `agy`**, so MeshDeck does not prevent it from writing. Use `-AllowWrite` only when needed.
- `config/hosts.json`, `config/hub-host.json`, `state/` and `dashboard/token.txt` contain sensitive data and must not be committed (covered by `.gitignore`).

See [docs/security.md](docs/security.md).

## License

[MIT License](LICENSE)
