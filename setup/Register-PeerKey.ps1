<#
.SYNOPSIS
    Generates the local bridge SSH key, configures ~/.ssh/config peer aliases,
    and optionally authorizes the peer PC's public key in
    C:\ProgramData\ssh\administrators_authorized_keys.

.PARAMETER HostId
    Local host ID (a key of config/hosts.json, e.g. "win-peer").
    When omitted it is resolved from state/hub-link.json, state/self.json,
    then the hosts.json entry whose hostname matches $env:COMPUTERNAME.
    If it still cannot be resolved, hosts are excluded by hostname only and a
    warning is shown. The former -Role new|old parameter has been removed
    (passing it exits 2).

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
    [string]$HostId,

    # Removed parameter: accepted only to print a migration hint and exit 2.
    [Parameter(DontShow = $true)]
    [string]$Role,

    [string]$PeerPubKeyPath,

    [string]$PeerPubKeyText,

    [switch]$ExportOnly,

    [switch]$SyncConfigOnly
)

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

# -Role was removed (spec 2.1). Checked before anything else.
if ($PSBoundParameters.ContainsKey("Role")) {
    Write-Host "ERROR: -Role has been removed. Use -HostId <id> instead (e.g. -HostId win-peer)." -ForegroundColor Red
    exit 2
}

Import-Module (Join-Path $PSScriptRoot '..\lib\Capability.psm1') -Force -DisableNameChecking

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

function Remove-ManagedSshConfigBlocks {
    # Spec 6.1: drop every MeshDeck block and every legacy block from ~/.ssh/config lines.
    param([string[]]$Lines = @())
    $kept = New-Object System.Collections.Generic.List[string]
    $inManaged = $false
    foreach ($line in $Lines) {
        # MIGRATION(ssh-config-markers): legacy PC-BRIDGE / TWO-PC-BRIDGE blocks are removed too.
        if ($line -match "^\s*#\s*BEGIN (MESHDECK|PC-BRIDGE|TWO-PC-BRIDGE)\s*$") {
            $inManaged = $true
            continue
        }
        # MIGRATION(ssh-config-markers): legacy END markers.
        if ($line -match "^\s*#\s*END (MESHDECK|PC-BRIDGE|TWO-PC-BRIDGE)\s*$") {
            $inManaged = $false
            continue
        }
        if (-not $inManaged) {
            $kept.Add($line)
        }
    }
    # m-4: a BEGIN without its END would drop every following line; stop instead of rewriting the file.
    if ($inManaged) {
        throw "~/.ssh/config has a managed block (# BEGIN MESHDECK / PC-BRIDGE / TWO-PC-BRIDGE) without its END marker; fix the file by hand and re-run."
    }
    while ($kept.Count -gt 0 -and [string]::IsNullOrWhiteSpace($kept[$kept.Count - 1])) {
        $kept.RemoveAt($kept.Count - 1)
    }
    return $kept.ToArray()
}

function New-SshConfigManagedBlock {
    # Spec 2.4: one "Host <id>" (LAN) and "Host <id>-ts" (Tailscale) entry per host, skipping this PC
    # (Test-IsSelfHost: ID match, or hostname match even when the ID is unknown).
    # Returns Lines (BEGIN/END MESHDECK block), Aliases and Skipped (host IDs treated as self).
    param(
        [object]$HostsConfig,
        [string]$SelfHostId = ""
    )
    $managedLines = New-Object System.Collections.Generic.List[string]
    $aliases = New-Object System.Collections.Generic.List[string]
    $skipped = New-Object System.Collections.Generic.List[string]
    # m-1: same value checks as setup/install-bridge.sh (C2) so a hosts.json value can never add ssh_config
    # directives (for example a line break followed by ProxyCommand). \z is used because $ also matches
    # before a trailing line break in .NET.
    $aliasPattern = '^[A-Za-z0-9][A-Za-z0-9._-]{0,63}\z'
    $hostnamePattern = '^[A-Za-z0-9][A-Za-z0-9._-]{0,62}\z'
    $targetPattern = '^[A-Za-z0-9][A-Za-z0-9.:-]{0,252}\z'
    $userPattern = '^[A-Za-z0-9._-]{1,32}\z'
    $managedLines.Add("# BEGIN MESHDECK")
    $entryCount = 0
    foreach ($h in @(Get-NormalizedHosts -Hosts $HostsConfig)) {
        $peerId = [string]$h.Name
        if ($peerId -cnotmatch $aliasPattern) {
            Write-Host "[WARN] hosts.json: skipped host with an invalid ID." -ForegroundColor Yellow
            continue
        }
        $peerHostname = [string]$h.Hostname
        if ($peerHostname -and $peerHostname -cnotmatch $hostnamePattern) {
            Write-Host "[WARN] hosts.json: skipped '$peerId' (invalid hostname)." -ForegroundColor Yellow
            continue
        }
        if (Test-IsSelfHost -HostEntry $h -SelfHostId $SelfHostId) {
            $skipped.Add($peerId)
            continue
        }
        $peerUser = [string]$h.User
        if ($peerUser -and $peerUser -cnotmatch $userPattern) {
            Write-Host "[WARN] hosts.json: skipped '$peerId' (invalid user)." -ForegroundColor Yellow
            continue
        }
        $peerPort = [int]$h.SshPort
        if ($peerPort -lt 1 -or $peerPort -gt 65535) {
            Write-Host "[WARN] hosts.json: skipped '$peerId' (invalid sshPort)." -ForegroundColor Yellow
            continue
        }
        $peerLan = [string]$h.LanIp
        if ($peerLan -and $peerLan -cnotmatch $targetPattern) {
            Write-Host "[WARN] hosts.json: '$peerId' has an invalid lan address; skipped alias '$peerId'." -ForegroundColor Yellow
            $peerLan = ''
        }
        $peerTs = [string]$h.TailscaleHost
        if ($peerTs -and $peerTs -cnotmatch $targetPattern) {
            Write-Host "[WARN] hosts.json: '$peerId' has an invalid tailscale name; skipped alias '$peerId-ts'." -ForegroundColor Yellow
            $peerTs = ''
        }
        foreach ($pair in @(@($peerId, $peerLan), @("$peerId-ts", $peerTs))) {
            $alias = [string]$pair[0]
            $target = [string]$pair[1]
            if (-not $target) { continue }
            if ($entryCount -gt 0) { $managedLines.Add("") }
            $managedLines.Add("Host $alias")
            $managedLines.Add("    HostName $target")
            if ($peerPort -ne 22) { $managedLines.Add("    Port $peerPort") }
            if ($peerUser) { $managedLines.Add("    User $peerUser") }
            $managedLines.Add("    IdentityFile ~/.ssh/id_ed25519_bridge")
            $managedLines.Add("    IdentitiesOnly yes")
            $managedLines.Add("    ServerAliveInterval 30")
            $managedLines.Add("    StrictHostKeyChecking accept-new")
            $aliases.Add($alias)
            $entryCount++
        }
    }
    $managedLines.Add("# END MESHDECK")
    return [PSCustomObject]@{
        Lines   = $managedLines.ToArray()
        Aliases = $aliases.ToArray()
        Skipped = $skipped.ToArray()
    }
}

