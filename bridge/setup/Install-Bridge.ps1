<#
.SYNOPSIS
    Idempotent installer for the two-PC coordination bridge (OpenSSH, firewall,
    winget dependencies, PowerShell remoting, power settings, and PATH).

.PARAMETER Role
    Target PC role: "new" or "old". Auto-detected from hosts.json using
    $env:COMPUTERNAME when omitted.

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

.PARAMETER RustDeskPassword
    Optional permanent RustDesk password (12-64 ASCII alphanumeric characters).
    Falls back to environment variable PC_BRIDGE_RUSTDESK_PASSWORD when omitted.
#>
[CmdletBinding()]
param(
    [ValidateSet("new", "old")]
    [string]$Role,

    [switch]$SkipWinget,

    [switch]$LockDownSsh,

    [string]$InterfaceAlias,

    [switch]$SkipTests,

    [switch]$RepairRustDesk,

    [string]$RustDeskPassword = ""
)

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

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

function Configure-RustDeskFirewall {
    $allowedRemote = @("LocalSubnet", "100.64.0.0/10")
    Ensure-FirewallRule `
        -Name "TwoPC-Bridge-RustDesk-TCP" `
        -DisplayName "Two-PC Bridge RustDesk Direct (TCP)" `
        -Description "Inbound RustDesk direct IP access restricted to LAN and Tailscale." `
        -Protocol "TCP" `
        -LocalPort 21118 `
        -RemoteAddress $allowedRemote

    Ensure-FirewallRule `
        -Name "TwoPC-Bridge-RustDesk-DirectUDP" `
        -DisplayName "Two-PC Bridge RustDesk Direct (UDP 21118)" `
        -Description "Inbound RustDesk direct UDP access restricted to LAN and Tailscale." `
        -Protocol "UDP" `
        -LocalPort 21118 `
        -RemoteAddress $allowedRemote

    Ensure-FirewallRule `
        -Name "TwoPC-Bridge-RustDesk-UDP" `
        -DisplayName "Two-PC Bridge RustDesk Discovery (UDP 21119)" `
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
    $effectivePassword = $Password
    if ([string]::IsNullOrEmpty($effectivePassword) -and -not [string]::IsNullOrEmpty($env:PC_BRIDGE_RUSTDESK_PASSWORD)) {
        $effectivePassword = $env:PC_BRIDGE_RUSTDESK_PASSWORD
    }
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
            $pwProc = Start-Process -FilePath $rustdeskExePath -ArgumentList @("--password", $effectivePassword) -Wait -PassThru -WindowStyle Hidden
            if ($pwProc.ExitCode -ne 0) {
                Write-Warn "RustDesk password CLI returned exit code $($pwProc.ExitCode)."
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

# Validate RustDesk password early if provided via parameter or environment variable
$effectiveRustDeskPassword = if (-not [string]::IsNullOrEmpty($RustDeskPassword)) {
    $RustDeskPassword
} elseif (-not [string]::IsNullOrEmpty($env:PC_BRIDGE_RUSTDESK_PASSWORD)) {
    $env:PC_BRIDGE_RUSTDESK_PASSWORD
} else {
    ""
}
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
if ($RepairRustDesk) {
    Write-Step "Repair mode: RustDesk Direct IP + Firewall + Verification"
    $ok = Repair-RustDeskDirectIp -Strict -Password $effectiveRustDeskPassword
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

if (-not (Test-Path -LiteralPath $hostsPath)) {
    Write-Host "ERROR: hosts.json not found at $hostsPath" -ForegroundColor Red
    exit 1
}

$hostsConfig = Get-Content -LiteralPath $hostsPath -Raw -Encoding UTF8 | ConvertFrom-Json

# Auto-detect role if not specified
if (-not $Role) {
    $computerName = $env:COMPUTERNAME
    if ($hostsConfig.hosts.'new-pc'.hostname -ieq $computerName) {
        $Role = "new"
    } elseif ($hostsConfig.hosts.'old-pc'.hostname -ieq $computerName) {
        $Role = "old"
    } else {
        Write-Host "ERROR: Could not auto-detect -Role for computer '$computerName'. Please specify -Role new or -Role old." -ForegroundColor Red
        exit 1
    }
    Write-Info "Auto-detected role '$Role' from hostname '$computerName'."
}

$selfHostKey = if ($Role -eq "new") { "new-pc" } else { "old-pc" }
$selfHost = $hostsConfig.hosts.$selfHostKey
$allowedUsers = @($hostsConfig.hosts.PSObject.Properties | ForEach-Object { [string]$_.Value.user } | Where-Object { $_ } | Select-Object -Unique)

Write-Host "PC Bridge Installer" -ForegroundColor Cyan
Write-Host "Role: $Role ($($selfHost.hostname)) | BridgeRoot: $bridgeRoot"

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
            $headers = @{ "User-Agent" = "PC-Bridge-Installer" }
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

# Remove previously managed blocks
$filteredLines = New-Object System.Collections.Generic.List[string]
$inManagedBlock = $false
foreach ($line in $lines) {
    if ($line -match "^\s*#\s*BEGIN TWO-PC-BRIDGE(-MATCH)?\s*$") {
        $inManagedBlock = $true
        continue
    }
    if ($line -match "^\s*#\s*END TWO-PC-BRIDGE(-MATCH)?\s*$") {
        $inManagedBlock = $false
        continue
    }
    if (-not $inManagedBlock) {
        $filteredLines.Add($line)
    }
}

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
            $globalLines.Add("# [managed by two-pc-bridge] $line")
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
$managedGlobal.Add("# BEGIN TWO-PC-BRIDGE")
$managedGlobal.Add("PubkeyAuthentication yes")
$managedGlobal.Add("PermitEmptyPasswords no")
if ($allowedUsers.Count -gt 0) {
    $managedGlobal.Add("AllowUsers $($allowedUsers -join ' ')")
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
$managedGlobal.Add("# END TWO-PC-BRIDGE")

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
    $outputLines.Add("# BEGIN TWO-PC-BRIDGE-MATCH")
    $outputLines.Add("Match Group administrators")
    $outputLines.Add("       AuthorizedKeysFile __PROGRAMDATA__/ssh/administrators_authorized_keys")
    $outputLines.Add("# END TWO-PC-BRIDGE-MATCH")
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

Configure-RustDeskFirewall

Ensure-FirewallRule `
    -Name "TwoPC-Bridge-Dashboard-8766" `
    -DisplayName "Two-PC Bridge Dashboard (TCP 8766)" `
    -Description "Inbound web dashboard access restricted to LAN and Tailscale." `
    -Protocol "TCP" `
    -LocalPort 8766 `
    -RemoteAddress $allowedRemote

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
$userEntries = @()
if (-not [string]::IsNullOrWhiteSpace($userPath)) {
    $userEntries = @($userPath -split ";" | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })
}

$inUserPath = $false
foreach ($entry in $userEntries) {
    if ($entry.Trim().TrimEnd("\") -ieq $normalizedBridge) {
        $inUserPath = $true
        break
    }
}

if (-not $inUserPath) {
    $newUserPath = (@($userEntries) + @($normalizedBridge)) -join ";"
    [Environment]::SetEnvironmentVariable("Path", $newUserPath, "User")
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
    Write-Host "  powershell -NoProfile -ExecutionPolicy Bypass -File `"$PSCommandPath`" -Role $Role -SkipWinget" -ForegroundColor Yellow
    Write-Host "=====================================================================" -ForegroundColor Yellow
} else {
    Write-Host "Install-Bridge.ps1 completed for role '$Role'." -ForegroundColor Green
    if (-not $LockDownSsh) {
        Write-Host "Next steps: Run Register-PeerKey.ps1 on both PCs, verify SSH key auth, then re-run Install-Bridge.ps1 -Role $Role -LockDownSsh." -ForegroundColor Yellow
    }
}
exit 0
