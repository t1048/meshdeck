# MeshDeck dashboard: enrollment tokens (spec 3.1 / 3.2).
# Call Initialize-EnrollTokenStore once (store path + logger) before using the other functions.
Set-StrictMode -Version Latest

Import-Module (Join-Path $PSScriptRoot 'Common.psm1') -DisableNameChecking

# Spec 3.1 / 3.7: enrollment token format.
$script:EnrollTokenPattern = '^enr_[A-Za-z0-9_-]{43}$'
$script:EnrollTokensFile = ""
$script:EnrollLogger = $null

function Initialize-EnrollTokenStore {
    param(
        [Parameter(Mandatory = $true)][string]$StorePath,
        [scriptblock]$Logger = $null
    )
    $script:EnrollTokensFile = $StorePath
    $script:EnrollLogger = $Logger
}

function Write-EnrollLog {
    param([string]$Message)
    if ($null -ne $script:EnrollLogger) {
        try { & $script:EnrollLogger $Message } catch { }
    }
}

function Assert-EnrollStoreInitialized {
    if ([string]::IsNullOrWhiteSpace($script:EnrollTokensFile)) {
        throw "EnrollTokens: Initialize-EnrollTokenStore has not been called"
    }
}

function Get-EnrollTokenPattern {
    return $script:EnrollTokenPattern
}

function New-EnrollTokenPlain {
    # Spec 3.1: "enr_" + base64url(32 random bytes) without padding (43 chars) = 47 chars.
    $bytes = New-Object byte[] 32
    $rng = New-Object System.Security.Cryptography.RNGCryptoServiceProvider
    try { $rng.GetBytes($bytes) } finally { $rng.Dispose() }
    $b64 = [Convert]::ToBase64String($bytes).TrimEnd('=').Replace('+', '-').Replace('/', '_')
    return "enr_" + $b64
}

function Get-EnrollTokenHash {
    # Spec 3.1: only the lower-case SHA-256 hex of the token is stored.
    param([string]$Plain)
    return (Get-BytesSha256Hex -Bytes ((Get-Utf8NoBomEncoding).GetBytes($Plain)))
}

function Read-EnrollTokenStore {
    # Returns a List of ordered dictionaries (state/enroll-tokens.json). Missing / broken file -> empty list.
    Assert-EnrollStoreInitialized
    $list = New-Object System.Collections.Generic.List[object]
    if (-not (Test-Path -LiteralPath $script:EnrollTokensFile -PathType Leaf)) { return ,$list }
    try {
        $raw = [System.IO.File]::ReadAllText($script:EnrollTokensFile, (Get-Utf8NoBomEncoding))
        if ([string]::IsNullOrWhiteSpace($raw)) { return ,$list }
        $parsed = $raw | ConvertFrom-Json
        foreach ($t in @(Get-PropVal -Obj $parsed -Name "tokens" -Default @())) {
            if ($null -eq $t) { continue }
            $rec = [ordered]@{}
            foreach ($k in @("id", "sha256", "createdAt", "expiresAt", "enrollExpiresAt", "platform", "hostId", "replace", "usedAt", "usedByPendingId", "revokedAt")) {
                $v = Get-PropVal -Obj $t -Name $k -Default $null
                if ($null -ne $v -and @("createdAt", "expiresAt", "enrollExpiresAt", "usedAt", "revokedAt") -contains $k) {
                    $dto = ConvertTo-UtcDateTimeOffset $v
                    $v = if ($null -ne $dto) { Format-UtcStamp $dto } else { $null }
                }
                $rec[$k] = $v
            }
            $rec["replace"] = [bool]$rec["replace"]
            if ($null -eq $rec["hostId"]) { $rec["hostId"] = "" }
            if ($null -eq $rec["platform"]) { $rec["platform"] = "any" }
            $list.Add($rec)
        }
    } catch {
        Write-EnrollLog "Failed to parse enroll-tokens.json: $($_.Exception.Message)"
    }
    return ,$list
}

function Save-EnrollTokenStore {
    # Spec 3.1: drop records 24 h after expiry (enrollExpiresAt) / use / revocation, then save atomically (m-10).
    param([Parameter(Mandatory = $true)][System.Collections.Generic.List[object]]$Tokens)
    Assert-EnrollStoreInitialized
    $now = [DateTimeOffset]::UtcNow
    $keep = New-Object System.Collections.Generic.List[object]
    foreach ($t in $Tokens) {
        $drop = $false
        foreach ($k in @("enrollExpiresAt", "usedAt", "revokedAt")) {
            $dto = ConvertTo-UtcDateTimeOffset $t[$k]
            if ($null -ne $dto -and $now -ge $dto.AddHours(24)) { $drop = $true }
        }
        if (-not $drop) { $keep.Add($t) }
    }
    $rootObj = [ordered]@{ version = 1; tokens = @($keep.ToArray()) }
    $json = ConvertTo-Json -InputObject $rootObj -Depth 6
    Save-TextFileAtomic -Path $script:EnrollTokensFile -Text ($json + "`r`n") -TempPrefix ".enroll-tokens-"
    $Tokens.Clear()
    foreach ($t in $keep) { $Tokens.Add($t) }
}

