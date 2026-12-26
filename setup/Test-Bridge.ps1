<#
.SYNOPSIS
    Verifies local setup and optional peer connectivity for a MeshDeck
    node.

.PARAMETER Local
    Run local checks on this machine. Enabled by default when -Peer is omitted.

.PARAMETER Peer
    SSH host alias (e.g., win-peer, win-peer-ts, hub-pc, hub-pc-ts) to test
    end-to-end connectivity, key auth, password rejection, admin elevation,
    and PowerShell 7 remoting.

.PARAMETER IncludeAgents
    When combined with -Peer, also test agent CLI round-trips (agy, claude, cursor).
#>
[CmdletBinding()]
param(
    [switch]$Local,

    [string]$Peer,

    [switch]$IncludeAgents
)

Set-StrictMode -Version Latest
$ErrorActionPreference = "Continue"

$script:PassCount = 0
$script:WarnCount = 0
$script:FailCount = 0

function Write-Pass {
    param([string]$Check, [string]$Detail = "")
    $script:PassCount++
    $suffix = if ($Detail) { " - $Detail" } else { "" }
    Write-Host "[PASS] $Check$suffix" -ForegroundColor Green
}

function Write-Warn {
    param([string]$Check, [string]$Detail = "")
    $script:WarnCount++
    $suffix = if ($Detail) { " - $Detail" } else { "" }
    Write-Host "[WARN] $Check$suffix" -ForegroundColor Yellow
}

function Write-Fail {
    param([string]$Check, [string]$Detail = "")
    $script:FailCount++
    $suffix = if ($Detail) { " - $Detail" } else { "" }
    Write-Host "[FAIL] $Check$suffix" -ForegroundColor Red
}

function Write-Info {
    param([string]$Message)
    Write-Host "[INFO] $Message" -ForegroundColor Gray
}

