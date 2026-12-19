<#
.SYNOPSIS
    Generates the local bridge SSH key, configures ~/.ssh/config peer aliases,
    and optionally authorizes the peer PC's public key in
    C:\ProgramData\ssh\administrators_authorized_keys.

.PARAMETER Role
    Legacy local PC role: "new" ("new-pc") or "old" ("old-pc"). Kept for
    backward compatibility.

.PARAMETER HostId
    Explicit local host ID from hosts.json (e.g., "new-pc", "old-pc").
    Auto-detected from hosts.json using $env:COMPUTERNAME when omitted.

.PARAMETER PeerPubKeyPath
    Path to a file containing the peer PC's public key.

.PARAMETER PeerPubKeyText
    Raw text of the peer PC's public key.

.PARAMETER ExportOnly
    Only generate/display the local key and update ~/.ssh/config; do not modify
    administrators_authorized_keys.

.PARAMETER SyncConfigOnly
    Only regenerate ~/.ssh/config from hosts.json for all non-self peers
    (non-admin friendly; skips key generation and authorized_keys updates).
#>
[CmdletBinding()]
param(
    [ValidateSet("new", "old")]
    [string]$Role,

    [string]$HostId,

    [string]$PeerPubKeyPath,

    [string]$PeerPubKeyText,

    [switch]$ExportOnly,

    [switch]$SyncConfigOnly
)

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

