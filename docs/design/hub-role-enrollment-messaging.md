# 設計書: ハブ特定・登録トークン・API セキュリティ・エージェント間メッセージ

- 対象: MeshDeck（リポジトリ直下に `bridge/*` を移動した**後**のパスで記述する）
- 作業区分: C（文書）。この設計書に基づく製造は A（利用者に影響する製品コード）
- 実装担当: A＝dashboard、B＝PowerShell CLI、C＝Linux CLI・インストーラー、D＝文書。製造は §7 の依頼（WP0, A1–A3, B1–B2, C1–C3, D）に分ける
- 移植元: 旧 `hub/server.ps1` の `/api/messages`（`hub/` は 62fa427 で削除済み。必要なら `git show 39b87c1~2:hub/server.ps1` で参照）
- 書かない約束: 応答時間の絶対値、ネットワーク盗聴・改ざんへの完全な耐性（§3.8 の残存リスク参照）、書き込みの途中で落ちたときの完全な原子性（§5.2）、PC の時計が飛んだときの TTL の正確さ（§3.2）
- 改訂: 第 2 版（2026-12-19）。設計レビュー（md-wp1-design-R）の B-1〜B-3・M-1〜M-11・m-1〜m-17 を反映。反映箇所は §9

### 目次（分冊）

| ファイル | 節 |
|---|---|
| 本書 `hub-role-enrollment-messaging.md` | §0 用語、§1 ハブ特定、§2 ピア ID、§4 API セキュリティ、§6 移行、§7 作業分担と受け入れ基準、§8 未決事項、§9 レビュー指摘の反映表 |
| [enrollment.md](enrollment.md) | §3 登録トークンとブートストラップ（既存ピアの再登録 §3.10 を含む） |
| [messaging.md](messaging.md) | §5 エージェント間メッセージ |

## 0. 用語とパス

| 用語 | 意味 |
|---|---|
| ルート | MeshDeck の展開先。開発時はリポジトリ直下。既定の展開先は Windows `%USERPROFILE%\meshdeck`、Linux `~/meshdeck`（§6） |
| ハブ | dashboard（`dashboard/server.ps1`、既定 TCP 8766）を動かす 1 台 |
| ピア | ハブ以外のホスト |
| ホスト ID | `config/hosts.json` の `hosts` のキー。新規作成時の形式は `^[a-z0-9][a-z0-9-]{1,31}$`（既存 `$NewHostIdPattern`） |
| 管理トークン | `dashboard/token.txt`（既存。32 hex）。UI と管理 API 用 |
| 登録トークン | §3。新規ピアの導入（または既存ピアの再登録）1 回分。ダウンロードは発行から 30 分、`/api/enroll` は発行から 60 分。1 回使用 |
| メッセージトークン | §5.6。ピアごとのメッセージ API 専用トークン |

移動後の主なパス: `pc.ps1` `pc.cmd` `pc.sh` `lib/Capability.psm1` `runner/agent-runner.ps1` `dashboard/{server.ps1,index.html,start-dashboard.ps1,token.txt}` `setup/{Install-Bridge.ps1,Register-PeerKey.ps1,install-bridge.sh,Test-Bridge.ps1,Create-Shortcut.ps1}` `config/hosts.json` `state/` `docs/` `tests/`。
`dashboard/server.ps1` の `$BridgeRoot` は「`dashboard` の親」＝ルートのまま（変数名の改名は任意）。`$OutgoingDir` は既に `state/dist/` を指している（変更なし）。変えるのは zip のファイル名で、`bridge-setup.zip` を `meshdeck-setup.zip` にする（§3.6。URL とダウンロード名は互換のため `bridge-setup.zip` のまま）。

---

## 1. ハブ特定

### 1.1 規則

`config/hosts.json` の `hosts` のうち、`role`（前後空白を除き小文字化）が `"hub"` のエントリーがハブ。`role` の有効値は `hub` と `peer`。欠落・空・その他の値は `peer` とみなす（その他の値は警告を 1 回出す）。

### 1.2 解決関数（`lib/Capability.psm1`、担当 WP0。server と pc の双方が使う）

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
- Linux 側（`pc.sh`、担当 C3）は同じ規則を `jq` で実装する: `resolve_hub_host`（標準出力に hub ID。終了コード 0=ok/legacy、3=none、4=ambiguous）。
- `-Config` を省略すると、関数は**モジュール側のルート**（`Capability.psm1` の親）の `config/hosts.json` を読む。server は自分の `$BridgeRoot` の設定を必ず `-Config (Read-HostsConfig)` で渡す（テストの一時ルートや別の展開先で、別のルートの hosts.json を読まないため。テストの一時ルートには `lib/` の写しが要る）。
- `Set-StrictMode` 下でも落ちないよう、`Raw.dashboardPort`・`Raw.role` などの任意キーは既存 `Get-ObjectPropertyValue` で読む。
- H9（hosts.json が無い・JSON 不正）では `Get-BridgeHosts` が例外を投げ得るので、`Get-HubHost` の中で捕まえて Status `none` を返す（`-Strict` のときだけ再送出）。
- Export: 上の 5 関数を `Export-ModuleMember` の明示一覧（現行 `Capability.psm1` 末尾）に追加する。追加しないと server・setup から呼べない（WP0 の受け入れ条件）。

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
| H9 | hosts.json が無い・JSON 不正 | none | $null | H4 と同じ（既存 `Read-HostsConfig` の扱いに従う。例外は `Get-HubHost` 内で捕まえる） | 終了コード 3 |
| H10 | `role:"hub"` が 0 件、`new-pc` の `role` が未知の値（例 `"master"`） | none | $null | H4 と同じ＋H8 の警告 | H4 と同じ |

H2 の legacy 扱いは「`new-pc` の `role` が**欠落または空文字（空白のみを含む）**」のときだけ。`peer` の明示（H3）と未知の値（H10）は legacy にしない。

### 1.4 移行コード（H2）の明示

H2 の分岐は `Get-HubHost` の中の 1 か所だけに置き、次の目印コメントを付ける。他の場所で `"new-pc"` を比較してはならない（§6.3 の限定リスト）。

```powershell
# MIGRATION(legacy-hub-id): role 無しの 'new-pc' をハブとみなす。hosts.json に role:"hub" が入れば不要。
```

### 1.5 書き込み系の制約（担当 A1。overwrite と UI は A2）

- **既存エントリーはマージで更新する**: `/api/hosts/add`・`/api/pending/approve` が既存 ID を更新するときは、要求で指定されたキーだけを書き換え、`role` と要求に無いキー（`bridgePath`・`dashboardPort`・`tailscaleIp`・`sshPort`・`aliases`・`engines`・`mac` など、未知のキーを含む）はそのまま残す。現行の「エントリーを作り直す」処理（`server.ps1` の approve と add）はやめる。
- `role` の既定 `peer` は**新規作成のときだけ**。既存エントリーの `role` は、要求に `role` が明示されたときだけ変える。`role:"hub"` を指定できるのは、現在の Status が `none` のときだけ（それ以外は 409 `hub_already_exists`）。ハブ行を `role` 無しで更新しても、ハブはハブのまま（H2 の `new-pc` も同じ。role 欠落のまま残る）。
- ハブ ID のエントリーを `/api/hosts/remove` で消す操作は 409 `cannot_remove_hub`。
- `/api/hosts/remove` で消すときは、hosts.json のエントリーに加えて `state/keys/<id>.pub` と、そのホストのメッセージトークン（`state/msg-tokens.json` の該当キー、§5.6）も消す。消さないと、同じ PC が再登録で 409 `duplicate_key` になり、旧メッセージトークンも使え続ける（B-2・追加 AC-41）。
- `/api/pending/approve` の `id` がハブ ID と一致したら 409 `id_is_hub`（現行の `"cannot overwrite hub id 'new-pc'"` を置き換える）。
- `/api/pending/approve` の `id` が既存のピア ID と一致したら、要求に `"overwrite": true` が無い限り 409 `host_exists`（hosts.json も `state/keys/<id>.pub` も変えない）。`overwrite:true` のときだけ、上のマージ規則で更新し、鍵を置き換える。UI は承認前に、既存の鍵の指紋（`state/keys/<id>.pub`）と新しい鍵の指紋を並べて表示し、同じなら「鍵は同じ（更新）」、違えば赤で「鍵が変わります」と出し、確認を取ってから `overwrite:true` を送る（M-4。詳細は §3.7・§3.9）。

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

既存の自ホスト解決関数の扱い（m-7）:

| 既存 | 場所 | 扱い | 担当 |
|---|---|---|---|
| `Get-LocalHostKey` | `lib/Capability.psm1` | 中身を「`Resolve-SelfHostId` の結果。空なら従来どおり `$env:COMPUTERNAME` の小文字」に置き換える（呼び出し元は空でない値を前提にしているため、関数名と戻り値の性質は残す） | B2 |
| `Get-LocalHostNameKey` | `pc.ps1` | 同上（`Resolve-SelfHostId` を使い、空なら `$env:COMPUTERNAME` の小文字） | B2 |
| `get_local_host_id` | `pc.sh` | 同上（`resolve_self_host_id`、空なら `hostname` の小文字。既存の `normalize_rustdesk_host_id` の適用は残す） | C3 |

### 2.3 ホスト名から ID を作る規則（`ConvertTo-HostId`。A のブートストラップ生成と C の sh 実装も同じ規則を写す）

小文字化 → `[^a-z0-9-]` を `-` に → 連続する `-` を 1 つに → 先頭末尾の `-` を除く → 32 文字に切る → 末尾の `-` を除く → 2 文字未満なら `host-` ＋小文字 hex 6 文字（乱数）。

例: `WIN-PEER` → `win-peer`、`Alice_PC.local` → `alice-pc-local`、`_` → `host-3fa91c`。

### 2.4 ssh config 生成で自分を除外する規則（`Register-PeerKey.ps1`・`install-bridge.sh`、担当 C1・C2）

- `config/hosts.json` の全エントリーについて、`Test-IsSelfHost` が真のものはスキップ（現行の `$peerId -ieq $selfHostId` に加えて hostname 一致も除外）。
- 自ホスト ID が解決できないときは、hostname 一致だけで除外して続行し、警告を出す（ssh config の生成自体は止めない）。
- ピアの hosts.json がハブ 1 件だけ（§3.6）のときは、ssh config がハブ 1 件だけになるのが正常。既存ピアの移行では旧ルートの hosts.json を引き継ぐので（§6.1 M-6）、他ピアの別名は消えない。

