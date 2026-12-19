param(
    [int]$Port = 8765,
    [string]$RootDir = ""
)

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

if ([string]::IsNullOrWhiteSpace($RootDir)) {
    $RootDir = Split-Path -Parent $PSScriptRoot
}
$RootDir = [System.IO.Path]::GetFullPath($RootDir)
$HubDir = Join-Path $RootDir "hub"
$HandoffDir = Join-Path $RootDir "handoff"
$IncomingDir = Join-Path $HandoffDir "incoming"
$OutgoingDir = Join-Path $HandoffDir "outgoing"
$LogsDir = Join-Path $HandoffDir "logs"
$MessagesFile = Join-Path $HandoffDir "messages.jsonl"
$TokenFile = Join-Path $HubDir "token.txt"
$DashboardFile = Join-Path $HubDir "dashboard.html"
$ClientFile = Join-Path $HubDir "handoff.ps1"
$PromptFile = Join-Path $RootDir "OLD_PC_PROMPT.md"
$LogFile = Join-Path $LogsDir "server.log"

foreach ($d in @($HubDir, $HandoffDir, $IncomingDir, $OutgoingDir, $LogsDir)) {
    if (-not (Test-Path -LiteralPath $d)) {
        New-Item -ItemType Directory -Path $d -Force | Out-Null
    }
}
if (-not (Test-Path -LiteralPath $MessagesFile)) {
    [System.IO.File]::WriteAllText($MessagesFile, "", (New-Object System.Text.UTF8Encoding($false)))
}
if (-not (Test-Path -LiteralPath $TokenFile)) {
    throw "Token file not found: $TokenFile"
}

$Token = ([System.IO.File]::ReadAllText($TokenFile)).Trim()
if ($Token.Length -lt 16) {
    throw "Token in $TokenFile is too short."
}

$Utf8NoBom = New-Object System.Text.UTF8Encoding($false)
$MaxUploadBytes = [long]2147483648 # 2 GiB
$Peers = @{}
$NextMsgId = 1

# Initialize next message id from existing messages.jsonl
$existingLines = [System.IO.File]::ReadAllLines($MessagesFile, $Utf8NoBom)
foreach ($line in $existingLines) {
    if (-not [string]::IsNullOrWhiteSpace($line)) {
        try {
            $obj = $line | ConvertFrom-Json
            if ($null -ne $obj.id -and [int]$obj.id -ge $NextMsgId) {
                $NextMsgId = [int]$obj.id + 1
            }
        } catch {
            # Ignore malformed line
        }
    }
}

function Write-ServerLog {
    param([string]$Message)
    $ts = (Get-Date).ToUniversalTime().ToString("yyyy-MM-ddTHH:mm:ssZ")
    $entry = "[$ts] $Message"
    try {
        [System.IO.File]::AppendAllText($LogFile, $entry + "`r`n", $Utf8NoBom)
    } catch { }
    Write-Host $entry
}

function Test-PrivateOrLoopbackIP {
    param([System.Net.IPAddress]$Address)
    if ($null -eq $Address) { return $false }
    if ($Address.IsIPv4MappedToIPv6) {
        $Address = $Address.MapToIPv4()
    }
    if ([System.Net.IPAddress]::IsLoopback($Address)) { return $true }
    if ($Address.AddressFamily -eq [System.Net.Sockets.AddressFamily]::InterNetwork) {
        $b = $Address.GetAddressBytes()
        if ($b[0] -eq 10) { return $true }
        if ($b[0] -eq 172 -and $b[1] -ge 16 -and $b[1] -le 31) { return $true }
        if ($b[0] -eq 192 -and $b[1] -eq 168) { return $true }
        if ($b[0] -eq 169 -and $b[1] -eq 254) { return $true }
    } elseif ($Address.AddressFamily -eq [System.Net.Sockets.AddressFamily]::InterNetworkV6) {
        $b = $Address.GetAddressBytes()
        # Unique local fc00::/7 or link-local fe80::/10
        if (($b[0] -band 0xFE) -eq 0xFC) { return $true }
        if ($b[0] -eq 0xFE -and ($b[1] -band 0xC0) -eq 0x80) { return $true }
    }
    return $false
}

