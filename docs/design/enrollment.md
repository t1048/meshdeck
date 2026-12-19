# 設計書（分冊）: 登録トークンとブートストラップ

- 本体: [hub-role-enrollment-messaging.md](hub-role-enrollment-messaging.md)（§0 用語、§4 API セキュリティ、§7 作業分担と受け入れ基準、§9 レビュー指摘の反映表）
- 節番号は本体と通しで使う（本書は §3）。

## 3. 登録トークンとブートストラップ

### 3.1 トークンの形式と保存

- 形式: `enr_` ＋ 32 バイト乱数の base64url（パディング無し、43 文字）＝計 47 文字。正規表現 `^enr_[A-Za-z0-9_-]{43}$`。乱数は `RNGCryptoServiceProvider`（既存 `New-RandomHexToken` と同じ）。
- 保存: `state/enroll-tokens.json`。**平文は保存しない**（SHA-256 の小文字 hex のみ）。理由: `state/` はバックアップ・他エージェントの読み取りの対象になり得るため、漏れても使えない形にする。平文は発行応答で 1 回だけ返す。

```json
{
  "version": 1,
  "tokens": [
    {
      "id": "a1b2c3d4",
      "sha256": "9f86d081884c7d659a2feaa0c55ad015a3bf4f1b2b0b822cd15d6c15b0f00a08",
      "createdAt": "2026-12-19T03:00:00Z",
      "expiresAt": "2026-12-19T03:30:00Z",
      "enrollExpiresAt": "2026-12-19T04:00:00Z",
      "platform": "windows",
      "hostId": "win-peer",
      "replace": false,
      "usedAt": null,
      "usedByPendingId": null,
      "revokedAt": null
    }
  ]
}
```

- `id`: 8 hex。ログ・UI にはこれだけを出す（平文トークンをログに出さない。`?t=` を含む生のリクエスト行もログに出さない）。
- `platform`: `windows|linux|any`。`hostId`: 予約 ID（任意。空文字可）。`replace`: 既存ホストの再登録を許すか（§3.10。`hostId` があるときだけ真にできる）。
- `expiresAt`: ダウンロードの期限（発行から 30 分）。`enrollExpiresAt`: `/api/enroll` の期限（発行から 60 分）。U-02 の決定。
- 書き込みは「同じフォルダーの一時ファイルに書く → 既存ファイルがあれば `[System.IO.File]::Replace(<一時>, <本体>, $null)`、無ければ `[System.IO.File]::Move(<一時>, <本体>)`」（m-10）。既存 `Save-PendingHostsList` の「削除→移動」は原子的でないので、A2 で同じ方式に直す。電源断などで途中に落ちた場合の完全な原子性は保証しない。書き込みのたびに、期限切れ（`enrollExpiresAt` 基準）・使用済み・失効済みから 24 時間を過ぎたものを削除する。
- 有効なトークン（未使用・未失効・期限内）は同時に最大 10 件。11 件目の発行は 429 `too_many_tokens`。

### 3.2 状態と有効性

| 状態 | 条件 | ダウンロード（`/download/setup-windows.ps1`、`/download/setup-linux.sh`、`/download/bridge-setup.zip`） | `/api/enroll` |
|---|---|---|---|
| active | 未使用・未失効・`now < expiresAt` | 可（何回でも） | 可（成功で used へ） |
| enroll-only | 未使用・未失効・`expiresAt <= now < enrollExpiresAt` | 403 `token_expired` | 可（成功で used へ） |
| used | `usedAt` あり | 403 `token_used` | 403 `token_used` |
| expired | `now >= enrollExpiresAt` | 403 `token_expired` | 403 `token_expired` |
| revoked | `revokedAt` あり | 403 `token_revoked` | 403 `token_revoked` |
| 不明 | 欠落・形式違反・ハッシュ不一致 | 401 `token_invalid` | 401 `token_invalid` |

