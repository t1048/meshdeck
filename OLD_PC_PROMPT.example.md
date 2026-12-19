# 旧PCの Antigravity に貼る引継ぎプロンプト（テンプレート）

`<HUB_HOSTNAME>` / `<HUB_LAN_IP>` / `<YOUR_HUB_TOKEN>` を実際の環境値に置き換えてから、**旧PCの Antigravity** に貼り付けてください。

---

```text
新PC（<HUB_HOSTNAME> / <HUB_LAN_IP>）への環境引継ぎを行います。
同じLAN上に新PCの Antigravity が用意した引継ぎハブ（HTTPサーバー）が動いています。
このPCからハブに接続し、新PCの Antigravity と協調して引継ぎを進めてください。

接続情報:
- Server: http://<HUB_LAN_IP>:8765
- Token: <YOUR_HUB_TOKEN>
- Role: old-pc

最初に以下の手順を実行してください:
1. 作業フォルダ（例: $env:USERPROFILE\pc-handoff）を作成し、クライアントを取得して config.json を作成する:
   $dir = Join-Path $env:USERPROFILE "pc-handoff"
   New-Item -ItemType Directory -Path $dir -Force | Out-Null
   $server = "http://<HUB_LAN_IP>:8765"
   $token = "<YOUR_HUB_TOKEN>"
   Invoke-RestMethod -Uri "$server/api/kit/handoff.ps1" -Headers @{ "X-Handoff-Token" = $token } -OutFile (Join-Path $dir "handoff.ps1")
   @{ role = "old-pc"; server = $server; token = $token } | ConvertTo-Json | Set-Content -Path (Join-Path $dir "config.json") -Encoding UTF8

2. 疎通確認とあいさつ送信:
   powershell -NoProfile -ExecutionPolicy Bypass -File "$dir\handoff.ps1" status
   powershell -NoProfile -ExecutionPolicy Bypass -File "$dir\handoff.ps1" send -To new-pc -Kind chat -Text "旧PC ($env:COMPUTERNAME) から接続しました！安全な環境インベントリを作成して送ります。"

3. 安全な環境インベントリ（アプリ一覧・CLIツール・VS Code拡張・プロジェクトフォルダ一覧・Antigravityのスキル/プラグイン名など）を収集してアップロード:
   powershell -NoProfile -ExecutionPolicy Bypass -File "$dir\handoff.ps1" inventory -OutDir $dir -UploadInventory
   powershell -NoProfile -ExecutionPolicy Bypass -File "$dir\handoff.ps1" send -To new-pc -Kind manifest -Text "inventory-$env:COMPUTERNAME.json を incoming にアップロードしました。確認して必要な項目を質問してください。"

4. その後は新PCからの返信を待機し、対話しながら引継ぎを進めてください:
   powershell -NoProfile -ExecutionPolicy Bypass -File "$dir\handoff.ps1" wait -Since 0 -TimeoutSec 300

重要な安全ルール:
- パスワード、APIキー、トークン、.env の中身、SSH秘密鍵、ブラウザのCookie/保存済みパスワードは、ユーザーの明示的な許可なしに絶対に送信・アップロードしないでください。
- まずインベントリを送った後は、何を新PCへ移行するか新PCおよびユーザーと確認してからファイルをアップロードしてください。
- 日本語で簡潔にやり取りしてください。
```

---

> ヒント: 接続がタイムアウトする場合は、新PC側で **管理者 PowerShell** を開いて以下を実行してください。
> ```powershell
> cd <PATH_TO_MESHDECK>
> powershell -NoProfile -ExecutionPolicy Bypass -File .\setup-firewall.ps1 -SetPrivate
> ```
> （`-SetPrivate` を付けずに実行すると、`Wi-Fi` を Public のまま同一サブネット限定で TCP 8765 だけ許可します。）
