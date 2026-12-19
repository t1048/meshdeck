# MeshDeck dashboard: agent-to-agent messages and per-host message tokens (docs/design/messaging.md 5.1-5.4, 5.6).
# Call Initialize-MessageStore once (state paths + logger) before using the other functions.
# The server handles one request at a time (single thread), so appends and token-store writes need no locking.
Set-StrictMode -Version Latest

Import-Module (Join-Path $PSScriptRoot 'Common.psm1') -DisableNameChecking

# Spec 5.1 / 5.6: formats and limits.
$script:MsgTokenPattern = '^msg_[A-Za-z0-9_-]{43}$'
$script:MsgHostIdPattern = '^[a-z0-9][a-z0-9-]{0,31}$'
$script:MsgKinds = @('chat', 'question', 'answer', 'done', 'manifest', 'status')
$script:MaxTextBytes = 16384      # 16 KiB (UTF-8)
$script:MaxMetaBytes = 4096       # 4 KiB (ConvertTo-Json -Compress)
$script:MaxMetaDepth = 5
$script:RotateBytes = [long]2097152  # 2 MiB
$script:LastUsedWriteIntervalSec = 60
$script:DeliveryBudgetMs = 15000

$script:MessagesFile = ""
$script:MessagesOldFile = ""
$script:MsgTokensFile = ""
$script:MsgLogger = $null
$script:SshConfigFile = ""
$script:NextMsgSeq = 1
$script:LastUsedWrittenAt = @{}

function Initialize-MessageStore {
    param(
        [Parameter(Mandatory = $true)][string]$StateDir,
        [scriptblock]$Logger = $null,
        [string]$SshConfigFile = ""
    )
    $script:MessagesFile = Join-Path $StateDir "messages.jsonl"
    $script:MessagesOldFile = Join-Path $StateDir "messages.1.jsonl"
    $script:MsgTokensFile = Join-Path $StateDir "msg-tokens.json"
    $script:MsgLogger = $Logger
    $script:SshConfigFile = $SshConfigFile
    $script:LastUsedWrittenAt = @{}
    # Spec 5.2 (M-9): scan every line of both files (bounded at ~4 MiB + 1 line) and continue from the largest seq.
    $maxSeq = [long]0
    foreach ($f in @($script:MessagesOldFile, $script:MessagesFile)) {
        foreach ($rec in (Read-MessageLines -Path $f)) {
            if ($rec.Seq -gt $maxSeq -and $null -ne (ConvertFrom-MessageLine -Line $rec.Line)) { $maxSeq = $rec.Seq }
        }
    }
    $script:NextMsgSeq = $maxSeq + 1
    Write-MsgLog "Message store ready (next seq=$($script:NextMsgSeq))"
}

function Write-MsgLog {
    param([string]$Message)
    if ($null -ne $script:MsgLogger) {
        try { & $script:MsgLogger $Message } catch { }
    }
}

function Assert-MessageStoreInitialized {
    if ([string]::IsNullOrWhiteSpace($script:MessagesFile)) {
        throw "Messages: Initialize-MessageStore has not been called"
    }
}

function Get-NextMessageSeq {
    return $script:NextMsgSeq
}

function Get-MsgTokenPattern {
    return $script:MsgTokenPattern
}

# ---------------------------------------------------------------------------------------------------------------
# messages.jsonl
# ---------------------------------------------------------------------------------------------------------------

function Read-MessageLines {
    # Returns @{ Seq; Line } for every non-empty line. Seq comes from the leading "seq" key (the server always writes it
    # first); lines without it get Seq = -1 unless they parse as JSON with a numeric seq. Missing file -> empty.
    param([string]$Path)
    $out = New-Object System.Collections.Generic.List[object]
    if ([string]::IsNullOrWhiteSpace($Path) -or -not (Test-Path -LiteralPath $Path -PathType Leaf)) { return ,$out }
    $fs = [System.IO.File]::Open($Path, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]::ReadWrite)
    try {
        $reader = New-Object System.IO.StreamReader($fs, (Get-Utf8NoBomEncoding), $true)
        try {
            while ($null -ne ($line = $reader.ReadLine())) {
                if ([string]::IsNullOrWhiteSpace($line)) { continue }
                $seq = [long]-1
                $m = [regex]::Match($line, '^\{"seq":(\d{1,18})[,}]')
                if ($m.Success) {
                    $seq = [long]$m.Groups[1].Value
                } else {
                    $obj = ConvertFrom-MessageLine -Line $line
                    if ($null -ne $obj) { $seq = [long]$obj.seq }
                }
                $out.Add(@{ Seq = $seq; Line = $line })
            }
        } finally {
            $reader.Dispose()
        }
    } finally {
        $fs.Dispose()
    }
    return ,$out
}