- 状態の判定順は revoked → used → expired → enroll-only → active（複数に当たるときは先のものを返す）。
- 期限はダウンロードが発行から 30 分、`/api/enroll` が発行から 60 分（§8 U-02 の決定。導入に時間がかかる PC で enroll 前に切れてやり直すのを避ける）。延長はしない。`GET /api/enroll-tokens` の `state` は `active|enroll-only|used|expired|revoked`。
- 日時の扱い（m-11）: pwsh 7 の `ConvertFrom-Json` は ISO 文字列を `DateTime` に変えるが、PowerShell 5.1 は文字列のまま返す。どちらでも、読み込んだ値は `[DateTimeOffset]::Parse(<値の文字列>, [Globalization.CultureInfo]::InvariantCulture).ToUniversalTime()`（`DateTime` なら `[DateTimeOffset]::new($v.ToUniversalTime())`）に変換してから `[DateTimeOffset]::UtcNow` と比べる。保存は常に `yyyy-MM-ddTHH:mm:ssZ` の文字列。PC の時計が飛んだ場合の期限の正確さは保証しない。
- 「1 回使用」は `/api/enroll` の成功で消費する。ダウンロードは消費しない（ブートストラップ→zip→enroll の 3 回の要求を同じトークンで通すため）。
- `/api/enroll` が 4xx で失敗した場合は消費しない。
- 照合は `sha256(候補)` と保存値の定数時間比較（既存 `Test-TokenEqual` を流用）。

### 3.3 ブートストラップの 1 行コマンド

UI（認証済み）がトークンを発行した直後に、次の 2 形式を表示する（`<base>` は §4.1 の許可済みホストのうち、ハブの LAN IP。Tailscale 版も併記）。

```
irm "http://<base>:8766/download/setup-windows.ps1?t=<tok>" | iex
curl -fsSL "http://<base>:8766/download/setup-linux.sh?t=<tok>" | bash
```

- URL を引用符で囲む（PowerShell と bash の両方で安全に貼れるようにする）。
- `/download/setup-old-pc.ps1` は削除（404）。`/download/setup-windows.ps1` と `/download/setup-linux.sh` はトークン必須。
- 既存 `Get-NetworkInfo` の `WindowsSetupCmd`・`LinuxSetupCmd`（トークン無しの固定コマンド）は削除し、`/api/status` からも外す。

### 3.4 ブートストラップに埋め込む値と手順

server はブートストラップを生成するたびに、`Test-SetupZipStale` が真なら zip を作り直してから、次の値を埋め込む。**zip の取得（`/download/bridge-setup.zip`）では再生成しない**（m-13。ブートストラップの取得と zip の取得の間に作り直すと、埋め込んだハッシュと合わなくなるため）。zip が無いときだけ、zip の取得時にも作る（その場合はブートストラップ側のハッシュ不一致になり得るので、利用者はコマンドを再実行する）。

| 変数（PS / sh） | 値 |
|---|---|
| `$serverUrl` / `SERVER_URL` | 要求の Host ヘッダーから作った URL（§4.1 で許可済みのものだけがここに来る） |
| `$enrollToken` / `ENROLL_TOKEN` | 要求の `t`（形式検証済み） |
| `$zipSha256` / `ZIP_SHA256` | `state/dist/meshdeck-setup.zip` の SHA-256（小文字 hex 64 文字） |
| `$hubPubFingerprint` / `HUB_FPR` | ハブ公開鍵の `SHA256:<base64 パディング無し>`（`ssh-keygen -lf` と同じ表記。鍵行の 2 列目を base64 復号した blob の SHA-256） |
| `$targetHostId` / `TARGET_HOST_ID` | トークンの予約 `hostId`（空なら端末側で §2.3 により生成） |
| `$destRoot` / `DEST_ROOT` | Windows `Join-Path $env:USERPROFILE "meshdeck"`、Linux `"$HOME/meshdeck"`（§6） |

ブートストラップの手順（Windows・Linux 共通の論理。A が生成し、C のインストーラーが受ける）:

1. 管理者確認（Windows のみ。現状どおり）。
2. `GET $serverUrl/download/bridge-setup.zip?t=$enrollToken` を一時ファイルへ保存。
3. SHA-256 を計算し `$zipSha256` と比較。不一致なら展開せず終了 1: `ERROR: setup package hash mismatch (expected <64hex>, got <64hex>). Re-issue the command from the dashboard.`
4. `$destRoot` へ展開（Windows `Expand-Archive -Force`、Linux `unzip -o` または python3。現行と同じ手段）。
5. `$destRoot/hub.pub` の指紋を計算し、`$hubPubFingerprint` と比較。不一致なら終了 1。一致したら次を表示し、**利用者の確認を取る**:
   ```
   Hub SSH key fingerprint: SHA256:abcd...   (verify it matches the dashboard)
   Register this key to authorized_keys? [y/N]
   ```
   Windows は `Read-Host`、Linux は `read -r ans < /dev/tty`（`curl|bash` では標準入力がスクリプト本体のため）。`/dev/tty` を開けない環境では登録せず終了 1（自動承認の `--yes` は設けない。§8 U-03 の決定）。
   **答えが `y`・`Y`・`yes`（大小無視）以外（`N`・空入力・その他）なら、`Registration cancelled. Nothing was installed.` を表示して終了 1**。インストーラーも enroll も実行しない（トークンは未消費のまま。期限内なら同じコマンドを再実行できる）。登録だけを飛ばして続けることはしない（M-7。Windows の自鍵は `Register-PeerKey.ps1` が作るので、飛ばすと公開鍵が無く enroll が必ず失敗するため）。展開済みのファイルは消さない。
6. インストーラーを実行:
   - Windows: `Install-Bridge.ps1 -HostId $targetHostId`、続けて `Register-PeerKey.ps1 -HostId $targetHostId -PeerPubKeyPath "$destRoot\hub.pub"`
   - Linux: `install-bridge.sh --host-id "$TARGET_HOST_ID" --peer-pubkey "$DEST_ROOT/hub.pub" --hub-url "$SERVER_URL" --enroll-token "$ENROLL_TOKEN" --no-sleep`
7. 登録（enroll）: Windows はブートストラップ内（現行どおり）、Linux は `install-bridge.sh` 内（現行どおり）で `POST $serverUrl/api/enroll`。ヘッダー `X-MeshDeck-Enroll-Token: <tok>`、`Content-Type: application/json`。本文は §3.7（`hostId` を含める）。
8. 自分の公開鍵の指紋を表示し、「ダッシュボードの承認カードの指紋と同じか確かめてから承認」と案内して終了。
9. 旧展開先の検知（§6.1 M-6 の除外条件つき）は手順 6 のインストーラーが行う。ブートストラップは `$destRoot` が旧展開先と同じかその親子なら、展開せずに終了 1（`ERROR: destination overlaps the legacy repository`）。

### 3.5 シーケンス

```mermaid
sequenceDiagram
    autonumber
    actor U as 利用者
    participant UI as Dashboard UI (ハブのブラウザ, 127.0.0.1)
    participant S as dashboard/server.ps1 (ハブ)
    participant P as 新しいピア (管理者シェル)

    U->>UI: 「+ PC を追加」(platform, 任意で hostId)
    UI->>S: POST /api/enroll-tokens (X-MeshDeck-Token, Origin, JSON)
    S-->>UI: 201 {token(平文は 1 回だけ), id, expiresAt, commands, hubFingerprint}
    UI-->>U: 1 行コマンドとハブ鍵の指紋を表示
    U->>P: 1 行コマンドを貼る
    P->>S: GET /download/setup-windows.ps1?t=tok
    S->>S: トークン active 確認, zip 再生成(必要時), SHA-256 計算
    S-->>P: ブートストラップ (zipSha256, hubFingerprint, hostId を埋め込み)
    P->>S: GET /download/bridge-setup.zip?t=tok
    S-->>P: zip (state/dist/meshdeck-setup.zip)
    P->>P: SHA-256 照合 → 展開 → hub.pub の指紋照合
    P-->>U: 指紋を表示し y/N を尋ねる
    U->>P: y
    P->>P: Install-Bridge / install-bridge.sh (--host-id), hub.pub を authorized_keys へ
    P->>S: POST /api/enroll (X-MeshDeck-Enroll-Token, JSON, publicKey)
    S->>S: 入力検証・重複判定・トークン消費(used)
    S-->>P: 201 {pendingId, suggestedId, fingerprint}
    P-->>U: 自鍵の指紋を表示
    U->>UI: 承認カードの指紋を照合して「承認」
    UI->>S: POST /api/pending/approve
    S->>S: hosts.json 追記, state/keys/<id>.pub 保存, ssh config 同期, メッセージトークン発行
    S->>P: ssh <id> (標準入力で state/hub-link.json を書く)
    S-->>UI: 200 {host, msgTokenDelivered, manualLoginCommand?}
```