function Test-IsAdministrator {
    $identity = [Security.Principal.WindowsIdentity]::GetCurrent()
    $principal = New-Object Security.Principal.WindowsPrincipal($identity)
    return $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

function Find-Executable {
    param(
        [string[]]$CommandNames,
        [string[]]$FallbackPaths
    )
    foreach ($name in $CommandNames) {
        $cmd = Get-Command $name -ErrorAction SilentlyContinue
        if ($null -ne $cmd) {
            return $cmd.Source
        }
    }
    foreach ($path in $FallbackPaths) {
        if (Test-Path -LiteralPath $path) {
            return $path
        }
    }
    return $null
}

function Test-PathContains {
    param([string]$PathValue, [string]$TargetDir)
    if ([string]::IsNullOrWhiteSpace($PathValue)) {
        return $false
    }
    $normTarget = $TargetDir.TrimEnd("\")
    foreach ($entry in ($PathValue -split ";")) {
        if (-not [string]::IsNullOrWhiteSpace($entry) -and ($entry.Trim().TrimEnd("\") -ieq $normTarget)) {
            return $true
        }
    }
    return $false
}

$runLocal = $Local.IsPresent -or (-not $Peer)
$bridgeRoot = Split-Path -Parent $PSScriptRoot

# ---------------------------------------------------------------------------
# Local Checks
# ---------------------------------------------------------------------------
if ($runLocal) {
    Write-Host "=== Local Bridge Checks ===" -ForegroundColor Cyan

    # 1. sshd service
    $sshdSvc = Get-Service -Name "sshd" -ErrorAction SilentlyContinue
    if ($null -eq $sshdSvc) {
        Write-Fail "sshd service" "Service not found"
    } elseif ($sshdSvc.Status -eq "Running" -and $sshdSvc.StartType -eq "Automatic") {
        Write-Pass "sshd service" "Status=Running, StartType=Automatic"
    } else {
        Write-Fail "sshd service" "Status=$($sshdSvc.Status), StartType=$($sshdSvc.StartType)"
    }

    # 2. Firewall rule OpenSSH-Server-In-TCP
    $fwRule = Get-NetFirewallRule -Name "OpenSSH-Server-In-TCP" -ErrorAction SilentlyContinue
    if ($null -eq $fwRule) {
        Write-Fail "Firewall OpenSSH-Server-In-TCP" "Rule not found"
    } else {
        $enabledStr = [string]$fwRule.Enabled
        $addrFilter = Get-NetFirewallAddressFilter -AssociatedNetFirewallRule $fwRule -ErrorAction SilentlyContinue
        $remoteAddrs = @()
        if ($null -ne $addrFilter -and $null -ne $addrFilter.RemoteAddress) {
            $remoteAddrs = @($addrFilter.RemoteAddress | ForEach-Object { [string]$_ })
        }
        $hasLocalSubnet = $false
        $hasTailscale = $false
        foreach ($ra in $remoteAddrs) {
            if ($ra -match "LocalSubnet") { $hasLocalSubnet = $true }
            if ($ra -match "^100\.64\.0\.0/(10|255\.192\.0\.0)$") { $hasTailscale = $true }
        }
        if ($enabledStr -eq "True" -and $hasLocalSubnet -and $hasTailscale) {
            Write-Pass "Firewall OpenSSH-Server-In-TCP" "Enabled=True, RemoteAddress=$($remoteAddrs -join ', ')"
        } else {
            Write-Fail "Firewall OpenSSH-Server-In-TCP" "Enabled=$enabledStr, RemoteAddress=$($remoteAddrs -join ', ') (expect LocalSubnet and 100.64.0.0/10)"
        }
    }

    # 3. PowerShell 7 (pwsh.exe)
    $pwshExe = Find-Executable -CommandNames @("pwsh.exe", "pwsh") -FallbackPaths @("C:\Program Files\PowerShell\7\pwsh.exe")
    if ($null -ne $pwshExe) {
        $pwshVer = (& $pwshExe -NoProfile -Command '$PSVersionTable.PSVersion.ToString()' 2>$null | Out-String).Trim()
        Write-Pass "PowerShell 7" "$pwshExe (v$pwshVer)"
    } else {
        Write-Fail "PowerShell 7" "pwsh.exe not found"
    }

    # 4. Bridge SSH key pair
    $privKey = Join-Path $env:USERPROFILE ".ssh\id_ed25519_bridge"
    $pubKey = "$privKey.pub"
    if ((Test-Path -LiteralPath $privKey) -and (Test-Path -LiteralPath $pubKey)) {
        Write-Pass "Bridge SSH key pair" "$privKey and .pub exist"
    } else {
        Write-Fail "Bridge SSH key pair" "Missing $privKey or .pub (run Register-PeerKey.ps1)"
    }

    # 5. sshd_config syntax check
    $sshdConfigPath = "C:\ProgramData\ssh\sshd_config"
    $sshdExeCandidates = @(
        "C:\Program Files\OpenSSH\sshd.exe",
        "C:\Windows\System32\OpenSSH\sshd.exe"
    )
    $sshdExe = $sshdExeCandidates | Where-Object { Test-Path -LiteralPath $_ } | Select-Object -First 1
    if (-not (Test-IsAdministrator)) {
        Write-Warn "sshd_config syntax" "Skipped (run as Administrator to execute sshd.exe -t)"
    } elseif (-not $sshdExe) {
        Write-Warn "sshd_config syntax" "sshd.exe not found in Program Files\OpenSSH or System32\OpenSSH"
    } elseif (-not (Test-Path -LiteralPath $sshdConfigPath)) {
        Write-Fail "sshd_config syntax" "$sshdConfigPath not found"
    } else {
        $testOut = (& $sshdExe -t -f $sshdConfigPath 2>&1 | Out-String).Trim()
        if ($LASTEXITCODE -eq 0) {
            Write-Pass "sshd_config syntax" "$sshdExe -t succeeded"
        } else {
            Write-Fail "sshd_config syntax" $testOut
        }
    }

    # 6. Tailscale and RustDesk availability (WARN only)
    $tailscaleExe = Find-Executable -CommandNames @("tailscale.exe", "tailscale") -FallbackPaths @("C:\Program Files\Tailscale\tailscale.exe")
    if ($null -ne $tailscaleExe) {
        Write-Pass "Tailscale" $tailscaleExe
    } else {
        Write-Warn "Tailscale" "CLI not found"
    }

    $rustdeskExe = Find-Executable -CommandNames @("rustdesk.exe", "rustdesk") -FallbackPaths @("C:\Program Files\RustDesk\rustdesk.exe")
    if ($null -ne $rustdeskExe) {
        Write-Pass "RustDesk executable" $rustdeskExe
    } else {
        Write-Warn "RustDesk executable" "Executable not found"
    }

    # 6b. RustDesk service, Direct IP config, TCP 21118 LISTEN, and Firewall rules
    if ($null -ne $rustdeskExe) {
        $rdSvc = Get-Service -Name "RustDesk" -ErrorAction SilentlyContinue
        if ($null -ne $rdSvc -and $rdSvc.Status -eq "Running") {
            Write-Pass "RustDesk service" "Status=Running, StartType=$($rdSvc.StartType)"
        } elseif ($null -ne $rdSvc) {
            Write-Fail "RustDesk service" "Status=$($rdSvc.Status), StartType=$($rdSvc.StartType) (run Install-Bridge.ps1 -RepairRustDesk)"
        } else {
            Write-Fail "RustDesk service" "Service not installed (run Install-Bridge.ps1 -RepairRustDesk)"
        }

        $rdListen = Get-NetTCPConnection -State Listen -LocalPort 21118 -ErrorAction SilentlyContinue
        if ($null -ne $rdListen) {
            Write-Pass "RustDesk Direct IP (TCP 21118)" "Listening locally on port 21118"
        } else {
            Write-Fail "RustDesk Direct IP (TCP 21118)" "Port 21118 is NOT listening (direct-server = 'Y' missing or service needs restart; run Install-Bridge.ps1 -RepairRustDesk)"
        }

        $usrRdCfg = Join-Path $env:APPDATA "RustDesk\config\RustDesk2.toml"
        $usrRdRaw = if (Test-Path -LiteralPath $usrRdCfg) { Get-Content -LiteralPath $usrRdCfg -Raw -ErrorAction SilentlyContinue } else { "" }
        if ($usrRdRaw -match "(?m)^\s*direct-server\s*=\s*['""]Y['""]\s*$") {
            Write-Pass "RustDesk user config" "direct-server = 'Y' present in $usrRdCfg"
        } else {
            Write-Fail "RustDesk user config" "direct-server = 'Y' missing in $usrRdCfg"
        }

        if ($usrRdRaw -match "(?m)^\s*verification-method\s*=\s*['""](use-both-passwords|use-permanent-password)['""]\s*$") {
            Write-Pass "RustDesk verification-method" "verification-method = '$($matches[1])' in $usrRdCfg"
        } else {
            Write-Warn "RustDesk verification-method" "verification-method not set to use-both-passwords/use-permanent-password in $usrRdCfg (run Install-Bridge.ps1 -RepairRustDesk)"
        }

        $svcRdCfg = "C:\Windows\ServiceProfiles\LocalService\AppData\Roaming\RustDesk\config\RustDesk2.toml"
        if (-not (Test-IsAdministrator)) {
            Write-Warn "RustDesk service config" "Skipped (run as Administrator to read $svcRdCfg)"
        } elseif ((Test-Path -LiteralPath $svcRdCfg) -and ((Get-Content -LiteralPath $svcRdCfg -Raw -ErrorAction SilentlyContinue) -match "(?m)^\s*direct-server\s*=\s*['""]Y['""]\s*$")) {
            Write-Pass "RustDesk service config" "direct-server = 'Y' present in $svcRdCfg"
        } else {
            Write-Fail "RustDesk service config" "direct-server = 'Y' missing in $svcRdCfg (run Install-Bridge.ps1 -RepairRustDesk)"
        }

        $rdFwTcp = Get-NetFirewallRule -Name "MeshDeck-RustDesk-TCP" -ErrorAction SilentlyContinue
        if ($null -ne $rdFwTcp -and [string]$rdFwTcp.Enabled -eq "True") {
            Write-Pass "Firewall RustDesk TCP 21118" "MeshDeck-RustDesk-TCP Enabled=True"
        } else {
            Write-Fail "Firewall RustDesk TCP 21118" "Rule missing or disabled (run Install-Bridge.ps1 -RepairRustDesk)"
        }

        $rdFwDirectUdp = Get-NetFirewallRule -Name "MeshDeck-RustDesk-DirectUDP" -ErrorAction SilentlyContinue
        if ($null -ne $rdFwDirectUdp -and [string]$rdFwDirectUdp.Enabled -eq "True") {
            $directUdpPortFilter = Get-NetFirewallPortFilter -AssociatedNetFirewallRule $rdFwDirectUdp -ErrorAction SilentlyContinue
            if ($null -ne $directUdpPortFilter -and [string]$directUdpPortFilter.LocalPort -eq "21118" -and [string]$directUdpPortFilter.Protocol -eq "UDP") {
                Write-Pass "Firewall RustDesk Direct UDP 21118" "MeshDeck-RustDesk-DirectUDP LocalPort=21118/UDP"
            } else {
                Write-Warn "Firewall RustDesk Direct UDP 21118" "LocalPort=$(if ($directUdpPortFilter) { "$($directUdpPortFilter.LocalPort)/$($directUdpPortFilter.Protocol)" } else { 'unknown' }) (expected 21118/UDP; run Install-Bridge.ps1 -RepairRustDesk)"
            }
        } else {
            Write-Warn "Firewall RustDesk Direct UDP 21118" "Rule MeshDeck-RustDesk-DirectUDP missing or disabled (run Install-Bridge.ps1 -RepairRustDesk)"
        }

        $rdFwUdp = Get-NetFirewallRule -Name "MeshDeck-RustDesk-UDP" -ErrorAction SilentlyContinue
        if ($null -ne $rdFwUdp -and [string]$rdFwUdp.Enabled -eq "True") {
            $udpPortFilter = Get-NetFirewallPortFilter -AssociatedNetFirewallRule $rdFwUdp -ErrorAction SilentlyContinue
            if ($null -ne $udpPortFilter -and [string]$udpPortFilter.LocalPort -eq "21119") {
                Write-Pass "Firewall RustDesk Discovery UDP 21119" "MeshDeck-RustDesk-UDP LocalPort=21119"
            } else {
                Write-Warn "Firewall RustDesk Discovery UDP 21119" "LocalPort=$(if ($udpPortFilter) { $udpPortFilter.LocalPort } else { 'unknown' }) (expected 21119; run Install-Bridge.ps1 -RepairRustDesk)"
            }
        } else {
            Write-Warn "Firewall RustDesk Discovery UDP 21119" "Rule MeshDeck-RustDesk-UDP missing or disabled"
        }
    }

    # 6b-2. Hub only: every link needed to recover it from outside after a reboot. A gap is a FAIL, not a WARN.
    try {
        Import-Module (Join-Path $PSScriptRoot '..\lib\Capability.psm1') -Force -DisableNameChecking
        $recHosts = Get-BridgeHosts
        $recHub = Get-HubHost -Config $recHosts
        $recSelf = [string](Resolve-SelfHostId -Config $recHosts)
        if (-not [string]::IsNullOrWhiteSpace([string]$recHub.HubId) -and ([string]$recHub.HubId -ieq $recSelf)) {
            $recStored = $false
            $recPwPath = Join-Path $bridgeRoot 'state\rustdesk-passwords.json'
            if (Test-Path -LiteralPath $recPwPath) {
                $recPw = Get-Content -LiteralPath $recPwPath -Raw -Encoding UTF8 | ConvertFrom-Json
                $recEntry = $null
                if ($null -ne $recPw.PSObject.Properties['passwords'] -and $null -ne $recPw.passwords.PSObject.Properties[$recSelf]) { $recEntry = $recPw.passwords.$recSelf }
                $recStored = ($null -ne $recEntry -and -not [string]::IsNullOrWhiteSpace([string]$recEntry.password))
            }
            foreach ($it in @(Get-HubRecoveryReadiness -PasswordStored $recStored -Port (Get-HubDashboardPort -Hub $recHub.Hub))) {
                if ($it.ok) { Write-Pass "Hub recovery: $($it.id)" $it.label }
                else { Write-Fail "Hub recovery: $($it.id)" "NOT MET: $($it.label) (run Install-Bridge.ps1 -HubRecoveryOnly as Administrator)" }
            }
        }
    } catch {
        Write-Fail "Hub recovery" "Could not check: $($_.Exception.Message)"
    }

    # 6c. Legacy (pre-MeshDeck) leftovers: firewall rules and scheduled task
    # MIGRATION(legacy-names): detect leftovers of the TwoPC-Bridge-* naming (re-run Install-Bridge.ps1 to clean up).
    $legacyFwRules = @(Get-NetFirewallRule -Name "TwoPC-Bridge-*" -ErrorAction SilentlyContinue)
    if ($legacyFwRules.Count -gt 0) {
        Write-Warn "Legacy firewall rules" "$(@($legacyFwRules | ForEach-Object { $_.Name }) -join ', ') still present (re-run Install-Bridge.ps1 -HostId <id>)"
    } else {
        Write-Pass "Legacy firewall rules" "none"
    }
    # MIGRATION(legacy-names): legacy runner task name (TwoPC-Bridge-*).
    $legacyTasks = @(Get-ScheduledTask -TaskName "TwoPC-Bridge-*" -ErrorAction SilentlyContinue)
    if ($legacyTasks.Count -gt 0) {
        Write-Warn "Legacy scheduled tasks" "$(@($legacyTasks | ForEach-Object { $_.TaskName }) -join ', ') still present (re-run Install-Bridge.ps1 -HostId <id>)"
    } else {
        Write-Pass "Legacy scheduled tasks" "none"
    }

    # 6d. Dashboard firewall rule: only on the hub
    $isHubHost = $null
    try {
        Import-Module (Join-Path $PSScriptRoot '..\lib\Capability.psm1') -Force -DisableNameChecking
        $hubInfo = Get-HubHost
        $selfId = Resolve-SelfHostId -BridgeRoot $bridgeRoot
        if ($hubInfo.HubId -and $selfId) {
            $isHubHost = ($hubInfo.HubId -ieq $selfId)
        }
    } catch {
        $isHubHost = $null
    }
    $dashRule = Get-NetFirewallRule -Name "MeshDeck-Dashboard-8766" -ErrorAction SilentlyContinue
    if ($null -eq $isHubHost) {
        Write-Warn "Firewall MeshDeck-Dashboard-8766" "Skipped (hub or self host ID could not be resolved)"
    } elseif ($isHubHost) {
        if ($null -ne $dashRule -and [string]$dashRule.Enabled -eq "True") {
            Write-Pass "Firewall MeshDeck-Dashboard-8766" "Enabled=True (this PC is the hub)"
        } else {
            Write-Fail "Firewall MeshDeck-Dashboard-8766" "Rule missing or disabled on the hub (run Install-Bridge.ps1 -HostId <hub id>)"
        }
    } elseif ($null -ne $dashRule) {
        Write-Warn "Firewall MeshDeck-Dashboard-8766" "Present on a non-hub PC (re-run Install-Bridge.ps1 -HostId <id> to remove)"
    } else {
        Write-Pass "Firewall MeshDeck-Dashboard-8766" "Not present (this PC is not the hub)"
    }

    # 6e. sshd_config managed block marker
    if (Test-Path -LiteralPath $sshdConfigPath) {
        try {
            $markerRaw = [System.IO.File]::ReadAllText($sshdConfigPath, [System.Text.Encoding]::UTF8)
            if ($markerRaw -match "(?m)^\s*#\s*BEGIN MESHDECK\s*$") {
                Write-Pass "sshd_config managed block" "# BEGIN MESHDECK present"
            } else {
                Write-Warn "sshd_config managed block" "# BEGIN MESHDECK not found (re-run Install-Bridge.ps1 -HostId <id>)"
            }
        } catch {
            Write-Warn "sshd_config managed block" "Could not read $sshdConfigPath ($($_.Exception.Message))"
        }
    }

    # 7. PasswordAuthentication setting in sshd_config
    try {
        if (-not (Test-Path -LiteralPath $sshdConfigPath)) {
            Write-Warn "PasswordAuthentication" "$sshdConfigPath not found"
        } else {
            $cfgRaw = [System.IO.File]::ReadAllText($sshdConfigPath, [System.Text.Encoding]::UTF8)
            $pwAuthValue = $null
            foreach ($line in ($cfgRaw -split "`r?`n")) {
                if ($line -match "^\s*Match\s+") {
                    break
                }
                if ($line -match "^\s*PasswordAuthentication\s+(\S+)\s*$") {
                    $pwAuthValue = $matches[1].ToLowerInvariant()
                    break
                }
            }
            if ($pwAuthValue -eq "no") {
                Write-Pass "PasswordAuthentication" "no (locked down)"
            } elseif ($pwAuthValue -eq "yes") {
                Write-Warn "PasswordAuthentication" "yes (re-run Install-Bridge.ps1 -LockDownSsh after verifying key auth)"
            } else {
                Write-Warn "PasswordAuthentication" "Not explicitly set before Match block (defaults to yes)"
            }
        }
    } catch {
        Write-Warn "PasswordAuthentication" "Could not read $sshdConfigPath ($($_.Exception.Message))"
    }

    # 8. pc.ps1 / pc.cmd and PATH check
    $pcPs1 = Join-Path $bridgeRoot "pc.ps1"
    $pcCmd = Join-Path $bridgeRoot "pc.cmd"
    if ((Test-Path -LiteralPath $pcPs1) -and (Test-Path -LiteralPath $pcCmd)) {
        Write-Pass "CLI wrapper files" "pc.ps1 and pc.cmd found in $bridgeRoot"
    } elseif ((Test-Path -LiteralPath $pcPs1) -or (Test-Path -LiteralPath $pcCmd)) {
        Write-Warn "CLI wrapper files" "Only one of pc.ps1 / pc.cmd found in $bridgeRoot"
    } else {
        Write-Warn "CLI wrapper files" "pc.ps1 and pc.cmd not yet present in $bridgeRoot"
    }

    $userPath = [Environment]::GetEnvironmentVariable("Path", "User")
    if (Test-PathContains -PathValue $userPath -TargetDir $bridgeRoot) {
        Write-Pass "Bridge directory in User PATH" $bridgeRoot
    } else {
        Write-Fail "Bridge directory in User PATH" "'$bridgeRoot' missing from User PATH"
    }

    if (-not (Test-PathContains -PathValue $env:Path -TargetDir $bridgeRoot)) {
        Write-Info "Bridge directory is not yet in the current session PATH (restart terminal to pick up User PATH)."
    }
}

# ---------------------------------------------------------------------------
# Peer Checks
# ---------------------------------------------------------------------------
if ($Peer) {
    Write-Host ""
    Write-Host "=== Peer Bridge Checks ($Peer) ===" -ForegroundColor Cyan

    # Detect peer platform from hosts.json
    $peerPlatform = "windows"
    $peerHostId = $Peer -replace "-ts$", ""
    $hostsPath = Join-Path $bridgeRoot "config\hosts.json"
    if (Test-Path -LiteralPath $hostsPath) {
        try {
            $hostsConfig = Get-Content -LiteralPath $hostsPath -Raw -Encoding UTF8 | ConvertFrom-Json
            $lookupId = $Peer -replace "-ts$", ""
            foreach ($prop in $hostsConfig.hosts.PSObject.Properties) {
                $h = $prop.Value
                if ($prop.Name -ieq $lookupId -or $h.hostname -ieq $Peer -or $h.lan -eq $Peer -or $h.tailscale -ieq $Peer) {
                    $peerHostId = [string]$prop.Name
                    if ($h.PSObject.Properties["platform"] -and $h.platform) {
                        $peerPlatform = ([string]$h.platform).ToLowerInvariant()
                    }
                    break
                }
            }
        } catch {
            Write-Warn "hosts.json lookup" "Could not parse $hostsPath; assuming platform=windows"
        }
    }
    Write-Info "Peer platform detected: $peerPlatform"

    $sshExe = Find-Executable -CommandNames @("ssh.exe", "ssh") -FallbackPaths @("C:\Windows\System32\OpenSSH\ssh.exe")
    if ($null -eq $sshExe) {
        Write-Fail "SSH client" "ssh.exe not found"
    } else {
        # 1. Key auth
        $keyAuthOut = (& $sshExe -o BatchMode=yes -o ConnectTimeout=8 $Peer "echo BRIDGE_OK" 2>&1 | Out-String).Trim()
        $keyAuthExit = $LASTEXITCODE
        $keyAuthOk = ($keyAuthExit -eq 0 -and $keyAuthOut -match "BRIDGE_OK")
        if ($keyAuthOk) {
            Write-Pass "Peer SSH key auth ($Peer)" "BRIDGE_OK received"
        } else {
            Write-Fail "Peer SSH key auth ($Peer)" "exit=$keyAuthExit output=$keyAuthOut"
        }

        # 2. Password auth rejection
        $pwRejectOut = (& $sshExe -o PasswordAuthentication=yes -o PubkeyAuthentication=no -o BatchMode=yes -o ConnectTimeout=8 $Peer "echo SHOULD_FAIL" 2>&1 | Out-String).Trim()
        $pwRejectExit = $LASTEXITCODE
        if (-not $keyAuthOk) {
            Write-Warn "Peer password auth rejection ($Peer)" "Skipped interpretation because key auth did not succeed"
        } elseif ($pwRejectExit -ne 0 -and $pwRejectOut -notmatch "SHOULD_FAIL") {
            if ($pwRejectOut -match "Permission denied \([^)]*\bpassword\b") {
                $hint = if ($peerPlatform -eq "linux") { "run install-bridge.sh --lockdown-ssh on peer" } else { "run Install-Bridge.ps1 -LockDownSsh on peer" }
                Write-Warn "Peer password auth rejection ($Peer)" "Rejected in BatchMode, but server still advertises password auth ($hint)"
            } else {
                Write-Pass "Peer password auth rejection ($Peer)" "Rejected (exit=$pwRejectExit)"
            }
        } else {
            Write-Fail "Peer password auth rejection ($Peer)" "Unexpected result (exit=$pwRejectExit output=$pwRejectOut)"
        }

        if ($peerPlatform -eq "linux") {
            # 3L. Linux SSH shell access check
            if ($keyAuthOk) {
                $linuxOut = (& $sshExe -o BatchMode=yes -o ConnectTimeout=8 $Peer "uname -srm && id" 2>&1 | Out-String).Trim()
                $linuxExit = $LASTEXITCODE
                if ($linuxExit -eq 0 -and $linuxOut) {
                    $oneLine = ($linuxOut -replace "\r?\n", " | ")
                    Write-Pass "Peer Linux shell ($Peer)" $oneLine
                } else {
                    Write-Fail "Peer Linux shell ($Peer)" "uname/id failed (exit=$linuxExit output=$linuxOut)"
                }
            } else {
                Write-Warn "Peer Linux shell ($Peer)" "Skipped because key auth failed"
            }
        } else {
            # 3. Admin elevation on peer (Windows)
            if ($keyAuthOk) {
                $whoamiOut = (& $sshExe -o BatchMode=yes -o ConnectTimeout=8 $Peer "whoami /groups" 2>&1 | Out-String)
                $whoamiExit = $LASTEXITCODE
                if ($whoamiExit -eq 0) {
                    $hasHigh = $whoamiOut -match "S-1-16-12288"
                    $hasAdmin = $whoamiOut -match "S-1-5-32-544"
                    if ($hasHigh) {
                        Write-Pass "Peer admin elevation ($Peer)" "High Mandatory Level (S-1-16-12288) present"
                    } elseif ($hasAdmin) {
                        Write-Pass "Peer admin elevation ($Peer)" "Administrators group (S-1-5-32-544) present"
                    } else {
                        Write-Fail "Peer admin elevation ($Peer)" "Neither S-1-16-12288 nor S-1-5-32-544 found"
                    }
                } else {
                    Write-Fail "Peer admin elevation ($Peer)" "whoami /groups failed (exit=$whoamiExit)"
                }
            } else {
                Write-Warn "Peer admin elevation ($Peer)" "Skipped because key auth failed"
            }

            # 4. PowerShell 7 remoting (Windows)
            $pwshExe = Find-Executable -CommandNames @("pwsh.exe", "pwsh") -FallbackPaths @("C:\Program Files\PowerShell\7\pwsh.exe")
            if (-not $keyAuthOk) {
                Write-Warn "Peer PS7 remoting ($Peer)" "Skipped because key auth failed"
            } elseif ($null -eq $pwshExe) {
                Write-Warn "Peer PS7 remoting ($Peer)" "Local pwsh.exe not found"
            } else {
                $escapedPeer = $Peer -replace "'", "''"
                $psCmd = "Invoke-Command -HostName '$escapedPeer' -ScriptBlock { `$PSVersionTable.PSVersion.Major }"
                $psRemoteOut = (& $pwshExe -NoProfile -Command $psCmd 2>&1 | Out-String).Trim()
                $psRemoteExit = $LASTEXITCODE
                if ($psRemoteExit -eq 0 -and $psRemoteOut -match "(?m)^7\s*$") {
                    Write-Pass "Peer PS7 remoting ($Peer)" "Remote PSVersion.Major = 7"
                } else {
                    Write-Fail "Peer PS7 remoting ($Peer)" "exit=$psRemoteExit output=$psRemoteOut"
                }
            }
        }

        # 4b. Peer RustDesk Direct IP (TCP 21118) & power/lid inspection
        $peerAddr = $Peer
        if (Test-Path -LiteralPath $hostsPath) {
            try {
                $hc2 = Get-Content -LiteralPath $hostsPath -Raw -Encoding UTF8 | ConvertFrom-Json
                $lk2 = $Peer -replace "-ts$", ""
                if ($hc2.hosts.PSObject.Properties[$lk2] -and $hc2.hosts.$lk2.lan) {
                    $peerAddr = [string]$hc2.hosts.$lk2.lan
                }
            } catch { }
        }
        $tcp21118Ok = $false
        $tcpClient = New-Object System.Net.Sockets.TcpClient
        try {
            $iar = $tcpClient.BeginConnect($peerAddr, 21118, $null, $null)
            if ($iar.AsyncWaitHandle.WaitOne(2000, $false) -and $tcpClient.Connected) {
                $tcpClient.EndConnect($iar)
                $tcp21118Ok = $true
            }
        } catch {
            $tcp21118Ok = $false
        } finally {
            $tcpClient.Close()
        }
        if ($tcp21118Ok) {
            Write-Pass "Peer RustDesk TCP 21118 ($Peer)" "Reachable at ${peerAddr}:21118"
        } else {
            $fixHint = if ($peerPlatform -eq "linux") {
                "run 'bash ~/meshdeck/setup/install-bridge.sh --repair-rustdesk' on peer"
            } else {
                "run 'Install-Bridge.ps1 -RepairRustDesk' as Admin on peer"
            }
            Write-Fail "Peer RustDesk TCP 21118 ($Peer)" "Refused/unreachable at ${peerAddr}:21118 ($fixHint)"
        }

        if ($keyAuthOk -and $peerPlatform -eq "linux") {
            $rdProbeScript = @'
echo "SVC=$(systemctl is-active rustdesk 2>/dev/null || echo unknown)"
echo "CFG=$(grep -qE "^[[:space:]]*direct-server[[:space:]]*=[[:space:]]*['\"]Y['\"]" "$HOME/.config/rustdesk/RustDesk2.toml" 2>/dev/null && echo Y || echo N)"
echo "PORT=$(ss -tln 2>/dev/null | grep -qE '[:.]21118[[:space:]]' && echo LISTEN || echo CLOSED)"
echo "AC=$(cat /sys/class/power_supply/AC*/online /sys/class/power_supply/ADP*/online 2>/dev/null | head -n1 || echo unknown)"
echo "LID=$(cat /proc/acpi/button/lid/*/state 2>/dev/null | awk '{print $2}' | head -n1 || echo unknown)"
echo "LOGIND=$(grep -h '^HandleLidSwitchExternalPower=' /etc/systemd/logind.conf.d/*.conf 2>/dev/null | tail -n1 || echo default)"
'@
            $rdProbeScript = ($rdProbeScript -replace "`r`n", "`n") + "`n"
            $rdProbeB64 = [Convert]::ToBase64String([System.Text.Encoding]::UTF8.GetBytes($rdProbeScript))
            $probeOut = (& $sshExe -o BatchMode=yes -o ConnectTimeout=8 $Peer "printf '%s' '$rdProbeB64' | base64 -d | bash" 2>&1 | Out-String).Trim()
            if ($LASTEXITCODE -eq 0 -and $probeOut) {
                $kv = @{}
                foreach ($ln in ($probeOut -split "`r?`n")) {
                    if ($ln -match "^([A-Z]+)=(.*)$") { $kv[$matches[1]] = $matches[2].Trim() }
                }
                if ($kv["SVC"] -eq "active" -and $kv["CFG"] -eq "Y" -and $kv["PORT"] -eq "LISTEN") {
                    Write-Pass "Peer Linux RustDesk state ($Peer)" "svc=active, direct-server=Y, port=LISTEN"
                } else {
                    Write-Fail "Peer Linux RustDesk state ($Peer)" "svc=$($kv['SVC']), direct-server=$($kv['CFG']), port=$($kv['PORT'])"
                }
                $acState = $kv["AC"]
                $lidCfg = $kv["LOGIND"]
                if ($lidCfg -eq "HandleLidSwitchExternalPower=ignore") {
                    if ($acState -eq "0") {
                        Write-Warn "Peer Linux power/lid ($Peer)" "On BATTERY (AC=0) with lid=$($kv['LID']); closing lid may suspend"
                    } else {
                        Write-Pass "Peer Linux power/lid ($Peer)" "AC=$acState, lid=$($kv['LID']), $lidCfg"
                    }
                } else {
                    Write-Warn "Peer Linux power/lid ($Peer)" "AC=$acState, lid=$($kv['LID']), logind=$lidCfg (run install-bridge.sh --no-sleep)"
                }
            }
        }

        # 4c. Peer RustDesk permanent password state (state/rustdesk-passwords.json)
        $rdPwStatePath = Join-Path $bridgeRoot "state\rustdesk-passwords.json"
        if (-not (Test-Path -LiteralPath $rdPwStatePath)) {
            Write-Warn "Peer RustDesk password ($peerHostId)" "State file not found: $rdPwStatePath (run 'pc gui-pw setup $peerHostId')"
        } else {
            try {
                $rdPwJson = Get-Content -LiteralPath $rdPwStatePath -Raw -Encoding UTF8 | ConvertFrom-Json
                $rdPwContainer = if ($null -ne $rdPwJson -and $null -ne $rdPwJson.PSObject.Properties["hosts"]) {
                    $rdPwJson.hosts
                } else {
                    $rdPwJson
                }
                $rdPwProp = if ($null -ne $rdPwContainer) { $rdPwContainer.PSObject.Properties[$peerHostId] } else { $null }
                $rdPwEntry = if ($null -ne $rdPwProp) { $rdPwProp.Value } else { $null }
                $isProvisioned = ($null -ne $rdPwEntry -and $null -ne $rdPwEntry.PSObject.Properties["provisioned"] -and ([bool]$rdPwEntry.provisioned))
                $hasPassword = ($null -ne $rdPwEntry -and $null -ne $rdPwEntry.PSObject.Properties["password"] -and (-not [string]::IsNullOrWhiteSpace([string]$rdPwEntry.password)))
                if ($isProvisioned -and $hasPassword) {
                    Write-Pass "Peer RustDesk password ($peerHostId)" "Provisioned in rustdesk-passwords.json"
                } else {
                    Write-Warn "Peer RustDesk password ($peerHostId)" "Not provisioned or empty password in rustdesk-passwords.json (run 'pc gui-pw setup $peerHostId')"
                }
            } catch {
                Write-Warn "Peer RustDesk password ($peerHostId)" "Could not parse $rdPwStatePath ($($_.Exception.Message)); run 'pc gui-pw setup $peerHostId'"
            }
        }

        # 5. Optional agent CLI round-trips
        if ($IncludeAgents) {
            Write-Host ""
            Write-Host "=== Peer Agent Checks ($Peer) ===" -ForegroundColor Cyan
            if (-not $keyAuthOk) {
                Write-Warn "Peer agent checks ($Peer)" "Skipped because key auth failed"
            } else {
                $pcPs1 = Join-Path $bridgeRoot "pc.ps1"
                $prompt = "Reply with exactly: PONG"
                foreach ($engine in @("agy", "claude", "cursor")) {
                    $agentOut = ""
                    $agentExit = 1
                    if (Test-Path -LiteralPath $pcPs1) {
                        $agentOut = (& powershell.exe -NoProfile -ExecutionPolicy Bypass -File $pcPs1 agent $Peer -Engine $engine -Prompt $prompt 2>&1 | Out-String).Trim()
                        $agentExit = $LASTEXITCODE
                    } else {
                        $remoteCmd = ""
                        switch ($engine) {
                            "agy" { $remoteCmd = "agy -p `"$prompt`"" }
                            "claude" { $remoteCmd = "claude -p `"$prompt`"" }
                            "cursor" { $remoteCmd = "cursor-agent -p `"$prompt`"" }
                        }
                        $agentOut = (& $sshExe -o BatchMode=yes -o ConnectTimeout=15 $Peer $remoteCmd 2>&1 | Out-String).Trim()
                        $agentExit = $LASTEXITCODE
                    }

                    if ($agentExit -eq 0 -and $agentOut -match "PONG") {
                        Write-Pass "Peer agent '$engine'" "PONG received"
                    } else {
                        $shortOut = ($agentOut -replace "\r?\n", " ")
                        if ($shortOut.Length -gt 120) { $shortOut = $shortOut.Substring(0, 120) + "..." }
                        Write-Fail "Peer agent '$engine'" "exit=$agentExit output=$shortOut"
                    }
                }
            }
        }
    }
}

Write-Host ""
Write-Host ("Summary: PASS={0} | WARN={1} | FAIL={2}" -f $script:PassCount, $script:WarnCount, $script:FailCount) -ForegroundColor Cyan
if ($script:FailCount -gt 0) {
    exit 1
}
exit 0
