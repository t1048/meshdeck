<#
.SYNOPSIS
    Idempotent MeshDeck node installer (OpenSSH, firewall,
    winget dependencies, PowerShell remoting, power settings, and PATH).

.PARAMETER HostId
    Host ID of this PC (a key of config/hosts.json, e.g. "win-peer").
    When omitted it is resolved in this order: state/hub-link.json,
    state/self.json, then the hosts.json entry whose hostname matches
    $env:COMPUTERNAME. Exits with code 2 when it cannot be resolved.
    The former -Role new|old parameter has been removed (passing it exits 2).

.PARAMETER SkipWinget
    Skip installing prerequisite tools via winget.

.PARAMETER LockDownSsh
    Set PasswordAuthentication to "no" in sshd_config. Only enable after
    key-based SSH authentication has been verified from the peer PC.

.PARAMETER InterfaceAlias
    Explicit network adapter alias to set to Private profile.

.PARAMETER SkipTests
    Skip running Test-Bridge.ps1 -Local at the end of installation.

.PARAMETER RepairRustDesk
    Only repair RustDesk Direct IP config (LocalService + user RustDesk2.toml),
    firewall rules (21118/tcp, 21118/udp, 21119/udp), restart service, and verify TCP 21118.

.PARAMETER HubRecoveryOnly
    Hub only: set up just what is needed to recover this PC from outside after
    a reboot (RustDesk password, Tailscale unattended mode, hub autostart).

.PARAMETER RustDeskPassword
    Optional permanent RustDesk password (12-64 ASCII alphanumeric characters).
    Falls back to environment variable MESHDECK_RUSTDESK_PASSWORD when omitted
    (MIGRATION(env-var): the legacy PC_BRIDGE_RUSTDESK_PASSWORD is read last).
#>
[CmdletBinding()]
param(
    [string]$HostId,

    # Removed parameter: accepted only to print a migration hint and exit 2.
    [Parameter(DontShow = $true)]
    [string]$Role,

    [switch]$SkipWinget,

    [switch]$LockDownSsh,

    [string]$InterfaceAlias,

    [switch]$SkipTests,

    [switch]$RepairRustDesk,

    [switch]$HubRecoveryOnly,

    [string]$RustDeskPassword = ""
)

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

# -Role was removed (spec 2.1). Checked before anything else so no admin rights are needed.
if ($PSBoundParameters.ContainsKey("Role")) {
    Write-Host "ERROR: -Role has been removed. Use -HostId <id> instead (e.g. -HostId win-peer)." -ForegroundColor Red
    exit 2
}

Import-Module (Join-Path $PSScriptRoot '..\lib\Capability.psm1') -Force -DisableNameChecking

function Write-Step {
    param([string]$Message)
    Write-Host ""
    Write-Host "==> $Message" -ForegroundColor Cyan
}

function Write-Ok {
    param([string]$Message)
    Write-Host "  [OK]   $Message" -ForegroundColor Green
}

function Write-Info {
    param([string]$Message)
    Write-Host "  [INFO] $Message" -ForegroundColor Gray
}

function Write-Warn {
    param([string]$Message)
    Write-Host "  [WARN] $Message" -ForegroundColor Yellow
}

function Set-RustDeskTomlOption {
    param(
        [Parameter(Mandatory = $true)][string]$Path,
        [Parameter(Mandatory = $true)][string]$Key,
        [Parameter(Mandatory = $true)][string]$Value
    )
    $parent = Split-Path -Parent $Path
    if (-not (Test-Path -LiteralPath $parent)) {
        New-Item -ItemType Directory -Path $parent -Force | Out-Null
    }
    $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
    $lines = New-Object System.Collections.Generic.List[string]
    if (Test-Path -LiteralPath $Path) {
        foreach ($ln in [System.IO.File]::ReadAllLines($Path, $utf8NoBom)) {
            $lines.Add($ln)
        }
    }
    $escapedKey = [regex]::Escape($Key)
    $updated = $false
    for ($i = 0; $i -lt $lines.Count; $i++) {
        if ($lines[$i] -match "^\s*$escapedKey\s*=") {
            $lines[$i] = "$Key = '$Value'"
            $updated = $true
            break
        }
    }
    if (-not $updated) {
        $optIdx = -1
        for ($i = 0; $i -lt $lines.Count; $i++) {
            if ($lines[$i] -match "^\s*\[options\]\s*$") {
                $optIdx = $i
                break
            }
        }
        if ($optIdx -ge 0) {
            $lines.Insert($optIdx + 1, "$Key = '$Value'")
        } else {
            if ($lines.Count -gt 0 -and -not [string]::IsNullOrWhiteSpace($lines[$lines.Count - 1])) {
                $lines.Add("")
            }
            $lines.Add("[options]")
            $lines.Add("$Key = '$Value'")
        }
    }
    [System.IO.File]::WriteAllText($Path, (($lines.ToArray()) -join "`n") + "`n", $utf8NoBom)
}

function Get-EffectiveRustDeskPassword {
    param([string]$Explicit = "")
    if (-not [string]::IsNullOrEmpty($Explicit)) { return $Explicit }
    if (-not [string]::IsNullOrEmpty($env:MESHDECK_RUSTDESK_PASSWORD)) { return $env:MESHDECK_RUSTDESK_PASSWORD }
    # MIGRATION(env-var): legacy variable name, read only when MESHDECK_RUSTDESK_PASSWORD is unset.
    if (-not [string]::IsNullOrEmpty($env:PC_BRIDGE_RUSTDESK_PASSWORD)) { return $env:PC_BRIDGE_RUSTDESK_PASSWORD }
    return ""
}

function Remove-LegacyFirewallRules {
    # Spec 6.1: delete legacy rules before the MeshDeck-* rules are created.
    param([switch]$RustDeskOnly)
    # MIGRATION(firewall-names): legacy rule names / display names from the Two-PC Bridge era.
    $namePattern = if ($RustDeskOnly) { "TwoPC-Bridge-RustDesk-*" } else { "TwoPC-Bridge-*" }
    # MIGRATION(firewall-names): legacy display name prefix.
    $displayPattern = if ($RustDeskOnly) { "Two-PC Bridge RustDesk*" } else { "Two-PC Bridge*" }
    $legacy = @()
    $legacy += @(Get-NetFirewallRule -Name $namePattern -ErrorAction SilentlyContinue)
    $legacy += @(Get-NetFirewallRule -DisplayName $displayPattern -ErrorAction SilentlyContinue)
    $seen = @{}
    foreach ($rule in $legacy) {
        if ($null -eq $rule) { continue }
        $ruleName = [string]$rule.Name
        if ($seen.ContainsKey($ruleName)) { continue }
        $seen[$ruleName] = $true
        try {
            Remove-NetFirewallRule -Name $ruleName -ErrorAction Stop
            Write-Ok "Removed legacy firewall rule '$ruleName' ($($rule.DisplayName))."
        } catch {
            Write-Warn "Could not remove legacy firewall rule '$ruleName': $($_.Exception.Message)"
        }
    }
}

function Configure-RustDeskFirewall {
    $allowedRemote = @("LocalSubnet", "100.64.0.0/10")
    Ensure-FirewallRule `
        -Name "MeshDeck-RustDesk-TCP" `
        -DisplayName "MeshDeck RustDesk Direct (TCP)" `
        -Description "Inbound RustDesk direct IP access restricted to LAN and Tailscale." `
        -Protocol "TCP" `
        -LocalPort 21118 `
        -RemoteAddress $allowedRemote

    Ensure-FirewallRule `
        -Name "MeshDeck-RustDesk-DirectUDP" `
        -DisplayName "MeshDeck RustDesk Direct (UDP 21118)" `
        -Description "Inbound RustDesk direct UDP access restricted to LAN and Tailscale." `
        -Protocol "UDP" `
        -LocalPort 21118 `
        -RemoteAddress $allowedRemote

    Ensure-FirewallRule `
        -Name "MeshDeck-RustDesk-UDP" `
        -DisplayName "MeshDeck RustDesk Discovery (UDP 21119)" `
        -Description "Inbound RustDesk LAN discovery access restricted to LAN and Tailscale." `
        -Protocol "UDP" `
        -LocalPort 21119 `
        -RemoteAddress $allowedRemote
}

