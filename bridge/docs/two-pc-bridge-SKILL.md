---
name: two-pc-bridge
description: 複数台の Windows + Linux（Linux Mint Xfce / Ubuntu 等）PC 間で SSH・Tailscale・ファイル転送・エージェント委譲・クォータ確認・Antigravity Connect over SSH・GUI 起動・Wake-on-LAN を行う `pc` ブリッジ CLI と `PC Bridge Dashboard`（`http://<HUB_LAN_IP>:8766/`）の手順書。他 PC の状態確認、ファイル送受信、リモートコマンド実行、他 PC 上の Claude / Antigravity / Cursor エージェント呼び出し、クォータに応じた振り分け、Linux ホストへの Antigravity SSH 接続、新規ホスト追加を行うときに使う。
---

# PC Bridge (`pc`) ガイド（Windows + Linux 対応）

複数の Windows PC（例: `new-pc`, `old-pc`）および Linux PC（Linux Mint Xfce / Ubuntu 等）を `bridge\pc.cmd`（内部で `bridge\pc.ps1` を呼び出し）と `PC Bridge Dashboard`（`http://<HUB_LAN_IP>:8766/`）経由で連携する。LAN を優先してプローブし、未到達の場合は自動的に Tailscale (`<host>-ts`) へフォールバックする。

## 前提とパス

- CLI: `<REPO_ROOT>\bridge\pc.cmd`（相手 Windows PC では同じ構成の `bridge\pc.cmd`）
- ダッシュボード: `http://<HUB_LAN_IP>:8766/`（`PC Bridge Dashboard` から各ホストの稼働・クォータ確認、コマンド実行、新規ホスト追加が可能）
- ホスト定義: `bridge\config\hosts.json`（`platform`: `windows` / `linux`、`role`: 既定 `peer`、`antigravityRemoteSsh`: Linux は既定 `true`）
- 実行ログ・キャッシュ: `bridge\state\capabilities.json`, `bridge\state\runs\<runId>\`

## コマンド一覧

| 用途 | コマンド例 |
|---|---|
| 疎通・PLATFORM・IDE-SSH・SSH・キャッシュ状態確認 | `pc status` |
| クォータと利用可能エージェント確認（Linux は bash 経由でプローブ） | `pc quota` / `pc quota -Fresh` / `pc quota -Json` |
| リモートシェル実行（Windows / Linux 両対応、省略時は対話 SSH） | `pc sh old-pc -- hostname` / `pc sh mint-box -- uname -a` |
| リモート PowerShell 実行（Windows 専用） | `pc ps old-pc "Get-Process \| Select-Object -First 5"` |
| ファイル・ディレクトリ送信（tar ストリーム＋SHA-256 / 件数・容量検証） | `pc push .\local.txt old-pc:C:\Temp\local.txt` / `pc push .\local.txt mint-box:/tmp/local.txt` |
| ファイル・ディレクトリ受信（Windows / Linux 両対応） | `pc pull old-pc:C:\Temp\dir .\dir` / `pc pull mint-box:/tmp/dir .\dir` |
| エージェント委譲（読み取り専用が既定、Windows / Linux 両対応） | `pc agent auto -Engine auto -Prompt "リポジトリ構成を要約して"` |
| 相手指定・バックグラウンド実行 | `pc agent old-pc -Engine claude -Prompt "テストを実行して報告して" -Cwd C:\repo -Background` |
| Antigravity Connect over SSH 起動（Linux ホスト向け） | `pc ide mint-box` / `pc ide mint-box /home/user/repo` |
| 実行一覧 / 完了待ち / ログ確認 | `pc runs` / `pc wait <runId> -TimeoutSec 300` / `pc logs <runId>` |
| GUI 接続（既定 RustDesk・21118 事前疎通確認＋固定 PW 自動ログイン、`-Rdp` で mstsc、`-Force` で強制起動、`-NoAutoProvision` で初回自動設定を抑止） | `pc gui old-pc` / `pc gui old-pc -NoAutoProvision` / `pc gui old-pc -Rdp` |
| RustDesk 固定パスワード設定・更新（相手側へ設定しハブ側ストアへ保存） | `pc gui-pw setup <host> [-Rotate]` |
| RustDesk 固定パスワード確認・クリップボードコピー | `pc gui-pw show <host> [-Copy]` |
| RustDesk 固定パスワード設定状況一覧（パスワード本体は非表示） | `pc gui-pw list` |
| 環境診断（SSH・RustDesk 直接 IP `TCP 21118`・FW・蓋閉じ電源設定） | `pc doctor` / `pc doctor linux-peer` |
| Wake-on-LAN マジックパケット送信 | `pc wake old-pc` |

## RustDesk 固定パスワード自動ログインと出先からの利用

- **ハブ PC からの自動ログイン**:
  - `pc gui-pw setup <host>` でランダムな 24 文字英数字の固定パスワードを生成し、対象 PC の RustDesk（`verification-method = 'use-both-passwords'`）へ自動適用して `bridge\state\rustdesk-passwords.json`（ACL 制限付き）に保存する。ローテーション時は `-Rotate` を付ける。
  - `pc gui <host>` は保存済み固定パスワードを使って `rustdesk.exe --connect <addr> --password <pw>` で自動ログインする。未設定ホストへ接続した場合は自動で初回プロビジョニングを試みる（抑止したい場合は `-NoAutoProvision` を指定）。
- **出先（スマホ等）からの利用手順**:
  1. Tailscale 経由でスマホ等のブラウザから `PC Bridge Dashboard`（`http://<HUB_TAILSCALE_OR_LAN>:8766/`）を開き、トークン認証を行う。
  2. 対象 PC カードまたは詳細ドロワーの **「PW コピー」** を押下し、認証付き `POST /api/hosts/rustdesk-password/reveal` で固定パスワードを取得・コピーする（ハブ PC 側で事前に「PW 設定」または `pc gui-pw setup <host>` が完了していること）。
  3. スマホの RustDesk アプリで対象 PC の IP / Tailscale ホスト名へ接続し、コピーした固定パスワードを貼り付けてログインする。

