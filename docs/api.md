# HTTP API

[README](../README.md) / [構成](architecture.md) / [設定](configuration.md) / [セキュリティ](security.md)

`dashboard/server.ps1` が提供する API です。ベース URL は `http://<HUB>:8766`。HTTP/1.1 で、1 接続 1 リクエスト、サーバーは 1 件ずつ処理します。応答の JSON は UTF-8 で、`Cache-Control: no-store` と `X-Content-Type-Options: nosniff` を付けます。CORS ヘッダーは返しません。

## 認証

| 種別 | 渡し方 | 使える場所 |
|---|---|---|
| 管理 | `X-MeshDeck-Token` ヘッダー（移行用に `X-Bridge-Token` も受ける） | 下表で「管理」のルート |
| 登録（`enr_…`） | ダウンロードはクエリ `?t=`、登録送信は `X-MeshDeck-Enroll-Token` ヘッダー | `/download/*`、`/api/enroll` |
| メッセージ（`msg_…`） | `X-MeshDeck-Token` ヘッダー | `/api/messages` だけ |

クエリ `?token=` は認証に使えません。ループバック接続でもトークンが必要です。

「ローカル」は、接続元がループバックであることが必須という意味です。

## 検査の順序

1. 接続元 IP がループバック・RFC 1918・link-local・Tailscale CGNAT・IPv6 ULA / link-local でなければ 403 `forbidden`。
2. `Host` ヘッダーがなければ 400 `host_required`、許可リストになければ 421 `host_not_allowed`。
3. 既知のパスに違うメソッドなら 405 `method_not_allowed`。
4. POST: `Origin` があり `http://<Host の値>` と一致しなければ 403 `origin_mismatch`。`Content-Type` が `application/json` で始まらなければ 415 `unsupported_media_type`。
5. トークン（401 / 403）→ ローカル限定（403）→ 本文の検証。

許可する `Host` の名前: `127.0.0.1`、`localhost`、`[::1]`、ハブ行の `lan` / `tailscale` / `tailscaleIp`、ハブの Tailscale DNS 名（起動時に取得）、ハブの有効なネットワークインターフェースのアドレス、コンピューター名。ポートはサーバーのポートと一致する必要があります。

## ルート一覧

メソッドとパスの組は 31（パスは 29）です。これ以外のパスは 404 `not_found` です。

| # | メソッドとパス | 認証 | ローカル |
|---|---|---|---|
| 1 | `GET /api/health` | なし | |
| 2 | `GET /favicon.ico` | なし | |
| 3 | `GET /` | なし | |
| 4 | `GET /index.html` | なし | |
| 5 | `GET /api/status` | なし（管理で詳細が増える） | |
| 6 | `GET /download/bridge-setup.zip` | 登録（`?t=`）または管理 | |
| 7 | `GET /download/hub.pub` | なし | |
| 8 | `GET /download/setup-windows.ps1` | 登録（`?t=`） | |
| 9 | `GET /download/setup-linux.sh` | 登録（`?t=`） | |
| 10 | `POST /api/enroll` | 登録（ヘッダー） | |
| 11 | `GET /api/enroll-tokens` | 管理 | |
| 12 | `POST /api/enroll-tokens` | 管理 | |
| 13 | `POST /api/enroll-tokens/revoke` | 管理 | |
| 14 | `POST /api/pending/approve` | 管理 | |
| 15 | `POST /api/pending/dismiss` | 管理 | |
| 16 | `POST /api/peer-key` | 管理 | |
| 17 | `POST /api/hosts/add` | 管理 | |
| 18 | `POST /api/hosts/remove` | 管理 | |
| 19 | `POST /api/hosts/msg-token` | 管理 | |
| 20 | `POST /api/hosts/probe` | 管理 | |
| 21 | `POST /api/hosts/wake` | 管理 | |
| 22 | `POST /api/hosts/ide` | 管理 | ○ |
| 23 | `POST /api/hosts/gui` | 管理 | ○ |
| 24 | `POST /api/hosts/ssh` | 管理 | ○ |
| 25 | `POST /api/hosts/rustdesk-password/setup` | 管理 | ○（Tailscale も可） |
| 26 | `POST /api/hosts/rustdesk-password/reveal` | 管理 | ○（Tailscale も可） |
| 27 | `POST /api/refresh-quota` | 管理 | |
| 28 | `POST /api/runs/start` | 管理 | |
| 29 | `GET /api/runs/{runId}` | 管理 | |
| 30 | `GET /api/messages` | 管理またはメッセージ | |
| 31 | `POST /api/messages` | 管理またはメッセージ | |