function ConvertFrom-MessageLine {
    # Parsed message object, or $null for a broken line / a line without an integer seq.
    param([string]$Line)
    try {
        $obj = $Line | ConvertFrom-Json
        if ($null -eq $obj -or $obj -isnot [System.Management.Automation.PSCustomObject]) { return $null }
        $p = $obj.PSObject.Properties['seq']
        if ($null -eq $p -or $null -eq $p.Value) { return $null }
        $v = $p.Value
        if (-not ($v -is [int] -or $v -is [long] -or $v -is [decimal] -or $v -is [double])) { return $null }
        return $obj
    } catch {
        return $null
    }
}

function Add-MessageLine {
    # Spec 5.2: fix a missing trailing "\n" first, append one line (UTF-8 without BOM), then rotate above 2 MiB.
    param([Parameter(Mandatory = $true)][string]$Line)
    $path = $script:MessagesFile
    $dir = Split-Path -Parent $path
    if (-not (Test-Path -LiteralPath $dir -PathType Container)) {
        New-Item -ItemType Directory -Path $dir -Force | Out-Null
    }
    $prefix = ""
    if ([System.IO.File]::Exists($path)) {
        $fs = [System.IO.File]::Open($path, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]::ReadWrite)
        try {
            if ($fs.Length -gt 0) {
                [void]$fs.Seek(-1, [System.IO.SeekOrigin]::End)
                if ($fs.ReadByte() -ne 10) { $prefix = "`n" }
            }
        } finally {
            $fs.Dispose()
        }
    }
    [System.IO.File]::AppendAllText($path, $prefix + $Line + "`n", (Get-Utf8NoBomEncoding))
    try {
        $len = (New-Object System.IO.FileInfo($path)).Length
        if ($len -gt $script:RotateBytes) {
            # Delete -> rename -> create. A crash in between can lose one generation (not guaranteed, spec 5.2).
            if ([System.IO.File]::Exists($script:MessagesOldFile)) { [System.IO.File]::Delete($script:MessagesOldFile) }
            [System.IO.File]::Move($path, $script:MessagesOldFile)
            [System.IO.File]::WriteAllText($path, "", (Get-Utf8NoBomEncoding))
            Write-MsgLog "Rotated messages.jsonl ($len bytes) to messages.1.jsonl"
        }
    } catch {
        Write-MsgLog "WARN: message rotation failed: $($_.Exception.Message)"
    }
}

function ConvertTo-MsgIsoStamp {
    # mn-4: pwsh 7 turns ISO strings read by ConvertFrom-Json into DateTime; [string] of that is culture-formatted.
    # Normalize to "yyyy-MM-ddTHH:mm:ssZ". Unparsable values are returned as strings unchanged.
    param($Value)
    if ($null -eq $Value) { return "" }
    $dto = ConvertTo-UtcDateTimeOffset -Value $Value
    if ($null -eq $dto) { return [string]$Value }
    return (Format-UtcStamp -Value $dto)
}

function Get-JsonValueDepth {
    # Spec 5.1 (m-15): an object or array counts 1 plus the deepest child; scalars count 0.
    param($Value)
    if ($null -eq $Value -or $Value -is [string] -or $Value -is [ValueType]) { return 0 }
    $children = @()
    if ($Value -is [System.Management.Automation.PSCustomObject]) {
        # mn-1: `,` keeps an array value as one child (ForEach-Object would unroll it and lose a level).
        foreach ($p in $Value.PSObject.Properties) { $children += ,$p.Value }
    } elseif ($Value -is [System.Collections.IDictionary]) {
        $children = @($Value.Values)
    } elseif ($Value -is [System.Collections.IEnumerable]) {
        $children = @($Value)
    } else {
        return 0
    }
    $max = 0
    foreach ($c in $children) {
        $d = Get-JsonValueDepth -Value $c
        if ($d -gt $max) { $max = $d }
    }
    return (1 + $max)
}

function Test-HostIdInMap {
    param($HostsMap, [string]$HostId)
    if ([string]::IsNullOrWhiteSpace($HostId) -or $null -eq $HostsMap) { return $false }
    foreach ($k in @($HostsMap.Keys)) {
        if ([string]::Equals([string]$k, $HostId, [System.StringComparison]::OrdinalIgnoreCase)) { return $true }
    }
    return $false
}

function New-MsgError {
    param([int]$Status, [string]$Code, [string]$Message = "")
    $o = [ordered]@{ ok = $false; error = $Code }
    if (-not [string]::IsNullOrWhiteSpace($Message)) { $o["message"] = $Message }
    return @{ Status = $Status; Data = $o }
}

