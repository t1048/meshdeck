param(
    [Parameter(Position = 0)]
    [ValidateSet("status", "send", "inbox", "wait", "files", "upload", "download", "inventory", "help")]
    [string]$Action = "help",

    [string]$Server = "",
    [string]$Token = "",
    [string]$Role = "",

    # send options
    [string]$Text = "",
    [string]$TextFile = "",
    [string]$To = "",
    [string]$Kind = "chat",

    # inbox / wait options
    [int]$Since = 0,
    [int]$Limit = 50,
    [int]$TimeoutSec = 120,
    [int]$PollSec = 2,
    [switch]$All,

    # file options
    [string]$Path = "",
    [string]$RemotePath = "",
    [string]$OutPath = "",
    [string]$Dir = "",

    # inventory options
    [string]$OutDir = "",
    [switch]$UploadInventory
)

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

$Utf8NoBom = New-Object System.Text.UTF8Encoding($false)
$ConfigPath = Join-Path $PSScriptRoot "config.json"

if (Test-Path -LiteralPath $ConfigPath) {
    $cfg = Get-Content -LiteralPath $ConfigPath -Raw -Encoding UTF8 | ConvertFrom-Json
    if ([string]::IsNullOrWhiteSpace($Server)) {
        if ($cfg.role -eq "new-pc" -and $null -ne $cfg.PSObject.Properties["localServer"] -and -not [string]::IsNullOrWhiteSpace([string]$cfg.localServer)) {
            $Server = [string]$cfg.localServer
        } else {
            $Server = [string]$cfg.server
        }
    }
    if ([string]::IsNullOrWhiteSpace($Token)) { $Token = [string]$cfg.token }
    if ([string]::IsNullOrWhiteSpace($Role)) { $Role = [string]$cfg.role }
}

if ([string]::IsNullOrWhiteSpace($Role)) { $Role = "old-pc" }
if (-not [string]::IsNullOrWhiteSpace($Server)) { $Server = $Server.TrimEnd('/') }

function Assert-Configured {
    if ([string]::IsNullOrWhiteSpace($Server) -or [string]::IsNullOrWhiteSpace($Token)) {
        throw "Server and Token are required. Configure config.json next to handoff.ps1 or pass -Server and -Token."
    }
}

function Get-CommonHeaders {
    return @{
        "X-Handoff-Token" = $Token
        "X-Peer-Role"     = $Role
        "X-Peer-Host"     = $env:COMPUTERNAME
    }
}

function Invoke-HubJson {
    param(
        [string]$Method,
        [string]$Endpoint,
        $Body = $null
    )
    Assert-Configured
    $url = "$Server$Endpoint"
    $headers = Get-CommonHeaders
    $params = @{
        Uri             = $url
        Method          = $Method
        Headers         = $headers
        UseBasicParsing = $true
        TimeoutSec      = 30
    }
    if ($null -ne $Body) {
        $json = $Body | ConvertTo-Json -Depth 12 -Compress
        $params["Body"] = $Utf8NoBom.GetBytes($json)
        $params["ContentType"] = "application/json; charset=utf-8"
    }
    return Invoke-RestMethod @params
}

function Encode-RelPath {
    param([string]$Rel)
    $segs = $Rel.Replace('\', '/') -split '/'
    $encoded = @()
    foreach ($s in $segs) {
        if (-not [string]::IsNullOrEmpty($s)) {
            $encoded += [System.Uri]::EscapeDataString($s)
        }
    }
    return ($encoded -join '/')
}

function Get-FileSha256Hex {
    param([string]$FilePath)
    $sha = [System.Security.Cryptography.SHA256]::Create()
    $fs = [System.IO.File]::Open($FilePath, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]::Read)
    try {
        $hash = $sha.ComputeHash($fs)
        return (($hash | ForEach-Object { $_.ToString("x2") }) -join "")
    } finally {
        $fs.Dispose()
        $sha.Dispose()
    }
}

