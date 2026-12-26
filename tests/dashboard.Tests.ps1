Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

# Spec 7.3 / WP T: every test runs against temporary roots built from fixtures (hub-pc / win-peer / linux-peer).
# The real config/hosts.json, state/ and ~/.ssh are never read or written.

# Windows PowerShell 5.1 must not autoload PowerShell 7 modules (Get-FileHash etc. fail to load from a PS7
# PSModulePath). Drop PS7 entries for this process and for every child process (server, ssh-keygen wrappers).
if ($PSVersionTable.PSVersion.Major -le 5 -and -not [string]::IsNullOrEmpty($env:PSModulePath)) {
    $env:PSModulePath = (@($env:PSModulePath -split ';' | Where-Object {
                -not [string]::IsNullOrWhiteSpace($_) -and $_ -notmatch '\\PowerShell\\(7[^\\]*\\)?Modules\\?$' -and $_ -notmatch '(?i)\\microsoft\.powershell_[^\\]*\\Modules\\?$'
            }) -join ';')
}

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

function Assert-ApiError {
    # Status code and the machine-readable error code of a {"ok":false,"error":"..."} response (spec 4.6).
    param(
        [hashtable]$Response,
        [int]$Status,
        [string]$Code,
        [string]$Message = ''
    )
    Assert-Equal $Response.StatusCode $Status "$Message status"
    if (-not [string]::IsNullOrEmpty($Code)) {
        $obj = $null
        try { $obj = $Response.Text | ConvertFrom-Json } catch { throw "$Message - response is not JSON: $($Response.Text)" }
        Assert-Equal ([string]$obj.error) $Code "$Message error"
    }
}