function Invoke-MessagesGet {
    # Spec 5.3. Auth = @{ Kind = 'admin'|'msg'; HostId }. Returns @{ Status; Data } (send Data with ConvertTo-Json -Depth 12).
    param(
        [hashtable]$Query,
        [Parameter(Mandatory = $true)][hashtable]$Auth
    )
    Assert-MessageStoreInitialized
    if ($null -eq $Query) { $Query = @{} }
    $since = [long]0
    if ($Query.ContainsKey("since")) {
        $s = ([string]$Query["since"]).Trim()
        if ($s -notmatch '^\d{1,18}$') {
            return (New-MsgError -Status 400 -Code "invalid_since" -Message "since は 0 以上の整数")
        }
        $since = [long]$s
    }
    $toFilter = ""
    if ($Query.ContainsKey("to")) {
        $toFilter = ([string]$Query["to"]).Trim().ToLowerInvariant()
        if ($toFilter -ne "all" -and $toFilter -notmatch $script:MsgHostIdPattern) {
            return (New-MsgError -Status 400 -Code "invalid_to" -Message "to はホスト ID か all")
        }
    }
    $limit = 100
    if ($Query.ContainsKey("limit")) {
        $l = ([string]$Query["limit"]).Trim()
        if ($l -match '^-?\d{1,9}$') { $limit = [int]$l }
        if ($limit -lt 1) { $limit = 1 }
        if ($limit -gt 500) { $limit = 500 }
    }
    $isAdmin = ($Auth.Kind -eq "admin")
    $owner = [string]$Auth.HostId
    if (-not $isAdmin -and -not [string]::IsNullOrEmpty($toFilter) -and $toFilter -ne "all" -and $toFilter -ne $owner) {
        return (New-MsgError -Status 403 -Code "forbidden_recipient" -Message "自分宛て・all 以外の会話は読めません")
    }

    $lastSeq = [long]0
    $oldestSeq = [long]0
    $matched = New-Object System.Collections.Generic.List[object]
    $more = $false
    foreach ($f in @($script:MessagesOldFile, $script:MessagesFile)) {
        foreach ($rec in (Read-MessageLines -Path $f)) {
            if ($rec.Seq -lt 0) { continue }
            if ($rec.Seq -gt $lastSeq) { $lastSeq = $rec.Seq }
            if ($oldestSeq -eq 0 -or $rec.Seq -lt $oldestSeq) { $oldestSeq = $rec.Seq }
            if ($rec.Seq -le $since) { continue }
            if ($more) { continue }
            $obj = ConvertFrom-MessageLine -Line $rec.Line
            if ($null -eq $obj) { continue }
            $mTo = [string](Get-PropVal -Obj $obj -Name "to" -Default "")
            $mFrom = [string](Get-PropVal -Obj $obj -Name "from" -Default "")
            if (-not $isAdmin) {
                if (-not ($mTo -eq $owner -or $mTo -eq "all" -or $mFrom -eq $owner)) { continue }
            }
            if (-not [string]::IsNullOrEmpty($toFilter)) {
                if (-not ($mTo -eq $toFilter -or $mTo -eq "all")) { continue }
            }
            if ($matched.Count -ge $limit) { $more = $true; continue }
            $matched.Add($obj)
        }
    }
    $sorted = @($matched.ToArray() | Sort-Object -Property { [long]$_.seq })
    $outList = New-Object System.Collections.Generic.List[object]
    foreach ($obj in $sorted) {
        $o = [ordered]@{
            seq = [long]$obj.seq
            ts = (ConvertTo-MsgIsoStamp -Value (Get-PropVal -Obj $obj -Name "ts" -Default ""))
            from = [string](Get-PropVal -Obj $obj -Name "from" -Default "")
            to = [string](Get-PropVal -Obj $obj -Name "to" -Default "")
            kind = [string](Get-PropVal -Obj $obj -Name "kind" -Default "chat")
            text = [string](Get-PropVal -Obj $obj -Name "text" -Default "")
        }
        $meta = Get-PropVal -Obj $obj -Name "meta" -Default $null
        if ($null -ne $meta) { $o["meta"] = $meta }
        if ($isAdmin) { $o["senderIp"] = [string](Get-PropVal -Obj $obj -Name "senderIp" -Default "") }
        $outList.Add($o)
    }
    $gap = ($oldestSeq -gt 0 -and $since -lt ($oldestSeq - 1))
    return @{
        Status = 200
        Data = [ordered]@{
            ok = $true
            lastSeq = $lastSeq
            oldestSeq = $oldestSeq
            gap = $gap
            more = $more
            messages = @($outList.ToArray())
        }
    }
}