## エラー形式

```json
{ "ok": false, "error": "host_exists", "message": "ID 'win-peer' は登録済みです" }
```

`message` は省略されることがあります。新しい形式のルートは `error` が機械可読のコードです。一部のルートは、互換のために `error` が英文です（`unauthorized`、`invalid id`、`host not found`、`local-only action`、`content-length required`、`payload too large`、`empty json body`、`invalid json` など）。

| HTTP | `error` |
|---|---|
| 400 | `host_required`、`host_id_required`、`invalid_platform`、`invalid_host_id`、`invalid_hostname`、`invalid_user`、`invalid_lan`、`invalid_tailscale`、`invalid_mac`、`invalid_os`、`invalid_public_key`、`invalid_role`、`invalid_json`、`id_is_hub`（msg-token）、`invalid_since`、`invalid_to`、`invalid_from`、`invalid_kind`、`invalid_text`、`invalid_meta` |
| 401 | `unauthorized`、`token_invalid` |
| 403 | `forbidden`、`origin_mismatch`、`token_used`、`token_expired`、`token_revoked`、`platform_mismatch`、`host_id_mismatch`、`local_only`、`forbidden_recipient` |
| 404 | `not_found`、`token_not_found` |
| 405 | `method_not_allowed` |
| 409 | `hub_not_configured`、`hub_already_exists`、`cannot_remove_hub`、`id_is_hub`、`host_exists`、`duplicate_key`、`hub_key_missing`、`hub_address_missing` |
| 411 | `length_required` |
| 413 | `payload_too_large` |
| 415 | `unsupported_media_type` |
| 421 | `host_not_allowed` |
| 429 | `too_many_tokens`、`pending_full` |
| 500 | `internal_error`、`internal error`、`setup_zip_missing` |
| 502 | RustDesk に到達できない（`/api/hosts/gui`） |

本文の上限: 通常 1 MiB、`/api/enroll` 16 KiB、`POST /api/messages` 32 KiB。POST には `Content-Length` が必要です（`/api/refresh-quota` は本文を読みません）。

## 基本と配布

### `GET /api/health`

```json
{ "ok": true, "service": "meshdeck-dashboard", "title": "MeshDeck Dashboard", "port": 8766,
  "lanUrl": "http://192.0.2.10:8766/", "tailscaleUrl": "http://hub-pc:8766/" }
```

### `GET /favicon.ico`

204（本文なし）。

### `GET /` ・ `GET /index.html`

Web UI の HTML。

### `GET /api/status`

応答の主な項目: `ok`、`title`、`generatedAt`、`lanUrl`、`tailscaleUrl`、`isLocal`、`authorized`、`token`、`hub`（`status`、`id`、`fingerprint`）、`recoveryMissing[]`（ハブを外から復旧するために足りない条件。管理トークンがあるときだけ）、`hosts[]`、`pendingHosts[]`、`setupZipExists`、`setupZipSize`、`setupZipSha256`、`capabilities`、`runs[]`（直近 20 件。`runId`、`targetHost`、`engine`、`exitCode`、`timestamp`）。

`token` に管理トークンが入るのは、接続元がループバックで、`Host` が `127.0.0.1` / `localhost` / `[::1]`、`Origin` がないか一致し、`Sec-Fetch-Site` がないか `same-origin` の場合だけです。