function Get-FreeTcpPort {
    param([int]$Preferred = 18766)
    try {
        $l = New-Object System.Net.Sockets.TcpListener([System.Net.IPAddress]::Any, $Preferred)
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

function Get-LanTestAddress {
    # A private IPv4 address of an active interface of this PC. Requests sent to it arrive from a non-loopback
    # address, which is how the non-local paths (401 / local_only) are exercised without a second PC.
    try {
        foreach ($nic in [System.Net.NetworkInformation.NetworkInterface]::GetAllNetworkInterfaces()) {
            if ($nic.OperationalStatus -ne [System.Net.NetworkInformation.OperationalStatus]::Up) { continue }
            if ($nic.NetworkInterfaceType -eq [System.Net.NetworkInformation.NetworkInterfaceType]::Loopback) { continue }
            foreach ($ua in $nic.GetIPProperties().UnicastAddresses) {
                $a = $ua.Address
                if ($a.AddressFamily -ne [System.Net.Sockets.AddressFamily]::InterNetwork) { continue }
                $b = $a.GetAddressBytes()
                $private = ($b[0] -eq 10) -or ($b[0] -eq 172 -and $b[1] -ge 16 -and $b[1] -le 31) -or ($b[0] -eq 192 -and $b[1] -eq 168)
                if ($private) { return $a.ToString() }
            }
        }
    } catch { }
    return ''
}

function Invoke-RawHttp {
    param(
        [string]$Method = 'GET',
        [string]$Uri,
        [string]$BodyJson = '',
        [hashtable]$Headers = @{},
        [switch]$NoAuth,
        [string]$Token = '',
        [int]$TimeoutMs = 10000
    )
    $req = [System.Net.HttpWebRequest]::Create($Uri)
    $req.Method = $Method
    $req.Proxy = $null
    $req.Timeout = $TimeoutMs
    $req.ReadWriteTimeout = $TimeoutMs
    # Loopback is no longer implicitly authorized (spec 4.2-4): send the management token header.
    $authToken = $script:DashToken
    if (-not [string]::IsNullOrEmpty($Token)) { $authToken = $Token }
    if (-not $NoAuth -and -not [string]::IsNullOrEmpty($authToken)) {
        $req.Headers['X-MeshDeck-Token'] = $authToken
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

function Invoke-SocketHttp {
    # Raw HTTP/1.1 over a TCP socket, so the Host / Origin / Sec-Fetch-Site / Content-Type headers can be set
    # (or left out) exactly. Returns @{ StatusCode; Text }.
    param(
        [string]$Address = '127.0.0.1',
        [int]$Port,
        [string]$Method = 'GET',
        [string]$Path = '/',
        [string]$HostHeader = '',
        [switch]$NoHost,
        [hashtable]$Headers = @{},
        [string]$Body = '',
        [string]$ContentType = 'application/json'
    )
    $client = New-Object System.Net.Sockets.TcpClient
    try {
        $client.ReceiveTimeout = 20000
        $client.SendTimeout = 20000
        $client.Connect($Address, $Port)
        $stream = $client.GetStream()
        $bodyBytes = [System.Text.Encoding]::UTF8.GetBytes($Body)
        $sb = New-Object System.Text.StringBuilder
        [void]$sb.Append("$Method $Path HTTP/1.1`r`n")
        if (-not $NoHost) {
            $h = $HostHeader
            if ([string]::IsNullOrEmpty($h)) { $h = "${Address}:$Port" }
            [void]$sb.Append("Host: $h`r`n")
        }
        foreach ($k in $Headers.Keys) { [void]$sb.Append("${k}: $($Headers[$k])`r`n") }
        if ($Method -ne 'GET' -or $bodyBytes.Length -gt 0) {
            if (-not [string]::IsNullOrEmpty($ContentType)) { [void]$sb.Append("Content-Type: $ContentType`r`n") }
            [void]$sb.Append("Content-Length: $($bodyBytes.Length)`r`n")
        }
        [void]$sb.Append("Connection: close`r`n`r`n")
        $headBytes = [System.Text.Encoding]::ASCII.GetBytes($sb.ToString())
        $stream.Write($headBytes, 0, $headBytes.Length)
        if ($bodyBytes.Length -gt 0) { $stream.Write($bodyBytes, 0, $bodyBytes.Length) }
        $stream.Flush()

        $ms = New-Object System.IO.MemoryStream
        $buf = New-Object byte[] 8192
        $headerEnd = -1
        $contentLength = -1
        while ($true) {
            $n = 0
            try { $n = $stream.Read($buf, 0, $buf.Length) } catch { break }
            if ($n -le 0) { break }
            $ms.Write($buf, 0, $n)
            $all = $ms.ToArray()
            if ($headerEnd -lt 0) {
                $txt = [System.Text.Encoding]::ASCII.GetString($all)
                $headerEnd = $txt.IndexOf("`r`n`r`n")
                if ($headerEnd -ge 0) {
                    $m = [regex]::Match($txt.Substring(0, $headerEnd), '(?im)^Content-Length:\s*(\d+)')
                    if ($m.Success) { $contentLength = [int]$m.Groups[1].Value }
                }
            }
            if ($headerEnd -ge 0 -and $contentLength -ge 0 -and ($all.Length - ($headerEnd + 4)) -ge $contentLength) { break }
        }
        $raw = $ms.ToArray()
        $ms.Dispose()
        $full = [System.Text.Encoding]::UTF8.GetString($raw)
        $sm = [regex]::Match($full, '^HTTP/1\.[01] (\d{3})')
        if (-not $sm.Success) { throw "No HTTP status line in response: $full" }
        $bodyText = ''
        $idx = $full.IndexOf("`r`n`r`n")
        if ($idx -ge 0) { $bodyText = $full.Substring($idx + 4) }
        return @{ StatusCode = [int]$sm.Groups[1].Value; Text = $bodyText }
    } finally {
        $client.Close()
    }
}

function Start-TestServer {
    # Starts dashboard/server.ps1 on an isolated root (USERPROFILE/HOME point at a temporary profile).
    param(
        [string]$Root,
        [int]$Port,
        [string]$ProfileDir,
        [string]$SshConfig
    )
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = 'powershell.exe'
    $psi.Arguments = "-NoProfile -ExecutionPolicy Bypass -File `"$script:ServerScript`" -Port $Port -BridgeRoot `"$Root`" -SshConfigFile `"$SshConfig`""
    $psi.UseShellExecute = $false
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.CreateNoWindow = $true
    $psi.EnvironmentVariables['USERPROFILE'] = $ProfileDir
    $psi.EnvironmentVariables['HOME'] = $ProfileDir
    $psi.EnvironmentVariables['PSModulePath'] = $env:PSModulePath
    $proc = New-Object System.Diagnostics.Process
    $proc.StartInfo = $psi
    [void]$proc.Start()
    # Drain stdout / stderr so a chatty server never blocks on a full pipe.
    $outTask = $proc.StandardOutput.ReadToEndAsync()
    $errTask = $proc.StandardError.ReadToEndAsync()
    $baseUrl = "http://127.0.0.1:$Port"
    for ($i = 0; $i -lt 150; $i++) {
        if ($proc.HasExited) {
            $errText = ''
            try { $errText = $errTask.GetAwaiter().GetResult() } catch { }
            throw "Test server exited prematurely (code=$($proc.ExitCode)): $errText"
        }
        try {
            $h = Invoke-RawHttp -Method 'GET' -Uri "$baseUrl/api/health" -NoAuth -TimeoutMs 2000
            if ($h.StatusCode -eq 200) {
                return [PSCustomObject]@{ Process = $proc; OutTask = $outTask; ErrTask = $errTask; BaseUrl = $baseUrl; Root = $Root; Port = $Port }
            }
        } catch { }
        Start-Sleep -Milliseconds 200
    }
    try { $proc.Kill() } catch { }
    throw "Test server did not become ready on $baseUrl within timeout"
}

function Stop-TestServer {
    param([object]$Server)
    if ($null -eq $Server) { return }
    $p = $Server.Process
    try {
        if (-not $p.HasExited) {
            $p.Kill()
            [void]$p.WaitForExit(10000)
        }
    } catch { }
    try { $p.Dispose() } catch { }
}

function Read-DashToken {
    param([string]$Root)
    return ([System.IO.File]::ReadAllText((Join-Path (Join-Path $Root 'dashboard') 'token.txt'), (New-Object System.Text.UTF8Encoding($false)))).Trim()
}

function New-TestRoot {
    # A temporary MeshDeck root: config/hosts.json (fixture), setup/Register-PeerKey.ps1 (stub), dashboard/index.html
    # (stub), lib/ (copy, server.ps1 imports <root>/lib/Capability.psm1) and an empty state/.
    param(
        [string]$Path,
        [string]$HostsJson
    )
    $enc = New-Object System.Text.UTF8Encoding($false)
    foreach ($sub in @('config', 'setup', 'dashboard', 'state')) {
        New-Item -ItemType Directory -Path (Join-Path $Path $sub) -Force | Out-Null
    }
    [System.IO.File]::WriteAllText((Join-Path (Join-Path $Path 'config') 'hosts.json'), $HostsJson, $enc)
    $registerStub = @'
param(
    [switch]$SyncConfigOnly,
    [string]$PeerPubKeyPath = "",
    [string]$HostId = ""
)
exit 0
'@
    [System.IO.File]::WriteAllText((Join-Path (Join-Path $Path 'setup') 'Register-PeerKey.ps1'), $registerStub, $enc)
    [System.IO.File]::WriteAllText((Join-Path (Join-Path $Path 'dashboard') 'index.html'), '<!doctype html><html><body>stub</body></html>', $enc)
    Copy-Item -LiteralPath (Join-Path $script:RepoBridgeRoot 'lib') -Destination (Join-Path $Path 'lib') -Recurse -Force
}

function Get-ApiJson {
    param([hashtable]$Response)
    return ($Response.Text | ConvertFrom-Json)
}

$utf8NoBom = New-Object System.Text.UTF8Encoding($false)
$tmpParent = Join-Path ([System.IO.Path]::GetTempPath()) ("meshdeck-dash-test-" + [guid]::NewGuid().ToString("N"))
$tmpRoot = Join-Path $tmpParent "root"
$script:Server = $null
$script:LegacyServer = $null

# Fixture: the three IDs of config/hosts.example.json. hub-pc has no MAC (wake 400 case); win-peer carries extra
# keys (bridgePath, aliases, sshPort) so the merge rules of spec 1.5 can be checked after an overwrite approval.
$fixtureHostsJson = @'
{
  "hosts": {
    "hub-pc": {
      "hostname": "HUB-PC",
      "user": "alice",
      "platform": "windows",
      "role": "hub",
      "lan": "192.0.2.10",
      "tailscale": "hub-pc",
      "mac": "",
      "os": "win11-pro",
      "antigravityRemoteSsh": false,
      "engines": ["agy", "claude", "cursor"]
    },
    "win-peer": {
      "hostname": "WIN-PEER",
      "user": "alice",
      "platform": "windows",
      "role": "peer",
      "lan": "192.0.2.11",
      "tailscale": "win-peer",
      "mac": "00-00-00-00-00-02",
      "os": "win11-home",
      "bridgePath": "C:\\Users\\alice\\meshdeck",
      "aliases": ["wp"],
      "sshPort": 22,
      "antigravityRemoteSsh": false,
      "engines": ["agy", "claude", "cursor"]
    },
    "linux-peer": {
      "hostname": "LINUX-PEER",
      "user": "alice",
      "platform": "linux",
      "role": "peer",
      "lan": "192.0.2.12",
      "tailscale": "",
      "mac": "00:00:00:00:00:03",
      "os": "Linux Mint 22",
      "antigravityRemoteSsh": true,
      "engines": ["agy", "claude", "cursor"]
    }
  }
}
'@

try {
    New-TestRoot -Path $tmpRoot -HostsJson $fixtureHostsJson

    # Spec 3.9: issuing enrollment tokens needs the hub key (~/.ssh/id_ed25519_bridge.pub). Give the server an isolated
    # USERPROFILE with a generated key so the real ~/.ssh is never read or written.
    $tmpProfile = Join-Path $tmpParent 'profile'
    $script:TestKeyDir = Join-Path $tmpParent 'keys'
    New-Item -ItemType Directory -Path (Join-Path $tmpProfile '.ssh'), $script:TestKeyDir -Force | Out-Null
    & ssh-keygen -q -t ed25519 -f (Join-Path (Join-Path $tmpProfile '.ssh') 'id_ed25519_bridge') -N '""' -C 'test-hub-bridge' | Out-Null

    # Spec 3.7: publicKey is required and must be a real OpenSSH key.
    function New-TestPublicKey {
        param([string]$Name)
        $p = Join-Path $script:TestKeyDir $Name
        & ssh-keygen -q -t ed25519 -f $p -N '""' -C "$Name-bridge" | Out-Null
        return ([System.IO.File]::ReadAllText("$p.pub")).Trim()
    }

    # win-peer is already registered: its stored key (state/keys/win-peer.pub) is used by the replace / overwrite tests.
    $winPeerPubKey = New-TestPublicKey -Name 'win-peer'
    New-Item -ItemType Directory -Path (Join-Path (Join-Path $tmpRoot 'state') 'keys') -Force | Out-Null
    [System.IO.File]::WriteAllText((Join-Path (Join-Path (Join-Path $tmpRoot 'state') 'keys') 'win-peer.pub'), $winPeerPubKey + "`n", $utf8NoBom)

    # Empty ssh_config for hub-link.json delivery (spec 5.6): approving a host must never reach a real peer.
    $emptySshConfig = Join-Path $tmpParent 'ssh_config_empty'
    [System.IO.File]::WriteAllText($emptySshConfig, '', $utf8NoBom)

    $testPort = Get-FreeTcpPort -Preferred 18766
    $baseUrl = "http://127.0.0.1:$testPort"
    $script:Server = Start-TestServer -Root $tmpRoot -Port $testPort -ProfileDir $tmpProfile -SshConfig $emptySshConfig
    $script:DashToken = Read-DashToken -Root $tmpRoot

    # Spec 3.9: one enrollment token per bootstrap / enroll (plaintext is returned once).
    function New-TestEnrollToken {
        param([string]$Platform = 'any', [string]$HostId = '', [switch]$Replace)
        $req = @{ platform = $Platform }
        if (-not [string]::IsNullOrEmpty($HostId)) { $req['hostId'] = $HostId }
        if ($Replace) { $req['replace'] = $true }
        $r = Invoke-RawHttp -Method 'POST' -Uri "$baseUrl/api/enroll-tokens" -BodyJson (($req | ConvertTo-Json -Compress))
        if ($r.StatusCode -ne 201) { throw "enroll token issue failed: $($r.StatusCode) $($r.Text)" }
        return ($r.Text | ConvertFrom-Json)
    }

    function Get-EnrollTokenList {
        $r = Invoke-RawHttp -Method 'GET' -Uri "$baseUrl/api/enroll-tokens"
        if ($r.StatusCode -ne 200) { throw "enroll token list failed: $($r.StatusCode) $($r.Text)" }
        return @(($r.Text | ConvertFrom-Json).tokens)
    }

    function Revoke-AllActiveEnrollTokens {
        foreach ($t in (Get-EnrollTokenList)) {
            if (@('active', 'enroll-only') -contains [string]$t.state) {
                $rv = Invoke-RawHttp -Method 'POST' -Uri "$baseUrl/api/enroll-tokens/revoke" -BodyJson ((@{ id = [string]$t.id } | ConvertTo-Json -Compress))
                if ($rv.StatusCode -ne 200) { throw "revoke failed: $($rv.StatusCode) $($rv.Text)" }
            }
        }
    }

    function Set-EnrollTokenTimes {
        # Rewrites expiresAt (download deadline) / enrollExpiresAt of one token in state/enroll-tokens.json. The server
        # reads the store on every request, so no restart is needed.
        param([string]$Id, [string]$ExpiresAt = '', [string]$EnrollExpiresAt = '')
        $p = Join-Path (Join-Path $tmpRoot 'state') 'enroll-tokens.json'
        $obj = [System.IO.File]::ReadAllText($p, $utf8NoBom) | ConvertFrom-Json
        $found = $false
        foreach ($t in @($obj.tokens)) {
            if ([string]$t.id -eq $Id) {
                if (-not [string]::IsNullOrEmpty($ExpiresAt)) { $t.expiresAt = $ExpiresAt }
                if (-not [string]::IsNullOrEmpty($EnrollExpiresAt)) { $t.enrollExpiresAt = $EnrollExpiresAt }
                $found = $true
            }
        }
        if (-not $found) { throw "token id $Id not found in enroll-tokens.json" }
        [System.IO.File]::WriteAllText($p, ($obj | ConvertTo-Json -Depth 6), $utf8NoBom)
    }

    function New-EnrollBody {
        param([string]$Platform = 'windows', [string]$Hostname, [string]$Lan, [string]$PublicKey, [string]$HostId = '')
        $b = [ordered]@{ platform = $Platform; hostname = $Hostname; user = 'alice'; lan = $Lan; os = 'Test OS'; publicKey = $PublicKey }
        if (-not [string]::IsNullOrEmpty($HostId)) { $b['hostId'] = $HostId }
        return ($b | ConvertTo-Json -Compress)
    }

    $pastStamp = (Get-Date).ToUniversalTime().AddMinutes(-5).ToString("yyyy-MM-ddTHH:mm:ssZ")
    $futureStamp = (Get-Date).ToUniversalTime().AddMinutes(50).ToString("yyyy-MM-ddTHH:mm:ssZ")

    # =====================================================================================================
    # B1: hub resolution from role:"hub" (AC-01)
    # =====================================================================================================

    # Test (a): GET /api/health
    Invoke-TestCase -Name 'GET /api/health returns 200 ok=true' -Body {
        $res = Invoke-RawHttp -Method 'GET' -Uri "$baseUrl/api/health"
        Assert-Equal $res.StatusCode 200 'HTTP status'
        $obj = $res.Text | ConvertFrom-Json
        Assert-True ([bool]$obj.ok) 'Expected ok=true'
        Assert-Equal $obj.port $testPort 'Expected matching port'
        Assert-Equal $obj.service 'meshdeck-dashboard' 'Expected renamed service'
    }

    Invoke-TestCase -Name 'B1 Dashboard_HubResolved_FromRoleHub: hub-pc is the hub and lanUrl/tailscaleUrl come from its row' -Body {
        $health = Get-ApiJson (Invoke-RawHttp -Method 'GET' -Uri "$baseUrl/api/health")
        Assert-Equal ([string]$health.lanUrl) "http://192.0.2.10:$testPort/" 'lanUrl from hub-pc lan'
        Assert-Equal ([string]$health.tailscaleUrl) "http://hub-pc:$testPort/" 'tailscaleUrl from hub-pc tailscale'
        $st = Get-ApiJson (Invoke-RawHttp -Method 'GET' -Uri "$baseUrl/api/status")
        Assert-Equal ([string]$st.hub.status) 'ok' 'hub.status'
        Assert-Equal ([string]$st.hub.id) 'hub-pc' 'hub.id'
        Assert-True ([string]$st.hub.fingerprint).StartsWith('SHA256:') 'hub.fingerprint from the isolated hub key'
        Assert-Equal ([string]$st.lanUrl) "http://192.0.2.10:$testPort/" 'status lanUrl'
        $log = [System.IO.File]::ReadAllText((Join-Path (Join-Path $tmpRoot 'state') 'dashboard.log'), $utf8NoBom)
        Assert-True ($log.Contains('hub=ok:hub-pc')) 'startup log shows hub=ok:hub-pc'
        Assert-True (-not $log.Contains("legacy id 'new-pc'")) 'no legacy warning for a role:hub config'
    }

    # Test (b): GET /api/status returns pendingHosts array and omits linuxEnrollCmd
    Invoke-TestCase -Name 'GET /api/status returns pendingHosts array and omits linuxEnrollCmd' -Body {
        $res = Invoke-RawHttp -Method 'GET' -Uri "$baseUrl/api/status"
        Assert-Equal $res.StatusCode 200 'HTTP status'
        $obj = $res.Text | ConvertFrom-Json
        Assert-True ([bool]$obj.ok) 'Expected ok=true'
        Assert-True ([bool]$obj.authorized) 'Expected authorized=true with the management header'
        Assert-True ($null -ne $obj.PSObject.Properties['pendingHosts']) 'pendingHosts property missing'
        Assert-Equal (@($obj.pendingHosts).Count) 0 'Initial pendingHosts should be empty'
        Assert-True ($null -eq $obj.PSObject.Properties['linuxEnrollCmd']) 'linuxEnrollCmd property should be removed'
        # Spec 3.3: token-less setup commands are no longer part of /api/status.
        Assert-True ($null -eq $obj.PSObject.Properties['linuxSetupCmd']) 'linuxSetupCmd property should be removed'
        Assert-True ($null -eq $obj.PSObject.Properties['windowsSetupCmd']) 'windowsSetupCmd property should be removed'
    }

    # =====================================================================================================
    # S1: API security (spec 4.1 - 4.3, AC-16 - AC-19, AC-22)
    # =====================================================================================================

    Invoke-TestCase -Name 'S1 HostHeader_Allowlist: evil Host 421, wrong port 421, loopback / LAN / Tailscale names pass' -Body {
        $evil = Invoke-SocketHttp -Port $testPort -Path '/api/health' -HostHeader "evil.example:$testPort"
        Assert-ApiError $evil 421 'host_not_allowed' 'evil.example Host'
        $evilStatus = Invoke-SocketHttp -Port $testPort -Path '/api/status' -HostHeader "evil.example:$testPort" -Headers @{ 'X-MeshDeck-Token' = $script:DashToken }
        Assert-ApiError $evilStatus 421 'host_not_allowed' 'evil.example Host on /api/status (even with the token)'
        $wrongPort = Invoke-SocketHttp -Port $testPort -Path '/api/health' -HostHeader '127.0.0.1:1'
        Assert-ApiError $wrongPort 421 'host_not_allowed' 'Host with another port'
        $noPort = Invoke-SocketHttp -Port $testPort -Path '/api/health' -HostHeader '127.0.0.1'
        Assert-ApiError $noPort 421 'host_not_allowed' 'Host without port while the server is not on 80'
        foreach ($okHost in @("127.0.0.1:$testPort", "localhost:$testPort", "[::1]:$testPort", "LOCALHOST:$testPort", "192.0.2.10:$testPort", "hub-pc:$testPort")) {
            $r = Invoke-SocketHttp -Port $testPort -Path '/api/health' -HostHeader $okHost
            Assert-Equal $r.StatusCode 200 "Host '$okHost' should be allowed"
        }
    }

    Invoke-TestCase -Name 'S1 Host header missing returns 400 host_required' -Body {
        $r = Invoke-SocketHttp -Port $testPort -Path '/api/health' -NoHost
        Assert-ApiError $r 400 'host_required' 'request without Host'
    }

    Invoke-TestCase -Name 'S1 StateChanging_Origin_ContentType: Origin mismatch / null 403, text/plain 415, CLI request passes' -Body {
        $hdr = @{ 'X-MeshDeck-Token' = $script:DashToken }
        $evilOrigin = Invoke-SocketHttp -Port $testPort -Method 'POST' -Path '/api/refresh-quota' -Body '{}' -Headers (@{ 'X-MeshDeck-Token' = $script:DashToken; 'Origin' = 'http://evil.example' })
        Assert-ApiError $evilOrigin 403 'origin_mismatch' 'Origin http://evil.example'
        $nullOrigin = Invoke-SocketHttp -Port $testPort -Method 'POST' -Path '/api/refresh-quota' -Body '{}' -Headers (@{ 'X-MeshDeck-Token' = $script:DashToken; 'Origin' = 'null' })
        Assert-ApiError $nullOrigin 403 'origin_mismatch' 'Origin null'
        $plain = Invoke-SocketHttp -Port $testPort -Method 'POST' -Path '/api/refresh-quota' -Body '{}' -ContentType 'text/plain' -Headers $hdr
        Assert-ApiError $plain 415 'unsupported_media_type' 'Content-Type text/plain'
        $form = Invoke-SocketHttp -Port $testPort -Method 'POST' -Path '/api/enroll' -Body 'a=b' -ContentType 'application/x-www-form-urlencoded'
        Assert-ApiError $form 415 'unsupported_media_type' 'form post to /api/enroll'
        # Same origin and no Origin (CLI) both reach the handler (probe of an unknown host -> 404 from the handler).
        $sameOrigin = Invoke-SocketHttp -Port $testPort -Method 'POST' -Path '/api/hosts/probe' -Body '{"id":"no-such-host"}' -Headers (@{ 'X-MeshDeck-Token' = $script:DashToken; 'Origin' = "http://127.0.0.1:$testPort" })
        Assert-Equal $sameOrigin.StatusCode 404 'same-origin request reaches the handler'
        $cli = Invoke-SocketHttp -Port $testPort -Method 'POST' -Path '/api/hosts/probe' -Body '{"id":"no-such-host"}' -ContentType 'application/json; charset=utf-8' -Headers $hdr
        Assert-Equal $cli.StatusCode 404 'CLI request (no Origin, JSON with charset) reaches the handler'
    }

    Invoke-TestCase -Name 'S1 known path with another method 405, unknown path 404, removed downloads 404' -Body {
        Assert-ApiError (Invoke-SocketHttp -Port $testPort -Method 'PUT' -Path '/api/status' -Body '{}') 405 'method_not_allowed' 'PUT /api/status'
        Assert-ApiError (Invoke-SocketHttp -Port $testPort -Method 'GET' -Path '/api/enroll') 405 'method_not_allowed' 'GET /api/enroll'
        Assert-ApiError (Invoke-SocketHttp -Port $testPort -Method 'OPTIONS' -Path '/api/messages') 405 'method_not_allowed' 'OPTIONS /api/messages'
        Assert-ApiError (Invoke-SocketHttp -Port $testPort -Method 'DELETE' -Path '/api/runs/20261219-000000-ffff') 405 'method_not_allowed' 'DELETE /api/runs/<id>'
        Assert-Equal (Invoke-SocketHttp -Port $testPort -Method 'GET' -Path '/api/no-such-route').StatusCode 404 'unknown path'
        Assert-Equal (Invoke-SocketHttp -Port $testPort -Method 'POST' -Path '/api/no-such-route' -Body '{}').StatusCode 404 'unknown path (POST)'
        Assert-Equal (Invoke-RawHttp -Method 'GET' -Uri "$baseUrl/download/new-pc.pub").StatusCode 404 '/download/new-pc.pub is removed'
        $hubPub = Invoke-RawHttp -Method 'GET' -Uri "$baseUrl/download/hub.pub" -NoAuth
        Assert-Equal $hubPub.StatusCode 200 '/download/hub.pub without auth'
        Assert-True ($hubPub.Text.StartsWith('ssh-ed25519 ')) 'hub.pub serves the isolated hub key'
    }

    Invoke-TestCase -Name 'S1 Loopback_NoImplicitAuth: loopback without token is 401, ?token= is ignored, X-Bridge-Token is accepted' -Body {
        $r = Invoke-SocketHttp -Port $testPort -Method 'POST' -Path '/api/refresh-quota' -Body '{}'
        Assert-ApiError $r 401 'unauthorized' 'loopback POST without token'
        Assert-ApiError (Invoke-RawHttp -Method 'GET' -Uri "$baseUrl/api/enroll-tokens" -NoAuth) 401 'unauthorized' 'GET /api/enroll-tokens without token'
        Assert-ApiError (Invoke-RawHttp -Method 'GET' -Uri "$baseUrl/api/runs/20261219-000000-ffff?token=$($script:DashToken)" -NoAuth) 401 'unauthorized' '?token= must not authenticate'
        $st = Get-ApiJson (Invoke-RawHttp -Method 'GET' -Uri "$baseUrl/api/status" -NoAuth)
        Assert-True (-not [bool]$st.authorized) 'status without token is not authorized'
        $legacy = Invoke-RawHttp -Method 'GET' -Uri "$baseUrl/api/enroll-tokens" -NoAuth -Headers @{ 'X-Bridge-Token' = $script:DashToken }
        Assert-Equal $legacy.StatusCode 200 'legacy X-Bridge-Token header still authenticates'
        Assert-ApiError (Invoke-RawHttp -Method 'GET' -Uri "$baseUrl/api/enroll-tokens" -Token ('0' * 32)) 401 'unauthorized' 'wrong token'
    }

    Invoke-TestCase -Name 'S1 Status_TokenDisclosure_Conditions: /api/status.token only when all 4 conditions hold' -Body {
        $withToken = @(
            @{ Host = "127.0.0.1:$testPort"; Headers = @{} },
            @{ Host = "localhost:$testPort"; Headers = @{} },
            @{ Host = "[::1]:$testPort"; Headers = @{} },
            @{ Host = "127.0.0.1:$testPort"; Headers = @{ 'Origin' = "http://127.0.0.1:$testPort" } },
            @{ Host = "127.0.0.1:$testPort"; Headers = @{ 'Sec-Fetch-Site' = 'same-origin' } }
        )
        foreach ($c in $withToken) {
            $o = Get-ApiJson (Invoke-SocketHttp -Port $testPort -Path '/api/status' -HostHeader $c.Host -Headers $c.Headers)
            Assert-Equal ([string]$o.token) $script:DashToken "token expected for Host=$($c.Host) headers=$(($c.Headers.Keys) -join ',')"
            Assert-True (-not [bool]$o.authorized) 'first call without the header is not authorized (UI retries once, M-2)'
        }
        $withoutToken = @(
            @{ Host = "192.0.2.10:$testPort"; Headers = @{}; Why = 'Host is the LAN name' },
            @{ Host = "hub-pc:$testPort"; Headers = @{}; Why = 'Host is the Tailscale name' },
            @{ Host = "127.0.0.1:$testPort"; Headers = @{ 'Origin' = 'http://evil.example' }; Why = 'foreign Origin' },
            @{ Host = "127.0.0.1:$testPort"; Headers = @{ 'Origin' = "http://localhost:$testPort" }; Why = 'Origin differs from Host' },
            @{ Host = "127.0.0.1:$testPort"; Headers = @{ 'Sec-Fetch-Site' = 'cross-site' }; Why = 'Sec-Fetch-Site cross-site' },
            @{ Host = "127.0.0.1:$testPort"; Headers = @{ 'Sec-Fetch-Site' = 'same-site' }; Why = 'Sec-Fetch-Site same-site' }
        )
        foreach ($c in $withoutToken) {
            $resp = Invoke-SocketHttp -Port $testPort -Path '/api/status' -HostHeader $c.Host -Headers $c.Headers
            Assert-Equal $resp.StatusCode 200 "status 200 ($($c.Why))"
            $o = Get-ApiJson $resp
            Assert-Equal ([string]$o.token) '' "token must be empty: $($c.Why)"
        }
    }

    # =====================================================================================================
    # Downloads and enrollment (existing regression tests, spec 3)
    # =====================================================================================================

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
        # The empty ssh_config makes the delivery fail: the manual login command is returned once (spec 5.6).
        Assert-True (-not [bool]$obj.msgTokenDelivered) 'delivery fails with the empty ssh_config'
        Assert-True ([string]$obj.manualLoginCommand -match '^pc msg login http://\S+ msg_[A-Za-z0-9_-]{43} --host-id mint-laptop$') "manualLoginCommand for a Linux peer: $($obj.manualLoginCommand)"
        # Only the approved entry leaves the list; the duplicate from test (d) stays (spec 3.7: no replacement).
        Assert-Equal (@($obj.pendingHosts).Count) 1 'only the duplicate entry should remain after approve'
        Assert-Equal (@($obj.pendingHosts)[0].pendingId) $script:duplicatePendingId 'remaining entry is the duplicate'

        # Verify temp hosts.json
        $hostsRaw = [System.IO.File]::ReadAllText((Join-Path (Join-Path $tmpRoot 'config') 'hosts.json'), $utf8NoBom) | ConvertFrom-Json
        $added = $hostsRaw.hosts.PSObject.Properties['mint-laptop']
        Assert-True ($null -ne $added) 'mint-laptop should exist in hosts.json'
        Assert-Equal $added.Value.user 'alice' 'hosts.json user'
        Assert-Equal $added.Value.lan '192.0.2.21' 'hosts.json lan'
        Assert-Equal $added.Value.role 'peer' 'new entry role defaults to peer'
        Assert-True ([bool]$added.Value.antigravityRemoteSsh) 'antigravityRemoteSsh should be true for linux'
        Assert-Equal ([string]$hostsRaw.hosts.'hub-pc'.role) 'hub' 'hub row keeps role:hub'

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

        # Approving onto the hub ID is refused.
        $hubBody = (@{ pendingId = $script:duplicatePendingId; id = 'hub-pc'; overwrite = $true } | ConvertTo-Json -Compress)
        Assert-ApiError (Invoke-RawHttp -Method 'POST' -Uri "$baseUrl/api/pending/approve" -BodyJson $hubBody) 409 'id_is_hub' 'approve onto the hub id'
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

    # Test (g): spec 3.6 (m-13): the zip needs a token or the admin header, is not rebuilt on download,
    # and is rebuilt (when stale) by the bootstrap download that embeds its hash.
    Invoke-TestCase -Name 'GET /download/bridge-setup.zip needs auth, is not rebuilt on download, bootstrap rebuilds when stale, SHA-256 matches' -Body {
        $resNoAuth = Invoke-RawHttp -Method 'GET' -Uri "$baseUrl/download/bridge-setup.zip" -NoAuth
        Assert-Equal $resNoAuth.StatusCode 401 'zip without token or admin header'

        $res1 = Invoke-RawHttp -Method 'GET' -Uri "$baseUrl/download/bridge-setup.zip"
        Assert-Equal $res1.StatusCode 200 'First zip download status (admin header)'
        Assert-True ($res1.Bytes.Length -gt 0) 'Zip bytes non-empty'

        $zipPath = Join-Path (Join-Path (Join-Path $tmpRoot 'state') 'dist') 'meshdeck-setup.zip'
        Assert-True (Test-Path -LiteralPath $zipPath -PathType Leaf) 'meshdeck-setup.zip created'
        # Backdate zip timestamp well before fixture files to simulate stale zip
        $staleTime = (Get-Date).AddDays(-1)
        (Get-Item -LiteralPath $zipPath).LastWriteTime = $staleTime
        $beforeUtc = (Get-Item -LiteralPath $zipPath).LastWriteTimeUtc
        $beforeSha = (Get-FileHash -Algorithm SHA256 -LiteralPath $zipPath).Hash.ToLowerInvariant()

        $tok = New-TestEnrollToken -Platform 'linux'
        $res2 = Invoke-RawHttp -Method 'GET' -Uri "$baseUrl/download/bridge-setup.zip?t=$($tok.token)" -NoAuth
        Assert-Equal $res2.StatusCode 200 'Second zip download status (enroll token)'
        Assert-Equal ((Get-Item -LiteralPath $zipPath).LastWriteTimeUtc) $beforeUtc 'zip download must not rebuild the zip'
        $sha = [System.Security.Cryptography.SHA256]::Create()
        try { $dlSha = ([System.BitConverter]::ToString($sha.ComputeHash($res2.Bytes)) -replace '-', '').ToLowerInvariant() } finally { $sha.Dispose() }
        Assert-Equal $dlSha $beforeSha 'downloaded bytes are the stored zip'

        $res3 = Invoke-RawHttp -Method 'GET' -Uri "$baseUrl/download/setup-linux.sh?t=$($tok.token)" -NoAuth
        Assert-Equal $res3.StatusCode 200 'bootstrap download status'
        $afterUtc = (Get-Item -LiteralPath $zipPath).LastWriteTimeUtc
        Assert-True ($afterUtc -gt $beforeUtc) 'Stale zip should have been rebuilt by the bootstrap download'
        $zipSha = (Get-FileHash -Algorithm SHA256 -LiteralPath $zipPath).Hash.ToLowerInvariant()
        Assert-True ($res3.Text.Contains("ZIP_SHA256='$zipSha'")) 'bootstrap embeds the SHA-256 of the current zip'
        $res4 = Invoke-RawHttp -Method 'GET' -Uri "$baseUrl/download/bridge-setup.zip?t=$($tok.token)" -NoAuth
        $sha2 = [System.Security.Cryptography.SHA256]::Create()
        try { $dlSha2 = ([System.BitConverter]::ToString($sha2.ComputeHash($res4.Bytes)) -replace '-', '').ToLowerInvariant() } finally { $sha2.Dispose() }
        Assert-Equal $dlSha2 $zipSha 'zip downloaded after the bootstrap matches the embedded SHA-256'
    }

    # =====================================================================================================
    # Enrollment tokens (spec 3.1 / 3.2 / 3.9 / 3.10, AC-07 - AC-09, AC-35, AC-39, AC-42)
    # =====================================================================================================

    Invoke-TestCase -Name 'EnrollToken_Format_And_HashedStorage: issue 201, list shows state, no plaintext stored or listed' -Body {
        $tok = New-TestEnrollToken -Platform 'windows'
        Assert-True ([string]$tok.token -cmatch '^enr_[A-Za-z0-9_-]{43}$') "token format: $($tok.token)"
        Assert-True ([string]$tok.hubFingerprint).StartsWith('SHA256:') 'hubFingerprint returned'
        Assert-True ($null -ne $tok.commands) 'bootstrap commands returned'
        $listResp = Invoke-RawHttp -Method 'GET' -Uri "$baseUrl/api/enroll-tokens"
        Assert-Equal $listResp.StatusCode 200 'list status'
        Assert-True (-not $listResp.Text.Contains('enr_')) 'list must not contain token plaintext'
        Assert-True (-not $listResp.Text.Contains('sha256')) 'list must not contain token hashes'
        $entry = @((Get-ApiJson $listResp).tokens | Where-Object { [string]$_.id -eq [string]$tok.id })
        Assert-Equal $entry.Count 1 'issued token is listed'
        Assert-Equal ([string]$entry[0].state) 'active' 'new token state'
        $store = [System.IO.File]::ReadAllText((Join-Path (Join-Path $tmpRoot 'state') 'enroll-tokens.json'), $utf8NoBom)
        Assert-True (-not $store.Contains('enr_')) 'state/enroll-tokens.json must not contain plaintext tokens'
        Assert-ApiError (Invoke-RawHttp -Method 'POST' -Uri "$baseUrl/api/enroll-tokens" -BodyJson '{"platform":"mac"}') 400 'invalid_platform' 'unknown platform'
        Assert-ApiError (Invoke-RawHttp -Method 'POST' -Uri "$baseUrl/api/enroll-tokens" -BodyJson '{"platform":"any","hostId":"hub-pc"}') 409 'id_is_hub' 'reserving the hub id'
    }

    Invoke-TestCase -Name 'EnrollToken_RevokeAndLimit: 10 active tokens, 11th is 429, revoke frees a slot, revoked 403, unknown id 404' -Body {
        Revoke-AllActiveEnrollTokens
        $issued = @()
        for ($i = 1; $i -le 10; $i++) {
            $issued += (New-TestEnrollToken -Platform 'any')
        }
        $eleventh = Invoke-RawHttp -Method 'POST' -Uri "$baseUrl/api/enroll-tokens" -BodyJson '{"platform":"any"}'
        Assert-ApiError $eleventh 429 'too_many_tokens' '11th active token'
        $rv = Invoke-RawHttp -Method 'POST' -Uri "$baseUrl/api/enroll-tokens/revoke" -BodyJson ((@{ id = [string]$issued[0].id } | ConvertTo-Json -Compress))
        Assert-Equal $rv.StatusCode 200 'revoke status'
        $again = Invoke-RawHttp -Method 'POST' -Uri "$baseUrl/api/enroll-tokens" -BodyJson '{"platform":"any"}'
        Assert-Equal $again.StatusCode 201 'issue after a revoke frees a slot'
        $revokedState = @((Get-EnrollTokenList) | Where-Object { [string]$_.id -eq [string]$issued[0].id })[0].state
        Assert-Equal ([string]$revokedState) 'revoked' 'listed state after revoke'
        Assert-ApiError (Invoke-RawHttp -Method 'GET' -Uri "$baseUrl/download/setup-windows.ps1?t=$($issued[0].token)" -NoAuth) 403 'token_revoked' 'download with a revoked token'
        $body = New-EnrollBody -Hostname 'REVOKED-PC' -Lan '192.0.2.40' -PublicKey (New-TestPublicKey -Name 'revoked-pc')
        Assert-ApiError (Invoke-RawHttp -Method 'POST' -Uri "$baseUrl/api/enroll" -BodyJson $body -NoAuth -Headers @{ 'X-MeshDeck-Enroll-Token' = $issued[0].token }) 403 'token_revoked' 'enroll with a revoked token'
        Assert-ApiError (Invoke-RawHttp -Method 'POST' -Uri "$baseUrl/api/enroll-tokens/revoke" -BodyJson '{"id":"deadbeef"}') 404 'token_not_found' 'revoke of an unknown id'
        Revoke-AllActiveEnrollTokens
    }

    Invoke-TestCase -Name 'EnrollToken_StateMatrix: enroll-only (download 403, enroll 201), expired 403, used 403, invalid 401' -Body {
        # enroll-only: past the 30-minute download deadline, still within the 60-minute enroll deadline.
        $tEo = New-TestEnrollToken -Platform 'windows'
        Set-EnrollTokenTimes -Id ([string]$tEo.id) -ExpiresAt $pastStamp -EnrollExpiresAt $futureStamp
        $eoState = @((Get-EnrollTokenList) | Where-Object { [string]$_.id -eq [string]$tEo.id })[0].state
        Assert-Equal ([string]$eoState) 'enroll-only' 'listed state enroll-only'
        Assert-ApiError (Invoke-RawHttp -Method 'GET' -Uri "$baseUrl/download/setup-windows.ps1?t=$($tEo.token)" -NoAuth) 403 'token_expired' 'enroll-only token: bootstrap download'
        Assert-ApiError (Invoke-RawHttp -Method 'GET' -Uri "$baseUrl/download/bridge-setup.zip?t=$($tEo.token)" -NoAuth) 403 'token_expired' 'enroll-only token: zip download'
        $eoBody = New-EnrollBody -Hostname 'ENROLL-ONLY-PC' -Lan '192.0.2.41' -PublicKey (New-TestPublicKey -Name 'enroll-only-pc')
        $eoEnroll = Invoke-RawHttp -Method 'POST' -Uri "$baseUrl/api/enroll" -BodyJson $eoBody -NoAuth -Headers @{ 'X-MeshDeck-Enroll-Token' = $tEo.token }
        Assert-Equal $eoEnroll.StatusCode 201 'enroll-only token can still enroll'
        $eoPending = [string](Get-ApiJson $eoEnroll).pendingId
        $usedState = @((Get-EnrollTokenList) | Where-Object { [string]$_.id -eq [string]$tEo.id })[0].state
        Assert-Equal ([string]$usedState) 'used' 'state after a successful enroll'
        Assert-ApiError (Invoke-RawHttp -Method 'POST' -Uri "$baseUrl/api/enroll" -BodyJson $eoBody -NoAuth -Headers @{ 'X-MeshDeck-Enroll-Token' = $tEo.token }) 403 'token_used' 'second enroll with the same token'
        Assert-ApiError (Invoke-RawHttp -Method 'GET' -Uri "$baseUrl/download/setup-windows.ps1?t=$($tEo.token)" -NoAuth) 403 'token_used' 'download with a used token'

        # expired: past the enroll deadline as well.
        $tEx = New-TestEnrollToken -Platform 'windows'
        Set-EnrollTokenTimes -Id ([string]$tEx.id) -ExpiresAt $pastStamp -EnrollExpiresAt $pastStamp
        $exBody = New-EnrollBody -Hostname 'EXPIRED-PC' -Lan '192.0.2.42' -PublicKey (New-TestPublicKey -Name 'expired-pc')
        Assert-ApiError (Invoke-RawHttp -Method 'POST' -Uri "$baseUrl/api/enroll" -BodyJson $exBody -NoAuth -Headers @{ 'X-MeshDeck-Enroll-Token' = $tEx.token }) 403 'token_expired' 'enroll with an expired token'
        Assert-ApiError (Invoke-RawHttp -Method 'GET' -Uri "$baseUrl/download/setup-windows.ps1?t=$($tEx.token)" -NoAuth) 403 'token_expired' 'download with an expired token'
        Assert-ApiError (Invoke-RawHttp -Method 'GET' -Uri "$baseUrl/download/setup-windows.ps1?t=enr_$('A' * 43)" -NoAuth) 401 'token_invalid' 'well-formed but unknown token'
        Assert-ApiError (Invoke-RawHttp -Method 'POST' -Uri "$baseUrl/api/enroll" -BodyJson $exBody -NoAuth -Headers @{ 'X-MeshDeck-Enroll-Token' = 'not-a-token' }) 401 'token_invalid' 'malformed token'

        # Platform mismatch: a linux token cannot fetch the Windows bootstrap.
        $tLin = New-TestEnrollToken -Platform 'linux'
        Assert-ApiError (Invoke-RawHttp -Method 'GET' -Uri "$baseUrl/download/setup-windows.ps1?t=$($tLin.token)" -NoAuth) 403 'platform_mismatch' 'linux token on the Windows bootstrap'

        # Clean up: the enroll-only enrollment is dismissed, remaining tokens revoked.
        [void](Invoke-RawHttp -Method 'POST' -Uri "$baseUrl/api/pending/dismiss" -BodyJson ((@{ pendingId = $eoPending } | ConvertTo-Json -Compress)))
        Revoke-AllActiveEnrollTokens
    }

    Invoke-TestCase -Name 'Enroll body over 16 KiB is 413 payload_too_large and does not consume the token' -Body {
        $tok = New-TestEnrollToken -Platform 'windows'
        $big = (@{ platform = 'windows'; hostname = 'BIG-PC'; user = 'alice'; lan = '192.0.2.43'; os = ('x' * 17000); publicKey = 'ssh-ed25519 AAAA' } | ConvertTo-Json -Compress)
        Assert-ApiError (Invoke-RawHttp -Method 'POST' -Uri "$baseUrl/api/enroll" -BodyJson $big -NoAuth -Headers @{ 'X-MeshDeck-Enroll-Token' = $tok.token }) 413 'payload_too_large' 'enroll body over 16 KiB'
        $state = @((Get-EnrollTokenList) | Where-Object { [string]$_.id -eq [string]$tok.id })[0].state
        Assert-Equal ([string]$state) 'active' 'token stays active after a 413'
        Revoke-AllActiveEnrollTokens
    }

    Invoke-TestCase -Name 'Replace_And_Approve_Overwrite: replace token for win-peer, update enrollment, approve 409 without overwrite / 200 with merge' -Body {
        Assert-ApiError (Invoke-RawHttp -Method 'POST' -Uri "$baseUrl/api/enroll-tokens" -BodyJson '{"platform":"windows","hostId":"win-peer"}') 409 'host_exists' 'reserving an existing id without replace'
        Assert-ApiError (Invoke-RawHttp -Method 'POST' -Uri "$baseUrl/api/enroll-tokens" -BodyJson '{"platform":"windows","hostId":"ghost-peer","replace":true}') 400 'invalid_host_id' 'replace for an unknown id'
        $tok = New-TestEnrollToken -Platform 'windows' -HostId 'win-peer' -Replace
        Assert-True ([bool]$tok.replace) 'issued token has replace=true'
        Assert-Equal ([string]$tok.hostId) 'win-peer' 'issued token reserves win-peer'
        $keyPath = Join-Path (Join-Path (Join-Path $tmpRoot 'state') 'keys') 'win-peer.pub'
        $keyStampBefore = (Get-Item -LiteralPath $keyPath).LastWriteTimeUtc

        # Same key as the registered win-peer: allowed with replace (no duplicate_key), becomes an update entry.
        $body = New-EnrollBody -Hostname 'WIN-PEER' -Lan '192.0.2.31' -PublicKey $winPeerPubKey
        $enr = Invoke-RawHttp -Method 'POST' -Uri "$baseUrl/api/enroll" -BodyJson $body -NoAuth -Headers @{ 'X-MeshDeck-Enroll-Token' = $tok.token }
        Assert-Equal $enr.StatusCode 201 "replace enrollment status ($($enr.Text))"
        $enrObj = Get-ApiJson $enr
        Assert-Equal ([string]$enrObj.suggestedId) 'win-peer' 'suggestedId is the reserved id'
        $pendingEntry = @((Get-ApiJson (Invoke-RawHttp -Method 'GET' -Uri "$baseUrl/api/status")).pendingHosts | Where-Object { [string]$_.pendingId -eq [string]$enrObj.pendingId })[0]
        Assert-Equal ([string]$pendingEntry.updateOf) 'win-peer' 'pending entry is an update of win-peer'

        $approveNo = Invoke-RawHttp -Method 'POST' -Uri "$baseUrl/api/pending/approve" -BodyJson ((@{ pendingId = [string]$enrObj.pendingId; id = 'win-peer' } | ConvertTo-Json -Compress))
        Assert-ApiError $approveNo 409 'host_exists' 'approve onto win-peer without overwrite'
        Assert-Equal ((Get-Item -LiteralPath $keyPath).LastWriteTimeUtc) $keyStampBefore 'state/keys/win-peer.pub untouched by the 409'
        $hostsBefore = [System.IO.File]::ReadAllText((Join-Path (Join-Path $tmpRoot 'config') 'hosts.json'), $utf8NoBom) | ConvertFrom-Json
        Assert-Equal ([string]$hostsBefore.hosts.'win-peer'.lan) '192.0.2.11' 'hosts.json unchanged by the 409'

        $approveYes = Invoke-RawHttp -Method 'POST' -Uri "$baseUrl/api/pending/approve" -BodyJson ((@{ pendingId = [string]$enrObj.pendingId; id = 'win-peer'; overwrite = $true } | ConvertTo-Json -Compress)) -TimeoutMs 45000
        Assert-Equal $approveYes.StatusCode 200 "approve with overwrite ($($approveYes.Text))"
        $ay = Get-ApiJson $approveYes
        Assert-True ([string]$ay.manualLoginCommand -match ' -HostId win-peer$') "manualLoginCommand for a Windows peer: $($ay.manualLoginCommand)"
        $hostsAfter = [System.IO.File]::ReadAllText((Join-Path (Join-Path $tmpRoot 'config') 'hosts.json'), $utf8NoBom) | ConvertFrom-Json
        $wp = $hostsAfter.hosts.'win-peer'
        Assert-Equal ([string]$wp.lan) '192.0.2.31' 'lan updated by the merge'
        Assert-Equal ([string]$wp.role) 'peer' 'role kept'
        Assert-Equal ([string]$wp.bridgePath) 'C:\Users\alice\meshdeck' 'bridgePath kept (spec 1.5 merge)'
        Assert-Equal ((@($wp.aliases)) -join ',') 'wp' 'aliases kept (spec 1.5 merge)'
        Assert-Equal ([string]$wp.mac) '00-00-00-00-00-02' 'mac kept when the enrollment has none'
        Revoke-AllActiveEnrollTokens
    }

    # =====================================================================================================
    # Host operations (existing regression tests, fixture hub-pc)
    # =====================================================================================================

    # Test (h): POST /api/hosts/probe validates response shape for hub-pc and 404 for unknown host
    Invoke-TestCase -Name 'POST /api/hosts/probe returns probe shape for hub-pc and 404 for unknown' -Body {
        $probeBody = (@{ id = 'hub-pc' } | ConvertTo-Json -Compress)
        $res = Invoke-RawHttp -Method 'POST' -Uri "$baseUrl/api/hosts/probe" -BodyJson $probeBody -TimeoutMs 30000
        Assert-Equal $res.StatusCode 200 'Probe status for hub-pc'
        $obj = $res.Text | ConvertFrom-Json
        Assert-True ([bool]$obj.ok) 'Expected ok=true'
        Assert-Equal $obj.id 'hub-pc' 'Expected id=hub-pc'
        Assert-True ($null -ne $obj.PSObject.Properties['lan']) 'lan property missing'
        Assert-Equal $obj.lan.address '192.0.2.10' 'lan.address should match hosts.json'
        Assert-True ($null -ne $obj.lan.PSObject.Properties['reachable']) 'lan.reachable missing'
        Assert-True ($null -ne $obj.lan.PSObject.Properties['ms']) 'lan.ms missing'
        Assert-True ($null -ne $obj.PSObject.Properties['tailscale']) 'tailscale property missing'
        Assert-Equal $obj.tailscale.address 'hub-pc' 'tailscale.address should match hosts.json'
        Assert-True ($null -ne $obj.PSObject.Properties['reachable']) 'reachable property missing'
        Assert-True (@('lan', 'tailscale', 'none') -contains [string]$obj.bestTransport) 'bestTransport must be lan, tailscale, or none'

        $unknownBody = (@{ id = 'no-such-host' } | ConvertTo-Json -Compress)
        $res404 = Invoke-RawHttp -Method 'POST' -Uri "$baseUrl/api/hosts/probe" -BodyJson $unknownBody
        Assert-Equal $res404.StatusCode 404 'Unknown host should return 404'
    }

    # Test (i): POST /api/hosts/wake returns 400 when host has no MAC
    Invoke-TestCase -Name 'POST /api/hosts/wake returns 400 when host has no MAC' -Body {
        $wakeBody = (@{ id = 'hub-pc' } | ConvertTo-Json -Compress)
        $res = Invoke-RawHttp -Method 'POST' -Uri "$baseUrl/api/hosts/wake" -BodyJson $wakeBody
        Assert-Equal $res.StatusCode 400 'Host without MAC should return 400'
        $obj = $res.Text | ConvertFrom-Json
        Assert-True (-not [bool]$obj.ok) 'Expected ok=false'
        Assert-True (([string]$obj.error).Contains('mac')) 'Error should mention mac'
    }

    # Test (j): POST /api/hosts/ide returns 400 when target is Windows host
    Invoke-TestCase -Name 'POST /api/hosts/ide returns 400 for Windows host hub-pc' -Body {
        $ideBody = (@{ id = 'hub-pc' } | ConvertTo-Json -Compress)
        $res = Invoke-RawHttp -Method 'POST' -Uri "$baseUrl/api/hosts/ide" -BodyJson $ideBody
        Assert-Equal $res.StatusCode 400 'Windows host should return 400 for IDE Remote SSH'
        $obj = $res.Text | ConvertFrom-Json
        Assert-True (-not [bool]$obj.ok) 'Expected ok=false'
        Assert-True (([string]$obj.error).Contains('Linux')) 'Error should mention Linux'
    }

    # Test (j2): POST /api/hosts/ssh validates auth, id, unknown host, and local/hub host
    Invoke-TestCase -Name 'POST /api/hosts/ssh validates 401 without token, 400 invalid id, 404 unknown host, and 400 hub host' -Body {
        $badIdBody = (@{ id = 'bad id!' } | ConvertTo-Json -Compress)
        $rBad = Invoke-RawHttp -Method 'POST' -Uri "$baseUrl/api/hosts/ssh" -BodyJson $badIdBody
        Assert-Equal $rBad.StatusCode 400 'Invalid host id should return 400'
        $objBad = $rBad.Text | ConvertFrom-Json
        Assert-True (-not [bool]$objBad.ok) 'Expected ok=false for invalid id'

        $unknownBody = (@{ id = 'no-such-host' } | ConvertTo-Json -Compress)
        $r404 = Invoke-RawHttp -Method 'POST' -Uri "$baseUrl/api/hosts/ssh" -BodyJson $unknownBody
        Assert-Equal $r404.StatusCode 404 'Unknown host should return 404'

        $localBody = (@{ id = 'hub-pc' } | ConvertTo-Json -Compress)
        $rLocal = Invoke-RawHttp -Method 'POST' -Uri "$baseUrl/api/hosts/ssh" -BodyJson $localBody
        Assert-Equal $rLocal.StatusCode 400 'Local/hub host should return 400'
        $objLocal = $rLocal.Text | ConvertFrom-Json
        Assert-True (-not [bool]$objLocal.ok) 'Expected ok=false for local/hub host'

        Assert-ApiError (Invoke-RawHttp -Method 'POST' -Uri "$baseUrl/api/hosts/ssh" -BodyJson $localBody -NoAuth) 401 'unauthorized' 'loopback without token'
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
            host = 'hub-pc'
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
        Assert-Equal $obj.request.host 'hub-pc' 'request.host matches'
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

        Assert-ApiError (Invoke-RawHttp -Method 'POST' -Uri "$baseUrl/api/hosts/rustdesk-password/setup" -BodyJson $unknownBody -NoAuth) 401 'unauthorized' 'loopback without token'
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

        $hubBody = (@{ id = 'hub-pc' } | ConvertTo-Json -Compress)
        $r404Unset = Invoke-RawHttp -Method 'POST' -Uri "$baseUrl/api/hosts/rustdesk-password/reveal" -BodyJson $hubBody
        Assert-Equal $r404Unset.StatusCode 404 'Unconfigured host password should return 404'
        $objUnset = $r404Unset.Text | ConvertFrom-Json
        Assert-True (-not [bool]$objUnset.ok) 'Expected ok=false for unconfigured host'

        Assert-ApiError (Invoke-RawHttp -Method 'POST' -Uri "$baseUrl/api/hosts/rustdesk-password/reveal" -BodyJson $hubBody -NoAuth) 401 'unauthorized' 'loopback without token'

        # Register temporary password in isolated temp state and verify 200 reveal, then clean up
        $rdPwFile = Join-Path (Join-Path $tmpRoot 'state') 'rustdesk-passwords.json'
        $testPw = 'TestRevealPw1234567890AB'
        $testUpd = '2026-12-19T06:00:00Z'
        $pwPayload = (@{
            version = 1
            passwords = @{
                'hub-pc' = @{
                    password = $testPw
                    updatedAt = $testUpd
                    provisioned = $true
                }
            }
        } | ConvertTo-Json -Depth 5)
        try {
            [System.IO.File]::WriteAllText($rdPwFile, $pwPayload, $utf8NoBom)
            $r200 = Invoke-RawHttp -Method 'POST' -Uri "$baseUrl/api/hosts/rustdesk-password/reveal" -BodyJson $hubBody
            Assert-Equal $r200.StatusCode 200 'Configured host password reveal should return 200'
            $obj200 = $r200.Text | ConvertFrom-Json
            Assert-True ([bool]$obj200.ok) 'Expected ok=true'
            Assert-Equal $obj200.id 'hub-pc' 'Expected id=hub-pc'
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

        $localBody = (@{ id = 'hub-pc' } | ConvertTo-Json -Compress)
        $rLocal = Invoke-RawHttp -Method 'POST' -Uri "$baseUrl/api/hosts/gui" -BodyJson $localBody
        Assert-Equal $rLocal.StatusCode 400 'Hub/local host (hub-pc) should return 400'
        $objLocal = $rLocal.Text | ConvertFrom-Json
        Assert-True (-not [bool]$objLocal.ok) 'Expected ok=false for hub/local host'

        Assert-ApiError (Invoke-RawHttp -Method 'POST' -Uri "$baseUrl/api/hosts/gui" -BodyJson $localBody -NoAuth) 401 'unauthorized' 'loopback without token'
    }

    Invoke-TestCase -Name 'HostsRemove: the hub cannot be removed (409 cannot_remove_hub), unknown host 404' -Body {
        Assert-ApiError (Invoke-RawHttp -Method 'POST' -Uri "$baseUrl/api/hosts/remove" -BodyJson '{"id":"hub-pc"}') 409 'cannot_remove_hub' 'remove hub-pc'
        Assert-Equal (Invoke-RawHttp -Method 'POST' -Uri "$baseUrl/api/hosts/remove" -BodyJson '{"id":"no-such-host"}').StatusCode 404 'remove unknown host'
    }

    # Test (p): Static checks for RustDesk permanent password support in setup scripts and hidden UI management
    Invoke-TestCase -Name 'Install-Bridge.ps1 and install-bridge.sh include RustDesk password support, and index.html only offers password copy' -Body {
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
        Assert-True (-not $indexRaw.Contains('/api/hosts/rustdesk-password/setup')) 'index.html must not expose the password setup endpoint'
        Assert-True ($indexRaw.Contains('/api/hosts/rustdesk-password/reveal')) 'index.html copies the password through the reveal endpoint'
    }

    # =====================================================================================================
    # Non-local requests (spec 4.2-4 / 4.4, AC-18, AC-21)
    # =====================================================================================================

    $lanAddr = Get-LanTestAddress
    Invoke-TestCase -Name 'NonLocal: status hides the token, management APIs 401 without token, reveal / gui / ssh are local-only (403)' -Body {
        $lanReachable = $false
        if (-not [string]::IsNullOrWhiteSpace($lanAddr)) {
            try {
                $probe = Invoke-RawHttp -Method 'GET' -Uri "http://${lanAddr}:$testPort/api/health" -NoAuth -TimeoutMs 5000
                $lanReachable = ($probe.StatusCode -eq 200)
            } catch { $lanReachable = $false }
        }
        if ($lanReachable) {
            Write-Output "  [INFO] non-local requests are sent from $lanAddr (this PC's LAN address)"
            $lanBase = "http://${lanAddr}:$testPort"
            $st = Get-ApiJson (Invoke-RawHttp -Method 'GET' -Uri "$lanBase/api/status" -NoAuth)
            Assert-Equal ([string]$st.token) '' 'status.token is empty for a non-loopback client'
            Assert-True (-not [bool]$st.isLocal) 'isLocal=false'
            Assert-True (-not [bool]$st.authorized) 'authorized=false without the header'
            $hubBody = (@{ id = 'hub-pc' } | ConvertTo-Json -Compress)
            foreach ($p in @('/api/hosts/ssh', '/api/hosts/gui', '/api/hosts/rustdesk-password/reveal', '/api/hosts/rustdesk-password/setup', '/api/refresh-quota', '/api/hosts/add')) {
                Assert-ApiError (Invoke-RawHttp -Method 'POST' -Uri "$lanBase$p" -BodyJson $hubBody -NoAuth) 401 'unauthorized' "non-local POST $p without token"
            }
            Assert-ApiError (Invoke-RawHttp -Method 'GET' -Uri "$lanBase/api/enroll-tokens" -NoAuth) 401 'unauthorized' 'non-local GET /api/enroll-tokens without token'
            Assert-ApiError (Invoke-RawHttp -Method 'POST' -Uri "$lanBase/api/hosts/rustdesk-password/reveal" -BodyJson $hubBody) 403 'local_only' 'non-local reveal with the token'
            Assert-Equal (Invoke-RawHttp -Method 'POST' -Uri "$lanBase/api/hosts/gui" -BodyJson $hubBody).StatusCode 403 'non-local gui with the token'
            Assert-Equal (Invoke-RawHttp -Method 'POST' -Uri "$lanBase/api/hosts/ssh" -BodyJson $hubBody).StatusCode 403 'non-local ssh with the token'
            $stAuth = Get-ApiJson (Invoke-RawHttp -Method 'GET' -Uri "$lanBase/api/status")
            Assert-True ([bool]$stAuth.authorized) 'non-local status with the header is authorized'
            Assert-Equal ([string]$stAuth.token) '' 'non-local status never discloses the token'
        }
        else {
            # No private IPv4 on this PC (or it cannot be reached): check the server code instead.
            Write-Output "  [INFO] no reachable private IPv4 address on this PC; checking the server code for the non-local guards"
            $serverRaw = [System.IO.File]::ReadAllText($script:ServerScript, $utf8NoBom)
            Assert-True (-not $serverRaw.Contains('if (Test-IsLocalhost $RemoteIp) { return $true }')) 'Test-Authorized must not authorize loopback implicitly'
            Assert-True ($serverRaw.Contains('-Code "local_only"')) 'reveal must return local_only for non-local clients'
            foreach ($p in @('/api/hosts/ssh', '/api/hosts/gui', '/api/hosts/rustdesk-password/reveal', '/api/hosts/rustdesk-password/setup')) {
                Assert-True ($serverRaw.Contains("Unauthorized POST $p")) "server.ps1 must enforce 401 on $p"
                Assert-True ($serverRaw.Contains("Rejected non-local POST $p")) "server.ps1 must reject non-local $p"
            }
        }
    }

    # =====================================================================================================
    # Messages (spec 5.3 / 5.4 / 5.6, AC-25 - AC-27, AC-29, AC-41)
    # =====================================================================================================

    $script:WinPeerMsgToken = ''
    Invoke-TestCase -Name 'MsgToken issue: hub id 400 id_is_hub, unknown 404, delivery failure returns manualLoginCommand once' -Body {
        Assert-ApiError (Invoke-RawHttp -Method 'POST' -Uri "$baseUrl/api/hosts/msg-token" -BodyJson '{"id":"hub-pc"}') 400 'id_is_hub' 'msg-token for the hub'
        Assert-Equal (Invoke-RawHttp -Method 'POST' -Uri "$baseUrl/api/hosts/msg-token" -BodyJson '{"id":"no-such-host"}').StatusCode 404 'msg-token for an unknown host'
        Assert-Equal (Invoke-RawHttp -Method 'POST' -Uri "$baseUrl/api/hosts/msg-token" -BodyJson '{"id":"win-peer"}' -NoAuth).StatusCode 401 'msg-token without the management token'
        $r = Invoke-RawHttp -Method 'POST' -Uri "$baseUrl/api/hosts/msg-token" -BodyJson '{"id":"win-peer"}' -TimeoutMs 45000
        Assert-Equal $r.StatusCode 200 "msg-token status ($($r.Text))"
        $o = Get-ApiJson $r
        Assert-True ([bool]$o.ok) 'ok=true'
        Assert-True (-not [bool]$o.msgTokenDelivered) 'delivery fails with the empty ssh_config'
        $m = [regex]::Match([string]$o.manualLoginCommand, '^pc msg login (http://\S+) (msg_[A-Za-z0-9_-]{43}) -HostId win-peer$')
        Assert-True $m.Success "manualLoginCommand format: $($o.manualLoginCommand)"
        $script:WinPeerMsgToken = $m.Groups[2].Value
        $store = [System.IO.File]::ReadAllText((Join-Path (Join-Path $tmpRoot 'state') 'msg-tokens.json'), $utf8NoBom)
        Assert-True (-not $store.Contains('msg_')) 'msg-tokens.json stores hashes only'
        Assert-True ($store.Contains('win-peer')) 'msg-tokens.json has an entry for win-peer'
        $rl = Get-ApiJson (Invoke-RawHttp -Method 'POST' -Uri "$baseUrl/api/hosts/msg-token" -BodyJson '{"id":"linux-peer"}' -TimeoutMs 45000)
        Assert-True ([string]$rl.manualLoginCommand -match ' --host-id linux-peer$') "Linux peer gets --host-id: $($rl.manualLoginCommand)"
    }

    Invoke-TestCase -Name 'Messages: admin and message tokens both post/read; from is bound to the message token (no spoofing)' -Body {
        Assert-True (-not [string]::IsNullOrEmpty($script:WinPeerMsgToken)) 'message token from the previous test'
        $a = Invoke-RawHttp -Method 'POST' -Uri "$baseUrl/api/messages" -BodyJson '{"to":"win-peer","kind":"question","text":"admin hello","meta":{"runId":"r1"}}'
        Assert-Equal $a.StatusCode 201 "admin post ($($a.Text))"
        $am = (Get-ApiJson $a).message
        Assert-Equal ([string]$am.from) 'hub-pc' 'admin post without from defaults to the hub id'
        Assert-Equal ([string]$am.meta.runId) 'r1' 'meta round-trips'
        $seqA = [long]$am.seq

        $spoof = Invoke-RawHttp -Method 'POST' -Uri "$baseUrl/api/messages" -Token $script:WinPeerMsgToken -BodyJson '{"to":"hub-pc","from":"linux-peer","text":"spoofed?"}'
        Assert-Equal $spoof.StatusCode 201 "msg-token post ($($spoof.Text))"
        $sm = (Get-ApiJson $spoof).message
        Assert-Equal ([string]$sm.from) 'win-peer' 'from is the token owner, not the body value'
        Assert-Equal ([long]$sm.seq) ($seqA + 1) 'seq increments by 1'

        $adminFrom = Invoke-RawHttp -Method 'POST' -Uri "$baseUrl/api/messages" -BodyJson '{"to":"all","from":"linux-peer","text":"as linux"}'
        Assert-Equal ([string](Get-ApiJson $adminFrom).message.from) 'linux-peer' 'admin may set an existing from'
        Assert-ApiError (Invoke-RawHttp -Method 'POST' -Uri "$baseUrl/api/messages" -BodyJson '{"to":"all","from":"ghost","text":"x"}') 400 'invalid_from' 'admin from must exist in hosts.json'
        $other = Invoke-RawHttp -Method 'POST' -Uri "$baseUrl/api/messages" -BodyJson '{"to":"linux-peer","text":"for linux only"}'
        Assert-Equal $other.StatusCode 201 'message to linux-peer'

        $peerView = Get-ApiJson (Invoke-RawHttp -Method 'GET' -Uri "$baseUrl/api/messages?since=0" -Token $script:WinPeerMsgToken)
        $texts = @($peerView.messages | ForEach-Object { [string]$_.text })
        Assert-True ($texts -contains 'admin hello') 'peer sees messages to itself'
        Assert-True ($texts -contains 'spoofed?') 'peer sees its own messages'
        Assert-True ($texts -contains 'as linux') 'peer sees messages to all'
        Assert-True (-not ($texts -contains 'for linux only')) 'peer does not see other peers conversations'
        Assert-True ($null -eq @($peerView.messages)[0].PSObject.Properties['senderIp']) 'senderIp hidden from message tokens'
        $adminView = Get-ApiJson (Invoke-RawHttp -Method 'GET' -Uri "$baseUrl/api/messages?since=0")
        Assert-True (@($adminView.messages | ForEach-Object { [string]$_.text }) -contains 'for linux only') 'admin sees everything'
        Assert-True ($null -ne @($adminView.messages)[0].PSObject.Properties['senderIp']) 'senderIp shown to the admin'
        Assert-Equal ([long]$adminView.lastSeq) ([long](@($adminView.messages)[-1].seq)) 'lastSeq is the newest seq'
    }

    Invoke-TestCase -Name 'Messages: other conversations 403 forbidden_recipient; msg_ token is 401 on every other API' -Body {
        Assert-ApiError (Invoke-RawHttp -Method 'GET' -Uri "$baseUrl/api/messages?to=linux-peer" -Token $script:WinPeerMsgToken) 403 'forbidden_recipient' 'msg token reading linux-peer'
        Assert-Equal (Invoke-RawHttp -Method 'GET' -Uri "$baseUrl/api/messages?to=win-peer" -Token $script:WinPeerMsgToken).StatusCode 200 'own id allowed'
        Assert-Equal (Invoke-RawHttp -Method 'GET' -Uri "$baseUrl/api/messages?to=all" -Token $script:WinPeerMsgToken).StatusCode 200 'all allowed'
        Assert-ApiError (Invoke-RawHttp -Method 'POST' -Uri "$baseUrl/api/runs/start" -Token $script:WinPeerMsgToken -BodyJson '{}') 401 'unauthorized' 'msg token on /api/runs/start'
        Assert-ApiError (Invoke-RawHttp -Method 'GET' -Uri "$baseUrl/api/enroll-tokens" -Token $script:WinPeerMsgToken) 401 'unauthorized' 'msg token on GET /api/enroll-tokens'
        Assert-ApiError (Invoke-RawHttp -Method 'POST' -Uri "$baseUrl/api/hosts/msg-token" -Token $script:WinPeerMsgToken -BodyJson '{"id":"win-peer"}') 401 'unauthorized' 'msg token on /api/hosts/msg-token'
        Assert-ApiError (Invoke-RawHttp -Method 'GET' -Uri "$baseUrl/api/runs/20261219-043000-abcd" -Token $script:WinPeerMsgToken) 401 'unauthorized' 'msg token on GET /api/runs/<id>'
        $st = Get-ApiJson (Invoke-RawHttp -Method 'GET' -Uri "$baseUrl/api/status" -Token $script:WinPeerMsgToken)
        Assert-True (-not [bool]$st.authorized) 'msg token does not authorize /api/status'
        Assert-ApiError (Invoke-RawHttp -Method 'GET' -Uri "$baseUrl/api/messages" -Token ('msg_' + ('A' * 43))) 401 'token_invalid' 'unknown msg token'
        Assert-ApiError (Invoke-RawHttp -Method 'GET' -Uri "$baseUrl/api/messages" -NoAuth) 401 'unauthorized' 'messages without any token'
    }

    Invoke-TestCase -Name 'Messages_Validation: text empty / over 16 KiB 400, body over 32 KiB 413, bad kind / to / meta 400' -Body {
        Assert-ApiError (Invoke-RawHttp -Method 'POST' -Uri "$baseUrl/api/messages" -BodyJson '{"to":"hub-pc","text":""}') 400 'invalid_text' 'empty text'
        $over16 = '{"to":"hub-pc","text":"' + ('a' * 16385) + '"}'
        Assert-ApiError (Invoke-RawHttp -Method 'POST' -Uri "$baseUrl/api/messages" -BodyJson $over16) 400 'invalid_text' 'text over 16 KiB'
        $exact16 = '{"to":"hub-pc","text":"' + ('a' * 16384) + '"}'
        Assert-Equal (Invoke-RawHttp -Method 'POST' -Uri "$baseUrl/api/messages" -BodyJson $exact16).StatusCode 201 'text of exactly 16 KiB is accepted'
        $over32 = '{"to":"hub-pc","text":"' + ('a' * 33000) + '"}'
        Assert-ApiError (Invoke-RawHttp -Method 'POST' -Uri "$baseUrl/api/messages" -BodyJson $over32) 413 'payload_too_large' 'body over 32 KiB'
        Assert-ApiError (Invoke-RawHttp -Method 'POST' -Uri "$baseUrl/api/messages" -BodyJson '{"to":"hub-pc","kind":"shout","text":"x"}') 400 'invalid_kind' 'unknown kind'
        Assert-ApiError (Invoke-RawHttp -Method 'POST' -Uri "$baseUrl/api/messages" -BodyJson '{"to":"ghost","text":"x"}') 400 'invalid_to' 'unknown to'
        Assert-ApiError (Invoke-RawHttp -Method 'POST' -Uri "$baseUrl/api/messages" -BodyJson '{"text":"x"}') 400 'invalid_to' 'missing to'
        Assert-ApiError (Invoke-RawHttp -Method 'POST' -Uri "$baseUrl/api/messages" -BodyJson '{"to":"hub-pc","text":"x","meta":[1,2]}') 400 'invalid_meta' 'meta array'
        Assert-ApiError (Invoke-RawHttp -Method 'POST' -Uri "$baseUrl/api/messages" -BodyJson '{"to":"hub-pc","text":"x","meta":{"a":{"b":{"c":{"d":{"e":{"f":1}}}}}}}') 400 'invalid_meta' 'meta depth 6'
        Assert-Equal (Invoke-RawHttp -Method 'POST' -Uri "$baseUrl/api/messages" -BodyJson '{"to":"hub-pc","text":"x","meta":{"a":{"b":{"c":{"d":{"e":1}}}}}}').StatusCode 201 'meta depth 5 accepted'
        $bigMeta = '{"to":"hub-pc","text":"x","meta":{"k":"' + ('m' * 4200) + '"}}'
        Assert-ApiError (Invoke-RawHttp -Method 'POST' -Uri "$baseUrl/api/messages" -BodyJson $bigMeta) 400 'invalid_meta' 'meta over 4 KiB'
        Assert-ApiError (Invoke-RawHttp -Method 'GET' -Uri "$baseUrl/api/messages?since=-1") 400 'invalid_since' 'negative since'
    }

    Invoke-TestCase -Name 'Messages_LongLastLine_Restart: a >64 KiB last line without trailing newline keeps seq monotonic after restart' -Body {
        # '<>&' is escaped as \u003c etc. by Windows PowerShell 5.1, so 15000 characters become a ~90 KB line.
        $longText = '<>&' * 5000
        $resp = Invoke-RawHttp -Method 'POST' -Uri "$baseUrl/api/messages" -BodyJson ('{"to":"hub-pc","text":"' + $longText + '"}')
        Assert-Equal $resp.StatusCode 201 "long message post ($($resp.StatusCode))"
        $lastSeq = [long](Get-ApiJson $resp).message.seq
        $msgFile = Join-Path (Join-Path $tmpRoot 'state') 'messages.jsonl'
        $bytes = [System.IO.File]::ReadAllBytes($msgFile)
        $lines = @(([System.Text.Encoding]::UTF8.GetString($bytes)) -split "`n" | Where-Object { $_.Length -gt 0 })
        Assert-True ($lines[-1].Length -gt 65536) "last line is longer than 64 KiB ($($lines[-1].Length))"
        # Simulate a write that stopped before the newline.
        Assert-Equal $bytes[$bytes.Length - 1] ([byte]10) 'file ends with a newline before the edit'
        $trimmed = New-Object byte[] ($bytes.Length - 1)
        [System.Array]::Copy($bytes, $trimmed, $bytes.Length - 1)

        Stop-TestServer -Server $script:Server
        $script:Server = $null
        [System.IO.File]::WriteAllBytes($msgFile, $trimmed)
        $script:Server = Start-TestServer -Root $tmpRoot -Port $testPort -ProfileDir $tmpProfile -SshConfig $emptySshConfig
        $script:DashToken = Read-DashToken -Root $tmpRoot

        $next = Invoke-RawHttp -Method 'POST' -Uri "$baseUrl/api/messages" -BodyJson '{"to":"hub-pc","text":"after restart"}'
        Assert-Equal $next.StatusCode 201 'post after restart'
        Assert-Equal ([long](Get-ApiJson $next).message.seq) ($lastSeq + 1) 'seq continues after restart'
        $after = [System.IO.File]::ReadAllText($msgFile, $utf8NoBom)
        $allLines = @($after -split "`n" | Where-Object { $_.Length -gt 0 })
        $prev = [long]0
        foreach ($ln in $allLines) {
            $o = $ln | ConvertFrom-Json
            Assert-True ([long]$o.seq -gt $prev) "seq strictly increasing (line seq=$($o.seq) after $prev)"
            $prev = [long]$o.seq
        }
        $view = Get-ApiJson (Invoke-RawHttp -Method 'GET' -Uri "$baseUrl/api/messages?since=$($lastSeq - 1)")
        Assert-Equal ([string]@($view.messages)[0].text) $longText 'long message text intact after restart'
        # The message token survives the restart (hashes are on disk).
        Assert-Equal (Invoke-RawHttp -Method 'GET' -Uri "$baseUrl/api/messages" -Token $script:WinPeerMsgToken).StatusCode 200 'message token still valid after restart'
    }

    Invoke-TestCase -Name 'HostsRemove_RevokesMsgTokenAndKey: removing win-peer drops its message token (401) and state/keys/win-peer.pub' -Body {
        $keyPath = Join-Path (Join-Path (Join-Path $tmpRoot 'state') 'keys') 'win-peer.pub'
        Assert-True (Test-Path -LiteralPath $keyPath -PathType Leaf) 'win-peer key exists before remove'
        $r = Invoke-RawHttp -Method 'POST' -Uri "$baseUrl/api/hosts/remove" -BodyJson '{"id":"win-peer"}' -TimeoutMs 30000
        Assert-Equal $r.StatusCode 200 "remove status ($($r.Text))"
        Assert-True ([bool](Get-ApiJson $r).msgTokenRevoked) 'msgTokenRevoked=true'
        Assert-ApiError (Invoke-RawHttp -Method 'GET' -Uri "$baseUrl/api/messages" -Token $script:WinPeerMsgToken) 401 'token_invalid' 'message token after remove'
        Assert-True (-not (Test-Path -LiteralPath $keyPath)) 'state/keys/win-peer.pub removed'
        $store = [System.IO.File]::ReadAllText((Join-Path (Join-Path $tmpRoot 'state') 'msg-tokens.json'), $utf8NoBom) | ConvertFrom-Json
        Assert-True ($null -eq $store.hosts.PSObject.Properties['win-peer']) 'msg-tokens.json has no win-peer entry'
        Assert-True ($null -ne $store.hosts.PSObject.Properties['linux-peer']) 'other hosts keep their tokens'
    }

    # =====================================================================================================
    # H2 legacy hub (role-less new-pc) on a second, separate server
    # =====================================================================================================

    Invoke-TestCase -Name 'B1 H2 legacy: role-less new-pc is the hub with status legacy and a startup warning' -Body {
        $legacyRoot = Join-Path $tmpParent 'legacy-root'
        $legacyHosts = @'
{
  "hosts": {
    "new-pc": { "hostname": "LEGACY-HUB", "user": "alice", "platform": "windows", "lan": "192.0.2.50", "tailscale": "legacy-hub", "mac": "" },
    "win-peer": { "hostname": "WIN-PEER", "user": "alice", "platform": "windows", "role": "peer", "lan": "192.0.2.11", "tailscale": "win-peer", "mac": "" }
  }
}
'@
        New-TestRoot -Path $legacyRoot -HostsJson $legacyHosts
        $legacyPort = Get-FreeTcpPort -Preferred ($testPort + 1)
        $script:LegacyServer = Start-TestServer -Root $legacyRoot -Port $legacyPort -ProfileDir $tmpProfile -SshConfig $emptySshConfig
        $legacyToken = Read-DashToken -Root $legacyRoot
        $legacyBase = "http://127.0.0.1:$legacyPort"
        $st = Get-ApiJson (Invoke-RawHttp -Method 'GET' -Uri "$legacyBase/api/status" -Token $legacyToken)
        Assert-Equal ([string]$st.hub.status) 'legacy' 'hub.status'
        Assert-Equal ([string]$st.hub.id) 'new-pc' 'hub.id'
        Assert-Equal ([string]$st.lanUrl) "http://192.0.2.50:$legacyPort/" 'lanUrl from the legacy hub row'
        $log = [System.IO.File]::ReadAllText((Join-Path (Join-Path $legacyRoot 'state') 'dashboard.log'), $utf8NoBom)
        Assert-True ($log.Contains("WARN: hub resolved by legacy id 'new-pc'")) 'startup log has the H2 legacy warning'
        Assert-Equal (Invoke-SocketHttp -Port $legacyPort -Path '/api/health' -HostHeader "192.0.2.50:$legacyPort").StatusCode 200 'legacy hub LAN name is an allowed Host'
        Stop-TestServer -Server $script:LegacyServer
        $script:LegacyServer = $null
    }
}
finally {
    Stop-TestServer -Server $script:Server
    Stop-TestServer -Server $script:LegacyServer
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
