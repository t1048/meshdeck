# MeshDeck (`meshdeck`)

複数台の Windows / Linux PC 間で AI エージェント（Claude Code / Antigravity / Cursor）の委譲・クォータ監視・SSH/Tailscale 接続・ファイル転送・GUI 起動・Wake-on-LAN、および PC 移行時のエージェント協調引継ぎを行うためのローカルファースト運用ツールキットです。

外部ランタイム依存を最小限に抑え、Windows 標準の PowerShell 5.1 と OpenSSH / Bash で動作します。

## 構成

### 1. `bridge/` — マルチ PC 連携 CLI (`pc`) & Web ダッシュボード
複数台の Windows + Linux（Linux Mint Xfce / Ubuntu / Debian 等）ノードを統合管理します。

- `bridge/pc.ps1` / `bridge/pc.cmd` / `bridge/pc.sh`: 統一 CLI（`status` / `quota` / `sh` / `ps` / `push` / `pull` / `agent` / `ide` / `runs` / `wait` / `logs` / `gui` / `doctor` / `wake`）
- `bridge/dashboard/server.ps1` & `bridge/dashboard/index.html`: ブラウザから各 PC の稼働状態・AI クォータ・ジョブ履歴・新規ノード承認を操作できる Web ダッシュボード（既定 `TCP 8766`）
- `bridge/lib/Capability.psm1`: LAN 優先 / Tailscale 自動フォールバック名前解決、クォータ収集、最適ノード・エンジン自動選択
- `bridge/runner/agent-runner.ps1`: Windows 対話セッション上でエージェントジョブを実行する常駐ランナー
- `bridge/setup/`: Windows (`Install-Bridge.ps1`, `Register-PeerKey.ps1`) および Linux (`install-bridge.sh`) 向けセットアップスクリプト
- `bridge/config/hosts.example.json`: ホスト定義テンプレート（実運用時は `hosts.json` にコピーして使用）
- `bridge/docs/`: ダッシュボード設計書および AI エージェント向けスキルドキュメント
- `bridge/tests/`: CLI・ダッシュボード API の自動テストスクリプト

### 2. `hub/` — PC 引継ぎハブ（LAN Bridge）
新旧 2 台の PC 上の AI エージェント同士が会話・インベントリ共有・ファイル転送を行いながら環境移行を進めるための軽量 HTTP サーバーです。

- `hub/server.ps1`: LAN 限定・トークン認証付き軽量 HTTP サーバー（既定 `TCP 8765`）
- `hub/handoff.ps1`: CLI クライアント（`status` / `send` / `inbox` / `wait` / `files` / `upload` / `download` / `inventory`）
- `hub/dashboard.html`: 会話ログと共有ファイルを閲覧・操作できる Web UI
- `hub/config.example.json`: 接続設定テンプレート（実運用時は `config.json` にコピーして使用）
- `setup-firewall.ps1`: Windows ファイアウォールへ同一サブネット限定（`LocalSubnet`）の受信ルールを追加する管理者用スクリプト
- `OLD_PC_PROMPT.example.md`: 旧 PC 側のエージェントに貼り付ける引継ぎプロンプトのテンプレート

## クイックスタート

### Bridge（マルチ PC 連携 & ダッシュボード）

1. ホスト定義テンプレートをコピーして編集します：
   ```powershell
   Copy-Item .\bridge\config\hosts.example.json .\bridge\config\hosts.json
   ```
   `bridge/config/hosts.json` に各 PC のホスト名・SSH ユーザー・LAN IP・Tailscale ホスト名・MAC アドレスを設定します。

2. ダッシュボードを起動します：
   ```powershell
   powershell -NoProfile -ExecutionPolicy Bypass -File .\bridge\dashboard\server.ps1
   ```
   ブラウザで `http://127.0.0.1:8766/` を開きます。`+ PC を追加` ウィザードから Linux / Windows ノードの 1 行導入コマンドを発行できます。

3. CLI から疎通やクォータを確認します：
   ```powershell
   .\bridge\pc.cmd status
   .\bridge\pc.cmd quota -Fresh
   .\bridge\pc.cmd agent auto -Engine auto -Prompt "リポジトリ構成を要約して"
   ```

### Hub（PC 引継ぎハブ）

1. 設定テンプレートをコピーしてトークン・IP を設定します：
   ```powershell
   Copy-Item .\hub\config.example.json .\hub\config.json
   ```
   `hub/token.txt` にランダムな 48 文字 hex トークンを配置し、`hub/config.json` の `token` / `ip` / `server` を合わせます。

2. 必要に応じて管理者 PowerShell で同一サブネット限定のファイアウォール許可を追加します：
   ```powershell
   powershell -NoProfile -ExecutionPolicy Bypass -File .\setup-firewall.ps1 -InterfaceAlias "Wi-Fi"
   ```
   ※ 自宅 LAN でネットワークプロファイルを Private に変更したい場合のみ `-SetPrivate` を付与してください。

3. ハブサーバーを起動し、ダッシュボードを開きます：
   ```powershell
   powershell -NoProfile -ExecutionPolicy Bypass -File .\hub\server.ps1
   ```
   ブラウザで `http://127.0.0.1:8765/?token=<hub\token.txt の中身>` にアクセスします。

4. `OLD_PC_PROMPT.example.md` を参考に旧 PC 側のエージェントへ接続手順を渡し、引継ぎを進めます。完了後はサーバーを停止し、ファイアウォールルールを削除してください：
   ```powershell
   Remove-NetFirewallRule -DisplayName 'Antigravity-LAN-Handoff-8765'
   ```

## テスト実行

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File .\bridge\tests\pc.Tests.ps1
powershell -NoProfile -ExecutionPolicy Bypass -File .\bridge\tests\dashboard.Tests.ps1
```

## セキュリティ注意点

- **機密ファイルはコミットしない**: `hub/token.txt`, `hub/config.json`, `bridge/dashboard/token.txt`, `bridge/config/hosts.json`, `OLD_PC_PROMPT.md`, `bridge/state/`, `handoff/` は `.gitignore` で除外されています。実環境のトークン・IP・ホスト名・MAC アドレス・実行ログをリポジトリへ含めないでください。
- **ネットワークアクセス制限**: `hub/server.ps1` および `bridge/dashboard/server.ps1` はループバック・プライベート LAN（RFC1918 / link-local）・Tailscale（CGNAT `100.64.0.0/10`）以外からの接続を拒否し、リモート操作にはトークン認証を必須としています。
- **エージェント委譲は読み取り専用が既定**: `pc agent` およびダッシュボードからの実行は既定で読み取り専用です。書き込みを伴う `-AllowWrite` は必要な場合にのみ明示的に使用してください。
- **インベントリ収集の安全設計**: `hub/handoff.ps1 inventory` は読み取り専用であり、パスワード・API キー・トークン・SSH 秘密鍵・ブラウザ Cookie 等は収集しません。

## ライセンス

[MIT License](LICENSE)