function Invoke-MessagesPost {
    # Spec 5.4. Body = parsed JSON. HostsMap = hosts.json map. HubId = resolved hub ID. Returns @{ Status; Data }.
    param(
        $Body,
        [Parameter(Mandatory = $true)][hashtable]$Auth,
        $HostsMap,
        [string]$HubId = "",
        [string]$SenderIp = ""
    )
    Assert-MessageStoreInitialized
    if ($null -eq $Body -or $Body -isnot [System.Management.Automation.PSCustomObject]) {
        return (New-MsgError -Status 400 -Code "invalid_json" -Message "本文は JSON オブジェクト")
    }
    # from: the message token owner (body value ignored) / admin: validated body value, else the hub ID.
    $from = ""
    if ($Auth.Kind -eq "msg") {
        $from = [string]$Auth.HostId
    } else {
        $fromRaw = Get-PropVal -Obj $Body -Name "from" -Default $null
        if ($null -ne $fromRaw) {
            $fromStr = if ($fromRaw -is [string]) { $fromRaw.Trim().ToLowerInvariant() } else { "" }
            if ($fromStr -notmatch $script:MsgHostIdPattern -or -not (Test-HostIdInMap -HostsMap $HostsMap -HostId $fromStr)) {
                return (New-MsgError -Status 400 -Code "invalid_from" -Message "from は hosts.json にあるホスト ID")
            }
            $from = $fromStr
        } else {
            $from = ([string]$HubId).Trim().ToLowerInvariant()
            if ([string]::IsNullOrWhiteSpace($from)) {
                return (New-MsgError -Status 409 -Code "hub_not_configured" -Message "ハブが未設定のため from を決められません（from を指定してください）")
            }
        }
    }
    $toRaw = Get-PropVal -Obj $Body -Name "to" -Default $null
    $to = if ($toRaw -is [string]) { $toRaw.Trim().ToLowerInvariant() } else { "" }
    if ($to -ne "all" -and ($to -notmatch $script:MsgHostIdPattern -or -not (Test-HostIdInMap -HostsMap $HostsMap -HostId $to))) {
        return (New-MsgError -Status 400 -Code "invalid_to" -Message "to は all か hosts.json にあるホスト ID（必須）")
    }
    $kindRaw = Get-PropVal -Obj $Body -Name "kind" -Default "chat"
    $kind = if ($kindRaw -is [string]) { $kindRaw } else { "" }
    if ($script:MsgKinds -cnotcontains $kind) {
        return (New-MsgError -Status 400 -Code "invalid_kind" -Message ("kind は " + ($script:MsgKinds -join " / ")))
    }
    $textRaw = Get-PropVal -Obj $Body -Name "text" -Default $null
    if ($textRaw -isnot [string] -or $textRaw.Length -eq 0 -or (Get-Utf8NoBomEncoding).GetByteCount($textRaw) -gt $script:MaxTextBytes) {
        return (New-MsgError -Status 400 -Code "invalid_text" -Message "text は 1 文字以上、UTF-8 で 16 KiB 以下")
    }
    $meta = $null
    $metaProp = $Body.PSObject.Properties['meta']
    if ($null -ne $metaProp -and $null -ne $metaProp.Value) {
        $meta = $metaProp.Value
        if ($meta -isnot [System.Management.Automation.PSCustomObject]) {
            return (New-MsgError -Status 400 -Code "invalid_meta" -Message "meta は JSON オブジェクト")
        }
        if ((Get-JsonValueDepth -Value $meta) -gt $script:MaxMetaDepth) {
            return (New-MsgError -Status 400 -Code "invalid_meta" -Message "meta の深さは 5 以下")
        }
        $metaJson = ConvertTo-Json -InputObject $meta -Compress -Depth 12
        if ((Get-Utf8NoBomEncoding).GetByteCount($metaJson) -gt $script:MaxMetaBytes) {
            return (New-MsgError -Status 400 -Code "invalid_meta" -Message "meta は 4 KiB 以下")
        }
    }

    $seq = [long]$script:NextMsgSeq
    $ts = Format-UtcStamp -Value ([DateTimeOffset]::UtcNow)
    $msg = [ordered]@{ seq = $seq; ts = $ts; from = $from; to = $to; kind = $kind; text = $textRaw }
    if ($null -ne $meta) { $msg["meta"] = $meta }
    $rec = [ordered]@{}
    foreach ($k in $msg.Keys) { $rec[$k] = $msg[$k] }
    $rec["senderIp"] = $SenderIp
    $line = ConvertTo-Json -InputObject $rec -Compress -Depth 12
    try {
        Add-MessageLine -Line $line
    } catch {
        Write-MsgLog "ERROR: failed to append message seq=${seq}: $($_.Exception.Message)"
        return (New-MsgError -Status 500 -Code "internal_error" -Message "メッセージを保存できませんでした")
    }
    $script:NextMsgSeq = $seq + 1
    return @{ Status = 201; Data = [ordered]@{ ok = $true; message = $msg } }
}

# ---------------------------------------------------------------------------------------------------------------
# msg-tokens.json
# ---------------------------------------------------------------------------------------------------------------

function Read-MsgTokenStore {
    # Returns an ordered map hostId -> ordered @{ sha256; createdAt; lastUsedAt }. Missing / empty file -> empty.
    # mn-8: a file that exists but cannot be read or parsed throws, so callers never save an empty map over it
    # (which would drop every other host's token).
    Assert-MessageStoreInitialized
    $map = [ordered]@{}
    if (-not (Test-Path -LiteralPath $script:MsgTokensFile -PathType Leaf)) { return $map }
    try {
        $raw = [System.IO.File]::ReadAllText($script:MsgTokensFile, (Get-Utf8NoBomEncoding))
        if ([string]::IsNullOrWhiteSpace($raw)) { return $map }
        $parsed = $raw | ConvertFrom-Json
        $hostsObj = Get-PropVal -Obj $parsed -Name "hosts" -Default $null
        if ($null -eq $hostsObj) { return $map }
        foreach ($p in $hostsObj.PSObject.Properties) {
            $sha = [string](Get-PropVal -Obj $p.Value -Name "sha256" -Default "")
            if ($sha -notmatch '^[0-9a-f]{64}$') { continue }
            $map[[string]$p.Name] = [ordered]@{
                sha256 = $sha
                createdAt = [string](Get-PropVal -Obj $p.Value -Name "createdAt" -Default "")
                lastUsedAt = (Get-PropVal -Obj $p.Value -Name "lastUsedAt" -Default $null)
            }
        }
    } catch {
        Write-MsgLog "WARN: failed to read msg-tokens.json: $($_.Exception.Message)"
        throw "msg-tokens.json could not be read: $($_.Exception.Message)"
    }
    return $map
}

