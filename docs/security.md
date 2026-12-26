# セキュリティ

[README](../README.md) / [構成](architecture.md) / [設定](configuration.md) / [API](api.md)

MeshDeck は、**自分が管理する PC を信頼できるネットワークで使う**ことを前提にしています。インターネットに公開しないでください。この文書は実装している対策と、防げないことを書きます。

## 信頼境界

| 境界 | 扱い |
|---|---|
| ループバック | ハブの画面。ローカル限定の操作と、トークンの自動受け渡しができる。同じ PC の他のプロセスやユーザーに対する防御は限定的 |
| LAN（RFC 1918 / link-local / IPv6 ULA） | 接続は許可するが、信頼はしない。操作にはトークンが必要 |
| Tailscale（`100.64.0.0/10`） | 同上。通信路の暗号化は Tailscale が行う |
| それ以外 | 接続元 IP の検査で 403 |

サーバーは `0.0.0.0` で待ち受けます。接続元の制限はアプリ内の検査と、Windows ファイアウォール規則（`LocalSubnet` と `100.64.0.0/10`）で行います。

## HTTP の検証

- `Host` ヘッダーの許可リストとポートの一致（DNS リバインディング対策）。
- POST は、`Origin` があれば `Host` との完全一致、`Content-Type: application/json` が必須（他サイトからの単純リクエスト対策）。CORS ヘッダーは返しません。
- 本文のサイズ上限と、`runId`・ホスト ID などの形式検査。

## トークン

| トークン | 保存 | 有効範囲と期限 | 失効・ローテーション |
|---|---|---|---|
| 管理 | ハブの `dashboard/token.txt`（平文） | 全管理 API。期限なし | サーバーを止め、`token.txt` を削除して起動し直す |
| 登録 `enr_…` | ハブは SHA-256 のみ | 1 回限り。ダウンロード 30 分、登録 60 分。同時に 10 件まで | `POST /api/enroll-tokens/revoke`、または期限切れ |
| メッセージ `msg_…` | ハブは SHA-256、ピアは `state/hub-link.json` に平文 | `/api/messages` のみ。送信者 ID はトークンで決まる。期限なし | `POST /api/hosts/msg-token`（再発行で旧トークンは無効）、ホスト削除 |

- 管理トークンは他 PC でのエージェント実行などができる強い権限です。共有しないでください。`token.txt` の ACL は MeshDeck では絞りません。
- ハブ以外のブラウザでトークンを入力すると、その端末の `localStorage` に保存します。共有端末では使わず、「クリア」で削除してください。ループバックで自動取得したトークンは保存しません。
- ピアの `state/hub-link.json` の権限は、Linux は配送時に 0600、Windows は利用者プロファイルの継承のままです。

## 認証なしで見える情報

接続元の条件を満たせば、`GET /api/status` はトークンなしでもホスト一覧（ホスト名、ユーザー名、LAN / Tailscale のアドレス、MAC、OS）、登録待ち、クォータのキャッシュ、直近の実行 ID とエンジン名を返します。公開鍵の本文とプロンプトは返しません。`/api/health` と `/download/hub.pub` も認証なしです。

## 平文 HTTP と指紋照合

ダッシュボードの通信は **HTTP（暗号化なし）** です。同じ LAN にいる攻撃者は、トークン、メッセージ、配布物を盗み見たり改ざんしたりできる可能性があります。

登録時の対策は、初回の指紋照合（TOFU: trust on first use）です。

- ブートストラップは zip の SHA-256 とハブ公開鍵の指紋を検査し、指紋を表示して `[y/N]` を求めます。省略するオプションはありません。
- 承認画面はピアの公開鍵の指紋を表示します。

**残る危険**: ブートストラップスクリプト自体も HTTP で届くため、改ざんされれば埋め込まれた期待値も検査の手順も変えられます。指紋の照合は、ハブの画面の表示と**人が目で比べる**ことで初めて意味を持ちます。信頼できないネットワークでは登録しないでください。Tailscale 経由の URL を使えば通信路が暗号化されます。