### 3.6 zip の中身（`Build-SetupZip`、担当 A2）

- 出力先: `state/dist/meshdeck-setup.zip`（一時ファイル `state/dist/.meshdeck-setup-<guid>.tmp` → 置換）。`state/dist/` は無ければ作る。`handoff/outgoing` は使わない。URL とダウンロード名は互換のため `bridge-setup.zip` のまま。
- エントリーはルート相対（`bridge/` 接頭辞を付けない）。

| 含める | 含めない |
|---|---|
| `pc.cmd` `pc.ps1` `pc.sh` | `tests/` |
| `lib/**` `runner/**` `setup/**` | `docs/`（ただしスキル文書 1 ファイル `docs/*SKILL.md` は含める。Linux インストーラーがコピーするため） |
| `config/hub-host.json`（下記。生成物） | `config/hosts.json`・`config/hosts.example.json` |
| `hub.pub`（ハブの `~/.ssh/id_ed25519_bridge.pub` の写し） | `state/`・`dashboard/`・`handoff/`・`.git*`・`*.log` |
| `MANIFEST.json`（下記。生成物） | トークン類（`dashboard/token.txt` 等） |

- `config/hosts.json` を含めない理由: 承認前の端末へ、全ホストのユーザー名・IP・MAC を配る必要がない（S2）。
- `config/hub-host.json`（ハブ 1 件だけ。MAC・engines は含めない）:

```json
{
  "version": 1,
  "id": "hub-pc",
  "host": {
    "hostname": "HUB-PC",
    "user": "your-user",
    "lan": "192.0.2.10",
    "tailscale": "hub-pc",
    "tailscaleIp": "",
    "sshPort": 22,
    "platform": "windows",
    "role": "hub",
    "dashboardPort": 8766
  }
}
```

- インストーラー（C、Windows・Linux とも）は `config/hub-host.json` を `config/hosts.json` に**マージ**する（無ければ作る）: キー `id` を追加または上書きし、他のエントリーで `role:"hub"` のものは `peer` に変えて警告する。既存の他エントリーは保持する（zip に hosts.json を入れないので、展開の `-Force` で利用者の hosts.json を潰さない）。
- `MANIFEST.json`: `{"version":1,"builtAt":"...","hubId":"hub-pc","files":[{"path":"pc.ps1","sha256":"..."}]}`（調査用。照合は zip 全体の SHA-256 で行う）。
- `Test-SetupZipStale` の監視対象: `pc.*`、`lib`・`runner`・`setup` 配下、`docs/*SKILL.md`、`config/hosts.json`（ハブ行が変わると hub-host.json が変わるため）、ハブ公開鍵。`tests` と `docs` 全体は外す。
- 監視対象のファイルが**削除**された場合は更新時刻で検出できないので、server の起動時に zip を 1 回無条件で作り直す（m-13）。起動後に削除されたものは次の起動まで反映されない（保証しない）。

### 3.7 `/api/enroll` の入力検証（担当 A2）

要求: `POST /api/enroll`、ヘッダー `X-MeshDeck-Enroll-Token`、`Content-Type: application/json`、本文 16 KiB 以下（超えたら 413 `payload_too_large`）。

```json
{
  "platform": "windows",
  "hostId": "win-peer",
  "hostname": "WIN-PEER",
  "user": "your-user",
  "lan": "192.0.2.11",
  "tailscale": "win-peer",
  "mac": "00:00:00:00:00:02",
  "os": "Microsoft Windows 11 Home",
  "publicKey": "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAI... WIN-PEER-bridge"
}
```

