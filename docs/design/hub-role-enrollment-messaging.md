# 設計書: ハブ特定・登録トークン・API セキュリティ・エージェント間メッセージ

- 対象: MeshDeck（リポジトリ直下に `bridge/*` を移動した**後**のパスで記述する）
- 作業区分: C（文書）。この設計書に基づく製造は A（利用者に影響する製品コード）
- 実装担当: A＝dashboard、B＝PowerShell CLI、C＝Linux CLI・インストーラー（§7）
- 移植元: `hub/server.ps1` の `/api/messages`（`hub/` は削除予定）
- 書かない約束: 応答時間の絶対値、ネットワーク盗聴・改ざんへの完全な耐性（§3.8 の残存リスク参照）

## 0. 用語とパス

| 用語 | 意味 |
|---|---|
| ルート | MeshDeck の展開先。開発時はリポジトリ直下。既定の展開先は Windows `%USERPROFILE%\meshdeck`、Linux `~/meshdeck`（§6） |
| ハブ | dashboard（`dashboard/server.ps1`、既定 TCP 8766）を動かす 1 台 |
| ピア | ハブ以外のホスト |
| ホスト ID | `config/hosts.json` の `hosts` のキー。新規作成時の形式は `^[a-z0-9][a-z0-9-]{1,31}$`（既存 `$NewHostIdPattern`） |
| 管理トークン | `dashboard/token.txt`（既存。32 hex）。UI と管理 API 用 |
| 登録トークン | §3。新規ピアの導入 1 回分。TTL 30 分・1 回使用 |
| メッセージトークン | §5.6。ピアごとのメッセージ API 専用トークン |

移動後の主なパス: `pc.ps1` `pc.cmd` `pc.sh` `lib/Capability.psm1` `runner/agent-runner.ps1` `dashboard/{server.ps1,index.html,start-dashboard.ps1,token.txt}` `setup/{Install-Bridge.ps1,Register-PeerKey.ps1,install-bridge.sh,Test-Bridge.ps1,Create-Shortcut.ps1}` `config/hosts.json` `state/` `docs/` `tests/`。
`dashboard/server.ps1` の `$BridgeRoot` は「`dashboard` の親」＝ルートのまま（変数名の改名は任意）。`$OutgoingDir`（`<ルートの親>/handoff/outgoing`）は廃止し、`state/dist/` を使う（§3.6）。

---

## 1. ハブ特定

### 1.1 規則

`config/hosts.json` の `hosts` のうち、`role`（前後空白を除き小文字化）が `"hub"` のエントリーがハブ。`role` の有効値は `hub` と `peer`。欠落・空・その他の値は `peer` とみなす（その他の値は警告を 1 回出す）。

### 1.2 解決関数（`lib/Capability.psm1`、担当 B。server と pc の双方が使う）

```powershell
function Get-HubHost {
    [CmdletBinding()]
    param(
        [object]$Config = $null,          # 省略時は Get-BridgeHosts で config/hosts.json を読む
        [switch]$Strict                   # 指定時、Status が ok/legacy 以外なら例外を投げる
    )
    # 戻り値 [PSCustomObject]:
    #   Status     : 'ok' | 'legacy' | 'none' | 'ambiguous'
    #   Hub        : Get-NormalizedHosts の 1 要素（Name, Hostname, LanIp, TailscaleHost, TailscaleIp, SshPort, Platform, Role, Raw）または $null
    #   HubId      : string（Hub.Name）または ''
    #   Candidates : string[]（ambiguous のとき role:"hub" の ID 一覧、それ以外は空）
    #   Message    : 人が読む説明（警告・エラー表示用）
}

function Get-HubDashboardPort { param([object]$Hub) }   # Hub.Raw.dashboardPort（1..65535 の整数）、無ければ 8766

function Test-IsSelfHost {                               # 自ホスト判定（§2.2）
    param([Parameter(Mandatory)][object]$HostEntry, [string]$SelfHostId = '')
}

function Resolve-SelfHostId {                            # §2.2 の順序で自ホスト ID を返す。見つからなければ ''
    param([string]$Explicit = '')
}

function ConvertTo-HostId {                              # §2.3
    param([Parameter(Mandatory)][string]$Hostname)
}
```

- `Get-NormalizedHosts` の `Role` は既に `role` を読んでいる。ここで小文字化・`hub|peer` への正規化を追加する（既存の呼び出し元は `Role` を表示にしか使っていないので互換）。
- server は起動時に `Import-Module lib/Capability.psm1` を行う（現状は `/api/refresh-quota` で遅延 import しているだけ）。server 内の `Get-NetworkInfo`、`Get-HostsStatusList` の role 判定、`/api/hosts/gui`・`/api/hosts/ssh` の `isTargetLocal` 判定（現行 `$targetId -eq "new-pc"`）は、すべて `Get-HubHost` / `Test-IsSelfHost` に置き換える。
- Linux 側（`pc.sh`、担当 C）は同じ規則を `jq` で実装する: `resolve_hub_host`（標準出力に hub ID。終了コード 0=ok/legacy、3=none、4=ambiguous）。

### 1.3 境界条件表

| # | hosts.json の状態 | Status | Hub | server の挙動 | CLI（`pc msg` 等）の挙動 |
|---|---|---|---|---|---|
| H1 | `role:"hub"` がちょうど 1 件 | ok | その 1 件 | 通常動作 | 通常動作 |
| H2 | `role:"hub"` が 0 件、`new-pc` があり `role` が欠落または空 | legacy | `new-pc` | 通常動作＋起動ログに警告 `hub resolved by legacy id 'new-pc'; add "role":"hub"` を 1 回。`/api/status.hub.status="legacy"`、UI に移行を促す黄色の帯 | 通常動作。stderr に同じ警告を 1 回 |
| H3 | `role:"hub"` が 0 件、`new-pc` に `role:"peer"` が明示 | none | $null | H4 と同じ | H4 と同じ |
| H4 | `role:"hub"` が 0 件、`new-pc` も無い | none | $null | 起動はする。`Get-NetworkInfo` は LAN=`127.0.0.1`・TS=`$env:COMPUTERNAME` 小文字（現状と同じ代替値）。登録トークン発行は 409 `hub_not_configured`。UI に赤の帯「ハブが未設定」 | `pc msg *` は終了コード 3、`ERROR: hub not configured (set "role":"hub" in config/hosts.json)` |
| H5 | `role:"hub"` が 2 件以上 | ambiguous | $null | H4 と同じ扱い＋`Candidates` をエラー文に含める | 終了コード 3、候補 ID を表示 |
| H6 | `role:"hub"` が 1 件、かつ `new-pc` が role 無しで存在 | ok | role:"hub" の方 | `new-pc` は peer | 同左 |
| H7 | `role:"HUB "` のような大小・空白違い | ok | 正規化して 1 件 | 通常 | 通常 |
| H8 | `role:"master"` など未知の値 | （そのエントリーは peer） | — | 警告 1 回 | 警告 1 回 |
| H9 | hosts.json が無い・JSON 不正 | none | $null | H4 と同じ（既存 `Read-HostsConfig` の扱いに従う） | 終了コード 3 |

### 1.4 移行コード（H2）の明示

H2 の分岐は `Get-HubHost` の中の 1 か所だけに置き、次の目印コメントを付ける。他の場所で `"new-pc"` を比較してはならない（§6.3 の限定リスト）。

```powershell
# MIGRATION(legacy-hub-id): role 無しの 'new-pc' をハブとみなす。hosts.json に role:"hub" が入れば不要。
```

### 1.5 書き込み系の制約（担当 A）

- `/api/hosts/add`・`/api/pending/approve` で作る・変えるエントリーの `role` は既定 `peer`。`role:"hub"` を指定できるのは、現在の Status が `none` のときだけ（それ以外は 409 `hub_already_exists`）。
- ハブ ID のエントリーを `/api/hosts/remove` で消す操作は 409 `cannot_remove_hub`。
- `/api/pending/approve` の `id` がハブ ID と一致したら 409 `id_is_hub`（現行の `"cannot overwrite hub id 'new-pc'"` を置き換える）。

---

## 2. ピア ID（`-Role new|old` の廃止）

### 2.1 引数の新旧

| 対象（担当） | 旧 | 新 |
|---|---|---|
| `setup/Install-Bridge.ps1`（C） | `-Role new\|old`（未指定時は hosts.json の `new-pc`/`old-pc` の hostname で自動判定） | `-HostId <id>`。未指定時は §2.2 の順序で解決し、解決できなければ終了 2「`-HostId <id>` を指定」。`-Role` を渡されたら終了 2「`-Role` は廃止。`-HostId <id>` を使う」（隠しパラメーターとして受けて案内するだけ） |
| `setup/Register-PeerKey.ps1`（C） | `-Role new\|old` / `-HostId` | `-HostId` のみ。`-Role` は同上の案内で終了 2 |
| `setup/install-bridge.sh`（C） | （ID の概念なし） | `--host-id <id>` を追加。未指定時は `hostname -s` から §2.3 の規則で作る。`--enroll-token <tok>`（環境変数 `MESHDECK_ENROLL_TOKEN` でも可）を追加 |
| Windows ブートストラップ（A が生成） | `?role=new\|old&host=<id>`、`$bridgeRole` | `?t=<登録トークン>` のみ。ホスト ID はトークンに予約されていればそれ、無ければ `$env:COMPUTERNAME` から §2.3 で生成して `-HostId` に渡す。`role`・`host` クエリは無視 |
| Linux ブートストラップ（A が生成） | — | 同上。`--host-id` を渡す |
| `/api/peer-key` の body（A） | `hostId` または `role:"old"\|"new"` | `hostId` 必須。`role` は無視し、`hostId` 欠落は 400 `host_id_required` |
| `pc.ps1` / `pc.sh` のヘルプ例（B / C） | `old-pc` / `new-pc` | `win-peer` / `hub-pc` / `linux-peer`（hosts.example.json の ID） |

