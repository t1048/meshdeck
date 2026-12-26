param(
    [int]$Port = 8766,
    [string]$BridgeRoot = "",
    # Optional ssh_config passed as `ssh -F` when delivering state/hub-link.json (tests point it at an empty file so no
    # real peer is contacted). Empty = the user's normal ssh config (Register-PeerKey.ps1 aliases).
    [string]$SshConfigFile = ""
)

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

if ([string]::IsNullOrWhiteSpace($BridgeRoot)) {
    $BridgeRoot = Split-Path -Parent $PSScriptRoot
}
$BridgeRoot = [System.IO.Path]::GetFullPath($BridgeRoot)
$DashboardDir = Join-Path $BridgeRoot "dashboard"
$StateDir = Join-Path $BridgeRoot "state"
$KeysDir = Join-Path $StateDir "keys"
$RunsDir = Join-Path $StateDir "runs"
$ConfigDir = Join-Path $BridgeRoot "config"
$HostsFile = Join-Path $ConfigDir "hosts.json"
$CapabilitiesFile = Join-Path $StateDir "capabilities.json"
$PendingHostsFile = Join-Path $StateDir "pending-hosts.json"
$RustDeskPasswordsFile = Join-Path $StateDir "rustdesk-passwords.json"
$TokenFile = Join-Path $DashboardDir "token.txt"
$IndexFile = Join-Path $DashboardDir "index.html"
$MsgTokensFile = Join-Path $StateDir "msg-tokens.json"
$HubPubKeyFile = Join-Path (Join-Path $env:USERPROFILE ".ssh") "id_ed25519_bridge.pub"
$OutgoingDir = Join-Path $StateDir "dist"
$SetupZipFile = Join-Path $OutgoingDir "meshdeck-setup.zip"
$EnrollTokensFile = Join-Path $StateDir "enroll-tokens.json"
$RegisterScriptPath = Join-Path (Join-Path $BridgeRoot "setup") "Register-PeerKey.ps1"
$CapabilityModulePath = Join-Path (Join-Path $BridgeRoot "lib") "Capability.psm1"
$PcScriptPath = Join-Path $BridgeRoot "pc.ps1"
$LogFile = Join-Path $StateDir "dashboard.log"

$Utf8NoBom = New-Object System.Text.UTF8Encoding($false)
$MaxJsonBodyBytes = [long]1048576 # 1 MiB
$HostIdPattern = '^[a-z0-9][a-z0-9-]{0,31}$'
$NewHostIdPattern = '^[a-z0-9][a-z0-9-]{1,31}$'
$UserNamePattern = '^[A-Za-z0-9._-]{1,32}$'
$SshPubKeyPattern = '^(ssh-ed25519|ssh-rsa|ecdsa-sha2-nistp(256|384|521))\s+[A-Za-z0-9+/=]+(\s+.*)?$'
# Spec 3.1 / 3.7: enrollment limits (the token format lives in dashboard/lib/EnrollTokens.psm1).
$MaxEnrollBodyBytes = [long]16384 # 16 KiB
$MaxActiveEnrollTokens = 10
$MaxPendingHosts = 20
# Spec 5.4 / 4.2-6: POST /api/messages body limit (checked from Content-Length before reading).
$MaxMessageBodyBytes = [long]32768 # 32 KiB

foreach ($d in @($DashboardDir, $StateDir, $KeysDir, $RunsDir, $ConfigDir, $OutgoingDir)) {
    if (-not (Test-Path -LiteralPath $d)) {
        New-Item -ItemType Directory -Path $d -Force | Out-Null
    }
}

# Spec 1.2: hub / self resolution comes from lib/Capability.psm1 (WP0). Always pass this root's config.
if (-not (Test-Path -LiteralPath $CapabilityModulePath -PathType Leaf)) {
    throw "Capability.psm1 not found at $CapabilityModulePath (copy lib/ into the bridge root)"
}
Import-Module $CapabilityModulePath -Force -DisableNameChecking

# Dashboard modules and bootstrap templates are loaded relative to this script ($PSScriptRoot), not -BridgeRoot,
# so a temporary -BridgeRoot (tests) needs no copy of them.
$DashboardLibDir = Join-Path $PSScriptRoot "lib"
foreach ($modName in @("Common.psm1", "EnrollTokens.psm1", "SetupPackage.psm1", "Messages.psm1")) {
    $modPath = Join-Path $DashboardLibDir $modName
    if (-not (Test-Path -LiteralPath $modPath -PathType Leaf)) {
        throw "Dashboard module not found: $modPath"
    }
    Import-Module $modPath -Force -DisableNameChecking
}
$DashboardModuleLogger = { param([string]$Message) Write-DashboardLog $Message }
Initialize-EnrollTokenStore -StorePath $EnrollTokensFile -Logger $DashboardModuleLogger
Initialize-SetupPackage -BridgeRoot $BridgeRoot -OutgoingDir $OutgoingDir -SetupZipFile $SetupZipFile -HostsFile $HostsFile -HubPubKeyFile $HubPubKeyFile -Port $Port -HostIdPattern $NewHostIdPattern -Logger $DashboardModuleLogger
# Spec 5.2 / 5.6: messages.jsonl (startup scan of every line, M-9) and msg-tokens.json live in dashboard/lib/Messages.psm1.
Initialize-MessageStore -StateDir $StateDir -Logger $DashboardModuleLogger -SshConfigFile $SshConfigFile

function Write-DashboardLog {
    param([string]$Message)
    $ts = (Get-Date).ToUniversalTime().ToString("yyyy-MM-ddTHH:mm:ssZ")
    $entry = "[$ts] $Message"
    try {
        [System.IO.File]::AppendAllText($LogFile, $entry + "`r`n", $Utf8NoBom)
    } catch { }
    Write-Host $entry
}

function New-RandomHexToken {
    param([int]$HexLength = 32)
    $byteCount = [int][Math]::Ceiling($HexLength / 2.0)
    $bytes = New-Object byte[] $byteCount
    $rng = New-Object System.Security.Cryptography.RNGCryptoServiceProvider
    try {
        $rng.GetBytes($bytes)
    } finally {
        $rng.Dispose()
    }
    $hex = ($bytes | ForEach-Object { $_.ToString("x2") }) -join ""
    return $hex.Substring(0, $HexLength)
}

function Initialize-Token {
    if (Test-Path -LiteralPath $TokenFile) {
        $existing = ([System.IO.File]::ReadAllText($TokenFile, $Utf8NoBom)).Trim()
        if ($existing.Length -ge 16) {
            return $existing
        }
    }
    $generated = New-RandomHexToken -HexLength 32
    [System.IO.File]::WriteAllText($TokenFile, $generated, $Utf8NoBom)
    Write-DashboardLog "Generated new dashboard token at $TokenFile"
    return $generated
}

$Token = Initialize-Token

function Get-KeyFilePath {
    param(
        [Parameter(Mandatory = $true)][string]$HostId,
        [switch]$ForWrite
    )
    # Spec 2.5: peer keys live only in state/keys/<id>.pub (legacy files are moved by Move-LegacyKeyFiles).
    return (Join-Path $KeysDir "$HostId.pub")
}

function Move-LegacyKeyFiles {
    # MIGRATION(legacy-key-file): move the old single-file peer key state/old-pc.pub to state/keys/old-pc.pub. Remove once every hub has migrated.
    $legacyName = "old-pc.pub"
    $legacyPath = Join-Path $StateDir $legacyName
    $destPath = Join-Path $KeysDir $legacyName
    if (-not (Test-Path -LiteralPath $legacyPath -PathType Leaf)) { return }
    try {
        if (-not (Test-Path -LiteralPath $KeysDir -PathType Container)) {
            New-Item -ItemType Directory -Path $KeysDir -Force | Out-Null
        }
        if (-not (Test-Path -LiteralPath $destPath -PathType Leaf)) {
            Move-Item -LiteralPath $legacyPath -Destination $destPath -Force
            Write-DashboardLog "Migrated legacy key file $legacyPath -> $destPath"
            return
        }
        $legacyText = ([System.IO.File]::ReadAllText($legacyPath, $Utf8NoBom)).Trim()
        $destText = ([System.IO.File]::ReadAllText($destPath, $Utf8NoBom)).Trim()
        if ([string]::Equals($legacyText, $destText, [System.StringComparison]::Ordinal)) {
            Remove-Item -LiteralPath $legacyPath -Force
            Write-DashboardLog "Removed legacy key file $legacyPath (same content as $destPath)"
        } else {
            Write-DashboardLog "WARN: legacy key file $legacyPath differs from $destPath; kept both. Check and remove the legacy file manually."
        }
    } catch {
        Write-DashboardLog "WARN: Move-LegacyKeyFiles failed: $($_.Exception.Message)"
    }
}

function Save-PeerPublicKey {
    param(
        [Parameter(Mandatory = $true)][string]$HostId,
        [Parameter(Mandatory = $true)][string]$PublicKey
    )
    if (-not (Test-Path -LiteralPath $KeysDir -PathType Container)) {
        New-Item -ItemType Directory -Path $KeysDir -Force | Out-Null
    }
    $destPath = Get-KeyFilePath -HostId $HostId -ForWrite
    [System.IO.File]::WriteAllText($destPath, $PublicKey + "`r`n", $Utf8NoBom)
    return $destPath
}

function Get-RegisterCommand {
    param(
        [Parameter(Mandatory = $true)][string]$KeyPath
    )
    return "powershell -NoProfile -ExecutionPolicy Bypass -File $RegisterScriptPath -PeerPubKeyPath $KeyPath"
}

function Invoke-SyncSshConfig {
    if (-not (Test-Path -LiteralPath $RegisterScriptPath -PathType Leaf)) {
        Write-DashboardLog "Invoke-SyncSshConfig skipped: Register-PeerKey.ps1 not found at $RegisterScriptPath"
        return $false
    }
    try {
        $psi = New-Object System.Diagnostics.ProcessStartInfo
        $psi.FileName = "powershell.exe"
        $psi.Arguments = "-NoProfile -ExecutionPolicy Bypass -File `"$RegisterScriptPath`" -SyncConfigOnly"
        $psi.UseShellExecute = $false
        $psi.RedirectStandardOutput = $true
        $psi.RedirectStandardError = $true
        $psi.CreateNoWindow = $true

        $proc = New-Object System.Diagnostics.Process
        $proc.StartInfo = $psi
        [void]$proc.Start()
        $finished = $proc.WaitForExit(15000)
        if (-not $finished) {
            try { $proc.Kill() } catch { }
            Write-DashboardLog "Invoke-SyncSshConfig timed out after 15s"
            return $false
        }
        $exitCode = $proc.ExitCode
        if ($exitCode -ne 0) {
            $errOut = ($proc.StandardError.ReadToEnd()).Trim()
            Write-DashboardLog "Invoke-SyncSshConfig exited with code ${exitCode}: $errOut"
            return $false
        }
        Write-DashboardLog "Invoke-SyncSshConfig completed successfully"
        return $true
    } catch {
        Write-DashboardLog "Invoke-SyncSshConfig failed: $($_.Exception.Message)"
        return $false
    }
}

function Read-HostsConfig {
    if (-not (Test-Path -LiteralPath $HostsFile)) {
        return $null
    }
    try {
        $raw = [System.IO.File]::ReadAllText($HostsFile, $Utf8NoBom)
        return ($raw | ConvertFrom-Json)
    } catch {
        Write-DashboardLog "Failed to parse hosts.json: $($_.Exception.Message)"
        return $null
    }
}

function Get-ServerHubHost {
    # Spec 1.2: always resolve against this server's own hosts.json (never the module root's).
    param($Config = $null, [switch]$UseConfig)
    $cfg = if ($UseConfig) { $Config } else { Read-HostsConfig }
    if ($null -eq $cfg) {
        # H9: missing / invalid hosts.json -> Status none (an empty config keeps Get-HubHost from reading another root).
        $cfg = [PSCustomObject]@{ hosts = [PSCustomObject]@{} }
    }
    return (Get-HubHost -Config $cfg)
}

function Get-ServerSelfHostId {
    param($Config = $null)
    try {
        $cfg = $Config
        if ($null -eq $cfg) { $cfg = Read-HostsConfig }
        if ($null -eq $cfg) { $cfg = [PSCustomObject]@{ hosts = [PSCustomObject]@{} } }
        return [string](Resolve-SelfHostId -BridgeRoot $BridgeRoot -Config $cfg)
    } catch {
        return ""
    }
}

function Test-ServerIsSelfHost {
    param([string]$HostId, [string]$Hostname, [string]$SelfHostId = "")
    $entry = [PSCustomObject]@{ Name = $HostId; Hostname = $Hostname }
    return [bool](Test-IsSelfHost -HostEntry $entry -SelfHostId $SelfHostId)
}

$script:HubFingerprintCache = @{ Stamp = ""; Value = "" }

function Get-HubKeyFingerprint {
    # OpenSSH-style "SHA256:..." of the hub key, via `ssh-keygen -l -E sha256 -f`. Cached per file timestamp. '' when unavailable.
    if (-not (Test-Path -LiteralPath $HubPubKeyFile -PathType Leaf)) { return "" }
    try {
        $fi = Get-Item -LiteralPath $HubPubKeyFile -ErrorAction Stop
        $stamp = "$($fi.LastWriteTimeUtc.Ticks)/$($fi.Length)"
        if ($script:HubFingerprintCache.Stamp -eq $stamp) { return $script:HubFingerprintCache.Value }
        $value = ""
        $kg = Get-Command ssh-keygen -ErrorAction SilentlyContinue
        if ($null -ne $kg -and -not [string]::IsNullOrWhiteSpace($kg.Source)) {
            $res = Invoke-ExternalSync -FilePath $kg.Source -Arguments "-l -E sha256 -f `"$HubPubKeyFile`"" -TimeoutMs 5000
            if ($res.ExitCode -eq 0 -and $res.Stdout -match '(SHA256:[A-Za-z0-9+/=]+)') {
                $value = $Matches[1]
            }
        }
        $script:HubFingerprintCache = @{ Stamp = $stamp; Value = $value }
        return $value
    } catch {
        return ""
    }
}

$script:KeyFingerprintCache = @{}

function Get-SshKeyFileFingerprint {
    # OpenSSH-style "SHA256:..." of a public key file via `ssh-keygen -l -E sha256 -f` (A1: no FromBase64String + SHA256,
    # which Defender/AMSI flags). Cached per path + timestamp. '' when unavailable or invalid.
    param([string]$Path)
    if ([string]::IsNullOrWhiteSpace($Path) -or -not (Test-Path -LiteralPath $Path -PathType Leaf)) { return "" }
    try {
        $fi = Get-Item -LiteralPath $Path -ErrorAction Stop
        $stamp = "$($fi.LastWriteTimeUtc.Ticks)/$($fi.Length)"
        $cacheKey = $fi.FullName.ToLowerInvariant()
        if ($script:KeyFingerprintCache.ContainsKey($cacheKey) -and $script:KeyFingerprintCache[$cacheKey].Stamp -eq $stamp) {
            return $script:KeyFingerprintCache[$cacheKey].Value
        }
        $value = Invoke-SshKeygenFingerprint -Path $fi.FullName
        $script:KeyFingerprintCache[$cacheKey] = @{ Stamp = $stamp; Value = $value }
        return $value
    } catch {
        return ""
    }
}

function Invoke-SshKeygenFingerprint {
    # Returns "SHA256:..." or '' (ssh-keygen missing, or the key could not be parsed).
    param([string]$Path)
    $kg = Get-Command ssh-keygen -ErrorAction SilentlyContinue
    if ($null -eq $kg -or [string]::IsNullOrWhiteSpace($kg.Source)) { return "" }
    $res = Invoke-ExternalSync -FilePath $kg.Source -Arguments "-l -E sha256 -f `"$Path`"" -TimeoutMs 5000
    if ($res.ExitCode -eq 0 -and $res.Stdout -match '(SHA256:[A-Za-z0-9+/=]+)') {
        return $Matches[1]
    }
    return ""
}

function Test-SshKeygenAvailable {
    $kg = Get-Command ssh-keygen -ErrorAction SilentlyContinue
    return ($null -ne $kg -and -not [string]::IsNullOrWhiteSpace($kg.Source))
}

function Get-SshPublicKeyTextFingerprint {
    # Fingerprint of a one-line public key given as text (written to a temp file for ssh-keygen). '' when unavailable/invalid.
    param([string]$PublicKey)
    if ([string]::IsNullOrWhiteSpace($PublicKey)) { return "" }
    $tmp = Join-Path $StateDir (".pubkey-" + [guid]::NewGuid().ToString("N") + ".tmp")
    try {
        [System.IO.File]::WriteAllText($tmp, $PublicKey.Trim() + "`n", $Utf8NoBom)
        return (Invoke-SshKeygenFingerprint -Path $tmp)
    } catch {
        return ""
    } finally {
        if (Test-Path -LiteralPath $tmp -PathType Leaf) { Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue }
    }
}

function Get-SshKeyBlob {
    # Second column of an OpenSSH public key line ('' when absent). Same blob <=> same fingerprint.
    param([string]$PublicKey)
    if ([string]::IsNullOrWhiteSpace($PublicKey)) { return "" }
    $parts = @($PublicKey.Trim() -split '\s+')
    if ($parts.Count -lt 2) { return "" }
    return [string]$parts[1]
}

function Test-Base64Text {
    # Structural base64 check (alphabet, padding, length % 4) without [Convert]::FromBase64String (AMSI, see A1).
    param([string]$Text)
    if ([string]::IsNullOrEmpty($Text)) { return $false }
    if (($Text.Length % 4) -ne 0) { return $false }
    return ($Text -match '^[A-Za-z0-9+/]+={0,2}$')
}

function Get-HubCommandBases {
    # Spec 3.9 (m-14): LAN base only when the hub has a non-loopback lan; Tailscale base when it has tailscale / tailscaleIp.
    param($HubResult)
    $lanBase = $null
    $tsBase = $null
    $hub = $HubResult.Hub
    if ($null -ne $hub) {
        $lan = ([string]$hub.LanIp).Trim()
        if (-not [string]::IsNullOrWhiteSpace($lan)) {
            $ip = $null
            $isLoop = ($lan -ieq "localhost")
            if ([System.Net.IPAddress]::TryParse($lan, [ref]$ip)) { $isLoop = $isLoop -or [System.Net.IPAddress]::IsLoopback($ip) }
            if (-not $isLoop) {
                $lanBase = "http://" + (ConvertTo-HostHeaderName $lan) + ":$Port"
            }
        }
        $tsName = ([string]$hub.TailscaleHost).Trim()
        $tsIp = ([string]$hub.TailscaleIp).Trim()
        if (-not [string]::IsNullOrWhiteSpace($tsName)) {
            $tsBase = "http://" + (ConvertTo-HostHeaderName $tsName) + ":$Port"
        } elseif (-not [string]::IsNullOrWhiteSpace($tsIp)) {
            $tsBase = "http://" + (ConvertTo-HostHeaderName $tsIp) + ":$Port"
        }
    }
    return @{ Lan = $lanBase; Tailscale = $tsBase }
}

function New-BootstrapCommandSet {
    param([string]$Base, [string]$Plain)
    if ([string]::IsNullOrWhiteSpace($Base)) { return $null }
    return [ordered]@{
        windows = "irm `"$Base/download/setup-windows.ps1?t=$Plain`" | iex"
        linux = "curl -fsSL `"$Base/download/setup-linux.sh?t=$Plain`" | bash"
    }
}

function Test-HostIdExists {
    param($HostsMap, [string]$HostId)
    if ([string]::IsNullOrWhiteSpace($HostId) -or $null -eq $HostsMap) { return $false }
    foreach ($k in @($HostsMap.Keys)) {
        if ([string]::Equals([string]$k, $HostId, [System.StringComparison]::OrdinalIgnoreCase)) { return $true }
    }
    return $false
}

function Remove-HostMessageToken {
    # Spec 1.5 / AC-41: drop the removed host's message token (state/msg-tokens.json, dashboard/lib/Messages.psm1).
    # mn-8: returns "removed" | "none" (no token) | "failed" (msg-tokens.json unreadable / not saved) for the response.
    param([Parameter(Mandatory = $true)][string]$HostId)
    try {
        if ([bool](Remove-MessageTokenForHost -HostId $HostId)) { return "removed" }
        return "none"
    } catch {
        Write-DashboardLog "WARN: failed to remove message token for '$HostId': $($_.Exception.Message)"
        return "failed"
    }
}

function ConvertTo-ApiIsoStamp {
    # mn-4: pwsh 7 reads ISO strings back as DateTime; return "yyyy-MM-ddTHH:mm:ssZ" (unparsable values unchanged).
    param($Value)
    if ($null -eq $Value) { return "" }
    $dto = ConvertTo-UtcDateTimeOffset -Value $Value
    if ($null -eq $dto) { return [string]$Value }
    return (Format-UtcStamp -Value $dto)
}

function Get-MessageHubInfo {
    # Spec 5.6: hub fields written to the peer's hub-link.json and the base URL of the manual login command.
    param($HubResult)
    $hub = $HubResult.Hub
    $hubLan = ""
    $hubTs = ""
    if ($null -ne $hub) {
        $hubLan = ([string]$hub.LanIp).Trim()
        $hubTs = ([string]$hub.TailscaleHost).Trim()
        if ([string]::IsNullOrWhiteSpace($hubTs)) { $hubTs = ([string]$hub.TailscaleIp).Trim() }
    }
    $bases = Get-HubCommandBases -HubResult $HubResult
    $baseUrl = if (-not [string]::IsNullOrWhiteSpace($bases.Lan)) { $bases.Lan } elseif (-not [string]::IsNullOrWhiteSpace($bases.Tailscale)) { $bases.Tailscale } else { "http://" + (Get-NetworkInfo -HubResult $HubResult).LanIp + ":$Port" }
    return @{ HubId = [string]$HubResult.HubId; HubLan = $hubLan; HubTailscale = $hubTs; Port = $Port; BaseUrl = $baseUrl }
}

function Invoke-HostMessageTokenIssue {
    # Spec 5.6: issue + deliver for a host entry of hosts.json. Never throws; failures come back as msgTokenDelivered:false.
    param([string]$HostId, $HostEntry, $HubResult)
    try {
        $plat = ([string](Get-PropVal -Obj $HostEntry -Name "platform" -Default "linux")).Trim().ToLowerInvariant()
        $bp = [string](Get-PropVal -Obj $HostEntry -Name "bridgePath" -Default "")
        return (Invoke-MessageTokenIssue -HostId $HostId -Platform $plat -BridgePath $bp -Hub (Get-MessageHubInfo -HubResult $HubResult))
    } catch {
        Write-DashboardLog "WARN: message token issue for '$HostId' failed: $($_.Exception.Message)"
        return [ordered]@{ msgTokenDelivered = $false; error = "msg_token_issue_failed" }
    }
}