| 項目 | 必須 | 規則（前後空白を除いた後） | 違反時 |
|---|---|---|---|
| platform | 必須 | `windows` か `linux`。トークンの platform が `any` 以外なら一致必須 | 400 `invalid_platform` / 403 `platform_mismatch` |
| hostId | 任意 | `^[a-z0-9][a-z0-9-]{1,31}$`。トークンに予約 ID があれば一致必須。ハブ ID と同じなら拒否。既存のホスト ID と同じなら、トークンが `replace:true` でその ID を予約しているときだけ受ける（§3.10） | 400 `invalid_host_id` / 403 `host_id_mismatch` / 409 `id_is_hub` / 409 `host_exists` |
| hostname | 必須 | `^[A-Za-z0-9][A-Za-z0-9._-]{0,62}$` | 400 `invalid_hostname` |
| user | 必須 | `^[A-Za-z0-9._-]{1,32}$`（既存） | 400 `invalid_user` |
| lan | 任意 | `[System.Net.IPAddress]::TryParse` が真、45 文字以下。空なら接続元 IP（IPv4 写像は戻す） | 400 `invalid_lan` |
| tailscale | 任意 | `^[A-Za-z0-9][A-Za-z0-9-]{0,62}$`（短い名前のみ。FQDN は受けない）。送る側（Windows のブートストラップと `install-bridge.sh`）は `tailscale status --json` の `Self.DNSName` の先頭ラベル（最初の `.` まで）を送る。Linux の現行は `Self.HostName` を送っており、`_` や空白を含むと 400 になるので C2 で直す（m-9） | 400 `invalid_tailscale` |
| mac | 任意 | `^([0-9A-Fa-f]{2}[:-]){5}[0-9A-Fa-f]{2}$` | 400 `invalid_mac` |
| os | 任意 | 64 文字以下、制御文字（U+0000–U+001F、U+007F）を含まない | 400 `invalid_os` |
| publicKey | **必須**（現行は任意） | 改行を含まない、8192 文字以下、既存 `$SshPubKeyPattern` に一致、2 列目が base64 として復号できる | 400 `invalid_public_key` |
| 未知の項目 | — | 無視（保存しない） | — |

検証の順序: トークン（§3.2）→ 本文サイズ → JSON 解析 → 上表の上から順。最初の違反だけを返す。

重複時の挙動（**置換しない**。S4 の対策）:

- 新しい登録は常に新しい `pendingId` の別エントリーとして追加する。既存の登録待ちを消したり上書きしたりしない（現行の「同じ hostname/LAN の既存エントリーを除外」をやめる）。
- 既存の登録待ち・登録済みホストと **hostname、lan、または ID**（新エントリーの `requestedHostId`・`suggestedId` と、既存の登録待ちの同じ項目・登録済みホストの ID）が一致したら、新エントリーに `duplicateOf: ["<pendingId または hostId>", ...]` を付ける（M-4）。UI は黄色の「重複の可能性」表示を出す。
- 公開鍵の指紋が、既存の登録待ち、または `state/keys/*.pub` のどれかと一致したら 409 `duplicate_key`（トークンは消費しない）。**例外**: トークンが `replace:true` で予約した ID の `state/keys/<予約 ID>.pub` とだけ一致する場合は、409 にせず「更新」として受ける（§3.10）。
- 登録待ちが 20 件に達していたら 429 `pending_full`（古いものを押し出さない。トークンは消費しない）。
- 登録待ちのエントリーに `tokenId`、`fingerprint`、`duplicateOf`、`requestedHostId`、`updateOf`（§3.10。更新でなければ `null`）、`existingFingerprint`（`updateOf` があるとき、`state/keys/<id>.pub` の指紋。鍵ファイルが無ければ `null`）を追加で保存する。`suggestedId` は `requestedHostId` があればそれ、無ければ既存 `Get-SuggestedHostId`（その中の `"new-pc"` との比較は削除する。AC-03）。

保存の順序（m-12。fail closed）:

1. トークンに `usedAt`・`usedByPendingId` を入れて `state/enroll-tokens.json` を保存する。失敗したら 500 を返し、登録待ちには入れない（トークンは未消費のまま）。
2. 登録待ちを `state/pending-hosts.json` に保存する。失敗したら 500 を返す。このときトークンは used のまま残る（同じトークンでは再試行できない。利用者はトークンを再発行する）。
3. 201 を返す。

順序を逆にしない（登録待ちを先に保存してトークンの保存に失敗すると、同じトークンで何度でも登録待ちを作れてしまうため）。