$bridgeRoot = Split-Path -Parent $PSScriptRoot
$hostsPath = Join-Path $bridgeRoot "config\hosts.json"
if (-not (Test-Path -LiteralPath $hostsPath)) {
    Write-Host "ERROR: hosts.json not found at $hostsPath" -ForegroundColor Red
    exit 1
}

try {
    $hostsConfig = [System.IO.File]::ReadAllText($hostsPath, [System.Text.Encoding]::UTF8) | ConvertFrom-Json
} catch {
    Write-Host "ERROR: Could not parse $hostsPath ($($_.Exception.Message))" -ForegroundColor Red
    exit 1
}

# Resolve self host ID (spec 2.2): -HostId, state/hub-link.json, state/self.json, hosts.json hostname
$selfHostId = Resolve-SelfHostId -Explicit $HostId -BridgeRoot $bridgeRoot -Config $hostsConfig
if ($selfHostId) {
    Write-Host "[INFO] Using host ID '$selfHostId'." -ForegroundColor Gray
} else {
    Write-Host "[WARN] Could not resolve this PC's host ID (computer '$env:COMPUTERNAME'); excluding hosts by hostname only. Pass -HostId <id> to be explicit." -ForegroundColor Yellow
}
$keyComment = if ($selfHostId) { $selfHostId } else { ConvertTo-HostId -Hostname ([string]$env:COMPUTERNAME) }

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
        New-BridgeKeyPair -KeyPath $keyPath -Comment "$keyComment-bridge"
        Write-Host "[OK]   Generated passphrase-less ed25519 key: $keyPath" -ForegroundColor Green
    } else {
        Write-Host "[OK]   Existing key pair found: $keyPath" -ForegroundColor Green
    }

    if (-not (Test-Path -LiteralPath $pubKeyPath)) {
        Write-Host "ERROR: Public key file is missing: $pubKeyPath" -ForegroundColor Red
        exit 1
    }
}

# Update ~/.ssh/config with the managed block (# BEGIN MESHDECK / # END MESHDECK).
# All existing MeshDeck blocks and legacy blocks are removed first (spec 6.1).
$sshConfigPath = Join-Path $sshDir "config"
$existingConfig = ""
if (Test-Path -LiteralPath $sshConfigPath) {
    $existingConfig = [System.IO.File]::ReadAllText($sshConfigPath, [System.Text.Encoding]::UTF8)
    if ($existingConfig.Length -gt 0 -and [int]$existingConfig[0] -eq 0xFEFF) {
        $existingConfig = $existingConfig.Substring(1)
    }
}

$keptLines = @()
if ($existingConfig.Length -gt 0) {
    try {
        $keptLines = @(Remove-ManagedSshConfigBlocks -Lines ($existingConfig -split "`r?`n"))
    } catch {
        Write-Host "ERROR: $($_.Exception.Message) ($sshConfigPath left unchanged)" -ForegroundColor Red
        exit 1
    }
}

$managedBlock = New-SshConfigManagedBlock -HostsConfig $hostsConfig -SelfHostId $selfHostId
$managedLines = @($managedBlock.Lines)
$addedAliases = @($managedBlock.Aliases)
if (@($managedBlock.Skipped).Count -gt 0) {
    Write-Host "[INFO] Excluded this PC from ssh config: $(@($managedBlock.Skipped) -join ', ')" -ForegroundColor Gray
}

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