function Save-MsgTokenStore {
    param([Parameter(Mandatory = $true)]$Map)
    Assert-MessageStoreInitialized
    $doc = [ordered]@{ version = 1; hosts = $Map }
    $json = ConvertTo-Json -InputObject $doc -Depth 6
    Save-TextFileAtomic -Path $script:MsgTokensFile -Text ($json + "`r`n") -TempPrefix ".msg-tokens-"
}

function Get-MsgTokenHash {
    param([string]$Plain)
    return (Get-BytesSha256Hex -Bytes ((Get-Utf8NoBomEncoding).GetBytes($Plain)))
}

function New-MsgTokenPlain {
    # Spec 5.6: "msg_" + base64url(32 random bytes) without padding (43 chars).
    $bytes = New-Object byte[] 32
    $rng = New-Object System.Security.Cryptography.RNGCryptoServiceProvider
    try { $rng.GetBytes($bytes) } finally { $rng.Dispose() }
    $b64 = [Convert]::ToBase64String($bytes).TrimEnd('=').Replace('+', '-').Replace('/', '_')
    return "msg_" + $b64
}

function New-HostMessageToken {
    # Issues a new token for HostId (the old one stops working) and stores only its SHA-256. Returns the plain token.
    param([Parameter(Mandatory = $true)][string]$HostId)
    $plain = New-MsgTokenPlain
    $map = Read-MsgTokenStore
    $map[$HostId] = [ordered]@{
        sha256 = (Get-MsgTokenHash -Plain $plain)
        createdAt = (Format-UtcStamp -Value ([DateTimeOffset]::UtcNow))
        lastUsedAt = $null
    }
    Save-MsgTokenStore -Map $map
    $script:LastUsedWrittenAt.Remove($HostId)
    return $plain
}

function Remove-MessageTokenForHost {
    # Spec 1.5 / AC-41: drop the host's token. Returns $true when an entry was removed.
    param([Parameter(Mandatory = $true)][string]$HostId)
    $map = Read-MsgTokenStore
    $key = $null
    foreach ($k in @($map.Keys)) {
        if ([string]::Equals([string]$k, $HostId, [System.StringComparison]::OrdinalIgnoreCase)) { $key = $k; break }
    }
    if ($null -eq $key) { return $false }
    $map.Remove($key)
    Save-MsgTokenStore -Map $map
    $script:LastUsedWrittenAt.Remove($key)
    return $true
}

function Resolve-MessageToken {
    # Returns the owner host ID, or '' when the token is malformed or unknown. Compares the SHA-256 with every host
    # in constant time (no early exit). lastUsedAt is written at most once a minute per host.
    param([string]$Plain)
    if ([string]::IsNullOrEmpty($Plain) -or $Plain -notmatch $script:MsgTokenPattern) { return "" }
    $hash = Get-MsgTokenHash -Plain $Plain
    try {
        $map = Read-MsgTokenStore
    } catch {
        return ""
    }
    $owner = ""
    foreach ($k in @($map.Keys)) {
        if (Test-TokenEqual -Candidate $hash -Expected ([string]$map[$k]["sha256"])) {
            if ([string]::IsNullOrEmpty($owner)) { $owner = [string]$k }
        }
    }
    if ([string]::IsNullOrEmpty($owner)) { return "" }
    $now = [DateTimeOffset]::UtcNow
    $last = $null
    if ($script:LastUsedWrittenAt.ContainsKey($owner)) { $last = $script:LastUsedWrittenAt[$owner] }
    if ($null -eq $last) { $last = ConvertTo-UtcDateTimeOffset -Value $map[$owner]["lastUsedAt"] }
    if ($null -eq $last -or ($now - $last).TotalSeconds -ge $script:LastUsedWriteIntervalSec) {
        try {
            $map[$owner]["lastUsedAt"] = Format-UtcStamp -Value $now
            Save-MsgTokenStore -Map $map
        } catch {
            Write-MsgLog "WARN: failed to update lastUsedAt for '$owner': $($_.Exception.Message)"
        }
        $script:LastUsedWrittenAt[$owner] = $now
    }
    return $owner
}