応答 201:

```json
{ "ok": true, "pendingId": "3f2a9c1b7d4e", "suggestedId": "win-peer", "fingerprint": "SHA256:Q2xh...", "message": "Enrollment received. Approve it in the MeshDeck dashboard." }
```

### 3.8 UI での指紋表示と残存リスク

- トークン発行画面: ハブ鍵の指紋（`hubFingerprint`）を、コマンドの隣に表示する。
- 登録待ちカード: `fingerprint`、`sourceIp`、`duplicateOf` の警告、トークン ID を表示する。公開鍵の全文は折りたたむ。
- 残存リスク（本書は防げると約束しない）: 配布経路は平文 HTTP のため、LAN 上で通信を改ざんできる攻撃者はブートストラップ本体ごと差し替えられる。zip の SHA-256 照合が守るのは「ブートストラップと zip の組み合わせの整合」だけ。改ざんへの防御は、利用者が**ハブ鍵の指紋**（ハブ画面とピア画面）と**ピア鍵の指紋**（承認時）を目で照合することに依存する。HTTPS 化は範囲外（§8 U-01 の決定）。トークン発行画面には「通信は暗号化されていません。ハブ鍵とピア鍵の指紋を必ず照合してください」と 1 行出す。
- その他の残存リスク（本書は防げると約束しない）:
  - ハブ上の別プロセス・別利用者は、ループバックから `/api/status` を呼べば管理トークンを得られる（§4.3 の条件はブラウザ経由の読み出しを防ぐためのもの）。ハブの PC は利用者本人だけが使う前提。
  - 登録トークンのダウンロードは期限内なら何度でもでき、平文 HTTP を盗聴できる者は同じトークンで先に enroll し得る。承認時の指紋照合が頼り。
  - メッセージトークンの配送・利用は平文 HTTP。ピアが別の LAN にいると、同じ `hubLan` のアドレスを持つ別の機器へ送り得る（CLI は TCP が開いた先を選ぶため）。
  - 低速クライアント（ヘッダーを 1 バイトずつ送る）で server が止まる（現行から。§8 U-12）。
  - 承認の間（ssh config の同期と配送で最大約 30 秒）、server は他の要求に応えない（§8 U-07）。

### 3.9 登録トークンの API（担当 A2）

`POST /api/enroll-tokens`（管理トークン、状態変更）

```json
// 要求（replace は既存ホストの再登録のときだけ true。§3.10）
{ "platform": "linux", "hostId": "linux-peer", "replace": false }
// 応答 201
{
  "ok": true,
  "token": "enr_Zx3...（43 文字）",
  "id": "a1b2c3d4",
  "expiresAt": "2026-12-19T03:30:00Z",
  "hostId": "linux-peer",
  "platform": "linux",
  "hubFingerprint": "SHA256:abcd...",
  "commands": {
    "windows": "irm \"http://192.0.2.10:8766/download/setup-windows.ps1?t=enr_...\" | iex",
    "linux": "curl -fsSL \"http://192.0.2.10:8766/download/setup-linux.sh?t=enr_...\" | bash"
  },
  "commandsTailscale": { "windows": "...", "linux": "..." }
}
```

- `platform` 省略時は `any`。`hostId` は §3.7 の規則。ハブ ID と一致したら 409 `id_is_hub`。既存のホスト ID と一致したら、`replace:true` のときだけ発行し、それ以外は 409 `host_exists`。`replace:true` で `hostId` が無い・存在しない ID なら 400 `invalid_host_id`。応答とトークンの記録に `replace` を含める。
- ハブの Status が `none`・`ambiguous` なら 409 `hub_not_configured`。ハブ公開鍵が無ければ 409 `hub_key_missing`。
- `commands` は、ハブの `lan` があるときだけ入れる（空なら `null`。`127.0.0.1` のコマンドは作らない。m-14）。`commandsTailscale` は、ハブに `tailscale` か `tailscaleIp` があるときだけ入れる（無ければ `null`）。両方 `null` になるなら発行せず 409 `hub_address_missing`（トークンは作らない）。