function Send-HubFile {
    param(
        [string]$LocalPath,
        [string]$RelPath,
        [string]$TargetDir
    )
    Assert-Configured
    if (-not (Test-Path -LiteralPath $LocalPath -PathType Leaf)) {
        throw "Local file not found: $LocalPath"
    }
    if ([string]::IsNullOrWhiteSpace($RelPath)) {
        $RelPath = Split-Path -Leaf $LocalPath
    }
    if ([string]::IsNullOrWhiteSpace($TargetDir)) {
        $TargetDir = if ($Role -eq "new-pc") { "outgoing" } else { "incoming" }
    }
    $localHash = Get-FileSha256Hex $LocalPath
    $fi = New-Object System.IO.FileInfo($LocalPath)
    $encoded = Encode-RelPath $RelPath
    $url = "$Server/api/files/${encoded}?dir=$([System.Uri]::EscapeDataString($TargetDir))"

    $req = [System.Net.HttpWebRequest]::Create($url)
    $req.Method = "PUT"
    $req.ContentLength = $fi.Length
    $req.ContentType = "application/octet-stream"
    $req.Timeout = 300000
    $req.ReadWriteTimeout = 300000
    $req.AllowWriteStreamBuffering = $false
    $req.Headers.Add("X-Handoff-Token", $Token)
    $req.Headers.Add("X-Peer-Role", $Role)
    $req.Headers.Add("X-Peer-Host", $env:COMPUTERNAME)

    $reqStream = $req.GetRequestStream()
    $fs = [System.IO.File]::Open($LocalPath, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]::Read)
    try {
        $buf = New-Object byte[] 65536
        while (($read = $fs.Read($buf, 0, $buf.Length)) -gt 0) {
            $reqStream.Write($buf, 0, $read)
        }
    } finally {
        $fs.Dispose()
        $reqStream.Close()
    }

    $resp = $req.GetResponse()
    try {
        $sr = New-Object System.IO.StreamReader($resp.GetResponseStream(), $Utf8NoBom)
        $respText = $sr.ReadToEnd()
        $sr.Close()
        $resObj = $respText | ConvertFrom-Json
    } finally {
        $resp.Close()
    }

    if ($resObj.sha256 -ne $localHash) {
        throw "SHA-256 mismatch! local=$localHash remote=$($resObj.sha256)"
    }
    return $resObj
}

function Receive-HubFile {
    param(
        [string]$RelPath,
        [string]$DestPath,
        [string]$SourceDir
    )
    Assert-Configured
    if ([string]::IsNullOrWhiteSpace($RelPath)) {
        throw "-RemotePath is required"
    }
    if ([string]::IsNullOrWhiteSpace($DestPath)) {
        $DestPath = Join-Path $PWD (Split-Path -Leaf $RelPath)
    }
    if ([string]::IsNullOrWhiteSpace($SourceDir)) {
        $SourceDir = if ($Role -eq "new-pc") { "incoming" } else { "outgoing" }
    }
    $parent = Split-Path -Parent ([System.IO.Path]::GetFullPath($DestPath))
    if (-not [string]::IsNullOrWhiteSpace($parent) -and -not (Test-Path -LiteralPath $parent)) {
        New-Item -ItemType Directory -Path $parent -Force | Out-Null
    }
    $encoded = Encode-RelPath $RelPath
    $url = "$Server/api/files/${encoded}?dir=$([System.Uri]::EscapeDataString($SourceDir))"

    $req = [System.Net.HttpWebRequest]::Create($url)
    $req.Method = "GET"
    $req.Timeout = 300000
    $req.ReadWriteTimeout = 300000
    $req.Headers.Add("X-Handoff-Token", $Token)
    $req.Headers.Add("X-Peer-Role", $Role)
    $req.Headers.Add("X-Peer-Host", $env:COMPUTERNAME)

    $resp = $req.GetResponse()
    try {
        $inStream = $resp.GetResponseStream()
        $fs = [System.IO.File]::Open($DestPath, [System.IO.FileMode]::Create, [System.IO.FileAccess]::Write, [System.IO.FileShare]::None)
        try {
            $buf = New-Object byte[] 65536
            while (($read = $inStream.Read($buf, 0, $buf.Length)) -gt 0) {
                $fs.Write($buf, 0, $read)
            }
        } finally {
            $fs.Dispose()
            $inStream.Close()
        }
    } finally {
        $resp.Close()
    }
    $fi = New-Object System.IO.FileInfo($DestPath)
    $hash = Get-FileSha256Hex $DestPath
    return [ordered]@{
        ok = $true
        path = $DestPath
        size = $fi.Length
        sha256 = $hash
    }
}

