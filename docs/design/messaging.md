# 設計書（分冊）: エージェント間メッセージ

- 本体: [hub-role-enrollment-messaging.md](hub-role-enrollment-messaging.md)（§0 用語、§4 API セキュリティ、§7 作業分担と受け入れ基準、§9 レビュー指摘の反映表）
- 節番号は本体と通しで使う（本書は §5）。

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
| meta | 省略可。JSON オブジェクトのみ。`ConvertTo-Json -Compress` で 4 KiB 以下、深さ 5 以下。**深さの数え方**（m-15）: `meta` のオブジェクト自体を 1 とし、その中のオブジェクト・配列に入るたびに 1 足す（`{"a":1}` は 1、`{"a":{"b":[1]}}` は 3）。スカラー値は数えない |
| senderIp | 接続元 IP（記録用） |

旧 `hub/` との違い: キー `id` → `seq`。`from` を本文から取らない。`to` の既定 `all` をやめ必須に。text・meta の上限を新設。

### 5.2 採番・読み出し・ローテーション（担当 A3）

- 起動時（M-9）: `messages.1.jsonl`（あれば）と `messages.jsonl` の**全行を走査**し、解析できる行の `seq` の最大値を得る（2 ファイルの合計は約 4 MiB＋1 行が上限なので、全行を読んでも量に上限がある）。両方無ければ 0。`$script:NextMsgSeq = 最大の seq + 1`。壊れた行は読み飛ばす。末尾の 64 KiB だけを読む方式はとらない（text 16 KiB は JSON エスケープで最大約 6 倍になり、PS 5.1 は `<>&'` も `\uXXXX` にするので、1 行が 64 KiB を超え得て、seq が巻き戻るため）。
- 追記: 追記の前に、`messages.jsonl` が空でなく末尾が `\n` でなければ、まず `\n` を 1 つ書く（前回の書き込みが途中で落ちた行と、新しい行がつながらないようにする）。その後 `AppendAllText` で 1 行（UTF-8 BOM 無し）。成功後に `NextMsgSeq++`。server は単一スレッドで要求を 1 件ずつ処理するので、同時追記の排他は不要（この前提を server.ps1 にコメントで書く）。
- ローテーション: 追記後に `messages.jsonl` が 2 MiB を超えたら、`messages.1.jsonl` を削除し、`messages.jsonl` を `messages.1.jsonl` に改名し、空の `messages.jsonl` を作る。保持の上限は 2 ファイル分（約 4 MiB＋1 行）。「削除→改名→作成」の途中で落ちた場合、1 世代分のメッセージを失い得る（**保証しない**）。seq は起動時の全行走査で続きから採番するので、残ったファイルの範囲では重複しない。
- 単調性: 上の起動時の走査と末尾改行の補正により、`seq` は残っている行の範囲で単調増加になる。両方のファイルが失われた場合（利用者が消した場合を含む）は 1 から採番し直す（保証しない。CLI は §5.5 の巻き戻り検出で読み直す）。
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

- 応答の JSON は `ConvertTo-Json -Depth 12` で作る（m-15。meta の深さ 5 に、応答の外側の深さを足しても潰れないため。既存の共通応答の `-Depth 8` はメッセージの応答では使わない）。§5.4 の応答も同じ。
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

| 操作 | pc.ps1（担当 B1） | pc.sh（担当 C3） |
|---|---|---|
| 送信 | `pc msg send <to> <text> [-Kind chat] [-Meta '<json>'] [-MetaFile <path>] [-TextFile <path>]` | `pc msg send <to> <text> [--kind chat] [--meta '<json>'] [--meta-file <path>] [--text-file <path>]` |
| 受信箱 | `pc msg inbox [-Since <n>] [-All] [-Everyone] [-Limit 100] [-Json]` | `pc msg inbox [--since <n>] [--all] [--everyone] [--limit 100] [--json]` |
| 待機 | `pc msg wait [-Since <n>] [-Timeout 120] [-PollSec 2] [-Everyone] [-Json]` | `pc msg wait [--since <n>] [--timeout 120] [--poll-sec 2] [--everyone] [--json]` |
| 手動ログイン | `pc msg login <hubUrl> <msgToken> [-HostId <id>]` | `pc msg login <hubUrl> <msgToken> [--host-id <id>]` |
| 状態 | `pc msg whoami` | `pc msg whoami` |