function Close-ClientGracefully {
    # A2 RST fix: closing a socket with unread request bytes makes Windows send RST, and the client loses the response
    # (early 401/403/413 replies before the body is read). Send FIN first, then drain what the client still sends
    # (capped at 2 MiB / ~1 s), then close.
    param([System.Net.Sockets.TcpClient]$Client)
    if ($null -eq $Client) { return }
    try {
        $sock = $Client.Client
        if ($null -ne $sock -and $sock.Connected) {
            try { $sock.Shutdown([System.Net.Sockets.SocketShutdown]::Send) } catch { }
            $sock.ReceiveTimeout = 1000
            $buf = New-Object byte[] 65536
            $total = 0
            $sw = [System.Diagnostics.Stopwatch]::StartNew()
            while ($total -lt 2097152 -and $sw.ElapsedMilliseconds -lt 2000) {
                $n = $sock.Receive($buf)
                if ($n -le 0) { break }
                $total += $n
            }
        }
    } catch { }
}

function Convert-HostObjectToOrdered {
    param(
        [Parameter(Mandatory = $true)]$HostObj,
        [Parameter(Mandatory = $true)][string]$HostId
    )
    $out = [ordered]@{}
    if ($HostObj -is [System.Collections.IDictionary]) {
        foreach ($k in $HostObj.Keys) {
            $out[[string]$k] = $HostObj[$k]
        }
    } else {
        foreach ($p in $HostObj.PSObject.Properties) {
            $pName = [string]$p.Name
            $pVal = $p.Value
            if ($pName -eq "engines") {
                $engArr = @()
                foreach ($e in @($pVal)) {
                    if (-not [string]::IsNullOrWhiteSpace([string]$e)) {
                        $engArr += [string]$e
                    }
                }
                $out["engines"] = @($engArr)
            } else {
                $out[$pName] = $pVal
            }
        }
    }
    if ($out.Contains("engines")) {
        $engClean = @()
        foreach ($e in @($out["engines"])) {
            if (-not [string]::IsNullOrWhiteSpace([string]$e)) {
                $engClean += [string]$e
            }
        }
        $out["engines"] = @($engClean)
    }
    return $out
}

function Read-HostsMapOrdered {
    $map = [ordered]@{}
    $cfg = Read-HostsConfig
    $hostsObj = Get-PropVal -Obj $cfg -Name "hosts" -Default $null
    if ($null -eq $hostsObj) { return $map }
    if ($hostsObj -is [System.Collections.IDictionary]) {
        foreach ($k in $hostsObj.Keys) {
            $kid = [string]$k
            $map[$kid] = Convert-HostObjectToOrdered -HostObj $hostsObj[$k] -HostId $kid
        }
    } else {
        foreach ($p in $hostsObj.PSObject.Properties) {
            $kid = [string]$p.Name
            $map[$kid] = Convert-HostObjectToOrdered -HostObj $p.Value -HostId $kid
        }
    }
    return $map
}

function Save-HostsMapOrdered {
    param([Parameter(Mandatory = $true)][System.Collections.Specialized.OrderedDictionary]$HostsMap)
    if (-not (Test-Path -LiteralPath $ConfigDir -PathType Container)) {
        New-Item -ItemType Directory -Path $ConfigDir -Force | Out-Null
    }
    $rootObj = [ordered]@{
        hosts = $HostsMap
    }
    $json = ConvertTo-Json -InputObject $rootObj -Depth 8
    $tmpPath = Join-Path $ConfigDir (".hosts-" + [guid]::NewGuid().ToString("N") + ".tmp")
    [System.IO.File]::WriteAllText($tmpPath, $json + "`r`n", $Utf8NoBom)
    if (Test-Path -LiteralPath $HostsFile -PathType Leaf) {
        Remove-Item -LiteralPath $HostsFile -Force
    }
    Move-Item -LiteralPath $tmpPath -Destination $HostsFile -Force
}

function Get-SuggestedHostId {
    param(
        [string]$Hostname = "",
        [string]$Platform = "linux"
    )
    $plat = if ([string]::IsNullOrWhiteSpace($Platform)) { "linux" } else { $Platform.Trim().ToLowerInvariant() }
    if ($plat -ne "linux" -and $plat -ne "windows") { $plat = "linux" }
    $raw = if ($null -eq $Hostname) { "" } else { $Hostname.Trim().ToLowerInvariant() }
    $s = $raw -replace '[^a-z0-9-]+', '-'
    $s = $s -replace '-{2,}', '-'
    $s = $s.Trim('-')
    if ($s.Length -gt 32) {
        $s = $s.Substring(0, 32).Trim('-')
    }
    if ($s.Length -lt 2) {
        return "$plat-pc"
    }
    return $s
}

function Convert-PendingItemToOrdered {
    param($Item)
    $out = [ordered]@{}
    if ($Item -is [System.Collections.IDictionary]) {
        foreach ($k in $Item.Keys) {
            $out[[string]$k] = $Item[$k]
        }
    } elseif ($null -ne $Item) {
        foreach ($p in $Item.PSObject.Properties) {
            $out[[string]$p.Name] = $p.Value
        }
    }
    return $out
}

function Read-PendingHostsList {
    if (-not (Test-Path -LiteralPath $PendingHostsFile -PathType Leaf)) {
        return @()
    }
    try {
        $raw = [System.IO.File]::ReadAllText($PendingHostsFile, $Utf8NoBom)
        if ([string]::IsNullOrWhiteSpace($raw)) { return @() }
        $parsed = $raw | ConvertFrom-Json
        $pendingProp = Get-PropVal -Obj $parsed -Name "pending" -Default $null
        if ($null -eq $pendingProp) { return @() }
        $list = New-Object System.Collections.Generic.List[object]
        foreach ($it in @($pendingProp)) {
            if ($null -ne $it) {
                $list.Add((Convert-PendingItemToOrdered -Item $it))
            }
        }
        return $list.ToArray()
    } catch {
        Write-DashboardLog "Failed to parse pending-hosts.json: $($_.Exception.Message)"
        return @()
    }
}

function Save-PendingHostsList {
    param([object[]]$Items = @())
    if (-not (Test-Path -LiteralPath $StateDir -PathType Container)) {
        New-Item -ItemType Directory -Path $StateDir -Force | Out-Null
    }
    $clean = New-Object System.Collections.Generic.List[object]
    if ($null -ne $Items) {
        foreach ($it in @($Items)) {
            if ($null -ne $it) {
                $clean.Add((Convert-PendingItemToOrdered -Item $it))
            }
        }
    }
    $rootObj = [ordered]@{
        pending = @($clean.ToArray())
    }
    $json = ConvertTo-Json -InputObject $rootObj -Depth 8
    # Spec 3.1 (m-10): temp file in the same folder, then File.Replace / File.Move.
    Save-TextFileAtomic -Path $PendingHostsFile -Text ($json + "`r`n") -TempPrefix ".pending-hosts-"
}

function Get-PendingHostsForResponse {
    param([bool]$Authorized = $false)
    $rawItems = @(Read-PendingHostsList)
    $out = New-Object System.Collections.Generic.List[object]
    foreach ($it in $rawItems) {
        $pub = [string](Get-PropVal -Obj $it -Name "publicKey" -Default "")
        $hasKey = (-not [string]::IsNullOrWhiteSpace($pub))
        $hasKeyProp = Get-PropVal -Obj $it -Name "hasPubKey" -Default $null
        if ($null -ne $hasKeyProp) { $hasKey = [bool]$hasKeyProp }
        $out.Add([ordered]@{
            pendingId = [string](Get-PropVal -Obj $it -Name "pendingId" -Default "")
            suggestedId = [string](Get-PropVal -Obj $it -Name "suggestedId" -Default "")
            platform = [string](Get-PropVal -Obj $it -Name "platform" -Default "linux")
            hostname = [string](Get-PropVal -Obj $it -Name "hostname" -Default "")
            user = [string](Get-PropVal -Obj $it -Name "user" -Default "")
            lan = [string](Get-PropVal -Obj $it -Name "lan" -Default "")
            tailscale = [string](Get-PropVal -Obj $it -Name "tailscale" -Default "")
            mac = [string](Get-PropVal -Obj $it -Name "mac" -Default "")
            os = [string](Get-PropVal -Obj $it -Name "os" -Default "")
            publicKey = if ($Authorized) { $pub } else { "" }
            hasPubKey = $hasKey
            sourceIp = [string](Get-PropVal -Obj $it -Name "sourceIp" -Default "")
            receivedAt = (ConvertTo-ApiIsoStamp -Value (Get-PropVal -Obj $it -Name "receivedAt" -Default ""))
            # Spec 3.7 / 3.8 / 3.10 (M-4): data for the approval card (fingerprints are not secret).
            tokenId = [string](Get-PropVal -Obj $it -Name "tokenId" -Default "")
            fingerprint = [string](Get-PropVal -Obj $it -Name "fingerprint" -Default "")
            duplicateOf = @(Get-PropVal -Obj $it -Name "duplicateOf" -Default @())
            requestedHostId = [string](Get-PropVal -Obj $it -Name "requestedHostId" -Default "")
            updateOf = Get-PropVal -Obj $it -Name "updateOf" -Default $null
            existingFingerprint = Get-PropVal -Obj $it -Name "existingFingerprint" -Default $null
        })
    }
    return $out.ToArray()
}

function Get-NetworkInfo {
    param($HubResult = $null)
    $lanIp = "127.0.0.1"
    $tsHost = if (-not [string]::IsNullOrWhiteSpace($env:COMPUTERNAME)) { $env:COMPUTERNAME.ToLowerInvariant() } else { "localhost" }
    if ($null -eq $HubResult) { $HubResult = Get-ServerHubHost }
    $hub = $HubResult.Hub
    if ($null -ne $hub) {
        $lanVal = [string]$hub.LanIp
        $tsVal = [string]$hub.TailscaleHost
        if (-not [string]::IsNullOrWhiteSpace($lanVal)) { $lanIp = $lanVal.Trim() }
        if (-not [string]::IsNullOrWhiteSpace($tsVal)) { $tsHost = $tsVal.Trim() }
    }
    return @{
        LanIp = $lanIp
        TailscaleHost = $tsHost
        LanUrl = "http://${lanIp}:${Port}/"
        TailscaleUrl = "http://${tsHost}:${Port}/"
    }
}

function Test-AllowedClientIP {
    param([System.Net.IPAddress]$Address)
    if ($null -eq $Address) { return $false }
    if ($Address.IsIPv4MappedToIPv6) {
        $Address = $Address.MapToIPv4()
    }
    if ([System.Net.IPAddress]::IsLoopback($Address)) { return $true }
    if ($Address.AddressFamily -eq [System.Net.Sockets.AddressFamily]::InterNetwork) {
        $b = $Address.GetAddressBytes()
        # 10.0.0.0/8
        if ($b[0] -eq 10) { return $true }
        # 172.16.0.0/12
        if ($b[0] -eq 172 -and $b[1] -ge 16 -and $b[1] -le 31) { return $true }
        # 192.168.0.0/16
        if ($b[0] -eq 192 -and $b[1] -eq 168) { return $true }
        # 169.254.0.0/16 (link-local)
        if ($b[0] -eq 169 -and $b[1] -eq 254) { return $true }
        # 100.64.0.0/10 (Tailscale CGNAT)
        if ($b[0] -eq 100 -and $b[1] -ge 64 -and $b[1] -le 127) { return $true }
    } elseif ($Address.AddressFamily -eq [System.Net.Sockets.AddressFamily]::InterNetworkV6) {
        $b = $Address.GetAddressBytes()
        # Unique local fc00::/7 or link-local fe80::/10
        if (($b[0] -band 0xFE) -eq 0xFC) { return $true }
        if ($b[0] -eq 0xFE -and ($b[1] -band 0xC0) -eq 0x80) { return $true }
    }
    return $false
}

function Test-IsLocalhost {
    param([System.Net.IPAddress]$RemoteIp)
    if ($null -eq $RemoteIp) { return $false }
    if ($RemoteIp.IsIPv4MappedToIPv6) {
        $RemoteIp = $RemoteIp.MapToIPv4()
    }
    return [System.Net.IPAddress]::IsLoopback($RemoteIp)
}

function Test-IsTailscaleClient {
    # True when the peer address belongs to Tailscale (100.64.0.0/10 or fd7a:115c:a1e0::/48). That path is encrypted
    # by WireGuard, unlike plain HTTP over the LAN.
    param([System.Net.IPAddress]$RemoteIp)
    if ($null -eq $RemoteIp) { return $false }
    if ($RemoteIp.IsIPv4MappedToIPv6) {
        $RemoteIp = $RemoteIp.MapToIPv4()
    }
    $b = $RemoteIp.GetAddressBytes()
    if ($RemoteIp.AddressFamily -eq [System.Net.Sockets.AddressFamily]::InterNetwork) {
        return ($b[0] -eq 100 -and $b[1] -ge 64 -and $b[1] -le 127)
    }
    return ($b[0] -eq 0xFD -and $b[1] -eq 0x7A -and $b[2] -eq 0x11 -and $b[3] -eq 0x5C -and $b[4] -eq 0xA1 -and $b[5] -eq 0xE0)
}

function Test-Authorized {
    # Spec 4.2-3/4: management token only via header. No implicit loopback auth, no ?token= query.
    param(
        [hashtable]$Headers
    )
    $candidate = ""
    if ($null -ne $Headers -and $Headers.ContainsKey("x-meshdeck-token")) {
        $candidate = [string]$Headers["x-meshdeck-token"]
    } elseif ($null -ne $Headers -and $Headers.ContainsKey("x-bridge-token")) {
        # MIGRATION(legacy-token-header): accept the old X-Bridge-Token header until every client sends X-MeshDeck-Token.
        $candidate = [string]$Headers["x-bridge-token"]
    }
    return (Test-TokenEqual -Candidate $candidate.Trim() -Expected $Token)
}

function Get-TailscaleSelfDnsName {
    # Spec 4.1-3 (m-3): this machine's MagicDNS name (Self.DNSName without the trailing dot). '' when unavailable.
    try {
        $tsCmd = Get-Command tailscale -ErrorAction SilentlyContinue
        if ($null -eq $tsCmd -or [string]::IsNullOrWhiteSpace($tsCmd.Source)) { return "" }
        $res = Invoke-ExternalSync -FilePath $tsCmd.Source -Arguments "status --json" -TimeoutMs 5000
        if ($res.ExitCode -ne 0) { return "" }
        $jsonText = [string]$res.Stdout
        if ([string]::IsNullOrWhiteSpace($jsonText)) { return "" }
        $obj = $jsonText | ConvertFrom-Json
        $self = Get-PropVal -Obj $obj -Name "Self" -Default $null
        $dns = [string](Get-PropVal -Obj $self -Name "DNSName" -Default "")
        return $dns.Trim().TrimEnd('.').ToLowerInvariant()
    } catch {
        return ""
    }
}

$script:InterfaceAddrCache = @()
$script:InterfaceAddrCacheAt = [DateTime]::MinValue

function Get-LocalInterfaceHostNames {
    # Spec 4.1-4: addresses of this machine's active interfaces (IPv6 in [addr] form). Cached for 60 s.
    $now = [DateTime]::UtcNow
    if (($now - $script:InterfaceAddrCacheAt).TotalSeconds -lt 60) {
        return $script:InterfaceAddrCache
    }
    $names = New-Object System.Collections.Generic.List[string]
    try {
        foreach ($nic in [System.Net.NetworkInformation.NetworkInterface]::GetAllNetworkInterfaces()) {
            if ($nic.OperationalStatus -ne [System.Net.NetworkInformation.OperationalStatus]::Up) { continue }
            foreach ($ua in $nic.GetIPProperties().UnicastAddresses) {
                $addr = $ua.Address
                if ($addr.AddressFamily -eq [System.Net.Sockets.AddressFamily]::InterNetwork) {
                    $names.Add($addr.ToString().ToLowerInvariant())
                } elseif ($addr.AddressFamily -eq [System.Net.Sockets.AddressFamily]::InterNetworkV6) {
                    $s = $addr.ToString()
                    $pct = $s.IndexOf('%')
                    if ($pct -ge 0) { $s = $s.Substring(0, $pct) }
                    $names.Add("[" + $s.ToLowerInvariant() + "]")
                }
            }
        }
    } catch { }
    $script:InterfaceAddrCache = $names.ToArray()
    $script:InterfaceAddrCacheAt = $now
    return $script:InterfaceAddrCache
}

function ConvertTo-HostHeaderName {
    # Normalizes a host name / IP literal to the form compared against the Host header name.
    param([string]$Value)
    if ([string]::IsNullOrWhiteSpace($Value)) { return "" }
    $v = $Value.Trim().ToLowerInvariant()
    if ($v.StartsWith("[")) { return $v }
    $ip = $null
    if ($v.Contains(":") -and [System.Net.IPAddress]::TryParse($v, [ref]$ip)) {
        return "[" + $v + "]"
    }
    return $v
}

function Get-AllowedHostNames {
    # Spec 4.1: rebuilt per request so hosts.json edits apply immediately.
    param($HubResult = $null)
    $set = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::OrdinalIgnoreCase)
    foreach ($n in @("127.0.0.1", "localhost", "[::1]")) { [void]$set.Add($n) }
    if ($null -eq $HubResult) { $HubResult = Get-ServerHubHost }
    $hub = $HubResult.Hub
    if ($null -ne $hub) {
        foreach ($n in @([string]$hub.LanIp, [string]$hub.TailscaleIp, [string]$hub.TailscaleHost)) {
            $norm = ConvertTo-HostHeaderName $n
            if (-not [string]::IsNullOrWhiteSpace($norm)) { [void]$set.Add($norm) }
        }
    }
    if (-not [string]::IsNullOrWhiteSpace($script:TailscaleDnsName)) {
        [void]$set.Add($script:TailscaleDnsName)
    }
    foreach ($n in @(Get-LocalInterfaceHostNames)) { [void]$set.Add($n) }
    if (-not [string]::IsNullOrWhiteSpace($env:COMPUTERNAME)) {
        [void]$set.Add($env:COMPUTERNAME.ToLowerInvariant())
    }
    return $set
}

function Split-HostHeader {
    # Returns @{ Ok; Name; Port } (Port = -1 when absent). Name is lower-case; IPv6 keeps brackets.
    param([string]$HostHeader)
    $h = $HostHeader.Trim()
    $m = [regex]::Match($h, '^(\[[0-9A-Fa-f:.]+\])(?::(\d{1,5}))?$')
    if (-not $m.Success) {
        $m = [regex]::Match($h, '^([A-Za-z0-9._\-]+)(?::(\d{1,5}))?$')
    }
    if (-not $m.Success) { return @{ Ok = $false; Name = ""; Port = -1 } }
    $p = -1
    if ($m.Groups[2].Success) { $p = [int]$m.Groups[2].Value }
    return @{ Ok = $true; Name = $m.Groups[1].Value.ToLowerInvariant(); Port = $p }
}

function Test-AllowedHostHeader {
    param([string]$HostHeader, $HubResult = $null)
    if ([string]::IsNullOrWhiteSpace($HostHeader)) { return $false }
    $parts = Split-HostHeader $HostHeader
    if (-not $parts.Ok) { return $false }
    if ($parts.Port -ge 0) {
        if ($parts.Port -ne $Port) { return $false }
    } elseif ($Port -ne 80) {
        return $false
    }
    $allowed = Get-AllowedHostNames -HubResult $HubResult
    return $allowed.Contains($parts.Name)
}

function Test-TokenDisclosureAllowed {
    # Spec 4.3: /api/status.token only when all four conditions hold.
    param([System.Net.IPAddress]$RemoteIp, [hashtable]$Headers)
    if (-not (Test-IsLocalhost $RemoteIp)) { return $false }
    $hostHeader = if ($Headers.ContainsKey("host")) { ([string]$Headers["host"]).Trim() } else { "" }
    $parts = Split-HostHeader $hostHeader
    if (-not $parts.Ok) { return $false }
    if (@("127.0.0.1", "localhost", "[::1]") -notcontains $parts.Name) { return $false }
    if ($Headers.ContainsKey("origin")) {
        $origin = ([string]$Headers["origin"]).Trim()
        if (-not [string]::Equals($origin, "http://$hostHeader", [System.StringComparison]::OrdinalIgnoreCase)) { return $false }
    }
    if ($Headers.ContainsKey("sec-fetch-site")) {
        $sfs = ([string]$Headers["sec-fetch-site"]).Trim()
        if (-not [string]::Equals($sfs, "same-origin", [System.StringComparison]::OrdinalIgnoreCase)) { return $false }
    }
    return $true
}

# Spec 4.5: route table (method per known path). Paths not listed -> 404; listed path with another method -> 405.
$script:RouteMethods = @{
    "/api/health" = @("GET")
    "/favicon.ico" = @("GET")
    "/" = @("GET")
    "/index.html" = @("GET")
    "/api/status" = @("GET")
    "/download/bridge-setup.zip" = @("GET")
    "/download/hub.pub" = @("GET")
    "/download/setup-windows.ps1" = @("GET")
    "/download/setup-linux.sh" = @("GET")
    "/api/enroll" = @("POST")
    "/api/pending/approve" = @("POST")
    "/api/pending/dismiss" = @("POST")
    "/api/peer-key" = @("POST")
    "/api/hosts/add" = @("POST")
    "/api/hosts/remove" = @("POST")
    "/api/refresh-quota" = @("POST")
    "/api/hosts/probe" = @("POST")
    "/api/hosts/wake" = @("POST")
    "/api/hosts/ide" = @("POST")
    "/api/hosts/gui" = @("POST")
    "/api/hosts/rustdesk-password/setup" = @("POST")
    "/api/hosts/rustdesk-password/reveal" = @("POST")
    "/api/hosts/ssh" = @("POST")
    "/api/runs/start" = @("POST")
    "/api/enroll-tokens" = @("GET", "POST")
    "/api/enroll-tokens/revoke" = @("POST")
    "/api/messages" = @("GET", "POST")
    "/api/hosts/msg-token" = @("POST")
}

function Get-RouteAllowedMethods {
    # Returns the allowed methods for a known path, or $null for an unknown path.
    param([string]$Path)
    if ($script:RouteMethods.ContainsKey($Path)) { return $script:RouteMethods[$Path] }
    if ($Path -match '^/api/runs/[^/]+$') { return @("GET") }
    return $null
}

function Test-JsonContentType {
    param([hashtable]$Headers)
    if (-not $Headers.ContainsKey("content-type")) { return $false }
    $ct = ([string]$Headers["content-type"]).Trim()
    return $ct.StartsWith("application/json", [System.StringComparison]::OrdinalIgnoreCase)
}

