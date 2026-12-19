# アーキテクチャ

[README](../README.md) / [設定](configuration.md) / [API](api.md) / [セキュリティ](security.md)

## 全体像

MeshDeck は「ハブ 1 台 ＋ ピア複数台」の構成です。ハブはダッシュボード（HTTP サーバー）を動かし、ホスト定義・登録・メッセージを管理します。PC 間の操作（コマンド実行、ファイル転送、エージェント委譲）は SSH で行います。LAN で届かなければ Tailscale に切り替えます。

```mermaid
flowchart LR
    Browser["ブラウザ"] -->|HTTP 8766| Server
    subgraph Hub["ハブ PC"]
        Server["dashboard/server.ps1"]
        CLI["pc.cmd / pc.ps1"]
        State[("state/ と config/")]
        Server --- State
        CLI --- State
        Server -->|pc.ps1 を起動| CLI
    end
    subgraph WinPeer["Windows ピア"]
        WinCLI["pc.ps1"]
        Runner["runner/agent-runner.ps1"]
    end
    subgraph LinuxPeer["Linux ピア"]
        LinCLI["pc.sh"]
    end
    CLI -->|SSH / RustDesk / RDP / WoL| WinPeer
    CLI -->|SSH / RustDesk / WoL| LinuxPeer
    Server -->|SSH で hub-link.json を配送| WinPeer
    Server -->|SSH で hub-link.json を配送| LinuxPeer
    WinCLI -->|HTTP /api/messages| Server
    LinCLI -->|HTTP /api/messages| Server
```

## ファイル構成

```mermaid
flowchart TD
    Root["meshdeck/"]
    Root --> Cli["pc.cmd, pc.ps1, pc.sh"]
    Root --> Lib["lib/Capability.psm1"]
    Root --> Dash["dashboard/"]
    Root --> Setup["setup/"]
    Root --> Runner["runner/agent-runner.ps1"]
    Root --> Config["config/hosts.example.json"]
    Root --> Docs["docs/"]
    Root --> Tests["tests/"]
    Dash --> Server["server.ps1, index.html, start-dashboard.ps1, start-dashboard.cmd"]
    Dash --> DashLib["lib/ Common, EnrollTokens, SetupPackage, Messages"]
    Dash --> Tmpl["templates/ setup-windows.ps1.tmpl, setup-linux.sh.tmpl"]
```