### 2.6 Windows の sshd `AllowUsers` の合成規則（`setup/Install-Bridge.ps1`、担当 C1）

現行の `Install-Bridge.ps1` は `AllowUsers` を hosts.json の全 `user` から作る。新方式の新規ピアの hosts.json はハブ 1 件だけなので、そのままでは**ハブの user しか許可されず**、ピアの利用者名が違うとハブからの SSH（ssh config の同期・`hub-link.json` の配送）が失敗する（B-1）。

`AllowUsers` に書く利用者は次の和集合（重複は大小無視で 1 つにまとめ、出現順を保つ）:

1. 現在の利用者 `$env:USERNAME`（インストーラーを実行した利用者。必ず含める）
2. 既存の sshd_config の管理ブロック内にある `AllowUsers` の値（前回の実行で入れた利用者を落とさない）
3. `config/hosts.json` の全エントリーの `user`（空は除く）

- 値は `^[A-Za-z0-9._-]{1,32}$` に合うものだけ（合わないものは警告して除く）。1 の `$env:USERNAME` が合わない場合は、`AllowUsers` を書かずに警告を出す（全員を締め出さないため）。
- ハブで実行した場合も同じ規則（ハブの利用者は 1 で入る）。
- Linux（`install-bridge.sh`）は `AllowUsers` を書かないので対象外（現行どおり）。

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

→ 分冊 [enrollment.md](enrollment.md)（§3.1 形式と保存、§3.2 状態と有効性、§3.3 1 行コマンド、§3.4 ブートストラップ、§3.5 シーケンス、§3.6 zip、§3.7 `/api/enroll`、§3.8 指紋と残存リスク、§3.9 トークン API と UI の作業、§3.10 既存ピアの再登録）

---

## 4. API セキュリティ

### 4.1 Host ヘッダーの許可リスト（全ルート共通、担当 A1）

関数 `Test-AllowedHostHeader -HostHeader <string>` → `$true/$false`。許可リストは `Get-AllowedHostNames` が要求ごとに作る（hosts.json の更新を反映するため）。

- 形式: `name` または `name:port`（IPv6 は `[addr]` または `[addr]:port`）。`port` があれば `$Port`（既定 8766）と一致必須。`port` が無いのは `$Port -eq 80` のときだけ許す。
- 許可する `name`（大小無視）:
  1. `127.0.0.1`、`localhost`、`[::1]`
  2. ハブの `lan`、`tailscaleIp`（`Get-HubHost` の Hub）
  3. ハブの `tailscale`（短い名前）と、このマシンの MagicDNS 名との**完全一致**（m-3）。MagicDNS 名は `tailscale status --json` の `Self.DNSName`（末尾の `.` を除く）。server の起動時に 1 回取得し、取れなければ（tailscale が無い・停止中）短い名前だけを許す。`<tailscale>.*.ts.net` のような前方・後方一致はしない（他人の tailnet の同名を通さないため）
  4. このマシンの稼働中インターフェースの IPv4/IPv6 アドレス（`[System.Net.NetworkInformation.NetworkInterface]::GetAllNetworkInterfaces()` から列挙。hosts.json の `lan` が古いときの救済）
  5. `$env:COMPUTERNAME`（大小無視）
- Host ヘッダーが無い・空 → 400 `host_required`。許可外 → 421 `host_not_allowed`（本文は JSON）。ログは `Rejected Host '<値を 64 文字まで>' from <ip>`。
- 判定は、接続元 IP の許可（既存 `Test-AllowedClientIP`）の直後、ルーティングの前に行う。`/api/health` も対象（DNS リバインディングで内容を読ませないため）。
- 既存 `Get-SanitizedServerUrl` は、許可済みの Host だけが来る前提になる（フォールバックは残す）。

### 4.2 状態変更系の追加条件（担当 A1）

状態変更系＝表 4.5 の「状態変更」列が ○ のルート（すべて POST）。

1. **Origin**: ヘッダーがあれば、`http://` ＋ その要求の Host ヘッダーの値と完全一致（大小無視）必須。`Origin: null` は拒否。違えば 403 `origin_mismatch`。ヘッダーが無い要求（CLI の `irm`、`curl`、`Invoke-RestMethod`）は通す。
2. **Content-Type**: `application/json` で始まる（`; charset=utf-8` 等の付加は可、大小無視）こと。違えば 415 `unsupported_media_type`。これで `text/plain` の単純リクエスト（S1）を止める。
3. **認証はヘッダーのみ**: 管理トークンは `X-MeshDeck-Token`（移行のため `X-Bridge-Token` も受ける。§6.3）。**クエリ `?token=` は認証に使わない**（URL・履歴・ログに残るため）。登録トークンだけは、`/download/*` に限りクエリ `t` を受ける（`irm`/`curl` の 1 行で渡すため）。
4. **ループバックの無条件認証を廃止**: `Test-Authorized` から `if (Test-IsLocalhost $RemoteIp) { return $true }` を削除する。ループバックでもトークンが要る。UI は §4.3 で取得したトークンをヘッダーで送る。
5. 表 4.5 に**あるパス**へ、表に無いメソッド（`OPTIONS`、`PUT`、`GET /api/enroll` など）で来た要求は 405 `method_not_allowed`。表に**無いパス**はメソッドによらず 404 `not_found`（#32）。CORS ヘッダーは一切返さない（カスタムヘッダー付きのクロスオリジン要求は、ブラウザの事前確認で止まる）。
6. 本文の上限（§3.7 の 16 KiB、§5.4 の 32 KiB）は、`Content-Length` を見て**本文を読む前に**判定し、超えていれば 413 `payload_too_large`。`Content-Length` が無い要求は既存の共通上限（1 MiB）まで読んでから判定する。

### 4.3 `/api/status` がトークンを返す条件と UI の取得方法

`/api/status.token` に管理トークンを入れるのは、次を**すべて**満たすときだけ。それ以外は `""`。

- 接続元がループバック（`Test-IsLocalhost`）
- Host ヘッダーの name が `127.0.0.1`、`localhost`、`[::1]` のいずれか（ポートは §4.1 どおり）
- `Origin` が無いか、`http://<Host ヘッダーの値>` と一致
- `Sec-Fetch-Site` が無いか、`same-origin`

UI（担当 A1、`dashboard/index.html`）:

- 起動時に `GET /api/status` を呼び、`token` が空でなければメモリーの `state.token` に入れる（localStorage へは保存しない。ループバックなら毎回取り直せるため）。
- **初回の再取得（M-2）**: 最初の `/api/status` はトークン無しで呼ぶので、応答は `authorized:false`（公開鍵・登録待ちなどが伏せられ、操作ボタンが無効）になる。応答で `token` を受け取り、かつ `authorized` が `false` なら、`X-MeshDeck-Token` ヘッダーを付けて `/api/status` を**もう 1 回だけ**呼び直し、その結果で画面を描く。2 回目も `authorized:false` なら再試行せず、トークン入力欄を出す（無限ループにしない）。
- 起動スクリプト `dashboard/start-dashboard.ps1` は、ブラウザを開く URL に `?token=` を付けない（`http://127.0.0.1:<port>/` だけを開く）。ループバックではトークンを §4.3 の条件で自動取得するので不要で、付けると「ループバックは localStorage に保存しない」規則と衝突するため（m-4）。
- 非ループバック（LAN から開いた場合）は、現行どおり入力欄で受けて localStorage に保存する。
- URL に `?token=` があれば、読んで `state.token` と localStorage に入れた**直後に** `history.replaceState(null, "", location.pathname + location.hash)` で URL から消す（`token` 以外のクエリも残さない）。
- すべての API 呼び出しは `X-MeshDeck-Token` ヘッダーで送る。POST は `Content-Type: application/json` を付ける。
- localStorage のキー: `meshdeck_dashboard_token`。旧キー `pc_bridge_dashboard_token`・`pc_bridge_token` は、読んだら新キーへ移して削除。

### 4.4 RustDesk パスワードの表示はローカル限定

> 2026-12-26 変更（ユーザーの依頼）: スマホから使うため、Tailscale 経由の取得も許可した。LAN 経由の 403 `local_only` は変わらない。以下は当初の設計。

`/api/hosts/rustdesk-password/reveal` に `if (-not $isLocal) { 403 local_only }` を追加する（`/api/hosts/rustdesk-password/setup` と同じ扱い）。UI は非ローカルでは「表示」ボタンを無効にし、「ハブ PC の画面でのみ表示できます」と書く。

### 4.5 全ルートの一覧

現行 `dashboard/server.ps1`（39b87c1 時点）のルート分岐は **24 件**（パスの別名を含めると 26 パス。別名は `/` と `/index.html`、`/download/setup-old-pc.ps1` と `/download/setup-windows.ps1`）。これに新設 **7 件**を加え、2 件（#6 と #7 の別名）を削除する。下表は現行 24 行＋新設 7 行＋フォールバック 1 行＝**32 行**。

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
| 10 | POST /api/pending/approve | 管理 | 管理 | 管理 | — | ○ | 既存 ID は `overwrite:true` 必須・マージ更新（§1.5）。メッセージトークンの発行・配送を追加（§5.6） |
| 11 | POST /api/pending/dismiss | 管理 | 管理 | 管理 | — | ○ | |
| 12 | POST /api/peer-key | 管理 | 管理 | 管理 | — | ○ | `hostId` 必須（§2.1） |
| 13 | POST /api/hosts/add | 管理 | 管理 | 管理 | — | ○ | §1.5 |
| 14 | POST /api/hosts/remove | 管理 | 管理 | 管理 | — | ○ | §1.5。削除時に `state/keys/<id>.pub` とそのホストのメッセージトークンも消す |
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
| 26 | POST /api/enroll-tokens | （新設） | 管理 | 管理 | — | ○ | §3.9（既存 ID の予約は `replace:true`、§3.10） |
| 27 | GET /api/enroll-tokens | （新設） | 管理 | 管理 | — | — | §3.9 |
| 28 | POST /api/enroll-tokens/revoke | （新設） | 管理 | 管理 | — | ○ | §3.9 |
| 29 | GET /api/messages | （新設） | 管理 または メッセージ | 管理／メッセージ | — | — | §5.3 |
| 30 | POST /api/messages | （新設） | 管理 または メッセージ | 管理／メッセージ | — | ○ | §5.4 |
| 31 | POST /api/hosts/msg-token | （新設） | 管理 | 管理 | — | ○ | §5.6（発行し直し・配送） |
| 32 | （上記以外のすべて） | 404 | 404 `not_found` | — | — | — | 既存のフォールバック。表にあるパスへの別メソッドは 405（§4.2-5） |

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
| 409 | `hub_not_configured` `hub_already_exists` `cannot_remove_hub` `id_is_hub` `host_exists` `duplicate_key` `hub_key_missing` `hub_address_missing` | §1.5 §3 |
| 413 | `payload_too_large` | §3.7 §5.4 |
| 429 | `too_many_tokens` `pending_full` | §3.1 §3.7 |
| 400 | `invalid_<項目>`、`host_id_required`、`invalid_since`、`invalid_to`、`invalid_from`、`invalid_kind`、`invalid_text`、`invalid_meta` | §2.1 §3.7 §5 |