function Get-EnrollTokenState {
    # Spec 3.2: order revoked -> used -> expired -> enroll-only -> active.
    param($Record, [DateTimeOffset]$Now = [DateTimeOffset]::UtcNow)
    if ($null -ne (ConvertTo-UtcDateTimeOffset $Record["revokedAt"])) { return "revoked" }
    if ($null -ne (ConvertTo-UtcDateTimeOffset $Record["usedAt"])) { return "used" }
    $enrollExp = ConvertTo-UtcDateTimeOffset $Record["enrollExpiresAt"]
    $dlExp = ConvertTo-UtcDateTimeOffset $Record["expiresAt"]
    if ($null -eq $enrollExp -or $Now -ge $enrollExp) { return "expired" }
    if ($null -eq $dlExp -or $Now -ge $dlExp) { return "enroll-only" }
    return "active"
}

function Find-EnrollTokenRecord {
    # Constant-time comparison of sha256(candidate) with every stored hash (Test-TokenEqual). $null when not found.
    param([System.Collections.Generic.List[object]]$Tokens, [string]$Plain)
    if ([string]::IsNullOrEmpty($Plain) -or $Plain -notmatch $script:EnrollTokenPattern) { return $null }
    $hash = Get-EnrollTokenHash -Plain $Plain
    $found = $null
    foreach ($t in $Tokens) {
        if ((Test-TokenEqual -Candidate $hash -Expected ([string]$t["sha256"])) -and $null -eq $found) { $found = $t }
    }
    return $found
}

function Resolve-EnrollToken {
    # Spec 3.2: Purpose "download" accepts active only; "enroll" accepts active and enroll-only.
    # Returns @{ Ok; Status; Code; Message; Record; Tokens; State }.
    param([string]$Plain, [ValidateSet("download", "enroll")][string]$Purpose)
    $tokens = Read-EnrollTokenStore
    $rec = Find-EnrollTokenRecord -Tokens $tokens -Plain ([string]$Plain).Trim()
    if ($null -eq $rec) {
        return @{ Ok = $false; Status = 401; Code = "token_invalid"; Message = "登録トークンが無いか、正しくありません"; Record = $null; Tokens = $tokens; State = "" }
    }
    $st = Get-EnrollTokenState -Record $rec
    switch ($st) {
        "revoked" { return @{ Ok = $false; Status = 403; Code = "token_revoked"; Message = "登録トークンは失効しています"; Record = $rec; Tokens = $tokens; State = $st } }
        "used" { return @{ Ok = $false; Status = 403; Code = "token_used"; Message = "登録トークンは使用済みです"; Record = $rec; Tokens = $tokens; State = $st } }
        "expired" { return @{ Ok = $false; Status = 403; Code = "token_expired"; Message = "登録トークンの期限が切れています"; Record = $rec; Tokens = $tokens; State = $st } }
        "enroll-only" {
            if ($Purpose -eq "download") {
                return @{ Ok = $false; Status = 403; Code = "token_expired"; Message = "ダウンロードの期限（発行から 30 分）が切れています。ダッシュボードで発行し直してください"; Record = $rec; Tokens = $tokens; State = $st }
            }
        }
    }
    return @{ Ok = $true; Status = 200; Code = ""; Message = ""; Record = $rec; Tokens = $tokens; State = $st }
}

function Get-ActiveEnrollTokenCount {
    # Spec 3.1: "valid" = unused, not revoked, within the enroll deadline (active or enroll-only).
    param([System.Collections.Generic.List[object]]$Tokens)
    $n = 0
    $now = [DateTimeOffset]::UtcNow
    foreach ($t in $Tokens) {
        $st = Get-EnrollTokenState -Record $t -Now $now
        if ($st -eq "active" -or $st -eq "enroll-only") { $n++ }
    }
    return $n
}

Export-ModuleMember -Function @(
    'Initialize-EnrollTokenStore',
    'Get-EnrollTokenPattern',
    'New-EnrollTokenPlain',
    'Get-EnrollTokenHash',
    'Read-EnrollTokenStore',
    'Save-EnrollTokenStore',
    'Get-EnrollTokenState',
    'Find-EnrollTokenRecord',
    'Resolve-EnrollToken',
    'Get-ActiveEnrollTokenCount'
)
