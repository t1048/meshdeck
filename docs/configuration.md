# 設定リファレンス

[README](../README.md) / [構成](architecture.md) / [API](api.md) / [セキュリティ](security.md)

## `config/hosts.json`

`config/hosts.example.json` をコピーして作ります。Git には含めません。UTF-8 の JSON で、`hosts` の下にホスト ID をキーとした行を置きます。

```json
{
  "hosts": {
    "hub-pc": {
      "hostname": "HUB-PC",
      "user": "your-user",
      "role": "hub",
      "platform": "windows",
      "lan": "192.0.2.10",
      "tailscale": "hub-pc"
    },
    "linux-peer": {
      "hostname": "LINUX-PEER",
      "user": "your-user",
      "role": "peer",
      "platform": "linux",
      "lan": "192.0.2.12",
      "mac": "00:00:00:00:00:03",
      "antigravityRemoteSsh": true
    }
  }
}
```

ホスト ID は、登録・承認で作る場合 `^[a-z0-9][a-z0-9-]{1,31}$` です。

「必須」は、その機能を使うのに必要という意味です。読み込み時は未指定でも既定値で補います。

| キー | 型 | 必須 | 既定 | 内容 |
|---|---|---|---|---|
| `role` | `"hub"` \| `"peer"` | ハブの行は必須 | `peer` | `hub` はちょうど 1 台。不明な値は警告して `peer` |
| `hostname` | 文字列 | 推奨 | ホスト ID | OS のコンピューター名。自ホストの判定に使う |
| `user` | 文字列 | SSH に必要 | 空 | SSH ユーザー名（`^[A-Za-z0-9._-]{1,32}$`） |
| `platform` | `"windows"` \| `"linux"` | 推奨 | `windows` | OS の種類 |
| `lan` | 文字列 | `lan` か `tailscale` の一方 | 空 | LAN の IP またはホスト名 |
| `tailscale` | 文字列 | 同上 | 空 | Tailscale のホスト名 |
| `tailscaleIp` | 文字列 | 任意 | 空 | `tailscale` が空のときの接続先 |
| `sshPort` | 整数 | 任意 | `22` | SSH ポート |
| `mac` | 文字列 | `wake` に必要 | 空 | MAC アドレス（`aa:bb:cc:dd:ee:ff` か `-` 区切り） |
| `os` | 文字列 | 任意 | 空 | 表示用の OS 名 |
| `bridgePath` | 文字列 | 任意 | `~/meshdeck` | 相手 PC の展開先が既定と違う場合に指定 |
| `dashboardPort` | 整数 1–65535 | 任意（ハブの行） | `8766` | 下の注意を参照 |
| `antigravityRemoteSsh` | 真偽値 | 任意 | Linux は `true`、Windows は `false` | `pc ide` の対象にするか |
| `engines` | 文字列の配列 | 任意 | 画面から追加すると `["agy","claude","cursor"]` | 記録用。委譲先の選択は実際に検出した状態で行う |
| `aliases` | 文字列の配列 | 任意 | なし | CLI でホストを指定するときの別名 |
| `subnetBroadcast` | 文字列 | 任意 | `lan` の第 4 オクテットを 255 にした値 | `pc wake` の追加の宛先（`pc.ps1` のみ） |

注意:

- **`dashboardPort`**: ファイアウォール規則と `pc msg` の接続先が参照します。サーバー自体は読みません。8766 以外にする場合は `dashboard/server.ps1 -Port <番号>` で起動してください（`start-dashboard.ps1` は 8766 固定）。
- `pc.ps1` 系は別名キーも受け付けます（例: `lanIp`、`tailscaleHost`、`macAddress`、`bridge_path`）。`pc.sh` やダッシュボードは別名を読まないので、表の名前を使ってください。
- 接続時は `lan`、次に Tailscale の順で SSH ポートを確認します。`<ホスト ID>-ts` を指定すると Tailscale を使います。
- ダッシュボードの操作（承認、手動追加、削除）はこのファイルを書き換えます。

### `config/hub-host.json`

ハブが配布 zip に入れる、ハブの行だけ（MAC とエンジンは含まない）のファイルです。ピアの導入時に `config/hosts.json` へマージします。手で編集する必要はありません。Git には含めません。