応答の理由句（m-2）: 既存 `Get-ReasonPhrase`（`server.ps1`）は未登録のコードを `OK` にしてしまう。次を追加する: 405 `Method Not Allowed`、409 `Conflict`、413 `Payload Too Large`、415 `Unsupported Media Type`、421 `Misdirected Request`、429 `Too Many Requests`。未登録のコードの既定値は `OK` ではなく空文字にする。

---

## 5. エージェント間メッセージ

→ 分冊 [messaging.md](messaging.md)（§5.1 保存形式、§5.2 採番・読み出し・ローテーション、§5.3 GET、§5.4 POST、§5.5 CLI、§5.6 URL とトークンの配布）

---

## 6. 既存インストールの移行

### 6.1 旧→新の対応表

| 種類 | 旧 | 新 | 移行の処理 | 担当（ファイル） |
|---|---|---|---|---|
| スケジュールタスク | `TwoPC-Bridge-AgentRunner` | `MeshDeck-AgentRunner` | `agent-runner.ps1 -InstallTask` は、旧名があれば `Unregister-ScheduledTask -Confirm:$false` してから新名で登録（B2）。**インストーラーも**、旧タスクがあれば解除し、新ルートの `runner\agent-runner.ps1 -InstallTask` を実行する（旧タスクは旧パスの runner を指し続けるため。M-5）（C1） | B2（`runner/agent-runner.ps1`）、C1（`setup/Install-Bridge.ps1`） |
| runner の投入先・完了確認・probe の候補（Windows ピア） | `pc.ps1` と `Capability.psm1` が `Documents\PCsetup\bridge\runner` 等を決め打ち | 候補を次の順に試す: ① hosts.json の `bridgePath` ② `%USERPROFILE%\meshdeck` ③ 旧 `%USERPROFILE%\Documents\PCsetup\bridge` と `%USERPROFILE%\Documents\PCsetup`（`MIGRATION(` 付き。未移行のピア向け）。最初に `runner\agent-runner.ps1` が存在した候補を使う（M-5） | 新旧どちらのピアにも投入できる。③ は全ピアの移行後に削除できる | B2（`pc.ps1`、`lib/Capability.psm1`） |
| `pc.sh` の既定ルートの候補（Linux ピア） | `~/PCsetup`（`bridge/` 配下） | ① `bridgePath` ② `~/meshdeck` ③ 旧 `~/PCsetup/bridge`・`~/PCsetup`（`MIGRATION(` 付き） | 同上 | C3（`pc.sh`） |
| ファイアウォール（名前） | `TwoPC-Bridge-RustDesk-TCP` / `TwoPC-Bridge-RustDesk-DirectUDP` / `TwoPC-Bridge-RustDesk-UDP` / `TwoPC-Bridge-Dashboard-8766` | `MeshDeck-RustDesk-TCP` / `MeshDeck-RustDesk-DirectUDP` / `MeshDeck-RustDesk-UDP` / `MeshDeck-Dashboard-8766` | 新名を作る前に `Get-NetFirewallRule -Name 'TwoPC-Bridge-*'` と `Get-NetFirewallRule -DisplayName 'Two-PC Bridge*'` を削除 | C（`setup/Install-Bridge.ps1`）、残存検査は C（`setup/Test-Bridge.ps1`） |
| ファイアウォール（表示名） | `Two-PC Bridge RustDesk Direct (TCP)` ほか | `MeshDeck RustDesk Direct (TCP)` ほか（"Two-PC Bridge" を "MeshDeck" に） | 同上 | C |
| Dashboard の受信規則 | 全ホストに作成 | **ハブだけ**に作成。ピアに旧規則があれば削除（U-10 の決定） | `Get-HubHost` の HubId と `-HostId` が一致するときだけ作る。変更点は D が README に書く | C1 |
| `OpenSSH-Server-In-TCP` | 既存の OpenSSH 標準名 | 変更しない | — | — |
| ssh_config（`~/.ssh/config`） | `# BEGIN PC-BRIDGE` / `# BEGIN TWO-PC-BRIDGE`（END も） | `# BEGIN MESHDECK` / `# END MESHDECK` | 旧マーカー 2 種と新マーカーのブロックをすべて除いてから新ブロックを書く | C（`setup/Register-PeerKey.ps1`、`setup/install-bridge.sh`） |
| sshd_config（Windows） | `# BEGIN TWO-PC-BRIDGE` / `# BEGIN TWO-PC-BRIDGE-MATCH`、行頭コメント `# [managed by two-pc-bridge]` | `# BEGIN MESHDECK` / `# BEGIN MESHDECK-MATCH`、`# [managed by meshdeck]` | 旧・新の両マーカーを除去してから書く。旧コメント接頭辞の行は新接頭辞に置き換える | C（`setup/Install-Bridge.ps1`） |
| sshd drop-in（Linux） | `/etc/ssh/sshd_config.d/99-pc-bridge.conf` | `/etc/ssh/sshd_config.d/99-meshdeck.conf` | 新を書き、`sshd -t` 成功後に旧を削除 | C（`setup/install-bridge.sh`） |
| logind drop-in（Linux、`--no-sleep`） | `/etc/systemd/logind.conf.d/99-pc-bridge.conf` | `/etc/systemd/logind.conf.d/99-meshdeck.conf` | 新を書いてから旧を削除（m-8） | C2 |
| ufw 規則のコメント（Linux） | `PC Bridge SSH`、`PC Bridge RustDesk Direct TCP` ほか | `MeshDeck SSH`、`MeshDeck RustDesk Direct TCP` ほか | 旧コメントの規則を `ufw status numbered` で探して削除してから新を追加（ufw が無効・未導入なら何もしない）（m-8） | C2 |
| 管理コメント（Linux の生成ファイル内） | `# Managed by PC Bridge install-bridge.sh`（sshd drop-in・sudoers・logind drop-in） | `# Managed by MeshDeck install-bridge.sh` | 新しいファイルを書くときに新表記にする（旧ファイルは上の各行で削除される）（m-8） | C2 |
| sudoers（Linux） | `/etc/sudoers.d/99-pc-bridge` | `/etc/sudoers.d/99-meshdeck` | 新を `visudo -cf` で検査してから配置し、旧を削除 | C |
| ユーザー PATH（Windows） | `...\PCsetup\bridge` | 実際のルート（既定 `%USERPROFILE%\meshdeck`） | User PATH から「末尾が `\PCsetup\bridge` の項目」を除き、新ルートを足す | C（`setup/Install-Bridge.ps1`） |
| RustDesk 補助（Linux） | `/usr/local/bin/pc-bridge-set-rustdesk-pw` | `/usr/local/bin/meshdeck-set-rustdesk-pw` | 新を配置し、sudoers は新パスのみにし、旧ファイルを削除 | C（`setup/install-bridge.sh`）。呼び出し側は B（`pc.ps1`）と C（`pc.sh`） |
| 呼び出し側の互換 | — | `pc gui-pw setup` は新パスで `sudo -n` を試し、失敗したら旧パスを 1 回だけ試す（未移行のピア向け） | — | B、C |
| スキル文書（Linux） | `~/.gemini/config/skills/two-pc-bridge/` | `~/.gemini/config/skills/meshdeck/` | 新へコピー後、旧ディレクトリを削除 | C |
| 展開先（Windows） | `%USERPROFILE%\Documents\PCsetup`（`bridge\` 配下） | `%USERPROFILE%\meshdeck` | 旧は自動では消さない。インストーラーが旧の存在を検知したら「旧展開先は不要。確認後に手動で削除」と表示。**ただし次のときは表示しない（M-6）**: 旧の候補が現在のルートと同じ、またはその親か子（`Resolve-Path` の後、大小無視で前方一致）／旧の候補に `dashboard\token.txt` がある（稼働中のハブのリポジトリの可能性）。後者は「ハブのリポジトリとして使用中の可能性があるため削除を勧めない」と 1 行出す | A2（ブートストラップ）、C1（インストーラー） |
| 展開先（Linux） | `~/PCsetup`（`bridge/` 配下） | `~/meshdeck` | 同上（同じ除外条件）。`~/.local/bin/pc` のリンクは新ルートの `pc.sh` へ張り直す | A2、C2 |
| hosts.json の引き継ぎ（M-6、U-04 の決定） | 旧ルートの `config/hosts.json`（旧 `...\PCsetup\bridge\config\` と平坦化後の `...\PCsetup\config\`） | 新ルートの `config/hosts.json` | インストーラーは `config/hub-host.json` をマージする**前に**、新ルートに `config/hosts.json` が無く、旧の候補のどれかにあれば、それを新ルートへ写す（候補の順は上の 2 つ。最初に見つかったもの）。写した後に §3.6 のマージを行う。新ルートに既にあれば写さない。これで既存ピアの ssh config から他ピアの別名が消えない | C1、C2 |
| 旧 `state/`（runs、RustDesk の情報など） | 旧ルートの `state/` | 引き継がない | 自動では写さず、消しもしない。インストーラーは旧 `state/` があれば「旧 state は引き継いでいない（必要なら手動で写す）」と 1 行出す。引き継ぎが要るものの完全な一覧は本書では保証しない | C1、C2 |
| 既定パスを持つコード | `pc.ps1` の `Documents\PCsetup`・`~/PCsetup`、`Capability.psm1` の `Documents\PCsetup`、`pc.sh` の `~/PCsetup` | 既定 `%USERPROFILE%\meshdeck` / `~/meshdeck`。hosts.json の `bridgePath` が優先。旧パスは上の「候補」の ③ としてだけ残す | — | B2（`pc.ps1`、`lib/Capability.psm1`）、C3（`pc.sh`） |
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
4. `pc doctor`（B2・C3）が旧名の残り（タスク・ファイアウォール・PATH・マーカー）を検出したら警告に出す。

**ハブ自身の移行**: ハブは開発中のリポジトリ（例 `...\Documents\PCsetup`）をそのままルートとして使ってよい。新しい展開先へ移す必要はない。`Install-Bridge.ps1 -HostId <ハブ ID>` を現在のリポジトリから実行すると、旧展開先の検知は「現在のルートと同じ」なので何も表示しない（§6.1 M-6）。

**既存ピア 1 台の移行手順（B-2）**。新しい展開先へ移すにはブートストラップを使う。既存 ID を保つため、トークンに ID を予約し `replace` を付ける:

1. ハブの UI で「+ PC を追加」→「既存のピアを更新」を選び、ピアの ID（例 `win-peer`）を選ぶ。UI は `POST /api/enroll-tokens` に `{ "platform": "windows", "hostId": "win-peer", "replace": true }` を送る（§3.9・§3.10）。
2. 表示された 1 行コマンドを、ピアの管理者シェルで実行する。ブートストラップは `%USERPROFILE%\meshdeck` に展開し、インストーラーが旧ルートの hosts.json を引き継ぎ（§6.1）、旧タスク・旧ファイアウォール・旧マーカーを片付け、`/api/enroll` を `hostId:"win-peer"` で送る。
3. ピアの鍵が前と同じなら（`~/.ssh/id_ed25519_bridge` は変えないので通常は同じ）、登録待ちカードに「既存ホスト `win-peer` の更新・鍵は同じ」と出る。ハブで指紋を照合して承認する。UI は `overwrite:true` を付けて送り、hosts.json の `win-peer` 行はマージで更新される（§1.5）。承認時にメッセージトークンが発行・配送される。
4. 旧展開先（`Documents\PCsetup`）は自動で消えない。動作を確かめてから利用者が消す。

手動で移す場合（ブートストラップを使わない）: 新ルートへファイルを置いて `Install-Bridge.ps1 -HostId <id>`／`install-bridge.sh --host-id <id>` を実行し、ハブで `POST /api/hosts/msg-token` を実行する（再登録は不要。鍵は登録済みのため）。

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
| `setup/Install-Bridge.ps1`（追加。M-5・M-6） | 旧タスクの解除、旧ルートの hosts.json の引き継ぎ | `TwoPC-Bridge-AgentRunner`、`PCsetup\bridge`、`Documents\PCsetup` |
| `setup/install-bridge.sh` | 旧 drop-in（sshd・logind）・sudoers・補助スクリプト・スキル・ssh_config ブロック・ufw 規則の除去、旧展開先の検知と hosts.json の引き継ぎ、環境変数 | `99-pc-bridge`、`pc-bridge-set-rustdesk-pw`、`two-pc-bridge`、`PC-BRIDGE`、`TWO-PC-BRIDGE`、`PC Bridge`（ufw コメントの照合のみ）、`~/PCsetup`、`PC_BRIDGE_RUSTDESK_PASSWORD` |
| `setup/Test-Bridge.ps1` | 旧名の残存検査 | `TwoPC-Bridge-*` |
| `pc.ps1` / `pc.sh` | `gui-pw setup` の旧パス再試行、`doctor` の旧名残存検査 | `pc-bridge-set-rustdesk-pw`、`TwoPC-Bridge-*`、`TWO-PC-BRIDGE`、`PCsetup\bridge` |
| `pc.ps1`（追加。M-5） | runner の投入先・完了確認の候補 ③ | `Documents\PCsetup`、`PCsetup\bridge` |
| `lib/Capability.psm1`（追加。M-5） | probe の候補 ③ | `Documents\PCsetup`、`PCsetup\bridge` |
| `pc.sh`（追加。M-5） | 既定ルートの候補 ③ | `~/PCsetup` |
| `tests/**` | 移行の検査 | すべて |
| `docs/**` | 移行の説明 | すべて |

検査（AC-24）: `git grep -nE 'new-pc|old-pc|TwoPC-Bridge|Two-PC Bridge|TWO-PC-BRIDGE|BEGIN PC-BRIDGE|END PC-BRIDGE|pc-bridge-set-rustdesk-pw|two-pc-bridge|99-pc-bridge|PC_BRIDGE_|X-Bridge-Token|pc_bridge_|Documents\\\\PCsetup|~/PCsetup|PCsetup\\\\bridge' -- ':!tests' ':!docs'` の各ヒットが上表の場所にあり、その行か直前の行に `MIGRATION(` があること。

---

## 7. 作業分担と受け入れ基準

### 7.1 製造の順序と依頼ごとの持ち分（B-3・M-10・M-11）

製造の順序（PL の決定）:

```
WP0 ──▶ 並列 { A1, B1, C1, C2, C3 } ──▶ A2 ──▶ A3 ──▶ B2 ──▶ D ──▶ T（テスト） ──▶ 統合
```

- WP0 を先に取り込む。A1・C1 は WP0 の関数（`Get-HubHost` ほか）を使い、仮実装（同名のスタブ）を置かない。WP0 が取り込まれていれば、並列の各依頼は起動確認（AC-33）ができる。
- A1→A2→A3 は同じ `dashboard/server.ps1`・`dashboard/index.html` を変えるので直列。B1→B2 も同じ `pc.ps1`・`lib/Capability.psm1` を変えるので直列。
- 並列の 5 本（A1・B1・C1・C2・C3）の持ち分は重ならない。
- 1 依頼は TODO 9 件以内。表の「TODO 目安」はその見込み。
- **テストの扱い（全依頼共通）**: 既存テスト（`tests/*.Tests.ps1`）が新仕様で落ちる場合は、その依頼で該当テストを新仕様に合わせて直してよい（**テストの削除は不可**）。新しい回帰テストの追加は T の依頼で行う。当面の進め方（ディレクター指示 2026-11-20）に従い、各依頼の確認は AC-33（開けること）とコード読みが中心で、動作はディレクターのプレイ確認と下表の手順で確かめる。

| 依頼 | 持ち分ファイル（これ以外は編集しない） | 内容（節） | TODO 目安 | 前提 | 担当する AC |
|---|---|---|---|---|---|
| **WP0**（B） | `lib/Capability.psm1` | §1.2 の 5 関数（`Get-HubHost`、`Get-HubDashboardPort`、`Test-IsSelfHost`、`Resolve-SelfHostId`、`ConvertTo-HostId`）、`Get-NormalizedHosts` の `Role` 正規化、§1.3 H1–H10、§1.4 の MIGRATION 分岐、§2.2・§2.3、`Export-ModuleMember` への追加（m-5） | 6 | なし | AC-02、AC-03（Capability 分）、AC-33 |
| **A1** | `dashboard/server.ps1`、`dashboard/index.html`、`dashboard/start-dashboard.ps1` | server 起動時の `Import-Module` とハブ判定の置き換え（§1.2、`-Config` を渡す）、§1.5 のマージ規則・`cannot_remove_hub`・remove 時の鍵削除・approve の `id_is_hub`、§2.5（server 側: `Move-LegacyKeyFiles`、`/download/hub.pub`、`new-pc.pub` の削除）、§4 全部（Host・Origin・Content-Type・Content-Length・ヘッダー認証・ループバック認証の廃止・`/api/status.token`・405・理由句・reveal のローカル限定）、UI の認証（§4.3 の再取得 M-2、localStorage、`?token=` の消去）、`start-dashboard.ps1` の `?token=` 削除（m-4）、§6.1 の A 行（表示名、`X-Bridge-Token`） | 9 | WP0 | AC-01、AC-03・AC-24（A1 分）、AC-06、AC-16〜AC-22、AC-33、AC-36、AC-37 |
| **B1** | `pc.ps1`、`lib/Capability.psm1` | §5.5 の `pc msg`（pc.ps1。`-MetaFile`、ハブ上の既定の絞り込み m-17、既読位置の巻き戻り M-9、一時的な接続失敗の再試行 U-07）、§5.6 の `Get-HubEndpoint`（Capability。Export に追加） | 7 | WP0 | AC-30（pc.ps1）、AC-32、AC-33 |
| **C1** | `setup/Install-Bridge.ps1`、`setup/Register-PeerKey.ps1`、`setup/Test-Bridge.ps1`、`setup/Create-Shortcut.ps1` | §2.1（`-HostId`、`-Role` の案内）、§2.4 の自分の除外、§2.6 `AllowUsers`（B-1）、`state/self.json`、§3.6 の hub-host マージと §6.1 の hosts.json 引き継ぎ（M-6）、§6.1 の C 行（ファイアウォール・Dashboard 規則はハブだけ・sshd マーカー・PATH・旧タスク解除と新 `-InstallTask`（M-5）・旧展開先の検知（M-6））、ssh_config マーカー、`Test-Bridge.ps1` の残存検査、`Create-Shortcut.ps1` の表示名。setup の ps1 は `Import-Module (Join-Path $PSScriptRoot '..\lib\Capability.psm1')` で WP0 の関数を使う | 9 | WP0 | AC-04、AC-05（Windows）、AC-12（Windows）、AC-23（Windows）、AC-24（C1 分）、AC-33、AC-34、AC-35（Windows の受け側）、AC-40（インストーラー分） |
| **C2** | `setup/install-bridge.sh` | `--host-id`・`--enroll-token`（`MESHDECK_ENROLL_TOKEN`）、enroll 本文の `hostId`、`tailscale` は DNSName の先頭ラベル（m-9）、§2.3 の sh 版、§2.4 の自分の除外、`state/self.json`、§3.6 の hub-host マージと hosts.json 引き継ぎ（M-6）、§6.1 の Linux 行（sshd・logind drop-in、sudoers、補助スクリプト、スキル、ufw、`~/.local/bin/pc`、旧展開先の検知、環境変数）（m-8） | 9 | WP0（規則の参照のみ。コード依存なし） | AC-05（Linux）、AC-11（受け側）、AC-12（Linux）、AC-23（Linux）、AC-24（C2 分）、AC-33、AC-35（Linux の受け側） |
| **C3** | `pc.sh` | `resolve_hub_host`（§1.2）、`resolve_self_host_id`（§2.2）と `get_local_host_id` の置き換え（m-7）、§5.5 の `pc msg`（sh。`--meta-file`、m-17、M-9、U-07）、`resolve_hub_endpoint`（§5.6）、既定ルートの候補（§6.1 M-5）、`gui-pw setup` の旧パス再試行、`doctor` の旧名検査、ヘルプ例（§2.1） | 8 | WP0（規則の参照のみ） | AC-02（sh 版の H1–H10）、AC-24（C3 分）、AC-30（pc.sh）、AC-33 |
| **A2** | `dashboard/server.ps1`、`dashboard/index.html` | §3 全部（[enrollment.md](enrollment.md)）: トークン発行・一覧・失効（§3.1・§3.9）、2 段の期限（§3.2）、ダウンロード 3 本と `/api/enroll`（§3.7）、zip（§3.6、m-13）、ブートストラップ生成（§3.4、M-7）、`replace` と既存ピアの更新（§3.10、B-2）、承認の `overwrite` と旧・新指紋の並列表示（§1.5・§3.7、M-4）、ウィザード UI の作業（§3.9、M-3）、旧展開先の検知（ブートストラップ側、M-6） | 9 | A1 | AC-07〜AC-11、AC-13〜AC-15、AC-33、AC-35（ハブ側）、AC-38、AC-39、AC-42 |
| **A3** | `dashboard/server.ps1`、`dashboard/index.html` | §5.1〜§5.4（[messaging.md](messaging.md)。起動時の全行走査と末尾改行の補正 M-9、`-Depth 12` m-15）、§5.6 の server 側（メッセージトークンの保存・照合、承認時の発行と配送 M-8、`POST /api/hosts/msg-token`、remove 時のトークン削除）、UI（`manualLoginCommand` の 1 回表示、再発行ボタン） | 7 | A2 | AC-25〜AC-29、AC-31、AC-33、AC-41 |
| **B2** | `pc.ps1`、`lib/Capability.psm1`、`runner/agent-runner.ps1`（`pc.cmd` は必要時のみ） | §6.1 の B 行: タスク名の変更、runner の投入先・完了確認・probe の候補順（M-5）、既定ルート、`gui-pw setup` の旧パス再試行、`doctor` の旧名検査、表示名。§2.1 のヘルプ例。§2.2 の既存の自ホスト解決関数の置き換え（m-7） | 7 | B1 | AC-23（タスク分）、AC-24（B 分）、AC-33、AC-40 |
| **D** | `README.md`、`docs/agent-skill.md`、`docs/design/dashboard-design.md`、`.gitignore` | README の導入手順（ブートストラップ、既存ピアの移行 §6.2、Dashboard のファイアウォール規則がハブだけになったこと U-10、トークンの 2 段の期限）、`docs/agent-skill.md` の `pc msg` の説明と新タスク名・新パス、`dashboard-design.md` の認証とルートの更新、`.gitignore` に `config/hub-host.json`・`state/` 配下の新ファイルが無視されることの確認と追記 | 4 | A3、B2、C1〜C3 | AC-43 |
| **T** | `tests/**` | 下表の「テスト名案」を自動テストにする（再開の指示があったときだけ。1 依頼 9 件以内に分ける） | — | D | テスト名案のある AC |

### 7.2 担当間のインターフェース

| 提供 | 利用 | インターフェース | 定義 |
|---|---|---|---|
| WP0（B） | A1〜A3・C1・B1・B2 | `Get-HubHost`、`Get-HubDashboardPort`、`Test-IsSelfHost`、`Resolve-SelfHostId`、`ConvertTo-HostId`（`lib/Capability.psm1` から export）。C1 は §2.1・§2.4・§6.1 の Dashboard 規則で使う | §1.2 §2.2 §2.3 |
| WP0 の規則（コードでなく仕様） | C2・C3 | 同じ規則の sh 実装（`resolve_hub_host`、`resolve_self_host_id`、ID 生成） | §1.3 §2.2 §2.3 |
| B1 | B1・B2 | `Get-HubEndpoint` | §5.6 |
| A3 | B1・C3 | HTTP: `GET/POST /api/messages`、ヘッダー `X-MeshDeck-Token`、エラー JSON | §4.6 §5.3 §5.4 |
| A3 | B1・C3 | ピアの `state/hub-link.json` の形式 | §5.6 |
| A2 | C1・C2 | ブートストラップが渡す引数: Windows `Install-Bridge.ps1 -HostId <id>`、`Register-PeerKey.ps1 -HostId <id> -PeerPubKeyPath <ルート>\hub.pub`。Linux `install-bridge.sh --host-id <id> --peer-pubkey <ルート>/hub.pub --hub-url <url> --enroll-token <tok> --no-sleep` | §3.4 |
| A2 | C1・C2 | zip の配置（ルート相対、`config/hub-host.json`、`hub.pub`、`MANIFEST.json`、`docs/*SKILL.md`） | §3.6 |
| C2 | A2 | `install-bridge.sh` が送る `POST /api/enroll`（ヘッダー `X-MeshDeck-Enroll-Token`、本文 §3.7、`hostId` を含める） | §3.7 |
| C1・C2 | B1・B2・C3 | `state/self.json` の形式 | §2.2 |
| B1・C3 | D | `pc msg` の引数・終了コード | §5.5 |

HTTP の形と引数は本書で固定済みなので、A と B・C は互いの完成を待たずに作れる。通しの動作（ピアから `pc msg send` → ハブで受信）は A3 と B1・C3 がそろってから、ディレクターのプレイ確認で行う。

### 7.3 受け入れ基準

検証方法の「手順」は、ディレクターのプレイ確認、またはレビューワーのコード読み・コマンド実行で確かめるもの。「テスト名案」は自動テストの再開時（T）のもの。

**共通の準備（手順の中で「検証用ルート」と書くもの）**: 実機の設定を汚さないため、リポジトリを一時フォルダへ写して別ポートで起動する。

```powershell
$r = Join-Path $env:TEMP 'md-ac'; Remove-Item $r -Recurse -Force -ErrorAction SilentlyContinue
robocopy . $r /E /XD .git state /NFL /NDL /NJH /NJS | Out-Null   # リポジトリ直下で実行
Copy-Item $r\config\hosts.example.json $r\config\hosts.json
$p = Start-Process powershell -ArgumentList '-NoProfile','-File',"$r\dashboard\server.ps1",'-Port','18766','-BridgeRoot',$r -PassThru
$tok = Get-Content "$r\dashboard\token.txt"   # 起動後に生成される管理トークン
# 後片付け: Stop-Process -Id $p.Id; Remove-Item $r -Recurse -Force
```

以下、`$B = 'http://127.0.0.1:18766'`、`$H = @{ 'X-MeshDeck-Token' = $tok }`。curl は Windows 同梱の `curl.exe` を使う。

| ID | 基準 | 担当 | 検証方法 |
|---|---|---|---|
| AC-01 | hosts.example.json をそのまま hosts.json にしてハブを起動すると、`/api/status.hub` が `{status:"ok", id:"hub-pc"}`、`lanUrl` が `http://192.0.2.10:8766/`（ポートは起動時の `-Port`） | A1 | テスト名案 `Dashboard_HubResolved_FromRoleHub`。手順: 検証用ルートで `irm "$B/api/status" -Headers $H \| % hub`。`lanUrl` は `-Port 8766` で起動したときに `http://192.0.2.10:8766/` |
| AC-02 | §1.3 の H1–H10 の各状態で、`Get-HubHost` の Status・HubId が表のとおり（sh 版 `resolve_hub_host` の終了コードも同じ対応） | WP0、C3（sh） | テスト名案 `GetHubHost_BoundaryTable`（10 ケース）。手順: 各状態の hosts.json を一時ファイルに作り、`Import-Module .\lib\Capability.psm1 -Force; Get-HubHost -Config (Get-Content <file> -Raw \| ConvertFrom-Json)` の `Status`・`HubId` を表と照合。H9 は存在しないパス・`{` だけのファイルで確認。sh 版は `HOSTS_JSON=<file> bash -c 'source pc.sh; resolve_hub_host; echo $?'` 相当（C3 が実行方法を報告に書く） |
| AC-03 | `"new-pc"` を比較する箇所は `Get-HubHost` の MIGRATION 分岐 1 か所だけ（`server.ps1` の `Get-SuggestedHostId` 内の `"new-pc"` 比較も削除） | WP0・A1・C1・C3 | `git grep -n "new-pc" -- ':!tests' ':!docs'` のヒットが `lib/Capability.psm1` の分岐（とその目印コメント）だけ |
| AC-04 | `Install-Bridge.ps1 -Role old` と `Register-PeerKey.ps1 -Role new` は終了 2 で `-HostId` を案内する（`ValidateSet` は外し、隠しパラメーターで受けて案内する） | C1 | テスト名案 `Install_RoleParam_Rejected`。手順: `powershell -File setup\Install-Bridge.ps1 -Role old; $LASTEXITCODE` が 2 で、表示に `-HostId` を含む。管理者権限は不要（引数検査で先に終わること） |
| AC-05 | 生成した ssh config に自ホスト（ID 一致・hostname 一致の両方）が含まれない | C1・C2 | テスト名案 `RegisterPeerKey_ExcludesSelf_ById_And_Hostname`。手順（実機の `~/.ssh` を書くため隔離する）: 事前に `Copy-Item ~/.ssh/config ~/.ssh/config.bak-ac05`、検証用ルートの hosts.json に自 PC の hostname を持つ別 ID の行を足し、`Register-PeerKey.ps1 -HostId <自 ID>` を実行、`Select-String -Path ~/.ssh/config -Pattern "Host <自 ID>\b\|Host <別 ID>\b"` が 0 件、確認後に `.bak-ac05` を戻す。Linux は `cp ~/.ssh/config ~/.ssh/config.bak-ac05` で同様 |
| AC-06 | ハブ起動時、`state/old-pc.pub` が §2.5 の規則で処理される（移動／同内容なら旧を削除／異なれば旧を残して警告） | A1 | テスト名案 `Dashboard_MoveLegacyKeyFiles_3Cases`。手順: 検証用ルートで 3 回起動し直す。① `state/old-pc.pub` だけ置く → 起動後 `state/keys/old-pc.pub` に移り旧は無い ② 同じ内容を両方に置く → 旧が消える ③ 違う内容を両方に置く → 旧が残り、起動ログに警告 |
| AC-07 | 登録トークンは `^enr_[A-Za-z0-9_-]{43}$`、`state/enroll-tokens.json` に平文が無い | A2 | テスト名案 `EnrollToken_Format_And_HashedStorage`。手順: `$t = irm "$B/api/enroll-tokens" -Method Post -Headers $H -ContentType 'application/json' -Body '{"platform":"windows"}'`、`$t.token -match '^enr_[A-Za-z0-9_-]{43}$'`、`Select-String -Path $r\state\enroll-tokens.json -Pattern 'enr_'` が 0 件 |
| AC-08 | トークン無し・不正・期限切れ・使用済み・失効済みで、`/download/setup-windows.ps1`、`/download/setup-linux.sh`、`/download/bridge-setup.zip`、`/api/enroll` が §3.2 の状態コードとエラーを返す（ダウンロードの期限とenroll の期限は別、§3.2） | A2 | テスト名案 `EnrollToken_StateMatrix`（4 ルート × 5 状態 = 20 ケース＋2 段の期限の境界 2 ケース）。手順: 期限切れは、server を止めて `state/enroll-tokens.json` の該当トークンの `expiresAt`（ダウンロード）・`enrollExpiresAt` を過去の UTC 時刻に書き換えて再起動して作る。使用済みは 1 回 enroll を成功させて作る。失効済みは `/api/enroll-tokens/revoke`。各ケースを `curl.exe -s -o NUL -w "%{http_code}"` とエラー JSON で照合 |
| AC-09 | 有効なトークンではダウンロードが何回でも成功し、`/api/enroll` の成功で used になり、2 回目の enroll は 403 `token_used` | A2 | テスト名案 `EnrollToken_SingleUse`。手順: 同じ `?t=` で `setup-windows.ps1` を 3 回取得（すべて 200）→ §3.7 の例の本文（公開鍵は `ssh-keygen -t ed25519 -f $env:TEMP\ac09 -N '""'` で作る）で enroll（201）→ 同じ本文で再送（403 `token_used`）→ `GET /api/enroll-tokens` の `state` が `used` |
| AC-10 | zip は `state/dist/meshdeck-setup.zip` に作られ、`tests/`、`docs/`（SKILL 以外）、`config/hosts.json`、`state/`、`dashboard/` を含まず、`config/hub-host.json` に MAC が無い | A2 | テスト名案 `SetupZip_Contents`。手順: トークンで zip を取得し、`Add-Type -A System.IO.Compression.FileSystem; [IO.Compression.ZipFile]::OpenRead('<zip>').Entries.FullName` を確認、hub-host.json を展開して `mac` キーが無いこと |
| AC-11 | ブートストラップは、zip の SHA-256 不一致なら展開せず終了 1。hub.pub の指紋を表示して y/N を聞き、N・空入力なら終了 1 で、インストーラーも enroll も実行せず、authorized_keys に書かない（トークンは未消費） | A2（生成）・C2（受け） | 手順: ① 不一致: ブートストラップを `irm ... -OutFile b.ps1` で保存し、`$zipSha256` の値を 1 文字変えて実行 → 終了 1、`$destRoot` が作られていない ② N: そのまま実行して `N` を入力 → 終了 1、`authorized_keys`（Windows は `administrators_authorized_keys` も）の行数が実行前と同じ、`GET /api/enroll-tokens` の `state` が `active` のまま。Linux は `curl ... \| bash` で同様（`/dev/tty` から読む） |
| AC-12 | インストーラーは `config/hub-host.json` を既存の hosts.json にマージし、他のエントリーを保持する。他に `role:"hub"` があれば `peer` に変えて警告 | C1・C2 | テスト名案 `Install_MergeHubHost_PreservesOthers`（Windows・Linux）。手順: 新ルートに 2 件の hosts.json と hub-host.json を置き、マージ処理を実行（C1・C2 は、マージだけを行う引数か関数を報告に書く）→ 3 件になり、元の 2 件のキーが変わらない |
| AC-13 | `/api/enroll` は §3.7 の各項目の違反で該当のエラーを返し、トークンを消費しない | A2 | テスト名案 `Enroll_Validation_PerField`（§3.7 の表の 9 項目＋本文サイズ＝10 ケース: platform、hostId、hostname、user、lan、tailscale、mac、os、publicKey、16 KiB 超）。手順: 正しい本文から 1 項目ずつ壊して送り、エラーコードを表と照合。最後に `GET /api/enroll-tokens` の `state` が `active` |
| AC-14 | 同じ hostname・LAN の登録が来ても既存の登録待ちは残り、新エントリーに `duplicateOf` が付く。同じ公開鍵は 409 `duplicate_key`（`replace` の更新を除く、§3.10）。20 件で 429 `pending_full` | A2 | テスト名案 `Enroll_NoReplace_Duplicates`。手順: 同じ hostname・別の鍵で 2 回 enroll（トークンは 2 つ）→ `state/pending-hosts.json`（既存の登録待ちファイル）に 2 件、2 件目に `duplicateOf`。同じ鍵で 3 回目 → 409。登録待ちを 20 件にした状態で 21 件目 → 429（20 件は JSON を直接書いて作ってよい） |
| AC-15 | 登録待ちカードとトークン発行画面に指紋が表示され、ピア画面の表示と一致する | A2 | 手順（ディレクターのプレイ確認）: 「+ PC を追加」→ コマンドと指紋の表示 → ピアで実行 → 承認カードの指紋を照合 |
| AC-16 | 許可外の Host（例 `evil.example:8766`）は全ルートで 421 `host_not_allowed`。`127.0.0.1:<port>`、`localhost:<port>`、`[::1]:<port>`、ハブの LAN IP、Tailscale 名は通る | A1 | テスト名案 `HostHeader_Allowlist`。手順: `curl.exe -s -w "%{http_code}" -H "Host: evil.example:18766" $B/api/health` → 421。`[::1]` は待ち受けが IPv4 のみなので、`-H "Host: [::1]:18766"` を付けて 127.0.0.1 へ送って確かめる（IPv6 で接続はできない） |
| AC-17 | 状態変更系は Origin 不一致で 403 `origin_mismatch`、`Content-Type: text/plain` で 415。Origin 無しの CLI 要求は通る | A1 | テスト名案 `StateChanging_Origin_ContentType`（表 4.5 の ○ の全ルート）。手順: `/api/refresh-quota` で 3 通り: `-H "Origin: http://evil.example"` → 403、`-H "Content-Type: text/plain"` → 415、Origin 無し・JSON → 200。他の ○ ルートはコード読みで同じ関数を通ることを確かめる |
| AC-18 | ループバックからでも、トークン無しの管理 API は 401 | A1 | テスト名案 `Loopback_NoImplicitAuth`。手順: `curl.exe -s -w "%{http_code}" -X POST -H "Content-Type: application/json" -d "{}" $B/api/refresh-quota` → 401 |
| AC-19 | `/api/status.token` は §4.3 の 4 条件をすべて満たすときだけ値を持つ | A1 | テスト名案 `Status_TokenDisclosure_Conditions`。手順: 条件をそろえた要求で値あり。次の 3 通りで空: `-H "Host: 192.0.2.10:18766"`（Host を許可リストに入る LAN 名に替える。hosts.example の lan）、`-H "Origin: http://evil.example"`、`-H "Sec-Fetch-Site: cross-site"`。非ループバックは別 PC から `curl http://<hub>:8766/api/status` で空 |
| AC-20 | `?token=` 付きで UI を開くと、読み込み後のアドレス欄から `token` が消える。`?token=` だけでは API は認証されない | A1 | 手順（プレイ確認）: LAN の別 PC から `http://<hub>:8766/?token=...` を開いてアドレス欄を見る。`curl "http://<hub>:8766/api/runs/x?token=<tok>"` → 401 |
| AC-21 | `rustdesk-password/reveal` は非ローカルから 403 `local_only` | A1 | テスト名案 `RustDeskReveal_LocalOnly`。手順: 同じ LAN の別 PC（またはハブ自身の LAN IP 宛て。接続元が LAN IP になる）から `curl -X POST -H "X-MeshDeck-Token: <tok>" -H "Content-Type: application/json" -d '{"id":"<ピア ID>"}' http://<hub の LAN IP>:8766/api/hosts/rustdesk-password/reveal` → 403 `local_only`。接続元 IP の許可（既存 `Test-AllowedClientIP`）で先に 403 になる場合は、エラー文字列が `local_only` であることまで確かめる |
| AC-22 | 表 4.5 の 32 行が server の実装と一致する（削除した 2 パスは 404。表にあるパスへの別メソッドは 405） | A1（A2・A3 で追加分を更新） | レビュー: server.ps1 のルート分岐を数え、表と 1 行ずつ照合。`curl -X PUT $B/api/status` → 405、`$B/download/new-pc.pub` → 404 |
| AC-23 | 旧名の移行（表 6.1）: 再インストール後に、旧タスク・旧ファイアウォール・旧マーカー・旧 drop-in（sshd・logind）・旧 sudoers・旧補助スクリプト・旧スキル・旧 PATH 項目・旧 ufw コメントの規則が残らず、新名が存在する | B2・C1・C2 | 手順（旧版の PC が要る。プレイ確認）: 旧版を入れた PC で `Install-Bridge.ps1 -HostId <id>` / `install-bridge.sh --host-id <id>` を実行し、`Get-ScheduledTask *Bridge*,*MeshDeck*`・`Get-NetFirewallRule -Name 'TwoPC-Bridge-*','MeshDeck-*'`・`~/.ssh/config`・`sshd_config`・`ls /etc/sudoers.d /usr/local/bin /etc/ssh/sshd_config.d /etc/systemd/logind.conf.d`・`sudo ufw status` を確認 |
| AC-24 | 旧名の参照は §6.3 の限定リストの場所だけで、各参照に `MIGRATION(` の目印がある | 全依頼 | レビュー: §6.3 末尾の `git grep`。統合の前に全体で 1 回 |
| AC-25 | `POST /api/messages` は `seq` を 1 ずつ採番して `state/messages.jsonl` に追記し、再起動後も続きの番号になる。最後の行が 64 KiB を超えていても、末尾が改行で終わっていなくても、再起動後の採番が巻き戻らない（M-9） | A3 | テスト名案 `Messages_SeqPersistsAcrossRestart`、`Messages_LongLastLine_Restart`。手順: 3 件送る（seq 1〜3）→ 再起動 → 1 件送って seq 4。続けて、text が 16 KiB 近い（`'<>&' * 5000` など、エスケープで長くなる文字）メッセージを送り、ファイル末尾の改行を 1 つ削ってから再起動 → 次の seq が直前 +1、ファイルの各行が JSON として読める |
| AC-26 | メッセージトークンで送ると、`from` は本文の値に関係なく持ち主の ID になる。他人宛ての `to` を指定した GET は 403 | A3 | テスト名案 `Messages_FromBoundToToken`、`Messages_ForbiddenRecipient`。手順: `POST /api/hosts/msg-token {"id":"win-peer"}`（配送は失敗してよい。`manualLoginCommand` からトークンを得る）→ そのトークンで `{"to":"hub-pc","from":"linux-peer","text":"x"}` を送り、応答の `from` が `win-peer`。`GET /api/messages?to=linux-peer` → 403 `forbidden_recipient` |
| AC-27 | メッセージトークンでは管理 API（例 `/api/runs/start`）が 401 | A3 | テスト名案 `MsgToken_CannotUseAdminApi`。手順: AC-26 のトークンで `POST /api/runs/start`（JSON `{}`）と `GET /api/enroll-tokens` → 401 |
| AC-28 | 2 MiB 超でローテーションし、`since` が保持範囲より古いと `gap:true` | A3 | テスト名案 `Messages_RotateAndGap`。手順: 16 KiB 近い text を約 130 件送る（PowerShell のループ）→ `state/messages.1.jsonl` ができ、`messages.jsonl` が小さくなる。さらに 130 件送って 2 回目のローテーション後、`GET /api/messages?since=0` → `gap:true` |
| AC-29 | text が空・16 KiB 超、meta が 4 KiB 超・深さ 6 以上・配列、kind 不正、to 不正のそれぞれが 400 | A3 | テスト名案 `Messages_Validation`（7 ケース）。手順: 各ケースを 1 回ずつ送り、エラーコード（`invalid_text`・`invalid_meta`・`invalid_kind`・`invalid_to`）を照合 |
| AC-30 | `pc msg send/inbox/wait/login/whoami` が pc.ps1 と pc.sh の両方で §5.5 の引数・既読位置・終了コード（0/1/2/3/4）どおり動く。ハブ上の既定の inbox は自分に関係するものだけ（m-17） | B1・C3 | テスト名案 `PcMsg_Ps1_*`、`PcMsg_Sh_*`。手順（プレイ確認）: ピアで `pc msg send hub-pc "hi"`、ハブで `pc msg wait -Timeout 30` が受け取る（終了 0）。終了コードの起こし方: 1＝`pc msg send`（引数なし）、2＝`pc msg wait -Timeout 3`（新着なし）、3＝`MESHDECK_HUB_URL=http://127.0.0.1:1`・`MESHDECK_MSG_TOKEN=msg_<43 文字>` を設定して `pc msg inbox`（到達不能）、4＝`MESHDECK_HUB_URL` を正しい URL・`MESHDECK_MSG_TOKEN` を形式だけ正しい別の値にして `pc msg inbox`（401）。pc.sh も同じ環境変数で確かめる（`MESHDECK_HUB_URL=... pc msg inbox; echo $?`） |
| AC-31 | 承認時にピアの `state/hub-link.json` が書かれ（Linux は 0600。Windows は利用者本人だけが読める ACL を保証しない＝既定の継承のまま）、失敗時は UI に手動ログインのコマンドが 1 回表示される（再表示はできない） | A3 | 手順（プレイ確認）: 承認後にピアのファイルを確認（Linux は `stat -c %a`）／ピアの sshd を止めて承認し、UI にコマンドが出て、画面を再読み込みすると消えていること |
| AC-32 | `Get-HubEndpoint` が §5.6 の 1〜5 の順で解決し、ハブ上では `127.0.0.1` と管理トークンを使う | B1 | テスト名案 `GetHubEndpoint_ResolutionOrder`。手順: ハブで `Import-Module .\lib\Capability.psm1 -Force; Get-HubEndpoint` の `Source` が `hub-local`、`BaseUrl` が `http://127.0.0.1:8766`。環境変数 2 つを設定すると `Source` が `env`。ピアで `state/hub-link.json` があれば `hub-link` |
| AC-33 | 変更したファイルがすべて開ける: `.ps1/.psm1` は **Windows PowerShell 5.1**（`powershell.exe`）で `[System.Management.Automation.Language.Parser]::ParseFile` のエラーが 0 件、`bash -n pc.sh setup/install-bridge.sh` が終了 0、`dashboard/index.html` をブラウザで開いてコンソールにエラーが無い（A 系だけ） | 全依頼 | 各担当の報告に実行結果を貼る |
| AC-34 | 新規ピアの sshd `AllowUsers` に、インストーラーを実行した利用者（`$env:USERNAME`）が含まれる。既存の `AllowUsers` の利用者と hosts.json の `user` も落ちない（B-1、§2.6） | C1 | 手順: ハブ 1 件だけの hosts.json（ハブの user はピアの利用者名と違う名前）で `Install-Bridge.ps1 -HostId <id>` を実行し、`Select-String -Path $env:ProgramData\ssh\sshd_config -Pattern '^AllowUsers'` に `$env:USERNAME` とハブの user の両方がある。2 回目の実行で利用者が減らない |
| AC-35 | 既存ピアの再登録（B-2、§3.10）: `replace:true` で既存 ID を予約したトークンで、同じ鍵の enroll が 409 にならず「更新」の登録待ちになり、`overwrite:true` の承認で hosts.json の行がマージ更新される（`bridgePath` などの追加キーが残る）。ホストを削除した後の同じ PC の新規登録も 409 にならない | A2（ハブ側）・C1・C2（受け側） | 手順（プレイ確認）: §6.2「既存ピア 1 台の移行手順」をそのまま行い、承認後の hosts.json の該当行を前後で比べる。続けてそのピアを `/api/hosts/remove` で消し、`replace` 無しのトークンで同じ PC を登録 → 201 |
| AC-36 | ハブ行や既存ピア行を `/api/hosts/add` で更新しても、`role` と要求に無いキー（`bridgePath`・`dashboardPort`・`tailscaleIp`・`sshPort`・`aliases`）が残る（M-1） | A1 | テスト名案 `HostsAdd_MergePreservesRoleAndKeys`。手順: 検証用ルートの hosts.json の `hub-pc` 行に `bridgePath`・`aliases` を足し、`POST /api/hosts/add {"id":"hub-pc","lan":"192.0.2.20",...}`（既存の必須項目だけ）→ hosts.json で `role:"hub"`・`bridgePath`・`aliases` が残り、`lan` だけ変わる |
| AC-37 | ハブ画面（`http://127.0.0.1:<port>/`）の初回表示で、操作ボタンが有効になり、公開鍵と登録待ちの一覧が表示される（M-2） | A1 | 手順（プレイ確認）: `start-dashboard.ps1` で開き、再読み込みなしで「+ PC を追加」などのボタンが押せる。開発者ツールのネットワーク欄で `/api/status` が 2 回（2 回目にヘッダー付き）で止まること |
| AC-38 | UI から zip・ハブ公開鍵・1 行コマンドが正しく使える: ウィザードは `POST /api/enroll-tokens` の `commands` を表示し、直接リンクの zip（ヘッダーを送れない）と `new-pc.pub` のリンクが無く、ハブ鍵は `/download/hub.pub` から表示し、report-only の案内は `--enroll-token` 付き。ハブの LAN が空なら LAN 版のコマンドを出さない（M-3、m-14） | A2 | 手順（プレイ確認）: ウィザードを開いてリンクを全部押す（401・404 が出ない）。表示されたコマンドをピアで実行して導入が進む。コード読み: `index.html` に `/download/bridge-setup.zip` への `<a href>` と `new-pc.pub` が無い |
| AC-39 | 既存 ID への承認は、`overwrite:true` が無ければ 409 `host_exists` で hosts.json と `state/keys/<id>.pub` を変えない。UI は旧・新の指紋を並べて表示し、確認後だけ `overwrite:true` を送る（M-4） | A2 | テスト名案 `Approve_ExistingId_RequiresOverwrite`。手順: 登録待ちを既存 ID（例 `win-peer`）で `POST /api/pending/approve`（`overwrite` 無し）→ 409、`state/keys/win-peer.pub` の更新時刻が変わらない。UI で同じ承認を押すと、旧・新の指紋と確認が出る（プレイ確認） |
| AC-40 | `pc agent <peer> ... -UseRunner` が、移行後のピア（`%USERPROFILE%\meshdeck`）と未移行のピア（旧 `Documents\PCsetup\bridge`）の両方で動き、移行後のピアに旧タスク `TwoPC-Bridge-AgentRunner` が残らない（M-5） | B2・C1 | 手順（プレイ確認。ピア 2 台、または 1 台で移行前後）: `pc agent <peer> -Engine claude -Prompt "echo ok" -UseRunner` が完了する。ピアで `Get-ScheduledTask -TaskName 'TwoPC-Bridge-AgentRunner'` が見つからず、`MeshDeck-AgentRunner` の実行パスが新ルートの runner |
| AC-41 | ホストの削除で、そのホストのメッセージトークンが失効し（以後 401）、`state/keys/<id>.pub` も消える | A1（鍵）・A3（トークン） | テスト名案 `HostsRemove_RevokesMsgTokenAndKey`。手順: AC-26 のトークンを持つ `win-peer` を `POST /api/hosts/remove` → 同じトークンで `GET /api/messages` が 401、`Test-Path $r\state\keys\win-peer.pub` が False、`state/msg-tokens.json` に `win-peer` が無い |
| AC-42 | 登録トークンの失効と上限: `revoke` したトークンは 403 `token_revoked`、有効なトークンが 10 件ある状態の 11 件目の発行は 429 `too_many_tokens`、失効・使用で枠が空けば再び発行できる | A2 | テスト名案 `EnrollToken_RevokeAndLimit`。手順: 10 回発行（201）→ 11 回目 429 → 1 件 revoke → 発行 201 → revoke したトークンで `setup-windows.ps1` → 403 `token_revoked`。存在しない id の revoke → 404 `token_not_found` |
| AC-43 | 文書が新仕様と一致する: README の導入・移行手順（§3.3・§6.2）、Dashboard の受信規則はハブだけ（U-10）、`docs/agent-skill.md` に `pc msg` の使い方と新タスク名、`dashboard-design.md` に認証とルート表の要点、`.gitignore` で `config/hub-host.json` と新しい `state/` ファイルが無視される | D | レビュー: 各文書を本書と読み合わせ。`git check-ignore config/hub-host.json state/messages.jsonl state/msg-tokens.json state/enroll-tokens.json` がすべて表示される。文書の検査（リンク切れ）を 1 回 |

AC の総数: 43（第 1 版の 33＋レビューの追加 9（AC-34〜AC-42）＋文書 1（AC-43））。

---

## 8. 未決事項

PL の決定（2026-12-19）で U-01〜U-11 は確定した。確定した内容は下表のとおりで、本文の該当箇所に反映済み。

| ID | 内容 | 決定 | 反映先 |
|---|---|---|---|
| U-01 | 配布経路の HTTPS 化 | **範囲外**。指紋の目視照合で補い、UI のトークン発行画面に「通信は暗号化されていません。指紋を必ず照合してください」と 1 行出す | §3.8、§3.9 |
| U-02 | 登録トークンの TTL | **ダウンロードは発行から 30 分、`/api/enroll` は発行から 60 分** | §0、§3.1、§3.2 |
| U-03 | 指紋確認の y/N を省く `--yes` | **設けない** | §3.4 |
| U-04 | ピア同士の hosts.json の共有 | **別 WP**。ただし移行時の旧ルートの hosts.json の引き継ぎは今回行う | §6.1 |
| U-05 | メッセージの送信量の制限 | **制限なし** | §5 |
| U-06 | `/api/status` の未認証の項目 | **現行維持** | §4.5 #4 |
| U-07 | 承認時の SSH の待ちで server が止まる | **許容**。ssh config の同期（最大 15 秒）と配送（最大 15 秒）で**合計最大約 30 秒**止まる。CLI（`pc msg`）は一時的な接続失敗を即座に終了 3 にせず、時間切れまで再試行する | §5.5、§5.6 |
| U-08 | 鍵ファイル名の変更 | **変更しない** | §2.5 |
| U-09 | 本書の置き場所 | **解決済み**（平坦化が完了し `docs/design/` に配置済み）。項目を削除 | — |
| U-10 | Dashboard のファイアウォール規則 | **ハブだけ**。変更点は D が README に書く | §6.1 |
| U-11 | ピアの CLI が使うトークン | **ピアはメッセージトークンのみ**（リポジトリ内に、ピアからハブの管理 API を呼ぶ箇所は無い。リポジトリ外の手製スクリプトは未確認） | §5.6 |

残る未決事項:

| ID | 内容 | 本書での仮の扱い |
|---|---|---|
| U-12 | 低速クライアント（ヘッダーを 1 バイトずつ送る）で server が止まる（現行から。読み取り 1 回ごとに 15 秒の待ち） | 本書の範囲では対策しない（§3.8 の残存リスク）。必要なら別 WP で要求全体の締め切りを入れる |
| U-13 | Windows の `state/hub-link.json` の ACL（利用者本人だけに絞るか） | 既定の継承のまま（利用者のプロファイル配下なので他の一般利用者は読めない想定。保証はしない）。必要なら別 WP |

---

## 9. レビュー指摘の反映表

レビュー報告 md-wp1-design-R（2026-12-19）の全 31 件。「反映箇所」の節番号は本書と分冊（§3＝[enrollment.md](enrollment.md)、§5＝[messaging.md](messaging.md)）の通し番号。

| ID | 指摘の要旨 | 扱い | 反映箇所 |
|---|---|---|---|
| B-1 | 新規ピアの `AllowUsers` がハブの user だけになる | 採用 | §2.6（合成規則）、§7.1 C1、AC-34 |
| B-2 | 既存ピアが再登録できない（`duplicate_key`・`host_exists`・別 ID、remove 後も 409） | 採用 | §3.9（`replace`）、§3.10（同じ鍵は更新扱い）、§3.7（重複判定の例外）、§1.5・§4.5 #14（remove で鍵とメッセージトークンを削除）、§6.2（既存ピアの手順）、AC-35・AC-41 |
| B-3 | 3 並列とスタブ禁止が両立しない。C も B の関数を使う | 採用 | §7.1（WP0 を先行、製造の順序）、§7.2（利用側に C1 を追加） |
| M-1 | 既定 `peer` でハブが消え、approve/add で追加キーが消える | 採用 | §1.5（マージ規則、既定 `peer` は新規だけ）、AC-36 |
| M-2 | ハブの画面で初回に操作ボタンが無効のまま | 採用 | §4.3（1 回だけ再取得）、AC-37 |
| M-3 | zip・pub のリンクとウィザードの撤去・置換が書かれていない | 採用 | §3.9「UI の作業」、AC-38 |
| M-4 | 既存 ID への承認が確認なしに上書きする | 採用 | §1.5（`overwrite:true` 必須）、§3.7（`duplicateOf` に ID を含める）、§3.9（旧・新の指紋の並列表示）、AC-39 |
| M-5 | 旧タスクが残る。runner の候補に新パスが無い。旧パスが §6.3 の許可外 | 採用 | §6.1（インストーラーの旧タスク解除と `-InstallTask`、候補順 ①②③）、§6.3（`pc.ps1`・`Capability.psm1`・`pc.sh`・`Install-Bridge.ps1` を追加）、AC-40 |
| M-6 | ハブのリポジトリを旧展開先と誤認。移行で hosts.json の他ピアが消える | 採用 | §6.1（検知の除外条件、hosts.json の引き継ぎ、旧 state は引き継がない）、§6.2（ハブ自身の移行） |
| M-7 | y/N で N のときの動作が未定 | 採用 | §3.4 手順 5（N・空入力は終了 1、インストーラーも enroll も実行しない）、AC-11 |
| M-8 | `ssh <id>` が Tailscale だけのホストで失敗。書き込みコマンドが未定義 | 採用 | §5.6「配送の手順」（`<id>`→`<id>-ts`、Windows は `-EncodedCommand`、Linux は `umask 077; cat > tmp && chmod 600 && mv`、BOM 無し UTF-8、非同期読み） |
| M-9 | 起動時に末尾 64 KiB だけ読むと seq が巻き戻る | 採用 | §5.2（全行走査、上限約 4 MiB、末尾改行の補正）、§5.5（`lastSeq < cursor` で 0 から）、AC-25 |
| M-10 | 持ち主の無い文書がある | 採用 | §7.1 D（README・agent-skill・dashboard-design・.gitignore）、tests は各依頼で直してよい・新規は T、AC-43 |
| M-11 | A が 1 依頼に収まらない | 採用 | §7.1（A1・A2・A3、B1・B2、C1・C2・C3 に分割。各 TODO 9 件以内） |
| m-1 | `$OutgoingDir` は既に `state/dist`。§4.5 冒頭のパスが古い | 採用 | §0、§4.5 冒頭 |
| m-2 | 理由句に 409・415・421・429 が無い | 採用 | §4.6（理由句の追加。405・413 も） |
| m-3 | `<tailscale>.*.ts.net` が他人の tailnet も通す | 採用 | §4.1-3（`Self.DNSName` と完全一致） |
| m-4 | ループバックの localStorage 非保存と `?token=` が衝突 | 採用 | §4.3（`start-dashboard.ps1` の `?token=` を削除、A1） |
| m-5 | `-Config` 省略時のルート、StrictMode、H9 の例外、テストの `lib/` | 採用 | §1.2 の注記 |
| m-6 | `new-pc` の role が未知の値の場合が未定 | 採用 | §1.3（H10 と legacy の条件） |
| m-7 | 既存の自ホスト解決関数 3 つの扱いが未定 | 採用 | §2.2「既存の自ホスト解決関数の扱い」（中身を置き換え、名前は残す） |
| m-8 | logind drop-in と ufw コメント・管理コメントが対応表に無い | 採用 | §6.1（3 行追加）、§6.3（`install-bridge.sh` に追加）、AC-23 |
| m-9 | Linux は `.Self.HostName` を送り 400 になり得る | 採用 | §3.7 `tailscale` 行（DNSName の先頭ラベル）、§7.1 C2 |
| m-10 | 既存の保存が「削除→移動」で原子的でない | 採用 | §3.1、§5.6（`[IO.File]::Replace`、新規は Move）。完全な原子性は保証しない（§0） |
| m-11 | pwsh 7 の `ConvertFrom-Json` が ISO 日時を DateTime にする | 採用 | §3.2（`DateTimeOffset` の UTC に変換してから比較・保存） |
| m-12 | トークン消費と登録待ちの保存の順序が未定 | 採用 | §3.7「保存の順序」（トークンを used で保存→登録待ちを保存。fail closed） |
| m-13 | ps1 と zip の取得の間の再生成でハッシュ不一致。削除は更新時刻で検出できない | 採用 | §3.4（zip 取得時は再生成しない）、§3.6（起動時に 1 回再生成） |
| m-14 | ハブの `lan` が空だと 127.0.0.1 のコマンドになる | 採用 | §3.9（LAN 版は `null`、両方無ければ 409 `hub_address_missing`）、§4.6、AC-38 |
| m-15 | `Depth 8` で深い meta が文字列に潰れる | 採用 | §5.1（深さの数え方）、§5.3（`-Depth 12`） |
| m-16 | `-File` 経由で JSON の二重引用符が落ちる | 採用 | §5.5（`-MetaFile`／`--meta-file` を追加） |
| m-17 | ハブ上の inbox がピア同士の会話も拾う | 採用 | §5.5（ハブ上の既定の絞り込み、`-Everyone` で全件） |

件数: Blocker 3、Major 11、Minor 17、計 31 件。すべて採用（不採用なし）。