### 2.2 自ホスト ID の解決順序（`Resolve-SelfHostId`、Linux は `resolve_self_host_id`）

1. 明示の引数（`-HostId` / `--host-id`）
2. `state/hub-link.json` の `hostId`（§5.6。承認時にハブが書く。承認で ID が変わっても正しい値になる）
3. `state/self.json` の `hostId`（インストーラーが書く。形式 `{"version":1,"hostId":"win-peer","writtenAt":"2026-12-19T00:00:00Z"}`）
4. `config/hosts.json` の各エントリーの `hostname` が `$env:COMPUTERNAME`（Linux は `hostname -s`）と大小無視で一致する最初の ID
5. 見つからなければ `''`（呼び出し側がエラーにする）

`Test-IsSelfHost -HostEntry $h -SelfHostId $id` は「`$h.Name -eq $id`（$id が空でないとき）」または「`$h.Hostname` が自ホスト名と大小無視で一致」で `$true`。

### 2.3 ホスト名から ID を作る規則（`ConvertTo-HostId`。A のブートストラップ生成と C の sh 実装も同じ規則を写す）

小文字化 → `[^a-z0-9-]` を `-` に → 連続する `-` を 1 つに → 先頭末尾の `-` を除く → 32 文字に切る → 末尾の `-` を除く → 2 文字未満なら `host-` ＋小文字 hex 6 文字（乱数）。

例: `WIN-PEER` → `win-peer`、`Kento_PC.local` → `kento-pc-local`、`_` → `host-3fa91c`。

### 2.4 ssh config 生成で自分を除外する規則（`Register-PeerKey.ps1`・`install-bridge.sh`、担当 C）

- `config/hosts.json` の全エントリーについて、`Test-IsSelfHost` が真のものはスキップ（現行の `$peerId -ieq $selfHostId` に加えて hostname 一致も除外）。
- 自ホスト ID が解決できないときは、hostname 一致だけで除外して続行し、警告を出す（ssh config の生成自体は止めない）。
- ピアの hosts.json がハブ 1 件だけ（§3.6）のときは、ssh config がハブ 1 件だけになるのが正常。

### 2.5 鍵ファイル名の移行

| 場所 | 旧 | 新 | 移行の処理（担当） |
|---|---|---|---|
| ハブの自鍵（ローカル） | `~/.ssh/id_ed25519_bridge{,.pub}` | **変更しない** | なし（既存ピアの authorized_keys は鍵の中身で照合されるため、名前を変える利点がない） |
| ハブ公開鍵の配布名（zip 内・ダウンロード名） | `new-pc.pub` | `hub.pub` | zip 生成と `/download/hub.pub`（A）。`/download/new-pc.pub` は削除（404） |
| ピアの展開先にある配布鍵 | `<展開先>/new-pc.pub` | `<ルート>/hub.pub` | ブートストラップとインストーラーが `hub.pub` を読む（A・C） |
| ハブが保存するピア公開鍵 | `state/old-pc.pub`（旧単一ファイル） | `state/keys/old-pc.pub` | server 起動時の `Move-LegacyKeyFiles`（A）: `state/keys/old-pc.pub` が無ければ移動。あれば中身を比較し、同じなら旧ファイルを削除、違えば旧ファイルを残してログに警告。`Save-PeerPublicKey` は旧ファイルへの二重書きをやめ、`Get-KeyFilePath` の旧ファイル参照も削除 |
| 〃 | `state/keys/<id>.pub` | 変更なし | — |
| ピアの自鍵 | `~/.ssh/id_ed25519_bridge{,.pub}` | 変更しない | — |