function Test-IsAdministrator {
    $identity = [Security.Principal.WindowsIdentity]::GetCurrent()
    $principal = New-Object Security.Principal.WindowsPrincipal($identity)
    return $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

function Write-Utf8NoBom {
    param(
        [string]$Path,
        [string]$Content
    )
    $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
    [System.IO.File]::WriteAllText($Path, $Content, $utf8NoBom)
}

function New-BridgeKeyPair {
    param(
        [string]$KeyPath,
        [string]$Comment
    )
    $sshKeygenCmd = Get-Command "ssh-keygen.exe" -ErrorAction SilentlyContinue
    if ($null -ne $sshKeygenCmd) {
        $sshKeygenExe = $sshKeygenCmd.Source
    } elseif (Test-Path -LiteralPath "C:\Program Files\OpenSSH\ssh-keygen.exe") {
        $sshKeygenExe = "C:\Program Files\OpenSSH\ssh-keygen.exe"
    } elseif (Test-Path -LiteralPath "C:\Windows\System32\OpenSSH\ssh-keygen.exe") {
        $sshKeygenExe = "C:\Windows\System32\OpenSSH\ssh-keygen.exe"
    } else {
        throw "ssh-keygen.exe not found. Ensure OpenSSH Client is installed."
    }

    # Use ProcessStartInfo so an empty passphrase (-N "") is preserved verbatim
    # in both Windows PowerShell 5.1 and PowerShell 7.
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $sshKeygenExe
    $psi.Arguments = "-t ed25519 -f `"$KeyPath`" -N `"`" -C `"$Comment`""
    $psi.UseShellExecute = $false
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.CreateNoWindow = $true

    $proc = New-Object System.Diagnostics.Process
    $proc.StartInfo = $psi
    [void]$proc.Start()
    $stdout = $proc.StandardOutput.ReadToEnd()
    $stderr = $proc.StandardError.ReadToEnd()
    $proc.WaitForExit()

    if ($proc.ExitCode -ne 0) {
        throw "ssh-keygen failed (exit $($proc.ExitCode)): $stdout $stderr"
    }
}

$bridgeRoot = Split-Path -Parent $PSScriptRoot
$hostsPath = Join-Path $bridgeRoot "config\hosts.json"
if (-not (Test-Path -LiteralPath $hostsPath)) {
    Write-Host "ERROR: hosts.json not found at $hostsPath" -ForegroundColor Red
    exit 1
}

$hostsConfig = Get-Content -LiteralPath $hostsPath -Raw -Encoding UTF8 | ConvertFrom-Json

# Detect self host ID from -HostId, -Role, or $env:COMPUTERNAME
$selfHostId = $null
if ($HostId) {
    $selfHostId = $HostId
    Write-Host "[INFO] Using explicit -HostId '$selfHostId'." -ForegroundColor Gray
} elseif ($Role) {
    $selfHostId = if ($Role -eq "new") { "new-pc" } else { "old-pc" }
    Write-Host "[INFO] Mapped legacy -Role '$Role' to host ID '$selfHostId'." -ForegroundColor Gray
} else {
    $computerName = $env:COMPUTERNAME
    foreach ($prop in $hostsConfig.hosts.PSObject.Properties) {
        if ($prop.Value.hostname -ieq $computerName) {
            $selfHostId = $prop.Name
            break
        }
    }
    if (-not $selfHostId) {
        Write-Host "ERROR: Could not auto-detect host ID for computer '$computerName'. Please specify -HostId <id> or -Role new|old." -ForegroundColor Red
        exit 1
    }
    Write-Host "[INFO] Auto-detected host ID '$selfHostId' from hostname '$computerName'." -ForegroundColor Gray
}

# Ensure ~/.ssh exists
$sshDir = Join-Path $env:USERPROFILE ".ssh"
if (-not (Test-Path -LiteralPath $sshDir)) {
    New-Item -ItemType Directory -Path $sshDir -Force | Out-Null
    Write-Host "[OK]   Created directory: $sshDir" -ForegroundColor Green
}

$keyPath = Join-Path $sshDir "id_ed25519_bridge"
$pubKeyPath = "$keyPath.pub"

if (-not $SyncConfigOnly) {
    # Generate id_ed25519_bridge if missing
    if (-not (Test-Path -LiteralPath $keyPath)) {
        Write-Host "[INFO] Generating SSH key pair at $keyPath ..." -ForegroundColor Gray
        New-BridgeKeyPair -KeyPath $keyPath -Comment "$selfHostId-bridge"
        Write-Host "[OK]   Generated passphrase-less ed25519 key: $keyPath" -ForegroundColor Green
    } else {
        Write-Host "[OK]   Existing key pair found: $keyPath" -ForegroundColor Green
    }

    if (-not (Test-Path -LiteralPath $pubKeyPath)) {
        Write-Host "ERROR: Public key file is missing: $pubKeyPath" -ForegroundColor Red
        exit 1
    }
}

# Update ~/.ssh/config with managed marker block (# BEGIN PC-BRIDGE / # END PC-BRIDGE)
# and remove any legacy # BEGIN TWO-PC-BRIDGE / # END TWO-PC-BRIDGE block.
$sshConfigPath = Join-Path $sshDir "config"
$existingConfig = ""
if (Test-Path -LiteralPath $sshConfigPath) {
    $existingConfig = [System.IO.File]::ReadAllText($sshConfigPath, [System.Text.Encoding]::UTF8)
    if ($existingConfig.Length -gt 0 -and [int]$existingConfig[0] -eq 0xFEFF) {
        $existingConfig = $existingConfig.Substring(1)
    }
}

$keptLines = New-Object System.Collections.Generic.List[string]
if ($existingConfig.Length -gt 0) {
    $inManaged = $false
    foreach ($line in ($existingConfig -split "`r?`n")) {
        if ($line -match "^\s*#\s*BEGIN (PC-BRIDGE|TWO-PC-BRIDGE)\s*$") {
            $inManaged = $true
            continue
        }
        if ($line -match "^\s*#\s*END (PC-BRIDGE|TWO-PC-BRIDGE)\s*$") {
            $inManaged = $false
            continue
        }
        if (-not $inManaged) {
            $keptLines.Add($line)
        }
    }
}

while ($keptLines.Count -gt 0 -and [string]::IsNullOrWhiteSpace($keptLines[$keptLines.Count - 1])) {
    $keptLines.RemoveAt($keptLines.Count - 1)
}

$managedLines = New-Object System.Collections.Generic.List[string]
$managedLines.Add("# BEGIN PC-BRIDGE")
$addedAliases = New-Object System.Collections.Generic.List[string]
$entryCount = 0

foreach ($prop in $hostsConfig.hosts.PSObject.Properties) {
    $peerId = [string]$prop.Name
    if ($peerId -ieq $selfHostId) {
        continue
    }
    $peerHost = $prop.Value
    $peerUser = [string]$peerHost.user
    $peerLan = [string]$peerHost.lan
    $peerTs = [string]$peerHost.tailscale

    if ($peerLan) {
        if ($entryCount -gt 0) { $managedLines.Add("") }
        $managedLines.Add("Host $peerId")
        $managedLines.Add("    HostName $peerLan")
        if ($peerUser) { $managedLines.Add("    User $peerUser") }
        $managedLines.Add("    IdentityFile ~/.ssh/id_ed25519_bridge")
        $managedLines.Add("    IdentitiesOnly yes")
        $managedLines.Add("    ServerAliveInterval 30")
        $managedLines.Add("    StrictHostKeyChecking accept-new")
        $addedAliases.Add($peerId)
        $entryCount++
    }
    if ($peerTs) {
        if ($entryCount -gt 0) { $managedLines.Add("") }
        $peerTsAlias = "$peerId-ts"
        $managedLines.Add("Host $peerTsAlias")
        $managedLines.Add("    HostName $peerTs")
        if ($peerUser) { $managedLines.Add("    User $peerUser") }
        $managedLines.Add("    IdentityFile ~/.ssh/id_ed25519_bridge")
        $managedLines.Add("    IdentitiesOnly yes")
        $managedLines.Add("    ServerAliveInterval 30")
        $managedLines.Add("    StrictHostKeyChecking accept-new")
        $addedAliases.Add($peerTsAlias)
        $entryCount++
    }
}
$managedLines.Add("# END PC-BRIDGE")

$finalLines = New-Object System.Collections.Generic.List[string]
foreach ($l in $keptLines) { $finalLines.Add($l) }
if ($keptLines.Count -gt 0) { $finalLines.Add("") }
foreach ($l in $managedLines) { $finalLines.Add($l) }

$finalSshConfig = ($finalLines -join "`r`n") + "`r`n"
Write-Utf8NoBom -Path $sshConfigPath -Content $finalSshConfig
Write-Host "[OK]   Updated $sshConfigPath with aliases: $($addedAliases -join ', ')." -ForegroundColor Green

if ($SyncConfigOnly) {
    exit 0
}

# Always display the local public key
$localPubKey = (Get-Content -LiteralPath $pubKeyPath -Raw -Encoding UTF8).Trim()
Write-Host ""
Write-Host "Local public key path:" -ForegroundColor Cyan
Write-Host "  $pubKeyPath"
Write-Host "Local public key content:" -ForegroundColor Cyan
Write-Host $localPubKey -ForegroundColor White
Write-Host ""

# Register peer public key if requested
if (-not $ExportOnly -and ($PeerPubKeyPath -or $PeerPubKeyText)) {
    if ($PeerPubKeyPath -and $PeerPubKeyText) {
        Write-Host "ERROR: Specify either -PeerPubKeyPath or -PeerPubKeyText, not both." -ForegroundColor Red
        exit 1
    }

    if (-not (Test-IsAdministrator)) {
        Write-Host "ERROR: Registering a peer public key into administrators_authorized_keys requires Administrator privileges." -ForegroundColor Red
        exit 1
    }

    $rawPeerKey = ""
    if ($PeerPubKeyPath) {
        if (-not (Test-Path -LiteralPath $PeerPubKeyPath)) {
            Write-Host "ERROR: Peer public key file not found: $PeerPubKeyPath" -ForegroundColor Red
            exit 1
        }
        $rawPeerKey = [System.IO.File]::ReadAllText($PeerPubKeyPath, [System.Text.Encoding]::UTF8)
    } else {
        $rawPeerKey = $PeerPubKeyText
    }

    if ($rawPeerKey.Length -gt 0 -and [int]$rawPeerKey[0] -eq 0xFEFF) {
        $rawPeerKey = $rawPeerKey.Substring(1)
    }

    $candidateLines = @($rawPeerKey -split "`r?`n" | ForEach-Object { $_.Trim() } | Where-Object { $_ -and -not $_.StartsWith("#") })
    if ($candidateLines.Count -ne 1) {
        Write-Host "ERROR: Expected exactly 1 public key line, found $($candidateLines.Count)." -ForegroundColor Red
        exit 1
    }

    $peerKeyLine = $candidateLines[0]
    if ($peerKeyLine -notmatch "^(ssh-ed25519|ssh-rsa|ecdsa-sha2-\S+)\s+[A-Za-z0-9+/=]+") {
        Write-Host "ERROR: Invalid public key format. Must start with 'ssh-ed25519 ', 'ssh-rsa ', or 'ecdsa-sha2-'." -ForegroundColor Red
        exit 1
    }

    $peerParts = $peerKeyLine -split "\s+"
    $peerType = $peerParts[0]
    $peerBlob = $peerParts[1]

    $authDir = "C:\ProgramData\ssh"
    if (-not (Test-Path -LiteralPath $authDir)) {
        New-Item -ItemType Directory -Path $authDir -Force | Out-Null
    }

    $authKeysPath = Join-Path $authDir "administrators_authorized_keys"
    $existingKeys = New-Object System.Collections.Generic.List[string]
    $alreadyPresent = $false

    if (Test-Path -LiteralPath $authKeysPath) {
        $rawAuth = [System.IO.File]::ReadAllText($authKeysPath, [System.Text.Encoding]::UTF8)
        if ($rawAuth.Length -gt 0 -and [int]$rawAuth[0] -eq 0xFEFF) {
            $rawAuth = $rawAuth.Substring(1)
        }
        foreach ($line in ($rawAuth -split "`r?`n")) {
            $trimmed = $line.Trim()
            if (-not $trimmed) { continue }
            $existingKeys.Add($trimmed)
            $parts = $trimmed -split "\s+"
            if ($parts.Count -ge 2 -and $parts[0] -eq $peerType -and $parts[1] -eq $peerBlob) {
                $alreadyPresent = $true
            }
        }
    }

    if ($alreadyPresent) {
        Write-Host "[OK]   Peer public key is already present in $authKeysPath." -ForegroundColor Green
    } else {
        $existingKeys.Add($peerKeyLine)
        $newAuthContent = ($existingKeys -join "`n") + "`n"
        Write-Utf8NoBom -Path $authKeysPath -Content $newAuthContent
        Write-Host "[OK]   Appended peer public key to $authKeysPath." -ForegroundColor Green
    }

    # Enforce strict ACL using well-known SIDs (works on Japanese and English Windows)
    # *S-1-5-32-544 = BUILTIN\Administrators, *S-1-5-18 = NT AUTHORITY\SYSTEM
    $icaclsOut = (& icacls.exe $authKeysPath /inheritance:r /grant "*S-1-5-32-544:F" /grant "*S-1-5-18:F" 2>&1 | Out-String)
    if ($LASTEXITCODE -ne 0) {
        Write-Host "ERROR: icacls failed on $authKeysPath (exit $LASTEXITCODE): $icaclsOut" -ForegroundColor Red
        exit 1
    }
    Write-Host "[OK]   Enforced strict ACL on $authKeysPath (Administrators + SYSTEM only)." -ForegroundColor Green
}

exit 0