表記の差: PowerShell は `-Name`（大小無視。既存 pc.ps1 の `$Rest` 解析に合わせる）、sh は `--kebab-case`（既存 pc.sh の `--engine` 等と同じ）。値の意味・既定値・終了コードは同じ。`-TextFile`/`--text-file` を使うときは `<text>` を省略する（両方あれば終了 1）。`-TextFile -`／`--text-file -` は標準入力から読む。

`-Meta` と `-MetaFile`（m-16）: `pc.cmd` は `pwsh`（無ければ `powershell`）の `-File pc.ps1 %*` を経由するので、cmd・PowerShell 5.1 からネイティブコマンドに渡すと JSON の二重引用符が落ちやすい。確実に渡すには `-MetaFile <path>`（`--meta-file <path>`。UTF-8 の JSON ファイル。`-` は標準入力）を使う。`-Meta` と `-MetaFile` の両方があれば終了 1。`-Meta` の値が JSON として読めなければ終了 1 で `ERROR: -Meta is not valid JSON (use -MetaFile to avoid shell quoting issues)`。B1 は `-Meta '{"a":1}'` を PowerShell 5.1・PowerShell 7・cmd（`pc msg send ... -Meta "{\"a\":1}"`）の 3 つから実行して、届いた meta を報告に書く。

ハブ上の既定の絞り込み（m-17）: ハブ上の CLI は管理トークンを使うので、API は全員の会話を返す。CLI は既定で「`to` が自分か `all`、または `from` が自分」のものだけを表示・待機の対象にする（ピアのメッセージトークンでの結果と同じ見え方にする）。`-Everyone`／`--everyone` を付けると全件を対象にする。既読位置は絞り込みの前の最大 seq まで進める。

動作:

- 既読位置: `state/msg-cursor.json` `{"version":1,"hubId":"hub-pc","lastSeq":57}`。`hubId` が現在のハブと違えば 0 から読み直す。応答の `lastSeq` が既読位置より小さい（server 側の採番が巻き戻った）ときも、既読位置を 0 にして読み直す（M-9）。
- 一時的な接続失敗（U-07）: 承認の処理中は server が最大約 30 秒応えない。`wait` は接続失敗・時間切れを即座に終了 3 にせず、`Timeout` まで `PollSec` ごとに再試行する（`Timeout` までに 1 度も応答が無ければ終了 3）。`send`・`inbox` は 1 回の要求の待ちを 35 秒にし、失敗したら 1 回だけ再試行してから終了 3。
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

保存（ハブ側、担当 A3）: `state/msg-tokens.json`。平文は保存しない。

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

- 承認（`/api/pending/approve`）と `POST /api/hosts/msg-token` のときに、server がトークンを新しく発行し（既存は上書き＝旧トークンは失効）、下の「配送の手順」でピアの `state/hub-link.json` に書く（コマンド行にトークンを載せない）。ピアのルートは hosts.json の `bridgePath` があればそれ、無ければ既定（Windows `%USERPROFILE%\meshdeck`、Linux `~/meshdeck`）。待ちは配送全体で最大 15 秒。承認では既存 `Invoke-SyncSshConfig`（最大 15 秒）の後に行うので、**合わせて最大約 30 秒**、server の他の要求は待たされる（U-07 の決定で許容。CLI は §5.5 で再試行する）。
- `state/msg-tokens.json` の保存は §3.1 と同じ「一時ファイル→`[IO.File]::Replace`（新規は Move）」（m-10）。

配送の手順（M-8）:

1. 接続先の別名は `<hostId>` → `<hostId>-ts` の順に試す（`Register-PeerKey.ps1` は `lan` が無いホストに `Host <hostId>` を作らず `<hostId>-ts` だけを作るため）。最初に成功した方で終える。各試行は `ssh -o BatchMode=yes -o ConnectTimeout=5`。2 つの合計で 15 秒を超えたら打ち切る。
2. 書き込みコマンド（ピアの `platform` で選ぶ）:
   - Windows: `powershell -NoProfile -NonInteractive -EncodedCommand <base64>`。スクリプトは「標準入力を全部読み、`[IO.File]::WriteAllText(<一時>, <本文>, (New-Object Text.UTF8Encoding $false))` で書き、`[IO.File]::Replace`（無ければ Move）で `<ルート>\state\hub-link.json` にする。`state` フォルダーが無ければ作る」。sshd の既定シェルが cmd でも PowerShell でも、`powershell -EncodedCommand` は同じく動く。`<ルート>` は `$env:USERPROFILE` からスクリプト内で組み立てる（`~` の展開に頼らない）。
   - Linux: `sh -c 'umask 077; d="$HOME/meshdeck/state"; mkdir -p "$d" && cat > "$d/.hub-link.tmp" && chmod 600 "$d/.hub-link.tmp" && mv -f "$d/.hub-link.tmp" "$d/hub-link.json"'`（`bridgePath` があればその値を `d` に使う。値はシェル用に単一引用符で囲む）。既存ファイルの権限に関係なく 0600 になる。
3. 標準入力に渡す本文は UTF-8（BOM 無し）の JSON。ssh の起動・入出力は既存 `pc.ps1` の `Invoke-SshWithStdin` と同じ方式（標準出力・標準エラーは非同期で読む。デッドロックを避けるため）を server に写す（関数は A3 が `server.ps1` 内に置く。`pc.ps1` からは import しない）。
4. 終了コード 0 を成功とする。それ以外・時間切れは失敗。
- 配送に失敗したら、応答に `msgTokenDelivered:false` と `manualLoginCommand`（例 `pc msg login http://192.0.2.10:8766 msg_... -HostId win-peer`。Linux のピアなら `--host-id`）を入れ、UI が 1 回だけ表示する（再表示はできない。必要なら再発行）。

`POST /api/hosts/msg-token`（管理）: 要求 `{ "id": "win-peer" }` → 200 `{ "ok": true, "id": "win-peer", "msgTokenDelivered": true }` または `{ "ok": true, "id": "win-peer", "msgTokenDelivered": false, "manualLoginCommand": "..." }`。ハブ自身の ID は 400 `id_is_hub`（ハブ上の CLI は管理トークンを使う）。存在しない ID は 404 `host not found`（既存の文言）。

CLI の接続先とトークンの解決（`Get-HubEndpoint`。B1 が `Capability.psm1` に置き、Export する。C3 は `pc.sh` に `resolve_hub_endpoint` を同じ順序で実装）:

1. 環境変数 `MESHDECK_HUB_URL` と `MESHDECK_MSG_TOKEN` が両方あればそれ。
2. 自ホストがハブ（`Resolve-SelfHostId` が `Get-HubHost` の HubId と一致）なら、`http://127.0.0.1:<dashboardPort>` と `dashboard/token.txt`（管理トークン）。
3. `state/hub-link.json` があれば、`hubLan` → `hubTailscale` の順に `Test-TcpPort -ComputerName <addr> -Port <dashboardPort> -TimeoutMs 1200` で最初に開いた方。トークンは `msgToken`。
4. 無ければ `config/hosts.json` の `Get-HubHost` から同じ順で接続先を作るが、トークンが無いので終了 4「`pc msg login` を実行するか、ハブで再発行を」。
5. どれも到達できなければ終了 3。

ヘッダーは種別によらず `X-MeshDeck-Token`（server は `msg_` の接頭辞で種別を判定する）。ハブ上から送る要求の Host は `127.0.0.1:<port>` になり §4.1 を通る。

戻り値: `[PSCustomObject]@{ BaseUrl; Token; TokenKind = 'admin'|'msg'; HubId; SelfId; Source = 'env'|'hub-local'|'hub-link'|'hosts' }`。