---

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
      "platform": "windows",
      "hostId": "win-peer",
      "usedAt": null,
      "usedByPendingId": null,
      "revokedAt": null
    }
  ]
}
```

- `id`: 8 hex。ログ・UI にはこれだけを出す（平文トークンをログに出さない。`?t=` を含む生のリクエスト行もログに出さない）。
- `platform`: `windows|linux|any`。`hostId`: 予約 ID（任意。空文字可）。
- 書き込みは既存 `Save-PendingHostsList` と同じ「一時ファイル→置換」。書き込みのたびに、期限切れ・使用済み・失効済みから 24 時間を過ぎたものを削除する。
- 有効なトークン（未使用・未失効・期限内）は同時に最大 10 件。11 件目の発行は 429 `too_many_tokens`。

### 3.2 状態と有効性

| 状態 | 条件 | ダウンロード（`/download/setup-windows.ps1`、`/download/setup-linux.sh`、`/download/bridge-setup.zip`） | `/api/enroll` |
|---|---|---|---|
| active | 未使用・未失効・`now < expiresAt` | 可（何回でも） | 可（成功で used へ） |
| used | `usedAt` あり | 403 `token_used` | 403 `token_used` |
| expired | `now >= expiresAt` | 403 `token_expired` | 403 `token_expired` |
| revoked | `revokedAt` あり | 403 `token_revoked` | 403 `token_revoked` |
| 不明 | 欠落・形式違反・ハッシュ不一致 | 401 `token_invalid` | 401 `token_invalid` |

- 状態の判定順は revoked → used → expired（複数に当たるときは先のものを返す）。
- TTL は発行から 30 分。延長しない（§8 U-02）。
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

server はブートストラップを生成するたびに、`Test-SetupZipStale` が真なら zip を作り直してから、次の値を埋め込む。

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
   Windows は `Read-Host`、Linux は `read -r ans < /dev/tty`（`curl|bash` では標準入力がスクリプト本体のため）。`/dev/tty` を開けない環境では登録せず終了 1（自動承認の `--yes` は設けない。§8 U-03）。
6. インストーラーを実行:
   - Windows: `Install-Bridge.ps1 -HostId $targetHostId`、続けて `Register-PeerKey.ps1 -HostId $targetHostId -PeerPubKeyPath "$destRoot\hub.pub"`
   - Linux: `install-bridge.sh --host-id "$TARGET_HOST_ID" --peer-pubkey "$DEST_ROOT/hub.pub" --hub-url "$SERVER_URL" --enroll-token "$ENROLL_TOKEN" --no-sleep`
7. 登録（enroll）: Windows はブートストラップ内（現行どおり）、Linux は `install-bridge.sh` 内（現行どおり）で `POST $serverUrl/api/enroll`。ヘッダー `X-MeshDeck-Enroll-Token: <tok>`、`Content-Type: application/json`。本文は §3.7（`hostId` を含める）。
8. 自分の公開鍵の指紋を表示し、「ダッシュボードの承認カードの指紋と同じか確かめてから承認」と案内して終了。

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

### 3.6 zip の中身（`Build-SetupZip`、担当 A）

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

### 3.7 `/api/enroll` の入力検証（担当 A）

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
| hostId | 任意 | `^[a-z0-9][a-z0-9-]{1,31}$`。トークンに予約 ID があれば一致必須。ハブ ID と同じなら拒否 | 400 `invalid_host_id` / 403 `host_id_mismatch` / 409 `id_is_hub` |
| hostname | 必須 | `^[A-Za-z0-9][A-Za-z0-9._-]{0,62}$` | 400 `invalid_hostname` |
| user | 必須 | `^[A-Za-z0-9._-]{1,32}$`（既存） | 400 `invalid_user` |
| lan | 任意 | `[System.Net.IPAddress]::TryParse` が真、45 文字以下。空なら接続元 IP（IPv4 写像は戻す） | 400 `invalid_lan` |
| tailscale | 任意 | `^[A-Za-z0-9][A-Za-z0-9-]{0,62}$`（短い名前のみ。FQDN は受けない） | 400 `invalid_tailscale` |
| mac | 任意 | `^([0-9A-Fa-f]{2}[:-]){5}[0-9A-Fa-f]{2}$` | 400 `invalid_mac` |
| os | 任意 | 64 文字以下、制御文字（U+0000–U+001F、U+007F）を含まない | 400 `invalid_os` |
| publicKey | **必須**（現行は任意） | 改行を含まない、8192 文字以下、既存 `$SshPubKeyPattern` に一致、2 列目が base64 として復号できる | 400 `invalid_public_key` |
| 未知の項目 | — | 無視（保存しない） | — |

検証の順序: トークン（§3.2）→ 本文サイズ → JSON 解析 → 上表の上から順。最初の違反だけを返す。

重複時の挙動（**置換しない**。S4 の対策）:

- 新しい登録は常に新しい `pendingId` の別エントリーとして追加する。既存の登録待ちを消したり上書きしたりしない（現行の「同じ hostname/LAN の既存エントリーを除外」をやめる）。
- 既存の登録待ち・登録済みホストと hostname または lan が一致したら、新エントリーに `duplicateOf: ["<pendingId または hostId>", ...]` を付ける。UI は黄色の「重複の可能性」表示を出す。
- 公開鍵の指紋が、既存の登録待ち、または `state/keys/*.pub` のどれかと一致したら 409 `duplicate_key`（トークンは消費しない）。
- 登録待ちが 20 件に達していたら 429 `pending_full`（古いものを押し出さない。トークンは消費しない）。
- 登録待ちのエントリーに `tokenId`、`fingerprint`、`duplicateOf`、`requestedHostId` を追加で保存する。`suggestedId` は `requestedHostId` があればそれ、無ければ既存 `Get-SuggestedHostId`。

応答 201:

```json
{ "ok": true, "pendingId": "3f2a9c1b7d4e", "suggestedId": "win-peer", "fingerprint": "SHA256:Q2xh...", "message": "Enrollment received. Approve it in the MeshDeck dashboard." }
```

### 3.8 UI での指紋表示と残存リスク

- トークン発行画面: ハブ鍵の指紋（`hubFingerprint`）を、コマンドの隣に表示する。
- 登録待ちカード: `fingerprint`、`sourceIp`、`duplicateOf` の警告、トークン ID を表示する。公開鍵の全文は折りたたむ。
- 残存リスク（本書は防げると約束しない）: 配布経路は平文 HTTP のため、LAN 上で通信を改ざんできる攻撃者はブートストラップ本体ごと差し替えられる。zip の SHA-256 照合が守るのは「ブートストラップと zip の組み合わせの整合」だけ。改ざんへの防御は、利用者が**ハブ鍵の指紋**（ハブ画面とピア画面）と**ピア鍵の指紋**（承認時）を目で照合することに依存する。HTTPS 化は範囲外（§8 U-01）。

### 3.9 登録トークンの API（担当 A）

`POST /api/enroll-tokens`（管理トークン、状態変更）

```json
// 要求
{ "platform": "linux", "hostId": "linux-peer" }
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

- `platform` 省略時は `any`。`hostId` は §3.7 の規則。既存のホスト ID・ハブ ID と一致したら 409 `host_exists` / `id_is_hub`。
- ハブの Status が `none`・`ambiguous` なら 409 `hub_not_configured`。ハブ公開鍵が無ければ 409 `hub_key_missing`。
- `commandsTailscale` は、ハブに `tailscale` か `tailscaleIp` があるときだけ入れる（無ければ `null`）。

`GET /api/enroll-tokens`（管理トークン）: `{ "ok": true, "tokens": [ {"id","platform","hostId","createdAt","expiresAt","state":"active|used|expired|revoked","usedByPendingId"} ] }`（平文・ハッシュは返さない）。

`POST /api/enroll-tokens/revoke`（管理トークン、状態変更）: 要求 `{ "id": "a1b2c3d4" }` → 200 `{ "ok": true }`。無ければ 404 `token_not_found`。

---

## 4. API セキュリティ

### 4.1 Host ヘッダーの許可リスト（全ルート共通、担当 A）

関数 `Test-AllowedHostHeader -HostHeader <string>` → `$true/$false`。許可リストは `Get-AllowedHostNames` が要求ごとに作る（hosts.json の更新を反映するため）。

- 形式: `name` または `name:port`（IPv6 は `[addr]` または `[addr]:port`）。`port` があれば `$Port`（既定 8766）と一致必須。`port` が無いのは `$Port -eq 80` のときだけ許す。
- 許可する `name`（大小無視）:
  1. `127.0.0.1`、`localhost`、`[::1]`
  2. ハブの `lan`、`tailscaleIp`（`Get-HubHost` の Hub）
  3. ハブの `tailscale`（短い名前）と、`<tailscale>.` で始まり `.ts.net` で終わる名前（MagicDNS の FQDN）
  4. このマシンの稼働中インターフェースの IPv4/IPv6 アドレス（`[System.Net.NetworkInformation.NetworkInterface]::GetAllNetworkInterfaces()` から列挙。hosts.json の `lan` が古いときの救済）
  5. `$env:COMPUTERNAME`（大小無視）
- Host ヘッダーが無い・空 → 400 `host_required`。許可外 → 421 `host_not_allowed`（本文は JSON）。ログは `Rejected Host '<値を 64 文字まで>' from <ip>`。
- 判定は、接続元 IP の許可（既存 `Test-AllowedClientIP`）の直後、ルーティングの前に行う。`/api/health` も対象（DNS リバインディングで内容を読ませないため）。
- 既存 `Get-SanitizedServerUrl` は、許可済みの Host だけが来る前提になる（フォールバックは残す）。

### 4.2 状態変更系の追加条件（担当 A）

状態変更系＝表 4.5 の「状態変更」列が ○ のルート（すべて POST）。

1. **Origin**: ヘッダーがあれば、`http://` ＋ その要求の Host ヘッダーの値と完全一致（大小無視）必須。`Origin: null` は拒否。違えば 403 `origin_mismatch`。ヘッダーが無い要求（CLI の `irm`、`curl`、`Invoke-RestMethod`）は通す。
2. **Content-Type**: `application/json` で始まる（`; charset=utf-8` 等の付加は可、大小無視）こと。違えば 415 `unsupported_media_type`。これで `text/plain` の単純リクエスト（S1）を止める。
3. **認証はヘッダーのみ**: 管理トークンは `X-MeshDeck-Token`（移行のため `X-Bridge-Token` も受ける。§6.3）。**クエリ `?token=` は認証に使わない**（URL・履歴・ログに残るため）。登録トークンだけは、`/download/*` に限りクエリ `t` を受ける（`irm`/`curl` の 1 行で渡すため）。
4. **ループバックの無条件認証を廃止**: `Test-Authorized` から `if (Test-IsLocalhost $RemoteIp) { return $true }` を削除する。ループバックでもトークンが要る。UI は §4.3 で取得したトークンをヘッダーで送る。
5. `OPTIONS` などの未定義メソッドには 405 `method_not_allowed`。CORS ヘッダーは一切返さない（カスタムヘッダー付きのクロスオリジン要求は、ブラウザの事前確認で止まる）。

### 4.3 `/api/status` がトークンを返す条件と UI の取得方法

`/api/status.token` に管理トークンを入れるのは、次を**すべて**満たすときだけ。それ以外は `""`。

- 接続元がループバック（`Test-IsLocalhost`）
- Host ヘッダーの name が `127.0.0.1`、`localhost`、`[::1]` のいずれか（ポートは §4.1 どおり）
- `Origin` が無いか、`http://<Host ヘッダーの値>` と一致
- `Sec-Fetch-Site` が無いか、`same-origin`

UI（担当 A、`dashboard/index.html`）:

- 起動時に `GET /api/status` を呼び、`token` が空でなければメモリーの `state.token` に入れる（localStorage へは保存しない。ループバックなら毎回取り直せるため）。
- 非ループバック（LAN から開いた場合）は、現行どおり入力欄で受けて localStorage に保存する。
- URL に `?token=` があれば、読んで `state.token` と localStorage に入れた**直後に** `history.replaceState(null, "", location.pathname + location.hash)` で URL から消す（`token` 以外のクエリも残さない）。
- すべての API 呼び出しは `X-MeshDeck-Token` ヘッダーで送る。POST は `Content-Type: application/json` を付ける。
- localStorage のキー: `meshdeck_dashboard_token`。旧キー `pc_bridge_dashboard_token`・`pc_bridge_token` は、読んだら新キーへ移して削除。

### 4.4 RustDesk パスワードの表示はローカル限定

`/api/hosts/rustdesk-password/reveal` に `if (-not $isLocal) { 403 local_only }` を追加する（`/api/hosts/rustdesk-password/setup` と同じ扱い）。UI は非ローカルでは「表示」ボタンを無効にし、「ハブ PC の画面でのみ表示できます」と書く。

### 4.5 全ルートの一覧

現行 `bridge/dashboard/server.ps1`（移動後 `dashboard/server.ps1`）のルート分岐は **24 件**（パスの別名を含めると 26 パス。別名は `/` と `/index.html`、`/download/setup-old-pc.ps1` と `/download/setup-windows.ps1`）。これに新設 **7 件**を加え、2 件（#6 と #7 の別名）を削除する。下表は現行 24 行＋新設 7 行＋フォールバック 1 行＝**32 行**。

記号: 管理＝管理トークン（`X-MeshDeck-Token`）、登録＝登録トークン、メッセージ＝メッセージトークン（§5.6）。「ローカル」は接続元ループバック必須。全ルートで、既存の接続元 IP 制限と §4.1 の Host 検証を先に行う。

| # | メソッド パス | 現状の認証 | 新しい認証 | トークン種別 | ローカル限定 | 状態変更（§4.2 適用） | 備考 |
|---|---|---|---|---|---|---|---|
| 1 | GET /api/health | なし | なし | — | — | — | `service` 値の改名のみ（§6.1） |
| 2 | GET /favicon.ico | なし | なし | — | — | — | |
| 3 | GET / ・ /index.html | なし | なし | — | — | — | HTML 自体に秘密は無い |
| 4 | GET /api/status | なし（ループバックは認証扱い、token をローカルに返す） | なし（機微な項目は管理トークン時のみ） | 管理（任意） | token の返却のみ §4.3 | — | 未認証時は公開鍵本文・ユーザー名等を伏せる（現行の `-Authorized` の扱いを継続）。`windowsSetupCmd`・`linuxSetupCmd`・`newPcPubKey`・`oldPcPubKeyUploaded`・`oldPcPubKey`・`registerCommand` を削除し、`hub: {status, id, fingerprint}` を追加 |
| 5 | GET /download/bridge-setup.zip | なし | 登録（クエリ `t`）または管理（ヘッダー） | 登録／管理 | — | — | §3.6 |
| 6 | GET /download/new-pc.pub | なし | **削除**（404） | — | — | — | #25 へ |
| 7 | GET /download/setup-windows.ps1（別名 setup-old-pc.ps1） | なし | 登録（クエリ `t`）必須 | 登録 | — | — | 別名 `setup-old-pc.ps1` は**削除** |
| 8 | GET /download/setup-linux.sh | なし | 登録（クエリ `t`）必須 | 登録 | — | — | |
| 9 | POST /api/enroll | なし | 登録（ヘッダー `X-MeshDeck-Enroll-Token`） | 登録 | — | ○ | §3.7 |
| 10 | POST /api/pending/approve | 管理 | 管理 | 管理 | — | ○ | メッセージトークンの発行・配送を追加（§5.6） |
| 11 | POST /api/pending/dismiss | 管理 | 管理 | 管理 | — | ○ | |
| 12 | POST /api/peer-key | 管理 | 管理 | 管理 | — | ○ | `hostId` 必須（§2.1） |
| 13 | POST /api/hosts/add | 管理 | 管理 | 管理 | — | ○ | §1.5 |
| 14 | POST /api/hosts/remove | 管理 | 管理 | 管理 | — | ○ | §1.5。削除時にそのホストのメッセージトークンも消す |
| 15 | POST /api/refresh-quota | 管理 | 管理 | 管理 | — | ○ | |
| 16 | POST /api/hosts/probe | 管理 | 管理 | 管理 | — | ○ | |
| 17 | POST /api/hosts/wake | 管理 | 管理 | 管理 | — | ○ | |
| 18 | POST /api/hosts/ide | 管理＋ローカル | 管理＋ローカル | 管理 | ○ | ○ | |
| 19 | POST /api/hosts/gui | 管理＋ローカル | 管理＋ローカル | 管理 | ○ | ○ | |
| 20 | POST /api/hosts/rustdesk-password/setup | 管理＋ローカル | 管理＋ローカル | 管理 | ○ | ○ | |
| 21 | POST /api/hosts/rustdesk-password/reveal | 管理（非ローカル可） | 管理＋**ローカル** | 管理 | ○ | ○ | §4.4 |
| 22 | POST /api/hosts/ssh | 管理＋ローカル | 管理＋ローカル | 管理 | ○ | ○ | |
| 23 | POST /api/runs/start | 管理 | 管理 | 管理 | — | ○ | |
| 24 | GET /api/runs/{runId} | 管理 | 管理 | 管理 | — | — | |
| 25 | GET /download/hub.pub | （新設） | なし | — | — | — | 公開鍵は秘密ではない。指紋照合用 |
| 26 | POST /api/enroll-tokens | （新設） | 管理 | 管理 | — | ○ | §3.9 |
| 27 | GET /api/enroll-tokens | （新設） | 管理 | 管理 | — | — | §3.9 |
| 28 | POST /api/enroll-tokens/revoke | （新設） | 管理 | 管理 | — | ○ | §3.9 |
| 29 | GET /api/messages | （新設） | 管理 または メッセージ | 管理／メッセージ | — | — | §5.3 |
| 30 | POST /api/messages | （新設） | 管理 または メッセージ | 管理／メッセージ | — | ○ | §5.4 |
| 31 | POST /api/hosts/msg-token | （新設） | 管理 | 管理 | — | ○ | §5.6（発行し直し・配送） |
| 32 | （上記以外のすべて） | 404 | 404 `not_found` | — | — | — | 既存のフォールバック。未定義メソッドは 405（§4.2） |

検査の順序: 接続元 IP（403）→ Host（400/421）→ 状態変更系の Origin（403）・Content-Type（415）→ トークン（401/403）→ ローカル限定（403 `local_only`）→ 本文の検証。

メッセージトークン（`msg_` で始まる）は #29・#30 以外では管理トークンとして扱わない（401）。

### 4.6 エラー応答の形式

新設・変更したエラーは `{"ok":false,"error":"<機械可読コード>","message":"<人向けの説明（任意）>"}`。既存ルートの既存エラー文字列（`"unauthorized"`、`"invalid id"` 等）は変えない（UI とテストの互換）。

| HTTP | error | 発生箇所 |
|---|---|---|
| 400 | `host_required` | §4.1 |
| 421 | `host_not_allowed` | §4.1 |
| 403 | `origin_mismatch` | §4.2 |
| 415 | `unsupported_media_type` | §4.2 |
| 405 | `method_not_allowed` | §4.2 |
| 401 | `unauthorized`（既存。管理） / `token_invalid`（登録・メッセージ） | §3.2 §5 |
| 403 | `token_used` `token_expired` `token_revoked` `platform_mismatch` `host_id_mismatch` `local_only` `forbidden_recipient` | §3.2 §3.7 §4.4 §5.3 |
| 404 | `token_not_found` `not_found` | §3.9 §4.5 |
| 409 | `hub_not_configured` `hub_already_exists` `cannot_remove_hub` `id_is_hub` `host_exists` `duplicate_key` `hub_key_missing` | §1.5 §3 |
| 413 | `payload_too_large` | §3.7 §5.4 |
| 429 | `too_many_tokens` `pending_full` | §3.1 §3.7 |
| 400 | `invalid_<項目>`、`host_id_required`、`invalid_since`、`invalid_to`、`invalid_kind`、`invalid_text`、`invalid_meta` | §2.1 §3.7 §5 |

---

## 5. エージェント間メッセージ

### 5.1 保存形式

- ファイル: `state/messages.jsonl`（UTF-8 BOM 無し、1 行 1 メッセージ、改行 `\n`）。ローテーション後の旧ファイル: `state/messages.1.jsonl`（1 世代のみ）。
- 1 行の形式:

```json
{"seq":42,"ts":"2026-12-19T03:12:45Z","from":"win-peer","to":"hub-pc","kind":"question","text":"テストが 3 件落ちた。続ける？","meta":{"runId":"20261219-031200-ab12"},"senderIp":"192.0.2.11"}
```

| 項目 | 規則 |
|---|---|
| seq | 1 から始まる整数。server だけが採番する。単調増加（書き込みに失敗した番号は欠番になり得る） |
| ts | UTC、ISO-8601 秒精度 `yyyy-MM-ddTHH:mm:ssZ` |
| from | ホスト ID。§5.4 の規則で server が決める |
| to | ホスト ID または `all` |
| kind | `chat`（既定）`question` `answer` `done` `manifest` `status` のいずれか（旧 hub の 5 種＋`status`） |
| text | 1 文字以上、UTF-8 で 16 KiB 以下 |
| meta | 省略可。JSON オブジェクトのみ。`ConvertTo-Json -Compress` で 4 KiB 以下、深さ 5 以下 |
| senderIp | 接続元 IP（記録用） |

旧 `hub/` との違い: キー `id` → `seq`。`from` を本文から取らない。`to` の既定 `all` をやめ必須に。text・meta の上限を新設。

### 5.2 採番・読み出し・ローテーション（担当 A）

- 起動時: `messages.jsonl` の末尾から最大 64 KiB を読み、最後の解析できる行の `seq` を得る。無ければ `messages.1.jsonl` で同じことをする。両方無ければ 0。`$script:NextMsgSeq = 最後の seq + 1`。壊れた行は読み飛ばす。
- 追記: `AppendAllText` で 1 行。成功後に `NextMsgSeq++`。server は単一スレッドで要求を 1 件ずつ処理するので、同時追記の排他は不要（この前提を server.ps1 にコメントで書く）。
- ローテーション: 追記後に `messages.jsonl` が 2 MiB を超えたら、`messages.1.jsonl` を削除し、`messages.jsonl` を `messages.1.jsonl` に改名し、空の `messages.jsonl` を作る。保持の上限は 2 ファイル分（約 4 MiB＋1 行）。
- 読み出し: `messages.1.jsonl`（あれば）→ `messages.jsonl` の順に全行を読む（各ファイルが約 2 MiB 以下に収まるため、読む量に上限がある）。`seq > since` かつ §5.3 の権限条件に合うものを昇順で最大 `limit` 件返す。
- 欠落の通知: 要求の `since` が「保持している最小 seq − 1」より小さい（ローテーションで消えた分がある）とき `gap: true`。
- server は単一スレッドなので**ロングポーリングはしない**（待つと他の要求が止まる）。待機は CLI 側のポーリングで行う（§5.5）。

### 5.3 GET /api/messages

クエリ:

| 名前 | 既定 | 規則 |
|---|---|---|
| since | 0 | 0 以上の整数。不正なら 400 `invalid_since` |
| to | （下記） | ホスト ID または `all`。指定すると「`to` がその ID」または「`to` が `all`」のものに絞る |
| limit | 100 | 1〜500。範囲外は丸める |

権限:

- メッセージトークン（持ち主 `H`）: 返すのは「`to` が `H` か `all`」または「`from` が `H`」のものだけ。`to` に `H` と `all` 以外を指定したら 403 `forbidden_recipient`。
- 管理トークン: 全件。`to` 指定時はそれで絞る。

応答 200:

```json
{
  "ok": true,
  "lastSeq": 57,
  "oldestSeq": 1,
  "gap": false,
  "more": false,
  "messages": [
    {"seq":42,"ts":"2026-12-19T03:12:45Z","from":"win-peer","to":"hub-pc","kind":"question","text":"テストが 3 件落ちた。続ける？","meta":{"runId":"20261219-031200-ab12"}}
  ]
}
```

- `lastSeq`: 保存済みの最大 seq（権限で絞る前。無ければ 0）。`oldestSeq`: 保持している最小 seq（無ければ 0）。`more`: 条件に合う残りがあるか。`senderIp` は管理トークンのときだけ含める。

### 5.4 POST /api/messages

要求（§4.2 の Content-Type・Origin 条件を適用。本文 32 KiB 以下、超過は 413 `payload_too_large`）:

```json
{ "to": "hub-pc", "kind": "question", "text": "テストが 3 件落ちた。続ける？", "meta": { "runId": "20261219-031200-ab12" } }
```

- `from`: メッセージトークンのときは本文の値を**無視して**持ち主の ID を使う（なりすまし防止）。管理トークンのときは、`from` があればホスト ID 形式かつ hosts.json に存在すること（違えば 400 `invalid_from`）、無ければハブ ID。
- `to`: 必須。`all` か hosts.json に存在するホスト ID。違えば 400 `invalid_to`。
- `kind`: 省略時 `chat`。許可値以外は 400 `invalid_kind`。`text` が空・16 KiB 超は 400 `invalid_text`。`meta` が配列・文字列・数値・4 KiB 超・深さ 6 以上は 400 `invalid_meta`。

応答 201: `{ "ok": true, "message": { "seq": 58, "ts": "...", "from": "win-peer", "to": "hub-pc", "kind": "question", "text": "...", "meta": {...} } }`

### 5.5 CLI（`pc msg`）

| 操作 | pc.ps1（担当 B） | pc.sh（担当 C） |
|---|---|---|
| 送信 | `pc msg send <to> <text> [-Kind chat] [-Meta '<json>'] [-TextFile <path>]` | `pc msg send <to> <text> [--kind chat] [--meta '<json>'] [--text-file <path>]` |
| 受信箱 | `pc msg inbox [-Since <n>] [-All] [-Limit 100] [-Json]` | `pc msg inbox [--since <n>] [--all] [--limit 100] [--json]` |
| 待機 | `pc msg wait [-Since <n>] [-Timeout 120] [-PollSec 2] [-Json]` | `pc msg wait [--since <n>] [--timeout 120] [--poll-sec 2] [--json]` |
| 手動ログイン | `pc msg login <hubUrl> <msgToken> [-HostId <id>]` | `pc msg login <hubUrl> <msgToken> [--host-id <id>]` |
| 状態 | `pc msg whoami` | `pc msg whoami` |

表記の差: PowerShell は `-Name`（大小無視。既存 pc.ps1 の `$Rest` 解析に合わせる）、sh は `--kebab-case`（既存 pc.sh の `--engine` 等と同じ）。値の意味・既定値・終了コードは同じ。`-TextFile`/`--text-file` を使うときは `<text>` を省略する（両方あれば終了 1）。`-TextFile -`／`--text-file -` は標準入力から読む。

動作:

- 既読位置: `state/msg-cursor.json` `{"version":1,"hubId":"hub-pc","lastSeq":57}`。`hubId` が現在のハブと違えば 0 から読み直す。
- `inbox`: `-Since` 無し → 既読位置より後を表示し、既読位置を表示した最大 seq に進める。`-Since n` → n より後を表示し、既読位置は変えない。`-All` → `since=0` で表示し、既読位置は変えない。自分が送ったものも表示に含める（`from` が自分の行は先頭に `>` を付けて区別）。`more:true` の間は `since` を進めて取り切る。
- `wait`: 開始時点の基準（`-Since` か既読位置）より後に、`from` が自分以外の新着が 1 件以上来るまで、`PollSec` 秒ごとに GET。来たら表示して既読位置を進め、終了 0。`Timeout` 秒が過ぎたら何も表示せず終了 2。`PollSec` は 1〜60、`Timeout` は 1〜86400（範囲外は終了 1）。
- 表示形式（既定）: `#<seq> <ts> <from> -> <to> [<kind>] <text の 1 行目>`。`-Json`/`--json` は API の `messages` 配列をそのまま出力。
- `login`: `<hubUrl>` は `^http://[A-Za-z0-9.\-\[\]:]+/?$`、`<msgToken>` は `^msg_[A-Za-z0-9_-]{43}$`。`state/hub-link.json` を書く（`hubLan` に URL のホスト部、`dashboardPort` にポート、`hubId` は書いた後の最初の GET で確かめられないため空でよい）。Linux は 0600。
- `whoami`: 自ホスト ID、ハブ ID、接続先 URL、トークン種別（`admin`/`msg`）、解決元（§5.6 の Source）を表示。トークン値は表示しない。
- 終了コード: 0 成功、1 使い方の誤り・入力不正（400 系を含む）、2 `wait` の時間切れ、3 ハブ未設定・到達不能、4 認証エラー（401/403）。

使用例:

```powershell
pc msg send hub-pc "テストが 3 件落ちた。続ける？" -Kind question -Meta '{"runId":"20261219-031200-ab12"}'
pc msg wait -Timeout 600
pc msg inbox -All -Json
```

```bash
pc msg send hub-pc "ビルド完了" --kind done
pc msg wait --timeout 600 --poll-sec 5
pc msg inbox --since 40
```

### 5.6 ピアがハブの URL とトークンを知る方法（判断と理由）

**判断: 管理トークンとは別の「メッセージトークン」を、ホストごとに 1 つ発行する。**

理由:

1. 最小権限: 管理トークンは `/api/runs/start`（他 PC でのエージェント実行）や RustDesk パスワード等を扱える。全ピアに配ると、1 台の漏洩で全体を操作される。メッセージトークンは #29・#30 以外で 401 になる。
2. なりすまし防止: トークンから送信者の ID が決まるので、`from` を偽れない（§5.4）。
3. 個別失効: ホストの削除・再発行で 1 台分だけ無効にできる。

保存（ハブ側、担当 A）: `state/msg-tokens.json`。平文は保存しない。

```json
{ "version": 1, "hosts": { "win-peer": { "sha256": "<64hex>", "createdAt": "2026-12-19T03:20:00Z", "lastUsedAt": null } } }
```

形式: `msg_` ＋ 32 バイト乱数の base64url（43 文字）。照合: ヘッダーの値が `msg_` で始まる → その sha256 を全ホスト分と定数時間比較 → 一致したホスト ID が持ち主。`lastUsedAt` の更新は 1 ホストあたり 1 分に 1 回まで（書き込み回数を抑える）。

配送（ピア側の保存先 `<ルート>/state/hub-link.json`。A が書き、B・C が読む）:

```json
{
  "version": 1,
  "hostId": "win-peer",
  "hubId": "hub-pc",
  "hubLan": "192.0.2.10",
  "hubTailscale": "hub-pc",
  "dashboardPort": 8766,
  "msgToken": "msg_...",
  "issuedAt": "2026-12-19T03:20:00Z"
}
```

- 承認（`/api/pending/approve`）と `POST /api/hosts/msg-token` のときに、server がトークンを新しく発行し（既存は上書き＝旧トークンは失効）、`ssh -o BatchMode=yes -o ConnectTimeout=5 <hostId> <書き込みコマンド>` で、上の JSON を**標準入力から**渡してピアの `state/hub-link.json` に書く（コマンド行にトークンを載せない）。ピアのルートは hosts.json の `bridgePath` があればそれ、無ければ既定（Windows `%USERPROFILE%\meshdeck`、Linux `~/meshdeck`）。Linux は `umask 077` で作る。待ちは最大 15 秒（既存 `Invoke-SyncSshConfig` と同じ上限。この間、server の他の要求は待たされる）。
- 配送に失敗したら、応答に `msgTokenDelivered:false` と `manualLoginCommand`（例 `pc msg login http://192.0.2.10:8766 msg_... -HostId win-peer`。Linux のピアなら `--host-id`）を入れ、UI が 1 回だけ表示する（再表示はできない。必要なら再発行）。

`POST /api/hosts/msg-token`（管理）: 要求 `{ "id": "win-peer" }` → 200 `{ "ok": true, "id": "win-peer", "msgTokenDelivered": true }` または `{ "ok": true, "id": "win-peer", "msgTokenDelivered": false, "manualLoginCommand": "..." }`。ハブ自身の ID は 400 `id_is_hub`（ハブ上の CLI は管理トークンを使う）。存在しない ID は 404 `host not found`（既存の文言）。

CLI の接続先とトークンの解決（`Get-HubEndpoint`。B が `Capability.psm1` に置く。C は `pc.sh` に `resolve_hub_endpoint` を同じ順序で実装）:

1. 環境変数 `MESHDECK_HUB_URL` と `MESHDECK_MSG_TOKEN` が両方あればそれ。
2. 自ホストがハブ（`Resolve-SelfHostId` が `Get-HubHost` の HubId と一致）なら、`http://127.0.0.1:<dashboardPort>` と `dashboard/token.txt`（管理トークン）。
3. `state/hub-link.json` があれば、`hubLan` → `hubTailscale` の順に `Test-TcpPort -ComputerName <addr> -Port <dashboardPort> -TimeoutMs 1200` で最初に開いた方。トークンは `msgToken`。
4. 無ければ `config/hosts.json` の `Get-HubHost` から同じ順で接続先を作るが、トークンが無いので終了 4「`pc msg login` を実行するか、ハブで再発行を」。
5. どれも到達できなければ終了 3。

ヘッダーは種別によらず `X-MeshDeck-Token`（server は `msg_` の接頭辞で種別を判定する）。ハブ上から送る要求の Host は `127.0.0.1:<port>` になり §4.1 を通る。

戻り値: `[PSCustomObject]@{ BaseUrl; Token; TokenKind = 'admin'|'msg'; HubId; SelfId; Source = 'env'|'hub-local'|'hub-link'|'hosts' }`。

---

## 6. 既存インストールの移行

### 6.1 旧→新の対応表

| 種類 | 旧 | 新 | 移行の処理 | 担当（ファイル） |
|---|---|---|---|---|
| スケジュールタスク | `TwoPC-Bridge-AgentRunner` | `MeshDeck-AgentRunner` | 登録時に旧名があれば `Unregister-ScheduledTask -Confirm:$false` してから新名で登録 | B（`runner/agent-runner.ps1`） |
| ファイアウォール（名前） | `TwoPC-Bridge-RustDesk-TCP` / `TwoPC-Bridge-RustDesk-DirectUDP` / `TwoPC-Bridge-RustDesk-UDP` / `TwoPC-Bridge-Dashboard-8766` | `MeshDeck-RustDesk-TCP` / `MeshDeck-RustDesk-DirectUDP` / `MeshDeck-RustDesk-UDP` / `MeshDeck-Dashboard-8766` | 新名を作る前に `Get-NetFirewallRule -Name 'TwoPC-Bridge-*'` と `Get-NetFirewallRule -DisplayName 'Two-PC Bridge*'` を削除 | C（`setup/Install-Bridge.ps1`）、残存検査は C（`setup/Test-Bridge.ps1`） |
| ファイアウォール（表示名） | `Two-PC Bridge RustDesk Direct (TCP)` ほか | `MeshDeck RustDesk Direct (TCP)` ほか（"Two-PC Bridge" を "MeshDeck" に） | 同上 | C |
| Dashboard の受信規則 | 全ホストに作成 | **ハブだけ**に作成。ピアに旧規則があれば削除 | `Get-HubHost` の HubId と `-HostId` が一致するときだけ作る | C |
| `OpenSSH-Server-In-TCP` | 既存の OpenSSH 標準名 | 変更しない | — | — |
| ssh_config（`~/.ssh/config`） | `# BEGIN PC-BRIDGE` / `# BEGIN TWO-PC-BRIDGE`（END も） | `# BEGIN MESHDECK` / `# END MESHDECK` | 旧マーカー 2 種と新マーカーのブロックをすべて除いてから新ブロックを書く | C（`setup/Register-PeerKey.ps1`、`setup/install-bridge.sh`） |
| sshd_config（Windows） | `# BEGIN TWO-PC-BRIDGE` / `# BEGIN TWO-PC-BRIDGE-MATCH`、行頭コメント `# [managed by two-pc-bridge]` | `# BEGIN MESHDECK` / `# BEGIN MESHDECK-MATCH`、`# [managed by meshdeck]` | 旧・新の両マーカーを除去してから書く。旧コメント接頭辞の行は新接頭辞に置き換える | C（`setup/Install-Bridge.ps1`） |
| sshd drop-in（Linux） | `/etc/ssh/sshd_config.d/99-pc-bridge.conf` | `/etc/ssh/sshd_config.d/99-meshdeck.conf` | 新を書き、`sshd -t` 成功後に旧を削除 | C（`setup/install-bridge.sh`） |
| sudoers（Linux） | `/etc/sudoers.d/99-pc-bridge` | `/etc/sudoers.d/99-meshdeck` | 新を `visudo -cf` で検査してから配置し、旧を削除 | C |
| ユーザー PATH（Windows） | `...\PCsetup\bridge` | 実際のルート（既定 `%USERPROFILE%\meshdeck`） | User PATH から「末尾が `\PCsetup\bridge` の項目」を除き、新ルートを足す | C（`setup/Install-Bridge.ps1`） |
| RustDesk 補助（Linux） | `/usr/local/bin/pc-bridge-set-rustdesk-pw` | `/usr/local/bin/meshdeck-set-rustdesk-pw` | 新を配置し、sudoers は新パスのみにし、旧ファイルを削除 | C（`setup/install-bridge.sh`）。呼び出し側は B（`pc.ps1`）と C（`pc.sh`） |
| 呼び出し側の互換 | — | `pc gui-pw setup` は新パスで `sudo -n` を試し、失敗したら旧パスを 1 回だけ試す（未移行のピア向け） | — | B、C |
| スキル文書（Linux） | `~/.gemini/config/skills/two-pc-bridge/` | `~/.gemini/config/skills/meshdeck/` | 新へコピー後、旧ディレクトリを削除 | C |
| 展開先（Windows） | `%USERPROFILE%\Documents\PCsetup`（`bridge\` 配下） | `%USERPROFILE%\meshdeck` | 旧は自動では消さない。インストーラーが旧の存在を検知したら「旧展開先は不要。確認後に手動で削除」と表示 | A（ブートストラップ）、C（インストーラー） |
| 展開先（Linux） | `~/PCsetup`（`bridge/` 配下） | `~/meshdeck` | 同上。`~/.local/bin/pc` のリンクは新ルートの `pc.sh` へ張り直す | A、C |
| 既定パスを持つコード | `pc.ps1` の `Documents\PCsetup`・`~/PCsetup`、`Capability.psm1` の `Documents\PCsetup`、`pc.sh` の `~/PCsetup` | 既定 `%USERPROFILE%\meshdeck` / `~/meshdeck`。hosts.json の `bridgePath` が優先 | — | B（`pc.ps1`、`lib/Capability.psm1`）、C（`pc.sh`） |
| 環境変数 | `PC_BRIDGE_RUSTDESK_PASSWORD` | `MESHDECK_RUSTDESK_PASSWORD`（旧名も読む） | 新→旧の順に読む | C |
| 管理トークンのヘッダー | `X-Bridge-Token` | `X-MeshDeck-Token`（旧も受ける） | server が両方読む | A |
| localStorage のキー | `pc_bridge_dashboard_token` / `pc_bridge_token` | `meshdeck_dashboard_token` | §4.3 | A |
| 表示名 | `PC Bridge Dashboard`、`service:"pc-bridge-dashboard"` | `MeshDeck Dashboard`、`service:"meshdeck-dashboard"` | `/api/health` の `service` 値も変える | A（server・index・start-dashboard）、C（`setup/Create-Shortcut.ps1`） |
| 公開鍵の配布名 | `new-pc.pub` | `hub.pub` | §2.5 | A、C |
| ハブ ID の決め打ち | `"new-pc"`・`"old-pc"` の比較 | `Get-HubHost`・`Resolve-SelfHostId` | §1・§2 | A、B、C |

### 6.2 実行順（1 台の既存インストールを移行する手順。C のインストーラーが自動で行う）

1. 新しい展開先にファイルがあること（ブートストラップか `git pull` 済み）。
2. `Install-Bridge.ps1 -HostId <id>`（Linux は `install-bridge.sh --host-id <id>`）を実行。インストーラーは表 6.1 の「移行の処理」を、新しい名前を作る**前に**行う。
3. ハブでは `config/hosts.json` のハブ行に `"role": "hub"` を足す（H2 の移行警告を消す）。ハブの server は起動時に `Move-LegacyKeyFiles` を行う。
4. `pc doctor`（B・C）が旧名の残り（タスク・ファイアウォール・PATH・マーカー）を検出したら警告に出す。

### 6.3 旧名を参照してよい場所（限定リスト）

この表以外のファイル・関数では旧名（`new-pc`、`old-pc`、`TwoPC-Bridge`、`Two-PC Bridge`、`TWO-PC-BRIDGE`、`PC-BRIDGE` マーカー、`pc-bridge-set-rustdesk-pw`、`two-pc-bridge`、`99-pc-bridge`、`PC_BRIDGE_`、`X-Bridge-Token`、`pc_bridge_`、`Documents\PCsetup`、`~/PCsetup`、`PCsetup\bridge`）を使わない。各参照の行か直前の行に、`MIGRATION(` を含むコメントを目印として付ける。

| ファイル | 関数・箇所 | 参照してよい旧名 |
|---|---|---|
| `lib/Capability.psm1` | `Get-HubHost` の H2 分岐 | `new-pc` |
| `dashboard/server.ps1` | `Move-LegacyKeyFiles` | `old-pc.pub`（`state/old-pc.pub`） |
| `dashboard/server.ps1` | `Test-Authorized`（ヘッダーの読み取り） | `X-Bridge-Token` |
| `dashboard/index.html` | トークン読み込み関数（`loadInitialToken`） | `pc_bridge_dashboard_token`、`pc_bridge_token` |
| `runner/agent-runner.ps1` | `Install-RunnerTask` の旧タスク削除 | `TwoPC-Bridge-AgentRunner` |
| `setup/Install-Bridge.ps1` | 旧ファイアウォールの削除・sshd マーカーの除去・PATH の除去・旧展開先の検知・環境変数の読み取り | `TwoPC-Bridge-*`、`Two-PC Bridge*`、`TWO-PC-BRIDGE`、`TWO-PC-BRIDGE-MATCH`、`[managed by two-pc-bridge]`、`PCsetup\bridge`、`Documents\PCsetup`、`PC_BRIDGE_RUSTDESK_PASSWORD` |
| `setup/Register-PeerKey.ps1` | ssh_config の旧ブロックの除去 | `PC-BRIDGE`、`TWO-PC-BRIDGE` |
| `setup/install-bridge.sh` | 旧 drop-in・sudoers・補助スクリプト・スキル・ssh_config ブロックの除去、旧展開先の検知、環境変数 | `99-pc-bridge`、`pc-bridge-set-rustdesk-pw`、`two-pc-bridge`、`PC-BRIDGE`、`TWO-PC-BRIDGE`、`~/PCsetup`、`PC_BRIDGE_RUSTDESK_PASSWORD` |
| `setup/Test-Bridge.ps1` | 旧名の残存検査 | `TwoPC-Bridge-*` |
| `pc.ps1` / `pc.sh` | `gui-pw setup` の旧パス再試行、`doctor` の旧名残存検査 | `pc-bridge-set-rustdesk-pw`、`TwoPC-Bridge-*`、`TWO-PC-BRIDGE`、`PCsetup\bridge` |
| `tests/**` | 移行の検査 | すべて |
| `docs/**` | 移行の説明 | すべて |

検査（AC-24）: `git grep -nE 'new-pc|old-pc|TwoPC-Bridge|Two-PC Bridge|TWO-PC-BRIDGE|BEGIN PC-BRIDGE|END PC-BRIDGE|pc-bridge-set-rustdesk-pw|two-pc-bridge|99-pc-bridge|PC_BRIDGE_|X-Bridge-Token|pc_bridge_|Documents\\\\PCsetup|~/PCsetup|PCsetup\\\\bridge' -- ':!tests' ':!docs'` の各ヒットが上表の場所にあり、その行か直前の行に `MIGRATION(` があること。

---

## 7. 作業分担と受け入れ基準

### 7.1 担当とファイルの持ち分

| 担当 | 持ち分（これ以外は編集しない） | 主な内容 |
|---|---|---|
| A: dashboard | `dashboard/server.ps1`、`dashboard/index.html`、`dashboard/start-dashboard.ps1` | §1.5、§2.5（server 側）、§3 全部（ブートストラップ生成・zip・トークン・enroll）、§4 全部、§5.1–5.4・§5.6（server 側）、§6 の A 行 |
| B: PowerShell CLI | `pc.ps1`、`lib/Capability.psm1`、`runner/agent-runner.ps1`（`pc.cmd` は必要時のみ） | §1.2 の関数群、§2.2・§2.3、§5.5（pc.ps1）、§5.6 の `Get-HubEndpoint`、§6 の B 行 |
| C: Linux CLI・インストーラー | `pc.sh`、`setup/*`（`Install-Bridge.ps1`、`Register-PeerKey.ps1`、`install-bridge.sh`、`Test-Bridge.ps1`、`Create-Shortcut.ps1`） | §1.2 の sh 版、§2.1・§2.4、§3.4 の受け側の引数、§3.6 の hub-host.json マージ、§5.5（pc.sh）、§5.6 の sh 版、§6 の C 行 |

テスト（`tests/*.Tests.ps1`）は、当面の進め方（ディレクター指示 2026-11-20: テストを書かない・回さない）に従い追加しない。下表の「テスト名案」は再開時のために残す。

### 7.2 担当間のインターフェース

| 提供 | 利用 | インターフェース | 定義 |
|---|---|---|---|
| B | A | `Get-HubHost`、`Get-HubDashboardPort`、`Test-IsSelfHost`、`Resolve-SelfHostId`、`ConvertTo-HostId`（`lib/Capability.psm1` から export） | §1.2 §2.2 §2.3 |
| B | B | `Get-HubEndpoint` | §5.6 |
| A | B・C | HTTP: `GET/POST /api/messages`、ヘッダー `X-MeshDeck-Token`、エラー JSON | §4.6 §5.3 §5.4 |
| A | B・C | ピアの `state/hub-link.json` の形式 | §5.6 |
| A | C | ブートストラップが渡す引数: Windows `Install-Bridge.ps1 -HostId <id>`、`Register-PeerKey.ps1 -HostId <id> -PeerPubKeyPath <ルート>\hub.pub`。Linux `install-bridge.sh --host-id <id> --peer-pubkey <ルート>/hub.pub --hub-url <url> --enroll-token <tok> --no-sleep` | §3.4 |
| A | C | zip の配置（ルート相対、`config/hub-host.json`、`hub.pub`、`MANIFEST.json`、`docs/*SKILL.md`） | §3.6 |
| C | A | `install-bridge.sh` が送る `POST /api/enroll`（ヘッダー `X-MeshDeck-Enroll-Token`、本文 §3.7、`hostId` を含める） | §3.7 |
| C | B | `state/self.json` の形式 | §2.2 |
| B・C | — | `pc msg` の引数・終了コード | §5.5 |

製造の順序: B の §1.2・§2.2・§2.3（関数群）を先に作る → A と C を並行（HTTP の形と引数は本書で固定済みなので、互いの完成を待たない）→ B の §5.5・§5.6（A の `/api/messages` 完成後に通しで確認）。A は B の関数の完成前に同名の仮実装を置かない。

### 7.3 受け入れ基準

検証方法の「手順」は、ディレクターのプレイ確認、またはレビューワーのコード読みで確かめるもの。「テスト名案」は自動テストの再開時のもの。

| ID | 基準 | 担当 | 検証方法 |
|---|---|---|---|
| AC-01 | hosts.example.json をそのまま hosts.json にしてハブを起動すると、`/api/status.hub` が `{status:"ok", id:"hub-pc"}`、`lanUrl` が `http://192.0.2.10:8766/` | A・B | テスト名案 `Dashboard_HubResolved_FromRoleHub`。手順: 例の設定で起動し、`curl -H "X-MeshDeck-Token: <tok>" http://127.0.0.1:8766/api/status` |
| AC-02 | §1.3 の H1–H9 の各状態で、`Get-HubHost` の Status・HubId が表のとおり | B | テスト名案 `GetHubHost_BoundaryTable`（9 ケース） |
| AC-03 | `"new-pc"` を比較する箇所は `Get-HubHost` の MIGRATION 分岐 1 か所だけ | A・B・C | `git grep -n "new-pc" -- ':!tests' ':!docs'` のヒットが `lib/Capability.psm1` の分岐（とその目印コメント）だけ |
| AC-04 | `Install-Bridge.ps1 -Role old` と `Register-PeerKey.ps1 -Role new` は終了 2 で `-HostId` を案内する | C | テスト名案 `Install_RoleParam_Rejected`。手順: 実行して終了コードと表示を確認 |
| AC-05 | 生成した ssh config に自ホスト（ID 一致・hostname 一致の両方）が含まれない | C | テスト名案 `RegisterPeerKey_ExcludesSelf_ById_And_Hostname` |
| AC-06 | ハブ起動時、`state/old-pc.pub` が §2.5 の規則で処理される（移動／同内容なら旧を削除／異なれば旧を残して警告） | A | テスト名案 `Dashboard_MoveLegacyKeyFiles_3Cases` |
| AC-07 | 登録トークンは `^enr_[A-Za-z0-9_-]{43}$`、`state/enroll-tokens.json` に平文が無い | A | テスト名案 `EnrollToken_Format_And_HashedStorage`。手順: 発行後に json を `enr_` で検索して 0 件 |
| AC-08 | トークン無し・不正・期限切れ・使用済み・失効済みで、`/download/setup-windows.ps1`、`/download/setup-linux.sh`、`/download/bridge-setup.zip`、`/api/enroll` が §3.2 の状態コードとエラーを返す | A | テスト名案 `EnrollToken_StateMatrix`（4 ルート × 5 状態 = 20 ケース） |
| AC-09 | 有効なトークンではダウンロードが何回でも成功し、`/api/enroll` の成功で used になり、2 回目の enroll は 403 `token_used` | A | テスト名案 `EnrollToken_SingleUse` |
| AC-10 | zip は `state/dist/meshdeck-setup.zip` に作られ、`tests/`、`docs/`（SKILL 以外）、`config/hosts.json`、`state/`、`dashboard/` を含まず、`config/hub-host.json` に MAC が無い | A | テスト名案 `SetupZip_Contents`。手順: zip の一覧と hub-host.json を確認 |
| AC-11 | ブートストラップは、zip の SHA-256 不一致なら展開せず終了 1。hub.pub の指紋を表示して y/N を聞き、N なら authorized_keys に書かない | A（生成）・C（受け） | 手順: zip を差し替えた状態で実行／N を答えて authorized_keys を確認 |
| AC-12 | インストーラーは `config/hub-host.json` を既存の hosts.json にマージし、他のエントリーを保持する | C | テスト名案 `Install_MergeHubHost_PreservesOthers`（Windows・Linux） |
| AC-13 | `/api/enroll` は §3.7 の各項目の違反で該当のエラーを返し、トークンを消費しない | A | テスト名案 `Enroll_Validation_PerField`（10 項目） |
| AC-14 | 同じ hostname・LAN の登録が来ても既存の登録待ちは残り、新エントリーに `duplicateOf` が付く。同じ公開鍵は 409 `duplicate_key`。20 件で 429 `pending_full` | A | テスト名案 `Enroll_NoReplace_Duplicates` |
| AC-15 | 登録待ちカードとトークン発行画面に指紋が表示され、ピア画面の表示と一致する | A | 手順（ディレクターのプレイ確認）: 「+ PC を追加」→ コマンドと指紋の表示 → ピアで実行 → 承認カードの指紋を照合 |
| AC-16 | 許可外の Host（例 `evil.example:8766`）は全ルートで 421 `host_not_allowed`。`127.0.0.1:8766`、`localhost:8766`、`[::1]:8766`、ハブの LAN IP、Tailscale 名は通る | A | テスト名案 `HostHeader_Allowlist`。手順: `curl -H "Host: evil.example:8766" http://127.0.0.1:8766/api/health` |
| AC-17 | 状態変更系は Origin 不一致で 403 `origin_mismatch`、`Content-Type: text/plain` で 415。Origin 無しの CLI 要求は通る | A | テスト名案 `StateChanging_Origin_ContentType`（表 4.5 の ○ の全ルート） |
| AC-18 | ループバックからでも、トークン無しの管理 API は 401 | A | テスト名案 `Loopback_NoImplicitAuth`。手順: `curl -X POST -H "Content-Type: application/json" -d "{}" http://127.0.0.1:8766/api/refresh-quota` → 401 |
| AC-19 | `/api/status.token` は §4.3 の 4 条件をすべて満たすときだけ値を持つ | A | テスト名案 `Status_TokenDisclosure_Conditions`（Host・Origin・Sec-Fetch-Site・非ループバックの各違反で空） |
| AC-20 | `?token=` 付きで UI を開くと、読み込み後のアドレス欄から `token` が消える。`?token=` だけでは API は認証されない | A | 手順（プレイ確認）: LAN の別 PC から `http://<hub>:8766/?token=...` を開いてアドレス欄を見る。`curl "http://<hub>:8766/api/runs/x?token=<tok>"` → 401 |
| AC-21 | `rustdesk-password/reveal` は非ローカルから 403 `local_only` | A | テスト名案 `RustDeskReveal_LocalOnly` |
| AC-22 | 表 4.5 の 32 行が server の実装と一致する（削除した 2 パスは 404） | A | レビュー: server.ps1 のルート分岐を数え、表と 1 行ずつ照合 |
| AC-23 | 旧名の移行（表 6.1）: 再インストール後に、旧タスク・旧ファイアウォール・旧マーカー・旧 drop-in・旧 sudoers・旧補助スクリプト・旧スキル・旧 PATH 項目が残らず、新名が存在する | B・C | 手順: 旧版を入れた PC で `Install-Bridge.ps1 -HostId <id>` / `install-bridge.sh --host-id <id>` を実行し、`Get-ScheduledTask`・`Get-NetFirewallRule`・`~/.ssh/config`・`sshd_config`・`ls /etc/sudoers.d /usr/local/bin` を確認 |
| AC-24 | 旧名の参照は §6.3 の限定リストの場所だけで、各参照に `MIGRATION(` の目印がある | A・B・C | レビュー: §6.3 末尾の `git grep` |
| AC-25 | `POST /api/messages` は `seq` を 1 ずつ採番して `state/messages.jsonl` に追記し、再起動後も続きの番号になる | A | テスト名案 `Messages_SeqPersistsAcrossRestart` |
| AC-26 | メッセージトークンで送ると、`from` は本文の値に関係なく持ち主の ID になる。他人宛ての `to` を指定した GET は 403 | A | テスト名案 `Messages_FromBoundToToken`、`Messages_ForbiddenRecipient` |
| AC-27 | メッセージトークンでは管理 API（例 `/api/runs/start`）が 401 | A | テスト名案 `MsgToken_CannotUseAdminApi` |
| AC-28 | 2 MiB 超でローテーションし、`since` が保持範囲より古いと `gap:true` | A | テスト名案 `Messages_RotateAndGap` |
| AC-29 | text が空・16 KiB 超、meta が 4 KiB 超、kind 不正、to 不正のそれぞれが 400 | A | テスト名案 `Messages_Validation` |
| AC-30 | `pc msg send/inbox/wait/login/whoami` が pc.ps1 と pc.sh の両方で §5.5 の引数・既読位置・終了コード（0/1/2/3/4）どおり動く | B・C | テスト名案 `PcMsg_Ps1_*`、`PcMsg_Sh_*`。手順（プレイ確認）: ピアで `pc msg send hub-pc "hi"`、ハブで `pc msg wait -Timeout 30` が受け取る |
| AC-31 | 承認時にピアの `state/hub-link.json` が書かれ（Linux は 0600）、失敗時は UI に手動ログインのコマンドが 1 回表示される | A | 手順: 承認後にピアのファイルを確認／ピアの sshd を止めて承認し、UI を確認 |
| AC-32 | `Get-HubEndpoint` が §5.6 の 1〜5 の順で解決し、ハブ上では `127.0.0.1` と管理トークンを使う | B | テスト名案 `GetHubEndpoint_ResolutionOrder` |
| AC-33 | 変更したファイルがすべて開ける: `.ps1/.psm1` は `[System.Management.Automation.Language.Parser]::ParseFile` のエラーが 0 件、`bash -n pc.sh setup/install-bridge.sh` が終了 0、`dashboard/index.html` をブラウザで開いてコンソールにエラーが無い | A・B・C | 各担当の報告に実行結果を貼る |

---

## 8. 未決事項

| ID | 内容 | 本書での仮の扱い |
|---|---|---|
| U-01 | 配布経路の HTTPS 化（自己署名＋指紋固定など）。平文 HTTP の改ざんへの根本対策 | 範囲外。指紋の目視照合で補う（§3.8） |
| U-02 | 登録トークンの TTL 30 分は、winget の導入が長い PC で `/api/enroll` までに切れる可能性がある | 延長しない。切れたら再発行し、Linux は `install-bridge.sh --report-only --hub-url <url> --enroll-token <新>`、Windows はブートストラップを再実行。頻発するなら「enroll だけ 60 分」案を PM に諮る |
| U-03 | 指紋確認の y/N を省く `--yes` を設けるか（無人導入用） | 設けない |
| U-04 | ピア同士の hosts.json の共有（ピアはハブ 1 件しか知らないため、ピアから別のピアへ `pc sh` できない） | 各自で編集。共有の API（例: メッセージトークンで読める `GET /api/hosts/roster`、MAC を除く）は別 WP |
| U-05 | メッセージの送信量の制限（1 台が大量に送ると 2 MiB で頻繁にローテーションし、履歴が消える） | 制限なし。必要なら「1 トークンあたり毎分 N 件」を別 WP |
| U-06 | `/api/status` を未認証で返す項目（ホスト一覧・IP・稼働状態）を、さらに絞るか | 現行の `-Authorized` による伏せ方を維持 |
| U-07 | 承認時の SSH 配送（最大 15 秒）の間、server の他の要求が待たされる | 既存 `Invoke-SyncSshConfig` と同じ扱いで許容 |
| U-08 | 鍵ファイル名 `id_ed25519_bridge` を `id_ed25519_meshdeck` にそろえるか | 変更しない（§2.5） |
| U-09 | 本書の置き場所 `docs/design/` と、並行の移動作業（`bridge/docs` → `docs`）の関係。先に `docs/` があると `git mv bridge/docs docs` は `docs/docs/` になる | 移動作業側は `bridge/docs/*` を個別に `docs/` へ移す。PL が移動担当へ伝える |
| U-10 | Dashboard のファイアウォール規則をハブだけにする変更（§6.1）で、ピアで dashboard を開いていた運用があれば壊れる | ハブだけにする。必要ならピアで手動追加 |
| U-11 | 管理トークンをピアの CLI で使う既存の運用（例: ピアから `/api/runs/start` を呼ぶ）があるか不明 | 本書の範囲では、ピアの CLI はメッセージトークンだけを使う |