function Repair-RustDeskDirectIp {
    param(
        [switch]$Strict,
        [string]$Password = ""
    )
    $effectivePassword = Get-EffectiveRustDeskPassword -Explicit $Password
    if (-not [string]::IsNullOrEmpty($effectivePassword) -and ($effectivePassword -notmatch '^[A-Za-z0-9]{12,64}$')) {
        Write-Host "ERROR: RustDesk password must match ^[A-Za-z0-9]{12,64}$ (12-64 ASCII alphanumeric characters)." -ForegroundColor Red
        throw "Invalid RustDesk password format."
    }

    $rustdeskExePath = "C:\Program Files\RustDesk\rustdesk.exe"
    if (-not (Test-Path -LiteralPath $rustdeskExePath)) {
        Write-Warn "RustDesk not found at $rustdeskExePath; skipping Direct IP configuration."
        return (-not $Strict)
    }

    $rdSvc = Get-Service -Name "RustDesk" -ErrorAction SilentlyContinue
    if ($null -ne $rdSvc -and $rdSvc.Status -eq "Running") {
        Write-Info "Stopping RustDesk service before updating RustDesk2.toml..."
        Stop-Service -Name "RustDesk" -Force -ErrorAction SilentlyContinue
        Start-Sleep -Seconds 2
    }

    $svcCfg = "C:\Windows\ServiceProfiles\LocalService\AppData\Roaming\RustDesk\config\RustDesk2.toml"
    $usrCfg = Join-Path $env:APPDATA "RustDesk\config\RustDesk2.toml"

    foreach ($cfg in @($svcCfg, $usrCfg)) {
        try {
            Set-RustDeskTomlOption -Path $cfg -Key "direct-server" -Value "Y"
            Set-RustDeskTomlOption -Path $cfg -Key "direct-access-port" -Value "21118"
            Set-RustDeskTomlOption -Path $cfg -Key "verification-method" -Value "use-both-passwords"
            Write-Ok "Updated $cfg (direct-server = 'Y', direct-access-port = '21118', verification-method = 'use-both-passwords')."
        } catch {
            Write-Warn "Could not update $cfg : $($_.Exception.Message)"
        }
    }

    $rdSvc = Get-Service -Name "RustDesk" -ErrorAction SilentlyContinue
    if ($null -ne $rdSvc) {
        try {
            Set-Service -Name "RustDesk" -StartupType Automatic -ErrorAction SilentlyContinue
            Start-Service -Name "RustDesk" -ErrorAction Stop
        } catch {
            Write-Warn "Could not start RustDesk service: $($_.Exception.Message)"
            return (-not $Strict)
        }
    } else {
        Write-Warn "RustDesk Windows service not found; run RustDesk installer as Administrator."
        return (-not $Strict)
    }

    if (-not [string]::IsNullOrEmpty($effectivePassword)) {
        try {
            Write-Info "Applying RustDesk permanent password via CLI..."
            # rustdesk.exe exits 0 even on failure; only "Done!" means success. Its service must be up first.
            for ($w = 0; $w -lt 20 -and $null -eq (Get-NetTCPConnection -State Listen -LocalPort 21118 -ErrorAction SilentlyContinue); $w++) { Start-Sleep -Seconds 1 }
            $pwOut = (& $rustdeskExePath --password $effectivePassword | Out-String).Trim()
            if ($pwOut -notmatch 'Done!') {
                Write-Warn "RustDesk did not accept the password: $($pwOut.Replace($effectivePassword, '***'))"
                if ($Strict) { return $false }
            } else {
                Write-Ok "Configured RustDesk permanent password via CLI."
                Restart-Service -Name "RustDesk" -Force -ErrorAction Stop
                Start-Sleep -Seconds 2
                Write-Ok "Restarted RustDesk service after applying password."
            }
        } catch {
            Write-Warn "Could not apply RustDesk permanent password: $($_.Exception.Message)"
            if ($Strict) { return $false }
        }
    }

    $portOk = $false
    for ($i = 0; $i -lt 12; $i++) {
        $conn = Get-NetTCPConnection -State Listen -LocalPort 21118 -ErrorAction SilentlyContinue
        if ($null -ne $conn) {
            $portOk = $true
            break
        }
        Start-Sleep -Seconds 1
    }

    $svcOk = (Test-Path -LiteralPath $svcCfg) -and ((Get-Content -LiteralPath $svcCfg -Raw -ErrorAction SilentlyContinue) -match "(?m)^\s*direct-server\s*=\s*['""]Y['""]\s*$")
    $usrOk = (Test-Path -LiteralPath $usrCfg) -and ((Get-Content -LiteralPath $usrCfg -Raw -ErrorAction SilentlyContinue) -match "(?m)^\s*direct-server\s*=\s*['""]Y['""]\s*$")

    if ($portOk -and $svcOk -and $usrOk) {
        Write-Ok "Verified RustDesk Direct IP: serviceCfg=Y, userCfg=Y, TCP 21118 LISTEN."
        return $true
    }
    Write-Warn "RustDesk Direct IP verification incomplete: serviceCfg=$svcOk, userCfg=$usrOk, tcp21118Listen=$portOk"
    return (-not $Strict)
}

function Set-HubRecoveryAccess {
    # The hub must never be left without a way in from outside. Returns $true only when every link is in place.
    param(
        [Parameter(Mandatory = $true)][string]$Root,
        [string]$Password = "",
        [int]$Port = 8766
    )
    foreach ($svcName in @('RustDesk', 'Tailscale')) {
        try {
            Set-Service -Name $svcName -StartupType Automatic -ErrorAction Stop
            Start-Service -Name $svcName -ErrorAction Stop
        } catch { Write-Warn "Service '$svcName': $($_.Exception.Message)" }
    }
    # RustDesk accepts --password only once its service is up.
    for ($i = 0; $i -lt 20 -and $null -eq (Get-NetTCPConnection -State Listen -LocalPort 21118 -ErrorAction SilentlyContinue); $i++) { Start-Sleep -Seconds 1 }
    $pcScript = Join-Path $Root 'pc.ps1'
    $pwArgs = @('gui-pw', 'setup', 'local')
    if (-not [string]::IsNullOrEmpty($Password)) { $pwArgs += @('-Password', $Password) }
    & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $pcScript @pwArgs | ForEach-Object { Write-Info "  $_" }
    $stored = ($LASTEXITCODE -eq 0)
    if (-not $stored) { Write-Warn "Could not set the RustDesk password for this hub (exit $LASTEXITCODE)." }

    $tsExe = Join-Path $env:ProgramFiles 'Tailscale\tailscale.exe'
    if (Test-Path -LiteralPath $tsExe) {
        & $tsExe set --unattended=true | Out-Null
        if ($LASTEXITCODE -ne 0) { Write-Warn "tailscale set --unattended failed (exit $LASTEXITCODE)." }
    }

    $serverScript = Join-Path $Root 'dashboard\server.ps1'
    $lnk = Join-Path ([Environment]::GetFolderPath('Startup')) 'MeshDeck Hub.lnk'
    $sc = (New-Object -ComObject WScript.Shell).CreateShortcut($lnk)
    $sc.TargetPath = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
    $sc.Arguments = "-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File `"$serverScript`" -Port $Port"
    $sc.WorkingDirectory = Split-Path -Parent $serverScript
    $sc.WindowStyle = 7
    $sc.Save()

    $allOk = $true
    foreach ($it in @(Get-HubRecoveryReadiness -PasswordStored $stored -Root $Root -Port $Port)) {
        if ($it.ok) { Write-Ok "Recovery: $($it.label)" }
        else { $allOk = $false; Write-Host "MISSING: $($it.label)" -ForegroundColor Red }
    }
    if ($allOk) {
        Write-Host "IMPORTANT: save this hub's RustDesk password on your phone now (dashboard, copy button)." -ForegroundColor Yellow
        Write-Host "After a reboot the dashboard is down until someone logs in, so it cannot show the password then." -ForegroundColor Yellow
    }
    return $allOk
}

function Test-IsAdministrator {
    $identity = [Security.Principal.WindowsIdentity]::GetCurrent()
    $principal = New-Object Security.Principal.WindowsPrincipal($identity)
    return $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

function Get-ShortPathIfExists {
    param([string]$LongPath)
    if (-not (Test-Path -LiteralPath $LongPath)) {
        return $null
    }
    try {
        $fso = New-Object -ComObject Scripting.FileSystemObject
        $file = $fso.GetFile($LongPath)
        $short = [string]$file.ShortPath
        if ($short -and (Test-Path -LiteralPath $short)) {
            return $short
        }
    } catch {
        # Fall back to canonical path below.
    }
    return $LongPath
}

function Write-Utf8NoBom {
    param(
        [string]$Path,
        [string]$Content
    )
    $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
    [System.IO.File]::WriteAllText($Path, $Content, $utf8NoBom)
}

function Ensure-FirewallRule {
    param(
        [string]$Name,
        [string]$DisplayName,
        [string]$Description,
        [string]$Protocol,
        [int]$LocalPort,
        [string[]]$RemoteAddress
    )
    $existing = Get-NetFirewallRule -Name $Name -ErrorAction SilentlyContinue
    if ($null -eq $existing) {
        New-NetFirewallRule `
            -Name $Name `
            -DisplayName $DisplayName `
            -Description $Description `
            -Enabled True `
            -Direction Inbound `
            -Protocol $Protocol `
            -Action Allow `
            -LocalPort $LocalPort `
            -RemoteAddress $RemoteAddress `
            -Profile Any | Out-Null
        Write-Ok "Created firewall rule '$Name' ($Protocol/$LocalPort, Remote=$($RemoteAddress -join ','), Profile=Any)."
    } else {
        Set-NetFirewallRule `
            -Name $Name `
            -NewDisplayName $DisplayName `
            -Description $Description `
            -Enabled True `
            -Direction Inbound `
            -Action Allow `
            -Profile Any | Out-Null
        $portFilter = Get-NetFirewallPortFilter -AssociatedNetFirewallRule $existing -ErrorAction SilentlyContinue
        if ($null -ne $portFilter) {
            Set-NetFirewallPortFilter -InputObject $portFilter -Protocol $Protocol -LocalPort $LocalPort | Out-Null
        }
        $addrFilter = Get-NetFirewallAddressFilter -AssociatedNetFirewallRule $existing -ErrorAction SilentlyContinue
        if ($null -ne $addrFilter) {
            Set-NetFirewallAddressFilter -InputObject $addrFilter -RemoteAddress $RemoteAddress | Out-Null
        }
        Write-Ok "Updated firewall rule '$Name' ($Protocol/$LocalPort, Remote=$($RemoteAddress -join ','), Profile=Any)."
    }
}