function Test-OriginAllowed {
    # Spec 4.2-1: Origin absent -> allowed (CLI). Present -> must equal http://<Host header>. "null" is rejected.
    param([hashtable]$Headers)
    if (-not $Headers.ContainsKey("origin")) { return $true }
    $origin = ([string]$Headers["origin"]).Trim()
    $hostHeader = if ($Headers.ContainsKey("host")) { ([string]$Headers["host"]).Trim() } else { "" }
    if ([string]::IsNullOrWhiteSpace($hostHeader)) { return $false }
    return [string]::Equals($origin, "http://$hostHeader", [System.StringComparison]::OrdinalIgnoreCase)
}

function New-ErrorBody {
    # Spec 4.6: {"ok":false,"error":"<code>","message":"<human text>"}
    param([string]$Code, [string]$Message = "")
    $o = [ordered]@{ ok = $false; error = $Code }
    if (-not [string]::IsNullOrWhiteSpace($Message)) { $o["message"] = $Message }
    return $o
}

function Test-TcpPortFast {
    param(
        [string]$HostAddress,
        [int]$TargetPort = 22,
        [int]$TimeoutMs = 400
    )
    if ([string]::IsNullOrWhiteSpace($HostAddress)) { return $false }
    $tc = $null
    try {
        $tc = New-Object System.Net.Sockets.TcpClient
        $ar = $tc.BeginConnect($HostAddress, $TargetPort, $null, $null)
        if (-not $ar.AsyncWaitHandle.WaitOne($TimeoutMs, $false)) {
            return $false
        }
        $tc.EndConnect($ar)
        return $true
    } catch {
        return $false
    } finally {
        if ($null -ne $tc) {
            try { $tc.Close() } catch { }
            try { $tc.Dispose() } catch { }
        }
    }
}

function Measure-TcpPortProbe {
    param(
        [string]$HostAddress,
        [int]$TargetPort = 22,
        [int]$TimeoutMs = 800
    )
    if ([string]::IsNullOrWhiteSpace($HostAddress)) {
        return @{ reachable = $false; ms = $null }
    }
    $tc = $null
    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    try {
        $tc = New-Object System.Net.Sockets.TcpClient
        $ar = $tc.BeginConnect($HostAddress, $TargetPort, $null, $null)
        if (-not $ar.AsyncWaitHandle.WaitOne($TimeoutMs, $false)) {
            $sw.Stop()
            return @{ reachable = $false; ms = $null }
        }
        $tc.EndConnect($ar)
        $sw.Stop()
        return @{ reachable = $true; ms = [int]$sw.ElapsedMilliseconds }
    } catch {
        $sw.Stop()
        return @{ reachable = $false; ms = $null }
    } finally {
        if ($null -ne $tc) {
            try { $tc.Close() } catch { }
            try { $tc.Dispose() } catch { }
        }
    }
}

function Read-TextFileCapped {
    param(
        [string]$Path,
        [int]$MaxBytes = 131072
    )
    if ([string]::IsNullOrWhiteSpace($Path) -or -not (Test-Path -LiteralPath $Path -PathType Leaf)) {
        return @{
            text = ""
            truncated = $false
            exists = $false
        }
    }
    $fs = [System.IO.File]::Open($Path, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]::ReadWrite)
    try {
        $toRead = $MaxBytes + 1
        $buf = New-Object byte[] $toRead
        $totalRead = 0
        while ($totalRead -lt $toRead) {
            $n = $fs.Read($buf, $totalRead, $toRead - $totalRead)
            if ($n -le 0) { break }
            $totalRead += $n
        }
        $truncated = ($totalRead -gt $MaxBytes)
        $actualLen = if ($truncated) { $MaxBytes } else { $totalRead }
        $text = ""
        if ($actualLen -gt 0) {
            $offset = 0
            if ($actualLen -ge 3 -and $buf[0] -eq 0xEF -and $buf[1] -eq 0xBB -and $buf[2] -eq 0xBF) {
                $offset = 3
            }
            $text = [System.Text.Encoding]::UTF8.GetString($buf, $offset, $actualLen - $offset)
        }
        return @{
            text = $text
            truncated = $truncated
            exists = $true
        }
    } finally {
        $fs.Dispose()
    }
}

function Invoke-PowerShellSync {
    param(
        [Parameter(Mandatory = $true)][string]$Arguments,
        [int]$TimeoutMs = 15000
    )
    return (Invoke-ExternalSync -FilePath "powershell.exe" -Arguments $Arguments -TimeoutMs $TimeoutMs)
}

function Invoke-ExternalSync {
    param(
        [Parameter(Mandatory = $true)][string]$FilePath,
        [Parameter(Mandatory = $true)][string]$Arguments,
        [int]$TimeoutMs = 15000
    )
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $FilePath
    $psi.Arguments = $Arguments
    $psi.UseShellExecute = $false
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.StandardOutputEncoding = [System.Text.Encoding]::UTF8
    $psi.StandardErrorEncoding = [System.Text.Encoding]::UTF8
    $psi.CreateNoWindow = $true

    $proc = New-Object System.Diagnostics.Process
    $proc.StartInfo = $psi
    try {
        [void]$proc.Start()
        $outTask = $proc.StandardOutput.ReadToEndAsync()
        $errTask = $proc.StandardError.ReadToEndAsync()
        $finished = $proc.WaitForExit($TimeoutMs)
        if (-not $finished) {
            try { $proc.Kill() } catch { }
            return @{
                ExitCode = 124
                Stdout = ""
                Stderr = "command timed out after ${TimeoutMs}ms"
                TimedOut = $true
            }
        }
        $proc.WaitForExit()
        return @{
            ExitCode = $proc.ExitCode
            Stdout = $outTask.GetAwaiter().GetResult()
            Stderr = $errTask.GetAwaiter().GetResult()
            TimedOut = $false
        }
    } finally {
        $proc.Dispose()
    }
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
        409 { return "Conflict" }
        411 { return "Length Required" }
        413 { return "Payload Too Large" }
        415 { return "Unsupported Media Type" }
        421 { return "Misdirected Request" }
        429 { return "Too Many Requests" }
        500 { return "Internal Server Error" }
        502 { return "Bad Gateway" }
        default { return "" }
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
    if (-not [string]::IsNullOrEmpty($ContentType)) {
        [void]$sb.Append("Content-Type: $ContentType`r`n")
    }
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
        $Data,
        # Spec 5.3 (m-15): message responses use -Depth 12; everything else keeps 8.
        [int]$Depth = 8
    )
    $json = ConvertTo-Json -InputObject $Data -Depth $Depth
    $bytes = $Utf8NoBom.GetBytes($json)
    Send-HttpResponse -Stream $Stream -StatusCode $StatusCode -ContentType "application/json; charset=utf-8" -BodyBytes $bytes
}

function Send-FileResponse {
    param(
        [System.IO.Stream]$Stream,
        [string]$FilePath,
        [string]$ContentType,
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
    try {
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
        if ($ms.Length -eq 0 -or $matched -ne 4) { return $null }
        $headerText = [System.Text.Encoding]::ASCII.GetString($ms.ToArray())
    } finally {
        $ms.Dispose()
    }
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
        try {
            if ($idx -ge 0) {
                $k = [System.Uri]::UnescapeDataString($pair.Substring(0, $idx).Replace('+', ' '))
                $v = [System.Uri]::UnescapeDataString($pair.Substring($idx + 1).Replace('+', ' '))
            } else {
                $k = [System.Uri]::UnescapeDataString($pair.Replace('+', ' '))
                $v = ""
            }
            $map[$k] = $v
        } catch {
            # Ignore malformed query token
        }
    }
    return $map
}