| パス | 役割 |
|---|---|
| `pc.cmd` | Windows の入口。`pwsh` があればそれで、なければ `powershell` で `pc.ps1` を起動する |
| `pc.ps1` | Windows の CLI |
| `pc.sh` | Linux の CLI（機能差は [README](../README.md#windows-と-linux-の機能対応)） |
| `lib/Capability.psm1` | ホスト定義の正規化、ハブ・自ホストの解決、LAN → Tailscale の切り替え、クォータ・エージェント状態の収集、委譲先の自動選択、ハブ接続先の解決 |
| `dashboard/server.ps1` | HTTP サーバー。接続元・ヘッダーの検査と全ルート |
| `dashboard/index.html` | Web UI（1 ファイル） |
| `dashboard/start-dashboard.ps1` / `start-dashboard.cmd` | サーバーの起動とブラウザ表示 |
| `dashboard/lib/Common.psm1` | 原子的なファイル保存、定数時間比較、ハッシュなどの共通関数 |
| `dashboard/lib/EnrollTokens.psm1` | 登録トークンの発行・保存・状態判定 |
| `dashboard/lib/SetupPackage.psm1` | 配布用 zip（`state/dist/meshdeck-setup.zip`）とブートストラップスクリプトの生成 |
| `dashboard/lib/Messages.psm1` | メッセージの保存、メッセージトークン、ピアへの配送 |
| `dashboard/templates/setup-windows.ps1.tmpl` | Windows ピアのブートストラップ |
| `dashboard/templates/setup-linux.sh.tmpl` | Linux ピアのブートストラップ |
| `runner/agent-runner.ps1` | Windows の対話セッションでジョブを実行する常駐ランナー |
| `setup/Install-Bridge.ps1` | Windows ノードの導入 |
| `setup/Register-PeerKey.ps1` | SSH 鍵の生成、`~/.ssh/config` の更新、相手の公開鍵の登録 |
| `setup/Test-Bridge.ps1` | 環境診断（`pc doctor` から呼ぶ） |
| `setup/Create-Shortcut.ps1` | ダッシュボードのデスクトップショートカット作成 |
| `setup/install-bridge.sh` | Linux ノードの導入 |
| `config/hosts.example.json` | ホスト定義のテンプレート |
| `docs/agent-skill.md` | AI エージェント向けの手順書（配布 zip にも含まれる） |
| `tests/pc.Tests.ps1` / `tests/dashboard.Tests.ps1` | CLI と API のテスト |

## 主な流れ

### ピアの登録

1. 管理者が登録トークンを発行する（`POST /api/enroll-tokens`）。
2. ピアがブートストラップを取得する。スクリプトは配布 zip の SHA-256 とハブ公開鍵の指紋を検査し、y/N を確認してから導入する。
3. ピアが `POST /api/enroll` で自分の情報と公開鍵を送る。ハブは登録待ちに置くだけで、`config/hosts.json` は変えない。
4. 管理者が承認する（`POST /api/pending/approve`）。`config/hosts.json` を更新し、SSH 設定を同期し、メッセージトークンをピアの `state/hub-link.json` に SSH で配送する。

### エージェント委譲

`pc agent` は `lib/Capability.psm1` で対象ホストへの接続経路を解決し、SSH で相手の CLI（`claude` / `agy` / `cursor-agent`）を起動します。結果はハブ側の `state/runs/<runId>/`（`request.json`、`stdout.json`、`stderr.log`、`exit.txt`）に保存します。

`<host>` か `-Engine` が `auto` のときは、`OFFLINE` などの使えない状態と、5 時間枠・週間枠が 99% 以上のエンジンを除き、`claude` → `agy` → `cursor`、次に `local` → `lan` → `tailscale`、次に使用率の低い順で選びます。使用率が取得できないエンジンは、同順位の中で後になります。

SSH の非対話セッションでは資格情報を読めない CLI があります。`-UseRunner` を付けると、相手の `runner/queue/` にジョブを置き、対話セッションのランナーが実行して `runner/done/` に結果を返します（Windows のみ）。

### メッセージ

ハブのサーバーは 1 リクエストずつ処理します。メッセージは `state/messages.jsonl` に追記し、約 2 MiB で `state/messages.1.jsonl` に退避します。`pc msg wait` はクライアント側のポーリングです。

## `state/` の役割

`state/` は実行時に作られるデータ置き場で、Git には含めません。

| 中身 | 内容 | 使う PC |
|---|---|---|
| `runs/<runId>/` | エージェント実行の記録 | 実行した PC |
| `keys/<id>.pub` | 承認したピアの公開鍵 | ハブ |
| `dist/meshdeck-setup.zip` | 配布用パッケージ | ハブ |
| `dashboard.log` | サーバーのログ | ハブ |
| `messages.jsonl`、`messages.1.jsonl` | メッセージ | ハブ |
| `pending-hosts.json`、`enroll-tokens.json`、`msg-tokens.json` | 登録とトークン | ハブ |
| `hub-link.json`、`self.json`、`msg-cursor.json` | ハブへの接続情報、自ホスト ID、既読位置 | 各 PC |
| `capabilities.json` | クォータ・エージェント状態のキャッシュ | 各 PC |
| `rustdesk-passwords.json` | RustDesk 固定パスワード | 設定した PC |

形式は [設定リファレンス](configuration.md#state-のファイル) を参照してください。

## 設計記録

設計時の判断は `docs/design/` に残しています（[ハブ・登録・API](design/hub-role-enrollment-messaging.md)、[登録トークン](design/enrollment.md)、[メッセージ](design/messaging.md)、[ダッシュボード UI](design/dashboard-design.md)）。実装と食い違う場合は実装が正です。