function Sanitize-GitRemote {
    param([string]$Url)
    if ([string]::IsNullOrWhiteSpace($Url)) { return $Url }
    # Remove any embedded credentials (https://user:token@host/...)
    return ($Url -replace '(https?://)[^/@\s]+@', '$1***@')
}

function Get-ToolVersion {
    param([string]$Name, [string[]]$ArgsList)
    $cmd = Get-Command $Name -ErrorAction SilentlyContinue
    if (-not $cmd) { return $null }
    if ($cmd.Source -like "*WindowsApps\python*") {
        return $null
    }
    try {
        $out = (& $cmd.Source @ArgsList 2>&1 | Select-Object -First 1)
        return [ordered]@{
            name = $Name
            path = $cmd.Source
            version = ([string]$out).Trim()
        }
    } catch {
        return [ordered]@{
            name = $Name
            path = $cmd.Source
            version = "unknown"
        }
    }
}

function Collect-SafeInventory {
    param([string]$TargetOutDir)
    if ([string]::IsNullOrWhiteSpace($TargetOutDir)) {
        $TargetOutDir = $PWD.Path
    }
    if (-not (Test-Path -LiteralPath $TargetOutDir)) {
        New-Item -ItemType Directory -Path $TargetOutDir -Force | Out-Null
    }

    $os = Get-CimInstance -ClassName Win32_OperatingSystem -ErrorAction SilentlyContinue
    $cs = Get-CimInstance -ClassName Win32_ComputerSystem -ErrorAction SilentlyContinue
    $cpu = Get-CimInstance -ClassName Win32_Processor -ErrorAction SilentlyContinue | Select-Object -First 1
    $disks = Get-CimInstance -ClassName Win32_LogicalDisk -Filter "DriveType=3" -ErrorAction SilentlyContinue | ForEach-Object {
        [ordered]@{
            drive = $_.DeviceID
            sizeGB = [Math]::Round($_.Size / 1GB, 1)
            freeGB = [Math]::Round($_.FreeSpace / 1GB, 1)
        }
    }

    $toolSpecs = @(
        @("git", @("--version")),
        @("node", @("--version")),
        @("npm", @("--version")),
        @("pnpm", @("--version")),
        @("python", @("--version")),
        @("py", @("--version")),
        @("uv", @("--version")),
        @("go", @("version")),
        @("rustc", @("--version")),
        @("docker", @("--version")),
        @("code", @("--version")),
        @("agy", @("--version")),
        @("gh", @("--version")),
        @("ssh", @("-V")),
        @("winget", @("--version"))
    )
    $tools = @()
    foreach ($spec in $toolSpecs) {
        $tv = Get-ToolVersion -Name $spec[0] -ArgsList $spec[1]
        if ($null -ne $tv) { $tools += $tv }
    }

    $wingetList = ""
    if (Get-Command winget -ErrorAction SilentlyContinue) {
        try {
            $wingetRaw = & winget list --accept-source-agreements 2>&1
            $wingetList = ($wingetRaw -join "`n")
        } catch {
            $wingetList = "winget list failed: $($_.Exception.Message)"
        }
    }

    $vscodeExts = @()
    if (Get-Command code -ErrorAction SilentlyContinue) {
        try {
            $vscodeExts = @(& code --list-extensions 2>$null | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })
        } catch { }
    }

    # Project folders (names & safe git remote URLs only, NO file contents)
    $searchRoots = @(
        (Join-Path $env:USERPROFILE "Documents"),
        (Join-Path $env:USERPROFILE "Desktop"),
        (Join-Path $env:USERPROFILE "source"),
        (Join-Path $env:USERPROFILE "dev"),
        (Join-Path $env:USERPROFILE "projects"),
        (Join-Path $env:USERPROFILE "repos")
    )
    $folders = @()
    foreach ($sr in $searchRoots) {
        if (Test-Path -LiteralPath $sr) {
            Get-ChildItem -LiteralPath $sr -Directory -ErrorAction SilentlyContinue | ForEach-Object {
                $item = [ordered]@{
                    root = $sr
                    name = $_.Name
                    path = $_.FullName
                    lastWrite = $_.LastWriteTime.ToString("yyyy-MM-dd")
                    isGitRepo = (Test-Path -LiteralPath (Join-Path $_.FullName ".git"))
                    gitRemote = $null
                }
                if ($item.isGitRepo -and (Get-Command git -ErrorAction SilentlyContinue)) {
                    try {
                        $rem = & git -C $_.FullName remote get-url origin 2>$null
                        if (-not [string]::IsNullOrWhiteSpace($rem)) {
                            $item.gitRemote = Sanitize-GitRemote ([string]$rem).Trim()
                        }
                    } catch { }
                }
                $folders += $item
            }
        }
    }

    # Antigravity customization names ONLY (never read tokens/credentials/env values)
    $agyDir = Join-Path $env:USERPROFILE ".gemini\antigravity"
    $agyItems = @()
    if (Test-Path -LiteralPath $agyDir) {
        foreach ($sub in @("skills", "plugins", "rules", "agents")) {
            $subPath = Join-Path $agyDir $sub
            if (Test-Path -LiteralPath $subPath) {
                $names = @(Get-ChildItem -LiteralPath $subPath -ErrorAction SilentlyContinue | Select-Object -ExpandProperty Name)
                $agyItems += [ordered]@{ category = $sub; items = $names }
            }
        }
        $mcpPath = Join-Path $agyDir "mcp_config.json"
        if (Test-Path -LiteralPath $mcpPath) {
            try {
                $mcp = Get-Content -LiteralPath $mcpPath -Raw -Encoding UTF8 | ConvertFrom-Json
                if ($null -ne $mcp.PSObject.Properties["mcpServers"]) {
                    $serverNames = @($mcp.mcpServers.PSObject.Properties | Select-Object -ExpandProperty Name)
                    $agyItems += [ordered]@{ category = "mcpServerNamesOnly"; items = $serverNames }
                }
            } catch {
                $agyItems += [ordered]@{ category = "mcpServerNamesOnly"; items = @("(present, could not parse)") }
            }
        }
    }

    # Check common dotfile existence only (never read contents!)
    $dotfiles = @()
    foreach ($df in @(".gitconfig", ".zshrc", ".bashrc", ".ssh\config", ".npmrc", ".wslconfig")) {
        $p = Join-Path $env:USERPROFILE $df
        if (Test-Path -LiteralPath $p) {
            $dotfiles += $df
        }
    }

    # Startup items (names only)
    $startup = @()
    $startupDir = [Environment]::GetFolderPath("Startup")
    if (Test-Path -LiteralPath $startupDir) {
        $startup += @(Get-ChildItem -LiteralPath $startupDir -ErrorAction SilentlyContinue | Select-Object -ExpandProperty Name)
    }

    # Check WSL distros
    $wslDistros = @()
    if (Get-Command wsl -ErrorAction SilentlyContinue) {
        try {
            $wslRaw = & wsl --list --quiet 2>$null
            $wslDistros = @($wslRaw | ForEach-Object { ($_ -replace "`0", "").Trim() } | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })
        } catch { }
    }

    $inv = [ordered]@{
        generatedAt = (Get-Date).ToUniversalTime().ToString("yyyy-MM-ddTHH:mm:ssZ")
        host = $env:COMPUTERNAME
        user = $env:USERNAME
        os = if ($os) { "$($os.Caption) ($($os.Version))" } else { "unknown" }
        cpu = if ($cpu) { $cpu.Name.Trim() } else { "unknown" }
        ramGB = if ($cs) { [Math]::Round($cs.TotalPhysicalMemory / 1GB, 1) } else { 0 }
        disks = $disks
        tools = $tools
        vscodeExtensions = $vscodeExts
        projectFolders = $folders
        antigravityCustomizations = $agyItems
        existingDotfiles = $dotfiles
        startupItems = $startup
        wslDistros = $wslDistros
        wingetList = $wingetList
        note = "Safe read-only inventory. No passwords, API keys, tokens, cookies, or private keys collected."
    }

    $invPath = Join-Path $TargetOutDir "inventory-$($env:COMPUTERNAME).json"
    [System.IO.File]::WriteAllText($invPath, ($inv | ConvertTo-Json -Depth 8), $Utf8NoBom)
    Write-Output "Saved inventory to: $invPath"

    if ($UploadInventory) {
        $res = Send-HubFile -LocalPath $invPath -RelPath "inventory-$($env:COMPUTERNAME).json" -TargetDir "incoming"
        Write-Output "Uploaded inventory: $($res | ConvertTo-Json -Compress)"
    }
}