認証なしでは `pubKey` と `publicKey` が空になります。ホスト名、ユーザー名、IP、MAC などは認証なしでも返ります（[セキュリティ](security.md#認証なしで見える情報)）。

### `GET /download/bridge-setup.zip?t=<登録トークン>`

配布 zip（`pc.*`、`lib/`、`runner/`、`setup/`、スキル文書、`config/hub-host.json`、`hub.pub`、`MANIFEST.json`）。管理ヘッダーでも取得できます。なければその場で作ります。

### `GET /download/hub.pub`

ハブの公開鍵（テキスト）。なければ 404。

### `GET /download/setup-windows.ps1?t=…` ・ `GET /download/setup-linux.sh?t=…`

トークン、zip の SHA-256、ハブ鍵の指紋を埋め込んだブートストラップ。トークンの `platform` と違えば 403 `platform_mismatch`、ハブ鍵がなければ 409 `hub_key_missing`。

## 登録

### `POST /api/enroll`

```http
X-MeshDeck-Enroll-Token: enr_...
Content-Type: application/json
```

```json
{ "platform": "linux", "hostId": "linux-peer", "hostname": "LINUX-PEER", "user": "your-user",
  "lan": "192.0.2.12", "tailscale": "linux-peer", "mac": "00:00:00:00:00:03",
  "os": "Linux Mint 22", "publicKey": "ssh-ed25519 AAAA..." }
```

`lan` を省略すると接続元 IP を使います。201:

```json
{ "ok": true, "pendingId": "0123456789ab", "suggestedId": "linux-peer",
  "fingerprint": "SHA256:...", "message": "Enrollment received. Approve it in the MeshDeck dashboard." }
```

主なエラー: 401 `token_invalid`、403 `token_used` / `token_expired` / `token_revoked` / `platform_mismatch` / `host_id_mismatch`、400 `invalid_*`、409 `id_is_hub` / `host_exists` / `duplicate_key`、429 `pending_full`。4xx ではトークンは消費されません。

### `GET /api/enroll-tokens`

`{ "ok": true, "tokens": [ { "id", "platform", "hostId", "replace", "createdAt", "expiresAt", "enrollExpiresAt", "state", "usedByPendingId" } ] }`。`state` は `active` / `enroll-only` / `expired` / `used` / `revoked`。平文とハッシュは返しません。

### `POST /api/enroll-tokens`

```json
{ "platform": "windows", "hostId": "win-peer", "replace": true }
```

`platform` は `windows` / `linux` / `any`（省略時 `any`）。`hostId` は省略できます。登録済み ID には `replace: true` が必要です。201:

```json
{ "ok": true, "token": "enr_...", "id": "1a2b3c4d", "expiresAt": "...", "enrollExpiresAt": "...",
  "hostId": "win-peer", "platform": "windows", "replace": true, "hubFingerprint": "SHA256:...",
  "urls": { "lan": "http://192.0.2.10:8766", "tailscale": "http://hub-pc:8766" },
  "commands": { "windows": "irm \"...\" | iex", "linux": "curl -fsSL \"...\" | bash" },
  "commandsTailscale": { "windows": "...", "linux": "..." } }
```

平文トークンはこの応答でだけ取得できます。エラー: 400 `invalid_platform` / `invalid_host_id`、409 `hub_not_configured` / `hub_key_missing` / `id_is_hub` / `host_exists` / `hub_address_missing`、429 `too_many_tokens`（有効なトークンは 10 件まで）。

### `POST /api/enroll-tokens/revoke`

`{ "id": "1a2b3c4d" }` → `{ "ok": true }`。404 `token_not_found`。

### `POST /api/pending/approve`

```json
{ "pendingId": "0123456789ab", "id": "linux-peer", "overwrite": false }
```

`hostname`、`user`、`lan`、`tailscale`、`mac`、`os` も指定すると上書きできます。既存 ID への承認には `overwrite: true` が必要で、行はマージされます。200:

```json
{ "ok": true, "id": "linux-peer", "platform": "linux", "hosts": [], "pendingHosts": [],
  "registerCommand": "powershell ...", "sshConfigSynced": true, "msgTokenDelivered": true }
```

配送に失敗すると `msgTokenDelivered: false` と `manualLoginCommand`（`pc msg login ...`）を返します。平文はこの 1 回だけです。承認後、RustDesk の固定パスワードの設定を裏で始めます（`passwordProvisioningStarted`。結果は `state/gui-pw-<id>.*.log`）。SSH の待ちがあるため、応答まで最大約 30 秒かかることがあります。エラー: 400（`pendingId is required`、`invalid id`、`invalid user`、`lan or tailscale is required`、`invalid lan address`、`invalid tailscale hostname`）、404 `pending host not found`、409 `id_is_hub` / `host_exists`。

### `POST /api/pending/dismiss`

`{ "pendingId": "..." }` → `{ "ok": true, "dismissed": "...", "pendingHosts": [] }`。404 `pending host not found`。

## ホスト管理

### `POST /api/peer-key`

`{ "hostId": "win-peer", "publicKey": "ssh-ed25519 AAAA..." }` → `{ "ok": true, "hostId", "savedPath", "registerCommand" }`。400 `host_id_required`、`invalid hostId format`、`invalid ssh public key format`。

### `POST /api/hosts/add`

```json
{ "id": "win-peer", "platform": "windows", "user": "your-user", "lan": "192.0.2.11" }
```

`id`、`platform`、`user` と、`lan` か `tailscale` が必須です。任意: `role`、`hostname`、`mac`、`os`、`engines`、`antigravityRemoteSsh`、`publicKey`。登録済み ID は指定した項目だけ更新します。応答: `{ "ok": true, "id", "hosts", "registerCommand", "sshConfigSynced" }`。400（入力）、409 `hub_already_exists`。

### `POST /api/hosts/remove`

`{ "id": "win-peer" }` → `{ "ok": true, "removed": "win-peer", "sshConfigSynced": true }`。保存した公開鍵とメッセージトークンも削除します。ピア側の `authorized_keys` などは変えません。404 `host not found`、409 `cannot_remove_hub`。

### `POST /api/hosts/msg-token`

`{ "id": "win-peer" }`。トークンを再発行し（旧トークンは無効）、SSH で配送します。`{ "ok": true, "id", "msgTokenDelivered": true }`、または `msgTokenDelivered: false` と `manualLoginCommand`。400 `invalid id` / `id_is_hub`、404 `host not found`。

## ホスト操作

以下は本文に `id`（`probe` 以外は `^[a-z0-9][a-z0-9-]{0,31}$`）を指定します。

### `POST /api/hosts/probe`

```json
{ "ok": true, "id": "win-peer",
  "lan": { "address": "192.0.2.11", "reachable": true, "ms": 3 },
  "tailscale": { "address": "win-peer", "reachable": false, "ms": null },
  "reachable": true, "bestTransport": "lan" }
```

TCP 22 を確認します（`sshPort` は参照しません）。`bestTransport` は `lan` / `tailscale` / `none`。

### `POST /api/hosts/wake`

`{ "ok": true, "id", "output" }`。400 `invalid id` / `mac address not configured`、404、500（`pc wake` の失敗内容）。

### `POST /api/hosts/ide`（ローカル）

`{ "id": "linux-peer", "remotePath": "/home/your-user/repo" }`。`platform` が `linux` か `antigravityRemoteSsh` が真のホストだけです。`remotePath` は `^[A-Za-z0-9._/\-~ ]{1,256}$`。起動を依頼して `{ "ok": true, "id", "message" }` を返します。

### `POST /api/hosts/gui`（ローカル）

`{ "id": "win-peer", "rdp": false, "force": false }`。

- `rdp: true`: `pc gui -Rdp` を起動し、`autoLogin: false`。
- それ以外: `lan`、`tailscale` の順で TCP 21118 を確認します（`force` で省略）。到達できなければ 502 と `remediation`。固定パスワードがなければ自動設定を試みてから RustDesk を起動し、`autoLogin` で結果を返します。

400: ハブ自身・ローカルホストは対象外、アドレス未設定。500: `rustdesk.exe` がない。

### `POST /api/hosts/ssh`（ローカル）

`pc sh <id>` を新しい端末（`wt.exe` があればタブ、なければ PowerShell のウィンドウ）で開きます。ハブ自身・ローカルホストは 400。応答 `{ "ok": true, "id", "message" }`。

### `POST /api/hosts/rustdesk-password/setup`（ローカルか Tailscale）

`{ "id": "win-peer", "rotate": false }` → `{ "ok": true, "id", "message" }`。失敗は 500。

### `POST /api/hosts/rustdesk-password/reveal`（ローカルか Tailscale）

`{ "id": "win-peer" }` → `{ "ok": true, "id", "password", "updatedAt" }`。接続元がループバックでも Tailscale（`100.64.0.0/10`、`fd7a:115c:a1e0::/48`）でもなければ 403 `local_only`。未設定は 404 `password not configured`。

## クォータと実行

### `POST /api/refresh-quota`

本文は `{}`。全ホストを調べ直すため時間がかかります。`{ "ok": true, "generatedAt", "capabilities": [] }`。

### `POST /api/runs/start`

```json
{ "host": "auto", "engine": "claude", "prompt": "リポジトリ構成を要約して", "cwd": "" }
```

`host` は `auto` か登録済み ID。`engine` は `auto` / `claude` / `agy` / `cursor`。`prompt` は 8000 文字まで、`cwd` は改行なし 512 文字まで。`-AllowWrite` は付けません（`agy` の扱いは [セキュリティ](security.md#エージェント実行) を参照）。バックグラウンドで起動して `{ "ok": true, "runId": "...", "output": "..." }` を返します。

### `GET /api/runs/{runId}`

`runId` は `^[A-Za-z0-9._-]{1,128}$` で `..` を含まないこと。

```json
{ "ok": true, "runId": "20260101-120000-ab12", "exitCode": 0, "request": {},
  "stdout": "...", "stderr": "", "truncated": { "stdout": false, "stderr": false } }
```

各ファイルは 128 KiB で切り詰めます。400 `invalid runId`、404 `run not found`。

## メッセージ

メッセージトークンでは、自分宛て・`all` 宛て・自分が送ったものだけを読めます。

### `GET /api/messages`

| クエリ | 既定 | 内容 |
|---|---|---|
| `since` | `0` | この `seq` より後。整数でなければ 400 `invalid_since` |
| `to` | なし | ホスト ID か `all`。指定すると「その ID 宛て」と `all` 宛てに絞る |
| `limit` | `100` | 1–500 に丸める |

```json
{ "ok": true, "lastSeq": 57, "oldestSeq": 1, "gap": false, "more": false,
  "messages": [ { "seq": 57, "ts": "2026-01-01T12:00:00Z", "from": "win-peer", "to": "hub-pc",
                  "kind": "question", "text": "続ける？", "meta": {} } ] }
```

管理トークンのときは `senderIp` も返します。`gap: true` は、ローテーションで消えた分があることを示します。メッセージトークンで他人宛てを指定すると 403 `forbidden_recipient`。

### `POST /api/messages`

```json
{ "to": "hub-pc", "kind": "question", "text": "テストが 3 件落ちた。続ける？", "meta": { "runId": "..." } }
```

`to` は必須（`all` か登録済み ID）。`kind` は `chat`（既定）/ `question` / `answer` / `done` / `manifest` / `status`。`text` は 1 文字以上 16 KiB 以下。`meta` はオブジェクトで 4 KiB 以下・深さ 5 以下。`from` はメッセージトークンでは無視してトークンの持ち主になり、管理トークンでは指定がなければハブ ID です。201 `{ "ok": true, "message": { } }`。無効なメッセージトークンは 401 `token_invalid`。
