Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$script:RepoBridgeRoot = Split-Path -Parent $PSScriptRoot
$script:ServerScript = Join-Path (Join-Path $script:RepoBridgeRoot 'dashboard') 'server.ps1'

$script:Passed = 0
$script:Failed = 0
$script:Failures = @()
$script:DashToken = ''

function Invoke-TestCase {
    param(
        [Parameter(Mandatory = $true)]
        [string]$Name,
        [Parameter(Mandatory = $true)]
        [scriptblock]$Body
    )
    try {
        & $Body
        $script:Passed++
        Write-Output "[PASS] $Name"
    }
    catch {
        $script:Failed++
        $msg = $_.Exception.Message
        $script:Failures += "${Name}: $msg"
        Write-Output "[FAIL] $Name - $msg"
    }
}

function Assert-True {
    param(
        [bool]$Condition,
        [string]$Message = 'Expected condition to be true'
    )
    if (-not $Condition) {
        throw $Message
    }
}

function Assert-Equal {
    param(
        [object]$Actual,
        [object]$Expected,
        [string]$Message = ''
    )
    if ($Actual -ne $Expected) {
        $prefix = ''
        if (-not [string]::IsNullOrWhiteSpace($Message)) { $prefix = "$Message - " }
        throw "${prefix}Expected '$Expected' but got '$Actual'"
    }
}

function Get-FreeTcpPort {
    param([int]$Preferred = 18766)
    try {
        $l = New-Object System.Net.Sockets.TcpListener([System.Net.IPAddress]::Loopback, $Preferred)
        $l.Start()
        $l.Stop()
        return $Preferred
    } catch {
        $l2 = New-Object System.Net.Sockets.TcpListener([System.Net.IPAddress]::Loopback, 0)
        $l2.Start()
        $p = ([System.Net.IPEndPoint]$l2.LocalEndpoint).Port
        $l2.Stop()
        return $p
    }
}

function Invoke-RawHttp {
    param(
        [string]$Method = 'GET',
        [string]$Uri,
        [string]$BodyJson = '',
        [hashtable]$Headers = @{},
        [switch]$NoAuth,
        [int]$TimeoutMs = 10000
    )
    $req = [System.Net.HttpWebRequest]::Create($Uri)
    $req.Method = $Method
    $req.Timeout = $TimeoutMs
    $req.ReadWriteTimeout = $TimeoutMs
    # Loopback is no longer implicitly authorized (spec 4.2-4): send the management token header.
    if (-not $NoAuth -and -not [string]::IsNullOrEmpty($script:DashToken)) {
        $req.Headers['X-MeshDeck-Token'] = $script:DashToken
    }
    foreach ($k in $Headers.Keys) {
        $req.Headers[$k] = [string]$Headers[$k]
    }
    if (-not [string]::IsNullOrEmpty($BodyJson)) {
        $req.ContentType = 'application/json; charset=utf-8'
        $bytes = [System.Text.Encoding]::UTF8.GetBytes($BodyJson)
        $req.ContentLength = $bytes.Length
        $rs = $req.GetRequestStream()
        try {
            $rs.Write($bytes, 0, $bytes.Length)
        } finally {
            $rs.Dispose()
        }
    }
    try {
        $resp = $req.GetResponse()
    } catch [System.Net.WebException] {
        $resp = $_.Exception.Response
        if ($null -eq $resp) { throw }
    }
    try {
        $statusCode = [int]([System.Net.HttpWebResponse]$resp).StatusCode
        $ms = New-Object System.IO.MemoryStream
        $s = $resp.GetResponseStream()
        try {
            $s.CopyTo($ms)
        } finally {
            $s.Dispose()
        }
        $rawBytes = $ms.ToArray()
        $ms.Dispose()
        $text = [System.Text.Encoding]::UTF8.GetString($rawBytes)
        return @{
            StatusCode = $statusCode
            Bytes = $rawBytes
            Text = $text
        }
    } finally {
        $resp.Dispose()
    }
}

$utf8NoBom = New-Object System.Text.UTF8Encoding($false)
$tmpParent = Join-Path ([System.IO.Path]::GetTempPath()) ("pc-bridge-dash-test-" + [guid]::NewGuid().ToString("N"))
$tmpRoot = Join-Path $tmpParent "bridge"
$serverProc = $null