function Format-MessageLine {
    param($Msg)
    return "[$($Msg.id)] $($Msg.ts) $($Msg.from) -> $($Msg.to) ($($Msg.kind)):`n$($Msg.text)`n"
}

switch ($Action) {
    "status" {
        $res = Invoke-HubJson -Method "GET" -Endpoint "/api/status"
        $res | ConvertTo-Json -Depth 8
    }
    "send" {
        if (-not [string]::IsNullOrWhiteSpace($TextFile)) {
            $Text = [System.IO.File]::ReadAllText($TextFile, $Utf8NoBom)
        }
        if ([string]::IsNullOrWhiteSpace($Text)) {
            throw "-Text or -TextFile is required"
        }
        if ([string]::IsNullOrWhiteSpace($To)) {
            $To = if ($Role -eq "new-pc") { "old-pc" } else { "new-pc" }
        }
        $body = [ordered]@{
            from = $Role
            to   = $To
            kind = $Kind
            text = $Text
        }
        $res = Invoke-HubJson -Method "POST" -Endpoint "/api/messages" -Body $body
        $res | ConvertTo-Json -Depth 8
    }
    "inbox" {
        $res = Invoke-HubJson -Method "GET" -Endpoint "/api/messages?since=$Since&limit=$Limit"
        $msgs = @($res.messages)
        if (-not $All) {
            $msgs = @($msgs | Where-Object { $_.to -eq $Role -or $_.to -eq "all" -or $_.from -ne $Role })
        }
        if ($msgs.Count -eq 0) {
            Write-Output "(no new messages; lastId=$($res.lastId))"
        } else {
            foreach ($m in $msgs) {
                Write-Output (Format-MessageLine $m)
            }
            Write-Output "(lastId=$($res.lastId))"
        }
    }
    "wait" {
        $deadline = (Get-Date).AddSeconds($TimeoutSec)
        $cursor = $Since
        while ((Get-Date) -lt $deadline) {
            $res = Invoke-HubJson -Method "GET" -Endpoint "/api/messages?since=$cursor&limit=100"
            $incoming = @($res.messages | Where-Object { $_.from -ne $Role -and ($_.to -eq $Role -or $_.to -eq "all") })
            if ($incoming.Count -gt 0) {
                foreach ($m in $incoming) {
                    Write-Output (Format-MessageLine $m)
                }
                Write-Output "(lastId=$($res.lastId))"
                exit 0
            }
            if ($null -ne $res.lastId -and [int]$res.lastId -gt $cursor) {
                $cursor = [int]$res.lastId
            }
            Start-Sleep -Seconds $PollSec
        }
        Write-Output "(timeout after ${TimeoutSec}s; lastId=$cursor)"
        exit 2
    }
    "files" {
        $d = if ([string]::IsNullOrWhiteSpace($Dir)) { "all" } else { $Dir }
        $res = Invoke-HubJson -Method "GET" -Endpoint "/api/files?dir=$([System.Uri]::EscapeDataString($d))"
        $res | ConvertTo-Json -Depth 8
    }
    "upload" {
        $res = Send-HubFile -LocalPath $Path -RelPath $RemotePath -TargetDir $Dir
        $res | ConvertTo-Json -Depth 8
    }
    "download" {
        $res = Receive-HubFile -RelPath $RemotePath -DestPath $OutPath -SourceDir $Dir
        $res | ConvertTo-Json -Depth 8
    }
    "inventory" {
        Collect-SafeInventory -TargetOutDir $OutDir
    }
    "help" {
        Write-Output @"
Antigravity LAN Handoff Client (handoff.ps1)

Commands:
  status
  send      -Text "..." [-To old-pc|new-pc|all] [-Kind chat|manifest|question|answer|done] [-TextFile path]
  inbox     [-Since N] [-Limit 50] [-All]
  wait      [-Since N] [-TimeoutSec 120] [-PollSec 2]
  files     [-Dir all|incoming|outgoing]
  upload    -Path <localFile> [-RemotePath <relPath>] [-Dir incoming|outgoing]
  download  -RemotePath <relPath> -OutPath <localFile> [-Dir outgoing|incoming]
  inventory [-OutDir <dir>] [-UploadInventory]

Optional overrides: -Server http://IP:8765 -Token <token> -Role new-pc|old-pc
"@
    }
}