function Resolve-MessageAuth {
    # Spec 4.5 / 5.6: msg_ tokens authenticate only the message routes. Returns @{ Kind = 'admin'|'msg'|'invalid'|'none'; HostId }.
    param(
        [hashtable]$Headers,
        [bool]$AdminAuthorized = $false
    )
    if ($AdminAuthorized) { return @{ Kind = "admin"; HostId = "" } }
    $candidate = ""
    if ($null -ne $Headers -and $Headers.ContainsKey("x-meshdeck-token")) {
        $candidate = ([string]$Headers["x-meshdeck-token"]).Trim()
    }
    if ([string]::IsNullOrEmpty($candidate)) { return @{ Kind = "none"; HostId = "" } }
    if (-not $candidate.StartsWith("msg_", [System.StringComparison]::Ordinal)) { return @{ Kind = "none"; HostId = "" } }
    $owner = Resolve-MessageToken -Plain $candidate
    if ([string]::IsNullOrEmpty($owner)) { return @{ Kind = "invalid"; HostId = "" } }
    return @{ Kind = "msg"; HostId = $owner.ToLowerInvariant() }
}

# ---------------------------------------------------------------------------------------------------------------
# Delivery of state/hub-link.json to a peer over SSH (spec 5.6, M-8)
# ---------------------------------------------------------------------------------------------------------------