function Test-TokenEqual {
    param([string]$Candidate, [string]$Expected)
    if ($null -eq $Candidate -or $null -eq $Expected) { return $false }
    $cBytes = $Utf8NoBom.GetBytes($Candidate)
    $eBytes = $Utf8NoBom.GetBytes($Expected)
    if ($cBytes.Length -ne $eBytes.Length) { return $false }
    $diff = 0
    for ($i = 0; $i -lt $cBytes.Length; $i++) {
        $diff = $diff -bor ($cBytes[$i] -bxor $eBytes[$i])
    }
    return ($diff -eq 0)
}

function Get-ReasonPhrase {
    param([int]$Code)
    switch ($Code) {
        200 { return "OK" }
        201 { return "Created" }
        204 { return "No Content" }
        400 { return "Bad Request" }
        401 { return "Unauthorized" }
        403 { return "Forbidden" }
        404 { return "Not Found" }
        405 { return "Method Not Allowed" }
        411 { return "Length Required" }
        413 { return "Payload Too Large" }
        500 { return "Internal Server Error" }
        default { return "OK" }
    }
}

function Send-HttpResponse {
    param(
        [System.IO.Stream]$Stream,
        [int]$StatusCode,
        [string]$ContentType,
        [byte[]]$BodyBytes,
        [hashtable]$ExtraHeaders = @{}
    )
    if ($null -eq $BodyBytes) { $BodyBytes = [byte[]]@() }
    $reason = Get-ReasonPhrase $StatusCode
    $sb = New-Object System.Text.StringBuilder
    [void]$sb.Append("HTTP/1.1 $StatusCode $reason`r`n")
    [void]$sb.Append("Content-Type: $ContentType`r`n")
    [void]$sb.Append("Content-Length: $($BodyBytes.Length)`r`n")
    [void]$sb.Append("Cache-Control: no-store`r`n")
    [void]$sb.Append("X-Content-Type-Options: nosniff`r`n")
    foreach ($k in $ExtraHeaders.Keys) {
        [void]$sb.Append("${k}: $($ExtraHeaders[$k])`r`n")
    }
    [void]$sb.Append("Connection: close`r`n`r`n")
    $headerBytes = [System.Text.Encoding]::ASCII.GetBytes($sb.ToString())
    $Stream.Write($headerBytes, 0, $headerBytes.Length)
    if ($BodyBytes.Length -gt 0) {
        $Stream.Write($BodyBytes, 0, $BodyBytes.Length)
    }
    $Stream.Flush()
}

function Send-JsonResponse {
    param(
        [System.IO.Stream]$Stream,
        [int]$StatusCode,
        $Data
    )
    $json = $Data | ConvertTo-Json -Depth 12 -Compress
    $bytes = $Utf8NoBom.GetBytes($json)
    Send-HttpResponse -Stream $Stream -StatusCode $StatusCode -ContentType "application/json; charset=utf-8" -BodyBytes $bytes
}