function Read-ExactBodyBytes {
    param(
        [System.IO.Stream]$Stream,
        [long]$Length
    )
    if ($Length -le 0) { return [byte[]]@() }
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

function Read-JsonRequestBody {
    param(
        [System.IO.Stream]$Stream,
        [hashtable]$Headers,
        [long]$MaxBytes = 0
    )
    # Spec 4.2-6: Content-Length is checked before the body is read.
    $limit = if ($MaxBytes -gt 0) { $MaxBytes } else { $MaxJsonBodyBytes }
    $cl = [long]0
    if (-not $Headers.ContainsKey("content-length") -or -not [long]::TryParse($Headers["content-length"], [ref]$cl) -or $cl -lt 0) {
        return @{ ok = $false; status = 411; error = "content-length required"; body = $null }
    }
    if ($cl -gt $limit) {
        return @{ ok = $false; status = 413; error = "payload too large"; body = $null }
    }
    $bodyBytes = Read-ExactBodyBytes -Stream $Stream -Length $cl
    $bodyText = $Utf8NoBom.GetString($bodyBytes)
    if ([string]::IsNullOrWhiteSpace($bodyText)) {
        return @{ ok = $false; status = 400; error = "empty json body"; body = $null }
    }
    try {
        $parsed = $bodyText | ConvertFrom-Json
        return @{ ok = $true; status = 200; error = ""; body = $parsed }
    } catch {
        return @{ ok = $false; status = 400; error = "invalid json"; body = $null }
    }
}

function Unprotect-DashboardRustDeskSecret {
    # B2b: pc.ps1 stores RustDesk passwords as "dpapi:<base64>" (Windows DPAPI, CurrentUser, UTF-8) or as plain text.
    # Plain text is returned as-is. A "dpapi:" value that cannot be decrypted (non-Windows, another user, broken data)
    # returns '' so the host is treated as having no stored password; the value itself is never logged.
    param([string]$StoredValue, [string]$HostId = "")
    if ([string]::IsNullOrEmpty($StoredValue) -or -not $StoredValue.StartsWith("dpapi:", [System.StringComparison]::Ordinal)) {
        return $StoredValue
    }
    if ([System.Environment]::OSVersion.Platform -ne [System.PlatformID]::Win32NT) {
        Write-DashboardLog "WARN: RustDesk password for '$HostId' is DPAPI-encrypted and cannot be decrypted on this platform"
        return ""
    }
    try {
        if (-not ("System.Security.Cryptography.ProtectedData" -as [type])) {
            Add-Type -AssemblyName System.Security
        }
        $enc = [Convert]::FromBase64String($StoredValue.Substring(6))
        $bytes = [System.Security.Cryptography.ProtectedData]::Unprotect($enc, $null, [System.Security.Cryptography.DataProtectionScope]::CurrentUser)
        return $Utf8NoBom.GetString($bytes)
    } catch {
        Write-DashboardLog "WARN: failed to decrypt the RustDesk password for '$HostId' (DPAPI): $($_.Exception.GetType().Name)"
        return ""
    }
}

function Read-RustDeskPasswordMap {
    $map = @{}
    if (-not (Test-Path -LiteralPath $RustDeskPasswordsFile -PathType Leaf)) {
        return $map
    }
    try {
        $raw = [System.IO.File]::ReadAllText($RustDeskPasswordsFile, $Utf8NoBom)
        if ([string]::IsNullOrWhiteSpace($raw)) { return $map }
        $parsed = $raw | ConvertFrom-Json
        $pwObj = Get-PropVal -Obj $parsed -Name "passwords" -Default $null
        if ($null -eq $pwObj) { return $map }
        if ($pwObj -is [System.Collections.IDictionary]) {
            foreach ($k in $pwObj.Keys) {
                $hid = ([string]$k).Trim().ToLowerInvariant()
                if ([string]::IsNullOrWhiteSpace($hid)) { continue }
                $v = $pwObj[$k]
                $pw = [string](Get-PropVal -Obj $v -Name "password" -Default "")
                if ([string]::IsNullOrWhiteSpace($pw)) { continue }
                $pw = Unprotect-DashboardRustDeskSecret -StoredValue $pw -HostId $hid
                if ([string]::IsNullOrWhiteSpace($pw)) { continue }
                $upd = Get-PropVal -Obj $v -Name "updatedAt" -Default $null
                $updStr = $null
                if ($null -ne $upd -and -not [string]::IsNullOrWhiteSpace([string]$upd)) {
                    $updStr = [string]$upd
                }
                $prov = [bool](Get-PropVal -Obj $v -Name "provisioned" -Default $false)
                $map[$hid] = @{
                    password = $pw
                    updatedAt = $updStr
                    provisioned = $prov
                }
            }
        } else {
            foreach ($p in $pwObj.PSObject.Properties) {
                $hid = ([string]$p.Name).Trim().ToLowerInvariant()
                if ([string]::IsNullOrWhiteSpace($hid)) { continue }
                $v = $p.Value
                $pw = [string](Get-PropVal -Obj $v -Name "password" -Default "")
                if ([string]::IsNullOrWhiteSpace($pw)) { continue }
                $pw = Unprotect-DashboardRustDeskSecret -StoredValue $pw -HostId $hid
                if ([string]::IsNullOrWhiteSpace($pw)) { continue }
                $upd = Get-PropVal -Obj $v -Name "updatedAt" -Default $null
                $updStr = $null
                if ($null -ne $upd -and -not [string]::IsNullOrWhiteSpace([string]$upd)) {
                    $updStr = [string]$upd
                }
                $prov = [bool](Get-PropVal -Obj $v -Name "provisioned" -Default $false)
                $map[$hid] = @{
                    password = $pw
                    updatedAt = $updStr
                    provisioned = $prov
                }
            }
        }
    } catch {
        Write-DashboardLog "Failed to parse rustdesk-passwords.json: $($_.Exception.Message)"
        return @{}
    }
    return $map
}

function Start-HostPasswordProvisioning {
    # A new peer gets its RustDesk password as part of enrollment (over SSH, in the background: the server handles one
    # request at a time). Output goes to state/gui-pw-<id>.*.log and never contains the password.
    param([Parameter(Mandatory = $true)][string]$HostId)
    if ($HostId -notmatch $HostIdPattern) { return $false }
    if (-not (Test-Path -LiteralPath $PcScriptPath -PathType Leaf)) { return $false }
    try {
        Start-Process -FilePath "powershell.exe" -WindowStyle Hidden -ArgumentList "-NoProfile -ExecutionPolicy Bypass -File `"$PcScriptPath`" gui-pw setup $HostId" -RedirectStandardOutput (Join-Path $StateDir "gui-pw-$HostId.out.log") -RedirectStandardError (Join-Path $StateDir "gui-pw-$HostId.err.log") | Out-Null
        return $true
    } catch {
        Write-DashboardLog "Could not start RustDesk password provisioning for '$HostId': $($_.Exception.Message)"
        return $false
    }
}

$script:RecoveryCache = $null
$script:RecoveryCacheAt = [DateTime]::MinValue

function Get-HubRecoveryMissing {
    # IDs of the unmet conditions for recovering this hub from outside. Cached: the UI polls /api/status.
    param([string]$HubId)
    if ($null -ne $script:RecoveryCache -and ((Get-Date) - $script:RecoveryCacheAt).TotalSeconds -lt 60) { return $script:RecoveryCache }
    $missing = @()
    try {
        $map = Read-RustDeskPasswordMap
        $stored = (-not [string]::IsNullOrWhiteSpace($HubId)) -and $map.ContainsKey($HubId.Trim().ToLowerInvariant())
        $missing = @(Get-HubRecoveryReadiness -PasswordStored $stored -Port $Port | Where-Object { -not $_.ok } | ForEach-Object { [string]$_.id })
    } catch {
        Write-DashboardLog "Recovery readiness check failed: $($_.Exception.Message)"
        $missing = @('check-failed')
    }
    $script:RecoveryCache = [PSCustomObject]@{ items = $missing }
    $script:RecoveryCacheAt = Get-Date
    return $script:RecoveryCache
}

function Get-HostsStatusList {
    param([bool]$Authorized = $false)
    $cfg = Read-HostsConfig
    $hostsObj = Get-PropVal -Obj $cfg -Name "hosts" -Default $null
    $list = New-Object System.Collections.Generic.List[object]
    if ($null -eq $hostsObj) { return @() }
    $hubRes = Get-ServerHubHost -Config $cfg -UseConfig
    $hubId = [string]$hubRes.HubId
    $selfId = Get-ServerSelfHostId -Config $cfg
    $rdPwMap = Read-RustDeskPasswordMap
    foreach ($p in $hostsObj.PSObject.Properties) {
        $id = [string]$p.Name
        $h = $p.Value
        $hostname = [string](Get-PropVal -Obj $h -Name "hostname" -Default $id)
        $user = [string](Get-PropVal -Obj $h -Name "user" -Default "")
        $platformRaw = [string](Get-PropVal -Obj $h -Name "platform" -Default "windows")
        if ([string]::IsNullOrWhiteSpace($platformRaw)) { $platformRaw = "windows" }
        $platform = $platformRaw.Trim().ToLowerInvariant()
        $roleRaw = ([string](Get-PropVal -Obj $h -Name "role" -Default "")).Trim().ToLowerInvariant()
        $isHubEntry = (-not [string]::IsNullOrWhiteSpace($hubId)) -and [string]::Equals($id, $hubId, [System.StringComparison]::OrdinalIgnoreCase)
        $role = if ($isHubEntry -or $roleRaw -eq "hub") { "hub" } else { "peer" }
        $lan = [string](Get-PropVal -Obj $h -Name "lan" -Default "")
        $ts = [string](Get-PropVal -Obj $h -Name "tailscale" -Default "")
        $mac = [string](Get-PropVal -Obj $h -Name "mac" -Default "")
        $os = [string](Get-PropVal -Obj $h -Name "os" -Default "")
        $remoteSshRaw = Get-PropVal -Obj $h -Name "antigravityRemoteSsh" -Default $null
        if ($null -eq $remoteSshRaw) {
            $remoteSsh = ($platform -eq "linux")
        } else {
            $remoteSsh = [bool]$remoteSshRaw
        }
        $enginesRaw = Get-PropVal -Obj $h -Name "engines" -Default @()
        $engines = @()
        foreach ($e in @($enginesRaw)) {
            if (-not [string]::IsNullOrWhiteSpace([string]$e)) {
                $engines += [string]$e
            }
        }
        $isLocalHost = Test-ServerIsSelfHost -HostId $id -Hostname $hostname -SelfHostId $selfId
        $reachable = $false
        if (-not [string]::IsNullOrWhiteSpace($lan)) {
            $reachable = Test-TcpPortFast -HostAddress $lan -TargetPort 22 -TimeoutMs 400
        }
        if (-not $reachable -and -not [string]::IsNullOrWhiteSpace($ts)) {
            $reachable = Test-TcpPortFast -HostAddress $ts -TargetPort 22 -TimeoutMs 400
        }
        $keyPath = Get-KeyFilePath -HostId $id
        $pubKeyUploaded = Test-Path -LiteralPath $keyPath -PathType Leaf
        $pubKeyText = ""
        $regCmd = ""
        if (-not $pubKeyUploaded -and $isHubEntry -and (Test-Path -LiteralPath $HubPubKeyFile -PathType Leaf)) {
            $keyPath = $HubPubKeyFile
            $pubKeyUploaded = $true
        }
        $keyFingerprint = ""
        if ($pubKeyUploaded) {
            if ($Authorized) {
                try { $pubKeyText = ([System.IO.File]::ReadAllText($keyPath, $Utf8NoBom)).Trim() } catch { }
                # MJ-2: the approval card compares the registered key's fingerprint with the new one before overwrite.
                $keyFingerprint = Get-SshKeyFileFingerprint -Path $keyPath
                # mn-2: registerCommand contains a hub-local path (user name); only for authorized callers.
                if ($role -ne "hub") {
                    $regCmd = Get-RegisterCommand -KeyPath $keyPath
                }
            }
        }
        $idLower = $id.Trim().ToLowerInvariant()
        $rdPwConfigured = $false
        $rdPwUpdatedAt = $null
        if ($rdPwMap.ContainsKey($idLower)) {
            $rdEntry = $rdPwMap[$idLower]
            if ($null -ne $rdEntry -and -not [string]::IsNullOrWhiteSpace([string]$rdEntry.password)) {
                $rdPwConfigured = $true
                $rdPwUpdatedAt = $rdEntry.updatedAt
            }
        }
        $list.Add([ordered]@{
            id = $id
            name = $id
            hostname = $hostname
            user = $user
            platform = $platform
            role = $role
            lan = $lan
            tailscale = $ts
            mac = $mac
            os = $os
            antigravityRemoteSsh = $remoteSsh
            engines = @($engines)
            reachable22 = $reachable
            isLocal = $isLocalHost
            pubKeyUploaded = $pubKeyUploaded
            pubKey = $pubKeyText
            fingerprint = $keyFingerprint
            registerCommand = $regCmd
            rustdeskPasswordConfigured = $rdPwConfigured
            rustdeskPasswordUpdatedAt = $rdPwUpdatedAt
        })
    }
    return $list.ToArray()
}

function Get-CapabilitiesSnapshot {
    if (-not (Test-Path -LiteralPath $CapabilitiesFile -PathType Leaf)) {
        return $null
    }
    try {
        $raw = [System.IO.File]::ReadAllText($CapabilitiesFile, $Utf8NoBom)
        if ([string]::IsNullOrWhiteSpace($raw)) { return $null }
        $parsed = $raw | ConvertFrom-Json
        if ($null -eq $parsed) { return $null }
        return $parsed
    } catch {
        Write-DashboardLog "Failed to parse capabilities.json: $($_.Exception.Message)"
        return $null
    }
}

function Get-RecentRunsList {
    param([int]$Limit = 20)
    $list = New-Object System.Collections.Generic.List[object]
    if (-not (Test-Path -LiteralPath $RunsDir -PathType Container)) {
        return @()
    }
    $dirs = @(Get-ChildItem -LiteralPath $RunsDir -Directory -ErrorAction SilentlyContinue | Sort-Object -Property Name -Descending | Select-Object -First $Limit)
    foreach ($d in $dirs) {
        $reqPath = Join-Path $d.FullName "request.json"
        $exitPath = Join-Path $d.FullName "exit.txt"
        $targetHost = "-"
        $engine = "-"
        $timestamp = $d.LastWriteTimeUtc.ToString("yyyy-MM-ddTHH:mm:ssZ")
        $exitCode = $null
        if (Test-Path -LiteralPath $reqPath -PathType Leaf) {
            try {
                $reqRaw = [System.IO.File]::ReadAllText($reqPath, $Utf8NoBom)
                $reqObj = $reqRaw | ConvertFrom-Json
                $hVal = [string](Get-PropVal -Obj $reqObj -Name "host" -Default "")
                if (-not [string]::IsNullOrWhiteSpace($hVal)) { $targetHost = $hVal }
                $eVal = [string](Get-PropVal -Obj $reqObj -Name "engine" -Default "")
                if (-not [string]::IsNullOrWhiteSpace($eVal)) { $engine = $eVal }
                $tsVal = [string](Get-PropVal -Obj $reqObj -Name "createdAt" -Default "")
                if ([string]::IsNullOrWhiteSpace($tsVal)) {
                    $tsVal = [string](Get-PropVal -Obj $reqObj -Name "timestamp" -Default "")
                }
                if (-not [string]::IsNullOrWhiteSpace($tsVal)) { $timestamp = $tsVal }
            } catch { }
        }
        if (Test-Path -LiteralPath $exitPath -PathType Leaf) {
            try {
                $exitRaw = ([System.IO.File]::ReadAllText($exitPath, $Utf8NoBom)).Trim()
                $parsedExit = 0
                if ([int]::TryParse($exitRaw, [ref]$parsedExit)) {
                    $exitCode = $parsedExit
                } else {
                    $exitCode = $exitRaw
                }
            } catch { }
        }
        $list.Add([ordered]@{
            runId = $d.Name
            targetHost = $targetHost
            engine = $engine
            exitCode = $exitCode
            timestamp = $timestamp
        })
    }
    return $list.ToArray()
}

function Get-SanitizedServerUrl {
    param(
        [hashtable]$Headers,
        [string]$FallbackHostPort
    )
    $hostHeader = ""
    if ($null -ne $Headers -and $Headers.ContainsKey("host")) {
        $hostHeader = ([string]$Headers["host"]).Trim()
    }
    if (-not [string]::IsNullOrWhiteSpace($hostHeader) -and $hostHeader -match '^[A-Za-z0-9.\-:\[\]]+$') {
        return "http://$hostHeader"
    }
    return "http://$FallbackHostPort"
}

Move-LegacyKeyFiles
$script:TailscaleDnsName = Get-TailscaleSelfDnsName
$initHub = Get-ServerHubHost
switch ([string]$initHub.Status) {
    "legacy" { Write-DashboardLog "WARN: $($initHub.Message)" }
    "none" { Write-DashboardLog "WARN: $($initHub.Message)" }
    "ambiguous" { Write-DashboardLog "WARN: $($initHub.Message)" }
}

# Spec 3.6 (m-13): rebuild the setup zip once at startup unconditionally (deleted source files cannot be detected by mtime).
try {
    Build-SetupZip -HubResult (Get-ServerHubHost)
} catch {
    Write-DashboardLog "WARN: initial setup zip build failed: $($_.Exception.Message)"
}

$listener = New-Object System.Net.Sockets.TcpListener([System.Net.IPAddress]::Any, $Port)
$listener.Start()
$initNet = Get-NetworkInfo -HubResult $initHub
Write-DashboardLog "MeshDeck Dashboard listening on 0.0.0.0:$Port (LAN=$($initNet.LanUrl), TS=$($initNet.TailscaleUrl), hub=$($initHub.Status):$($initHub.HubId))"

try {
    while ($true) {
        $client = $null
        try {
            $client = $listener.AcceptTcpClient()
            $remoteEp = $client.Client.RemoteEndPoint -as [System.Net.IPEndPoint]
            $remoteIpObj = if ($remoteEp) { $remoteEp.Address } else { $null }
            $remoteIpStr = if ($remoteIpObj) { $remoteIpObj.ToString() } else { "unknown" }

            $client.ReceiveTimeout = 15000
            $client.SendTimeout = 30000
            $stream = $client.GetStream()

            if (-not (Test-AllowedClientIP $remoteIpObj)) {
                Write-DashboardLog "Rejected disallowed client: $remoteIpStr"
                Send-JsonResponse -Stream $stream -StatusCode 403 -Data ([ordered]@{ ok = $false; error = "forbidden" })
                continue
            }

            $req = Read-HttpHeaders -Stream $stream
            if ($null -eq $req) {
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
            $hubRes = Get-ServerHubHost

            # Spec 4.1: Host header allow-list (after the client IP check, before routing; /api/health included).
            $hostHeader = if ($req.Headers.ContainsKey("host")) { ([string]$req.Headers["host"]).Trim() } else { "" }
            if ([string]::IsNullOrWhiteSpace($hostHeader)) {
                Write-DashboardLog "Rejected request without Host header from $remoteIpStr"
                Send-JsonResponse -Stream $stream -StatusCode 400 -Data (New-ErrorBody -Code "host_required" -Message "Host ヘッダーがありません")
                continue
            }
            if (-not (Test-AllowedHostHeader -HostHeader $hostHeader -HubResult $hubRes)) {
                $hostLog = if ($hostHeader.Length -gt 64) { $hostHeader.Substring(0, 64) } else { $hostHeader }
                Write-DashboardLog "Rejected Host '$hostLog' from $remoteIpStr"
                Send-JsonResponse -Stream $stream -StatusCode 421 -Data (New-ErrorBody -Code "host_not_allowed" -Message "許可されていない Host ヘッダーです")
                continue
            }

            # Spec 4.2-5: known path with another method -> 405. Unknown paths fall through to the 404 at the end.
            $allowedMethods = Get-RouteAllowedMethods -Path $path
            if ($null -ne $allowedMethods -and ($allowedMethods -notcontains $method)) {
                Send-JsonResponse -Stream $stream -StatusCode 405 -Data (New-ErrorBody -Code "method_not_allowed" -Message "このパスでは $method は使えません")
                continue
            }

            # Spec 4.2-1/2: state-changing routes (all POST routes of table 4.5) require a matching Origin and a JSON body.
            if ($null -ne $allowedMethods -and $method -eq "POST") {
                if (-not (Test-OriginAllowed -Headers $req.Headers)) {
                    Write-DashboardLog "Rejected Origin '$([string]$req.Headers["origin"])' for $method $path from $remoteIpStr"
                    Send-JsonResponse -Stream $stream -StatusCode 403 -Data (New-ErrorBody -Code "origin_mismatch" -Message "Origin がこのダッシュボードと一致しません")
                    continue
                }
                if (-not (Test-JsonContentType -Headers $req.Headers)) {
                    Send-JsonResponse -Stream $stream -StatusCode 415 -Data (New-ErrorBody -Code "unsupported_media_type" -Message "Content-Type は application/json にしてください")
                    continue
                }
            }

            $net = Get-NetworkInfo -HubResult $hubRes
            $isLocal = Test-IsLocalhost $remoteIpObj
            $authorized = Test-Authorized -Headers $req.Headers

            if ($method -eq "GET" -and $path -eq "/api/health") {
                Send-JsonResponse -Stream $stream -StatusCode 200 -Data ([ordered]@{
                    ok = $true
                    service = "meshdeck-dashboard"
                    title = "MeshDeck Dashboard"
                    port = $Port
                    lanUrl = $net.LanUrl
                    tailscaleUrl = $net.TailscaleUrl
                })
            }
            elseif ($method -eq "GET" -and $path -eq "/favicon.ico") {
                Send-HttpResponse -Stream $stream -StatusCode 204 -ContentType "" -BodyBytes ([byte[]]@())
            }
            elseif ($method -eq "GET" -and ($path -eq "/" -or $path -eq "/index.html")) {
                if (Test-Path -LiteralPath $IndexFile -PathType Leaf) {
                    $htmlBytes = [System.IO.File]::ReadAllBytes($IndexFile)
                    Send-HttpResponse -Stream $stream -StatusCode 200 -ContentType "text/html; charset=utf-8" -BodyBytes $htmlBytes
                } else {
                    Send-JsonResponse -Stream $stream -StatusCode 404 -Data ([ordered]@{ ok = $false; error = "index.html not found" })
                }
            }
            elseif ($method -eq "GET" -and $path -eq "/api/status") {
                $hostsList = @(Get-HostsStatusList -Authorized $authorized)
                $hubFingerprint = Get-HubKeyFingerprint
                $zipExists = Test-Path -LiteralPath $SetupZipFile -PathType Leaf
                $zipSize = [long]0
                $zipSha = ""
                if ($zipExists) {
                    try {
                        $zi = Get-Item -LiteralPath $SetupZipFile -ErrorAction Stop
                        $zipSize = [long]$zi.Length
                        $zipSha = Get-FileSha256Hex -Path $SetupZipFile
                    } catch { }
                }
                $caps = Get-CapabilitiesSnapshot
                $capsArr = $null
                if ($null -ne $caps) { $capsArr = @($caps) }
                $runs = @(Get-RecentRunsList -Limit 20)
                # Only for authorized callers: weak spots are not shown to anonymous clients.
                $recoveryMissing = @()
                if ($authorized) { $recoveryMissing = @((Get-HubRecoveryMissing -HubId ([string]$hubRes.HubId)).items) }
                $tokenOut = if (Test-TokenDisclosureAllowed -RemoteIp $remoteIpObj -Headers $req.Headers) { $Token } else { "" }

                $payload = [ordered]@{
                    ok = $true
                    title = "MeshDeck Dashboard"
                    generatedAt = (Get-Date).ToUniversalTime().ToString("yyyy-MM-ddTHH:mm:ssZ")
                    lanUrl = $net.LanUrl
                    tailscaleUrl = $net.TailscaleUrl
                    isLocal = $isLocal
                    authorized = $authorized
                    token = $tokenOut
                    hub = [ordered]@{
                        status = [string]$hubRes.Status
                        id = [string]$hubRes.HubId
                        fingerprint = $hubFingerprint
                    }
                    recoveryMissing = $recoveryMissing
                    hosts = @($hostsList)
                    pendingHosts = @(Get-PendingHostsForResponse -Authorized $authorized)
                    setupZipExists = $zipExists
                    setupZipSize = $zipSize
                    setupZipSha256 = $zipSha
                    capabilities = $capsArr
                    runs = @($runs)
                }
                Send-JsonResponse -Stream $stream -StatusCode 200 -Data $payload
            }
            elseif ($method -eq "GET" -and $path -eq "/download/bridge-setup.zip") {
                # Spec 3.6 / 4.5 #5: enrollment token (?t=) or management header. Never rebuilt here (m-13); built only when missing.
                $zipTokenId = "admin"
                if (-not $authorized) {
                    $tokRes = Resolve-EnrollToken -Plain ([string]$query["t"]) -Purpose "download"
                    if (-not $tokRes.Ok) {
                        Write-DashboardLog "Rejected bridge-setup.zip download ($($tokRes.Code)) from $remoteIpStr"
                        Send-JsonResponse -Stream $stream -StatusCode $tokRes.Status -Data (New-ErrorBody -Code $tokRes.Code -Message $tokRes.Message)
                        continue
                    }
                    $zipTokenId = [string]$tokRes.Record["id"]
                }
                if (-not (Test-Path -LiteralPath $SetupZipFile -PathType Leaf)) {
                    Build-SetupZip -HubResult (Get-ServerHubHost)
                }
                if (Test-Path -LiteralPath $SetupZipFile -PathType Leaf) {
                    Write-DashboardLog "Serving bridge-setup.zip (token id=$zipTokenId) to $remoteIpStr"
                    Send-FileResponse -Stream $stream -FilePath $SetupZipFile -ContentType "application/zip" -DownloadName "bridge-setup.zip"
                } else {
                    Send-JsonResponse -Stream $stream -StatusCode 404 -Data ([ordered]@{ ok = $false; error = "bridge-setup.zip not found" })
                }
            }
            elseif ($method -eq "GET" -and $path -eq "/download/hub.pub") {
                # Spec 2.5 / 4.5 #25: public key, no auth (used for fingerprint checks).
                if (Test-Path -LiteralPath $HubPubKeyFile -PathType Leaf) {
                    Write-DashboardLog "Serving hub.pub to $remoteIpStr"
                    Send-FileResponse -Stream $stream -FilePath $HubPubKeyFile -ContentType "text/plain; charset=utf-8" -DownloadName "hub.pub"
                } else {
                    Send-JsonResponse -Stream $stream -StatusCode 404 -Data (New-ErrorBody -Code "not_found" -Message "ハブの公開鍵（~/.ssh/id_ed25519_bridge.pub）が見つかりません")
                }
            }
            elseif ($method -eq "GET" -and ($path -eq "/download/setup-windows.ps1" -or $path -eq "/download/setup-linux.sh")) {
                # Spec 3.3 / 3.4: enrollment token (?t=) required. The token value itself is never logged.
                $plainTok = ([string]$query["t"]).Trim()
                $tokRes = Resolve-EnrollToken -Plain $plainTok -Purpose "download"
                if (-not $tokRes.Ok) {
                    Write-DashboardLog "Rejected $path ($($tokRes.Code)) from $remoteIpStr"
                    Send-JsonResponse -Stream $stream -StatusCode $tokRes.Status -Data (New-ErrorBody -Code $tokRes.Code -Message $tokRes.Message)
                    continue
                }
                $tokRec = $tokRes.Record
                $isWinBoot = ($path -eq "/download/setup-windows.ps1")
                $tokPlatform = [string]$tokRec["platform"]
                if (($isWinBoot -and $tokPlatform -eq "linux") -or (-not $isWinBoot -and $tokPlatform -eq "windows")) {
                    Send-JsonResponse -Stream $stream -StatusCode 403 -Data (New-ErrorBody -Code "platform_mismatch" -Message "このトークンは $tokPlatform 用です")
                    continue
                }
                $hubFpr = Get-HubKeyFingerprint
                if ([string]::IsNullOrWhiteSpace($hubFpr)) {
                    Send-JsonResponse -Stream $stream -StatusCode 409 -Data (New-ErrorBody -Code "hub_key_missing" -Message "ハブの公開鍵（~/.ssh/id_ed25519_bridge.pub）が無いか、指紋を計算できません")
                    continue
                }
                # Spec 3.4: rebuild the zip (when stale) before embedding its hash.
                if (Test-SetupZipStale) {
                    Build-SetupZip -HubResult (Get-ServerHubHost)
                }
                $zipSha = Get-FileSha256Hex -Path $SetupZipFile
                if ([string]::IsNullOrWhiteSpace($zipSha)) {
                    Send-JsonResponse -Stream $stream -StatusCode 500 -Data (New-ErrorBody -Code "setup_zip_missing" -Message "セットアップ zip を作れませんでした")
                    continue
                }
                $serverUrl = Get-SanitizedServerUrl -Headers $req.Headers -FallbackHostPort "$($net.LanIp):$Port"
                $bootArgs = @{
                    ServerUrl = $serverUrl
                    EnrollToken = $plainTok
                    ZipSha256 = $zipSha
                    HubFingerprint = $hubFpr
                    HostId = [string]$tokRec["hostId"]
                }
                if ($isWinBoot) {
                    $scriptText = New-WindowsBootstrapScript @bootArgs
                    $scriptBytes = [System.Text.Encoding]::ASCII.GetBytes($scriptText)
                } else {
                    $scriptText = New-LinuxBootstrapScript @bootArgs
                    $scriptBytes = $Utf8NoBom.GetBytes($scriptText)
                }
                Write-DashboardLog "Serving $path (token id=$($tokRec["id"]), serverUrl=$serverUrl, hostId=$($tokRec["hostId"])) to $remoteIpStr"
                Send-HttpResponse -Stream $stream -StatusCode 200 -ContentType "text/plain; charset=utf-8" -BodyBytes $scriptBytes
            }
            elseif ($method -eq "POST" -and $path -eq "/api/enroll") {
                # Spec 3.7: token -> body size -> JSON -> fields (table order). Only the first violation is returned.
                $plainTok = if ($req.Headers.ContainsKey("x-meshdeck-enroll-token")) { ([string]$req.Headers["x-meshdeck-enroll-token"]).Trim() } else { "" }
                $tokRes = Resolve-EnrollToken -Plain $plainTok -Purpose "enroll"
                if (-not $tokRes.Ok) {
                    Write-DashboardLog "Rejected POST /api/enroll ($($tokRes.Code)) from $remoteIpStr"
                    Send-JsonResponse -Stream $stream -StatusCode $tokRes.Status -Data (New-ErrorBody -Code $tokRes.Code -Message $tokRes.Message)
                    continue
                }
                $tokRec = $tokRes.Record
                $tokId = [string]$tokRec["id"]
                $parsedReq = Read-JsonRequestBody -Stream $stream -Headers $req.Headers -MaxBytes $MaxEnrollBodyBytes
                if (-not $parsedReq.ok) {
                    $errCode = switch ([int]$parsedReq.status) { 413 { "payload_too_large" } 411 { "length_required" } default { "invalid_json" } }
                    Send-JsonResponse -Stream $stream -StatusCode $parsedReq.status -Data (New-ErrorBody -Code $errCode -Message $parsedReq.error)
                    continue
                }
                $body = $parsedReq.body
                $enrollErr = $null
                $tokPlatform = [string]$tokRec["platform"]
                $tokHostId = [string]$tokRec["hostId"]
                $tokReplace = [bool]$tokRec["replace"]

                $platform = ([string](Get-PropVal -Obj $body -Name "platform" -Default "")).Trim().ToLowerInvariant()
                if ($platform -ne "linux" -and $platform -ne "windows") {
                    $enrollErr = @(400, "invalid_platform", "platform は windows か linux")
                } elseif ($tokPlatform -ne "any" -and $tokPlatform -ne $platform) {
                    $enrollErr = @(403, "platform_mismatch", "このトークンは $tokPlatform 用です")
                }

                $hostsMap = Read-HostsMapOrdered
                $requestedHostId = ""
                $updateOf = $null
                if ($null -eq $enrollErr) {
                    $requestedHostId = ([string](Get-PropVal -Obj $body -Name "hostId" -Default "")).Trim()
                    # A reserved ID is adopted when the body omits hostId (older senders); a different one is rejected.
                    if ([string]::IsNullOrWhiteSpace($requestedHostId) -and -not [string]::IsNullOrWhiteSpace($tokHostId)) { $requestedHostId = $tokHostId }
                    if (-not [string]::IsNullOrWhiteSpace($requestedHostId)) {
                        if ($requestedHostId -cnotmatch $NewHostIdPattern) {
                            $enrollErr = @(400, "invalid_host_id", "hostId は ^[a-z0-9][a-z0-9-]{1,31}$")
                        } elseif (-not [string]::IsNullOrWhiteSpace($tokHostId) -and $requestedHostId -cne $tokHostId) {
                            $enrollErr = @(403, "host_id_mismatch", "hostId がトークンの予約 ID と一致しません")
                        } elseif (-not [string]::IsNullOrWhiteSpace([string]$hubRes.HubId) -and [string]::Equals($requestedHostId, [string]$hubRes.HubId, [System.StringComparison]::OrdinalIgnoreCase)) {
                            $enrollErr = @(409, "id_is_hub", "ハブの ID は使えません")
                        } elseif (Test-HostIdExists -HostsMap $hostsMap -HostId $requestedHostId) {
                            if ($tokReplace -and $requestedHostId -ceq $tokHostId) {
                                $updateOf = $requestedHostId
                            } else {
                                $enrollErr = @(409, "host_exists", "ID '$requestedHostId' は登録済みです。既存のピアはダッシュボードの「既存のピアを更新」でトークンを発行してください")
                            }
                        }
                    }
                }

                $hostname = ""
                $user = ""
                $lan = ""
                $tailscale = ""
                $mac = ""
                $osLabel = ""
                $pubKey = ""
                if ($null -eq $enrollErr) {
                    $hostname = ([string](Get-PropVal -Obj $body -Name "hostname" -Default "")).Trim()
                    if ($hostname -notmatch '^[A-Za-z0-9][A-Za-z0-9._-]{0,62}$') { $enrollErr = @(400, "invalid_hostname", "hostname が不正です") }
                }
                if ($null -eq $enrollErr) {
                    $user = ([string](Get-PropVal -Obj $body -Name "user" -Default "")).Trim()
                    if ($user -notmatch $UserNamePattern) { $enrollErr = @(400, "invalid_user", "user は ^[A-Za-z0-9._-]{1,32}$") }
                }
                if ($null -eq $enrollErr) {
                    $lan = ([string](Get-PropVal -Obj $body -Name "lan" -Default "")).Trim()
                    if ([string]::IsNullOrWhiteSpace($lan)) {
                        if ($null -ne $remoteIpObj) {
                            $effIp = if ($remoteIpObj.IsIPv4MappedToIPv6) { $remoteIpObj.MapToIPv4() } else { $remoteIpObj }
                            $lan = $effIp.ToString()
                            $pct = $lan.IndexOf('%')
                            if ($pct -ge 0) { $lan = $lan.Substring(0, $pct) }
                        }
                    } else {
                        $lanIp = $null
                        if ($lan.Length -gt 45 -or -not [System.Net.IPAddress]::TryParse($lan, [ref]$lanIp)) {
                            $enrollErr = @(400, "invalid_lan", "lan は IP アドレス")
                        }
                    }
                }
                if ($null -eq $enrollErr) {
                    $tailscale = ([string](Get-PropVal -Obj $body -Name "tailscale" -Default "")).Trim()
                    if (-not [string]::IsNullOrWhiteSpace($tailscale) -and $tailscale -notmatch '^[A-Za-z0-9][A-Za-z0-9-]{0,62}$') {
                        $enrollErr = @(400, "invalid_tailscale", "tailscale は短い名前（FQDN 不可）")
                    }
                }
                if ($null -eq $enrollErr) {
                    $mac = ([string](Get-PropVal -Obj $body -Name "mac" -Default "")).Trim()
                    if (-not [string]::IsNullOrWhiteSpace($mac) -and $mac -notmatch '^([0-9A-Fa-f]{2}[:-]){5}[0-9A-Fa-f]{2}$') {
                        $enrollErr = @(400, "invalid_mac", "mac の形式が不正です")
                    }
                }
                if ($null -eq $enrollErr) {
                    $osLabel = ([string](Get-PropVal -Obj $body -Name "os" -Default "")).Trim()
                    if ($osLabel.Length -gt 64 -or $osLabel -match '[\x00-\x1F\x7F]') {
                        $enrollErr = @(400, "invalid_os", "os は 64 文字以下・制御文字なし")
                    }
                }
                $keyFpr = ""
                if ($null -eq $enrollErr) {
                    $pubKey = ([string](Get-PropVal -Obj $body -Name "publicKey" -Default "")).Trim()
                    $keyOk = (-not [string]::IsNullOrWhiteSpace($pubKey)) -and (-not $pubKey.Contains("`r")) -and (-not $pubKey.Contains("`n")) -and
                        ($pubKey.Length -le 8192) -and ($pubKey -match $SshPubKeyPattern) -and (Test-Base64Text (Get-SshKeyBlob $pubKey))
                    if ($keyOk) {
                        $keyFpr = Get-SshPublicKeyTextFingerprint -PublicKey $pubKey
                        # ssh-keygen (when present) is the decoding check; without it the structural base64 check stands.
                        if ([string]::IsNullOrWhiteSpace($keyFpr) -and (Test-SshKeygenAvailable)) { $keyOk = $false }
                    }
                    if (-not $keyOk) { $enrollErr = @(400, "invalid_public_key", "publicKey が無いか、OpenSSH 公開鍵 1 行の形式ではありません") }
                }

                $existingPending = @(Read-PendingHostsList)
                if ($null -eq $enrollErr) {
                    # Spec 3.7 / 3.10: same key as a pending entry or any state/keys/*.pub -> 409, except the reserved ID's own key on replace.
                    $newBlob = Get-SshKeyBlob $pubKey
                    $dupKey = $false
                    foreach ($it in $existingPending) {
                        if ((Get-SshKeyBlob ([string](Get-PropVal -Obj $it -Name "publicKey" -Default ""))) -ceq $newBlob) { $dupKey = $true }
                    }
                    if (Test-Path -LiteralPath $KeysDir -PathType Container) {
                        foreach ($kf in @(Get-ChildItem -LiteralPath $KeysDir -File -Filter "*.pub" -ErrorAction SilentlyContinue)) {
                            $kText = ""
                            try { $kText = [System.IO.File]::ReadAllText($kf.FullName, $Utf8NoBom) } catch { continue }
                            if ((Get-SshKeyBlob $kText) -cne $newBlob) { continue }
                            $kId = [System.IO.Path]::GetFileNameWithoutExtension($kf.Name)
                            if ($null -ne $updateOf -and [string]::Equals($kId, $updateOf, [System.StringComparison]::OrdinalIgnoreCase)) { continue }
                            $dupKey = $true
                        }
                    }
                    if ($dupKey) {
                        $enrollErr = @(409, "duplicate_key", "同じ公開鍵の登録待ち、または登録済みのホストがあります")
                    } elseif ($existingPending.Count -ge $MaxPendingHosts) {
                        $enrollErr = @(429, "pending_full", "登録待ちが $MaxPendingHosts 件に達しています。不要なものを却下してください")
                    }
                }
                if ($null -ne $enrollErr) {
                    # 4xx: the token is not consumed.
                    Write-DashboardLog "Rejected enrollment (token id=$tokId, $($enrollErr[1])) from $remoteIpStr"
                    Send-JsonResponse -Stream $stream -StatusCode ([int]$enrollErr[0]) -Data (New-ErrorBody -Code ([string]$enrollErr[1]) -Message ([string]$enrollErr[2]))
                    continue
                }

                if ([string]::IsNullOrWhiteSpace($osLabel)) {
                    $osLabel = if ($platform -eq "linux") { "Linux" } else { "Windows" }
                }
                $pendingId = [guid]::NewGuid().ToString("N").Substring(0, 12)
                $suggestedId = if (-not [string]::IsNullOrWhiteSpace($requestedHostId)) { $requestedHostId } else { Get-SuggestedHostId -Hostname $hostname -Platform $platform }
                $receivedAt = (Get-Date).ToUniversalTime().ToString("yyyy-MM-ddTHH:mm:ssZ")

                # Spec 3.7 (M-4): never replace; flag matches on hostname / lan / ID against pending entries and registered hosts.
                $dupSet = New-Object System.Collections.Generic.List[string]
                $myIds = @(@($requestedHostId, $suggestedId) | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })
                $sameText = {
                    param([string]$A, [string]$B)
                    return (-not [string]::IsNullOrWhiteSpace($A)) -and (-not [string]::IsNullOrWhiteSpace($B)) -and [string]::Equals($A.Trim(), $B.Trim(), [System.StringComparison]::OrdinalIgnoreCase)
                }
                foreach ($it in $existingPending) {
                    $itPid = [string](Get-PropVal -Obj $it -Name "pendingId" -Default "")
                    $hit = (& $sameText $hostname ([string](Get-PropVal -Obj $it -Name "hostname" -Default ""))) -or
                        (& $sameText $lan ([string](Get-PropVal -Obj $it -Name "lan" -Default "")))
                    foreach ($otherId in @([string](Get-PropVal -Obj $it -Name "requestedHostId" -Default ""), [string](Get-PropVal -Obj $it -Name "suggestedId" -Default ""))) {
                        foreach ($mine in $myIds) { if (& $sameText $mine $otherId) { $hit = $true } }
                    }
                    if ($hit -and -not [string]::IsNullOrWhiteSpace($itPid) -and -not $dupSet.Contains($itPid)) { $dupSet.Add($itPid) }
                }
                foreach ($hk in @($hostsMap.Keys)) {
                    $hid = [string]$hk
                    if ($null -ne $updateOf -and [string]::Equals($hid, $updateOf, [System.StringComparison]::OrdinalIgnoreCase)) { continue }
                    $he = $hostsMap[$hk]
                    $hit = (& $sameText $hostname ([string](Get-PropVal -Obj $he -Name "hostname" -Default ""))) -or
                        (& $sameText $lan ([string](Get-PropVal -Obj $he -Name "lan" -Default "")))
                    foreach ($mine in $myIds) { if (& $sameText $mine $hid) { $hit = $true } }
                    if ($hit -and -not $dupSet.Contains($hid)) { $dupSet.Add($hid) }
                }

                # existingFingerprint: for updateOf (spec 3.7), and also when suggestedId names an existing host (approval card, M-4).
                $existingFpr = $null
                $cmpId = if ($null -ne $updateOf) { $updateOf } elseif (Test-HostIdExists -HostsMap $hostsMap -HostId $suggestedId) { $suggestedId } else { "" }
                if (-not [string]::IsNullOrWhiteSpace($cmpId) -and $cmpId -match $HostIdPattern) {
                    $ef = Get-SshKeyFileFingerprint -Path (Get-KeyFilePath -HostId $cmpId)
                    if (-not [string]::IsNullOrWhiteSpace($ef)) { $existingFpr = $ef }
                }

                $newItem = [ordered]@{
                    pendingId = $pendingId
                    suggestedId = $suggestedId
                    requestedHostId = $requestedHostId
                    platform = $platform
                    hostname = $hostname
                    user = $user
                    lan = $lan
                    tailscale = $tailscale
                    mac = $mac
                    os = $osLabel
                    publicKey = $pubKey
                    hasPubKey = $true
                    fingerprint = $(if ([string]::IsNullOrWhiteSpace($keyFpr)) { $null } else { $keyFpr })
                    tokenId = $tokId
                    duplicateOf = @($dupSet.ToArray())
                    updateOf = $updateOf
                    existingFingerprint = $existingFpr
                    sourceIp = $remoteIpStr
                    receivedAt = $receivedAt
                }

                # Spec 3.7 (m-12, fail closed): 1) mark the token used, 2) save the pending entry. Never the other way round.
                $tokRec["usedAt"] = $receivedAt
                $tokRec["usedByPendingId"] = $pendingId
                try {
                    Save-EnrollTokenStore -Tokens $tokRes.Tokens
                } catch {
                    Write-DashboardLog "ERROR: could not save enroll-tokens.json for token id=${tokId}: $($_.Exception.Message)"
                    Send-JsonResponse -Stream $stream -StatusCode 500 -Data (New-ErrorBody -Code "internal_error" -Message "トークンの保存に失敗しました（登録待ちには入れていません）")
                    continue
                }
                try {
                    $allPending = New-Object System.Collections.Generic.List[object]
                    foreach ($it in $existingPending) { $allPending.Add($it) }
                    $allPending.Add($newItem)
                    Save-PendingHostsList -Items $allPending.ToArray()
                } catch {
                    Write-DashboardLog "ERROR: could not save pending-hosts.json (token id=$tokId is now used): $($_.Exception.Message)"
                    Send-JsonResponse -Stream $stream -StatusCode 500 -Data (New-ErrorBody -Code "internal_error" -Message "登録待ちの保存に失敗しました。トークンを発行し直してください")
                    continue
                }
                Write-DashboardLog "Received enrollment pendingId=$pendingId suggestedId=$suggestedId token id=$tokId platform=$platform host=$hostname lan=$lan updateOf=$updateOf duplicateOf=$($dupSet -join ',') from $remoteIpStr"
                Send-JsonResponse -Stream $stream -StatusCode 201 -Data ([ordered]@{
                    ok = $true
                    pendingId = $pendingId
                    suggestedId = $suggestedId
                    fingerprint = $newItem["fingerprint"]
                    message = "Enrollment received. Approve it in the MeshDeck dashboard."
                })
            }
            elseif ($path -eq "/api/enroll-tokens") {
                # Spec 3.9: management token. GET = list (no plaintext / hash), POST = issue.
                if (-not $authorized) {
                    Write-DashboardLog "Unauthorized $method /api/enroll-tokens from $remoteIpStr"
                    Send-JsonResponse -Stream $stream -StatusCode 401 -Data ([ordered]@{ ok = $false; error = "unauthorized" })
                    continue
                }
                if ($method -eq "GET") {
                    $tokens = Read-EnrollTokenStore
                    $nowDto = [DateTimeOffset]::UtcNow
                    $outList = New-Object System.Collections.Generic.List[object]
                    foreach ($t in $tokens) {
                        $outList.Add([ordered]@{
                            id = [string]$t["id"]
                            platform = [string]$t["platform"]
                            hostId = [string]$t["hostId"]
                            replace = [bool]$t["replace"]
                            createdAt = $t["createdAt"]
                            expiresAt = $t["expiresAt"]
                            enrollExpiresAt = $t["enrollExpiresAt"]
                            state = (Get-EnrollTokenState -Record $t -Now $nowDto)
                            usedByPendingId = $t["usedByPendingId"]
                        })
                    }
                    Send-JsonResponse -Stream $stream -StatusCode 200 -Data ([ordered]@{ ok = $true; tokens = @($outList.ToArray()) })
                    continue
                }
                $parsedReq = Read-JsonRequestBody -Stream $stream -Headers $req.Headers
                if (-not $parsedReq.ok) {
                    Send-JsonResponse -Stream $stream -StatusCode $parsedReq.status -Data ([ordered]@{ ok = $false; error = $parsedReq.error })
                    continue
                }
                $body = $parsedReq.body
                $reqPlatform = ([string](Get-PropVal -Obj $body -Name "platform" -Default "")).Trim().ToLowerInvariant()
                if ([string]::IsNullOrWhiteSpace($reqPlatform)) { $reqPlatform = "any" }
                if (@("windows", "linux", "any") -notcontains $reqPlatform) {
                    Send-JsonResponse -Stream $stream -StatusCode 400 -Data (New-ErrorBody -Code "invalid_platform" -Message "platform は windows / linux / any")
                    continue
                }
                $reqHostId = ([string](Get-PropVal -Obj $body -Name "hostId" -Default "")).Trim()
                $replaceRaw = Get-PropVal -Obj $body -Name "replace" -Default $false
                $reqReplace = ($replaceRaw -is [bool] -and $replaceRaw)
                if (-not [string]::IsNullOrWhiteSpace($reqHostId) -and $reqHostId -cnotmatch $NewHostIdPattern) {
                    Send-JsonResponse -Stream $stream -StatusCode 400 -Data (New-ErrorBody -Code "invalid_host_id" -Message "hostId は ^[a-z0-9][a-z0-9-]{1,31}$")
                    continue
                }
                $hubStatus = [string]$hubRes.Status
                if ($hubStatus -eq "none" -or $hubStatus -eq "ambiguous") {
                    Send-JsonResponse -Stream $stream -StatusCode 409 -Data (New-ErrorBody -Code "hub_not_configured" -Message "ハブが未設定です（config/hosts.json に role:hub の行を 1 つだけ置いてください）")
                    continue
                }
                $hubFpr = Get-HubKeyFingerprint
                if (-not (Test-Path -LiteralPath $HubPubKeyFile -PathType Leaf) -or [string]::IsNullOrWhiteSpace($hubFpr)) {
                    Send-JsonResponse -Stream $stream -StatusCode 409 -Data (New-ErrorBody -Code "hub_key_missing" -Message "ハブの公開鍵（~/.ssh/id_ed25519_bridge.pub）が無いか、指紋を計算できません")
                    continue
                }
                if (-not [string]::IsNullOrWhiteSpace($reqHostId) -and -not [string]::IsNullOrWhiteSpace([string]$hubRes.HubId) -and
                    [string]::Equals($reqHostId, [string]$hubRes.HubId, [System.StringComparison]::OrdinalIgnoreCase)) {
                    Send-JsonResponse -Stream $stream -StatusCode 409 -Data (New-ErrorBody -Code "id_is_hub" -Message "ハブの ID は予約できません")
                    continue
                }
                $hostsMapTok = Read-HostsMapOrdered
                $idExists = Test-HostIdExists -HostsMap $hostsMapTok -HostId $reqHostId
                if ($reqReplace -and (-not $idExists)) {
                    Send-JsonResponse -Stream $stream -StatusCode 400 -Data (New-ErrorBody -Code "invalid_host_id" -Message "replace:true には登録済みのホスト ID が必要です")
                    continue
                }
                if ($idExists -and -not $reqReplace) {
                    Send-JsonResponse -Stream $stream -StatusCode 409 -Data (New-ErrorBody -Code "host_exists" -Message "ID '$reqHostId' は登録済みです（更新するときは replace:true）")
                    continue
                }
                $bases = Get-HubCommandBases -HubResult $hubRes
                if ($null -eq $bases.Lan -and $null -eq $bases.Tailscale) {
                    Send-JsonResponse -Stream $stream -StatusCode 409 -Data (New-ErrorBody -Code "hub_address_missing" -Message "ハブの行に lan（127.0.0.1 以外）か tailscale / tailscaleIp を設定してください")
                    continue
                }
                $tokens = Read-EnrollTokenStore
                if ((Get-ActiveEnrollTokenCount -Tokens $tokens) -ge $MaxActiveEnrollTokens) {
                    Send-JsonResponse -Stream $stream -StatusCode 429 -Data (New-ErrorBody -Code "too_many_tokens" -Message "有効な登録トークンが $MaxActiveEnrollTokens 件あります。不要なものを失効させてください")
                    continue
                }
                $plainNew = New-EnrollTokenPlain
                $usedIds = @($tokens | ForEach-Object { [string]$_["id"] })
                $newTokId = New-RandomHexToken -HexLength 8
                while ($usedIds -contains $newTokId) { $newTokId = New-RandomHexToken -HexLength 8 }
                $nowDto = [DateTimeOffset]::UtcNow
                $rec = [ordered]@{
                    id = $newTokId
                    sha256 = (Get-EnrollTokenHash -Plain $plainNew)
                    createdAt = (Format-UtcStamp $nowDto)
                    expiresAt = (Format-UtcStamp $nowDto.AddMinutes(30))
                    enrollExpiresAt = (Format-UtcStamp $nowDto.AddMinutes(60))
                    platform = $reqPlatform
                    hostId = $reqHostId
                    replace = [bool]$reqReplace
                    usedAt = $null
                    usedByPendingId = $null
                    revokedAt = $null
                }
                $tokens.Add($rec)
                Save-EnrollTokenStore -Tokens $tokens
                Write-DashboardLog "Issued enroll token id=$newTokId platform=$reqPlatform hostId=$reqHostId replace=$reqReplace from $remoteIpStr"
                Send-JsonResponse -Stream $stream -StatusCode 201 -Data ([ordered]@{
                    ok = $true
                    token = $plainNew
                    id = $newTokId
                    expiresAt = $rec["expiresAt"]
                    enrollExpiresAt = $rec["enrollExpiresAt"]
                    hostId = $reqHostId
                    platform = $reqPlatform
                    replace = [bool]$reqReplace
                    hubFingerprint = $hubFpr
                    urls = [ordered]@{ lan = $bases.Lan; tailscale = $bases.Tailscale }
                    commands = (New-BootstrapCommandSet -Base $bases.Lan -Plain $plainNew)
                    commandsTailscale = (New-BootstrapCommandSet -Base $bases.Tailscale -Plain $plainNew)
                })
            }
            elseif ($method -eq "POST" -and $path -eq "/api/enroll-tokens/revoke") {
                if (-not $authorized) {
                    Write-DashboardLog "Unauthorized POST /api/enroll-tokens/revoke from $remoteIpStr"
                    Send-JsonResponse -Stream $stream -StatusCode 401 -Data ([ordered]@{ ok = $false; error = "unauthorized" })
                    continue
                }
                $parsedReq = Read-JsonRequestBody -Stream $stream -Headers $req.Headers
                if (-not $parsedReq.ok) {
                    Send-JsonResponse -Stream $stream -StatusCode $parsedReq.status -Data ([ordered]@{ ok = $false; error = $parsedReq.error })
                    continue
                }
                $revId = ([string](Get-PropVal -Obj $parsedReq.body -Name "id" -Default "")).Trim().ToLowerInvariant()
                $tokens = Read-EnrollTokenStore
                $target = $null
                foreach ($t in $tokens) { if (-not [string]::IsNullOrWhiteSpace($revId) -and [string]$t["id"] -eq $revId) { $target = $t } }
                if ($null -eq $target) {
                    Send-JsonResponse -Stream $stream -StatusCode 404 -Data (New-ErrorBody -Code "token_not_found" -Message "トークンが見つかりません")
                    continue
                }
                if ($null -eq $target["revokedAt"]) {
                    $target["revokedAt"] = (Format-UtcStamp ([DateTimeOffset]::UtcNow))
                }
                Save-EnrollTokenStore -Tokens $tokens
                Write-DashboardLog "Revoked enroll token id=$revId from $remoteIpStr"
                Send-JsonResponse -Stream $stream -StatusCode 200 -Data ([ordered]@{ ok = $true })
            }
            elseif ($method -eq "POST" -and $path -eq "/api/pending/approve") {
                if (-not $authorized) {
                    Write-DashboardLog "Unauthorized POST /api/pending/approve from $remoteIpStr"
                    Send-JsonResponse -Stream $stream -StatusCode 401 -Data ([ordered]@{ ok = $false; error = "unauthorized" })
                    continue
                }
                $parsedReq = Read-JsonRequestBody -Stream $stream -Headers $req.Headers
                if (-not $parsedReq.ok) {
                    Send-JsonResponse -Stream $stream -StatusCode $parsedReq.status -Data ([ordered]@{ ok = $false; error = $parsedReq.error })
                    continue
                }
                $body = $parsedReq.body
                $pendingId = ([string](Get-PropVal -Obj $body -Name "pendingId" -Default "")).Trim()
                if ([string]::IsNullOrWhiteSpace($pendingId)) {
                    Send-JsonResponse -Stream $stream -StatusCode 400 -Data ([ordered]@{ ok = $false; error = "pendingId is required" })
                    continue
                }
                $pendingList = @(Read-PendingHostsList)
                $foundItem = $null
                $remaining = New-Object System.Collections.Generic.List[object]
                foreach ($it in $pendingList) {
                    $itId = ([string](Get-PropVal -Obj $it -Name "pendingId" -Default "")).Trim()
                    if ($null -eq $foundItem -and $itId -eq $pendingId) {
                        $foundItem = $it
                    } else {
                        $remaining.Add($it)
                    }
                }
                if ($null -eq $foundItem) {
                    Send-JsonResponse -Stream $stream -StatusCode 404 -Data ([ordered]@{ ok = $false; error = "pending host not found" })
                    continue
                }

                $platform = ([string](Get-PropVal -Obj $foundItem -Name "platform" -Default "linux")).Trim().ToLowerInvariant()
                if ($platform -ne "linux" -and $platform -ne "windows") { $platform = "linux" }

                $idOverride = ([string](Get-PropVal -Obj $body -Name "id" -Default "")).Trim().ToLowerInvariant()
                $suggested = ([string](Get-PropVal -Obj $foundItem -Name "suggestedId" -Default "")).Trim().ToLowerInvariant()
                $finalId = if (-not [string]::IsNullOrWhiteSpace($idOverride)) { $idOverride } else { $suggested }
                if ([string]::IsNullOrWhiteSpace($finalId)) {
                    $finalId = Get-SuggestedHostId -Hostname ([string](Get-PropVal -Obj $foundItem -Name "hostname" -Default "")) -Platform $platform
                }
                if ($finalId -notmatch $NewHostIdPattern) {
                    Send-JsonResponse -Stream $stream -StatusCode 400 -Data ([ordered]@{ ok = $false; error = "invalid id (must match ^[a-z0-9][a-z0-9-]{1,31}$)" })
                    continue
                }
                if (-not [string]::IsNullOrWhiteSpace([string]$hubRes.HubId) -and [string]::Equals($finalId, [string]$hubRes.HubId, [System.StringComparison]::OrdinalIgnoreCase)) {
                    Send-JsonResponse -Stream $stream -StatusCode 409 -Data (New-ErrorBody -Code "id_is_hub" -Message "ハブの ID '$finalId' には承認できません。別の ID を指定してください")
                    continue
                }
                # Spec 1.5 / 3.10 (M-4): an existing peer ID (updateOf included) is only updated with "overwrite": true.
                $overwriteRaw = Get-PropVal -Obj $body -Name "overwrite" -Default $false
                $overwrite = ($overwriteRaw -is [bool] -and $overwriteRaw)
                if ((Test-HostIdExists -HostsMap (Read-HostsMapOrdered) -HostId $finalId) -and -not $overwrite) {
                    Send-JsonResponse -Stream $stream -StatusCode 409 -Data (New-ErrorBody -Code "host_exists" -Message "ID '$finalId' は登録済みです。鍵の指紋を確認してから overwrite:true で承認してください")
                    continue
                }

                $hasBodyProp = {
                    param($Obj, [string]$PropName)
                    if ($null -eq $Obj) { return $false }
                    if ($Obj -is [System.Collections.IDictionary]) { return $Obj.Contains($PropName) -and $null -ne $Obj[$PropName] }
                    $p = $Obj.PSObject.Properties[$PropName]
                    return ($null -ne $p -and $null -ne $p.Value)
                }

                $hostname = ([string](Get-PropVal -Obj $foundItem -Name "hostname" -Default "")).Trim()
                if (& $hasBodyProp $body "hostname") {
                    $v = ([string](Get-PropVal -Obj $body -Name "hostname" -Default "")).Trim()
                    if (-not [string]::IsNullOrWhiteSpace($v)) { $hostname = $v }
                }
                if ([string]::IsNullOrWhiteSpace($hostname)) { $hostname = $finalId }

                $user = ([string](Get-PropVal -Obj $foundItem -Name "user" -Default "")).Trim()
                if (& $hasBodyProp $body "user") {
                    $v = ([string](Get-PropVal -Obj $body -Name "user" -Default "")).Trim()
                    if (-not [string]::IsNullOrWhiteSpace($v)) { $user = $v }
                }
                if ($user -notmatch $UserNamePattern) {
                    Send-JsonResponse -Stream $stream -StatusCode 400 -Data ([ordered]@{ ok = $false; error = "invalid user (must match ^[A-Za-z0-9._-]{1,32}$)" })
                    continue
                }

                $lan = ([string](Get-PropVal -Obj $foundItem -Name "lan" -Default "")).Trim()
                if (& $hasBodyProp $body "lan") {
                    $lan = ([string](Get-PropVal -Obj $body -Name "lan" -Default "")).Trim()
                }
                $tailscale = ([string](Get-PropVal -Obj $foundItem -Name "tailscale" -Default "")).Trim()
                if (& $hasBodyProp $body "tailscale") {
                    $tailscale = ([string](Get-PropVal -Obj $body -Name "tailscale" -Default "")).Trim()
                }
                if ([string]::IsNullOrWhiteSpace($lan) -and [string]::IsNullOrWhiteSpace($tailscale)) {
                    Send-JsonResponse -Stream $stream -StatusCode 400 -Data ([ordered]@{ ok = $false; error = "lan or tailscale is required" })
                    continue
                }
                if (-not [string]::IsNullOrWhiteSpace($lan) -and $lan -notmatch '^[A-Za-z0-9.\-:]+$') {
                    Send-JsonResponse -Stream $stream -StatusCode 400 -Data ([ordered]@{ ok = $false; error = "invalid lan address" })
                    continue
                }
                if (-not [string]::IsNullOrWhiteSpace($tailscale) -and $tailscale -notmatch '^[A-Za-z0-9._\-]+$') {
                    Send-JsonResponse -Stream $stream -StatusCode 400 -Data ([ordered]@{ ok = $false; error = "invalid tailscale hostname" })
                    continue
                }

                $mac = ([string](Get-PropVal -Obj $foundItem -Name "mac" -Default "")).Trim()
                if (& $hasBodyProp $body "mac") {
                    $mac = ([string](Get-PropVal -Obj $body -Name "mac" -Default "")).Trim()
                }
                $osLabel = ([string](Get-PropVal -Obj $foundItem -Name "os" -Default "")).Trim()
                if (& $hasBodyProp $body "os") {
                    $v = ([string](Get-PropVal -Obj $body -Name "os" -Default "")).Trim()
                    if (-not [string]::IsNullOrWhiteSpace($v)) { $osLabel = $v }
                }
                if ([string]::IsNullOrWhiteSpace($osLabel)) {
                    $osLabel = if ($platform -eq "linux") { "Linux" } else { "Windows" }
                }

                $hostsMap = Read-HostsMapOrdered
                if ($hostsMap.Contains($finalId)) {
                    # Spec 1.5: merge into the existing entry; role and keys not handled here (bridgePath, aliases, ...) stay.
                    # Empty values from the enrollment do not erase existing ones unless the request names the key explicitly.
                    $entry = $hostsMap[$finalId]
                    $mergeVals = [ordered]@{ hostname = $hostname; user = $user; platform = $platform; lan = $lan; tailscale = $tailscale; mac = $mac; os = $osLabel }
                    foreach ($mk in @($mergeVals.Keys)) {
                        $mv = [string]$mergeVals[$mk]
                        if (-not [string]::IsNullOrWhiteSpace($mv) -or (& $hasBodyProp $body $mk)) {
                            $entry[$mk] = $mv
                        }
                    }
                } else {
                    $entry = [ordered]@{
                        hostname = $hostname
                        user = $user
                        platform = $platform
                        role = "peer"
                        lan = $lan
                        tailscale = $tailscale
                        mac = $mac
                        os = $osLabel
                        antigravityRemoteSsh = ($platform -eq "linux")
                        engines = @("agy", "claude", "cursor")
                    }
                }
                $hostsMap[$finalId] = $entry
                Save-HostsMapOrdered -HostsMap $hostsMap

                $pubKey = ([string](Get-PropVal -Obj $foundItem -Name "publicKey" -Default "")).Trim()
                $regCmd = ""
                if (-not [string]::IsNullOrWhiteSpace($pubKey) -and (-not $pubKey.Contains("`r")) -and (-not $pubKey.Contains("`n")) -and ($pubKey -match $SshPubKeyPattern)) {
                    $savedPath = Save-PeerPublicKey -HostId $finalId -PublicKey $pubKey
                    $regCmd = Get-RegisterCommand -KeyPath $savedPath
                    Write-DashboardLog "Saved public key for approved host '$finalId' at $savedPath"
                } else {
                    $existingKeyPath = Get-KeyFilePath -HostId $finalId
                    if (Test-Path -LiteralPath $existingKeyPath -PathType Leaf) {
                        $regCmd = Get-RegisterCommand -KeyPath $existingKeyPath
                    }
                }

                $sshSynced = Invoke-SyncSshConfig
                Save-PendingHostsList -Items $remaining.ToArray()
                # Spec 5.6 (M-8): issue the message token and deliver hub-link.json after the ssh config sync
                # (together up to ~30 s; other requests wait, U-07).
                $msgIssue = Invoke-HostMessageTokenIssue -HostId $finalId -HostEntry $entry -HubResult $hubRes

                $updatedHosts = @(Get-HostsStatusList -Authorized $authorized)
                $updatedPending = @(Get-PendingHostsForResponse -Authorized $authorized)
                Write-DashboardLog "Approved pendingId=$pendingId as host '$finalId' (platform=$platform, sshSynced=$sshSynced, msgTokenDelivered=$($msgIssue["msgTokenDelivered"])) from $remoteIpStr"
                $approveOut = [ordered]@{
                    ok = $true
                    id = $finalId
                    platform = $platform
                    hosts = @($updatedHosts)
                    pendingHosts = @($updatedPending)
                    registerCommand = $regCmd
                    sshConfigSynced = $sshSynced
                }
                foreach ($mk in @($msgIssue.Keys)) { $approveOut[$mk] = $msgIssue[$mk] }
                $approveOut["passwordProvisioningStarted"] = [bool](Start-HostPasswordProvisioning -HostId $finalId)
                Send-JsonResponse -Stream $stream -StatusCode 200 -Data $approveOut
            }
            elseif ($path -eq "/api/messages") {
                # Spec 5.3 / 5.4 (#29 / #30): management or message token. The logic lives in dashboard/lib/Messages.psm1.
                # The server is single-threaded (one request at a time), so appends need no locking.
                $msgAuth = Resolve-MessageAuth -Headers $req.Headers -AdminAuthorized $authorized
                if ($msgAuth.Kind -eq "invalid") {
                    Write-DashboardLog "Rejected $method /api/messages (token_invalid) from $remoteIpStr"
                    Send-JsonResponse -Stream $stream -StatusCode 401 -Data (New-ErrorBody -Code "token_invalid" -Message "メッセージトークンが無効です（再発行してください）")
                    continue
                }
                if ($msgAuth.Kind -ne "admin" -and $msgAuth.Kind -ne "msg") {
                    Send-JsonResponse -Stream $stream -StatusCode 401 -Data ([ordered]@{ ok = $false; error = "unauthorized" })
                    continue
                }
                if ($method -eq "GET") {
                    $msgRes = Invoke-MessagesGet -Query $query -Auth $msgAuth
                } else {
                    $parsedReq = Read-JsonRequestBody -Stream $stream -Headers $req.Headers -MaxBytes $MaxMessageBodyBytes
                    if (-not $parsedReq.ok) {
                        $errCode = switch ([int]$parsedReq.status) { 413 { "payload_too_large" } 411 { "length_required" } default { "invalid_json" } }
                        Send-JsonResponse -Stream $stream -StatusCode $parsedReq.status -Data (New-ErrorBody -Code $errCode -Message $parsedReq.error)
                        continue
                    }
                    $msgRes = Invoke-MessagesPost -Body $parsedReq.body -Auth $msgAuth -HostsMap (Read-HostsMapOrdered) -HubId ([string]$hubRes.HubId) -SenderIp $remoteIpStr
                }
                Send-JsonResponse -Stream $stream -StatusCode ([int]$msgRes.Status) -Data $msgRes.Data -Depth 12
            }
            elseif ($method -eq "POST" -and $path -eq "/api/hosts/msg-token") {
                # Spec 5.6 (#31): re-issue a host's message token (the old one stops working) and deliver it.
                if (-not $authorized) {
                    Write-DashboardLog "Unauthorized POST /api/hosts/msg-token from $remoteIpStr"
                    Send-JsonResponse -Stream $stream -StatusCode 401 -Data ([ordered]@{ ok = $false; error = "unauthorized" })
                    continue
                }
                $parsedReq = Read-JsonRequestBody -Stream $stream -Headers $req.Headers
                if (-not $parsedReq.ok) {
                    Send-JsonResponse -Stream $stream -StatusCode $parsedReq.status -Data ([ordered]@{ ok = $false; error = $parsedReq.error })
                    continue
                }
                $targetId = ([string](Get-PropVal -Obj $parsedReq.body -Name "id" -Default "")).Trim().ToLowerInvariant()
                if ([string]::IsNullOrWhiteSpace($targetId) -or $targetId -notmatch $HostIdPattern) {
                    Send-JsonResponse -Stream $stream -StatusCode 400 -Data ([ordered]@{ ok = $false; error = "invalid id" })
                    continue
                }
                if (-not [string]::IsNullOrWhiteSpace([string]$hubRes.HubId) -and [string]::Equals($targetId, [string]$hubRes.HubId, [System.StringComparison]::OrdinalIgnoreCase)) {
                    Send-JsonResponse -Stream $stream -StatusCode 400 -Data (New-ErrorBody -Code "id_is_hub" -Message "ハブ自身にはメッセージトークンを発行しません（ハブ上の CLI は管理トークンを使います）")
                    continue
                }
                $hostsMap = Read-HostsMapOrdered
                if (-not $hostsMap.Contains($targetId)) {
                    Send-JsonResponse -Stream $stream -StatusCode 404 -Data ([ordered]@{ ok = $false; error = "host not found" })
                    continue
                }
                $msgIssue = Invoke-HostMessageTokenIssue -HostId $targetId -HostEntry $hostsMap[$targetId] -HubResult $hubRes
                Write-DashboardLog "Re-issued message token for '$targetId' (delivered=$($msgIssue["msgTokenDelivered"])) from $remoteIpStr"
                $issueOut = [ordered]@{ ok = $true; id = $targetId }
                foreach ($mk in @($msgIssue.Keys)) { $issueOut[$mk] = $msgIssue[$mk] }
                Send-JsonResponse -Stream $stream -StatusCode 200 -Data $issueOut
            }
            elseif ($method -eq "POST" -and $path -eq "/api/pending/dismiss") {
                if (-not $authorized) {
                    Write-DashboardLog "Unauthorized POST /api/pending/dismiss from $remoteIpStr"
                    Send-JsonResponse -Stream $stream -StatusCode 401 -Data ([ordered]@{ ok = $false; error = "unauthorized" })
                    continue
                }
                $parsedReq = Read-JsonRequestBody -Stream $stream -Headers $req.Headers
                if (-not $parsedReq.ok) {
                    Send-JsonResponse -Stream $stream -StatusCode $parsedReq.status -Data ([ordered]@{ ok = $false; error = $parsedReq.error })
                    continue
                }
                $pendingId = ([string](Get-PropVal -Obj $parsedReq.body -Name "pendingId" -Default "")).Trim()
                if ([string]::IsNullOrWhiteSpace($pendingId)) {
                    Send-JsonResponse -Stream $stream -StatusCode 400 -Data ([ordered]@{ ok = $false; error = "pendingId is required" })
                    continue
                }
                $pendingList = @(Read-PendingHostsList)
                $found = $false
                $remaining = New-Object System.Collections.Generic.List[object]
                foreach ($it in $pendingList) {
                    $itId = ([string](Get-PropVal -Obj $it -Name "pendingId" -Default "")).Trim()
                    if (-not $found -and $itId -eq $pendingId) {
                        $found = $true
                    } else {
                        $remaining.Add($it)
                    }
                }
                if (-not $found) {
                    Send-JsonResponse -Stream $stream -StatusCode 404 -Data ([ordered]@{ ok = $false; error = "pending host not found" })
                    continue
                }
                Save-PendingHostsList -Items $remaining.ToArray()
                $updatedPending = @(Get-PendingHostsForResponse -Authorized $authorized)
                Write-DashboardLog "Dismissed pendingId=$pendingId from $remoteIpStr"
                Send-JsonResponse -Stream $stream -StatusCode 200 -Data ([ordered]@{
                    ok = $true
                    dismissed = $pendingId
                    pendingHosts = @($updatedPending)
                })
            }
            elseif ($method -eq "POST" -and $path -eq "/api/peer-key") {
                if (-not $authorized) {
                    Write-DashboardLog "Unauthorized POST /api/peer-key from $remoteIpStr"
                    Send-JsonResponse -Stream $stream -StatusCode 401 -Data ([ordered]@{ ok = $false; error = "unauthorized" })
                    continue
                }
                $parsedReq = Read-JsonRequestBody -Stream $stream -Headers $req.Headers
                if (-not $parsedReq.ok) {
                    Send-JsonResponse -Stream $stream -StatusCode $parsedReq.status -Data ([ordered]@{ ok = $false; error = $parsedReq.error })
                    continue
                }
                $body = $parsedReq.body
                # Spec 2.1: hostId is required; the legacy role (new/old) is ignored.
                $hostId = ([string](Get-PropVal -Obj $body -Name "hostId" -Default "")).Trim().ToLowerInvariant()
                if ([string]::IsNullOrWhiteSpace($hostId)) {
                    Send-JsonResponse -Stream $stream -StatusCode 400 -Data (New-ErrorBody -Code "host_id_required" -Message "hostId を指定してください")
                    continue
                }
                if ($hostId -notmatch $HostIdPattern) {
                    Send-JsonResponse -Stream $stream -StatusCode 400 -Data ([ordered]@{ ok = $false; error = "invalid hostId format" })
                    continue
                }
                $pubKeyRaw = [string](Get-PropVal -Obj $body -Name "publicKey" -Default "")
                $pubKey = $pubKeyRaw.Trim()
                if ([string]::IsNullOrWhiteSpace($pubKey) -or $pubKey.Contains("`r") -or $pubKey.Contains("`n") -or ($pubKey -notmatch $SshPubKeyPattern)) {
                    Send-JsonResponse -Stream $stream -StatusCode 400 -Data ([ordered]@{ ok = $false; error = "invalid ssh public key format" })
                    continue
                }
                $savedPath = Save-PeerPublicKey -HostId $hostId -PublicKey $pubKey
                $regCmd = Get-RegisterCommand -KeyPath $savedPath
                Write-DashboardLog "Saved public key for host '$hostId' to $savedPath from $remoteIpStr"
                Send-JsonResponse -Stream $stream -StatusCode 200 -Data ([ordered]@{
                    ok = $true
                    hostId = $hostId
                    savedPath = $savedPath
                    registerCommand = $regCmd
                })
            }
            elseif ($method -eq "POST" -and $path -eq "/api/hosts/add") {
                if (-not $authorized) {
                    Write-DashboardLog "Unauthorized POST /api/hosts/add from $remoteIpStr"
                    Send-JsonResponse -Stream $stream -StatusCode 401 -Data ([ordered]@{ ok = $false; error = "unauthorized" })
                    continue
                }
                $parsedReq = Read-JsonRequestBody -Stream $stream -Headers $req.Headers
                if (-not $parsedReq.ok) {
                    Send-JsonResponse -Stream $stream -StatusCode $parsedReq.status -Data ([ordered]@{ ok = $false; error = $parsedReq.error })
                    continue
                }
                $body = $parsedReq.body
                $hasBodyProp = {
                    param($Obj, [string]$PropName)
                    if ($null -eq $Obj) { return $false }
                    if ($Obj -is [System.Collections.IDictionary]) { return $Obj.Contains($PropName) -and $null -ne $Obj[$PropName] }
                    $p = $Obj.PSObject.Properties[$PropName]
                    return ($null -ne $p -and $null -ne $p.Value)
                }
                $newId = ([string](Get-PropVal -Obj $body -Name "id" -Default "")).Trim().ToLowerInvariant()
                if ($newId -notmatch $NewHostIdPattern) {
                    Send-JsonResponse -Stream $stream -StatusCode 400 -Data ([ordered]@{ ok = $false; error = "invalid id (must match ^[a-z0-9][a-z0-9-]{1,31}$)" })
                    continue
                }
                $platform = ([string](Get-PropVal -Obj $body -Name "platform" -Default "")).Trim().ToLowerInvariant()
                if ($platform -ne "windows" -and $platform -ne "linux") {
                    Send-JsonResponse -Stream $stream -StatusCode 400 -Data ([ordered]@{ ok = $false; error = "invalid platform (must be windows or linux)" })
                    continue
                }
                $user = ([string](Get-PropVal -Obj $body -Name "user" -Default "")).Trim()
                if ($user -notmatch $UserNamePattern) {
                    Send-JsonResponse -Stream $stream -StatusCode 400 -Data ([ordered]@{ ok = $false; error = "invalid user (must match ^[A-Za-z0-9._-]{1,32}$)" })
                    continue
                }
                $lan = ([string](Get-PropVal -Obj $body -Name "lan" -Default "")).Trim()
                $tailscale = ([string](Get-PropVal -Obj $body -Name "tailscale" -Default "")).Trim()
                if ([string]::IsNullOrWhiteSpace($lan) -and [string]::IsNullOrWhiteSpace($tailscale)) {
                    Send-JsonResponse -Stream $stream -StatusCode 400 -Data ([ordered]@{ ok = $false; error = "lan or tailscale is required" })
                    continue
                }
                if (-not [string]::IsNullOrWhiteSpace($lan) -and $lan -notmatch '^[A-Za-z0-9.\-:]+$') {
                    Send-JsonResponse -Stream $stream -StatusCode 400 -Data ([ordered]@{ ok = $false; error = "invalid lan address" })
                    continue
                }
                if (-not [string]::IsNullOrWhiteSpace($tailscale) -and $tailscale -notmatch '^[A-Za-z0-9._\-]+$') {
                    Send-JsonResponse -Stream $stream -StatusCode 400 -Data ([ordered]@{ ok = $false; error = "invalid tailscale hostname" })
                    continue
                }

                # Spec 1.5: role may be given explicitly (hub|peer). "hub" only when no hub is configured
                # (or when re-stating the current hub, e.g. adding role:"hub" to the legacy hub row).
                $roleReq = ""
                if (& $hasBodyProp $body "role") {
                    $roleReq = ([string](Get-PropVal -Obj $body -Name "role" -Default "")).Trim().ToLowerInvariant()
                    if ($roleReq -ne "hub" -and $roleReq -ne "peer") {
                        Send-JsonResponse -Stream $stream -StatusCode 400 -Data (New-ErrorBody -Code "invalid_role" -Message "role は hub か peer を指定してください")
                        continue
                    }
                    $isCurrentHub = (-not [string]::IsNullOrWhiteSpace([string]$hubRes.HubId)) -and [string]::Equals($newId, [string]$hubRes.HubId, [System.StringComparison]::OrdinalIgnoreCase)
                    if ($roleReq -eq "hub" -and [string]$hubRes.Status -ne "none" -and -not $isCurrentHub) {
                        Send-JsonResponse -Stream $stream -StatusCode 409 -Data (New-ErrorBody -Code "hub_already_exists" -Message "ハブは既に設定されています（$([string]$hubRes.HubId)）")
                        continue
                    }
                }

                $hostname = ([string](Get-PropVal -Obj $body -Name "hostname" -Default "")).Trim()
                $mac = ([string](Get-PropVal -Obj $body -Name "mac" -Default "")).Trim()
                $osLabel = ([string](Get-PropVal -Obj $body -Name "os" -Default "")).Trim()

                $enginesProp = Get-PropVal -Obj $body -Name "engines" -Default $null
                $engines = @()
                if ($null -ne $enginesProp) {
                    foreach ($e in @($enginesProp)) {
                        $es = ([string]$e).Trim()
                        if (-not [string]::IsNullOrWhiteSpace($es)) { $engines += $es }
                    }
                }
                $remoteSshProp = Get-PropVal -Obj $body -Name "antigravityRemoteSsh" -Default $null

                $pubKeyRaw = ([string](Get-PropVal -Obj $body -Name "publicKey" -Default "")).Trim()
                $hasPubKey = (-not [string]::IsNullOrWhiteSpace($pubKeyRaw))
                if ($hasPubKey) {
                    if ($pubKeyRaw.Contains("`r") -or $pubKeyRaw.Contains("`n") -or ($pubKeyRaw -notmatch $SshPubKeyPattern)) {
                        Send-JsonResponse -Stream $stream -StatusCode 400 -Data ([ordered]@{ ok = $false; error = "invalid ssh public key format" })
                        continue
                    }
                }

                $hostsMap = Read-HostsMapOrdered
                if ($hostsMap.Contains($newId)) {
                    # Spec 1.5 (M-1): update only the keys present in the request; role and other keys stay.
                    $entry = $hostsMap[$newId]
                    $entry["platform"] = $platform
                    $entry["user"] = $user
                    if (& $hasBodyProp $body "lan") { $entry["lan"] = $lan }
                    if (& $hasBodyProp $body "tailscale") { $entry["tailscale"] = $tailscale }
                    if (-not [string]::IsNullOrWhiteSpace($hostname)) { $entry["hostname"] = $hostname }
                    if (& $hasBodyProp $body "mac") { $entry["mac"] = $mac }
                    if (-not [string]::IsNullOrWhiteSpace($osLabel)) { $entry["os"] = $osLabel }
                    if ($engines.Count -gt 0) { $entry["engines"] = @($engines) }
                    if ($null -ne $remoteSshProp) { $entry["antigravityRemoteSsh"] = [bool]$remoteSshProp }
                    if (-not [string]::IsNullOrWhiteSpace($roleReq)) { $entry["role"] = $roleReq }
                } else {
                    if ([string]::IsNullOrWhiteSpace($hostname)) { $hostname = $newId }
                    if ([string]::IsNullOrWhiteSpace($osLabel)) {
                        $osLabel = if ($platform -eq "linux") { "Linux" } else { "Windows" }
                    }
                    if ($engines.Count -eq 0) { $engines = @("agy", "claude", "cursor") }
                    $remoteSsh = if ($null -eq $remoteSshProp) { ($platform -eq "linux") } else { [bool]$remoteSshProp }
                    $entry = [ordered]@{
                        hostname = $hostname
                        user = $user
                        platform = $platform
                        role = if ([string]::IsNullOrWhiteSpace($roleReq)) { "peer" } else { $roleReq }
                        lan = $lan
                        tailscale = $tailscale
                        mac = $mac
                        os = $osLabel
                        antigravityRemoteSsh = $remoteSsh
                        engines = @($engines)
                    }
                }
                $hostsMap[$newId] = $entry
                Save-HostsMapOrdered -HostsMap $hostsMap

                $regCmd = ""
                if ($hasPubKey) {
                    $savedPath = Save-PeerPublicKey -HostId $newId -PublicKey $pubKeyRaw
                    $regCmd = Get-RegisterCommand -KeyPath $savedPath
                    Write-DashboardLog "Saved public key for new/updated host '$newId' at $savedPath"
                } else {
                    $existingKeyPath = Get-KeyFilePath -HostId $newId
                    if (Test-Path -LiteralPath $existingKeyPath -PathType Leaf) {
                        $regCmd = Get-RegisterCommand -KeyPath $existingKeyPath
                    }
                }

                $sshSynced = Invoke-SyncSshConfig
                $updatedHosts = @(Get-HostsStatusList -Authorized $authorized)
                Write-DashboardLog "Added/updated host '$newId' (platform=$platform, sshSynced=$sshSynced) from $remoteIpStr"
                Send-JsonResponse -Stream $stream -StatusCode 200 -Data ([ordered]@{
                    ok = $true
                    id = $newId
                    hosts = @($updatedHosts)
                    registerCommand = $regCmd
                    sshConfigSynced = $sshSynced
                })
            }
            elseif ($method -eq "POST" -and $path -eq "/api/hosts/remove") {
                if (-not $authorized) {
                    Write-DashboardLog "Unauthorized POST /api/hosts/remove from $remoteIpStr"
                    Send-JsonResponse -Stream $stream -StatusCode 401 -Data ([ordered]@{ ok = $false; error = "unauthorized" })
                    continue
                }
                $parsedReq = Read-JsonRequestBody -Stream $stream -Headers $req.Headers
                if (-not $parsedReq.ok) {
                    Send-JsonResponse -Stream $stream -StatusCode $parsedReq.status -Data ([ordered]@{ ok = $false; error = $parsedReq.error })
                    continue
                }
                $targetId = ([string](Get-PropVal -Obj $parsedReq.body -Name "id" -Default "")).Trim().ToLowerInvariant()
                if ([string]::IsNullOrWhiteSpace($targetId)) {
                    Send-JsonResponse -Stream $stream -StatusCode 400 -Data ([ordered]@{ ok = $false; error = "id is required" })
                    continue
                }
                $isHubTarget = (-not [string]::IsNullOrWhiteSpace([string]$hubRes.HubId)) -and [string]::Equals($targetId, [string]$hubRes.HubId, [System.StringComparison]::OrdinalIgnoreCase)
                if ($isHubTarget) {
                    Send-JsonResponse -Stream $stream -StatusCode 409 -Data (New-ErrorBody -Code "cannot_remove_hub" -Message "ハブ（$targetId）は削除できません")
                    continue
                }
                $hostsMap = Read-HostsMapOrdered
                if (-not $hostsMap.Contains($targetId)) {
                    Send-JsonResponse -Stream $stream -StatusCode 404 -Data ([ordered]@{ ok = $false; error = "host not found" })
                    continue
                }
                $targetRole = ([string](Get-PropVal -Obj $hostsMap[$targetId] -Name "role" -Default "peer")).Trim().ToLowerInvariant()
                if ($targetRole -eq "hub") {
                    Send-JsonResponse -Stream $stream -StatusCode 409 -Data (New-ErrorBody -Code "cannot_remove_hub" -Message "role が hub のホスト（$targetId）は削除できません")
                    continue
                }
                $hostsMap.Remove($targetId)
                Save-HostsMapOrdered -HostsMap $hostsMap
                # Spec 1.5 (B-2): also drop the stored peer key and its message token so the PC can enroll again.
                $keyRemoved = $false
                if ($targetId -match $HostIdPattern) {
                    $keyFile = Get-KeyFilePath -HostId $targetId
                    if (Test-Path -LiteralPath $keyFile -PathType Leaf) {
                        try {
                            Remove-Item -LiteralPath $keyFile -Force
                            $keyRemoved = $true
                        } catch {
                            Write-DashboardLog "WARN: failed to remove key file ${keyFile}: $($_.Exception.Message)"
                        }
                    }
                }
                $msgTokenRevoke = Remove-HostMessageToken -HostId $targetId
                $sshSynced = Invoke-SyncSshConfig
                Write-DashboardLog "Removed host '$targetId' (keyRemoved=$keyRemoved, msgTokenRevoke=$msgTokenRevoke, sshSynced=$sshSynced) from $remoteIpStr"
                Send-JsonResponse -Stream $stream -StatusCode 200 -Data ([ordered]@{
                    ok = $true
                    removed = $targetId
                    sshConfigSynced = $sshSynced
                    msgTokenRevoked = ($msgTokenRevoke -ne "failed")
                    msgTokenRevoke = $msgTokenRevoke
                })
            }
            elseif ($method -eq "POST" -and $path -eq "/api/refresh-quota") {
                if (-not $authorized) {
                    Write-DashboardLog "Unauthorized POST /api/refresh-quota from $remoteIpStr"
                    Send-JsonResponse -Stream $stream -StatusCode 401 -Data ([ordered]@{ ok = $false; error = "unauthorized" })
                    continue
                }
                if (-not (Test-Path -LiteralPath $CapabilityModulePath -PathType Leaf)) {
                    Send-JsonResponse -Stream $stream -StatusCode 500 -Data ([ordered]@{ ok = $false; error = "Capability.psm1 not found" })
                    continue
                }
                Write-DashboardLog "Refreshing quota capabilities requested by $remoteIpStr"
                Import-Module $CapabilityModulePath -Force -DisableNameChecking | Out-Null
                $caps = @(Get-AllCapabilities -Fresh)
                Send-JsonResponse -Stream $stream -StatusCode 200 -Data ([ordered]@{
                    ok = $true
                    generatedAt = (Get-Date).ToUniversalTime().ToString("yyyy-MM-ddTHH:mm:ssZ")
                    capabilities = @($caps)
                })
            }
            elseif ($method -eq "POST" -and $path -eq "/api/hosts/probe") {
                if (-not $authorized) {
                    Write-DashboardLog "Unauthorized POST /api/hosts/probe from $remoteIpStr"
                    Send-JsonResponse -Stream $stream -StatusCode 401 -Data ([ordered]@{ ok = $false; error = "unauthorized" })
                    continue
                }
                $parsedReq = Read-JsonRequestBody -Stream $stream -Headers $req.Headers
                if (-not $parsedReq.ok) {
                    Send-JsonResponse -Stream $stream -StatusCode $parsedReq.status -Data ([ordered]@{ ok = $false; error = $parsedReq.error })
                    continue
                }
                $targetId = ([string](Get-PropVal -Obj $parsedReq.body -Name "id" -Default "")).Trim().ToLowerInvariant()
                if ([string]::IsNullOrWhiteSpace($targetId)) {
                    Send-JsonResponse -Stream $stream -StatusCode 400 -Data ([ordered]@{ ok = $false; error = "id is required" })
                    continue
                }
                $hostsMap = Read-HostsMapOrdered
                if (-not $hostsMap.Contains($targetId)) {
                    Send-JsonResponse -Stream $stream -StatusCode 404 -Data ([ordered]@{ ok = $false; error = "host not found" })
                    continue
                }
                $hObj = $hostsMap[$targetId]
                $lanAddr = ([string](Get-PropVal -Obj $hObj -Name "lan" -Default "")).Trim()
                $tsAddr = ([string](Get-PropVal -Obj $hObj -Name "tailscale" -Default "")).Trim()
                $lanRes = if (-not [string]::IsNullOrWhiteSpace($lanAddr)) { Measure-TcpPortProbe -HostAddress $lanAddr -TargetPort 22 -TimeoutMs 800 } else { @{ reachable = $false; ms = $null } }
                $tsRes = if (-not [string]::IsNullOrWhiteSpace($tsAddr)) { Measure-TcpPortProbe -HostAddress $tsAddr -TargetPort 22 -TimeoutMs 800 } else { @{ reachable = $false; ms = $null } }
                $lanOk = [bool]$lanRes.reachable
                $tsOk = [bool]$tsRes.reachable
                $bestTransport = if ($lanOk) { "lan" } elseif ($tsOk) { "tailscale" } else { "none" }
                Send-JsonResponse -Stream $stream -StatusCode 200 -Data ([ordered]@{
                    ok = $true
                    id = $targetId
                    lan = [ordered]@{ address = $lanAddr; reachable = $lanOk; ms = $lanRes.ms }
                    tailscale = [ordered]@{ address = $tsAddr; reachable = $tsOk; ms = $tsRes.ms }
                    reachable = ($lanOk -or $tsOk)
                    bestTransport = $bestTransport
                })
            }
            elseif ($method -eq "POST" -and $path -eq "/api/hosts/wake") {
                if (-not $authorized) {
                    Write-DashboardLog "Unauthorized POST /api/hosts/wake from $remoteIpStr"
                    Send-JsonResponse -Stream $stream -StatusCode 401 -Data ([ordered]@{ ok = $false; error = "unauthorized" })
                    continue
                }
                $parsedReq = Read-JsonRequestBody -Stream $stream -Headers $req.Headers
                if (-not $parsedReq.ok) {
                    Send-JsonResponse -Stream $stream -StatusCode $parsedReq.status -Data ([ordered]@{ ok = $false; error = $parsedReq.error })
                    continue
                }
                $targetId = ([string](Get-PropVal -Obj $parsedReq.body -Name "id" -Default "")).Trim().ToLowerInvariant()
                if ([string]::IsNullOrWhiteSpace($targetId) -or ($targetId -notmatch $HostIdPattern)) {
                    Send-JsonResponse -Stream $stream -StatusCode 400 -Data ([ordered]@{ ok = $false; error = "invalid id" })
                    continue
                }
                $hostsMap = Read-HostsMapOrdered
                if (-not $hostsMap.Contains($targetId)) {
                    Send-JsonResponse -Stream $stream -StatusCode 404 -Data ([ordered]@{ ok = $false; error = "host not found" })
                    continue
                }
                $macAddr = ([string](Get-PropVal -Obj $hostsMap[$targetId] -Name "mac" -Default "")).Trim()
                if ([string]::IsNullOrWhiteSpace($macAddr)) {
                    Send-JsonResponse -Stream $stream -StatusCode 400 -Data ([ordered]@{ ok = $false; error = "mac address not configured" })
                    continue
                }
                if (-not (Test-Path -LiteralPath $PcScriptPath -PathType Leaf)) {
                    Send-JsonResponse -Stream $stream -StatusCode 500 -Data ([ordered]@{ ok = $false; error = "pc.ps1 not found" })
                    continue
                }
                $wakeArgs = "-NoProfile -ExecutionPolicy Bypass -File `"$PcScriptPath`" wake $targetId"
                $wakeRes = Invoke-PowerShellSync -Arguments $wakeArgs -TimeoutMs 10000
                if ($wakeRes.ExitCode -eq 0) {
                    Write-DashboardLog "Sent Wake-on-LAN for host '$targetId' requested by $remoteIpStr"
                    Send-JsonResponse -Stream $stream -StatusCode 200 -Data ([ordered]@{
                        ok = $true
                        id = $targetId
                        output = ($wakeRes.Stdout).Trim()
                    })
                } else {
                    $errMsg = ($wakeRes.Stderr).Trim()
                    if ([string]::IsNullOrWhiteSpace($errMsg)) { $errMsg = ($wakeRes.Stdout).Trim() }
                    if ([string]::IsNullOrWhiteSpace($errMsg)) { $errMsg = "wake failed with exit code $($wakeRes.ExitCode)" }
                    Write-DashboardLog "Wake-on-LAN failed for host '$targetId': $errMsg"
                    Send-JsonResponse -Stream $stream -StatusCode 500 -Data ([ordered]@{ ok = $false; error = $errMsg })
                }
            }
            elseif ($method -eq "POST" -and $path -eq "/api/hosts/ide") {
                if (-not $authorized) {
                    Write-DashboardLog "Unauthorized POST /api/hosts/ide from $remoteIpStr"
                    Send-JsonResponse -Stream $stream -StatusCode 401 -Data ([ordered]@{ ok = $false; error = "unauthorized" })
                    continue
                }
                if (-not $isLocal) {
                    Write-DashboardLog "Rejected non-local POST /api/hosts/ide from $remoteIpStr"
                    Send-JsonResponse -Stream $stream -StatusCode 403 -Data ([ordered]@{ ok = $false; error = "local-only action" })
                    continue
                }
                $parsedReq = Read-JsonRequestBody -Stream $stream -Headers $req.Headers
                if (-not $parsedReq.ok) {
                    Send-JsonResponse -Stream $stream -StatusCode $parsedReq.status -Data ([ordered]@{ ok = $false; error = $parsedReq.error })
                    continue
                }
                $targetId = ([string](Get-PropVal -Obj $parsedReq.body -Name "id" -Default "")).Trim().ToLowerInvariant()
                if ([string]::IsNullOrWhiteSpace($targetId) -or ($targetId -notmatch $HostIdPattern)) {
                    Send-JsonResponse -Stream $stream -StatusCode 400 -Data ([ordered]@{ ok = $false; error = "invalid id" })
                    continue
                }
                $hostsMap = Read-HostsMapOrdered
                if (-not $hostsMap.Contains($targetId)) {
                    Send-JsonResponse -Stream $stream -StatusCode 404 -Data ([ordered]@{ ok = $false; error = "host not found" })
                    continue
                }
                $hObj = $hostsMap[$targetId]
                $platform = ([string](Get-PropVal -Obj $hObj -Name "platform" -Default "windows")).Trim().ToLowerInvariant()
                $remoteSshRaw = Get-PropVal -Obj $hObj -Name "antigravityRemoteSsh" -Default $null
                $remoteSsh = if ($null -ne $remoteSshRaw) { [bool]$remoteSshRaw } else { ($platform -eq "linux") }
                if (-not ($platform -eq "linux" -or $remoteSsh -eq $true)) {
                    Send-JsonResponse -Stream $stream -StatusCode 400 -Data ([ordered]@{ ok = $false; error = "Antigravity Remote SSH is only supported for Linux hosts" })
                    continue
                }
                $remotePath = ([string](Get-PropVal -Obj $parsedReq.body -Name "remotePath" -Default "")).Trim()
                if (-not [string]::IsNullOrWhiteSpace($remotePath) -and ($remotePath -notmatch '^[A-Za-z0-9._/\-~ ]{1,256}$')) {
                    Send-JsonResponse -Stream $stream -StatusCode 400 -Data ([ordered]@{ ok = $false; error = "invalid remotePath" })
                    continue
                }
                if (-not (Test-Path -LiteralPath $PcScriptPath -PathType Leaf)) {
                    Send-JsonResponse -Stream $stream -StatusCode 500 -Data ([ordered]@{ ok = $false; error = "pc.ps1 not found" })
                    continue
                }
                $ideArgs = "-NoProfile -ExecutionPolicy Bypass -File `"$PcScriptPath`" ide $targetId"
                if (-not [string]::IsNullOrWhiteSpace($remotePath)) {
                    $ideArgs += " `"$remotePath`""
                }
                Start-Process -FilePath "powershell.exe" -ArgumentList $ideArgs -WindowStyle Hidden | Out-Null
                Write-DashboardLog "Launched Antigravity Remote SSH for host '$targetId' requested by $remoteIpStr"
                Send-JsonResponse -Stream $stream -StatusCode 200 -Data ([ordered]@{
                    ok = $true
                    id = $targetId
                    message = "Antigravity Remote SSH を起動しました"
                })
            }
            elseif ($method -eq "POST" -and $path -eq "/api/hosts/gui") {
                if (-not $authorized) {
                    Write-DashboardLog "Unauthorized POST /api/hosts/gui from $remoteIpStr"
                    Send-JsonResponse -Stream $stream -StatusCode 401 -Data ([ordered]@{ ok = $false; error = "unauthorized" })
                    continue
                }
                if (-not $isLocal) {
                    Write-DashboardLog "Rejected non-local POST /api/hosts/gui from $remoteIpStr"
                    Send-JsonResponse -Stream $stream -StatusCode 403 -Data ([ordered]@{ ok = $false; error = "local-only action" })
                    continue
                }
                $parsedReq = Read-JsonRequestBody -Stream $stream -Headers $req.Headers
                if (-not $parsedReq.ok) {
                    Send-JsonResponse -Stream $stream -StatusCode $parsedReq.status -Data ([ordered]@{ ok = $false; error = $parsedReq.error })
                    continue
                }
                $targetId = ([string](Get-PropVal -Obj $parsedReq.body -Name "id" -Default "")).Trim().ToLowerInvariant()
                if ([string]::IsNullOrWhiteSpace($targetId) -or ($targetId -notmatch $HostIdPattern)) {
                    Send-JsonResponse -Stream $stream -StatusCode 400 -Data ([ordered]@{ ok = $false; error = "invalid id" })
                    continue
                }
                $hostsMap = Read-HostsMapOrdered
                if (-not $hostsMap.Contains($targetId)) {
                    Send-JsonResponse -Stream $stream -StatusCode 404 -Data ([ordered]@{ ok = $false; error = "host not found" })
                    continue
                }
                $hObj = $hostsMap[$targetId]
                $targetRole = ([string](Get-PropVal -Obj $hObj -Name "role" -Default "peer")).Trim().ToLowerInvariant()
                $targetHostname = ([string](Get-PropVal -Obj $hObj -Name "hostname" -Default "")).Trim()
                $isTargetHub = (-not [string]::IsNullOrWhiteSpace([string]$hubRes.HubId)) -and [string]::Equals($targetId, [string]$hubRes.HubId, [System.StringComparison]::OrdinalIgnoreCase)
                $isTargetLocal = $isTargetHub -or ($targetRole -eq "hub") -or (Test-ServerIsSelfHost -HostId $targetId -Hostname $targetHostname -SelfHostId (Get-ServerSelfHostId))
                if ($isTargetLocal) {
                    Send-JsonResponse -Stream $stream -StatusCode 400 -Data ([ordered]@{ ok = $false; error = "cannot launch GUI connection to hub/local host" })
                    continue
                }
                $rdp = [bool](Get-PropVal -Obj $parsedReq.body -Name "rdp" -Default $false)
                $force = [bool](Get-PropVal -Obj $parsedReq.body -Name "force" -Default $false)
                if ($rdp) {
                    if (-not (Test-Path -LiteralPath $PcScriptPath -PathType Leaf)) {
                        Send-JsonResponse -Stream $stream -StatusCode 500 -Data ([ordered]@{ ok = $false; error = "pc.ps1 not found" })
                        continue
                    }
                    $guiArgs = "-NoProfile -ExecutionPolicy Bypass -File `"$PcScriptPath`" gui $targetId -Rdp"
                    Start-Process -FilePath "powershell.exe" -ArgumentList $guiArgs -WindowStyle Hidden | Out-Null
                    Write-DashboardLog "Launched GUI connection for host '$targetId' (rdp=True) requested by $remoteIpStr"
                    Send-JsonResponse -Stream $stream -StatusCode 200 -Data ([ordered]@{
                        ok = $true
                        id = $targetId
                        autoLogin = $false
                        message = "GUI (RDP) 接続を起動しました"
                    })
                    continue
                }

                $lanAddr = ([string](Get-PropVal -Obj $hObj -Name "lan" -Default "")).Trim()
                $tsAddr = ([string](Get-PropVal -Obj $hObj -Name "tailscale" -Default "")).Trim()
                if ([string]::IsNullOrWhiteSpace($lanAddr) -and [string]::IsNullOrWhiteSpace($tsAddr)) {
                    Send-JsonResponse -Stream $stream -StatusCode 400 -Data ([ordered]@{ ok = $false; error = "target host has no lan or tailscale address configured" })
                    continue
                }

                $addr = ""
                if ($force) {
                    if (-not [string]::IsNullOrWhiteSpace($lanAddr)) {
                        $addr = $lanAddr
                    } else {
                        $addr = $tsAddr
                    }
                } else {
                    if (-not [string]::IsNullOrWhiteSpace($lanAddr) -and (Test-TcpPortFast -HostAddress $lanAddr -TargetPort 21118 -TimeoutMs 2000)) {
                        $addr = $lanAddr
                    } elseif (-not [string]::IsNullOrWhiteSpace($tsAddr) -and (Test-TcpPortFast -HostAddress $tsAddr -TargetPort 21118 -TimeoutMs 2000)) {
                        $addr = $tsAddr
                    }
                    if ([string]::IsNullOrWhiteSpace($addr)) {
                        $triedAddrs = @()
                        if (-not [string]::IsNullOrWhiteSpace($lanAddr)) { $triedAddrs += $lanAddr }
                        if (-not [string]::IsNullOrWhiteSpace($tsAddr)) { $triedAddrs += $tsAddr }
                        $triedStr = $triedAddrs -join ", "
                        $errDetail = "RustDesk (TCP 21118) へ接続できませんでした ($triedStr)。対象 PC の RustDesk サービスと直接 IP アクセスを確認してください。修復コマンド: pc gui-pw setup $targetId"
                        Write-DashboardLog "RustDesk TCP 21118 unreachable for host '$targetId' ($triedStr) requested by $remoteIpStr"
                        Send-JsonResponse -Stream $stream -StatusCode 502 -Data ([ordered]@{
                            ok = $false
                            id = $targetId
                            error = $errDetail
                            remediation = "pc gui-pw setup $targetId"
                        })
                        continue
                    }
                }

                $rdPath = $null
                $rdCmd = Get-Command rustdesk.exe -ErrorAction SilentlyContinue
                if ($null -ne $rdCmd -and -not [string]::IsNullOrWhiteSpace($rdCmd.Source)) {
                    $rdPath = $rdCmd.Source
                } elseif (Test-Path -LiteralPath "C:\Program Files\RustDesk\rustdesk.exe" -PathType Leaf) {
                    $rdPath = "C:\Program Files\RustDesk\rustdesk.exe"
                }
                if ([string]::IsNullOrWhiteSpace($rdPath)) {
                    Write-DashboardLog "RustDesk executable not found for host '$targetId' requested by $remoteIpStr"
                    Send-JsonResponse -Stream $stream -StatusCode 500 -Data ([ordered]@{
                        ok = $false
                        id = $targetId
                        error = "rustdesk.exe が見つかりません (PATH または C:\Program Files\RustDesk\rustdesk.exe を確認してください)"
                    })
                    continue
                }

                $rdPwMap = Read-RustDeskPasswordMap
                $rdPw = ""
                if ($rdPwMap.ContainsKey($targetId) -and $null -ne $rdPwMap[$targetId]) {
                    $rdPw = [string]$rdPwMap[$targetId].password
                }
                if ([string]::IsNullOrWhiteSpace($rdPw)) {
                    if (Test-Path -LiteralPath $PcScriptPath -PathType Leaf) {
                        Write-DashboardLog "Auto-provisioning RustDesk permanent password for host '$targetId' before GUI launch"
                        try {
                            $autoSetupArgs = "-NoProfile -ExecutionPolicy Bypass -File `"$PcScriptPath`" gui-pw setup $targetId"
                            $autoSetupRes = Invoke-PowerShellSync -Arguments $autoSetupArgs -TimeoutMs 60000
                            if ($autoSetupRes.ExitCode -eq 0) {
                                Write-DashboardLog "Auto-provisioned RustDesk permanent password for host '$targetId'"
                                $rdPwMap = Read-RustDeskPasswordMap
                                if ($rdPwMap.ContainsKey($targetId) -and $null -ne $rdPwMap[$targetId]) {
                                    $rdPw = [string]$rdPwMap[$targetId].password
                                }
                            } else {
                                $warnDetail = ($autoSetupRes.Stderr).Trim()
                                if ([string]::IsNullOrWhiteSpace($warnDetail)) { $warnDetail = ($autoSetupRes.Stdout).Trim() }
                                Write-DashboardLog "WARN: Auto-provisioning RustDesk password failed for host '$targetId' (exit=$($autoSetupRes.ExitCode)): $warnDetail"
                            }
                        } catch {
                            Write-DashboardLog "WARN: Auto-provisioning RustDesk password threw for host '$targetId': $($_.Exception.Message)"
                        }
                    } else {
                        Write-DashboardLog "WARN: Skipping RustDesk password auto-provisioning for host '$targetId' because pc.ps1 was not found"
                    }
                }
                if (-not [string]::IsNullOrWhiteSpace($rdPw)) {
                    Start-Process -FilePath $rdPath -ArgumentList @('--connect', $addr, '--password', $rdPw) | Out-Null
                    $autoLogin = $true
                } else {
                    Start-Process -FilePath $rdPath -ArgumentList @('--connect', $addr) | Out-Null
                    $autoLogin = $false
                }
                Write-DashboardLog "Launched RustDesk GUI for host '$targetId' (addr=$addr, autoLogin=$autoLogin, force=$force) requested by $remoteIpStr"
                Send-JsonResponse -Stream $stream -StatusCode 200 -Data ([ordered]@{
                    ok = $true
                    id = $targetId
                    autoLogin = $autoLogin
                    message = "GUI 接続を起動しました"
                })
            }
            elseif ($method -eq "POST" -and $path -eq "/api/hosts/rustdesk-password/setup") {
                if (-not $authorized) {
                    Write-DashboardLog "Unauthorized POST /api/hosts/rustdesk-password/setup from $remoteIpStr"
                    Send-JsonResponse -Stream $stream -StatusCode 401 -Data ([ordered]@{ ok = $false; error = "unauthorized" })
                    continue
                }
                # Same rule as reveal: loopback or Tailscale, so a missing password can be fixed while away.
                if (-not $isLocal -and -not (Test-IsTailscaleClient $remoteIpObj)) {
                    Write-DashboardLog "Rejected non-local POST /api/hosts/rustdesk-password/setup from $remoteIpStr"
                    Send-JsonResponse -Stream $stream -StatusCode 403 -Data (New-ErrorBody -Code "local_only" -Message "RustDesk パスワードは、ハブ PC の画面か Tailscale 経由で開いたときだけ設定できます")
                    continue
                }
                $parsedReq = Read-JsonRequestBody -Stream $stream -Headers $req.Headers
                if (-not $parsedReq.ok) {
                    Send-JsonResponse -Stream $stream -StatusCode $parsedReq.status -Data ([ordered]@{ ok = $false; error = $parsedReq.error })
                    continue
                }
                $targetId = ([string](Get-PropVal -Obj $parsedReq.body -Name "id" -Default "")).Trim().ToLowerInvariant()
                if ([string]::IsNullOrWhiteSpace($targetId) -or ($targetId -notmatch $HostIdPattern)) {
                    Send-JsonResponse -Stream $stream -StatusCode 400 -Data ([ordered]@{ ok = $false; error = "invalid id" })
                    continue
                }
                $hostsMap = Read-HostsMapOrdered
                if (-not $hostsMap.Contains($targetId)) {
                    Send-JsonResponse -Stream $stream -StatusCode 404 -Data ([ordered]@{ ok = $false; error = "host not found" })
                    continue
                }
                if (-not (Test-Path -LiteralPath $PcScriptPath -PathType Leaf)) {
                    Send-JsonResponse -Stream $stream -StatusCode 500 -Data ([ordered]@{ ok = $false; error = "pc.ps1 not found" })
                    continue
                }
                $rotate = [bool](Get-PropVal -Obj $parsedReq.body -Name "rotate" -Default $false)
                $setupArgs = "-NoProfile -ExecutionPolicy Bypass -File `"$PcScriptPath`" gui-pw setup $targetId"
                if ($rotate) {
                    $setupArgs += " -Rotate"
                }
                $setupRes = Invoke-PowerShellSync -Arguments $setupArgs -TimeoutMs 60000
                if ($setupRes.ExitCode -eq 0) {
                    Write-DashboardLog "Configured RustDesk permanent password for host '$targetId' (rotate=$rotate) requested by $remoteIpStr"
                    Send-JsonResponse -Stream $stream -StatusCode 200 -Data ([ordered]@{
                        ok = $true
                        id = $targetId
                        message = "RustDesk 固定パスワードを設定しました"
                    })
                } else {
                    $errMsg = ($setupRes.Stderr).Trim()
                    if ([string]::IsNullOrWhiteSpace($errMsg)) { $errMsg = ($setupRes.Stdout).Trim() }
                    if ([string]::IsNullOrWhiteSpace($errMsg)) { $errMsg = "gui-pw setup failed with exit code $($setupRes.ExitCode)" }
                    Write-DashboardLog "Failed to configure RustDesk permanent password for host '$targetId' (rotate=$rotate, exit=$($setupRes.ExitCode)) requested by $remoteIpStr"
                    Send-JsonResponse -Stream $stream -StatusCode 500 -Data ([ordered]@{
                        ok = $false
                        error = $errMsg
                    })
                }
            }
            elseif ($method -eq "POST" -and $path -eq "/api/hosts/rustdesk-password/reveal") {
                if (-not $authorized) {
                    Write-DashboardLog "Unauthorized POST /api/hosts/rustdesk-password/reveal from $remoteIpStr"
                    Send-JsonResponse -Stream $stream -StatusCode 401 -Data ([ordered]@{ ok = $false; error = "unauthorized" })
                    continue
                }
                # Spec 4.4: only over loopback or Tailscale (encrypted). Plain HTTP over the LAN could be sniffed.
                if (-not $isLocal -and -not (Test-IsTailscaleClient $remoteIpObj)) {
                    Write-DashboardLog "Rejected non-local POST /api/hosts/rustdesk-password/reveal from $remoteIpStr"
                    Send-JsonResponse -Stream $stream -StatusCode 403 -Data (New-ErrorBody -Code "local_only" -Message "RustDesk パスワードは、ハブ PC の画面か Tailscale 経由で開いたときだけ取得できます")
                    continue
                }
                $parsedReq = Read-JsonRequestBody -Stream $stream -Headers $req.Headers
                if (-not $parsedReq.ok) {
                    Send-JsonResponse -Stream $stream -StatusCode $parsedReq.status -Data ([ordered]@{ ok = $false; error = $parsedReq.error })
                    continue
                }
                $targetId = ([string](Get-PropVal -Obj $parsedReq.body -Name "id" -Default "")).Trim().ToLowerInvariant()
                if ([string]::IsNullOrWhiteSpace($targetId) -or ($targetId -notmatch $HostIdPattern)) {
                    Send-JsonResponse -Stream $stream -StatusCode 400 -Data ([ordered]@{ ok = $false; error = "invalid id" })
                    continue
                }
                $hostsMap = Read-HostsMapOrdered
                if (-not $hostsMap.Contains($targetId)) {
                    Send-JsonResponse -Stream $stream -StatusCode 404 -Data ([ordered]@{ ok = $false; error = "host not found" })
                    continue
                }
                $rdPwMap = Read-RustDeskPasswordMap
                if (-not $rdPwMap.ContainsKey($targetId) -or $null -eq $rdPwMap[$targetId] -or [string]::IsNullOrWhiteSpace([string]$rdPwMap[$targetId].password)) {
                    Send-JsonResponse -Stream $stream -StatusCode 404 -Data ([ordered]@{ ok = $false; error = "password not configured" })
                    continue
                }
                $rdEntry = $rdPwMap[$targetId]
                Write-DashboardLog "Revealed RustDesk password for host '$targetId' requested by $remoteIpStr"
                Send-JsonResponse -Stream $stream -StatusCode 200 -Data ([ordered]@{
                    ok = $true
                    id = $targetId
                    password = [string]$rdEntry.password
                    updatedAt = $rdEntry.updatedAt
                })
            }
            elseif ($method -eq "POST" -and $path -eq "/api/hosts/ssh") {
                if (-not $authorized) {
                    Write-DashboardLog "Unauthorized POST /api/hosts/ssh from $remoteIpStr"
                    Send-JsonResponse -Stream $stream -StatusCode 401 -Data ([ordered]@{ ok = $false; error = "unauthorized" })
                    continue
                }
                if (-not $isLocal) {
                    Write-DashboardLog "Rejected non-local POST /api/hosts/ssh from $remoteIpStr"
                    Send-JsonResponse -Stream $stream -StatusCode 403 -Data ([ordered]@{ ok = $false; error = "local-only action" })
                    continue
                }
                $parsedReq = Read-JsonRequestBody -Stream $stream -Headers $req.Headers
                if (-not $parsedReq.ok) {
                    Send-JsonResponse -Stream $stream -StatusCode $parsedReq.status -Data ([ordered]@{ ok = $false; error = $parsedReq.error })
                    continue
                }
                $targetId = ([string](Get-PropVal -Obj $parsedReq.body -Name "id" -Default "")).Trim().ToLowerInvariant()
                if ([string]::IsNullOrWhiteSpace($targetId) -or ($targetId -notmatch $HostIdPattern)) {
                    Send-JsonResponse -Stream $stream -StatusCode 400 -Data ([ordered]@{ ok = $false; error = "invalid id" })
                    continue
                }
                $hostsMap = Read-HostsMapOrdered
                if (-not $hostsMap.Contains($targetId)) {
                    Send-JsonResponse -Stream $stream -StatusCode 404 -Data ([ordered]@{ ok = $false; error = "host not found" })
                    continue
                }
                $hObj = $hostsMap[$targetId]
                $targetRole = ([string](Get-PropVal -Obj $hObj -Name "role" -Default "peer")).Trim().ToLowerInvariant()
                $targetHostname = ([string](Get-PropVal -Obj $hObj -Name "hostname" -Default "")).Trim()
                $isTargetHub = (-not [string]::IsNullOrWhiteSpace([string]$hubRes.HubId)) -and [string]::Equals($targetId, [string]$hubRes.HubId, [System.StringComparison]::OrdinalIgnoreCase)
                $isTargetLocal = $isTargetHub -or ($targetRole -eq "hub") -or (Test-ServerIsSelfHost -HostId $targetId -Hostname $targetHostname -SelfHostId (Get-ServerSelfHostId))
                if ($isTargetLocal) {
                    Send-JsonResponse -Stream $stream -StatusCode 400 -Data ([ordered]@{ ok = $false; error = "cannot launch SSH terminal to hub/local host" })
                    continue
                }
                if (-not (Test-Path -LiteralPath $PcScriptPath -PathType Leaf)) {
                    Send-JsonResponse -Stream $stream -StatusCode 500 -Data ([ordered]@{ ok = $false; error = "pc.ps1 not found" })
                    continue
                }
                $wtCmd = Get-Command wt.exe -ErrorAction SilentlyContinue
                if ($null -ne $wtCmd) {
                    Start-Process -FilePath "wt.exe" -ArgumentList @("new-tab", "--title", "`"SSH: $targetId`"", "powershell.exe", "-NoProfile", "-ExecutionPolicy", "Bypass", "-File", "`"$PcScriptPath`"", "sh", $targetId) | Out-Null
                } else {
                    $sshArgs = "-NoProfile -ExecutionPolicy Bypass -File `"$PcScriptPath`" sh $targetId"
                    Start-Process -FilePath "powershell.exe" -ArgumentList $sshArgs -WindowStyle Normal | Out-Null
                }
                Write-DashboardLog "Launched SSH terminal for host '$targetId' requested by $remoteIpStr"
                Send-JsonResponse -Stream $stream -StatusCode 200 -Data ([ordered]@{
                    ok = $true
                    id = $targetId
                    message = "SSH ターミナルを起動しました"
                })
            }
            elseif ($method -eq "POST" -and $path -eq "/api/runs/start") {
                if (-not $authorized) {
                    Write-DashboardLog "Unauthorized POST /api/runs/start from $remoteIpStr"
                    Send-JsonResponse -Stream $stream -StatusCode 401 -Data ([ordered]@{ ok = $false; error = "unauthorized" })
                    continue
                }
                $parsedReq = Read-JsonRequestBody -Stream $stream -Headers $req.Headers
                if (-not $parsedReq.ok) {
                    Send-JsonResponse -Stream $stream -StatusCode $parsedReq.status -Data ([ordered]@{ ok = $false; error = $parsedReq.error })
                    continue
                }
                $body = $parsedReq.body
                $targetHost = ([string](Get-PropVal -Obj $body -Name "host" -Default "")).Trim().ToLowerInvariant()
                $hostsMap = Read-HostsMapOrdered
                if ([string]::IsNullOrWhiteSpace($targetHost) -or ($targetHost -ne "auto" -and -not $hostsMap.Contains($targetHost))) {
                    Send-JsonResponse -Stream $stream -StatusCode 400 -Data ([ordered]@{ ok = $false; error = "invalid or unknown host" })
                    continue
                }
                $engine = ([string](Get-PropVal -Obj $body -Name "engine" -Default "")).Trim().ToLowerInvariant()
                if ($engine -notin @("auto", "claude", "agy", "cursor")) {
                    Send-JsonResponse -Stream $stream -StatusCode 400 -Data ([ordered]@{ ok = $false; error = "invalid engine (must be auto, claude, agy, or cursor)" })
                    continue
                }
                $promptRaw = Get-PropVal -Obj $body -Name "prompt" -Default ""
                $prompt = if ($null -eq $promptRaw) { "" } else { [string]$promptRaw }
                if ([string]::IsNullOrWhiteSpace($prompt) -or $prompt.Length -gt 8000) {
                    Send-JsonResponse -Stream $stream -StatusCode 400 -Data ([ordered]@{ ok = $false; error = "prompt is required and must be <= 8000 characters" })
                    continue
                }
                $cwdRaw = Get-PropVal -Obj $body -Name "cwd" -Default ""
                $cwd = if ($null -eq $cwdRaw) { "" } else { ([string]$cwdRaw).Trim() }
                if (-not [string]::IsNullOrWhiteSpace($cwd) -and ($cwd.Contains("`r") -or $cwd.Contains("`n") -or $cwd.Length -gt 512)) {
                    Send-JsonResponse -Stream $stream -StatusCode 400 -Data ([ordered]@{ ok = $false; error = "invalid cwd" })
                    continue
                }
                if (-not (Test-Path -LiteralPath $PcScriptPath -PathType Leaf)) {
                    Send-JsonResponse -Stream $stream -StatusCode 500 -Data ([ordered]@{ ok = $false; error = "pc.ps1 not found" })
                    continue
                }
                $reqTmpPath = Join-Path ([System.IO.Path]::GetTempPath()) ("meshdeck-run-req-" + [guid]::NewGuid().ToString("N") + ".json")
                $runnerTmpPath = Join-Path ([System.IO.Path]::GetTempPath()) ("meshdeck-run-" + [guid]::NewGuid().ToString("N") + ".ps1")
                $startRes = $null
                try {
                    $runPayload = [ordered]@{
                        pcScript = $PcScriptPath
                        host = $targetHost
                        engine = $engine
                        prompt = $prompt
                        cwd = $cwd
                    }
                    [System.IO.File]::WriteAllText($reqTmpPath, (ConvertTo-Json -InputObject $runPayload -Depth 4), $Utf8NoBom)
                    $runnerLines = @(
                        'param([string]$ReqFile)',
                        '$ErrorActionPreference = "Stop"',
                        '$cfg = [System.IO.File]::ReadAllText($ReqFile, [System.Text.Encoding]::UTF8) | ConvertFrom-Json',
                        '$callArgs = @("agent", [string]$cfg.host, "-Engine", [string]$cfg.engine, "-Prompt", [string]$cfg.prompt, "-Background")',
                        'if (-not [string]::IsNullOrEmpty([string]$cfg.cwd)) {',
                        '    $callArgs += @("-Cwd", [string]$cfg.cwd)',
                        '}',
                        '& ([string]$cfg.pcScript) @callArgs',
                        'exit $LASTEXITCODE'
                    )
                    [System.IO.File]::WriteAllText($runnerTmpPath, ($runnerLines -join "`r`n"), $Utf8NoBom)
                    $startRes = Invoke-PowerShellSync -Arguments "-NoProfile -NonInteractive -ExecutionPolicy Bypass -File `"$runnerTmpPath`" -ReqFile `"$reqTmpPath`"" -TimeoutMs 15000
                } finally {
                    if (Test-Path -LiteralPath $reqTmpPath -PathType Leaf) {
                        Remove-Item -LiteralPath $reqTmpPath -Force -ErrorAction SilentlyContinue
                    }
                    if (Test-Path -LiteralPath $runnerTmpPath -PathType Leaf) {
                        Remove-Item -LiteralPath $runnerTmpPath -Force -ErrorAction SilentlyContinue
                    }
                }
                if ($startRes.ExitCode -ne 0) {
                    $errMsg = ($startRes.Stderr).Trim()
                    if ([string]::IsNullOrWhiteSpace($errMsg)) { $errMsg = ($startRes.Stdout).Trim() }
                    if ([string]::IsNullOrWhiteSpace($errMsg)) { $errMsg = "agent start failed with exit code $($startRes.ExitCode)" }
                    Write-DashboardLog "POST /api/runs/start failed (host=$targetHost engine=$engine): $errMsg"
                    Send-JsonResponse -Stream $stream -StatusCode 500 -Data ([ordered]@{ ok = $false; error = $errMsg })
                    continue
                }
                $stdoutText = ($startRes.Stdout).Trim()
                $parsedRunId = ""
                if ($stdoutText -match 'runId=([A-Za-z0-9._-]+)') {
                    $parsedRunId = $Matches[1]
                } elseif ($stdoutText -match '\b(run-[A-Za-z0-9._-]+)\b') {
                    $parsedRunId = $Matches[1]
                } elseif ($stdoutText -match '\b(\d{8}-\d{6}-[0-9a-fA-F]{4,})\b') {
                    $parsedRunId = $Matches[1]
                }
                Write-DashboardLog "Started read-only background run (host=$targetHost engine=$engine runId=$parsedRunId) requested by $remoteIpStr"
                Send-JsonResponse -Stream $stream -StatusCode 200 -Data ([ordered]@{
                    ok = $true
                    runId = $parsedRunId
                    output = $stdoutText
                })
            }
            elseif ($method -eq "GET" -and $path -match '^/api/runs/([^/]+)$') {
                $rawRunId = $Matches[1]
                if (-not $authorized) {
                    Write-DashboardLog "Unauthorized GET /api/runs/$rawRunId from $remoteIpStr"
                    Send-JsonResponse -Stream $stream -StatusCode 401 -Data ([ordered]@{ ok = $false; error = "unauthorized" })
                    continue
                }
                $runId = ""
                try {
                    $runId = [System.Uri]::UnescapeDataString($rawRunId)
                } catch {
                    Send-JsonResponse -Stream $stream -StatusCode 400 -Data ([ordered]@{ ok = $false; error = "invalid runId" })
                    continue
                }
                if ([string]::IsNullOrWhiteSpace($runId) -or ($runId -notmatch '^[A-Za-z0-9._-]{1,128}$') -or $runId.Contains("..")) {
                    Send-JsonResponse -Stream $stream -StatusCode 400 -Data ([ordered]@{ ok = $false; error = "invalid runId" })
                    continue
                }
                $runDir = Join-Path $RunsDir $runId
                if (-not (Test-Path -LiteralPath $runDir -PathType Container)) {
                    Send-JsonResponse -Stream $stream -StatusCode 404 -Data ([ordered]@{ ok = $false; error = "run not found" })
                    continue
                }
                $reqInfo = Read-TextFileCapped -Path (Join-Path $runDir "request.json") -MaxBytes 131072
                $reqVal = $null
                if ($reqInfo.exists -and -not [string]::IsNullOrWhiteSpace($reqInfo.text)) {
                    try {
                        $reqVal = $reqInfo.text | ConvertFrom-Json
                    } catch {
                        $reqVal = $reqInfo.text
                    }
                }
                $stdoutJsonPath = Join-Path $runDir "stdout.json"
                $stdoutTxtPath = Join-Path $runDir "stdout.txt"
                $outPath = if (Test-Path -LiteralPath $stdoutJsonPath -PathType Leaf) { $stdoutJsonPath } else { $stdoutTxtPath }
                $outInfo = Read-TextFileCapped -Path $outPath -MaxBytes 131072
                $errInfo = Read-TextFileCapped -Path (Join-Path $runDir "stderr.log") -MaxBytes 131072
                $exitInfo = Read-TextFileCapped -Path (Join-Path $runDir "exit.txt") -MaxBytes 131072
                $exitCode = $null
                if ($exitInfo.exists) {
                    $exitTrim = ($exitInfo.text).Trim()
                    if (-not [string]::IsNullOrWhiteSpace($exitTrim)) {
                        $parsedExit = 0
                        if ([int]::TryParse($exitTrim, [ref]$parsedExit)) {
                            $exitCode = $parsedExit
                        } else {
                            $exitCode = $exitTrim
                        }
                    }
                }
                Send-JsonResponse -Stream $stream -StatusCode 200 -Data ([ordered]@{
                    ok = $true
                    runId = $runId
                    exitCode = $exitCode
                    request = $reqVal
                    stdout = $outInfo.text
                    stderr = $errInfo.text
                    truncated = [ordered]@{
                        stdout = $outInfo.truncated
                        stderr = $errInfo.truncated
                    }
                })
            }
            else {
                Send-JsonResponse -Stream $stream -StatusCode 404 -Data (New-ErrorBody -Code "not_found" -Message "見つかりません")
            }
        } catch {
            Write-DashboardLog "Request error: $($_.Exception.Message)"
            try {
                if ($null -ne $client -and $client.Connected) {
                    $s = $client.GetStream()
                    Send-JsonResponse -Stream $s -StatusCode 500 -Data ([ordered]@{ ok = $false; error = "internal error" })
                }
            } catch { }
        } finally {
            if ($null -ne $client) {
                Close-ClientGracefully -Client $client
                try { $client.Close() } catch { }
                try { $client.Dispose() } catch { }
            }
        }
    }
} finally {
    $listener.Stop()
    Write-DashboardLog "MeshDeck Dashboard stopped."
}