function ConvertTo-WindowsArgument {
    # Quotes one argument for CommandLineToArgvW / the MSVC runtime (ProcessStartInfo.Arguments).
    param([string]$Value)
    if ($null -eq $Value) { $Value = "" }
    if ($Value.Length -gt 0 -and $Value -notmatch '[\s"]') { return $Value }
    $sb = New-Object System.Text.StringBuilder
    [void]$sb.Append('"')
    $backslashes = 0
    foreach ($ch in $Value.ToCharArray()) {
        if ($ch -eq '\') {
            $backslashes++
        } elseif ($ch -eq '"') {
            [void]$sb.Append('\' * ($backslashes * 2 + 1))
            [void]$sb.Append('"')
            $backslashes = 0
        } else {
            if ($backslashes -gt 0) { [void]$sb.Append('\' * $backslashes) }
            [void]$sb.Append($ch)
            $backslashes = 0
        }
    }
    if ($backslashes -gt 0) { [void]$sb.Append('\' * ($backslashes * 2)) }
    [void]$sb.Append('"')
    return $sb.ToString()
}

function ConvertTo-ShSingleQuoted {
    param([string]$Value)
    return "'" + ([string]$Value).Replace("'", "'\''") + "'"
}

function Split-BridgePathHome {
    # mn-9: "~", "~/x", "~\x" -> @{ Home = $true; Rest = "/x" }; anything else -> @{ Home = $false; Rest = path }.
    param([string]$Path)
    if ($Path -eq "~") { return @{ Home = $true; Rest = "" } }
    if ($Path.StartsWith("~/") -or $Path.StartsWith("~\")) { return @{ Home = $true; Rest = $Path.Substring(1) } }
    return @{ Home = $false; Rest = $Path }
}

function ConvertTo-ShPathExpression {
    # mn-9: shell word for a path on the peer. "$NAME" / "${NAME}" become "${NAME}" (expanded by the remote sh);
    # everything else is single-quoted, so no other expansion or injection is possible.
    param([string]$Path)
    $parts = New-Object System.Collections.Generic.List[string]
    $pos = 0
    foreach ($m in [regex]::Matches($Path, '\$\{([A-Za-z_][A-Za-z0-9_]*)\}|\$([A-Za-z_][A-Za-z0-9_]*)')) {
        if ($m.Index -gt $pos) { $parts.Add((ConvertTo-ShSingleQuoted $Path.Substring($pos, $m.Index - $pos))) }
        $name = if ($m.Groups[1].Success) { $m.Groups[1].Value } else { $m.Groups[2].Value }
        $parts.Add('"${' + $name + '}"')
        $pos = $m.Index + $m.Length
    }
    if ($pos -lt $Path.Length) { $parts.Add((ConvertTo-ShSingleQuoted $Path.Substring($pos))) }
    if ($parts.Count -eq 0) { return "''" }
    return ($parts -join "")
}

function New-HubLinkRemoteCommand {
    # Spec 5.6 step 2: the remote command that reads the JSON from stdin and writes <root>/state/hub-link.json.
    param(
        [Parameter(Mandatory = $true)][string]$Platform,
        [string]$BridgePath = ""
    )
    $bp = ([string]$BridgePath).Trim()
    if ($Platform -eq "windows") {
        if ([string]::IsNullOrWhiteSpace($bp)) {
            $rootExpr = "(Join-Path `$env:USERPROFILE 'meshdeck')"
        } else {
            # mn-9: expand %VAR% and a leading "~" on the peer (the path was otherwise used literally).
            $sp = Split-BridgePathHome -Path $bp
            $restExpr = "[Environment]::ExpandEnvironmentVariables('" + ([string]$sp.Rest).Replace("'", "''") + "')"
            if ($sp.Home) {
                $rootExpr = if ([string]::IsNullOrEmpty($sp.Rest)) { "`$env:USERPROFILE" } else { "(`$env:USERPROFILE + $restExpr)" }
            } else {
                $rootExpr = "($restExpr)"
            }
        }
        $script = @(
            "`$ErrorActionPreference = 'Stop'"
            "`$enc = New-Object System.Text.UTF8Encoding(`$false)"
            "`$ms = New-Object System.IO.MemoryStream"
            "[Console]::OpenStandardInput().CopyTo(`$ms)"
            "`$text = `$enc.GetString(`$ms.ToArray()).TrimStart([char]0xFEFF)"
            "`$dir = Join-Path $rootExpr 'state'"
            "if (-not (Test-Path -LiteralPath `$dir -PathType Container)) { New-Item -ItemType Directory -Path `$dir -Force | Out-Null }"
            "`$dest = Join-Path `$dir 'hub-link.json'"
            "`$tmp = Join-Path `$dir ('.hub-link-' + [guid]::NewGuid().ToString('N') + '.tmp')"
            "[System.IO.File]::WriteAllText(`$tmp, `$text, `$enc)"
            "if ([System.IO.File]::Exists(`$dest)) { [System.IO.File]::Replace(`$tmp, `$dest, [NullString]::Value) } else { [System.IO.File]::Move(`$tmp, `$dest) }"
        ) -join "`n"
        $encoded = [Convert]::ToBase64String([System.Text.Encoding]::Unicode.GetBytes($script))
        return "powershell -NoProfile -NonInteractive -EncodedCommand $encoded"
    }
    if ([string]::IsNullOrWhiteSpace($bp)) {
        $dExpr = '"$HOME/meshdeck/state"'
    } else {
        # mn-9: a leading "~" and $VAR / ${VAR} are expanded on the peer; the rest stays single-quoted.
        $sp = Split-BridgePathHome -Path $bp
        $restPath = ([string]$sp.Rest).Replace('\', '/').TrimEnd('/') + "/state"
        $dExpr = if ($sp.Home) { '"$HOME"' + (ConvertTo-ShPathExpression -Path $restPath) } else { ConvertTo-ShPathExpression -Path $restPath }
    }
    $inner = "umask 077; d=$dExpr; mkdir -p `"`$d`" && cat > `"`$d/.hub-link.tmp`" && chmod 600 `"`$d/.hub-link.tmp`" && mv -f `"`$d/.hub-link.tmp`" `"`$d/hub-link.json`""
    return "sh -c " + (ConvertTo-ShSingleQuoted $inner)
}

function Invoke-SshWithStdinText {
    # Same approach as pc.ps1 Invoke-SshWithStdin: stdin gets UTF-8 (no BOM) bytes, stdout/stderr are read
    # asynchronously (no pipe deadlock). Returns @{ ExitCode; Stderr; TimedOut }.
    # .NET Framework (Windows PowerShell 5.1) writes the preamble of [Console]::InputEncoding into a redirected stdin
    # at Process.Start (a UTF-8 BOM when the console code page is 65001), so the input encoding is switched to UTF-8
    # without BOM around Start and restored afterwards.
    param(
        [Parameter(Mandatory = $true)][string]$SshExe,
        [Parameter(Mandatory = $true)][string]$Alias,
        [Parameter(Mandatory = $true)][string]$RemoteCommand,
        [Parameter(Mandatory = $true)][string]$StdinText,
        [int]$TimeoutMs = 15000
    )
    $argList = New-Object System.Collections.Generic.List[string]
    if (-not [string]::IsNullOrWhiteSpace($script:SshConfigFile)) {
        $argList.Add("-F"); $argList.Add((ConvertTo-WindowsArgument $script:SshConfigFile))
    }
    foreach ($a in @("-o", "BatchMode=yes", "-o", "ConnectTimeout=5", "-T", $Alias)) { $argList.Add($a) }
    $argList.Add((ConvertTo-WindowsArgument $RemoteCommand))

    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $SshExe
    $psi.Arguments = ($argList.ToArray() -join " ")
    $psi.UseShellExecute = $false
    $psi.RedirectStandardInput = $true
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.StandardOutputEncoding = [System.Text.Encoding]::UTF8
    $psi.StandardErrorEncoding = [System.Text.Encoding]::UTF8
    $psi.CreateNoWindow = $true
    $proc = New-Object System.Diagnostics.Process
    $proc.StartInfo = $psi
    try {
        $prevInputEncoding = $null
        try {
            $prevInputEncoding = [Console]::InputEncoding
            [Console]::InputEncoding = (Get-Utf8NoBomEncoding)
        } catch {
            $prevInputEncoding = $null
        }
        try {
            [void]$proc.Start()
        } finally {
            if ($null -ne $prevInputEncoding) {
                try { [Console]::InputEncoding = $prevInputEncoding } catch { }
            }
        }
        $outTask = $proc.StandardOutput.ReadToEndAsync()
        $errTask = $proc.StandardError.ReadToEndAsync()
        try {
            $bytes = (Get-Utf8NoBomEncoding).GetBytes($StdinText)
            $proc.StandardInput.BaseStream.Write($bytes, 0, $bytes.Length)
            $proc.StandardInput.BaseStream.Flush()
        } catch { }
        try { $proc.StandardInput.Close() } catch { }
        if (-not $proc.WaitForExit([Math]::Max(1, $TimeoutMs))) {
            try { $proc.Kill() } catch { }
            return @{ ExitCode = 124; Stderr = "timed out after ${TimeoutMs}ms"; TimedOut = $true }
        }
        $proc.WaitForExit()
        $errText = ""
        try { $errText = [string]$errTask.GetAwaiter().GetResult() } catch { }
        try { [void]$outTask.GetAwaiter().GetResult() } catch { }
        return @{ ExitCode = $proc.ExitCode; Stderr = $errText; TimedOut = $false }
    } catch {
        return @{ ExitCode = 255; Stderr = $_.Exception.Message; TimedOut = $false }
    } finally {
        $proc.Dispose()
    }
}

function Send-HubLinkToPeer {
    # Spec 5.6 (M-8): try ssh alias <hostId>, then <hostId>-ts; stop at the first success; 15 s in total.
    param(
        [Parameter(Mandatory = $true)][string]$HostId,
        [Parameter(Mandatory = $true)][string]$Platform,
        [string]$BridgePath = "",
        [Parameter(Mandatory = $true)][string]$PayloadJson
    )
    $sshCmd = Get-Command ssh -ErrorAction SilentlyContinue
    if ($null -eq $sshCmd -or [string]::IsNullOrWhiteSpace($sshCmd.Source)) {
        return @{ Ok = $false; Alias = ""; Error = "ssh not found" }
    }
    $remote = New-HubLinkRemoteCommand -Platform $Platform -BridgePath $BridgePath
    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    $lastErr = ""
    foreach ($alias in @($HostId, "$HostId-ts")) {
        $remaining = $script:DeliveryBudgetMs - [int]$sw.ElapsedMilliseconds
        if ($remaining -le 0) { $lastErr = "delivery budget (15 s) exhausted"; break }
        $res = Invoke-SshWithStdinText -SshExe $sshCmd.Source -Alias $alias -RemoteCommand $remote -StdinText $PayloadJson -TimeoutMs $remaining
        if ($res.ExitCode -eq 0) {
            return @{ Ok = $true; Alias = $alias; Error = "" }
        }
        $errLine = ([string]$res.Stderr).Trim()
        if ($errLine.Length -gt 200) { $errLine = $errLine.Substring(0, 200) }
        $lastErr = "${alias}: exit $($res.ExitCode) $errLine"
        Write-MsgLog "hub-link delivery to '$alias' failed (exit $($res.ExitCode))"
    }
    return @{ Ok = $false; Alias = ""; Error = $lastErr }
}

function Invoke-MessageTokenIssue {
    # Spec 5.6: issue (replace) the host's message token, deliver state/hub-link.json over SSH and, when that fails,
    # return the one-time manual login command. Hub = @{ HubId; HubLan; HubTailscale; Port; BaseUrl }.
    # Returns [ordered]@{ msgTokenDelivered; manualLoginCommand? }.
    param(
        [Parameter(Mandatory = $true)][string]$HostId,
        [Parameter(Mandatory = $true)][string]$Platform,
        [string]$BridgePath = "",
        [Parameter(Mandatory = $true)][hashtable]$Hub
    )
    $plain = New-HostMessageToken -HostId $HostId
    $issuedAt = Format-UtcStamp -Value ([DateTimeOffset]::UtcNow)
    $payload = [ordered]@{
        version = 1
        hostId = $HostId
        hubId = [string]$Hub.HubId
        hubLan = [string]$Hub.HubLan
        hubTailscale = [string]$Hub.HubTailscale
        dashboardPort = [int]$Hub.Port
        msgToken = $plain
        issuedAt = $issuedAt
    }
    $payloadJson = ConvertTo-Json -InputObject $payload -Depth 4
    $plat = if (([string]$Platform).Trim().ToLowerInvariant() -eq "windows") { "windows" } else { "linux" }
    $delivery = Send-HubLinkToPeer -HostId $HostId -Platform $plat -BridgePath $BridgePath -PayloadJson $payloadJson
    $out = [ordered]@{ msgTokenDelivered = [bool]$delivery.Ok }
    if ($delivery.Ok) {
        Write-MsgLog "Issued message token for '$HostId' and delivered hub-link.json via '$($delivery.Alias)'"
    } else {
        $flag = if ($plat -eq "windows") { "-HostId" } else { "--host-id" }
        $out["manualLoginCommand"] = "pc msg login $([string]$Hub.BaseUrl) $plain $flag $HostId"
        Write-MsgLog "Issued message token for '$HostId'; delivery failed ($($delivery.Error)); manual login command returned once"
    }
    return $out
}

Export-ModuleMember -Function @(
    'Initialize-MessageStore',
    'Get-NextMessageSeq',
    'Get-MsgTokenPattern',
    'Get-JsonValueDepth',
    'Invoke-MessagesGet',
    'Invoke-MessagesPost',
    'Read-MsgTokenStore',
    'New-HostMessageToken',
    'Remove-MessageTokenForHost',
    'Resolve-MessageToken',
    'Resolve-MessageAuth',
    'New-HubLinkRemoteCommand',
    'Send-HubLinkToPeer',
    'Invoke-MessageTokenIssue'
)