function Send-FileResponse {
    param(
        [System.IO.Stream]$Stream,
        [string]$FilePath,
        [string]$ContentType = "application/octet-stream",
        [string]$DownloadName = ""
    )
    $fi = New-Object System.IO.FileInfo($FilePath)
    $sb = New-Object System.Text.StringBuilder
    [void]$sb.Append("HTTP/1.1 200 OK`r`n")
    [void]$sb.Append("Content-Type: $ContentType`r`n")
    [void]$sb.Append("Content-Length: $($fi.Length)`r`n")
    [void]$sb.Append("Cache-Control: no-store`r`n")
    [void]$sb.Append("X-Content-Type-Options: nosniff`r`n")
    if (-not [string]::IsNullOrWhiteSpace($DownloadName)) {
        $safeName = ($DownloadName -replace '["\r\n\\]', '_')
        [void]$sb.Append("Content-Disposition: attachment; filename=`"$safeName`"`r`n")
    }
    [void]$sb.Append("Connection: close`r`n`r`n")
    $headerBytes = [System.Text.Encoding]::ASCII.GetBytes($sb.ToString())
    $Stream.Write($headerBytes, 0, $headerBytes.Length)

    $fs = [System.IO.File]::Open($FilePath, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]::Read)
    try {
        $buf = New-Object byte[] 65536
        while (($read = $fs.Read($buf, 0, $buf.Length)) -gt 0) {
            $Stream.Write($buf, 0, $read)
        }
    } finally {
        $fs.Dispose()
    }
    $Stream.Flush()
}

function Read-HttpHeaders {
    param([System.IO.Stream]$Stream)
    $ms = New-Object System.IO.MemoryStream
    $maxHeaderBytes = 65536
    $matched = 0
    while ($ms.Length -lt $maxHeaderBytes) {
        $b = $Stream.ReadByte()
        if ($b -lt 0) { break }
        $ms.WriteByte([byte]$b)
        if ($matched -eq 0 -and $b -eq 13) { $matched = 1 }
        elseif ($matched -eq 1 -and $b -eq 10) { $matched = 2 }
        elseif ($matched -eq 2 -and $b -eq 13) { $matched = 3 }
        elseif ($matched -eq 3 -and $b -eq 10) { $matched = 4; break }
        elseif ($b -eq 13) { $matched = 1 }
        else { $matched = 0 }
    }
    if ($ms.Length -eq 0) { return $null }
    if ($matched -ne 4) { return $null }
    $headerText = [System.Text.Encoding]::ASCII.GetString($ms.ToArray())
    $ms.Dispose()
    $lines = $headerText -split "`r`n"
    if ($lines.Count -lt 1) { return $null }
    $reqParts = $lines[0] -split " "
    if ($reqParts.Count -lt 2) { return $null }
    $headers = @{}
    for ($i = 1; $i -lt $lines.Count; $i++) {
        $ln = $lines[$i]
        if ([string]::IsNullOrEmpty($ln)) { break }
        $colon = $ln.IndexOf(':')
        if ($colon -gt 0) {
            $k = $ln.Substring(0, $colon).Trim().ToLowerInvariant()
            $v = $ln.Substring($colon + 1).Trim()
            $headers[$k] = $v
        }
    }
    return @{
        Method = $reqParts[0].ToUpperInvariant()
        RawTarget = $reqParts[1]
        Headers = $headers
    }
}

function Parse-QueryString {
    param([string]$Query)
    $map = @{}
    if ([string]::IsNullOrWhiteSpace($Query)) { return $map }
    $q = $Query.TrimStart('?')
    foreach ($pair in ($q -split '&')) {
        if ([string]::IsNullOrEmpty($pair)) { continue }
        $idx = $pair.IndexOf('=')
        if ($idx -ge 0) {
            $k = [System.Uri]::UnescapeDataString($pair.Substring(0, $idx).Replace('+', ' '))
            $v = [System.Uri]::UnescapeDataString($pair.Substring($idx + 1).Replace('+', ' '))
        } else {
            $k = [System.Uri]::UnescapeDataString($pair.Replace('+', ' '))
            $v = ""
        }
        $map[$k] = $v
    }
    return $map
}

function Read-ExactBodyBytes {
    param(
        [System.IO.Stream]$Stream,
        [long]$Length
    )
    if ($Length -le 0) { return [byte[]]@() }
    if ($Length -gt 10485760) {
        throw "Body too large for JSON endpoint"
    }
    $buf = New-Object byte[] ([int]$Length)
    $offset = 0
    while ($offset -lt $Length) {
        $read = $Stream.Read($buf, $offset, ([int]$Length - $offset))
        if ($read -le 0) { break }
        $offset += $read
    }
    if ($offset -lt $Length) {
        $trimmed = New-Object byte[] $offset
        [Array]::Copy($buf, 0, $trimmed, 0, $offset)
        return $trimmed
    }
    return $buf
}

function Resolve-SafeFilePath {
    param(
        [string]$BaseDir,
        [string]$RelativePath
    )
    if ([string]::IsNullOrWhiteSpace($RelativePath)) { return $null }
    if ($RelativePath.Contains("`0")) { return $null }
    $decoded = $RelativePath
    try {
        # Decode each segment carefully
        $segs = $decoded.Replace('\', '/') -split '/'
        $cleanSegs = New-Object System.Collections.Generic.List[string]
        foreach ($s in $segs) {
            if ([string]::IsNullOrEmpty($s)) { continue }
            $u = [System.Uri]::UnescapeDataString($s)
            if ($u -eq "." -or $u -eq ".." -or $u.Contains("/") -or $u.Contains("\") -or $u.Contains(":") -or $u.Contains("`0")) {
                return $null
            }
            $cleanSegs.Add($u)
        }
        if ($cleanSegs.Count -eq 0) { return $null }
        $rel = ($cleanSegs.ToArray()) -join "\"
        $baseFull = [System.IO.Path]::GetFullPath($BaseDir)
        if (-not $baseFull.EndsWith("\")) { $baseFull += "\" }
        $targetFull = [System.IO.Path]::GetFullPath((Join-Path $baseFull $rel))
        if (-not $targetFull.StartsWith($baseFull, [System.StringComparison]::OrdinalIgnoreCase)) {
            return $null
        }
        return @{
            FullPath = $targetFull
            RelativePath = ($cleanSegs.ToArray()) -join "/"
        }
    } catch {
        return $null
    }
}

function Get-FileListing {
    param([string]$DirName)
    $list = New-Object System.Collections.Generic.List[object]
    $targets = @()
    if ($DirName -eq "incoming") {
        $targets = @(@{ Name = "incoming"; Path = $IncomingDir })
    } elseif ($DirName -eq "outgoing") {
        $targets = @(@{ Name = "outgoing"; Path = $OutgoingDir })
    } else {
        $targets = @(
            @{ Name = "incoming"; Path = $IncomingDir },
            @{ Name = "outgoing"; Path = $OutgoingDir }
        )
    }
    foreach ($t in $targets) {
        $baseFull = [System.IO.Path]::GetFullPath($t.Path)
        if (-not $baseFull.EndsWith("\")) { $baseFull += "\" }
        if (Test-Path -LiteralPath $t.Path) {
            $files = Get-ChildItem -LiteralPath $t.Path -File -Recurse -ErrorAction SilentlyContinue
            foreach ($f in $files) {
                if ($f.Name.StartsWith(".upload-") -and $f.Name.EndsWith(".tmp")) { continue }
                $rel = $f.FullName.Substring($baseFull.Length).Replace('\', '/')
                $list.Add([ordered]@{
                    dir = $t.Name
                    path = $rel
                    size = $f.Length
                    modified = $f.LastWriteTimeUtc.ToString("yyyy-MM-ddTHH:mm:ssZ")
                })
            }
        }
    }
    return ,($list.ToArray())
}

function Get-MessagesList {
    param([int]$SinceId = 0, [int]$Limit = 200)
    $msgs = New-Object System.Collections.Generic.List[object]
    $lines = [System.IO.File]::ReadAllLines($MessagesFile, $Utf8NoBom)
    foreach ($line in $lines) {
        if ([string]::IsNullOrWhiteSpace($line)) { continue }
        try {
            $m = $line | ConvertFrom-Json
            if ([int]$m.id -gt $SinceId) {
                $msgs.Add($m)
            }
        } catch { }
    }
    if ($Limit -gt 0 -and $msgs.Count -gt $Limit) {
        $start = $msgs.Count - $Limit
        $slice = New-Object System.Collections.Generic.List[object]
        for ($i = $start; $i -lt $msgs.Count; $i++) {
            $slice.Add($msgs[$i])
        }
        return ,($slice.ToArray())
    }
    return ,($msgs.ToArray())
}

function Get-ContentTypeByPath {
    param([string]$Path)
    $ext = ([System.IO.Path]::GetExtension($Path)).ToLowerInvariant()
    switch ($ext) {
        ".json" { return "application/json; charset=utf-8" }
        ".md"   { return "text/markdown; charset=utf-8" }
        ".txt"  { return "text/plain; charset=utf-8" }
        ".log"  { return "text/plain; charset=utf-8" }
        ".ps1"  { return "text/plain; charset=utf-8" }
        ".html" { return "text/html; charset=utf-8" }
        ".zip"  { return "application/zip" }
        default { return "application/octet-stream" }
    }
}

$listener = New-Object System.Net.Sockets.TcpListener([System.Net.IPAddress]::Any, $Port)
$listener.Start()
Write-ServerLog "Handoff hub listening on 0.0.0.0:$Port (root=$RootDir)"

try {
    while ($true) {
        $client = $null
        try {
            $client = $listener.AcceptTcpClient()
            $remoteEp = $client.Client.RemoteEndPoint -as [System.Net.IPEndPoint]
            $remoteIpObj = if ($remoteEp) { $remoteEp.Address } else { $null }
            $remoteIp = if ($remoteIpObj) { $remoteIpObj.ToString() } else { "unknown" }

            if (-not (Test-PrivateOrLoopbackIP $remoteIpObj)) {
                Write-ServerLog "Rejected non-LAN client: $remoteIp"
                $client.Close()
                continue
            }

            $client.ReceiveTimeout = 60000
            $client.SendTimeout = 60000
            $stream = $client.GetStream()
            $req = Read-HttpHeaders -Stream $stream
            if ($null -eq $req) {
                $client.Close()
                continue
            }

            $method = $req.Method
            $rawTarget = $req.RawTarget
            $qIdx = $rawTarget.IndexOf('?')
            if ($qIdx -ge 0) {
                $path = $rawTarget.Substring(0, $qIdx)
                $queryStr = $rawTarget.Substring($qIdx)
            } else {
                $path = $rawTarget
                $queryStr = ""
            }
            $query = Parse-QueryString $queryStr

            # Unauthenticated minimal health endpoint
            if ($method -eq "GET" -and $path -eq "/health") {
                Send-JsonResponse -Stream $stream -StatusCode 200 -Data ([ordered]@{
                    ok = $true
                    service = "pcsetup-handoff-hub"
                    version = "1.0"
                })
                continue
            }

            # Authenticate all other endpoints
            $suppliedToken = ""
            if ($req.Headers.ContainsKey("x-handoff-token")) {
                $suppliedToken = $req.Headers["x-handoff-token"]
            } elseif ($query.ContainsKey("token")) {
                $suppliedToken = $query["token"]
            }

            if (-not (Test-TokenEqual -Candidate $suppliedToken -Expected $Token)) {
                Write-ServerLog "Unauthorized $method $path from $remoteIp"
                Send-JsonResponse -Stream $stream -StatusCode 401 -Data ([ordered]@{ ok = $false; error = "unauthorized" })
                continue
            }

            # Track peer activity
            $peerRole = if ($req.Headers.ContainsKey("x-peer-role")) { $req.Headers["x-peer-role"] } elseif ($query.ContainsKey("role")) { $query["role"] } else { "" }
            $peerHost = if ($req.Headers.ContainsKey("x-peer-host")) { $req.Headers["x-peer-host"] } else { "" }
            if (-not [string]::IsNullOrWhiteSpace($peerRole)) {
                $Peers[$peerRole] = [ordered]@{
                    role = $peerRole
                    host = $peerHost
                    ip = $remoteIp
                    lastSeen = (Get-Date).ToUniversalTime().ToString("yyyy-MM-ddTHH:mm:ssZ")
                }
            }

            # Route handling
            if ($method -eq "GET" -and ($path -eq "/" -or $path -eq "/dashboard")) {
                if (Test-Path -LiteralPath $DashboardFile) {
                    $bytes = [System.IO.File]::ReadAllBytes($DashboardFile)
                    Send-HttpResponse -Stream $stream -StatusCode 200 -ContentType "text/html; charset=utf-8" -BodyBytes $bytes
                } else {
                    Send-JsonResponse -Stream $stream -StatusCode 404 -Data ([ordered]@{ ok = $false; error = "dashboard not found" })
                }
            }
            elseif ($method -eq "GET" -and $path -eq "/api/status") {
                $msgList = Get-MessagesList -SinceId 0 -Limit 0
                $inFiles = Get-FileListing -DirName "incoming"
                $outFiles = Get-FileListing -DirName "outgoing"
                $peerArr = @()
                foreach ($pk in $Peers.Keys) { $peerArr += $Peers[$pk] }
                Send-JsonResponse -Stream $stream -StatusCode 200 -Data ([ordered]@{
                    ok = $true
                    host = $env:COMPUTERNAME
                    role = "new-pc"
                    time = (Get-Date).ToUniversalTime().ToString("yyyy-MM-ddTHH:mm:ssZ")
                    messageCount = $msgList.Length
                    lastMessageId = ($NextMsgId - 1)
                    incomingCount = $inFiles.Length
                    outgoingCount = $outFiles.Length
                    peers = $peerArr
                })
            }
            elseif ($method -eq "GET" -and $path -eq "/api/messages") {
                $since = 0
                $limit = 200
                if ($query.ContainsKey("since")) { [void][int]::TryParse($query["since"], [ref]$since) }
                if ($query.ContainsKey("limit")) { [void][int]::TryParse($query["limit"], [ref]$limit) }
                $msgs = Get-MessagesList -SinceId $since -Limit $limit
                Send-JsonResponse -Stream $stream -StatusCode 200 -Data ([ordered]@{
                    ok = $true
                    lastId = ($NextMsgId - 1)
                    messages = $msgs
                })
            }
            elseif ($method -eq "POST" -and $path -eq "/api/messages") {
                $cl = [long]0
                if (-not $req.Headers.ContainsKey("content-length") -or -not [long]::TryParse($req.Headers["content-length"], [ref]$cl)) {
                    Send-JsonResponse -Stream $stream -StatusCode 411 -Data ([ordered]@{ ok = $false; error = "content-length required" })
                    continue
                }
                $bodyBytes = Read-ExactBodyBytes -Stream $stream -Length $cl
                $bodyText = $Utf8NoBom.GetString($bodyBytes)
                $payload = $null
                try {
                    $payload = $bodyText | ConvertFrom-Json
                } catch {
                    Send-JsonResponse -Stream $stream -StatusCode 400 -Data ([ordered]@{ ok = $false; error = "invalid json" })
                    continue
                }
                $fromVal = if ($null -ne $payload.PSObject.Properties["from"] -and -not [string]::IsNullOrWhiteSpace([string]$payload.from)) { [string]$payload.from } elseif (-not [string]::IsNullOrWhiteSpace($peerRole)) { $peerRole } else { "unknown" }
                $toVal = if ($null -ne $payload.PSObject.Properties["to"] -and -not [string]::IsNullOrWhiteSpace([string]$payload.to)) { [string]$payload.to } else { "all" }
                $kindVal = if ($null -ne $payload.PSObject.Properties["kind"] -and -not [string]::IsNullOrWhiteSpace([string]$payload.kind)) { [string]$payload.kind } else { "chat" }
                $textVal = if ($null -ne $payload.PSObject.Properties["text"]) { [string]$payload.text } else { "" }
                $metaVal = if ($null -ne $payload.PSObject.Properties["meta"]) { $payload.meta } else { $null }

                $msgObj = [ordered]@{
                    id = $NextMsgId
                    ts = (Get-Date).ToUniversalTime().ToString("yyyy-MM-ddTHH:mm:ssZ")
                    from = $fromVal
                    to = $toVal
                    kind = $kindVal
                    text = $textVal
                    senderIp = $remoteIp
                }
                if ($null -ne $metaVal) {
                    $msgObj["meta"] = $metaVal
                }
                $line = ($msgObj | ConvertTo-Json -Depth 10 -Compress)
                [System.IO.File]::AppendAllText($MessagesFile, $line + "`r`n", $Utf8NoBom)
                $NextMsgId++
                Write-ServerLog "Message #$($msgObj.id) [$fromVal -> $toVal] ($kindVal) from $remoteIp"
                Send-JsonResponse -Stream $stream -StatusCode 201 -Data ([ordered]@{
                    ok = $true
                    message = $msgObj
                })
            }
            elseif ($method -eq "GET" -and $path -eq "/api/files") {
                $dirName = if ($query.ContainsKey("dir")) { $query["dir"].ToLowerInvariant() } else { "all" }
                if ($dirName -notin @("incoming", "outgoing", "all")) { $dirName = "all" }
                $files = Get-FileListing -DirName $dirName
                Send-JsonResponse -Stream $stream -StatusCode 200 -Data ([ordered]@{
                    ok = $true
                    dir = $dirName
                    files = $files
                })
            }
            elseif ($method -eq "PUT" -and $path.StartsWith("/api/files/")) {
                $relRaw = $path.Substring("/api/files/".Length)
                $dirName = if ($query.ContainsKey("dir")) { $query["dir"].ToLowerInvariant() } else { "incoming" }
                if ($dirName -notin @("incoming", "outgoing")) {
                    Send-JsonResponse -Stream $stream -StatusCode 400 -Data ([ordered]@{ ok = $false; error = "invalid dir" })
                    continue
                }
                $baseDir = if ($dirName -eq "incoming") { $IncomingDir } else { $OutgoingDir }
                $resolved = Resolve-SafeFilePath -BaseDir $baseDir -RelativePath $relRaw
                if ($null -eq $resolved) {
                    Send-JsonResponse -Stream $stream -StatusCode 400 -Data ([ordered]@{ ok = $false; error = "invalid path" })
                    continue
                }
                $cl = [long]0
                if (-not $req.Headers.ContainsKey("content-length") -or -not [long]::TryParse($req.Headers["content-length"], [ref]$cl)) {
                    Send-JsonResponse -Stream $stream -StatusCode 411 -Data ([ordered]@{ ok = $false; error = "content-length required" })
                    continue
                }
                if ($cl -lt 0 -or $cl -gt $MaxUploadBytes) {
                    Send-JsonResponse -Stream $stream -StatusCode 413 -Data ([ordered]@{ ok = $false; error = "file too large" })
                    continue
                }

                $destDir = Split-Path -Parent $resolved.FullPath
                if (-not (Test-Path -LiteralPath $destDir)) {
                    New-Item -ItemType Directory -Path $destDir -Force | Out-Null
                }
                $tmpPath = Join-Path $destDir (".upload-" + [guid]::NewGuid().ToString("N") + ".tmp")
                $sha = [System.Security.Cryptography.SHA256]::Create()
                $remaining = $cl
                $written = [long]0
                $fs = [System.IO.File]::Open($tmpPath, [System.IO.FileMode]::Create, [System.IO.FileAccess]::Write, [System.IO.FileShare]::None)
                try {
                    $buf = New-Object byte[] 65536
                    while ($remaining -gt 0) {
                        $toRead = [int][Math]::Min([long]$buf.Length, $remaining)
                        $read = $stream.Read($buf, 0, $toRead)
                        if ($read -le 0) {
                            throw "Unexpected EOF during upload"
                        }
                        $fs.Write($buf, 0, $read)
                        [void]$sha.TransformBlock($buf, 0, $read, $buf, 0)
                        $remaining -= $read
                        $written += $read
                    }
                    [void]$sha.TransformFinalBlock([byte[]]@(), 0, 0)
                } catch {
                    $fs.Dispose()
                    $sha.Dispose()
                    if (Test-Path -LiteralPath $tmpPath) { Remove-Item -LiteralPath $tmpPath -Force -ErrorAction SilentlyContinue }
                    throw
                }
                $fs.Dispose()
                $hashHex = (($sha.Hash | ForEach-Object { $_.ToString("x2") }) -join "")
                $sha.Dispose()

                if (Test-Path -LiteralPath $resolved.FullPath) {
                    Remove-Item -LiteralPath $resolved.FullPath -Force
                }
                Move-Item -LiteralPath $tmpPath -Destination $resolved.FullPath -Force
                Write-ServerLog "Uploaded $dirName/$($resolved.RelativePath) ($written bytes, sha256=$($hashHex.Substring(0,12))...) from $remoteIp"
                Send-JsonResponse -Stream $stream -StatusCode 201 -Data ([ordered]@{
                    ok = $true
                    dir = $dirName
                    path = $resolved.RelativePath
                    size = $written
                    sha256 = $hashHex
                })
            }
            elseif ($method -eq "GET" -and $path.StartsWith("/api/files/")) {
                $relRaw = $path.Substring("/api/files/".Length)
                $dirName = if ($query.ContainsKey("dir")) { $query["dir"].ToLowerInvariant() } else { "outgoing" }
                if ($dirName -notin @("incoming", "outgoing")) {
                    Send-JsonResponse -Stream $stream -StatusCode 400 -Data ([ordered]@{ ok = $false; error = "invalid dir" })
                    continue
                }
                $baseDir = if ($dirName -eq "incoming") { $IncomingDir } else { $OutgoingDir }
                $resolved = Resolve-SafeFilePath -BaseDir $baseDir -RelativePath $relRaw
                if ($null -eq $resolved -or -not (Test-Path -LiteralPath $resolved.FullPath -PathType Leaf)) {
                    Send-JsonResponse -Stream $stream -StatusCode 404 -Data ([ordered]@{ ok = $false; error = "file not found" })
                    continue
                }
                $ctype = Get-ContentTypeByPath $resolved.FullPath
                $fname = [System.IO.Path]::GetFileName($resolved.FullPath)
                Send-FileResponse -Stream $stream -FilePath $resolved.FullPath -ContentType $ctype -DownloadName $fname
            }
            elseif ($method -eq "GET" -and $path -eq "/api/kit/handoff.ps1") {
                if (Test-Path -LiteralPath $ClientFile) {
                    Send-FileResponse -Stream $stream -FilePath $ClientFile -ContentType "text/plain; charset=utf-8" -DownloadName "handoff.ps1"
                } else {
                    Send-JsonResponse -Stream $stream -StatusCode 404 -Data ([ordered]@{ ok = $false; error = "client script not found" })
                }
            }
            elseif ($method -eq "GET" -and $path -eq "/api/kit/prompt") {
                if (Test-Path -LiteralPath $PromptFile) {
                    Send-FileResponse -Stream $stream -FilePath $PromptFile -ContentType "text/markdown; charset=utf-8" -DownloadName "OLD_PC_PROMPT.md"
                } else {
                    Send-JsonResponse -Stream $stream -StatusCode 404 -Data ([ordered]@{ ok = $false; error = "prompt not found" })
                }
            }
            else {
                Send-JsonResponse -Stream $stream -StatusCode 404 -Data ([ordered]@{ ok = $false; error = "not found" })
            }
        } catch {
            Write-ServerLog "Request error: $($_.Exception.Message)"
            try {
                if ($null -ne $client -and $client.Connected) {
                    $s = $client.GetStream()
                    Send-JsonResponse -Stream $s -StatusCode 500 -Data ([ordered]@{ ok = $false; error = "internal error" })
                }
            } catch { }
        } finally {
            if ($null -ne $client) {
                try { $client.Close() } catch { }
            }
        }
    }
} finally {
    $listener.Stop()
    Write-ServerLog "Handoff hub stopped."
}