try {
    # Prepare isolated temp BridgeRoot
    foreach ($sub in @('config', 'setup', 'dashboard', 'state')) {
        New-Item -ItemType Directory -Path (Join-Path $tmpRoot $sub) -Force | Out-Null
    }

    $hostsJson = @'
{
  "hosts": {
    "new-pc": {
      "hostname": "TEST-HUB",
      "user": "alice",
      "platform": "windows",
      "role": "hub",
      "lan": "127.0.0.1",
      "tailscale": "test-hub",
      "mac": "",
      "os": "Windows 11",
      "antigravityRemoteSsh": false,
      "engines": ["agy", "claude", "cursor"]
    }
  }
}
'@
    [System.IO.File]::WriteAllText((Join-Path (Join-Path $tmpRoot 'config') 'hosts.json'), $hostsJson, $utf8NoBom)

    $registerStub = @'
param(
    [switch]$SyncConfigOnly,
    [string]$PeerPubKeyPath = "",
    [string]$Role = ""
)
if ($SyncConfigOnly) {
    exit 0
}
exit 0
'@
    [System.IO.File]::WriteAllText((Join-Path (Join-Path $tmpRoot 'setup') 'Register-PeerKey.ps1'), $registerStub, $utf8NoBom)
    [System.IO.File]::WriteAllText((Join-Path (Join-Path $tmpRoot 'dashboard') 'index.html'), '<!doctype html><html><body>stub</body></html>', $utf8NoBom)
    # server.ps1 imports <root>/lib/Capability.psm1 at startup (spec 1.2), so the temp root needs a copy of lib/.
    Copy-Item -LiteralPath (Join-Path $script:RepoBridgeRoot 'lib') -Destination (Join-Path $tmpRoot 'lib') -Recurse -Force

    $testPort = Get-FreeTcpPort -Preferred 18766
    $baseUrl = "http://127.0.0.1:$testPort"

    # Spec 3.9: issuing enrollment tokens needs the hub key (~/.ssh/id_ed25519_bridge.pub). Give the server an isolated
    # USERPROFILE with a generated key so the real ~/.ssh is never read or written.
    $tmpProfile = Join-Path $tmpParent 'profile'
    $script:TestKeyDir = Join-Path $tmpParent 'keys'
    New-Item -ItemType Directory -Path (Join-Path $tmpProfile '.ssh'), $script:TestKeyDir -Force | Out-Null
    & ssh-keygen -q -t ed25519 -f (Join-Path (Join-Path $tmpProfile '.ssh') 'id_ed25519_bridge') -N '""' -C 'test-hub-bridge' | Out-Null

    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = 'powershell.exe'
    # Empty ssh_config for hub-link.json delivery (spec 5.6): approving a host must never reach a real peer.
    $emptySshConfig = Join-Path $tmpParent 'ssh_config_empty'
    [System.IO.File]::WriteAllText($emptySshConfig, '', $utf8NoBom)
    $psi.Arguments = "-NoProfile -ExecutionPolicy Bypass -File `"$script:ServerScript`" -Port $testPort -BridgeRoot `"$tmpRoot`" -SshConfigFile `"$emptySshConfig`""
    $psi.UseShellExecute = $false
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.CreateNoWindow = $true
    $psi.EnvironmentVariables['USERPROFILE'] = $tmpProfile

    $serverProc = New-Object System.Diagnostics.Process
    $serverProc.StartInfo = $psi
    [void]$serverProc.Start()

    # Wait for server readiness
    $ready = $false
    for ($i = 0; $i -lt 50; $i++) {
        if ($serverProc.HasExited) {
            $errText = $serverProc.StandardError.ReadToEnd()
            throw "Test server exited prematurely (code=$($serverProc.ExitCode)): $errText"
        }
        try {
            $h = Invoke-RawHttp -Method 'GET' -Uri "$baseUrl/api/health"
            if ($h.StatusCode -eq 200) {
                $ready = $true
                break
            }
        } catch {
            Start-Sleep -Milliseconds 200
        }
    }
    if (-not $ready) {
        throw "Test server did not become ready on $baseUrl within timeout"
    }
    $script:DashToken = ([System.IO.File]::ReadAllText((Join-Path (Join-Path $tmpRoot 'dashboard') 'token.txt'), $utf8NoBom)).Trim()

    # Spec 3.9: one enrollment token per bootstrap / enroll (plaintext is returned once).
    function New-TestEnrollToken {
        param([string]$Platform = 'any')
        $r = Invoke-RawHttp -Method 'POST' -Uri "$baseUrl/api/enroll-tokens" -BodyJson ((@{ platform = $Platform } | ConvertTo-Json -Compress))
        if ($r.StatusCode -ne 201) { throw "enroll token issue failed: $($r.StatusCode) $($r.Text)" }
        return ($r.Text | ConvertFrom-Json)
    }
    # Spec 3.7: publicKey is required and must be a real OpenSSH key.
    function New-TestPublicKey {
        param([string]$Name)
        $p = Join-Path $script:TestKeyDir $Name
        & ssh-keygen -q -t ed25519 -f $p -N '""' -C "$Name-bridge" | Out-Null
        return ([System.IO.File]::ReadAllText("$p.pub")).Trim()
    }

    # Test (a): GET /api/health
    Invoke-TestCase -Name 'GET /api/health returns 200 ok=true' -Body {
        $res = Invoke-RawHttp -Method 'GET' -Uri "$baseUrl/api/health"
        Assert-Equal $res.StatusCode 200 'HTTP status'
        $obj = $res.Text | ConvertFrom-Json
        Assert-True ([bool]$obj.ok) 'Expected ok=true'
        Assert-Equal $obj.port $testPort 'Expected matching port'
        Assert-Equal $obj.service 'meshdeck-dashboard' 'Expected renamed service'
    }

    # Test (b): GET /api/status returns pendingHosts array and omits linuxEnrollCmd
    Invoke-TestCase -Name 'GET /api/status returns pendingHosts array and omits linuxEnrollCmd' -Body {
        $res = Invoke-RawHttp -Method 'GET' -Uri "$baseUrl/api/status"
        Assert-Equal $res.StatusCode 200 'HTTP status'
        $obj = $res.Text | ConvertFrom-Json
        Assert-True ([bool]$obj.ok) 'Expected ok=true'
        Assert-True ($null -ne $obj.PSObject.Properties['pendingHosts']) 'pendingHosts property missing'
        Assert-Equal (@($obj.pendingHosts).Count) 0 'Initial pendingHosts should be empty'
        Assert-True ($null -eq $obj.PSObject.Properties['linuxEnrollCmd']) 'linuxEnrollCmd property should be removed'
        # Spec 3.3: token-less setup commands are no longer part of /api/status.
        Assert-True ($null -eq $obj.PSObject.Properties['linuxSetupCmd']) 'linuxSetupCmd property should be removed'
        Assert-True ($null -eq $obj.PSObject.Properties['windowsSetupCmd']) 'windowsSetupCmd property should be removed'
    }

    # Test (c): GET /download/setup-linux.sh needs an enrollment token; /download/enroll-linux.sh returns 404
    Invoke-TestCase -Name 'GET /download/setup-linux.sh requires ?t=, returns LF-only script with --hub-url, --enroll-token and --no-sleep' -Body {
        $noTok = Invoke-RawHttp -Method 'GET' -Uri "$baseUrl/download/setup-linux.sh"
        Assert-Equal $noTok.StatusCode 401 'setup-linux.sh without token'
        Assert-Equal (($noTok.Text | ConvertFrom-Json).error) 'token_invalid' 'error code without token'
        $tok = New-TestEnrollToken -Platform 'linux'
        $res = Invoke-RawHttp -Method 'GET' -Uri "$baseUrl/download/setup-linux.sh?t=$($tok.token)"
        Assert-Equal $res.StatusCode 200 'HTTP status'
        Assert-True (-not $res.Text.Contains("`r")) 'setup-linux.sh must be LF-only (no CR)'
        Assert-True ($res.Text.Contains('--hub-url')) 'setup-linux.sh must pass --hub-url'
        Assert-True ($res.Text.Contains('--enroll-token')) 'setup-linux.sh must pass --enroll-token'
        Assert-True ($res.Text.Contains('--no-sleep')) 'setup-linux.sh must pass --no-sleep'
        Assert-True ($res.Text.Contains('/dev/tty')) 'setup-linux.sh must ask for confirmation on /dev/tty'
        Assert-True ($res.Text.Contains('DEST_ROOT="$HOME/meshdeck"')) 'setup-linux.sh must extract to ~/meshdeck'
    }

    Invoke-TestCase -Name 'install-bridge.sh is LF-only and configures AC-only no-sleep without touching battery settings' -Body {
        $installShPath = Join-Path (Join-Path $script:RepoBridgeRoot 'setup') 'install-bridge.sh'
        $installRaw = [System.IO.File]::ReadAllText($installShPath, $utf8NoBom)
        Assert-True (-not $installRaw.Contains("`r")) 'install-bridge.sh must be LF-only (no CR)'
        Assert-True ($installRaw.Contains('HandleLidSwitchExternalPower=ignore')) 'Missing HandleLidSwitchExternalPower=ignore'
        Assert-True ($installRaw.Contains('HandleLidSwitchDocked=ignore')) 'Missing HandleLidSwitchDocked=ignore'
        Assert-True ($installRaw.Contains('IdleAction=ignore')) 'Missing IdleAction=ignore'
        Assert-True (-not ($installRaw -match '(?m)^HandleLidSwitch=')) 'Must not set battery HandleLidSwitch='
        Assert-True ($installRaw.Contains('/xfce4-power-manager/inactivity-on-ac')) 'Missing Xfce inactivity-on-ac'
        Assert-True ($installRaw.Contains('/xfce4-power-manager/lid-action-on-ac')) 'Missing Xfce lid-action-on-ac'
        Assert-True (-not $installRaw.Contains('inactivity-on-battery')) 'Must not touch inactivity-on-battery'
        Assert-True (-not $installRaw.Contains('lid-action-on-battery')) 'Must not touch lid-action-on-battery'
        Assert-True ($installRaw.Contains('org.cinnamon.settings-daemon.plugins.power')) 'Missing Cinnamon power schema'
        Assert-True ($installRaw.Contains('org.gnome.settings-daemon.plugins.power')) 'Missing GNOME power schema'
        Assert-True ($installRaw.Contains('org.mate.power-manager')) 'Missing MATE power schema'
        Assert-True ($installRaw.Contains('RustDesk2.toml')) 'Missing RustDesk2.toml direct IP config'
        Assert-True ($installRaw.Contains("direct-server = 'Y'")) "Missing direct-server = 'Y' in install-bridge.sh"
        Assert-True ($installRaw.Contains('/root/.config/rustdesk/RustDesk2.toml')) 'Missing root RustDesk2.toml sync target in install-bridge.sh'
        Assert-True ($installRaw.Contains('direct-access-port')) 'Missing direct-access-port setting in install-bridge.sh'
        Assert-True ($installRaw.Contains('systemctl stop rustdesk')) 'Missing stop-before-edit for rustdesk service'
        Assert-True ($installRaw.Contains('port 21119 proto udp')) 'Missing 21119/udp RustDesk discovery UFW rule'
        Assert-True ($installRaw.Contains('--repair-rustdesk')) 'Missing --repair-rustdesk option in install-bridge.sh'
        Assert-True ($installRaw.Contains('--allow-bridge-sudo')) 'Missing --allow-bridge-sudo option in install-bridge.sh'
        Assert-True ($installRaw.Contains('INSTALL_TAILSCALE=0')) 'Tailscale must be opt-in (INSTALL_TAILSCALE=0 by default)'
        Assert-True ($installRaw.Contains('--install-tailscale')) 'Missing --install-tailscale option in install-bridge.sh'
        Assert-True ($installRaw.Contains('systemctl reload systemd-logind')) 'Missing immediate systemd-logind reload in install-bridge.sh'
    }

    Invoke-TestCase -Name 'GET /download/enroll-linux.sh returns 404 (removed)' -Body {
        $res = Invoke-RawHttp -Method 'GET' -Uri "$baseUrl/download/enroll-linux.sh"
        Assert-Equal $res.StatusCode 404 'enroll-linux.sh should return 404'
    }

    Invoke-TestCase -Name 'GET /download/setup-windows.ps1 requires ?t= and contains /api/enroll with the enroll token header' -Body {
        $noTok = Invoke-RawHttp -Method 'GET' -Uri "$baseUrl/download/setup-windows.ps1"
        Assert-Equal $noTok.StatusCode 401 'setup-windows.ps1 without token'
        $old = Invoke-RawHttp -Method 'GET' -Uri "$baseUrl/download/setup-old-pc.ps1"
        Assert-Equal $old.StatusCode 404 'setup-old-pc.ps1 alias is removed'
        $tok = New-TestEnrollToken -Platform 'windows'
        $res = Invoke-RawHttp -Method 'GET' -Uri "$baseUrl/download/setup-windows.ps1?t=$($tok.token)"
        Assert-Equal $res.StatusCode 200 'HTTP status'
        Assert-True ($res.Text.Contains('/api/enroll')) 'setup-windows.ps1 must auto-enroll to /api/enroll'
        Assert-True ($res.Text.Contains('X-MeshDeck-Enroll-Token')) 'setup-windows.ps1 must send X-MeshDeck-Enroll-Token'
        Assert-True ($res.Text.Contains('Join-Path $env:USERPROFILE "meshdeck"')) 'setup-windows.ps1 must extract to %USERPROFILE%\meshdeck'
        # Spec 3.4-9: the old Documents\PCsetup root is referenced on purpose (duplicate-install detection); the
        # extraction target itself must be %USERPROFILE%\meshdeck.
        Assert-True ($res.Text.Contains('$destRoot = Join-Path $env:USERPROFILE "meshdeck"')) 'setup-windows.ps1 must set $destRoot to %USERPROFILE%\meshdeck'
    }

    # Test (d): POST /api/enroll needs a token, never replaces an existing pending entry, and flags duplicateOf (spec 3.7)
    $script:enrolledPendingId = ''
    $script:duplicatePendingId = ''
    $samplePubKey = New-TestPublicKey -Name 'mint-box'
    $secondPubKey = New-TestPublicKey -Name 'mint-box-2'
    Invoke-TestCase -Name 'POST /api/enroll requires a token, keeps existing pending entries and flags duplicateOf' -Body {
        $payload1 = (@{
            platform = 'linux'
            hostname = 'Mint_Box_01'
            user = 'alice'
            lan = '192.0.2.21'
            tailscale = 'mint-box-01'
            mac = 'aa:bb:cc:dd:ee:10'
            os = 'Linux Mint 22'
            publicKey = $samplePubKey
        } | ConvertTo-Json -Compress)

        $resNoTok = Invoke-RawHttp -Method 'POST' -Uri "$baseUrl/api/enroll" -BodyJson $payload1
        Assert-Equal $resNoTok.StatusCode 401 'Enroll without token'

        $tok1 = New-TestEnrollToken -Platform 'linux'
        $res1 = Invoke-RawHttp -Method 'POST' -Uri "$baseUrl/api/enroll" -BodyJson $payload1 -Headers @{ 'X-MeshDeck-Enroll-Token' = $tok1.token }
        Assert-Equal $res1.StatusCode 201 'First enroll status'
        $obj1 = $res1.Text | ConvertFrom-Json
        Assert-True ([bool]$obj1.ok) 'First enroll ok=true'
        Assert-Equal $obj1.suggestedId 'mint-box-01' 'suggestedId normalized'
        Assert-True (-not [string]::IsNullOrWhiteSpace([string]$obj1.pendingId)) 'pendingId returned'
        $script:enrolledPendingId = [string]$obj1.pendingId

        # The same token cannot be used twice.
        $resUsed = Invoke-RawHttp -Method 'POST' -Uri "$baseUrl/api/enroll" -BodyJson $payload1 -Headers @{ 'X-MeshDeck-Enroll-Token' = $tok1.token }
        Assert-Equal $resUsed.StatusCode 403 'Used token'

        # Same hostname / LAN with another key and token -> a second entry with duplicateOf (no replacement).
        $payload2 = (@{
            platform = 'linux'
            hostname = 'Mint_Box_01'
            user = 'alice'
            lan = '192.0.2.21'
            os = 'Linux Mint 22'
            publicKey = $secondPubKey
        } | ConvertTo-Json -Compress)
        $tok2 = New-TestEnrollToken -Platform 'linux'
        $res2 = Invoke-RawHttp -Method 'POST' -Uri "$baseUrl/api/enroll" -BodyJson $payload2 -Headers @{ 'X-MeshDeck-Enroll-Token' = $tok2.token }
        Assert-Equal $res2.StatusCode 201 'Second enroll status'
        $script:duplicatePendingId = [string](($res2.Text | ConvertFrom-Json).pendingId)

        $st = (Invoke-RawHttp -Method 'GET' -Uri "$baseUrl/api/status").Text | ConvertFrom-Json
        $pending = @($st.pendingHosts)
        Assert-Equal $pending.Count 2 'Both pending entries should be kept'
        $dupEntry = @($pending | Where-Object { $_.pendingId -eq $script:duplicatePendingId })[0]
        Assert-True (@($dupEntry.duplicateOf) -contains $script:enrolledPendingId) 'Second entry should list the first in duplicateOf'
        Assert-True ([bool]$pending[0].hasPubKey) 'hasPubKey should be true'
    }

    # Test (e): POST /api/pending/approve registers into hosts.json, saves key, removes from pending-hosts.json
    Invoke-TestCase -Name 'POST /api/pending/approve registers host, saves key, clears pending' -Body {
        $approveBody = (@{
            pendingId = $script:enrolledPendingId
            id = 'mint-laptop'
        } | ConvertTo-Json -Compress)

        # Spec 5.6: approve also issues a message token and tries the SSH delivery (up to ~30 s in total).
        $res = Invoke-RawHttp -Method 'POST' -Uri "$baseUrl/api/pending/approve" -BodyJson $approveBody -TimeoutMs 45000
        Assert-Equal $res.StatusCode 200 'Approve status'
        $obj = $res.Text | ConvertFrom-Json
        Assert-True ([bool]$obj.ok) 'Approve ok=true'
        Assert-Equal $obj.id 'mint-laptop' 'Approved id'
        Assert-Equal $obj.platform 'linux' 'Approved platform'
        Assert-True ([bool]$obj.sshConfigSynced) 'sshConfigSynced should be true via stub'
        # Only the approved entry leaves the list; the duplicate from test (d) stays (spec 3.7: no replacement).
        Assert-Equal (@($obj.pendingHosts).Count) 1 'only the duplicate entry should remain after approve'
        Assert-Equal (@($obj.pendingHosts)[0].pendingId) $script:duplicatePendingId 'remaining entry is the duplicate'

        # Verify temp hosts.json
        $hostsRaw = [System.IO.File]::ReadAllText((Join-Path (Join-Path $tmpRoot 'config') 'hosts.json'), $utf8NoBom) | ConvertFrom-Json
        $added = $hostsRaw.hosts.PSObject.Properties['mint-laptop']
        Assert-True ($null -ne $added) 'mint-laptop should exist in hosts.json'
        Assert-Equal $added.Value.user 'alice' 'hosts.json user'
        Assert-Equal $added.Value.lan '192.0.2.21' 'hosts.json lan'
        Assert-True ([bool]$added.Value.antigravityRemoteSsh) 'antigravityRemoteSsh should be true for linux'

        # Verify state/keys/mint-laptop.pub
        $keyPath = Join-Path (Join-Path (Join-Path $tmpRoot 'state') 'keys') 'mint-laptop.pub'
        Assert-True (Test-Path -LiteralPath $keyPath -PathType Leaf) 'state/keys/mint-laptop.pub should exist'
        $savedKey = ([System.IO.File]::ReadAllText($keyPath, $utf8NoBom)).Trim()
        Assert-Equal $savedKey $samplePubKey 'Saved public key content matches'

        # Verify pending-hosts.json holds only the duplicate
        $pendingRaw = [System.IO.File]::ReadAllText((Join-Path (Join-Path $tmpRoot 'state') 'pending-hosts.json'), $utf8NoBom) | ConvertFrom-Json
        Assert-Equal (@($pendingRaw.pending).Count) 1 'pending-hosts.json should have 1 item'

        # Spec 1.5 (M-4): approving onto an existing ID needs overwrite:true.
        $overBody = (@{ pendingId = $script:duplicatePendingId; id = 'mint-laptop' } | ConvertTo-Json -Compress)
        $resExists = Invoke-RawHttp -Method 'POST' -Uri "$baseUrl/api/pending/approve" -BodyJson $overBody
        Assert-Equal $resExists.StatusCode 409 'approve onto an existing id without overwrite'
        Assert-Equal (($resExists.Text | ConvertFrom-Json).error) 'host_exists' 'error code host_exists'
        $savedAfter = ([System.IO.File]::ReadAllText($keyPath, $utf8NoBom)).Trim()
        Assert-Equal $savedAfter $samplePubKey 'key file unchanged after 409'
    }

    # Test (f): POST /api/pending/dismiss removes a second enrolled node
    Invoke-TestCase -Name 'POST /api/pending/dismiss removes enrolled node' -Body {
        $payload2 = (@{
            platform = 'windows'
            hostname = 'WIN-SECOND'
            user = 'alice'
            lan = '192.0.2.22'
            os = 'Windows 11 Pro'
            publicKey = (New-TestPublicKey -Name 'win-second')
        } | ConvertTo-Json -Compress)

        $tok = New-TestEnrollToken -Platform 'windows'
        $enrollRes = (Invoke-RawHttp -Method 'POST' -Uri "$baseUrl/api/enroll" -BodyJson $payload2 -Headers @{ 'X-MeshDeck-Enroll-Token' = $tok.token }).Text | ConvertFrom-Json
        $pid2 = [string]$enrollRes.pendingId
        Assert-True (-not [string]::IsNullOrWhiteSpace($pid2)) 'Second enroll pendingId'

        $dismissBody = (@{ pendingId = $pid2 } | ConvertTo-Json -Compress)
        $res = Invoke-RawHttp -Method 'POST' -Uri "$baseUrl/api/pending/dismiss" -BodyJson $dismissBody
        Assert-Equal $res.StatusCode 200 'Dismiss status'
        $obj = $res.Text | ConvertFrom-Json
        Assert-True ([bool]$obj.ok) 'Dismiss ok=true'
        Assert-Equal $obj.dismissed $pid2 'Dismissed id matches'
        Assert-True (-not (@($obj.pendingHosts | ForEach-Object { $_.pendingId }) -contains $pid2)) 'dismissed entry is gone from pendingHosts'

        # Dismissing again returns 404
        $resAgain = Invoke-RawHttp -Method 'POST' -Uri "$baseUrl/api/pending/dismiss" -BodyJson $dismissBody
        Assert-Equal $resAgain.StatusCode 404 'Re-dismiss should return 404'
    }

    # Bonus Test (g): spec 3.6 (m-13): the zip needs a token or the admin header, is not rebuilt on download,
    # and is rebuilt (when stale) by the bootstrap download that embeds its hash.
    Invoke-TestCase -Name 'GET /download/bridge-setup.zip needs auth, is not rebuilt on download, bootstrap rebuilds when stale' -Body {
        $resNoAuth = Invoke-RawHttp -Method 'GET' -Uri "$baseUrl/download/bridge-setup.zip" -NoAuth
        Assert-Equal $resNoAuth.StatusCode 401 'zip without token or admin header'

        $res1 = Invoke-RawHttp -Method 'GET' -Uri "$baseUrl/download/bridge-setup.zip"
        Assert-Equal $res1.StatusCode 200 'First zip download status (admin header)'
        Assert-True ($res1.Bytes.Length -gt 0) 'Zip bytes non-empty'

        $zipPath = Join-Path (Join-Path (Join-Path $tmpRoot 'state') 'dist') 'meshdeck-setup.zip'
        Assert-True (Test-Path -LiteralPath $zipPath -PathType Leaf) 'meshdeck-setup.zip created'
        # Backdate zip timestamp by 10 seconds to simulate stale zip
        $staleTime = (Get-Date).AddSeconds(-10)
        (Get-Item -LiteralPath $zipPath).LastWriteTime = $staleTime
        $beforeUtc = (Get-Item -LiteralPath $zipPath).LastWriteTimeUtc

        $tok = New-TestEnrollToken -Platform 'linux'
        $res2 = Invoke-RawHttp -Method 'GET' -Uri "$baseUrl/download/bridge-setup.zip?t=$($tok.token)" -NoAuth
        Assert-Equal $res2.StatusCode 200 'Second zip download status (enroll token)'
        Assert-Equal ((Get-Item -LiteralPath $zipPath).LastWriteTimeUtc) $beforeUtc 'zip download must not rebuild the zip'

        $res3 = Invoke-RawHttp -Method 'GET' -Uri "$baseUrl/download/setup-linux.sh?t=$($tok.token)" -NoAuth
        Assert-Equal $res3.StatusCode 200 'bootstrap download status'
        $afterUtc = (Get-Item -LiteralPath $zipPath).LastWriteTimeUtc
        Assert-True ($afterUtc -gt $beforeUtc) 'Stale zip should have been rebuilt by the bootstrap download'
        $zipSha = (Get-FileHash -Algorithm SHA256 -LiteralPath $zipPath).Hash.ToLowerInvariant()
        Assert-True ($res3.Text.Contains("ZIP_SHA256='$zipSha'")) 'bootstrap embeds the SHA-256 of the current zip'
    }

    # Test (h): POST /api/hosts/probe validates response shape for new-pc and 404 for unknown host
    Invoke-TestCase -Name 'POST /api/hosts/probe returns probe shape for new-pc and 404 for unknown' -Body {
        $probeBody = (@{ id = 'new-pc' } | ConvertTo-Json -Compress)
        $res = Invoke-RawHttp -Method 'POST' -Uri "$baseUrl/api/hosts/probe" -BodyJson $probeBody
        Assert-Equal $res.StatusCode 200 'Probe status for new-pc'
        $obj = $res.Text | ConvertFrom-Json
        Assert-True ([bool]$obj.ok) 'Expected ok=true'
        Assert-Equal $obj.id 'new-pc' 'Expected id=new-pc'
        Assert-True ($null -ne $obj.PSObject.Properties['lan']) 'lan property missing'
        Assert-Equal $obj.lan.address '127.0.0.1' 'lan.address should match hosts.json'
        Assert-True ($null -ne $obj.lan.PSObject.Properties['reachable']) 'lan.reachable missing'
        Assert-True ($null -ne $obj.lan.PSObject.Properties['ms']) 'lan.ms missing'
        Assert-True ($null -ne $obj.PSObject.Properties['tailscale']) 'tailscale property missing'
        Assert-Equal $obj.tailscale.address 'test-hub' 'tailscale.address should match hosts.json'
        Assert-True ($null -ne $obj.PSObject.Properties['reachable']) 'reachable property missing'
        Assert-True (@('lan', 'tailscale', 'none') -contains [string]$obj.bestTransport) 'bestTransport must be lan, tailscale, or none'

        $unknownBody = (@{ id = 'no-such-host' } | ConvertTo-Json -Compress)
        $res404 = Invoke-RawHttp -Method 'POST' -Uri "$baseUrl/api/hosts/probe" -BodyJson $unknownBody
        Assert-Equal $res404.StatusCode 404 'Unknown host should return 404'
    }

    # Test (i): POST /api/hosts/wake returns 400 when host has no MAC
    Invoke-TestCase -Name 'POST /api/hosts/wake returns 400 when host has no MAC' -Body {
        $wakeBody = (@{ id = 'new-pc' } | ConvertTo-Json -Compress)
        $res = Invoke-RawHttp -Method 'POST' -Uri "$baseUrl/api/hosts/wake" -BodyJson $wakeBody
        Assert-Equal $res.StatusCode 400 'Host without MAC should return 400'
        $obj = $res.Text | ConvertFrom-Json
        Assert-True (-not [bool]$obj.ok) 'Expected ok=false'
        Assert-True (([string]$obj.error).Contains('mac')) 'Error should mention mac'
    }

    # Test (j): POST /api/hosts/ide returns 400 when target is Windows host
    Invoke-TestCase -Name 'POST /api/hosts/ide returns 400 for Windows host new-pc' -Body {
        $ideBody = (@{ id = 'new-pc' } | ConvertTo-Json -Compress)
        $res = Invoke-RawHttp -Method 'POST' -Uri "$baseUrl/api/hosts/ide" -BodyJson $ideBody
        Assert-Equal $res.StatusCode 400 'Windows host should return 400 for IDE Remote SSH'
        $obj = $res.Text | ConvertFrom-Json
        Assert-True (-not [bool]$obj.ok) 'Expected ok=false'
        Assert-True (([string]$obj.error).Contains('Linux')) 'Error should mention Linux'
    }

    # Test (j2): POST /api/hosts/ssh validates auth, id, unknown host, and local/hub host
    Invoke-TestCase -Name 'POST /api/hosts/ssh validates 401 unauthorized, 400 invalid id, 404 unknown host, and 400 local/hub host' -Body {
        # 400 invalid id
        $badIdBody = (@{ id = 'bad id!' } | ConvertTo-Json -Compress)
        $rBad = Invoke-RawHttp -Method 'POST' -Uri "$baseUrl/api/hosts/ssh" -BodyJson $badIdBody
        Assert-Equal $rBad.StatusCode 400 'Invalid host id should return 400'
        $objBad = $rBad.Text | ConvertFrom-Json
        Assert-True (-not [bool]$objBad.ok) 'Expected ok=false for invalid id'

        # 404 unknown host
        $unknownBody = (@{ id = 'no-such-host' } | ConvertTo-Json -Compress)
        $r404 = Invoke-RawHttp -Method 'POST' -Uri "$baseUrl/api/hosts/ssh" -BodyJson $unknownBody
        Assert-Equal $r404.StatusCode 404 'Unknown host should return 404'

        # 400 local/hub host
        $localBody = (@{ id = 'new-pc' } | ConvertTo-Json -Compress)
        $rLocal = Invoke-RawHttp -Method 'POST' -Uri "$baseUrl/api/hosts/ssh" -BodyJson $localBody
        Assert-Equal $rLocal.StatusCode 400 'Local/hub host should return 400'
        $objLocal = $rLocal.Text | ConvertFrom-Json
        Assert-True (-not [bool]$objLocal.ok) 'Expected ok=false for local/hub host'

        # 401 unauthorized when accessed via non-loopback LAN IP without token
        $health = (Invoke-RawHttp -Method 'GET' -Uri "$baseUrl/api/health").Text | ConvertFrom-Json
        $lanBase = [string]$health.lanUrl
        if (-not [string]::IsNullOrWhiteSpace($lanBase) -and -not $lanBase.Contains('127.0.0.1') -and -not $lanBase.Contains('localhost')) {
            $r401 = Invoke-RawHttp -Method 'POST' -Uri "$lanBase/api/hosts/ssh" -BodyJson $localBody
            Assert-Equal $r401.StatusCode 401 'Non-local unauthenticated request should return 401'
        } else {
            $serverRaw = [System.IO.File]::ReadAllText($script:ServerScript, $utf8NoBom)
            Assert-True ($serverRaw.Contains('Unauthorized POST /api/hosts/ssh')) 'server.ps1 must enforce 401 unauthorized on /api/hosts/ssh'
        }
    }

    # Test (j3): index.html includes SSH button and /api/hosts/ssh invocation
    Invoke-TestCase -Name 'index.html includes SSH button and POST /api/hosts/ssh call' -Body {
        $indexPath = Join-Path (Join-Path $script:RepoBridgeRoot 'dashboard') 'index.html'
        $indexRaw = [System.IO.File]::ReadAllText($indexPath, $utf8NoBom)
        Assert-True ($indexRaw.Contains('triggerHostSsh')) 'index.html must define/use triggerHostSsh'
        Assert-True ($indexRaw.Contains('/api/hosts/ssh')) 'index.html must call /api/hosts/ssh'
        Assert-True ($indexRaw.Contains('sshBtn.textContent = "SSH"')) 'index.html must render SSH button on host card'
        Assert-True ($indexRaw.Contains('drawerSshBtn.textContent = "SSH"')) 'index.html must render SSH button in detail drawer'
    }

    # Test (k): POST /api/runs/start returns 400 on invalid engine / empty prompt / unknown host
    Invoke-TestCase -Name 'POST /api/runs/start validates engine, prompt, and host' -Body {
        $badEngine = (@{ host = 'auto'; engine = 'bogus'; prompt = 'hello' } | ConvertTo-Json -Compress)
        $r1 = Invoke-RawHttp -Method 'POST' -Uri "$baseUrl/api/runs/start" -BodyJson $badEngine
        Assert-Equal $r1.StatusCode 400 'Invalid engine should return 400'

        $emptyPrompt = (@{ host = 'auto'; engine = 'claude'; prompt = '   ' } | ConvertTo-Json -Compress)
        $r2 = Invoke-RawHttp -Method 'POST' -Uri "$baseUrl/api/runs/start" -BodyJson $emptyPrompt
        Assert-Equal $r2.StatusCode 400 'Empty prompt should return 400'

        $unknownHost = (@{ host = 'ghost-node'; engine = 'claude'; prompt = 'hello' } | ConvertTo-Json -Compress)
        $r3 = Invoke-RawHttp -Method 'POST' -Uri "$baseUrl/api/runs/start" -BodyJson $unknownHost
        Assert-Equal $r3.StatusCode 400 'Unknown host should return 400'
    }

    # Test (l): GET /api/runs/<runId> returns fixture run details, 404 for missing, 400 for invalid
    Invoke-TestCase -Name 'GET /api/runs/<runId> returns fixture data, 404 for missing, 400 for invalid' -Body {
        $runsRoot = Join-Path (Join-Path $tmpRoot 'state') 'runs'
        $fixtureId = '20261219-043000-abcd'
        $fixtureDir = Join-Path $runsRoot $fixtureId
        New-Item -ItemType Directory -Path $fixtureDir -Force | Out-Null

        $reqFixture = (@{
            runId = $fixtureId
            host = 'new-pc'
            engine = 'claude'
            prompt = 'say hi'
        } | ConvertTo-Json -Compress)
        [System.IO.File]::WriteAllText((Join-Path $fixtureDir 'request.json'), $reqFixture, $utf8NoBom)
        [System.IO.File]::WriteAllText((Join-Path $fixtureDir 'stdout.json'), '{"result":"ok"}', $utf8NoBom)
        [System.IO.File]::WriteAllText((Join-Path $fixtureDir 'stderr.log'), 'minor warning', $utf8NoBom)
        [System.IO.File]::WriteAllText((Join-Path $fixtureDir 'exit.txt'), '0', $utf8NoBom)

        $res = Invoke-RawHttp -Method 'GET' -Uri "$baseUrl/api/runs/$fixtureId"
        Assert-Equal $res.StatusCode 200 'Fixture run status'
        $obj = $res.Text | ConvertFrom-Json
        Assert-True ([bool]$obj.ok) 'Expected ok=true'
        Assert-Equal $obj.runId $fixtureId 'runId matches'
        Assert-Equal $obj.exitCode 0 'exitCode matches'
        Assert-Equal $obj.request.host 'new-pc' 'request.host matches'
        Assert-Equal $obj.request.engine 'claude' 'request.engine matches'
        Assert-Equal $obj.stdout '{"result":"ok"}' 'stdout matches'
        Assert-Equal $obj.stderr 'minor warning' 'stderr matches'
        Assert-True (-not [bool]$obj.truncated.stdout) 'stdout not truncated'
        Assert-True (-not [bool]$obj.truncated.stderr) 'stderr not truncated'

        $res404 = Invoke-RawHttp -Method 'GET' -Uri "$baseUrl/api/runs/20261219-000000-ffff"
        Assert-Equal $res404.StatusCode 404 'Missing run should return 404'

        $res400a = Invoke-RawHttp -Method 'GET' -Uri "$baseUrl/api/runs/bad..id"
        Assert-Equal $res400a.StatusCode 400 'RunId with .. should return 400'

        $res400b = Invoke-RawHttp -Method 'GET' -Uri "$baseUrl/api/runs/bad%24id!"
        Assert-Equal $res400b.StatusCode 400 'RunId with invalid chars should return 400'
    }

    # Test (m): POST /api/hosts/rustdesk-password/setup validates 401, 400 invalid id, 404 unknown host
    Invoke-TestCase -Name 'POST /api/hosts/rustdesk-password/setup validates 401, 400 invalid id, 404 unknown host' -Body {
        $badIdBody = (@{ id = 'bad id!' } | ConvertTo-Json -Compress)
        $rBad = Invoke-RawHttp -Method 'POST' -Uri "$baseUrl/api/hosts/rustdesk-password/setup" -BodyJson $badIdBody
        Assert-Equal $rBad.StatusCode 400 'Invalid host id should return 400'
        $objBad = $rBad.Text | ConvertFrom-Json
        Assert-True (-not [bool]$objBad.ok) 'Expected ok=false for invalid id'

        $unknownBody = (@{ id = 'no-such-host' } | ConvertTo-Json -Compress)
        $r404 = Invoke-RawHttp -Method 'POST' -Uri "$baseUrl/api/hosts/rustdesk-password/setup" -BodyJson $unknownBody
        Assert-Equal $r404.StatusCode 404 'Unknown host should return 404'
        $obj404 = $r404.Text | ConvertFrom-Json
        Assert-True (-not [bool]$obj404.ok) 'Expected ok=false for unknown host'

        # 401 unauthorized when accessed via non-loopback LAN IP without token
        $health = (Invoke-RawHttp -Method 'GET' -Uri "$baseUrl/api/health").Text | ConvertFrom-Json
        $lanBase = [string]$health.lanUrl
        if (-not [string]::IsNullOrWhiteSpace($lanBase) -and -not $lanBase.Contains('127.0.0.1') -and -not $lanBase.Contains('localhost')) {
            $r401 = Invoke-RawHttp -Method 'POST' -Uri "$lanBase/api/hosts/rustdesk-password/setup" -BodyJson $unknownBody
            Assert-Equal $r401.StatusCode 401 'Non-local unauthenticated request should return 401'
        } else {
            $serverRaw = [System.IO.File]::ReadAllText($script:ServerScript, $utf8NoBom)
            Assert-True ($serverRaw.Contains('Unauthorized POST /api/hosts/rustdesk-password/setup')) 'server.ps1 must enforce 401 unauthorized on /api/hosts/rustdesk-password/setup'
        }
    }

    # Test (n): POST /api/hosts/rustdesk-password/reveal validates 401, 400, 404 unknown/unconfigured, and 200 when configured
    Invoke-TestCase -Name 'POST /api/hosts/rustdesk-password/reveal validates 401, 400, 404, and 200 reveal' -Body {
        $badIdBody = (@{ id = 'bad id!' } | ConvertTo-Json -Compress)
        $rBad = Invoke-RawHttp -Method 'POST' -Uri "$baseUrl/api/hosts/rustdesk-password/reveal" -BodyJson $badIdBody
        Assert-Equal $rBad.StatusCode 400 'Invalid host id should return 400'
        $objBad = $rBad.Text | ConvertFrom-Json
        Assert-True (-not [bool]$objBad.ok) 'Expected ok=false for invalid id'

        $unknownBody = (@{ id = 'no-such-host' } | ConvertTo-Json -Compress)
        $r404Host = Invoke-RawHttp -Method 'POST' -Uri "$baseUrl/api/hosts/rustdesk-password/reveal" -BodyJson $unknownBody
        Assert-Equal $r404Host.StatusCode 404 'Unknown host should return 404'

        $newPcBody = (@{ id = 'new-pc' } | ConvertTo-Json -Compress)
        $r404Unset = Invoke-RawHttp -Method 'POST' -Uri "$baseUrl/api/hosts/rustdesk-password/reveal" -BodyJson $newPcBody
        Assert-Equal $r404Unset.StatusCode 404 'Unconfigured host password should return 404'
        $objUnset = $r404Unset.Text | ConvertFrom-Json
        Assert-True (-not [bool]$objUnset.ok) 'Expected ok=false for unconfigured host'

        # 401 unauthorized when accessed via non-loopback LAN IP without token
        $health = (Invoke-RawHttp -Method 'GET' -Uri "$baseUrl/api/health").Text | ConvertFrom-Json
        $lanBase = [string]$health.lanUrl
        if (-not [string]::IsNullOrWhiteSpace($lanBase) -and -not $lanBase.Contains('127.0.0.1') -and -not $lanBase.Contains('localhost')) {
            $r401 = Invoke-RawHttp -Method 'POST' -Uri "$lanBase/api/hosts/rustdesk-password/reveal" -BodyJson $newPcBody
            Assert-Equal $r401.StatusCode 401 'Non-local unauthenticated request should return 401'
        } else {
            $serverRaw = [System.IO.File]::ReadAllText($script:ServerScript, $utf8NoBom)
            Assert-True ($serverRaw.Contains('Unauthorized POST /api/hosts/rustdesk-password/reveal')) 'server.ps1 must enforce 401 unauthorized on /api/hosts/rustdesk-password/reveal'
        }

        # Register temporary password in isolated temp state and verify 200 reveal, then clean up
        $rdPwFile = Join-Path (Join-Path $tmpRoot 'state') 'rustdesk-passwords.json'
        $testPw = 'TestRevealPw1234567890AB'
        $testUpd = '2026-12-19T06:00:00Z'
        $pwPayload = (@{
            version = 1
            passwords = @{
                'new-pc' = @{
                    password = $testPw
                    updatedAt = $testUpd
                    provisioned = $true
                }
            }
        } | ConvertTo-Json -Depth 5)
        try {
            [System.IO.File]::WriteAllText($rdPwFile, $pwPayload, $utf8NoBom)
            $r200 = Invoke-RawHttp -Method 'POST' -Uri "$baseUrl/api/hosts/rustdesk-password/reveal" -BodyJson $newPcBody
            Assert-Equal $r200.StatusCode 200 'Configured host password reveal should return 200'
            $obj200 = $r200.Text | ConvertFrom-Json
            Assert-True ([bool]$obj200.ok) 'Expected ok=true'
            Assert-Equal $obj200.id 'new-pc' 'Expected id=new-pc'
            Assert-Equal $obj200.password $testPw 'Expected revealed password to match stored value'
            Assert-Equal $obj200.updatedAt $testUpd 'Expected updatedAt to match stored value'
        }
        finally {
            if (Test-Path -LiteralPath $rdPwFile) {
                Remove-Item -LiteralPath $rdPwFile -Force -ErrorAction SilentlyContinue
            }
        }
    }

    # Test (o): POST /api/hosts/gui validates 401, 400 invalid id, 404 unknown host, 400 hub/local host
    Invoke-TestCase -Name 'POST /api/hosts/gui validates 401, 400 invalid id, 404 unknown host, and 400 hub host' -Body {
        $badIdBody = (@{ id = 'bad id!' } | ConvertTo-Json -Compress)
        $rBad = Invoke-RawHttp -Method 'POST' -Uri "$baseUrl/api/hosts/gui" -BodyJson $badIdBody
        Assert-Equal $rBad.StatusCode 400 'Invalid host id should return 400'
        $objBad = $rBad.Text | ConvertFrom-Json
        Assert-True (-not [bool]$objBad.ok) 'Expected ok=false for invalid id'

        $unknownBody = (@{ id = 'no-such-host' } | ConvertTo-Json -Compress)
        $r404 = Invoke-RawHttp -Method 'POST' -Uri "$baseUrl/api/hosts/gui" -BodyJson $unknownBody
        Assert-Equal $r404.StatusCode 404 'Unknown host should return 404'

        $localBody = (@{ id = 'new-pc' } | ConvertTo-Json -Compress)
        $rLocal = Invoke-RawHttp -Method 'POST' -Uri "$baseUrl/api/hosts/gui" -BodyJson $localBody
        Assert-Equal $rLocal.StatusCode 400 'Hub/local host (new-pc) should return 400'
        $objLocal = $rLocal.Text | ConvertFrom-Json
        Assert-True (-not [bool]$objLocal.ok) 'Expected ok=false for hub/local host'

        # 401 unauthorized when accessed via non-loopback LAN IP without token
        $health = (Invoke-RawHttp -Method 'GET' -Uri "$baseUrl/api/health").Text | ConvertFrom-Json
        $lanBase = [string]$health.lanUrl
        if (-not [string]::IsNullOrWhiteSpace($lanBase) -and -not $lanBase.Contains('127.0.0.1') -and -not $lanBase.Contains('localhost')) {
            $r401 = Invoke-RawHttp -Method 'POST' -Uri "$lanBase/api/hosts/gui" -BodyJson $localBody
            Assert-Equal $r401.StatusCode 401 'Non-local unauthenticated request should return 401'
        } else {
            $serverRaw = [System.IO.File]::ReadAllText($script:ServerScript, $utf8NoBom)
            Assert-True ($serverRaw.Contains('Unauthorized POST /api/hosts/gui')) 'server.ps1 must enforce 401 unauthorized on /api/hosts/gui'
        }
    }

    # Test (p): Static checks for RustDesk permanent password support in setup scripts and hidden UI management
    Invoke-TestCase -Name 'Install-Bridge.ps1 and install-bridge.sh include RustDesk password support, and index.html hides password UI' -Body {
        $installPs1Path = Join-Path (Join-Path $script:RepoBridgeRoot 'setup') 'Install-Bridge.ps1'
        $installPs1Raw = [System.IO.File]::ReadAllText($installPs1Path, $utf8NoBom)
        Assert-True ($installPs1Raw.Contains('verification-method')) 'Install-Bridge.ps1 missing verification-method'
        Assert-True ($installPs1Raw.Contains('use-both-passwords')) 'Install-Bridge.ps1 missing use-both-passwords'
        Assert-True ($installPs1Raw.Contains('RustDeskPassword')) 'Install-Bridge.ps1 missing RustDeskPassword'

        $installShPath = Join-Path (Join-Path $script:RepoBridgeRoot 'setup') 'install-bridge.sh'
        $installShRaw = [System.IO.File]::ReadAllText($installShPath, $utf8NoBom)
        Assert-True ($installShRaw.Contains('verification-method')) 'install-bridge.sh missing verification-method'
        Assert-True ($installShRaw.Contains('use-both-passwords')) 'install-bridge.sh missing use-both-passwords'
        Assert-True ($installShRaw.Contains('pc-bridge-set-rustdesk-pw')) 'install-bridge.sh missing pc-bridge-set-rustdesk-pw'
        Assert-True ($installShRaw.Contains('--rustdesk-password')) 'install-bridge.sh missing --rustdesk-password'

        $indexPath = Join-Path (Join-Path $script:RepoBridgeRoot 'dashboard') 'index.html'
        $indexRaw = [System.IO.File]::ReadAllText($indexPath, $utf8NoBom)
        Assert-True (-not $indexRaw.Contains('PW 設定')) 'index.html must not expose PW 設定 UI'
        Assert-True (-not $indexRaw.Contains('PW コピー')) 'index.html must not expose PW コピー UI'
        Assert-True (-not $indexRaw.Contains('/api/hosts/rustdesk-password/')) 'index.html must not expose /api/hosts/rustdesk-password/ endpoints'
    }
}
finally {
    if ($null -ne $serverProc) {
        try {
            if (-not $serverProc.HasExited) {
                $serverProc.Kill()
                [void]$serverProc.WaitForExit(5000)
            }
        } catch { }
        try { $serverProc.Dispose() } catch { }
    }
    if (Test-Path -LiteralPath $tmpParent) {
        Remove-Item -LiteralPath $tmpParent -Recurse -Force -ErrorAction SilentlyContinue
    }
}

Write-Output ""
Write-Output ("Summary: {0} passed, {1} failed" -f $script:Passed, $script:Failed)
if ($script:Failed -gt 0) {
    foreach ($f in $script:Failures) {
        Write-Output "  FAILURE: $f"
    }
    exit 1
}
exit 0