登録トークンはダウンロード URL のクエリに入るため、シェルの履歴や中継機器のログに残る可能性があります。期限と 1 回限りの使用で影響を抑えます。

## SSH

- 鍵は `~/.ssh/id_ed25519_bridge`（**パスフレーズなし**）。このファイルを読める人は、登録先の PC にログインできます。
- 生成する `~/.ssh/config` は `StrictHostKeyChecking accept-new` です。初回接続のホスト鍵は自動で受け入れます。
- Windows インストーラーは、`-LockDownSsh` を付けない限り `PasswordAuthentication yes` にします。Linux は `--lockdown-ssh` を付けると無効にします。鍵ログインを確かめてから有効にしてください。
- ブートストラップは上の 2 つの指定を付けません。

## エージェント実行

`-AllowWrite` を付けない場合（ダッシュボードからの実行は常にこちら）:

| エンジン | 起動オプション |
|---|---|
| `claude` | `--permission-mode plan` |
| `cursor` | `--force` を付けない |
| `agy` | **読み取り専用を指定するフラグはない** |

MeshDeck が保証できるのは渡すオプションまでです。各 CLI がどこまで書き込みを防ぐかは、その CLI と利用者の設定に依存します。**`agy` については、MeshDeck は書き込みを防ぎません。** `-AllowWrite` を付けると `claude` は `acceptEdits`、`cursor` は `--force` になります。信頼できないプロンプトを渡さないでください。

## RustDesk 固定パスワード

- 24 文字の英数字を生成します。Windows は DPAPI（CurrentUser）で暗号化し、ACL を利用者と SYSTEM に絞って保存します。**Linux は平文（権限 0600）** です。
- 自動ログインは `rustdesk --connect <addr> --password <pw>` で起動するため、**実行中はパスワードがプロセスの引数に現れ、同じ PC の他のプロセスから読める可能性があります。** 設定時の `rustdesk --password <pw>` も同様です。
- 取得 API は、ハブのローカル接続か Tailscale 経由で、管理トークンがあるときだけ使えます。平文 HTTP の LAN 経由は拒否します。取得のたびにホスト ID と接続元を `state/dashboard.log` に記録します。**管理トークンを知る人は、Tailscale 経由で全 PC のパスワードを取得できます。**
- ダッシュボードの「パスワードをコピー」は、画面に表示せずクリップボードに入れます。クリップボードは自動では消えません。
- CLI の `pc gui-pw show` はパスワードを画面に表示します。
- RustDesk は固定パスワードと一時パスワードの両方を使う設定（`use-both-passwords`）になります。

## sudo（Linux）

`--allow-bridge-sudo` を付けると、`/etc/sudoers.d/99-meshdeck` に次だけを NOPASSWD で許可します（旧版の規則が残っている場合は、指定がなくても置き換えます）。

- `systemctl` の `start` / `stop` / `restart` / `enable --now rustdesk`、`reload ssh` / `sshd` / `systemd-logind`
- `ufw status`、`ufw status verbose`、`sshd -t`
- `/usr/local/bin/meshdeck-set-rustdesk-pw`（引数任意。root 所有のラッパー。標準入力のパスワードを検査して RustDesk に設定する）

このユーザーとして動くプロセス（エージェントを含む）も同じ操作ができます。

## 秘密をコミットしない

`config/hosts.json`、`config/hub-host.json`、`state/`、`runner/queue/`、`runner/done/`、`dashboard/token.txt` は `.gitignore` に入っています。実際の IP、ホスト名、MAC、ログを issue や PR に貼らないでください。

## その他の制限

- サーバーは 1 件ずつ処理します。遅いクライアントがいると他の要求が待たされます（対策していません）。
- 送信量の制限（レート制限）はありません。

