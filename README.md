# MeshDeck (`meshdeck`)

[English](README.en.md) | 日本語

複数台の Windows / Linux PC を、AI エージェント（Claude Code / Antigravity / Cursor）と人が 1 か所から連携操作するためのローカルファーストなツールキットです。エージェント委譲、クォータ確認、SSH / Tailscale 接続、ファイル転送、GUI 接続（RustDesk / RDP）、Wake-on-LAN、エージェント間メッセージを扱います。

外部サーバーは不要です。ハブ PC 上の PowerShell 製ダッシュボードと、OpenSSH だけで動きます。

- [構成](docs/architecture.md) / [設定リファレンス](docs/configuration.md) / [HTTP API](docs/api.md) / [セキュリティ](docs/security.md)
- [AI エージェント向けスキル文書](docs/agent-skill.md)

## 用語

- **ハブ**: ダッシュボードを動かす PC。`config/hosts.json` で `"role": "hub"` を持つ 1 台。
- **ピア**: ハブから操作する、それ以外の PC。
- **ホスト ID**: `config/hosts.json` のキー（例 `hub-pc`、`win-peer`、`linux-peer`）。

## 前提条件

| 対象 | 必要なもの |
|---|---|
| ハブ | Windows、Windows PowerShell 5.1（`powershell.exe`）、OpenSSH クライアント（`ssh`、`ssh-keygen`） |
| Windows ピア | Windows、管理者権限（導入時）。OpenSSH サーバー、PowerShell 7 などはインストーラーが導入を試みる |
| Linux ピア | Linux Mint / Ubuntu / Debian 系、`sudo`。`pc.sh` は `jq` が必要。`gui-pw` は `python3`、`msg` は `curl` か `python3` を使う |
| 任意 | [Tailscale](https://tailscale.com/)（LAN の外からの接続）、[RustDesk](https://rustdesk.com/)（GUI 接続） |

`pc.cmd` は `pwsh`（PowerShell 7）があればそれを、なければ `powershell`（5.1）を使います。

## ハブの初期立ち上げ

1. リポジトリを取得し、ホスト定義を作ります。

   ```powershell
   git clone https://github.com/t1048/meshdeck.git
   cd meshdeck
   Copy-Item .\config\hosts.example.json .\config\hosts.json
   ```

2. `config/hosts.json` を編集します。ハブの行に `"role": "hub"` を付けます（`hub` は 1 台だけ）。項目は [設定リファレンス](docs/configuration.md) を参照してください。
3. 管理者 PowerShell で、ハブの OS 設定と SSH 鍵（`~/.ssh/id_ed25519_bridge`）を用意します。

   ```powershell
   powershell -NoProfile -ExecutionPolicy Bypass -File .\setup\Install-Bridge.ps1 -HostId hub-pc
   powershell -NoProfile -ExecutionPolicy Bypass -File .\setup\Register-PeerKey.ps1 -HostId hub-pc
   ```

   インストーラーは OS の設定を変更します（OpenSSH サーバー、ファイアウォール、電源設定、PATH など）。内容と戻し方は [セキュリティ](docs/security.md#アンインストールと旧資産の削除) を読んでから実行してください。
4. ダッシュボードを起動します。

   ```powershell
   powershell -NoProfile -ExecutionPolicy Bypass -File .\dashboard\start-dashboard.ps1
   ```

   サーバーが起動していなければ非表示で起動し、`http://127.0.0.1:8766/` をブラウザで開きます。サーバーを前面で動かす場合は `.\dashboard\server.ps1` を直接実行します。

5. **外から復旧できることを確かめます（必須）。** ハブが再起動しても、PC の前に行かずに画面へ入れる状態にするためです。インストーラーは固定パスワード、Tailscale のログイン前接続、ハブの自動起動を設定し、欠けていれば終了コード 1 で終わります。設定だけをやり直すには、管理者 PowerShell で `.\setup\Install-Bridge.ps1 -HubRecoveryOnly` を実行します。
   - ダッシュボードの赤い帯が消え、`pc doctor` の `Hub recovery` がすべて PASS になる
   - **ハブのパスワードをスマホ側（RustDesk アプリかパスワード管理アプリ）にも保存する。** ハブが再起動すると、ログインするまでダッシュボードは開けず、パスワードを取り出せない
   - スマホの Wi-Fi を切り、RustDesk でハブの画面に入れる
   - **PC の前にいるうちに**ハブを再起動し、スマホからログインして、ダッシュボードが開く

## ピアの追加

ワンタイムの登録トークンと、SSH 鍵の指紋の目視照合で登録します。

1. ハブの画面で **「+ PC を追加」** を開き、OS を選んで **「コマンドを発行」** を押します。
2. 表示された 1 行コマンドを、追加する PC で実行します。Windows は管理者 PowerShell、Linux は対話端末で実行してください。

   ```powershell
   irm "http://<HUB>:8766/download/setup-windows.ps1?t=<トークン>" | iex
   ```

   ```bash
   curl -fsSL "http://<HUB>:8766/download/setup-linux.sh?t=<トークン>" | bash
   ```

3. コマンドはハブの公開鍵の指紋を表示し、`Register this key to authorized_keys? [y/N]` と聞きます。**ハブの画面の指紋と一致することを確かめてから** `y` を入力します。それ以外の入力では何もインストールせずに終了します。
4. ハブの画面の登録待ちカードで、追加する PC が表示した自分の鍵の指紋と一致することを確かめて承認します。
5. ハブが RustDesk の固定パスワードを自動で設定します。カードが「パスワードをコピー」に変われば完了です。「パスワード未設定」のままなら、そのボタンで設定し直します。Linux は導入時に `--allow-bridge-sudo` が必要です。

トークンは 1 回だけ使えます。ダウンロードは発行から 30 分、登録の送信は 60 分が期限です。通信は平文 HTTP です。信頼できるネットワークで実行してください（[セキュリティ](docs/security.md#平文-http-と指紋照合)）。

## 既存ピアの移行

以前の版（旧展開先 `Documents\PCsetup` / `~/PCsetup`）を使っているピアは、ホスト ID を保ったまま移行できます。

1. ハブで **「+ PC を追加」** を開き、**「既存のピアを更新」** を選んで対象の ID を指定し、コマンドを発行します（`POST /api/enroll-tokens` に `hostId` と `"replace": true` を送ります）。
2. 表示された 1 行コマンドを、ピアの管理者シェルで実行します。新しい展開先（`%USERPROFILE%\meshdeck` / `~/meshdeck`）に展開され、インストーラーが旧 `hosts.json` を引き継ぎ、旧名のタスク・ファイアウォール規則・設定ブロックを片付けます。
3. 登録待ちカードが「既存ホストの更新」になるので、指紋を照合して承認します。`hosts.json` の行はマージで更新され、メッセージトークンが発行・配送されます。
4. 旧展開先は自動では消えません。動作を確かめてから手動で削除します。

手動で移す場合は、新しい場所にファイルを置いて `Install-Bridge.ps1 -HostId <id>`（Linux は `setup/install-bridge.sh --host-id <id>`）を実行し、ハブで `POST /api/hosts/msg-token` を実行します。再登録は不要です。

変更点:

- **Dashboard の受信ファイアウォール規則はハブにだけ作ります。** 以前は全ホストに作成していました。ピアに残った規則はインストーラーが削除します。
- 旧 `state/`（実行履歴、RustDesk の情報など）は引き継ぎません。
- ハブで `"role": "hub"` がない場合は移行用の警告が出ます。ハブの行に追加してください。
- スケジュールタスク名は `MeshDeck-AgentRunner`、ファイアウォール規則名は `MeshDeck-*` になりました。

## CLI (`pc`)

Windows は `pc`（`pc.cmd` → `pc.ps1`）、Linux は `pc`（`pc.sh` へのシンボリックリンク `~/.local/bin/pc`）です。

```powershell
pc status
pc quota -Fresh
pc agent auto -Engine auto -Prompt "リポジトリ構成を要約して"
pc push .\notes.txt linux-peer:/tmp/notes.txt
pc msg send hub-pc "ビルド完了" -Kind done
```

### Windows と Linux の機能対応

| 機能 | `pc.ps1`（Windows） | `pc.sh`（Linux） |
|---|---|---|
| `status` | ○ | ○ |
| `quota [-Fresh] [-Json]` | ○ | × |
| `sh <host> [-- <cmd>]` | ○ | ○ |
| `ps <host> <script>`（Windows ピア向け） | ○ | × |
| `push` / `pull` | ○ | ○ |
| `agent` | ○（`auto` 選択、`-Cwd`、`-AllowWrite`、`-Background`、`-UseRunner`、`-Json`、`-TimeoutSec`） | △（ホストとエンジンは明示。`--cwd`、`--allow-write` のみ。同期実行） |
| `ide <linux-host> [path]` | ○ | × |
| `runs` / `wait` / `logs` | ○ | × |
| `gui <host>` | ○（`-Rdp`、`-Force`、`-NoAutoProvision`） | △（`--force`、`--no-auto-provision`。RDP なし） |
| `gui-pw setup / show / list` | ○ | ○ |
| `doctor [host]` | ○ | ○ |
| `wake <host>` | ○ | ○（`python3` か `wakeonlan` が必要） |
| `msg send / inbox / wait / login / whoami` | ○ | ○ |

オプションの書き方は、PowerShell が `-Name`、sh が `--kebab-case` です。一覧は `pc help` で表示できます。

### エージェント間メッセージ (`pc msg`)

ハブにメッセージを保存し、ピアと人がやりとりします。ピアは自分用のメッセージトークンだけを持ち、送信者 ID はトークンから決まります。

```powershell
pc msg send hub-pc "テストが 3 件落ちた。続ける？" -Kind question
pc msg wait -Timeout 600
pc msg inbox -All -Json
```

`-Kind` は `chat`（既定）/ `question` / `answer` / `done` / `manifest` / `status`。本文は UTF-8 で 16 KiB まで、`-Meta` は JSON オブジェクト 4 KiB まで。終了コードは 0 成功、1 使い方・入力の誤り、2 `wait` の時間切れ、3 ハブ未設定・到達不能、4 認証エラーです。

**シェルと引用符の注意:**

- `-Meta '<json>'` は、cmd や Windows PowerShell 5.1 からだと二重引用符が落ちることがあります。`-MetaFile <path>` を使ってください。
- **Windows PowerShell 5.1 の `-File` 起動では、単独の `-`（標準入力の指定）を引数に渡すと、スクリプトが起動せず終了コード 2 になります。** `-MetaFile:-` / `-TextFile:-` のようにコロンでつないで指定してください。

## テスト

```powershell
# 一括実行（推奨）
powershell -NoProfile -ExecutionPolicy Bypass -File .\tests\run-all.ps1

# 個別実行
powershell -NoProfile -ExecutionPolicy Bypass -File .\tests\pc.Tests.ps1
powershell -NoProfile -ExecutionPolicy Bypass -File .\tests\dashboard.Tests.ps1
```

## セキュリティ概要

- ダッシュボードはループバック、プライベート LAN（RFC 1918 / link-local）、Tailscale（`100.64.0.0/10`）以外の接続を拒否し、Host / Origin / Content-Type を検証します。
- 認証はヘッダーのトークンだけです。管理・登録・メッセージの 3 種を使い分けます。ループバックでもトークンが必要です。
- 通信は暗号化されません（HTTP）。指紋の照合を省略しないでください。
- `pc agent` は既定で、`claude` を `--permission-mode plan`、`cursor` を `--force` なしで起動します。**`agy` には読み取り専用を指定するフラグを付けていない**ため、MeshDeck は書き込みを防ぎません。`-AllowWrite` は必要なときだけ使ってください。
- `config/hosts.json`、`config/hub-host.json`、`state/`、`dashboard/token.txt` は秘密情報を含むためコミットしません（`.gitignore` 済み）。

詳しくは [docs/security.md](docs/security.md) を参照してください。

## ライセンス

[MIT License](LICENSE)
