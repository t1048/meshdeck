# MeshDeck (`meshdeck`)

複数台の Windows / Linux PC 間で AI エージェント（Claude Code / Antigravity / Cursor）の委譲・クォータ監視・SSH/Tailscale 接続・ファイル転送・GUI 起動・Wake-on-LAN を行うためのローカルファースト運用ツールキットです。

外部ランタイム依存を最小限に抑え、Windows 標準の PowerShell 5.1 と OpenSSH / Bash で動作します。

## 構成

### マルチ PC 連携 CLI (`pc`) & Web ダッシュボード
複数台の Windows + Linux（Linux Mint Xfce / Ubuntu / Debian 等）ノードを統合管理します。

- `pc.ps1` / `pc.cmd` / `pc.sh`: 統一 CLI（`status` / `quota` / `sh` / `ps` / `push` / `pull` / `agent` / `ide` / `runs` / `wait` / `logs` / `gui` / `doctor` / `wake`）
- `dashboard/server.ps1` & `dashboard/index.html`: ブラウザから各 PC の稼働状態・AI クォータ・ジョブ履歴・新規ノード承認を操作できる Web ダッシュボード（既定 `TCP 8766`）
- `lib/Capability.psm1`: LAN 優先 / Tailscale 自動フォールバック名前解決、クォータ収集、最適ノード・エンジン自動選択
- `runner/agent-runner.ps1`: Windows 対話セッション上でエージェントジョブを実行する常駐ランナー
- `setup/`: Windows (`Install-Bridge.ps1`, `Register-PeerKey.ps1`) および Linux (`install-bridge.sh`) 向けセットアップスクリプト
- `config/hosts.example.json`: ホスト定義テンプレート（実運用時は `hosts.json` にコピーして使用）
- `docs/`: AI エージェント向けスキルドキュメント（`docs/agent-skill.md`）および設計書（`docs/design/`）
- `tests/`: CLI・ダッシュボード API の自動テストスクリプト

## クイックスタート

### マルチ PC 連携 & ダッシュボード

1. ホスト定義テンプレートをコピーして編集します：
   ```powershell
   Copy-Item .\config\hosts.example.json .\config\hosts.json
   ```
   `config/hosts.json` に各 PC のホスト名・SSH ユーザー・LAN IP・Tailscale ホスト名・MAC アドレスを設定します。

2. ダッシュボードを起動します：
   ```powershell
   powershell -NoProfile -ExecutionPolicy Bypass -File .\dashboard\server.ps1
   ```
   ブラウザで `http://127.0.0.1:8766/` を開きます。`+ PC を追加` ウィザードから Linux / Windows ノードの 1 行導入コマンドを発行できます。

3. CLI から疎通やクォータを確認します：
   ```powershell
   .\pc.cmd status
   .\pc.cmd quota -Fresh
   .\pc.cmd agent auto -Engine auto -Prompt "リポジトリ構成を要約して"
   ```

## テスト実行

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File .\tests\pc.Tests.ps1
powershell -NoProfile -ExecutionPolicy Bypass -File .\tests\dashboard.Tests.ps1
```

## セキュリティ注意点

- **機密ファイルはコミットしない**: `dashboard/token.txt`, `config/hosts.json`, `state/`, `runner/queue/`, `runner/done/` は `.gitignore` で除外されています。実環境のトークン・IP・ホスト名・MAC アドレス・実行ログをリポジトリへ含めないでください。
- **ネットワークアクセス制限**: `dashboard/server.ps1` はループバック・プライベート LAN（RFC1918 / link-local）・Tailscale（CGNAT `100.64.0.0/10`）以外からの接続を拒否し、リモート操作にはトークン認証を必須としています。
- **エージェント委譲は読み取り専用が既定**: `pc agent` およびダッシュボードからの実行は既定で読み取り専用です。書き込みを伴う `-AllowWrite` は必要な場合にのみ明示的に使用してください。

## ライセンス

[MIT License](LICENSE)