## アンインストールと旧資産の削除

自動のアンインストーラーはありません。以下は手動の手順です。**削除の前に内容を確かめてください。** MeshDeck の導入前からあった設定（OpenSSH、Tailscale、Git など）は、必要なら残します。

まずハブの画面でホストを削除します（ハブ側の公開鍵とメッセージトークンが消えます）。ピア側の `authorized_keys` は自動では消えません。

### Windows（管理者 PowerShell）

```powershell
# 1. ダッシュボードとランナー
Get-CimInstance Win32_Process -Filter "Name='powershell.exe' OR Name='pwsh.exe'" |
  Where-Object { $_.CommandLine -match 'server\.ps1|agent-runner\.ps1' } |
  Select-Object ProcessId, CommandLine    # 確認してから Stop-Process -Id <id>
Unregister-ScheduledTask -TaskName 'MeshDeck-AgentRunner' -Confirm:$false -ErrorAction SilentlyContinue

# 2. ファイアウォール
Get-NetFirewallRule -Name 'MeshDeck-*' -ErrorAction SilentlyContinue | Remove-NetFirewallRule
```

続けて手作業で行います。

- `C:\ProgramData\ssh\sshd_config` の `# BEGIN MESHDECK` 〜 `# END MESHDECK` と `# BEGIN MESHDECK-MATCH` 〜 `# END MESHDECK-MATCH` を削除し、`# [managed by meshdeck]` でコメントアウトされた行を必要に応じて戻す（導入時のバックアップも参照）。`sshd -t` で確認して `Restart-Service sshd`。
- `C:\ProgramData\ssh\administrators_authorized_keys` から MeshDeck で追加した公開鍵を削除する。
- `~\.ssh\config` の `# BEGIN MESHDECK` ブロックと、鍵 `~\.ssh\id_ed25519_bridge`、`id_ed25519_bridge.pub` を削除する。
- ユーザー環境変数 `Path` から展開先を削除する。
- デスクトップの `MeshDeck Dashboard.lnk` を削除する。
- 展開先（`%USERPROFILE%\meshdeck`、またはハブのリポジトリ）を削除する。
- 必要に応じて戻す設定: OpenSSH サーバー（`OpenSSH-Server-In-TCP` 規則を含む）と `DefaultShell`、AC 接続時のスリープ・休止・蓋閉じの電源設定、ネットワークのプロファイル（Private）、RustDesk の直接 IP と固定パスワード、winget で入れたソフトウェア。

### Linux

```bash
sudo rm -f /etc/ssh/sshd_config.d/99-meshdeck.conf && sudo sshd -t && sudo systemctl reload ssh
sudo rm -f /etc/systemd/logind.conf.d/99-meshdeck.conf && sudo systemctl reload systemd-logind
sudo rm -f /etc/sudoers.d/99-meshdeck /usr/local/bin/meshdeck-set-rustdesk-pw
rm -f ~/.local/bin/pc
rm -rf ~/.gemini/config/skills/meshdeck
sudo ufw status numbered    # コメントが「MeshDeck」の規則を番号で削除する
```

続けて手作業で行います。

- `~/.ssh/authorized_keys` からハブの公開鍵の行を削除する。
- `~/.ssh/config` の `# BEGIN MESHDECK` ブロックと、鍵 `~/.ssh/id_ed25519_bridge*` を削除する。
- RustDesk の直接 IP と固定パスワードの設定を戻す。
- 展開先 `~/meshdeck` を削除する（`state/` に平文のトークンとパスワードがあります）。

### 旧版の資産

以前の版の展開先（Windows は `%USERPROFILE%\Documents\PCsetup`、Linux は `~/PCsetup`）は自動では削除しません。移行後に動作を確かめてから削除してください。インストーラーは旧名のタスク・ファイアウォール規則・設定ブロックを片付けます。Windows では、残りを `pc doctor` が警告します。