function Get-FullPathOrSelf {
    param([string]$Path)
    if ([string]::IsNullOrWhiteSpace($Path)) { return "" }
    try {
        if (Test-Path -LiteralPath $Path) {
            return ((Resolve-Path -LiteralPath $Path).ProviderPath).TrimEnd("\")
        }
        return ([System.IO.Path]::GetFullPath($Path)).TrimEnd("\")
    } catch {
        return $Path.TrimEnd("\")
    }
}

function Test-PathRelated {
    # True when A and B are the same directory, or one is an ancestor of the other (case-insensitive).
    param([string]$PathA, [string]$PathB)
    $a = Get-FullPathOrSelf -Path $PathA
    $b = Get-FullPathOrSelf -Path $PathB
    if (-not $a -or -not $b) { return $false }
    if ($a.Equals($b, [System.StringComparison]::OrdinalIgnoreCase)) { return $true }
    if ($a.StartsWith($b + "\", [System.StringComparison]::OrdinalIgnoreCase)) { return $true }
    if ($b.StartsWith($a + "\", [System.StringComparison]::OrdinalIgnoreCase)) { return $true }
    return $false
}

function Get-LegacyRootCandidates {
    # Spec 6.1 (M-6): legacy install roots, in lookup order.
    param([string]$UserProfile = $env:USERPROFILE)
    # MIGRATION(legacy-root): pre-flattening layout (Documents\PCsetup\bridge) and flattened repo (Documents\PCsetup).
    return @(
        (Join-Path $UserProfile "Documents\PCsetup\bridge"),  # MIGRATION(legacy-root)
        (Join-Path $UserProfile "Documents\PCsetup")  # MIGRATION(legacy-root)
    )
}

function Copy-LegacyHostsJson {
    # Spec 6.1 (M-6): when the new root has no config/hosts.json, copy the first one found in a legacy root.
    # Returns the copied source path, or "" when nothing was copied.
    param(
        [Parameter(Mandatory = $true)][string]$BridgeRoot,
        [string[]]$Candidates = @()
    )
    $target = Join-Path $BridgeRoot "config\hosts.json"
    if (Test-Path -LiteralPath $target) { return "" }
    foreach ($candidateRoot in $Candidates) {
        if ([string]::IsNullOrWhiteSpace($candidateRoot)) { continue }
        $src = Join-Path $candidateRoot "config\hosts.json"
        if (-not (Test-Path -LiteralPath $src -PathType Leaf)) { continue }
        if ((Get-FullPathOrSelf -Path $src) -ieq (Get-FullPathOrSelf -Path $target)) { continue }
        $targetDir = Split-Path -Parent $target
        if (-not (Test-Path -LiteralPath $targetDir)) {
            New-Item -ItemType Directory -Path $targetDir -Force | Out-Null
        }
        Copy-Item -LiteralPath $src -Destination $target
        return $src
    }
    return ""
}

function Merge-HubHostJson {
    # Spec 3.6: merge config/hub-host.json into config/hosts.json (created when missing).
    # The hub entry is added or updated key by key (keys absent from hub-host.json, e.g. mac, are kept);
    # any other entry with role "hub" is changed to "peer" with a warning. Other entries are preserved.
    # Returns $true when hosts.json was written.
    param([Parameter(Mandatory = $true)][string]$BridgeRoot)
    $hubHostPath = Join-Path $BridgeRoot "config\hub-host.json"
    $hostsPath = Join-Path $BridgeRoot "config\hosts.json"
    if (-not (Test-Path -LiteralPath $hubHostPath -PathType Leaf)) { return $false }

    try {
        $hubHost = [System.IO.File]::ReadAllText($hubHostPath, [System.Text.Encoding]::UTF8) | ConvertFrom-Json
    } catch {
        Write-Warn "config/hub-host.json is not valid JSON; skipped merge ($($_.Exception.Message))."
        return $false
    }
    $hubId = ""
    $hubEntry = $null
    if ($null -ne $hubHost) {
        if ($null -ne $hubHost.PSObject.Properties["id"]) { $hubId = ([string]$hubHost.id).Trim() }
        if ($null -ne $hubHost.PSObject.Properties["host"]) { $hubEntry = $hubHost.host }
    }
    if ([string]::IsNullOrWhiteSpace($hubId) -or $null -eq $hubEntry -or $hubEntry -is [string] -or $hubEntry -is [System.ValueType]) {
        Write-Warn "config/hub-host.json lacks 'id' or 'host'; skipped merge."
        return $false
    }

    $config = $null
    if (Test-Path -LiteralPath $hostsPath -PathType Leaf) {
        try {
            $config = [System.IO.File]::ReadAllText($hostsPath, [System.Text.Encoding]::UTF8) | ConvertFrom-Json
        } catch {
            Write-Warn "config/hosts.json is not valid JSON; skipped hub-host merge to avoid overwriting it ($($_.Exception.Message))."
            return $false
        }
    }
    if ($null -eq $config) { $config = [PSCustomObject]@{} }
    if ($null -eq $config.PSObject.Properties["hosts"] -or $null -eq $config.hosts) {
        $config | Add-Member -NotePropertyName "hosts" -NotePropertyValue ([PSCustomObject]@{}) -Force
    }
    $hostsObj = $config.hosts

    foreach ($prop in @($hostsObj.PSObject.Properties)) {
        if ($prop.Name -ieq $hubId) { continue }
        $entry = $prop.Value
        if ($null -eq $entry -or $entry -is [string] -or $entry -is [System.ValueType]) { continue }
        $roleProp = $entry.PSObject.Properties["role"]
        if ($null -ne $roleProp -and ([string]$roleProp.Value).Trim().ToLowerInvariant() -eq "hub") {
            $roleProp.Value = "peer"
            Write-Warn "hosts.json: '$($prop.Name)' had role 'hub'; changed to 'peer' (hub is '$hubId' from hub-host.json)."
        }
    }

    $existingProp = $null
    foreach ($prop in @($hostsObj.PSObject.Properties)) {
        if ($prop.Name -ieq $hubId) { $existingProp = $prop; break }
    }
    if ($null -ne $existingProp -and $null -ne $existingProp.Value -and -not ($existingProp.Value -is [string]) -and -not ($existingProp.Value -is [System.ValueType])) {
        $target = $existingProp.Value
        foreach ($kv in @($hubEntry.PSObject.Properties)) {
            $target | Add-Member -NotePropertyName $kv.Name -NotePropertyValue $kv.Value -Force
        }
    } else {
        if ($null -ne $existingProp) { $hostsObj.PSObject.Properties.Remove($existingProp.Name) }
        $hostsObj | Add-Member -NotePropertyName $hubId -NotePropertyValue $hubEntry -Force
    }

    $configDir = Split-Path -Parent $hostsPath
    if (-not (Test-Path -LiteralPath $configDir)) {
        New-Item -ItemType Directory -Path $configDir -Force | Out-Null
    }
    Write-Utf8NoBom -Path $hostsPath -Content (($config | ConvertTo-Json -Depth 20) + "`r`n")
    return $true
}

function Write-SelfJson {
    # Spec 2.2: state/self.json = {"version":1,"hostId":"<id>","writtenAt":"<UTC ISO>"} (UTF-8, no BOM).
    param(
        [Parameter(Mandatory = $true)][string]$BridgeRoot,
        [Parameter(Mandatory = $true)][string]$HostId
    )
    $stateDir = Join-Path $BridgeRoot "state"
    if (-not (Test-Path -LiteralPath $stateDir)) {
        New-Item -ItemType Directory -Path $stateDir -Force | Out-Null
    }
    $writtenAt = [DateTime]::UtcNow.ToString("yyyy-MM-ddTHH:mm:ssZ", [System.Globalization.CultureInfo]::InvariantCulture)
    $idJson = ConvertTo-Json -InputObject $HostId -Compress
    $content = '{"version":1,"hostId":' + $idJson + ',"writtenAt":"' + $writtenAt + '"}' + "`n"
    $path = Join-Path $stateDir "self.json"
    Write-Utf8NoBom -Path $path -Content $content
    return $path
}

function Get-LegacyRootNotices {
    # Spec 6.1 (M-6): messages about legacy install roots. Never deletes anything.
    param(
        [Parameter(Mandatory = $true)][string]$BridgeRoot,
        [string[]]$Candidates = @()
    )
    $notices = New-Object System.Collections.Generic.List[string]
    foreach ($candidateRoot in $Candidates) {
        if ([string]::IsNullOrWhiteSpace($candidateRoot)) { continue }
        if (-not (Test-Path -LiteralPath $candidateRoot -PathType Container)) { continue }
        if (Test-PathRelated -PathA $candidateRoot -PathB $BridgeRoot) { continue }
        if (Test-Path -LiteralPath (Join-Path $candidateRoot "dashboard\token.txt") -PathType Leaf) {
            $notices.Add("Legacy location '$candidateRoot' may be in use as the hub repository (dashboard\token.txt exists); deletion is NOT recommended.")
        } else {
            $notices.Add("Legacy install '$candidateRoot' is no longer needed. Verify MeshDeck works from '$BridgeRoot', then delete it manually.")
        }
        if (Test-Path -LiteralPath (Join-Path $candidateRoot "state") -PathType Container) {
            $notices.Add("Legacy state '$(Join-Path $candidateRoot 'state')' was NOT migrated (copy it manually if needed).")
        }
    }
    return $notices.ToArray()
}

function Split-SshdManagedBlocks {
    # Removes every managed block (current and legacy markers) from sshd_config lines.
    # Returns Filtered (remaining lines) and ExistingAllowUsers (users found on AllowUsers lines inside managed blocks).
    param([string[]]$Lines = @())
    $filtered = New-Object System.Collections.Generic.List[string]
    $existingUsers = New-Object System.Collections.Generic.List[string]
    $inManagedBlock = $false
    foreach ($line in $Lines) {
        # MIGRATION(sshd-markers): also strip legacy TWO-PC-BRIDGE / TWO-PC-BRIDGE-MATCH blocks.
        if ($line -match "^\s*#\s*BEGIN (MESHDECK|TWO-PC-BRIDGE)(-MATCH)?\s*$") {
            $inManagedBlock = $true
            continue
        }
        # MIGRATION(sshd-markers): legacy END markers.
        if ($line -match "^\s*#\s*END (MESHDECK|TWO-PC-BRIDGE)(-MATCH)?\s*$") {
            $inManagedBlock = $false
            continue
        }
        if ($inManagedBlock) {
            if ($line -match "^\s*AllowUsers\s+(.+?)\s*$") {
                foreach ($u in ($matches[1] -split "\s+")) {
                    if ($u) { $existingUsers.Add($u) }
                }
            }
            continue
        }
        # MIGRATION(sshd-markers): rename the legacy comment prefix to the MeshDeck one.
        if ($line -match "^(\s*)#\s*\[managed by two-pc-bridge\]\s?(.*)$") {
            $line = "$($matches[1])# [managed by meshdeck] $($matches[2])"
        }
        $filtered.Add($line)
    }
    # m-4: Unterminated is true when a BEGIN marker has no END; the caller must not rewrite sshd_config then.
    return [PSCustomObject]@{
        Filtered           = $filtered.ToArray()
        ExistingAllowUsers = $existingUsers.ToArray()
        Unterminated       = $inManagedBlock
    }
}

function Get-SshdAllowUsers {
    # Spec 2.6 (B-1): current user + AllowUsers already in the managed block + every hosts.json user.
    # Case-insensitive de-duplication keeping first-seen order. Invalid names are dropped with a warning.
    # Returns an empty array (= do not write AllowUsers) when the current user name itself is invalid.
    param(
        [string]$CurrentUser,
        [string[]]$ExistingAllowUsers = @(),
        [object]$HostsConfig = $null
    )
    $pattern = '^[A-Za-z0-9._-]{1,32}$'
    if ([string]::IsNullOrWhiteSpace($CurrentUser) -or $CurrentUser -notmatch $pattern) {
        Write-Warn "Current user name '$CurrentUser' does not match $pattern; AllowUsers will NOT be written (avoids locking everyone out)."
        return @()
    }
    $candidates = New-Object System.Collections.Generic.List[string]
    $candidates.Add($CurrentUser)
    foreach ($u in @($ExistingAllowUsers)) { $candidates.Add([string]$u) }
    if ($null -ne $HostsConfig) {
        foreach ($h in @(Get-NormalizedHosts -Hosts $HostsConfig)) {
            $candidates.Add([string]$h.User)
        }
    }
    $result = New-Object System.Collections.Generic.List[string]
    $seen = @{}
    foreach ($u in $candidates) {
        if ([string]::IsNullOrWhiteSpace($u)) { continue }
        $u = $u.Trim()
        if ($u -notmatch $pattern) {
            Write-Warn "Ignoring invalid AllowUsers entry '$u' (must match $pattern)."
            continue
        }
        $key = $u.ToLowerInvariant()
        if ($seen.ContainsKey($key)) { continue }
        $seen[$key] = $true
        $result.Add($u)
    }
    return $result.ToArray()
}

function Get-UpdatedUserPath {
    # Spec 6.1 / MIGRATION(user-path): drop User PATH entries ending in \PCsetup\bridge and make sure the current root is present.
    param(
        [string]$UserPath,
        [Parameter(Mandatory = $true)][string]$BridgeRoot
    )
    $normalizedRoot = $BridgeRoot.TrimEnd("\")
    $kept = New-Object System.Collections.Generic.List[string]
    $removed = New-Object System.Collections.Generic.List[string]
    $hasRoot = $false
    if (-not [string]::IsNullOrWhiteSpace($UserPath)) {
        foreach ($entry in ($UserPath -split ";")) {
            if ([string]::IsNullOrWhiteSpace($entry)) { continue }
            $trimmed = $entry.Trim().TrimEnd("\")
            if ($trimmed -ieq $normalizedRoot) {
                $hasRoot = $true
                $kept.Add($entry)
                continue
            }
            # MIGRATION(user-path): legacy bridge directory (...\PCsetup\bridge).
            if ($trimmed -like "*\PCsetup\bridge") {
                $removed.Add($entry)
                continue
            }
            $kept.Add($entry)
        }
    }
    if (-not $hasRoot) { $kept.Add($normalizedRoot) }
    return [PSCustomObject]@{
        Path    = ($kept.ToArray() -join ";")
        Removed = $removed.ToArray()
        Added   = (-not $hasRoot)
    }
}

function Update-AgentRunnerTask {
    # Spec 6.1 (M-5): unregister the legacy runner task, then register the task from this root's runner.
    param([Parameter(Mandatory = $true)][string]$BridgeRoot)
    # MIGRATION(runner-task): legacy scheduled task name.
    $legacyTaskName = "TwoPC-Bridge-AgentRunner"
    $legacyTask = Get-ScheduledTask -TaskName $legacyTaskName -ErrorAction SilentlyContinue
    if ($null -ne $legacyTask) {
        try {
            Unregister-ScheduledTask -TaskName $legacyTaskName -Confirm:$false -ErrorAction Stop
            Write-Ok "Unregistered legacy scheduled task '$legacyTaskName'."
        } catch {
            Write-Warn "Could not unregister legacy scheduled task '$legacyTaskName': $($_.Exception.Message)"
        }
    }
    $runnerScript = Join-Path $BridgeRoot "runner\agent-runner.ps1"
    if (-not (Test-Path -LiteralPath $runnerScript -PathType Leaf)) {
        Write-Info "runner\agent-runner.ps1 not found under $BridgeRoot; skipped runner task registration."
        return
    }
    $runnerOut = (& powershell.exe -NoProfile -ExecutionPolicy Bypass -File $runnerScript -InstallTask 2>&1 | Out-String).Trim()
    if ($LASTEXITCODE -eq 0) {
        Write-Ok "Registered agent runner task from $runnerScript."
    } else {
        Write-Warn "agent-runner.ps1 -InstallTask exited with code $LASTEXITCODE."
    }
    if ($runnerOut) {
        foreach ($line in ($runnerOut -split "`r?`n")) { Write-Info "  $line" }
    }
}

# Validate RustDesk password early if provided via parameter or environment variable
$effectiveRustDeskPassword = Get-EffectiveRustDeskPassword -Explicit $RustDeskPassword
if (-not [string]::IsNullOrEmpty($effectiveRustDeskPassword) -and ($effectiveRustDeskPassword -notmatch '^[A-Za-z0-9]{12,64}$')) {
    Write-Host "ERROR: RustDesk password must match ^[A-Za-z0-9]{12,64}$ (12-64 ASCII alphanumeric characters)." -ForegroundColor Red
    exit 1
}

# Require Administrator elevation
if (-not (Test-IsAdministrator)) {
    Write-Host "ERROR: Install-Bridge.ps1 must be run as Administrator." -ForegroundColor Red
    Write-Host "Open an elevated PowerShell window and run this script again." -ForegroundColor Red
    exit 1
}

$bridgeRoot = Split-Path -Parent $PSScriptRoot
$hostsPath = Join-Path $bridgeRoot "config\hosts.json"
if ($HubRecoveryOnly) {
    $recoveryConfig = Get-BridgeHosts -Path $hostsPath
    $recoveryHub = Get-HubHost -Config $recoveryConfig
    $recoveryHubId = [string]$recoveryHub.HubId
    if ([string]::IsNullOrWhiteSpace($recoveryHubId) -or ($recoveryHubId -ine [string](Resolve-SelfHostId -Config $recoveryConfig))) {
        Write-Host "ERROR: -HubRecoveryOnly is for the hub PC only." -ForegroundColor Red
        exit 1
    }
    Write-Step "Hub recovery mode: RustDesk password + Tailscale unattended + hub autostart"
    if (Set-HubRecoveryAccess -Root $bridgeRoot -Password $effectiveRustDeskPassword -Port (Get-HubDashboardPort -Hub $recoveryHub.Hub)) {
        Write-Host "This hub can be reached from outside after a reboot. Now test it from a phone on mobile data." -ForegroundColor Green
        exit 0
    }
    Write-Host "This hub can NOT be recovered from outside yet. Fix the MISSING items above." -ForegroundColor Red
    exit 1
}
if ($RepairRustDesk) {
    Write-Step "Repair mode: RustDesk Direct IP + Firewall + Verification"
    $ok = Repair-RustDeskDirectIp -Strict -Password $effectiveRustDeskPassword
    Remove-LegacyFirewallRules -RustDeskOnly
    Configure-RustDeskFirewall
    if ($ok) {
        Write-Host ""
        Write-Host "RustDesk Direct IP repair completed and verified (TCP 21118 LISTEN)." -ForegroundColor Green
        exit 0
    } else {
        Write-Host ""
        Write-Host "RustDesk Direct IP repair completed with verification failures." -ForegroundColor Red
        exit 1
    }
}

# ---------------------------------------------------------------------------
# Step 0: Migrate configuration (hosts.json hand-over, hub-host merge, host ID)
# ---------------------------------------------------------------------------
Write-Step "Step 0: Preparing configuration and host ID"
$legacyRoots = Get-LegacyRootCandidates
$copiedFrom = Copy-LegacyHostsJson -BridgeRoot $bridgeRoot -Candidates $legacyRoots
if ($copiedFrom) {
    Write-Ok "Copied hosts.json from legacy install: $copiedFrom"
}
if (Merge-HubHostJson -BridgeRoot $bridgeRoot) {
    Write-Ok "Merged config\hub-host.json into config\hosts.json."
}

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

$HostId = Resolve-SelfHostId -Explicit $HostId -BridgeRoot $bridgeRoot -Config $hostsConfig
if ([string]::IsNullOrWhiteSpace($HostId)) {
    Write-Host "ERROR: Could not resolve this PC's host ID (computer '$env:COMPUTERNAME'). Specify -HostId <id> (e.g. -HostId win-peer)." -ForegroundColor Red
    exit 2
}
if ($HostId -notmatch '^[A-Za-z0-9][A-Za-z0-9._-]{0,63}$') {
    Write-Host "ERROR: Invalid -HostId '$HostId' (letters, digits, '.', '_', '-' only)." -ForegroundColor Red
    exit 2
}
$selfJsonPath = Write-SelfJson -BridgeRoot $bridgeRoot -HostId $HostId
Write-Ok "Wrote $selfJsonPath (hostId '$HostId')."

foreach ($notice in (Get-LegacyRootNotices -BridgeRoot $bridgeRoot -Candidates $legacyRoots)) {
    Write-Info $notice
}

$hubInfo = Get-HubHost -Config $hostsConfig
$isHub = (-not [string]::IsNullOrWhiteSpace($hubInfo.HubId)) -and ($hubInfo.HubId -ieq $HostId)
if ($hubInfo.Status -eq "legacy" -or $hubInfo.Status -eq "none" -or $hubInfo.Status -eq "ambiguous") {
    Write-Warn $hubInfo.Message
}
$selfEntry = $null
foreach ($h in @(Get-NormalizedHosts -Hosts $hostsConfig)) {
    if ($h.Name -ieq $HostId) { $selfEntry = $h; break }
}
$selfHostname = if ($null -ne $selfEntry) { $selfEntry.Hostname } else { $env:COMPUTERNAME }

Write-Host "MeshDeck Installer" -ForegroundColor Cyan
Write-Host "HostId: $HostId ($selfHostname) | Hub: $(if ($isHub) { 'yes' } else { 'no' }) | BridgeRoot: $bridgeRoot"

# ---------------------------------------------------------------------------
# Step 1: Set active network adapter profile to Private
# ---------------------------------------------------------------------------
Write-Step "Step 1: Setting active network profile to Private"
try {
    $targetAdapter = $null
    if ($InterfaceAlias) {
        $targetAdapter = Get-NetAdapter -Name $InterfaceAlias -ErrorAction Stop
    } else {
        $defaultRoutes = @(Get-NetRoute -DestinationPrefix "0.0.0.0/0" -AddressFamily IPv4 -ErrorAction SilentlyContinue |
            Sort-Object RouteMetric, InterfaceMetric)
        foreach ($route in $defaultRoutes) {
            $candidate = Get-NetAdapter -InterfaceIndex $route.InterfaceIndex -ErrorAction SilentlyContinue
            if ($null -ne $candidate -and $candidate.Status -eq "Up") {
                $targetAdapter = $candidate
                break
            }
        }
        if ($null -eq $targetAdapter) {
            $targetAdapter = Get-NetAdapter -Physical -ErrorAction SilentlyContinue |
                Where-Object { $_.Status -eq "Up" } |
                Select-Object -First 1
        }
    }

    if ($null -eq $targetAdapter) {
        Write-Warn "No active UP network adapter found. Skipping network profile update."
    } else {
        $profile = Get-NetConnectionProfile -InterfaceIndex $targetAdapter.ifIndex -ErrorAction SilentlyContinue
        if ($null -eq $profile) {
            Write-Warn "No connection profile found for adapter '$($targetAdapter.Name)' (ifIndex=$($targetAdapter.ifIndex))."
        } elseif ($profile.NetworkCategory -eq "DomainAuthenticated") {
            Write-Info "Adapter '$($targetAdapter.Name)' is DomainAuthenticated; leaving unchanged."
        } elseif ($profile.NetworkCategory -eq "Private") {
            Write-Ok "Adapter '$($targetAdapter.Name)' is already set to Private."
        } else {
            Set-NetConnectionProfile -InterfaceIndex $targetAdapter.ifIndex -NetworkCategory Private
            Write-Ok "Set adapter '$($targetAdapter.Name)' profile from '$($profile.NetworkCategory)' to 'Private'."
        }
    }

} catch {
    Write-Warn "Failed to update network profile: $($_.Exception.Message)"
}

# ---------------------------------------------------------------------------
# Step 2: Install and start OpenSSH Server
# ---------------------------------------------------------------------------
Write-Step "Step 2: Ensuring OpenSSH Server is installed and running"
$sshCapabilityName = "OpenSSH.Server~~~~0.0.1.0"
$sshCap = Get-WindowsCapability -Online -Name $sshCapabilityName
if ($sshCap.State -ne "Installed") {
    Write-Info "Installing Windows capability $sshCapabilityName..."
    $installResult = Add-WindowsCapability -Online -Name $sshCapabilityName
    if ($installResult.RestartNeeded) {
        Write-Warn "OpenSSH installation reported that a reboot may be required."
    }
    Write-Ok "Installed $sshCapabilityName."
} else {
    Write-Ok "$sshCapabilityName is already installed."
}

$sshdSvc = Get-Service -Name "sshd" -ErrorAction SilentlyContinue
if ($null -eq $sshdSvc) {
    Write-Warn "Service 'sshd' not found after Windows capability step. Falling back to Win32-OpenSSH MSI via winget..."
    $wingetCmdForSsh = Get-Command "winget.exe" -ErrorAction SilentlyContinue
    if ($null -ne $wingetCmdForSsh) {
        $msiOut = (& winget.exe install --id Microsoft.OpenSSH.Preview --exact --accept-package-agreements --accept-source-agreements --silent --override "ADDLOCAL=Server /qn" 2>&1 | Out-String)
        $msiExit = $LASTEXITCODE
        if ($msiExit -eq 0) {
            Write-Ok "Installed Microsoft.OpenSSH.Preview (Server) via winget."
        } else {
            Write-Warn "winget Microsoft.OpenSSH.Preview returned exit code $msiExit."
            $msiTrim = $msiOut.Trim()
            if ($msiTrim) {
                $msiLast = ($msiTrim -split "`r?`n") | Select-Object -Last 5
                foreach ($line in $msiLast) {
                    Write-Info "  $line"
                }
            }
        }
    } else {
        Write-Warn "winget.exe not found; cannot run Win32-OpenSSH MSI fallback."
    }

    $sshdSvc = Get-Service -Name "sshd" -ErrorAction SilentlyContinue
    $installSshdScript = "C:\Program Files\OpenSSH\install-sshd.ps1"
    if ($null -eq $sshdSvc -and (Test-Path -LiteralPath $installSshdScript)) {
        Write-Info "Running $installSshdScript to register sshd service..."
        & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $installSshdScript
        if ($LASTEXITCODE -eq 0) {
            Write-Ok "Executed install-sshd.ps1 successfully."
        } else {
            Write-Warn "install-sshd.ps1 exited with code $LASTEXITCODE."
        }
    }
}

foreach ($svcName in @("sshd", "ssh-agent")) {
    $svc = Get-Service -Name $svcName -ErrorAction SilentlyContinue
    if ($null -eq $svc) {
        Write-Warn "Service '$svcName' was not found."
        continue
    }
    if ($svc.StartType -ne "Automatic") {
        Set-Service -Name $svcName -StartupType Automatic
        Write-Ok "Set service '$svcName' startup type to Automatic."
    } else {
        Write-Ok "Service '$svcName' startup type is already Automatic."
    }
}

$sshdSvc = Get-Service -Name "sshd" -ErrorAction SilentlyContinue
$sshdPendingReboot = ($null -eq $sshdSvc)
if ($sshdPendingReboot) {
    Write-Warn "Service 'sshd' is still not registered (reboot or manual OpenSSH install may be required)."
    Write-Warn "Continuing with remaining setup steps (winget, firewall, power, PATH)..."
} elseif ($sshdSvc.Status -ne "Running") {
    Start-Service -Name "sshd"
    Write-Ok "Started service 'sshd'."
} else {
    Write-Ok "Service 'sshd' is already running."
}

# ---------------------------------------------------------------------------
# Step 3: Install winget packages
# ---------------------------------------------------------------------------
Write-Step "Step 3: Installing prerequisite packages via winget"
$wingetPackages = @(
    "Microsoft.PowerShell",
    "Git.Git",
    "OpenJS.NodeJS.LTS",
    "Tailscale.Tailscale",
    "GitHub.cli"
)

if ($SkipWinget) {
    Write-Info "Skipped winget package installation (-SkipWinget)."
} else {
    $wingetCmd = Get-Command "winget.exe" -ErrorAction SilentlyContinue
    if ($null -eq $wingetCmd) {
        Write-Warn "winget.exe not found in PATH. Skipping package installation."
    } else {
        foreach ($pkgId in $wingetPackages) {
            $alreadyInstalled = $false
            $escapedId = [regex]::Escape($pkgId)
            $listOutput = (& winget.exe list --id $pkgId --exact --accept-source-agreements 2>&1 | Out-String)
            if ($LASTEXITCODE -eq 0 -and $listOutput -match $escapedId) {
                $alreadyInstalled = $true
            }

            if ($alreadyInstalled) {
                Write-Ok "Already installed: $pkgId"
                continue
            }

            Write-Info "Installing: $pkgId"
            $installOutput = (& winget.exe install --id $pkgId --exact --accept-package-agreements --accept-source-agreements --silent 2>&1 | Out-String)
            $exitCode = $LASTEXITCODE
            if ($exitCode -eq 0) {
                Write-Ok "Installed: $pkgId"
            } elseif ($exitCode -eq -1978335189 -or $exitCode -eq -1978335135 -or $installOutput -match "already installed|No applicable update") {
                Write-Ok "Already installed (no change): $pkgId"
            } else {
                Write-Warn "winget install returned exit code $exitCode for '$pkgId'. Continuing."
                $trimmed = $installOutput.Trim()
                if ($trimmed) {
                    $lastLines = ($trimmed -split "`r?`n") | Select-Object -Last 3
                    foreach ($line in $lastLines) {
                        Write-Info "  $line"
                    }
                }
            }
        }
    }

    # Install RustDesk directly from GitHub releases (not in winget repo)
    $rustdeskExePath = "C:\Program Files\RustDesk\rustdesk.exe"
    if (Test-Path -LiteralPath $rustdeskExePath) {
        Write-Ok "Already installed: RustDesk ($rustdeskExePath)"
    } else {
        Write-Info "Checking GitHub releases for latest RustDesk Windows x86_64 installer..."
        try {
            [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
            $headers = @{ "User-Agent" = "MeshDeck-Installer" }
            $release = Invoke-RestMethod -Uri "https://api.github.com/repos/rustdesk/rustdesk/releases/latest" -Headers $headers -TimeoutSec 20
            $msiAsset = $release.assets | Where-Object { $_.name -match "^rustdesk-.*-x86_64\.msi$" } | Select-Object -First 1
            $exeAsset = $release.assets | Where-Object { $_.name -match "^rustdesk-.*-x86_64\.exe$" } | Select-Object -First 1
            if ($null -ne $msiAsset) {
                $installerPath = Join-Path $env:TEMP $msiAsset.name
                Write-Info "Downloading $($msiAsset.name) to $installerPath ..."
                Invoke-WebRequest -Uri $msiAsset.browser_download_url -Headers $headers -OutFile $installerPath -UseBasicParsing -TimeoutSec 120
                Write-Info "Installing RustDesk MSI silently..."
                $proc = Start-Process -FilePath "msiexec.exe" -ArgumentList @("/i", "`"$installerPath`"", "/qn", "/norestart") -Wait -PassThru
                if ($proc.ExitCode -eq 0 -or (Test-Path -LiteralPath $rustdeskExePath)) {
                    Write-Ok "Installed RustDesk ($($msiAsset.name))."
                } else {
                    Write-Warn "RustDesk MSI installer exited with code $($proc.ExitCode)."
                }
            } elseif ($null -ne $exeAsset) {
                $installerPath = Join-Path $env:TEMP $exeAsset.name
                Write-Info "Downloading $($exeAsset.name) to $installerPath ..."
                Invoke-WebRequest -Uri $exeAsset.browser_download_url -Headers $headers -OutFile $installerPath -UseBasicParsing -TimeoutSec 120
                Write-Info "Installing RustDesk EXE silently (waiting up to 45s)..."
                $proc = Start-Process -FilePath $installerPath -ArgumentList "--silent-install" -PassThru
                $deadline = (Get-Date).AddSeconds(45)
                $installedOk = $false
                while ((Get-Date) -lt $deadline) {
                    if ($proc.HasExited) {
                        $installedOk = ($proc.ExitCode -eq 0 -or (Test-Path -LiteralPath $rustdeskExePath))
                        break
                    }
                    $rdSvc = Get-Service -Name "RustDesk" -ErrorAction SilentlyContinue
                    if ((Test-Path -LiteralPath $rustdeskExePath) -and ($null -ne $rdSvc) -and ($rdSvc.Status -eq "Running")) {
                        $installedOk = $true
                        break
                    }
                    Start-Sleep -Seconds 2
                }
                if ($installedOk -or (Test-Path -LiteralPath $rustdeskExePath)) {
                    Write-Ok "Installed RustDesk ($($exeAsset.name))."
                } else {
                    Write-Warn "RustDesk silent installer did not finish within 45s; continuing."
                }
            } else {
                Write-Warn "No matching RustDesk x86_64 installer asset found in latest GitHub release."
            }
        } catch {
            Write-Warn "RustDesk download/install skipped due to error: $($_.Exception.Message)"
        }
    }
}

# Always ensure RustDesk Direct IP access is enabled on Windows (service + user configs)
Write-Step "Step 3b: Configuring RustDesk Direct IP Access (TCP 21118)"
[void](Repair-RustDeskDirectIp -Password $effectiveRustDeskPassword)

# ---------------------------------------------------------------------------
# Step 4: Backup, update, and validate sshd_config
# ---------------------------------------------------------------------------
Write-Step "Step 4: Updating and validating sshd_config"
$sshDataDir = "C:\ProgramData\ssh"
$sshdConfigPath = Join-Path $sshDataDir "sshd_config"
$sshdExeCandidates = @(
    "C:\Program Files\OpenSSH\sshd.exe",
    "C:\Windows\System32\OpenSSH\sshd.exe"
)
$sshdExePath = $sshdExeCandidates | Where-Object { Test-Path -LiteralPath $_ } | Select-Object -First 1
if (-not $sshdExePath) {
    $sshdExePath = "C:\Windows\System32\OpenSSH\sshd.exe"
}

$pwshLongPath = "C:\Program Files\PowerShell\7\pwsh.exe"
$pwshExists = Test-Path -LiteralPath $pwshLongPath
$skipSshdConfig = ($sshdPendingReboot -and -not (Test-Path -LiteralPath $sshdConfigPath))

if ($skipSshdConfig) {
    Write-Warn "Skipping sshd_config update until after reboot (sshd service/config not yet created)."
} else {
    # Wait up to 10 seconds for sshd_config to be generated on first start.
    $waitLimit = (Get-Date).AddSeconds(10)
    while (-not (Test-Path -LiteralPath $sshdConfigPath) -and (Get-Date) -lt $waitLimit) {
        Start-Sleep -Milliseconds 500
    }

    if (-not (Test-Path -LiteralPath $sshdConfigPath)) {
        Write-Host "ERROR: $sshdConfigPath does not exist even after starting sshd." -ForegroundColor Red
        exit 1
    }

$timestamp = Get-Date -Format "yyyyMMdd-HHmmss"
$backupPath = "$sshdConfigPath.$timestamp.bak"
Copy-Item -LiteralPath $sshdConfigPath -Destination $backupPath -Force
Write-Ok "Backed up sshd_config to $backupPath"

$rawConfig = [System.IO.File]::ReadAllText($sshdConfigPath, [System.Text.Encoding]::UTF8)
# Strip any UTF-8 BOM if present
if ($rawConfig.Length -gt 0 -and [int]$rawConfig[0] -eq 0xFEFF) {
    $rawConfig = $rawConfig.Substring(1)
}
$lines = @($rawConfig -split "`r?`n")

$pwshLongPath = "C:\Program Files\PowerShell\7\pwsh.exe"
$pwshExists = Test-Path -LiteralPath $pwshLongPath
$pwshShortSpec = "c:/progra~1/powershell/7/pwsh.exe"
if ($pwshExists) {
    $resolvedShort = Get-ShortPathIfExists -LongPath $pwshLongPath
    if ($resolvedShort -and $resolvedShort -notmatch "\s") {
        $pwshShortSpec = ($resolvedShort -replace "\\", "/").ToLowerInvariant()
    }
}

# Remove previously managed blocks (MeshDeck and legacy markers) and collect their AllowUsers
$managedSplit = Split-SshdManagedBlocks -Lines $lines
if ($managedSplit.Unterminated) {
    # m-4: rewriting now would drop every line after the open BEGIN marker.
    Write-Warn "sshd_config has a managed block (# BEGIN MESHDECK / TWO-PC-BRIDGE) without its END marker; it was left unchanged."
    Write-Host "ERROR: Fix the markers in sshd_config by hand and re-run the installer." -ForegroundColor Red
    exit 1
}
$filteredLines = @($managedSplit.Filtered)
$allowedUsers = @(Get-SshdAllowUsers -CurrentUser $env:USERNAME -ExistingAllowUsers @($managedSplit.ExistingAllowUsers) -HostsConfig $hostsConfig)

# Separate lines before the first Match block (global) and from the first Match block onward
$globalLines = New-Object System.Collections.Generic.List[string]
$matchLines = New-Object System.Collections.Generic.List[string]
$seenMatch = $false
$hasAdminMatch = $false
$inAdminMatch = $false
$hasAdminAuthKeys = $false

foreach ($line in $filteredLines) {
    if (-not $seenMatch -and $line -match "^\s*Match\s+") {
        $seenMatch = $true
    }

    if ($seenMatch) {
        if ($line -match "^\s*Match\s+") {
            $inAdminMatch = ($line -match "^\s*Match\s+Group\s+administrators\s*$")
            if ($inAdminMatch) {
                $hasAdminMatch = $true
            }
        } elseif ($inAdminMatch -and $line -match "^\s*AuthorizedKeysFile\s+__PROGRAMDATA__/ssh/administrators_authorized_keys\s*$") {
            $hasAdminAuthKeys = $true
        }
        $matchLines.Add($line)
    } else {
        # Comment out conflicting active global directives that our managed block controls
        if ($line -match "^\s*(PubkeyAuthentication|PermitEmptyPasswords|AllowUsers|PasswordAuthentication)\s+" -or
            $line -match "^\s*Subsystem\s+powershell\s+") {
            $globalLines.Add("# [managed by meshdeck] $line")
        } else {
            $globalLines.Add($line)
        }
    }
}

# Trim leading/trailing blank lines in preserved sections for cleaner output
while ($globalLines.Count -gt 0 -and [string]::IsNullOrWhiteSpace($globalLines[0])) {
    $globalLines.RemoveAt(0)
}
while ($globalLines.Count -gt 0 -and [string]::IsNullOrWhiteSpace($globalLines[$globalLines.Count - 1])) {
    $globalLines.RemoveAt($globalLines.Count - 1)
}
while ($matchLines.Count -gt 0 -and [string]::IsNullOrWhiteSpace($matchLines[$matchLines.Count - 1])) {
    $matchLines.RemoveAt($matchLines.Count - 1)
}

$managedGlobal = New-Object System.Collections.Generic.List[string]
$managedGlobal.Add("# BEGIN MESHDECK")
$managedGlobal.Add("PubkeyAuthentication yes")
$managedGlobal.Add("PermitEmptyPasswords no")
if ($allowedUsers.Count -gt 0) {
    $managedGlobal.Add("AllowUsers $($allowedUsers -join ' ')")
    Write-Ok "AllowUsers: $($allowedUsers -join ' ')"
}
if ($pwshExists) {
    $managedGlobal.Add("Subsystem powershell $pwshShortSpec -sshs -NoLogo")
    Write-Ok "Enabled OpenSSH PowerShell 7 subsystem: $pwshShortSpec"
} else {
    $managedGlobal.Add("# Subsystem powershell c:/progra~1/powershell/7/pwsh.exe -sshs -NoLogo")
    Write-Warn "PowerShell 7 not found at $pwshLongPath; Subsystem powershell left commented."
}

if ($LockDownSsh) {
    $managedGlobal.Add("PasswordAuthentication no")
    Write-Ok "PasswordAuthentication set to 'no' (-LockDownSsh)."
} else {
    $managedGlobal.Add("PasswordAuthentication yes")
    Write-Warn "PasswordAuthentication left enabled ('yes'). Verify key auth, then re-run with -LockDownSsh."
}
$managedGlobal.Add("# END MESHDECK")

# Assemble final sshd_config: managed global block FIRST (first match wins, above any Match block),
# then existing global lines, then existing Match blocks, then administrators Match block if missing.
$outputLines = New-Object System.Collections.Generic.List[string]
foreach ($l in $managedGlobal) { $outputLines.Add($l) }
if ($globalLines.Count -gt 0) {
    $outputLines.Add("")
    foreach ($l in $globalLines) { $outputLines.Add($l) }
}
if ($matchLines.Count -gt 0) {
    $outputLines.Add("")
    foreach ($l in $matchLines) { $outputLines.Add($l) }
}

if (-not ($hasAdminMatch -and $hasAdminAuthKeys)) {
    $outputLines.Add("")
    $outputLines.Add("# BEGIN MESHDECK-MATCH")
    $outputLines.Add("Match Group administrators")
    $outputLines.Add("       AuthorizedKeysFile __PROGRAMDATA__/ssh/administrators_authorized_keys")
    $outputLines.Add("# END MESHDECK-MATCH")
    Write-Ok "Added Match Group administrators block at end of sshd_config."
} else {
    Write-Ok "Preserved existing Match Group administrators block."
}

$finalConfig = ($outputLines -join "`r`n") + "`r`n"
Write-Utf8NoBom -Path $sshdConfigPath -Content $finalConfig

# Validate syntax with sshd.exe -t before restarting
if (Test-Path -LiteralPath $sshdExePath) {
    $validateOut = (& $sshdExePath -t -f $sshdConfigPath 2>&1 | Out-String)
    if ($LASTEXITCODE -ne 0) {
        Write-Host "ERROR: sshd_config validation failed! Restoring backup." -ForegroundColor Red
        Write-Host $validateOut -ForegroundColor Red
        Copy-Item -LiteralPath $backupPath -Destination $sshdConfigPath -Force
        Write-Warn "Restored $sshdConfigPath from $backupPath."
        exit 1
    }
    Write-Ok "Validated sshd_config syntax with $sshdExePath -t."
} else {
    Write-Warn "sshd.exe not found in Program Files\OpenSSH or System32\OpenSSH; skipped sshd -t syntax validation."
}
} # end if (-not $skipSshdConfig)

# ---------------------------------------------------------------------------
# Step 5: Set OpenSSH DefaultShell
# ---------------------------------------------------------------------------
Write-Step "Step 5: Configuring OpenSSH DefaultShell"
$openSshRegPath = "HKLM:\SOFTWARE\OpenSSH"
if (-not (Test-Path -LiteralPath $openSshRegPath)) {
    New-Item -Path $openSshRegPath -Force | Out-Null
}
$defaultShell = if ($pwshExists) {
    $pwshLongPath
} else {
    "C:\Windows\System32\WindowsPowerShell\v1.0\powershell.exe"
}
New-ItemProperty -Path $openSshRegPath -Name "DefaultShell" -Value $defaultShell -PropertyType String -Force | Out-Null
Write-Ok "Set DefaultShell to: $defaultShell"

# ---------------------------------------------------------------------------
# Step 6: Configure Windows Firewall rules
# ---------------------------------------------------------------------------
Write-Step "Step 6: Configuring Windows Firewall rules"
$allowedRemote = @("LocalSubnet", "100.64.0.0/10")

Ensure-FirewallRule `
    -Name "OpenSSH-Server-In-TCP" `
    -DisplayName "OpenSSH Server (sshd)" `
    -Description "Inbound rule for OpenSSH SSH Server restricted to LAN and Tailscale." `
    -Protocol "TCP" `
    -LocalPort 22 `
    -RemoteAddress $allowedRemote

Remove-LegacyFirewallRules
Configure-RustDeskFirewall

# Dashboard inbound rule only on the hub (spec 6.1, U-10). Peers lose any stale rule.
$dashboardRuleName = "MeshDeck-Dashboard-8766"
if ($isHub) {
    $dashboardPort = Get-HubDashboardPort -Hub $hubInfo.Hub
    Ensure-FirewallRule `
        -Name $dashboardRuleName `
        -DisplayName "MeshDeck Dashboard (TCP $dashboardPort)" `
        -Description "Inbound web dashboard access restricted to LAN and Tailscale." `
        -Protocol "TCP" `
        -LocalPort $dashboardPort `
        -RemoteAddress $allowedRemote
} else {
    if ($null -ne (Get-NetFirewallRule -Name $dashboardRuleName -ErrorAction SilentlyContinue)) {
        Remove-NetFirewallRule -Name $dashboardRuleName -ErrorAction SilentlyContinue
        Write-Ok "Removed '$dashboardRuleName' (this PC is not the hub)."
    } else {
        Write-Info "Skipped dashboard firewall rule (this PC is not the hub)."
    }
}

# ---------------------------------------------------------------------------
# Step 6b: Agent runner scheduled task (replace legacy task, spec 6.1 M-5)
# ---------------------------------------------------------------------------
Write-Step "Step 6b: Updating agent runner scheduled task"
Update-AgentRunnerTask -BridgeRoot $bridgeRoot

# ---------------------------------------------------------------------------
# Step 7: Power settings and WoL inspection
# ---------------------------------------------------------------------------
Write-Step "Step 7: Configuring AC power timeouts and checking Wake-on-LAN properties"
& powercfg.exe /change standby-timeout-ac 0
if ($LASTEXITCODE -eq 0) {
    Write-Ok "Disabled AC standby timeout (0)."
} else {
    Write-Warn "powercfg standby-timeout-ac returned exit code $LASTEXITCODE."
}

& powercfg.exe /change hibernate-timeout-ac 0
if ($LASTEXITCODE -eq 0) {
    Write-Ok "Disabled AC hibernate timeout (0)."
} else {
    Write-Warn "powercfg hibernate-timeout-ac returned exit code $LASTEXITCODE."
}

$hasBattery = $null -ne (Get-CimInstance -ClassName Win32_Battery -ErrorAction SilentlyContinue | Select-Object -First 1)
if ($hasBattery) {
    & powercfg.exe /setacvalueindex SCHEME_CURRENT SUB_BUTTONS LIDACTION 0
    if ($LASTEXITCODE -eq 0) {
        & powercfg.exe /setactive SCHEME_CURRENT
        Write-Ok "Configured laptop AC lid-close action to 'Do nothing' (battery setting untouched)."
    } else {
        Write-Warn "powercfg LIDACTION returned exit code $LASTEXITCODE."
    }
} else {
    Write-Info "No battery detected; skipped lid-close action (LIDACTION)."
}

$upAdapters = @(Get-NetAdapter -ErrorAction SilentlyContinue | Where-Object { $_.Status -eq "Up" })
$foundWol = $false
foreach ($adapter in $upAdapters) {
    $props = @(Get-NetAdapterAdvancedProperty -Name $adapter.Name -ErrorAction SilentlyContinue |
        Where-Object { $_.DisplayName -match "Wake|WOL|Magic" -or $_.RegistryKeyword -match "Wake|WOL|Magic" })
    foreach ($p in $props) {
        $foundWol = $true
        Write-Info "Adapter '$($adapter.Name)' | $($p.DisplayName) = $($p.DisplayValue)"
    }
}
if (-not $foundWol) {
    Write-Info "No Wake/WOL/Magic advanced properties reported on active adapters."
}

# ---------------------------------------------------------------------------
# Step 8: Add bridge root directory to User PATH
# ---------------------------------------------------------------------------
Write-Step "Step 8: Ensuring bridge directory is in User PATH"
$normalizedBridge = $bridgeRoot.TrimEnd("\")
$userPath = [Environment]::GetEnvironmentVariable("Path", "User")
$pathUpdate = Get-UpdatedUserPath -UserPath $userPath -BridgeRoot $normalizedBridge
foreach ($removedEntry in @($pathUpdate.Removed)) {
    Write-Ok "Removed legacy entry '$removedEntry' from User PATH."
}
if ($pathUpdate.Added -or @($pathUpdate.Removed).Count -gt 0) {
    [Environment]::SetEnvironmentVariable("Path", $pathUpdate.Path, "User")
}
if ($pathUpdate.Added) {
    Write-Ok "Added '$normalizedBridge' to User PATH."
} else {
    Write-Ok "'$normalizedBridge' is already in User PATH."
}

$sessionEntries = @($env:Path -split ";" | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })
$inSessionPath = $false
foreach ($entry in $sessionEntries) {
    if ($entry.Trim().TrimEnd("\") -ieq $normalizedBridge) {
        $inSessionPath = $true
        break
    }
}
if (-not $inSessionPath) {
    $env:Path = "$env:Path;$normalizedBridge"
}

# ---------------------------------------------------------------------------
# Step 9: Restart sshd service
# ---------------------------------------------------------------------------
Write-Step "Step 9: Restarting sshd service"
if ($sshdPendingReboot) {
    Write-Warn "Skipped sshd restart because Windows reboot is required to finish registering 'sshd'."
} else {
    Restart-Service -Name "sshd" -Force
    Start-Sleep -Seconds 1
    $sshdSvc = Get-Service -Name "sshd" -ErrorAction Stop
    if ($sshdSvc.Status -ne "Running") {
        Write-Host "ERROR: sshd service is not running after restart (Status=$($sshdSvc.Status))." -ForegroundColor Red
        exit 1
    }
    Write-Ok "Service 'sshd' restarted and running."
}

# ---------------------------------------------------------------------------
# Step 9b: Hub recovery access (mandatory on the hub)
# ---------------------------------------------------------------------------
$recoveryOk = $true
if (-not $isHub) {
    # Peers: the hub sets the RustDesk password over SSH on approval; Tailscale must be up before anyone logs in.
    $peerTsExe = Join-Path $env:ProgramFiles 'Tailscale\tailscale.exe'
    if (Test-Path -LiteralPath $peerTsExe) {
        & $peerTsExe set --unattended=true | Out-Null
        if ($LASTEXITCODE -eq 0) { Write-Ok "Tailscale stays connected before login (unattended mode)." }
        else { Write-Warn "tailscale set --unattended failed (exit $LASTEXITCODE); log in to Tailscale, then re-run." }
    }
}
if ($isHub) {
    Write-Step "Step 9b: Making this hub recoverable from outside"
    $recoveryOk = Set-HubRecoveryAccess -Root $bridgeRoot -Password $effectiveRustDeskPassword -Port (Get-HubDashboardPort -Hub $hubInfo.Hub)
}

# ---------------------------------------------------------------------------
# Step 10: Run local verification tests
# ---------------------------------------------------------------------------
if ($sshdPendingReboot) {
    Write-Warn "Skipped Test-Bridge.ps1 -Local because 'sshd' is pending reboot."
} elseif (-not $SkipTests) {
    Write-Step "Step 10: Running Test-Bridge.ps1 -Local"
    $testScript = Join-Path $PSScriptRoot "Test-Bridge.ps1"
    if (Test-Path -LiteralPath $testScript) {
        & $testScript -Local
        $testExit = $LASTEXITCODE
        if ($testExit -ne 0) {
            Write-Warn "Test-Bridge.ps1 -Local reported failures (exit code $testExit). Review output above (some items may be pending Register-PeerKey.ps1 or -LockDownSsh)."
        }
    } else {
        Write-Warn "Test-Bridge.ps1 not found at $testScript."
    }
} else {
    Write-Info "Skipped Test-Bridge.ps1 -Local (-SkipTests)."
}

Write-Host ""
if ($sshdPendingReboot) {
    Write-Host "=====================================================================" -ForegroundColor Yellow
    Write-Host "ACTION REQUIRED: REBOOT THIS PC to finish installing OpenSSH Server." -ForegroundColor Yellow
    Write-Host "After reboot, run in Administrator PowerShell:" -ForegroundColor Yellow
    Write-Host "  powershell -NoProfile -ExecutionPolicy Bypass -File `"$PSCommandPath`" -HostId $HostId -SkipWinget" -ForegroundColor Yellow
    Write-Host "=====================================================================" -ForegroundColor Yellow
} else {
    Write-Host "Install-Bridge.ps1 completed for host '$HostId'." -ForegroundColor Green
    if (-not $LockDownSsh) {
        Write-Host "Next steps: Run Register-PeerKey.ps1 -HostId $HostId, verify SSH key auth from the hub, then re-run Install-Bridge.ps1 -HostId $HostId -LockDownSsh." -ForegroundColor Yellow
    }
}
if (-not $recoveryOk) {
    Write-Host "INCOMPLETE: this hub can NOT be recovered from outside after a reboot (see the MISSING items in Step 9b)." -ForegroundColor Red
    exit 1
}
exit 0