`GET /api/enroll-tokens`（管理トークン）: `{ "ok": true, "tokens": [ {"id","platform","hostId","replace","createdAt","expiresAt","enrollExpiresAt","state":"active|enroll-only|used|expired|revoked","usedByPendingId"} ] }`（平文・ハッシュは返さない）。

`POST /api/enroll-tokens/revoke`（管理トークン、状態変更）: 要求 `{ "id": "a1b2c3d4" }` → 200 `{ "ok": true }`。無ければ 404 `token_not_found`。

#### UI の作業（`dashboard/index.html`、A2。M-3）

現行の UI には、トークン無しで動く前提の箇所がある。次のとおり撤去・置換する。

| 現行の箇所 | 問題 | 新しい扱い |
|---|---|---|
| ウィザード内で 1 行コマンドを組み立てる処理（トークン無しの `irm .../setup-windows.ps1` 等） | トークンが無いので 401 | 組み立てをやめ、`POST /api/enroll-tokens` の応答の `commands`／`commandsTailscale` をそのまま表示する（`null` の側は出さない）。隣に `hubFingerprint`、期限（`expiresAt`・`enrollExpiresAt`）、U-01 の 1 行警告を出す |
| `<a href="/download/bridge-setup.zip">` | `<a>` はヘッダーを送れず 401 | **削除**する（zip はブートストラップが取得する。手で取る必要はない） |
| `new-pc.pub` へのリンク | 404 になる | `/download/hub.pub` へのリンクに置き換える（認証なし） |
| `hubPubKeyPre`（ハブ公開鍵の表示欄。元データは `/api/status.newPcPubKey`） | `newPcPubKey` を削除するので空になる | 表示時に `GET /download/hub.pub` を取得して表示する。指紋は `/api/status.hub.fingerprint` |
| report-only 欄（`~/PCsetup/...install-bridge.sh --report-only` を案内） | 旧パス・トークン無し | `~/meshdeck/setup/install-bridge.sh --report-only --hub-url <url> --enroll-token <新しいトークン>` を、トークン発行後にだけ表示する |
| （新設）「既存のピアを更新」 | — | ホスト一覧から ID を選び、`replace:true` で発行する（§3.10） |
| （新設）トークン一覧 | — | `GET /api/enroll-tokens` の一覧と「失効」ボタン（`/api/enroll-tokens/revoke`） |
| 登録待ちカードの承認 | 既存 ID を確認なしに上書きする（M-4） | `updateOf` があるか、`suggestedId` が既存 ID と同じなら、`existingFingerprint` と `fingerprint` を並べて表示し（同じなら「鍵は同じ（更新）」、違えば赤で「鍵が変わります」）、確認後に `overwrite:true` を付けて承認する |

### 3.10 既存ピアの再登録（B-2）

既存ピアを新しい展開先へ移すときや、PC を入れ直したときに、同じホスト ID のまま登録し直す仕組み。手順は §6.2。

- 発行: `POST /api/enroll-tokens` に `{ "hostId": "<既存 ID>", "replace": true }`。トークンに `replace:true` と予約 ID が記録される。
- enroll: `hostId` が予約 ID と同じなら、既存のホスト ID と同じでも 409 `host_exists` にしない。公開鍵の指紋が `state/keys/<予約 ID>.pub` と一致しても 409 `duplicate_key` にしない（他の ID の鍵・他の登録待ちと一致したら従来どおり 409）。登録待ちに `updateOf:"<予約 ID>"` と `existingFingerprint` を付ける。
- 承認: `updateOf` のある登録待ちも、既存 ID への承認なので `overwrite:true` が要る（§1.5）。UI は旧・新の指紋を並べる。承認すると hosts.json の行は §1.5 のマージ規則で更新し（`bridgePath` などは残る）、`state/keys/<id>.pub` を新しい鍵で置き換え、メッセージトークンを発行し直して配送する（旧トークンは失効）。
- 予約なし（`replace` 無し）のトークンで既存の PC を登録すると、COMPUTERNAME から作った別の ID（例 `desktop-xxxx`）の新規ホストになる。これを避けるため、UI の「既存のピアを更新」を使う。
- ホストを削除（`/api/hosts/remove`）した PC は、`state/keys/<id>.pub` も消えるので（§1.5）、通常の新規登録で 409 にならない。