## `state/` のファイル

すべて実行時に作られます。手で編集しないでください。

| ファイル | 形式の要点 |
|---|---|
| `enroll-tokens.json` | `{version, tokens:[{id, sha256, createdAt, expiresAt, enrollExpiresAt, platform, hostId, replace, usedAt, usedByPendingId, revokedAt}]}`。平文トークンは保存しない。期限切れ・使用済み・失効から 24 時間後の次の保存で削除 |
| `pending-hosts.json` | 登録待ちの一覧（`pendingId`、`suggestedId`、ホスト情報、`publicKey`、`fingerprint`、`duplicateOf`、`updateOf`、`sourceIp`、`receivedAt` など）。最大 20 件 |
| `msg-tokens.json` | `{version:1, hosts:{<id>:{sha256, createdAt, lastUsedAt}}}`。平文は保存しない |
| `hub-link.json` | `{version:1, hostId, hubId, hubLan, hubTailscale, dashboardPort, msgToken, issuedAt}`。**平文のメッセージトークンを含む**。`pc msg login` で作った場合は一部の項目が空になる |
| `self.json` | `{version:1, hostId, writtenAt}` |
| `msg-cursor.json` | `{version:1, hubId, lastSeq}`（`pc msg` の既読位置） |
| `capabilities.json` | ホストごとの配列。`host`、`transport`、`engines.{claude,agy,cursor}` に `installed`、`path`、`loggedIn`、`plan`、`fiveHourPct`、`weekPct`、`accountKey`、`sharedWith`、`state`、`note`。キャッシュは 600 秒 |
| `rustdesk-passwords.json` | `{version:1, passwords:{<id>:{password, updatedAt, provisioned}}}`。Windows では `password` を `dpapi:<base64>`（DPAPI CurrentUser）で保存し、ACL を利用者と SYSTEM に絞る。Linux は平文で権限 0600 |

自ホスト ID は、明示指定 → `hub-link.json` → `self.json` → `hosts.json` の `hostname` 一致（Linux はホスト名から生成する場合あり）の順で決まります。

このほか `state/` には `runs/`、`keys/`、`dist/`、`messages.jsonl`、`messages.1.jsonl`、`dashboard.log` ができます。

## ダッシュボードのトークン

`dashboard/token.txt`（32 桁の 16 進数）は、初回起動時に自動生成する管理トークンです。Git には含めません。

## 環境変数

| 変数 | 使う場所 | 内容 |
|---|---|---|
| `MESHDECK_HUB_URL` | `pc msg` | ハブの URL。`MESHDECK_MSG_TOKEN` と両方あるときだけ使う |
| `MESHDECK_MSG_TOKEN` | `pc msg` | `msg_` で始まればメッセージトークン、それ以外は管理トークン扱い |
| `MESHDECK_ENROLL_TOKEN` | `setup/install-bridge.sh` | `--enroll-token` の代わり |
| `MESHDECK_RUSTDESK_PASSWORD` | 両インストーラー | 設定する RustDesk 固定パスワード（12–64 文字の英数字）。旧名も読む（移行用） |
| `MESHDECK_HTTP_CLIENT` | `pc.sh` | `python3` を指定すると `curl` を使わない（主にテスト用） |
| `MESHDECK_JSON_TOOL` | `setup/install-bridge.sh` | `python3` か `jq` を強制（主にテスト用） |

`MESHDECK_HTTP_TOKEN` は `pc.sh` が内部でトークンを子プロセスに渡すためのもので、設定する必要はありません。

## 起動オプション

- `dashboard/server.ps1`: `-Port`（既定 8766）、`-BridgeRoot`（`config/`、`state/`、`dashboard/token.txt` の基準ディレクトリ）、`-SshConfigFile`（配送に使う ssh 設定）。
- `setup/install-bridge.sh`: `--help` で一覧を表示。
- `setup/Install-Bridge.ps1`: `-HostId`、`-SkipWinget`、`-LockDownSsh`、`-InterfaceAlias`、`-SkipTests`、`-RepairRustDesk`、`-RustDeskPassword`。