## RustDesk 直接 IP 接続・蓋閉じ電源設定の修復

- **Linux**: `bash ~/PCsetup/bridge/setup/install-bridge.sh --repair-rustdesk`（`/root/.config/rustdesk/RustDesk2.toml` と `~/.config/rustdesk/RustDesk2.toml` の両方を停止→更新→起動し、`TCP 21118` LISTEN と UFW `21118/tcp`, `21118/udp`, `21119/udp` を整備）。限定 `NOPASSWD` sudoers を許可する場合は `--allow-bridge-sudo` を付ける。
- **Windows（管理者 PowerShell）**: `powershell -NoProfile -ExecutionPolicy Bypass -File .\bridge\setup\Install-Bridge.ps1 -RepairRustDesk`（`LocalService` と `%APPDATA%` の両 `RustDesk2.toml` 更新、FW 修正、`TCP 21118` LISTEN 確認）。
- **蓋閉じ時**: Linux ノートPC は AC 接続時のみサスペンド無効（バッテリー駆動時はサスペンド維持）。

## 新規ホストの追加（PC Bridge Dashboard）

- ブラウザで `PC Bridge Dashboard`（`http://<HUB_LAN_IP>:8766/`）を開き、ホスト追加フォームから Windows / Linux（Linux Mint Xfce / Ubuntu 等）のホスト名・ユーザー・LAN IP・Tailscale ホスト名・`platform` 等を登録できる。
- 登録後は `pc status` の一覧に `PLATFORM`（`windows` / `linux`）と `IDE-SSH`（Linux は `YES`、Windows は `-`）付きで自動表示される。
- Linux ホストでは `pc ps`（PowerShell リモーティング）は使えないため `pc sh <linux-host> -- <cmd>` を使う。

## 安全・運用ルール

1. **エージェント委譲は必ず読み取り専用から始める**:
   - 既定では書き込みを許可しない（`claude` は `--permission-mode plan`、`cursor` は `--force` なし）。
   - `-AllowWrite` を付けてファイル変更・コマンド実行を許可する前に、**必ずユーザーへ確認する**。
2. **クォータ優先順位（`-Engine auto` / `<host>` に `auto`）**:
   - `claude` → `agy` → `cursor` の順で自動選択される。
   - `NOT_INSTALLED` / `NOT_LOGGED_IN` / `OFFLINE` / `AUTH_EXPIRED` / `RATE_LIMITED` および 5 時間枠・週間枠が 99% 以上のエンジンは自動除外される。
   - `claude` が 95〜98% のときは `modelHint=lighter`（`--model sonnet`）が付与される。
   - 同一アカウントを複数 PC で共有している場合、`capabilities.json` の `sharedWith` に注記が入り、二重計上を防いでいる。
3. **Antigravity Connect over SSH（`pc ide <linux-host>`）**:
   - Antigravity 公式の Connect over SSH は Linux リモートホスト（Linux Mint Xfce / Ubuntu 等）向け機能。
   - `pc ide <linux-host> [remotePath]` は `antigravity --ssh-host=<alias>` を起動する。CLI 未検出時は手動実行コマンドと UI 手順（`Create New Project > SSH Host...`）を表示する。
   - Windows リモートホストに実行した場合は非対応である旨を表示し、`pc agent <host>` または `pc gui <host>` を案内する。
4. **SSH で認証情報（DPAPI / Credential Manager）が読めない場合のフォールバック (`-UseRunner`)**:
   - Windows OpenSSH の非対話セッションから DPAPI 資格情報が参照できず、CLI が `NOT_LOGGED_IN` 相当で失敗する場合は `-UseRunner` を付けて呼び出す（Windows 専用。Linux ホストではエラーになる）。
   - 相手 Windows PC の対話セッションで常駐する `bridge\runner\agent-runner.ps1`（`agent-runner.ps1 -InstallTask` でログオン時自動起動タスク `TwoPC-Bridge-AgentRunner` を登録可能）が `queue\<runId>.job.json` を処理して `done\<runId>.result.json` に結果を返す。
5. **大容量ファイル転送**:
   - `pc push` / `pc pull` は tar を SSH 上にバイナリストリームで流し（Windows は `tar.exe`、Linux は `tar` / `sha256sum` / `find` / `stat`）、単一ファイルは SHA-256、ディレクトリはファイル数と合計バイト数で整合性を検証する。
6. **結果の確認**:
   - `-Background` 実行後は `pc runs` と `pc wait <runId>` で完了を待ち、必要に応じて `pc logs <runId>` で `request.json` / `stdout.json` / `stderr.log` / `exit.txt` のエビデンスを確認する。
