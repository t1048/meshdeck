Set-StrictMode -Version Latest

function Get-BridgeRoot {
    return (Split-Path -Parent $PSScriptRoot)
}

function Get-BridgeHosts {
    param(
        [string]$Path
    )
    if ([string]::IsNullOrWhiteSpace($Path)) {
        $configDir = Join-Path (Get-BridgeRoot) 'config'
        $Path = Join-Path $configDir 'hosts.json'
    }
    if (-not (Test-Path -LiteralPath $Path)) {
        throw "hosts.json not found: $Path"
    }
    $raw = [System.IO.File]::ReadAllText($Path, [System.Text.Encoding]::UTF8)
    return ($raw | ConvertFrom-Json)
}

function Get-ObjectPropertyValue {
    param(
        [object]$Object,
        [string[]]$Names,
        [object]$Default = $null
    )
    if ($null -eq $Object) {
        return $Default
    }
    if ($Object -is [System.Collections.IDictionary]) {
        foreach ($name in $Names) {
            foreach ($key in $Object.Keys) {
                if ([string]::Equals([string]$key, $name, [System.StringComparison]::OrdinalIgnoreCase)) {
                    $val = $Object[$key]
                    if ($null -ne $val) { return $val }
                }
            }
        }
        return $Default
    }
    $props = $Object.PSObject.Properties
    foreach ($name in $Names) {
        foreach ($prop in $props) {
            if ([string]::Equals($prop.Name, $name, [System.StringComparison]::OrdinalIgnoreCase)) {
                if ($null -ne $prop.Value) { return $prop.Value }
            }
        }
    }
    return $Default
}

$script:WarnedUnknownRoles = @{}

function ConvertTo-NormalizedRole {
    # Spec 1.1: role is trimmed and lower-cased; valid values are 'hub' and 'peer'.
    # Missing/empty -> 'peer'. Unknown values -> 'peer' with a single warning per host/value.
    param(
        [object]$RoleValue,
        [string]$HostKey = ''
    )
    if ($null -eq $RoleValue) { return 'peer' }
    $role = ([string]$RoleValue).Trim().ToLowerInvariant()
    if ([string]::IsNullOrWhiteSpace($role)) { return 'peer' }
    if ($role -eq 'hub' -or $role -eq 'peer') { return $role }
    $warnKey = "$HostKey|$role"
    if (-not $script:WarnedUnknownRoles.ContainsKey($warnKey)) {
        $script:WarnedUnknownRoles[$warnKey] = $true
        # M-5 / spec 1.3 H2: warnings go to stderr so -Json stdout stays parseable.
        [Console]::Error.WriteLine(("WARNING: hosts.json: unknown role '{0}' for host '{1}'; treating as 'peer' (valid: hub, peer)" -f ([string]$RoleValue).Trim(), $HostKey))
    }
    return 'peer'
}

function Get-NormalizedHosts {
    param(
        [object]$Hosts
    )
    if ($null -eq $Hosts) {
        return @()
    }
    $container = Get-ObjectPropertyValue -Object $Hosts -Names @('hosts') -Default $null
    if ($null -eq $container) {
        $container = $Hosts
    }

    $skipKeys = @('schemaVersion', 'version', 'defaults', 'shared', 'notes', 'comment', '_comment')
    $entries = @()
    $pairs = @()

    if ($container -is [System.Collections.IDictionary]) {
        foreach ($k in $container.Keys) {
            $pairs += [PSCustomObject]@{ Key = [string]$k; Value = $container[$k] }
        }
    }
    else {
        foreach ($p in $container.PSObject.Properties) {
            $pairs += [PSCustomObject]@{ Key = [string]$p.Name; Value = $p.Value }
        }
    }

    foreach ($pair in $pairs) {
        $key = $pair.Key
        $val = $pair.Value
        if ($skipKeys -contains $key) { continue }
        if ($null -eq $val -or ($val -is [string]) -or ($val -is [int]) -or ($val -is [bool])) { continue }

        $lan = [string](Get-ObjectPropertyValue -Object $val -Names @('lan', 'lanIp', 'lan_ip', 'ip', 'address') -Default '')
        $tsHost = [string](Get-ObjectPropertyValue -Object $val -Names @('tailscaleHost', 'tailscale_host', 'tailscale', 'tsHost', 'ts_host', 'magicDns') -Default '')
        $tsIp = [string](Get-ObjectPropertyValue -Object $val -Names @('tailscaleIp', 'tailscale_ip', 'tsIp', 'ts_ip') -Default '')
        $tsAlias = [string](Get-ObjectPropertyValue -Object $val -Names @('tailscaleAlias', 'tsAlias', 'ts_alias') -Default '')
        if ([string]::IsNullOrWhiteSpace($tsAlias)) {
            $tsAlias = "$key-ts"
        }
        $hostname = [string](Get-ObjectPropertyValue -Object $val -Names @('hostname', 'host', 'computerName', 'name') -Default $key)
        $user = [string](Get-ObjectPropertyValue -Object $val -Names @('user', 'username', 'sshUser') -Default '')
        $mac = [string](Get-ObjectPropertyValue -Object $val -Names @('mac', 'macAddress', 'mac_address') -Default '')
        $portRaw = Get-ObjectPropertyValue -Object $val -Names @('sshPort', 'port') -Default 22
        $sshPort = 22
        if ($null -ne $portRaw -and "$portRaw" -match '^\d+$') {
            $sshPort = [int]$portRaw
        }
        $broadcast = [string](Get-ObjectPropertyValue -Object $val -Names @('subnetBroadcast', 'broadcast') -Default '')
        $bridgePath = [string](Get-ObjectPropertyValue -Object $val -Names @('bridgePath', 'bridge_path') -Default '')
        $repoPath = [string](Get-ObjectPropertyValue -Object $val -Names @('repoPath', 'repo_path') -Default '')
        $aliasesRaw = Get-ObjectPropertyValue -Object $val -Names @('aliases') -Default $null
        $aliases = @()
        if ($null -ne $aliasesRaw) {
            foreach ($a in @($aliasesRaw)) {
                if (-not [string]::IsNullOrWhiteSpace([string]$a)) {
                    $aliases += [string]$a
                }
            }
        }
        $platformRaw = [string](Get-ObjectPropertyValue -Object $val -Names @('platform') -Default '')
        $platform = $platformRaw.Trim().ToLowerInvariant()
        if ([string]::IsNullOrWhiteSpace($platform) -or ($platform -ne 'windows' -and $platform -ne 'linux')) {
            $platform = 'windows'
        }
        $role = ConvertTo-NormalizedRole -RoleValue (Get-ObjectPropertyValue -Object $val -Names @('role') -Default $null) -HostKey $key
        $agRemoteRaw = Get-ObjectPropertyValue -Object $val -Names @('antigravityRemoteSsh', 'antigravity_remote_ssh') -Default $null
        $agRemote = ($platform -eq 'linux')
        if ($null -ne $agRemoteRaw) {
            if ($agRemoteRaw -is [bool]) {
                $agRemote = $agRemoteRaw
            }
            elseif ($agRemoteRaw -is [string]) {
                $agRemoteLow = $agRemoteRaw.Trim().ToLowerInvariant()
                if ($agRemoteLow -eq 'true' -or $agRemoteLow -eq '1' -or $agRemoteLow -eq 'yes') { $agRemote = $true }
                elseif ($agRemoteLow -eq 'false' -or $agRemoteLow -eq '0' -or $agRemoteLow -eq 'no') { $agRemote = $false }
            }
            else {
                $agRemote = [bool]$agRemoteRaw
            }
        }

        $entries += [PSCustomObject]@{
            Name                 = $key
            Hostname             = $hostname
            User                 = $user
            LanIp                = $lan
            TailscaleHost        = $tsHost
            TailscaleIp          = $tsIp
            TailscaleAlias       = $tsAlias
            SshPort              = $sshPort
            Mac                  = $mac
            SubnetBroadcast      = $broadcast
            BridgePath           = $bridgePath
            RepoPath             = $repoPath
            Aliases              = $aliases
            Platform             = $platform
            Role                 = $role
            AntigravityRemoteSsh = $agRemote
            Raw                  = $val
        }
    }
    return $entries
}

function New-HubHostResult {
    param(
        [string]$Status,
        [object]$Hub = $null,
        [string[]]$Candidates = @(),
        [string]$Message = ''
    )
    $hubId = ''
    if ($null -ne $Hub) { $hubId = [string]$Hub.Name }
    return [PSCustomObject]@{
        Status     = $Status
        Hub        = $Hub
        HubId      = $hubId
        Candidates = [string[]]@($Candidates)
        Message    = $Message
    }
}

function Get-HubHost {
    # Spec 1.2 / 1.3 (H1-H10). Returns Status ok|legacy|none|ambiguous.
    [CmdletBinding()]
    param(
        [object]$Config = $null,
        [switch]$Strict
    )
    $notConfiguredMsg = 'hub not configured (set "role":"hub" in config/hosts.json)'
    $entries = @()
    try {
        if ($null -eq $Config) {
            $Config = Get-BridgeHosts
        }
        $entries = @(Get-NormalizedHosts -Hosts $Config)
    }
    catch {
        # H9: hosts.json missing or invalid JSON
        if ($Strict) { throw }
        return (New-HubHostResult -Status 'none' -Message ("$notConfiguredMsg; hosts.json could not be read: " + $_.Exception.Message))
    }

    $hubs = @($entries | Where-Object { $_.Role -eq 'hub' })
    if ($hubs.Count -eq 1) {
        # H1 / H6 / H7
        return (New-HubHostResult -Status 'ok' -Hub $hubs[0] -Message ("hub is '{0}'" -f $hubs[0].Name))
    }
    if ($hubs.Count -gt 1) {
        # H5
        $ids = [string[]]@($hubs | ForEach-Object { [string]$_.Name })
        $msg = 'multiple hosts have "role":"hub" in config/hosts.json: ' + ($ids -join ', ')
        if ($Strict) { throw $msg }
        return (New-HubHostResult -Status 'ambiguous' -Candidates $ids -Message $msg)
    }

    $legacyEntry = $null
    foreach ($e in $entries) {
        # MIGRATION(legacy-hub-id): look up the legacy hub id (see the role-less branch below).
        if ([string]::Equals([string]$e.Name, 'new-pc', [System.StringComparison]::Ordinal)) {
            $legacyEntry = $e
            break
        }
    }
    if ($null -ne $legacyEntry) {
        $rawRole = Get-ObjectPropertyValue -Object $legacyEntry.Raw -Names @('role') -Default $null
        if ($null -eq $rawRole -or [string]::IsNullOrWhiteSpace([string]$rawRole)) {
            # MIGRATION(legacy-hub-id): treat role-less 'new-pc' as the hub. Remove once hosts.json has role:"hub".
            return (New-HubHostResult -Status 'legacy' -Hub $legacyEntry -Message "hub resolved by legacy id 'new-pc'; add `"role`":`"hub`"")
        }
    }

    # H3 / H4 / H10
    if ($Strict) { throw $notConfiguredMsg }
    return (New-HubHostResult -Status 'none' -Message $notConfiguredMsg)
}

function Get-HubDashboardPort {
    # Spec 1.2: Hub.Raw.dashboardPort (integer 1..65535), otherwise 8766.
    param(
        [object]$Hub
    )
    $defaultPort = 8766
    if ($null -eq $Hub) { return $defaultPort }
    $raw = Get-ObjectPropertyValue -Object $Hub -Names @('Raw') -Default $null
    if ($null -eq $raw) { $raw = $Hub }
    $val = Get-ObjectPropertyValue -Object $raw -Names @('dashboardPort') -Default $null
    if ($null -eq $val -or $val -is [bool]) { return $defaultPort }
    $s = ([string]$val).Trim()
    if ($s -match '^\d{1,5}$') {
        $n = [int]$s
        if ($n -ge 1 -and $n -le 65535) { return $n }
    }
    return $defaultPort
}

function Read-JsonFileOrNull {
    param(
        [string]$Path
    )
    if ([string]::IsNullOrWhiteSpace($Path) -or -not (Test-Path -LiteralPath $Path -PathType Leaf)) {
        return $null
    }
    try {
        $raw = [System.IO.File]::ReadAllText($Path, [System.Text.Encoding]::UTF8)
        if ([string]::IsNullOrWhiteSpace($raw)) { return $null }
        return ($raw | ConvertFrom-Json)
    }
    catch {
        return $null
    }
}

function Resolve-SelfHostId {
    # Spec 2.2: explicit -> state/hub-link.json -> state/self.json -> hosts.json hostname match -> ''
    param(
        [string]$Explicit = '',
        [string]$BridgeRoot = '',
        [object]$Config = $null
    )
    if (-not [string]::IsNullOrWhiteSpace($Explicit)) {
        return $Explicit.Trim()
    }
    if ([string]::IsNullOrWhiteSpace($BridgeRoot)) {
        $BridgeRoot = Get-BridgeRoot
    }
    $stateDir = Join-Path $BridgeRoot 'state'
    foreach ($fileName in @('hub-link.json', 'self.json')) {
        $obj = Read-JsonFileOrNull -Path (Join-Path $stateDir $fileName)
        if ($null -eq $obj) { continue }
        $id = [string](Get-ObjectPropertyValue -Object $obj -Names @('hostId') -Default '')
        if (-not [string]::IsNullOrWhiteSpace($id)) {
            return $id.Trim()
        }
    }
    $comp = $env:COMPUTERNAME
    if ([string]::IsNullOrWhiteSpace($comp)) { return '' }
    if ($null -eq $Config) {
        $Config = Read-JsonFileOrNull -Path (Join-Path (Join-Path $BridgeRoot 'config') 'hosts.json')
    }
    if ($null -eq $Config) { return '' }
    try {
        $entries = @(Get-NormalizedHosts -Hosts $Config)
    }
    catch {
        return ''
    }
    foreach ($e in $entries) {
        if ([string]::Equals([string]$e.Hostname, $comp, [System.StringComparison]::OrdinalIgnoreCase)) {
            return [string]$e.Name
        }
    }
    return ''
}

function Test-IsSelfHost {
    # Spec 2.2: Name equals SelfHostId (when non-empty) or Hostname equals this computer name (case-insensitive).
    param(
        [Parameter(Mandatory = $true)]
        [object]$HostEntry,
        [string]$SelfHostId = ''
    )
    $name = [string](Get-ObjectPropertyValue -Object $HostEntry -Names @('Name') -Default '')
    $hostname = [string](Get-ObjectPropertyValue -Object $HostEntry -Names @('Hostname') -Default '')
    if (-not [string]::IsNullOrWhiteSpace($SelfHostId) -and -not [string]::IsNullOrWhiteSpace($name)) {
        if ([string]::Equals($name, $SelfHostId.Trim(), [System.StringComparison]::OrdinalIgnoreCase)) {
            return $true
        }
    }
    $comp = $env:COMPUTERNAME
    if (-not [string]::IsNullOrWhiteSpace($comp) -and -not [string]::IsNullOrWhiteSpace($hostname)) {
        if ([string]::Equals($hostname, $comp, [System.StringComparison]::OrdinalIgnoreCase)) {
            return $true
        }
    }
    return $false
}

function ConvertTo-HostId {
    # Spec 2.3: lower -> [^a-z0-9-] to '-' -> squeeze '-' -> trim '-' -> cut 32 -> trim trailing '-'
    # -> shorter than 2 chars: 'host-' + 6 random lower-case hex chars.
    param(
        [Parameter(Mandatory = $true)]
        [AllowEmptyString()]
        [string]$Hostname
    )
    $s = $Hostname.ToLowerInvariant()
    $s = $s -replace '[^a-z0-9-]', '-'
    $s = $s -replace '-{2,}', '-'
    $s = $s.Trim('-')
    if ($s.Length -gt 32) { $s = $s.Substring(0, 32) }
    $s = $s.TrimEnd('-')
    if ($s.Length -lt 2) {
        $bytes = New-Object byte[] 3
        $rng = [System.Security.Cryptography.RandomNumberGenerator]::Create()
        try { $rng.GetBytes($bytes) } finally { $rng.Dispose() }
        $s = 'host-' + ([System.BitConverter]::ToString($bytes) -replace '-', '').ToLowerInvariant()
    }
    return $s
}

$script:WarnedLegacyHubEndpoint = $false

function ConvertTo-HubBaseUrl {
    param(
        [string]$Address,
        [int]$Port
    )
    $a = ([string]$Address).Trim()
    if ($a.Contains(':') -and -not $a.StartsWith('[')) {
        $a = "[$a]"
    }
    return ('http://{0}:{1}' -f $a, $Port)
}

function New-HubEndpointResult {
    param(
        [string]$BaseUrl = '',
        [string]$Token = '',
        [string]$TokenKind = '',
        [string]$HubId = '',
        [string]$SelfId = '',
        [string]$Source = '',
        [int]$ExitCode = 0,
        [string]$ErrorMessage = ''
    )
    return [PSCustomObject]@{
        BaseUrl   = $BaseUrl
        Token     = $Token
        TokenKind = $TokenKind
        HubId     = $HubId
        SelfId    = $SelfId
        Source    = $Source
        ExitCode  = $ExitCode
        Error     = $ErrorMessage
    }
}

function Get-HubEndpoint {
    # Spec 5.6: resolve the hub URL and token for `pc msg`.
    #   1. env MESHDECK_HUB_URL + MESHDECK_MSG_TOKEN            -> Source 'env'
    #   2. this host is the hub -> http://127.0.0.1:<port> + dashboard/token.txt (admin) -> 'hub-local'
    #   3. state/hub-link.json: hubLan -> hubTailscale (first open TCP port), msgToken -> 'hub-link'
    #   4. config/hosts.json hub entry: address only, no token  -> ExitCode 4 ('hosts')
    #   5. nothing reachable / hub not configured                -> ExitCode 3
    # Returns BaseUrl, Token, TokenKind ('admin'|'msg'), HubId, SelfId, Source; plus ExitCode (0 = ok,
    # 3 = not configured / unreachable, 4 = no token) and Error (message when ExitCode -ne 0).
    [CmdletBinding()]
    param(
        [string]$BridgeRoot = '',
        [object]$Config = $null,
        [string]$SelfHostId = '',
        [int]$ProbeTimeoutMs = 1200,
        [scriptblock]$ProbeScript = $null
    )
    if ([string]::IsNullOrWhiteSpace($BridgeRoot)) {
        $BridgeRoot = Get-BridgeRoot
    }
    if ($null -eq $Config) {
        $Config = Read-JsonFileOrNull -Path (Join-Path (Join-Path $BridgeRoot 'config') 'hosts.json')
    }
    $selfId = Resolve-SelfHostId -Explicit $SelfHostId -BridgeRoot $BridgeRoot -Config $Config

    $hubInfo = $null
    if ($null -ne $Config) {
        $hubInfo = Get-HubHost -Config $Config
    }
    else {
        $hubInfo = New-HubHostResult -Status 'none' -Message 'hub not configured (set "role":"hub" in config/hosts.json); hosts.json could not be read'
    }
    $hubOk = ($hubInfo.Status -eq 'ok' -or $hubInfo.Status -eq 'legacy')
    if ($hubInfo.Status -eq 'legacy' -and -not $script:WarnedLegacyHubEndpoint) {
        $script:WarnedLegacyHubEndpoint = $true
        # M-5 / spec 1.3 H2: stderr, never stdout (powershell -File maps Write-Warning to stdout).
        [Console]::Error.WriteLine('WARNING: ' + [string]$hubInfo.Message)
    }

    $linkPath = Join-Path (Join-Path $BridgeRoot 'state') 'hub-link.json'
    $link = Read-JsonFileOrNull -Path $linkPath
    $linkHubId = ''
    if ($null -ne $link) {
        $linkHubId = ([string](Get-ObjectPropertyValue -Object $link -Names @('hubId') -Default '')).Trim()
    }
    $hubId = ''
    if ($hubOk) { $hubId = [string]$hubInfo.HubId }
    if ([string]::IsNullOrWhiteSpace($hubId)) { $hubId = $linkHubId }

    # 1. environment
    $envUrl = [string]$env:MESHDECK_HUB_URL
    $envToken = [string]$env:MESHDECK_MSG_TOKEN
    if (-not [string]::IsNullOrWhiteSpace($envUrl) -and -not [string]::IsNullOrWhiteSpace($envToken)) {
        $tok = $envToken.Trim()
        $kind = 'admin'
        if ($tok.StartsWith('msg_')) { $kind = 'msg' }
        return (New-HubEndpointResult -BaseUrl ($envUrl.Trim().TrimEnd('/')) -Token $tok -TokenKind $kind -HubId $hubId -SelfId $selfId -Source 'env')
    }

    # 2. this host is the hub
    if ($hubOk -and -not [string]::IsNullOrWhiteSpace($selfId) -and
        [string]::Equals($selfId, [string]$hubInfo.HubId, [System.StringComparison]::OrdinalIgnoreCase)) {
        $port = Get-HubDashboardPort -Hub $hubInfo.Hub
        $baseUrl = ConvertTo-HubBaseUrl -Address '127.0.0.1' -Port $port
        $tokenPath = Join-Path (Join-Path $BridgeRoot 'dashboard') 'token.txt'
        $adminToken = ''
        if (Test-Path -LiteralPath $tokenPath -PathType Leaf) {
            try { $adminToken = ([System.IO.File]::ReadAllText($tokenPath, [System.Text.Encoding]::UTF8)).Trim() } catch { $adminToken = '' }
        }
        if ([string]::IsNullOrWhiteSpace($adminToken)) {
            return (New-HubEndpointResult -BaseUrl $baseUrl -TokenKind 'admin' -HubId $hubId -SelfId $selfId -Source 'hub-local' -ExitCode 3 -ErrorMessage ("admin token not found: $tokenPath (start the dashboard on this hub first)"))
        }
        return (New-HubEndpointResult -BaseUrl $baseUrl -Token $adminToken -TokenKind 'admin' -HubId $hubId -SelfId $selfId -Source 'hub-local')
    }

    # 3. state/hub-link.json
    if ($null -ne $link) {
        $port = 0
        $portRaw = Get-ObjectPropertyValue -Object $link -Names @('dashboardPort') -Default $null
        if ($null -ne $portRaw -and -not ($portRaw -is [bool]) -and ([string]$portRaw).Trim() -match '^\d{1,5}$') {
            $port = [int](([string]$portRaw).Trim())
        }
        if ($port -lt 1 -or $port -gt 65535) {
            $port = 8766
            if ($hubOk) { $port = Get-HubDashboardPort -Hub $hubInfo.Hub }
        }
        $linkToken = ([string](Get-ObjectPropertyValue -Object $link -Names @('msgToken') -Default '')).Trim()
        $addrs = @()
        foreach ($name in @('hubLan', 'hubTailscale')) {
            $a = ([string](Get-ObjectPropertyValue -Object $link -Names @($name) -Default '')).Trim()
            if (-not [string]::IsNullOrWhiteSpace($a) -and $addrs -notcontains $a) { $addrs += $a }
        }
        if ([string]::IsNullOrWhiteSpace($linkToken)) {
            $firstUrl = ''
            if ($addrs.Count -gt 0) { $firstUrl = ConvertTo-HubBaseUrl -Address $addrs[0] -Port $port }
            return (New-HubEndpointResult -BaseUrl $firstUrl -HubId $hubId -SelfId $selfId -Source 'hub-link' -ExitCode 4 -ErrorMessage ("no msgToken in $linkPath; run 'pc msg login <hubUrl> <msgToken>' or reissue the message token on the hub"))
        }
        foreach ($a in $addrs) {
            if (Invoke-HostProbe -Address $a -Port $port -TimeoutMs $ProbeTimeoutMs -ProbeScript $ProbeScript) {
                return (New-HubEndpointResult -BaseUrl (ConvertTo-HubBaseUrl -Address $a -Port $port) -Token $linkToken -TokenKind 'msg' -HubId $hubId -SelfId $selfId -Source 'hub-link')
            }
        }
        $tried = ($addrs | ForEach-Object { "${_}:$port" }) -join ', '
        if ([string]::IsNullOrWhiteSpace($tried)) { $tried = '(no hubLan/hubTailscale in hub-link.json)' }
        return (New-HubEndpointResult -HubId $hubId -SelfId $selfId -Source 'hub-link' -ExitCode 3 -ErrorMessage ("hub unreachable: $tried"))
    }

    # 4. config/hosts.json (no token available)
    if (-not $hubOk) {
        $msg = [string]$hubInfo.Message
        if ([string]::IsNullOrWhiteSpace($msg)) { $msg = 'hub not configured (set "role":"hub" in config/hosts.json)' }
        return (New-HubEndpointResult -SelfId $selfId -ExitCode 3 -ErrorMessage $msg)
    }
    $hub = $hubInfo.Hub
    $port = Get-HubDashboardPort -Hub $hub
    $addrs = @()
    foreach ($a in @([string]$hub.LanIp, [string]$hub.TailscaleHost, [string]$hub.TailscaleIp)) {
        $t = ([string]$a).Trim()
        if (-not [string]::IsNullOrWhiteSpace($t) -and $addrs -notcontains $t) { $addrs += $t }
    }
    foreach ($a in $addrs) {
        if (Invoke-HostProbe -Address $a -Port $port -TimeoutMs $ProbeTimeoutMs -ProbeScript $ProbeScript) {
            $url = ConvertTo-HubBaseUrl -Address $a -Port $port
            return (New-HubEndpointResult -BaseUrl $url -HubId $hubId -SelfId $selfId -Source 'hosts' -ExitCode 4 -ErrorMessage ("no message token for this host; run 'pc msg login $url <msgToken>' or reissue the message token on the hub"))
        }
    }
    # 5. unreachable
    $tried = ($addrs | ForEach-Object { "${_}:$port" }) -join ', '
    if ([string]::IsNullOrWhiteSpace($tried)) { $tried = "(hub '$hubId' has no lan/tailscale address in hosts.json)" }
    return (New-HubEndpointResult -HubId $hubId -SelfId $selfId -Source 'hosts' -ExitCode 3 -ErrorMessage ("hub unreachable: $tried; no message token either (run 'pc msg login <hubUrl> <msgToken>')"))
}

function Test-TcpPort {
    param(
        [Parameter(Mandatory = $true)]
        [string]$ComputerName,
        [int]$Port = 22,
        [int]$TimeoutMs = 1200
    )
    if ([string]::IsNullOrWhiteSpace($ComputerName)) {
        return $false
    }
    $client = $null
    try {
        $client = New-Object System.Net.Sockets.TcpClient
        $async = $client.BeginConnect($ComputerName, $Port, $null, $null)
        $waitHandle = $async.AsyncWaitHandle
        $signaled = $waitHandle.WaitOne($TimeoutMs, $false)
        if (-not $signaled) {
            return $false
        }
        $client.EndConnect($async)
        return $true
    }
    catch {
        return $false
    }
    finally {
        if ($null -ne $client) {
            try { $client.Close() } catch {}
            try { $client.Dispose() } catch {}
        }
    }
}

function Invoke-HostProbe {
    param(
        [string]$Address,
        [int]$Port,
        [int]$TimeoutMs,
        [scriptblock]$ProbeScript
    )
    if ([string]::IsNullOrWhiteSpace($Address)) {
        return $false
    }
    if ($null -ne $ProbeScript) {
        return [bool](& $ProbeScript $Address $Port $TimeoutMs)
    }
    return (Test-TcpPort -ComputerName $Address -Port $Port -TimeoutMs $TimeoutMs)
}

function Resolve-BridgeHost {
    param(
        [Parameter(Mandatory = $true)]
        [string]$Target,
        [object]$Hosts,
        [int]$TimeoutMs = 1200,
        [int]$Port = 22,
        [scriptblock]$ProbeScript
    )
    if ($null -eq $Hosts) {
        $Hosts = Get-BridgeHosts
    }
    $trimmed = $Target.Trim()
    $forceTailscale = $false
    $baseTarget = $trimmed
    if ($trimmed.Length -gt 3 -and $trimmed.EndsWith('-ts', [System.StringComparison]::OrdinalIgnoreCase)) {
        $forceTailscale = $true
        $baseTarget = $trimmed.Substring(0, $trimmed.Length - 3)
    }

    $entries = @(Get-NormalizedHosts -Hosts $Hosts)
    $matched = $null

    foreach ($e in $entries) {
        if ([string]::Equals($e.Name, $baseTarget, [System.StringComparison]::OrdinalIgnoreCase) -or
            [string]::Equals($e.TailscaleAlias, $trimmed, [System.StringComparison]::OrdinalIgnoreCase) -or
            [string]::Equals($e.Hostname, $baseTarget, [System.StringComparison]::OrdinalIgnoreCase) -or
            [string]::Equals($e.Hostname, $trimmed, [System.StringComparison]::OrdinalIgnoreCase) -or
            (-not [string]::IsNullOrWhiteSpace($e.LanIp) -and [string]::Equals($e.LanIp, $baseTarget, [System.StringComparison]::OrdinalIgnoreCase)) -or
            (-not [string]::IsNullOrWhiteSpace($e.TailscaleHost) -and [string]::Equals($e.TailscaleHost, $baseTarget, [System.StringComparison]::OrdinalIgnoreCase)) -or
            (-not [string]::IsNullOrWhiteSpace($e.TailscaleIp) -and [string]::Equals($e.TailscaleIp, $baseTarget, [System.StringComparison]::OrdinalIgnoreCase))) {
            $matched = $e
            break
        }
        foreach ($a in $e.Aliases) {
            if ([string]::Equals($a, $baseTarget, [System.StringComparison]::OrdinalIgnoreCase) -or
                [string]::Equals($a, $trimmed, [System.StringComparison]::OrdinalIgnoreCase)) {
                $matched = $e
                break
            }
        }
        if ($null -ne $matched) { break }
    }

    if ($null -eq $matched) {
        $fallbackPort = $Port
        $ok = Invoke-HostProbe -Address $trimmed -Port $fallbackPort -TimeoutMs $TimeoutMs -ProbeScript $ProbeScript
        $transport = 'none'
        if ($ok) {
            if ($forceTailscale) { $transport = 'tailscale' } else { $transport = 'lan' }
        }
        return [PSCustomObject]@{
            Host                 = $baseTarget
            Alias                = $trimmed
            Address              = $trimmed
            Port                 = $fallbackPort
            User                 = ''
            Transport            = $transport
            Reachable            = $ok
            Platform             = 'windows'
            Role                 = 'peer'
            AntigravityRemoteSsh = $false
            Config               = $null
        }
    }

    $sshPort = $matched.SshPort
    if ($sshPort -le 0) { $sshPort = $Port }

    $tsAddress = $matched.TailscaleHost
    if ([string]::IsNullOrWhiteSpace($tsAddress)) {
        $tsAddress = $matched.TailscaleIp
    }
    if ([string]::IsNullOrWhiteSpace($tsAddress) -and $forceTailscale) {
        $tsAddress = $matched.TailscaleAlias
    }

    if ($forceTailscale) {
        $tsOk = Invoke-HostProbe -Address $tsAddress -Port $sshPort -TimeoutMs $TimeoutMs -ProbeScript $ProbeScript
        $transport = 'none'
        if ($tsOk) { $transport = 'tailscale' }
        return [PSCustomObject]@{
            Host                 = $matched.Name
            Alias                = $matched.TailscaleAlias
            Address              = $tsAddress
            Port                 = $sshPort
            User                 = $matched.User
            Transport            = $transport
            Reachable            = $tsOk
            Platform             = $matched.Platform
            Role                 = $matched.Role
            AntigravityRemoteSsh = $matched.AntigravityRemoteSsh
            Config               = $matched.Raw
        }
    }

    if (-not [string]::IsNullOrWhiteSpace($matched.LanIp)) {
        $lanOk = Invoke-HostProbe -Address $matched.LanIp -Port $sshPort -TimeoutMs $TimeoutMs -ProbeScript $ProbeScript
        if ($lanOk) {
            return [PSCustomObject]@{
                Host                 = $matched.Name
                Alias                = $matched.Name
                Address              = $matched.LanIp
                Port                 = $sshPort
                User                 = $matched.User
                Transport            = 'lan'
                Reachable            = $true
                Platform             = $matched.Platform
                Role                 = $matched.Role
                AntigravityRemoteSsh = $matched.AntigravityRemoteSsh
                Config               = $matched.Raw
            }
        }
    }

    if (-not [string]::IsNullOrWhiteSpace($tsAddress)) {
        $tsOk = Invoke-HostProbe -Address $tsAddress -Port $sshPort -TimeoutMs $TimeoutMs -ProbeScript $ProbeScript
        if ($tsOk) {
            return [PSCustomObject]@{
                Host                 = $matched.Name
                Alias                = $matched.TailscaleAlias
                Address              = $tsAddress
                Port                 = $sshPort
                User                 = $matched.User
                Transport            = 'tailscale'
                Reachable            = $true
                Platform             = $matched.Platform
                Role                 = $matched.Role
                AntigravityRemoteSsh = $matched.AntigravityRemoteSsh
                Config               = $matched.Raw
            }
        }
    }

    $unresolvedAddr = $matched.LanIp
    if ([string]::IsNullOrWhiteSpace($unresolvedAddr)) { $unresolvedAddr = $tsAddress }
    return [PSCustomObject]@{
        Host                 = $matched.Name
        Alias                = $matched.Name
        Address              = $unresolvedAddr
        Port                 = $sshPort
        User                 = $matched.User
        Transport            = 'none'
        Reachable            = $false
        Platform             = $matched.Platform
        Role                 = $matched.Role
        AntigravityRemoteSsh = $matched.AntigravityRemoteSsh
        Config               = $matched.Raw
    }
}

function Get-ShortHash {
    param(
        [string]$Text
    )
    if ([string]::IsNullOrWhiteSpace($Text)) {
        return ''
    }
    $normalized = $Text.Trim().ToLowerInvariant()
    $bytes = [System.Text.Encoding]::UTF8.GetBytes($normalized)
    $sha = [System.Security.Cryptography.SHA256]::Create()
    try {
        $hashBytes = $sha.ComputeHash($bytes)
        $hex = ([System.BitConverter]::ToString($hashBytes) -replace '-', '').ToLowerInvariant()
        return ("acct:" + $hex.Substring(0, 12))
    }
    finally {
        $sha.Dispose()
    }
}

function Invoke-QuickProcess {
    param(
        [Parameter(Mandatory = $true)]
        [string]$FilePath,
        [string]$Arguments = '',
        [int]$TimeoutMs = 8000
    )
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $ext = [System.IO.Path]::GetExtension($FilePath).ToLowerInvariant()
    if ($ext -eq '.cmd' -or $ext -eq '.bat') {
        $psi.FileName = 'cmd.exe'
        if ([string]::IsNullOrWhiteSpace($Arguments)) {
            $psi.Arguments = "/d /c `"`"$FilePath`"`""
        }
        else {
            $psi.Arguments = "/d /c `"`"$FilePath`" $Arguments`""
        }
    }
    else {
        $psi.FileName = $FilePath
        $psi.Arguments = $Arguments
    }
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.StandardOutputEncoding = [System.Text.Encoding]::UTF8
    $psi.StandardErrorEncoding = [System.Text.Encoding]::UTF8

    $proc = New-Object System.Diagnostics.Process
    $proc.StartInfo = $psi
    $stdoutTask = $null
    $stderrTask = $null
    try {
        [void]$proc.Start()
        $stdoutTask = $proc.StandardOutput.ReadToEndAsync()
        $stderrTask = $proc.StandardError.ReadToEndAsync()
        $finished = $proc.WaitForExit($TimeoutMs)
        if (-not $finished) {
            try { $proc.Kill() } catch {}
            return [PSCustomObject]@{
                TimedOut = $true
                ExitCode = 124
                Stdout   = ''
                Stderr   = "Timed out after ${TimeoutMs}ms"
            }
        }
        $proc.WaitForExit()
        $out = ''
        $err = ''
        if ($null -ne $stdoutTask) { $out = $stdoutTask.GetAwaiter().GetResult() }
        if ($null -ne $stderrTask) { $err = $stderrTask.GetAwaiter().GetResult() }
        return [PSCustomObject]@{
            TimedOut = $false
            ExitCode = $proc.ExitCode
            Stdout   = $out
            Stderr   = $err
        }
    }
    catch {
        return [PSCustomObject]@{
            TimedOut = $false
            ExitCode = -1
            Stdout   = ''
            Stderr   = $_.Exception.Message
        }
    }
    finally {
        $proc.Dispose()
    }
}

function Find-EngineBinary {
    param(
        [string[]]$CommandNames,
        [string[]]$CandidateFiles
    )
    foreach ($name in $CommandNames) {
        $cmd = Get-Command -Name $name -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
        if ($null -ne $cmd -and -not [string]::IsNullOrWhiteSpace($cmd.Source)) {
            return $cmd.Source
        }
    }
    foreach ($candidate in $CandidateFiles) {
        if (-not [string]::IsNullOrWhiteSpace($candidate) -and (Test-Path -LiteralPath $candidate)) {
            return $candidate
        }
    }
    return $null
}

function ConvertTo-NullableDouble {
    param(
        [object]$Value
    )
    if ($null -eq $Value) { return $null }
    if ($Value -is [double] -or $Value -is [float] -or $Value -is [decimal] -or $Value -is [int] -or $Value -is [long]) {
        return [double]$Value
    }
    $s = ([string]$Value).Trim().TrimEnd('%')
    if ([string]::IsNullOrWhiteSpace($s)) { return $null }
    $out = 0.0
    if ([double]::TryParse($s, [System.Globalization.NumberStyles]::Float, [System.Globalization.CultureInfo]::InvariantCulture, [ref]$out)) {
        return $out
    }
    return $null
}

function New-EngineCapability {
    param(
        [bool]$Installed = $false,
        [string]$Path = '',
        [bool]$LoggedIn = $false,
        [string]$Plan = '',
        [object]$FiveHourPct = $null,
        [object]$WeekPct = $null,
        [string]$AccountKey = '',
        [string]$State = 'UNKNOWN',
        [string]$Note = ''
    )
    return [PSCustomObject]@{
        installed   = $Installed
        path        = $Path
        loggedIn    = $LoggedIn
        plan        = $Plan
        fiveHourPct = $FiveHourPct
        weekPct     = $WeekPct
        accountKey  = $AccountKey
        sharedWith  = @()
        state       = $State
        note        = $Note
    }
}

function Get-LocalHostKey {
    param(
        [object]$Hosts
    )
    # Spec 2.2 (m-7): Resolve-SelfHostId first; when empty fall back to the lowercased computer name.
    $selfId = ''
    try { $selfId = [string](Resolve-SelfHostId -Config $Hosts) } catch { $selfId = '' }
    if (-not [string]::IsNullOrWhiteSpace($selfId)) { return $selfId }
    $comp = $env:COMPUTERNAME
    if ([string]::IsNullOrWhiteSpace($comp)) { $comp = 'localhost' }
    return $comp.ToLowerInvariant()
}

function Get-PeerRootCandidatesScript {
    # Spec 6.1 (M-5): PowerShell fragment, run on a Windows peer, that sets $meshdeckRoot to the first
    # candidate root containing $Marker: (1) hosts.json bridgePath (2) %USERPROFILE%\meshdeck (3) legacy roots.
    param(
        [object]$HostEntry = $null,
        [string]$Marker = 'runner\agent-runner.ps1'
    )
    $bridgePath = [string](Get-ObjectPropertyValue -Object $HostEntry -Names @('BridgePath', 'bridge_path') -Default '')
    $items = @()
    if (-not [string]::IsNullOrWhiteSpace($bridgePath)) {
        $items += ("'" + ($bridgePath.Trim() -replace "'", "''") + "'")
    }
    $items += "(Join-Path `$env:USERPROFILE 'meshdeck')"
    # MIGRATION(legacy-root): peers not yet moved to %USERPROFILE%\meshdeck. Remove once every peer is migrated.
    $items += @("(Join-Path `$env:USERPROFILE 'Documents\PCsetup\bridge')", "(Join-Path `$env:USERPROFILE 'Documents\PCsetup')")
    $markerQ = $Marker -replace "'", "''"
    $lines = @(
        "`$meshdeckRoot = `$null",
        ("foreach (`$c in @(" + ($items -join ', ') + ")) { if (-not [string]::IsNullOrWhiteSpace(`$c) -and (Test-Path -LiteralPath (Join-Path `$c '" + $markerQ + "'))) { `$meshdeckRoot = `$c; break } }")
    )
    return ($lines -join "`n")
}

function Get-AgyCapability {
    $candidates = @(
        (Join-Path (Join-Path (Join-Path $env:LOCALAPPDATA 'Programs') 'antigravity') 'bin\agy.cmd'),
        (Join-Path (Join-Path (Join-Path $env:LOCALAPPDATA 'Programs') 'antigravity') 'bin\agy.exe'),
        (Join-Path (Join-Path (Join-Path $env:LOCALAPPDATA 'Programs') 'antigravity') 'agy.cmd'),
        (Join-Path (Join-Path (Join-Path $env:LOCALAPPDATA 'Programs') 'antigravity') 'agy.exe'),
        (Join-Path (Join-Path $env:USERPROFILE '.local') 'bin\agy.exe'),
        (Join-Path (Join-Path $env:USERPROFILE '.local') 'bin\agy.cmd'),
        (Join-Path (Join-Path $env:APPDATA 'npm') 'agy.cmd')
    )
    $bin = Find-EngineBinary -CommandNames @('agy.exe', 'agy.cmd', 'agy') -CandidateFiles $candidates
    if ([string]::IsNullOrWhiteSpace($bin)) {
        return (New-EngineCapability -Installed $false -State 'NOT_INSTALLED' -Note 'agy_cli_not_found')
    }

    $res = Invoke-QuickProcess -FilePath $bin -Arguments 'usage --json' -TimeoutMs 10000
    if ($res.TimedOut) {
        return (New-EngineCapability -Installed $true -Path $bin -State 'UNKNOWN' -Note 'agy_usage_timeout')
    }

    $combined = ($res.Stdout + "`n" + $res.Stderr)
    if ($res.ExitCode -ne 0) {
        if ($combined -match 'not logged in|sign in|login required|unauthenticated') {
            return (New-EngineCapability -Installed $true -Path $bin -LoggedIn $false -State 'NOT_LOGGED_IN' -Note 'login_required')
        }
        if ($combined -match 'expired|token.*invalid|auth.*expired') {
            return (New-EngineCapability -Installed $true -Path $bin -LoggedIn $false -State 'AUTH_EXPIRED' -Note 'auth_expired')
        }
        if ($combined -match 'rate.?limit|quota.*exceeded|429') {
            return (New-EngineCapability -Installed $true -Path $bin -LoggedIn $true -State 'RATE_LIMITED' -Note 'rate_limited')
        }
        return (New-EngineCapability -Installed $true -Path $bin -State 'UNKNOWN' -Note "usage_exit_$($res.ExitCode)")
    }

    try {
        $obj = $res.Stdout | ConvertFrom-Json
        $plan = [string](Get-ObjectPropertyValue -Object $obj -Names @('plan', 'tier', 'subscription') -Default '')
        $acctRaw = [string](Get-ObjectPropertyValue -Object $obj -Names @('email', 'account', 'user') -Default '')
        $acctKey = Get-ShortHash -Text $acctRaw
        $five = $null
        $week = $null

        $fiveObj = Get-ObjectPropertyValue -Object $obj -Names @('fiveHourPct', 'five_hour_pct', 'fiveHour', 'five_hour', 'session', 'shortTerm') -Default $null
        if ($null -ne $fiveObj) {
            if ($fiveObj -is [PSCustomObject] -or $fiveObj -is [System.Collections.IDictionary]) {
                $five = ConvertTo-NullableDouble (Get-ObjectPropertyValue -Object $fiveObj -Names @('utilization', 'pct', 'percent', 'usedPct', 'used_pct') -Default $null)
            }
            else {
                $five = ConvertTo-NullableDouble $fiveObj
            }
        }

        $weekObj = Get-ObjectPropertyValue -Object $obj -Names @('weekPct', 'week_pct', 'weeklyPct', 'weekly', 'week', 'sevenDay', 'seven_day') -Default $null
        if ($null -ne $weekObj) {
            if ($weekObj -is [PSCustomObject] -or $weekObj -is [System.Collections.IDictionary]) {
                $week = ConvertTo-NullableDouble (Get-ObjectPropertyValue -Object $weekObj -Names @('utilization', 'pct', 'percent', 'usedPct', 'used_pct') -Default $null)
            }
            else {
                $week = ConvertTo-NullableDouble $weekObj
            }
        }

        $state = 'OK'
        if (($null -ne $five -and $five -ge 99) -or ($null -ne $week -and $week -ge 99)) {
            $state = 'RATE_LIMITED'
        }
        return (New-EngineCapability -Installed $true -Path $bin -LoggedIn $true -Plan $plan -FiveHourPct $five -WeekPct $week -AccountKey $acctKey -State $state -Note 'ok')
    }
    catch {
        return (New-EngineCapability -Installed $true -Path $bin -LoggedIn $true -State 'UNKNOWN' -Note 'usage_parse_failed')
    }
}

function Get-ClaudeCapability {
    $candidates = @(
        (Join-Path (Join-Path $env:USERPROFILE '.local') 'bin\claude.exe'),
        (Join-Path (Join-Path $env:USERPROFILE '.local') 'bin\claude.cmd'),
        (Join-Path (Join-Path $env:USERPROFILE '.claude') 'local\claude.exe'),
        (Join-Path (Join-Path $env:APPDATA 'npm') 'claude.cmd')
    )
    $bin = Find-EngineBinary -CommandNames @('claude.exe', 'claude.cmd', 'claude') -CandidateFiles $candidates
    if ([string]::IsNullOrWhiteSpace($bin)) {
        return (New-EngineCapability -Installed $false -State 'NOT_INSTALLED' -Note 'claude_cli_not_found')
    }

    $credPath = Join-Path (Join-Path $env:USERPROFILE '.claude') '.credentials.json'
    $hasCredFile = $false
    if (Test-Path -LiteralPath $credPath) {
        try {
            $fi = Get-Item -LiteralPath $credPath -ErrorAction Stop
            if ($fi.Length -gt 2) { $hasCredFile = $true }
        }
        catch {}
    }

    $hasApiKey = -not [string]::IsNullOrWhiteSpace($env:ANTHROPIC_API_KEY)
    $acctKey = ''
    $plan = ''
    $claudeJsonPath = Join-Path $env:USERPROFILE '.claude.json'
    if (Test-Path -LiteralPath $claudeJsonPath) {
        try {
            $cjRaw = [System.IO.File]::ReadAllText($claudeJsonPath, [System.Text.Encoding]::UTF8)
            $cj = $cjRaw | ConvertFrom-Json
            $oauthAcct = Get-ObjectPropertyValue -Object $cj -Names @('oauthAccount') -Default $null
            if ($null -ne $oauthAcct) {
                $emailOrId = [string](Get-ObjectPropertyValue -Object $oauthAcct -Names @('emailAddress', 'accountUuid') -Default '')
                if (-not [string]::IsNullOrWhiteSpace($emailOrId)) {
                    $acctKey = Get-ShortHash -Text $emailOrId
                }
                $plan = [string](Get-ObjectPropertyValue -Object $oauthAcct -Names @('organizationType', 'billingType') -Default '')
            }
        }
        catch {}
    }

    $verRes = Invoke-QuickProcess -FilePath $bin -Arguments '--version' -TimeoutMs 6000
    $verNote = ''
    if (-not $verRes.TimedOut -and $verRes.ExitCode -eq 0 -and -not [string]::IsNullOrWhiteSpace($verRes.Stdout)) {
        $firstLine = ($verRes.Stdout -split "`r?`n")[0].Trim()
        if ($firstLine.Length -gt 40) { $firstLine = $firstLine.Substring(0, 40) }
        $verNote = "v=$firstLine"
    }

    if ($hasCredFile -or $hasApiKey -or -not [string]::IsNullOrWhiteSpace($acctKey)) {
        $note = 'quota_not_queried'
        if ($hasApiKey -and -not $hasCredFile) { $note = 'api_key_auth' }
        if (-not [string]::IsNullOrWhiteSpace($verNote)) { $note = "$note;$verNote" }
        return (New-EngineCapability -Installed $true -Path $bin -LoggedIn $true -Plan $plan -AccountKey $acctKey -State 'OK' -Note $note)
    }

    return (New-EngineCapability -Installed $true -Path $bin -LoggedIn $false -State 'NOT_LOGGED_IN' -Note 'no_credentials_detected')
}

function Get-CursorCapability {
    $agentCandidates = @(
        (Join-Path (Join-Path (Join-Path $env:LOCALAPPDATA 'Programs') 'cursor') 'resources\app\bin\cursor-agent.cmd'),
        (Join-Path (Join-Path (Join-Path $env:LOCALAPPDATA 'Programs') 'cursor') 'bin\cursor-agent.cmd'),
        (Join-Path (Join-Path $env:USERPROFILE '.local') 'bin\cursor-agent.exe'),
        (Join-Path (Join-Path $env:USERPROFILE '.local') 'bin\cursor-agent.cmd'),
        (Join-Path (Join-Path $env:APPDATA 'npm') 'cursor-agent.cmd')
    )
    $agentBin = Find-EngineBinary -CommandNames @('cursor-agent.exe', 'cursor-agent.cmd', 'cursor-agent') -CandidateFiles $agentCandidates
    if ([string]::IsNullOrWhiteSpace($agentBin)) {
        $ideCandidates = @(
            (Join-Path (Join-Path (Join-Path $env:LOCALAPPDATA 'Programs') 'cursor') 'resources\app\bin\cursor.cmd'),
            (Join-Path (Join-Path (Join-Path $env:LOCALAPPDATA 'Programs') 'cursor') 'Cursor.exe')
        )
        $ideBin = Find-EngineBinary -CommandNames @('cursor.exe', 'cursor.cmd', 'cursor') -CandidateFiles $ideCandidates
        if (-not [string]::IsNullOrWhiteSpace($ideBin)) {
            return (New-EngineCapability -Installed $true -Path $ideBin -LoggedIn $false -State 'UNKNOWN' -Note 'cursor_ide_only_no_cursor_agent')
        }
        return (New-EngineCapability -Installed $false -State 'NOT_INSTALLED' -Note 'cursor_agent_not_found')
    }

    $res = Invoke-QuickProcess -FilePath $agentBin -Arguments 'status' -TimeoutMs 8000
    if ($res.TimedOut) {
        return (New-EngineCapability -Installed $true -Path $agentBin -State 'UNKNOWN' -Note 'status_timeout')
    }
    $text = ($res.Stdout + "`n" + $res.Stderr)
    if ($text -match 'not logged in|please log in|unauthenticated|sign in') {
        return (New-EngineCapability -Installed $true -Path $agentBin -LoggedIn $false -State 'NOT_LOGGED_IN' -Note 'login_required')
    }
    if ($text -match 'expired') {
        return (New-EngineCapability -Installed $true -Path $agentBin -LoggedIn $false -State 'AUTH_EXPIRED' -Note 'auth_expired')
    }

    $acctKey = ''
    if ($text -match '([A-Za-z0-9._%+\-]+@[A-Za-z0-9.\-]+\.[A-Za-z]{2,})') {
        $acctKey = Get-ShortHash -Text $Matches[1]
    }
    if ($res.ExitCode -eq 0) {
        return (New-EngineCapability -Installed $true -Path $agentBin -LoggedIn $true -AccountKey $acctKey -State 'OK' -Note 'OK (login)')
    }
    return (New-EngineCapability -Installed $true -Path $agentBin -State 'UNKNOWN' -Note "status_exit_$($res.ExitCode)")
}

function Get-LocalCapabilities {
    param(
        [string]$HostName,
        [object]$Hosts
    )
    if ([string]::IsNullOrWhiteSpace($HostName)) {
        $HostName = Get-LocalHostKey -Hosts $Hosts
    }
    $agy = Get-AgyCapability
    $claude = Get-ClaudeCapability
    $cursor = Get-CursorCapability

    return [PSCustomObject]@{
        host        = $HostName
        collectedAt = (Get-Date).ToUniversalTime().ToString('o')
        transport   = 'local'
        engines     = [PSCustomObject]@{
            agy    = $agy
            claude = $claude
            cursor = $cursor
        }
    }
}

function ConvertTo-EncodedPsCommand {
    param(
        [Parameter(Mandatory = $true)]
        [string]$Script,
        [string]$Shell = 'powershell'
    )
    $bytes = [System.Text.Encoding]::Unicode.GetBytes($Script)
    $b64 = [Convert]::ToBase64String($bytes)
    return "$Shell -NoProfile -NonInteractive -ExecutionPolicy Bypass -EncodedCommand $b64"
}

function New-OfflineHostCapability {
    param(
        [string]$HostName,
        [string]$Note = 'host_unreachable'
    )
    return [PSCustomObject]@{
        host        = $HostName
        collectedAt = (Get-Date).ToUniversalTime().ToString('o')
        transport   = 'none'
        engines     = [PSCustomObject]@{
            agy    = (New-EngineCapability -Installed $false -State 'OFFLINE' -Note $Note)
            claude = (New-EngineCapability -Installed $false -State 'OFFLINE' -Note $Note)
            cursor = (New-EngineCapability -Installed $false -State 'OFFLINE' -Note $Note)
        }
    }
}

function Get-LinuxProbeScript {
    param(
        [Parameter(Mandatory = $true)]
        [string]$HostName
    )
    $hostB64 = [Convert]::ToBase64String([System.Text.Encoding]::UTF8.GetBytes($HostName))
    $lines = @(
        'set -u'
        'export PATH="$HOME/.local/bin:$HOME/.npm-global/bin:/usr/local/bin:$PATH"'
        "BRIDGE_HOST=`$(printf '%s' '$hostB64' | base64 -d)"
        'find_bin() {'
        '  local name="$1"'
        '  local p=""'
        '  p=$(command -v "$name" 2>/dev/null || true)'
        '  if [ -n "$p" ]; then printf "%s" "$p"; return 0; fi'
        '  for cand in "$HOME/.local/bin/$name" "$HOME/.npm-global/bin/$name" "/usr/local/bin/$name"; do'
        '    if [ -x "$cand" ]; then printf "%s" "$cand"; return 0; fi'
        '  done'
        '  return 1'
        '}'
        'AGY_BIN="$(find_bin agy || true)"'
        'AGY_RC=0'
        'AGY_OUT=""'
        'if [ -n "$AGY_BIN" ]; then'
        '  if command -v timeout >/dev/null 2>&1; then'
        '    AGY_OUT="$(timeout 8 "$AGY_BIN" usage --json 2>&1)" || AGY_RC=$?'
        '  else'
        '    AGY_OUT="$("$AGY_BIN" usage --json 2>&1)" || AGY_RC=$?'
        '  fi'
        'fi'
        'CLAUDE_BIN="$(find_bin claude || true)"'
        'CLAUDE_HAS_CRED=0'
        'if [ -f "$HOME/.claude/.credentials.json" ] && [ -s "$HOME/.claude/.credentials.json" ]; then'
        '  CLAUDE_HAS_CRED=1'
        'fi'
        'CLAUDE_HAS_KEY=0'
        'if [ -n "${ANTHROPIC_API_KEY:-}" ]; then'
        '  CLAUDE_HAS_KEY=1'
        'fi'
        'CLAUDE_VER=""'
        'if [ -n "$CLAUDE_BIN" ]; then'
        '  if command -v timeout >/dev/null 2>&1; then'
        '    CLAUDE_VER="$(timeout 6 "$CLAUDE_BIN" --version 2>/dev/null | head -n 1 || true)"'
        '  else'
        '    CLAUDE_VER="$("$CLAUDE_BIN" --version 2>/dev/null | head -n 1 || true)"'
        '  fi'
        'fi'
        'CURSOR_AGENT_BIN="$(find_bin cursor-agent || true)"'
        'CURSOR_IDE_BIN=""'
        'CURSOR_RC=0'
        'CURSOR_OUT=""'
        'if [ -n "$CURSOR_AGENT_BIN" ]; then'
        '  if command -v timeout >/dev/null 2>&1; then'
        '    CURSOR_OUT="$(timeout 8 "$CURSOR_AGENT_BIN" status 2>&1)" || CURSOR_RC=$?'
        '  else'
        '    CURSOR_OUT="$("$CURSOR_AGENT_BIN" status 2>&1)" || CURSOR_RC=$?'
        '  fi'
        'else'
        '  CURSOR_IDE_BIN="$(find_bin cursor || true)"'
        'fi'
        'if command -v python3 >/dev/null 2>&1; then'
        '  export BRIDGE_HOST AGY_BIN AGY_RC AGY_OUT CLAUDE_BIN CLAUDE_HAS_CRED CLAUDE_HAS_KEY CLAUDE_VER CURSOR_AGENT_BIN CURSOR_IDE_BIN CURSOR_RC CURSOR_OUT'
        '  python3 - <<''PYEOF'''
        'import datetime, hashlib, json, os, re'
        'def short_hash(text):'
        '    t = (text or "").strip().lower()'
        '    if not t: return ""'
        '    return "acct:" + hashlib.sha256(t.encode("utf-8")).hexdigest()[:12]'
        'def to_num(val):'
        '    if val is None: return None'
        '    if isinstance(val, (int, float)): return float(val)'
        '    s = str(val).strip().rstrip("%")'
        '    try: return float(s)'
        '    except Exception: return None'
        'def pick(obj, keys, default=None):'
        '    if not isinstance(obj, dict): return default'
        '    low = {str(k).lower(): v for k, v in obj.items()}'
        '    for k in keys:'
        '        if k.lower() in low and low[k.lower()] is not None:'
        '            return low[k.lower()]'
        '    return default'
        'def eng(installed=False, path="", logged_in=False, plan="", five=None, week=None, acct="", state="UNKNOWN", note=""):'
        '    return {"installed": bool(installed), "path": path or "", "loggedIn": bool(logged_in), "plan": plan or "", "fiveHourPct": five, "weekPct": week, "accountKey": acct or "", "sharedWith": [], "state": state, "note": note or ""}'
        'agy_bin = os.environ.get("AGY_BIN", "")'
        'agy_rc = int(os.environ.get("AGY_RC", "0") or "0")'
        'agy_out = os.environ.get("AGY_OUT", "")'
        'if not agy_bin:'
        '    agy = eng(False, "", False, "", None, None, "", "NOT_INSTALLED", "agy_cli_not_found")'
        'elif agy_rc == 124:'
        '    agy = eng(True, agy_bin, False, "", None, None, "", "UNKNOWN", "agy_usage_timeout")'
        'elif agy_rc != 0:'
        '    low = agy_out.lower()'
        '    if re.search(r"not logged in|sign in|login required|unauthenticated", low):'
        '        agy = eng(True, agy_bin, False, "", None, None, "", "NOT_LOGGED_IN", "login_required")'
        '    elif re.search(r"expired|token.*invalid|auth.*expired", low):'
        '        agy = eng(True, agy_bin, False, "", None, None, "", "AUTH_EXPIRED", "auth_expired")'
        '    elif re.search(r"rate.?limit|quota.*exceeded|429", low):'
        '        agy = eng(True, agy_bin, True, "", None, None, "", "RATE_LIMITED", "rate_limited")'
        '    else:'
        '        agy = eng(True, agy_bin, False, "", None, None, "", "UNKNOWN", "usage_exit_" + str(agy_rc))'
        'else:'
        '    try:'
        '        obj = None'
        '        for ln in reversed(agy_out.splitlines()):'
        '            s = ln.strip()'
        '            if s.startswith("{"):'
        '                obj = json.loads(s)'
        '                break'
        '        if obj is None:'
        '            obj = json.loads(agy_out)'
        '        plan = str(pick(obj, ["plan", "tier", "subscription"], "") or "")'
        '        acct = short_hash(str(pick(obj, ["email", "account", "user"], "") or ""))'
        '        five_obj = pick(obj, ["fiveHourPct", "five_hour_pct", "fiveHour", "five_hour", "session", "shortTerm"])'
        '        five = to_num(pick(five_obj, ["utilization", "pct", "percent", "usedPct", "used_pct"])) if isinstance(five_obj, dict) else to_num(five_obj)'
        '        week_obj = pick(obj, ["weekPct", "week_pct", "weeklyPct", "weekly", "week", "sevenDay", "seven_day"])'
        '        week = to_num(pick(week_obj, ["utilization", "pct", "percent", "usedPct", "used_pct"])) if isinstance(week_obj, dict) else to_num(week_obj)'
        '        st = "RATE_LIMITED" if ((five is not None and five >= 99) or (week is not None and week >= 99)) else "OK"'
        '        agy = eng(True, agy_bin, True, plan, five, week, acct, st, "ok")'
        '    except Exception:'
        '        agy = eng(True, agy_bin, True, "", None, None, "", "UNKNOWN", "usage_parse_failed")'
        'claude_bin = os.environ.get("CLAUDE_BIN", "")'
        'if not claude_bin:'
        '    claude = eng(False, "", False, "", None, None, "", "NOT_INSTALLED", "claude_cli_not_found")'
        'else:'
        '    has_cred = os.environ.get("CLAUDE_HAS_CRED", "0") == "1"'
        '    has_key = os.environ.get("CLAUDE_HAS_KEY", "0") == "1"'
        '    ver = (os.environ.get("CLAUDE_VER", "") or "").strip()[:40]'
        '    acct = ""'
        '    plan = ""'
        '    cj_path = os.path.join(os.path.expanduser("~"), ".claude.json")'
        '    if os.path.isfile(cj_path):'
        '        try:'
        '            with open(cj_path, "r", encoding="utf-8") as fh:'
        '                cj = json.load(fh)'
        '            oa = pick(cj, ["oauthAccount"])'
        '            if isinstance(oa, dict):'
        '                acct = short_hash(str(pick(oa, ["emailAddress", "accountUuid"], "") or ""))'
        '                plan = str(pick(oa, ["organizationType", "billingType"], "") or "")'
        '        except Exception:'
        '            pass'
        '    if has_cred or has_key or acct:'
        '        note = "api_key_auth" if (has_key and not has_cred) else "quota_not_queried"'
        '        if ver: note = note + ";v=" + ver'
        '        claude = eng(True, claude_bin, True, plan, None, None, acct, "OK", note)'
        '    else:'
        '        claude = eng(True, claude_bin, False, "", None, None, "", "NOT_LOGGED_IN", "no_credentials_detected")'
        'cur_bin = os.environ.get("CURSOR_AGENT_BIN", "")'
        'cur_ide = os.environ.get("CURSOR_IDE_BIN", "")'
        'cur_rc = int(os.environ.get("CURSOR_RC", "0") or "0")'
        'cur_out = os.environ.get("CURSOR_OUT", "")'
        'if not cur_bin:'
        '    if cur_ide:'
        '        cursor = eng(True, cur_ide, False, "", None, None, "", "UNKNOWN", "cursor_ide_only_no_cursor_agent")'
        '    else:'
        '        cursor = eng(False, "", False, "", None, None, "", "NOT_INSTALLED", "cursor_agent_not_found")'
        'elif cur_rc == 124:'
        '    cursor = eng(True, cur_bin, False, "", None, None, "", "UNKNOWN", "status_timeout")'
        'else:'
        '    low = cur_out.lower()'
        '    if re.search(r"not logged in|please log in|unauthenticated|sign in", low):'
        '        cursor = eng(True, cur_bin, False, "", None, None, "", "NOT_LOGGED_IN", "login_required")'
        '    elif "expired" in low:'
        '        cursor = eng(True, cur_bin, False, "", None, None, "", "AUTH_EXPIRED", "auth_expired")'
        '    else:'
        '        m = re.search(r"([A-Za-z0-9._%+\-]+@[A-Za-z0-9.\-]+\.[A-Za-z]{2,})", cur_out)'
        '        acct = short_hash(m.group(1)) if m else ""'
        '        if cur_rc == 0:'
        '            cursor = eng(True, cur_bin, True, "", None, None, acct, "OK", "OK (login)")'
        '        else:'
        '            cursor = eng(True, cur_bin, False, "", None, None, "", "UNKNOWN", "status_exit_" + str(cur_rc))'
        'out = {"host": os.environ.get("BRIDGE_HOST", ""), "collectedAt": datetime.datetime.now(datetime.timezone.utc).isoformat().replace("+00:00", "Z"), "engines": {"agy": agy, "claude": claude, "cursor": cursor}}'
        'print(json.dumps(out, separators=(",", ":")))'
        'PYEOF'
        'else'
        '  AGY_JSON="{\"installed\":false,\"path\":\"\",\"loggedIn\":false,\"plan\":\"\",\"fiveHourPct\":null,\"weekPct\":null,\"accountKey\":\"\",\"sharedWith\":[],\"state\":\"NOT_INSTALLED\",\"note\":\"agy_cli_not_found\"}"'
        '  if [ -n "$AGY_BIN" ]; then'
        '    AGY_JSON="{\"installed\":true,\"path\":\"\",\"loggedIn\":false,\"plan\":\"\",\"fiveHourPct\":null,\"weekPct\":null,\"accountKey\":\"\",\"sharedWith\":[],\"state\":\"UNKNOWN\",\"note\":\"python3_missing\"}"'
        '  fi'
        '  CLAUDE_JSON="{\"installed\":false,\"path\":\"\",\"loggedIn\":false,\"plan\":\"\",\"fiveHourPct\":null,\"weekPct\":null,\"accountKey\":\"\",\"sharedWith\":[],\"state\":\"NOT_INSTALLED\",\"note\":\"claude_cli_not_found\"}"'
        '  if [ -n "$CLAUDE_BIN" ]; then'
        '    if [ "$CLAUDE_HAS_CRED" = "1" ] || [ "$CLAUDE_HAS_KEY" = "1" ]; then'
        '      CLAUDE_JSON="{\"installed\":true,\"path\":\"\",\"loggedIn\":true,\"plan\":\"\",\"fiveHourPct\":null,\"weekPct\":null,\"accountKey\":\"\",\"sharedWith\":[],\"state\":\"OK\",\"note\":\"quota_not_queried\"}"'
        '    else'
        '      CLAUDE_JSON="{\"installed\":true,\"path\":\"\",\"loggedIn\":false,\"plan\":\"\",\"fiveHourPct\":null,\"weekPct\":null,\"accountKey\":\"\",\"sharedWith\":[],\"state\":\"NOT_LOGGED_IN\",\"note\":\"no_credentials_detected\"}"'
        '    fi'
        '  fi'
        '  CURSOR_JSON="{\"installed\":false,\"path\":\"\",\"loggedIn\":false,\"plan\":\"\",\"fiveHourPct\":null,\"weekPct\":null,\"accountKey\":\"\",\"sharedWith\":[],\"state\":\"NOT_INSTALLED\",\"note\":\"cursor_agent_not_found\"}"'
        '  if [ -n "$CURSOR_AGENT_BIN" ]; then'
        '    if [ "$CURSOR_RC" = "0" ]; then'
        '      CURSOR_JSON="{\"installed\":true,\"path\":\"\",\"loggedIn\":true,\"plan\":\"\",\"fiveHourPct\":null,\"weekPct\":null,\"accountKey\":\"\",\"sharedWith\":[],\"state\":\"OK\",\"note\":\"OK (login)\"}"'
        '    else'
        '      CURSOR_JSON="{\"installed\":true,\"path\":\"\",\"loggedIn\":false,\"plan\":\"\",\"fiveHourPct\":null,\"weekPct\":null,\"accountKey\":\"\",\"sharedWith\":[],\"state\":\"UNKNOWN\",\"note\":\"status_exit\"}"'
        '    fi'
        '  fi'
        '  NOW_UTC="$(date -u +%Y-%m-%dT%H:%M:%SZ 2>/dev/null || echo "")"'
        '  printf ''{"host":"%s","collectedAt":"%s","engines":{"agy":%s,"claude":%s,"cursor":%s}}\n'' "$BRIDGE_HOST" "$NOW_UTC" "$AGY_JSON" "$CLAUDE_JSON" "$CURSOR_JSON"'
        'fi'
    )
    return ($lines -join "`n")
}

function Get-AllCapabilities {
    param(
        [switch]$Fresh,
        [int]$CacheTtlSec = 600,
        [object]$Hosts,
        [switch]$NoRemote
    )
    $stateDir = Join-Path (Get-BridgeRoot) 'state'
    $cachePath = Join-Path $stateDir 'capabilities.json'

    if (-not $Fresh -and (Test-Path -LiteralPath $cachePath)) {
        try {
            $fi = Get-Item -LiteralPath $cachePath -ErrorAction Stop
            $ageSec = ((Get-Date).ToUniversalTime() - $fi.LastWriteTimeUtc).TotalSeconds
            if ($ageSec -lt $CacheTtlSec) {
                $cachedRaw = [System.IO.File]::ReadAllText($cachePath, [System.Text.Encoding]::UTF8)
                $cached = $cachedRaw | ConvertFrom-Json
                if ($null -ne $cached) {
                    return @($cached)
                }
            }
        }
        catch {}
    }

    if ($null -eq $Hosts) {
        try { $Hosts = Get-BridgeHosts } catch { $Hosts = $null }
    }

    $localKey = Get-LocalHostKey -Hosts $Hosts
    $results = @()
    $results += (Get-LocalCapabilities -HostName $localKey -Hosts $Hosts)

    if (-not $NoRemote -and $null -ne $Hosts) {
        $entries = @(Get-NormalizedHosts -Hosts $Hosts)
        foreach ($entry in $entries) {
            if ([string]::Equals($entry.Name, $localKey, [System.StringComparison]::OrdinalIgnoreCase)) {
                continue
            }
            $resolved = Resolve-BridgeHost -Target $entry.Name -Hosts $Hosts
            if (-not $resolved.Reachable) {
                $results += (New-OfflineHostCapability -HostName $entry.Name -Note 'host_unreachable')
                continue
            }
            # m-7: same alias rule as pc.ps1 Assert-SafeSshAlias (\z rejects a trailing newline).
            if ([string]::IsNullOrWhiteSpace([string]$resolved.Alias) -or [string]$resolved.Alias -cnotmatch '^[A-Za-z0-9._@][A-Za-z0-9._@-]*\z') {
                $results += (New-OfflineHostCapability -HostName $entry.Name -Note 'unsafe_ssh_alias')
                continue
            }

            if ($entry.Platform -eq 'linux') {
                $probeScript = Get-LinuxProbeScript -HostName $entry.Name
                $probeB64 = [Convert]::ToBase64String([System.Text.Encoding]::UTF8.GetBytes($probeScript))
                $sshArgs = "-o BatchMode=yes -o ConnectTimeout=6 $($resolved.Alias) `"bash -lc 'printf %s $probeB64 | base64 -d | bash'`""
                $sshRes = Invoke-QuickProcess -FilePath 'ssh.exe' -Arguments $sshArgs -TimeoutMs 25000
            }
            else {
                # Spec 6.1 (M-5): bridgePath -> %USERPROFILE%\meshdeck -> legacy roots; first one with lib\Capability.psm1.
                $rootPick = Get-PeerRootCandidatesScript -HostEntry $entry -Marker 'lib\Capability.psm1'
                $remoteScript = @"
`$ErrorActionPreference = 'Stop'
$rootPick
if (-not `$meshdeckRoot) { throw 'remote_capability_module_not_found' }
`$found = Join-Path (Join-Path `$meshdeckRoot 'lib') 'Capability.psm1'
Import-Module `$found -Force -DisableNameChecking | Out-Null
Get-LocalCapabilities -HostName '$($entry.Name -replace "'", "''")' | ConvertTo-Json -Depth 6 -Compress
"@
                $encCmd = ConvertTo-EncodedPsCommand -Script $remoteScript -Shell 'powershell'
                $sshArgs = "-o BatchMode=yes -o ConnectTimeout=6 $($resolved.Alias) `"$encCmd`""
                $sshRes = Invoke-QuickProcess -FilePath 'ssh.exe' -Arguments $sshArgs -TimeoutMs 20000
            }
            if ($sshRes.TimedOut -or $sshRes.ExitCode -ne 0 -or [string]::IsNullOrWhiteSpace($sshRes.Stdout)) {
                $note = 'ssh_query_failed'
                if ($sshRes.TimedOut) { $note = 'ssh_query_timeout' }
                $results += (New-OfflineHostCapability -HostName $entry.Name -Note $note)
                continue
            }

            try {
                $jsonLine = ($sshRes.Stdout.Trim() -split "`r?`n") | Where-Object { $_.Trim().StartsWith('{') } | Select-Object -Last 1
                if ([string]::IsNullOrWhiteSpace($jsonLine)) { throw 'no_json_output' }
                $peerObj = $jsonLine | ConvertFrom-Json
                if ($null -ne $peerObj.PSObject.Properties['transport']) {
                    $peerObj.transport = $resolved.Transport
                }
                else {
                    $peerObj | Add-Member -NotePropertyName 'transport' -NotePropertyValue $resolved.Transport -Force
                }
                $results += $peerObj
            }
            catch {
                $results += (New-OfflineHostCapability -HostName $entry.Name -Note 'remote_json_parse_failed')
            }
        }
    }

    # Detect shared accounts across hosts without double-counting quota
    $engineNames = @('agy', 'claude', 'cursor')
    foreach ($en in $engineNames) {
        $byAcct = @{}
        foreach ($hostObj in $results) {
            $enginesObj = Get-ObjectPropertyValue -Object $hostObj -Names @('engines') -Default $null
            $eng = Get-ObjectPropertyValue -Object $enginesObj -Names @($en) -Default $null
            if ($null -eq $eng) { continue }
            $acct = [string](Get-ObjectPropertyValue -Object $eng -Names @('accountKey') -Default '')
            if ([string]::IsNullOrWhiteSpace($acct)) { continue }
            if (-not $byAcct.ContainsKey($acct)) {
                $byAcct[$acct] = @()
            }
            $byAcct[$acct] += [string](Get-ObjectPropertyValue -Object $hostObj -Names @('host') -Default '')
        }

        foreach ($acct in $byAcct.Keys) {
            $hostList = @($byAcct[$acct] | Select-Object -Unique)
            if ($hostList.Count -le 1) { continue }
            foreach ($hostObj in $results) {
                $hName = [string](Get-ObjectPropertyValue -Object $hostObj -Names @('host') -Default '')
                $enginesObj = Get-ObjectPropertyValue -Object $hostObj -Names @('engines') -Default $null
                $eng = Get-ObjectPropertyValue -Object $enginesObj -Names @($en) -Default $null
                if ($null -eq $eng) { continue }
                $thisAcct = [string](Get-ObjectPropertyValue -Object $eng -Names @('accountKey') -Default '')
                if ($thisAcct -ne $acct) { continue }
                $others = @($hostList | Where-Object { $_ -ne $hName })
                if ($null -ne $eng.PSObject.Properties['sharedWith']) {
                    $eng.sharedWith = $others
                }
                else {
                    $eng | Add-Member -NotePropertyName 'sharedWith' -NotePropertyValue $others -Force
                }
                $shareNote = 'sharedWith=' + ($others -join ',')
                $curNote = [string](Get-ObjectPropertyValue -Object $eng -Names @('note') -Default '')
                if ($curNote -notlike "*sharedWith=*") {
                    if ([string]::IsNullOrWhiteSpace($curNote)) {
                        $eng.note = $shareNote
                    }
                    else {
                        $eng.note = "$curNote;$shareNote"
                    }
                }
            }
        }
    }

    try {
        if (-not (Test-Path -LiteralPath $stateDir)) {
            [void](New-Item -ItemType Directory -Path $stateDir -Force)
        }
        $jsonOut = ConvertTo-Json -InputObject @($results) -Depth 8
        [System.IO.File]::WriteAllText($cachePath, $jsonOut, (New-Object System.Text.UTF8Encoding($false)))
    }
    catch {}

    return @($results)
}

function Select-AgentTarget {
    param(
        [AllowEmptyCollection()]
        [object[]]$Capabilities = @(),
        [string]$PreferredHost = 'auto',
        [string]$PreferredEngine = 'auto'
    )
    $excludedStates = @('NOT_INSTALLED', 'NOT_LOGGED_IN', 'OFFLINE', 'AUTH_EXPIRED', 'RATE_LIMITED')
    $enginePriorityMap = @{
        'claude' = 1
        'agy'    = 2
        'cursor' = 3
    }
    $transportPriorityMap = @{
        'local'     = 0
        'lan'       = 1
        'tailscale' = 2
    }

    $prefHostNorm = $PreferredHost.Trim().ToLowerInvariant()
    if ($prefHostNorm.Length -gt 3 -and $prefHostNorm.EndsWith('-ts')) {
        $prefHostNorm = $prefHostNorm.Substring(0, $prefHostNorm.Length - 3)
    }
    $prefEngNorm = $PreferredEngine.Trim().ToLowerInvariant()

    $allCandidates = @()
    $eligible = @()

    foreach ($item in @($Capabilities)) {
        if ($null -eq $item) { continue }
        $hostName = [string](Get-ObjectPropertyValue -Object $item -Names @('host', 'hostName') -Default '')
        $transport = ([string](Get-ObjectPropertyValue -Object $item -Names @('transport') -Default 'lan')).ToLowerInvariant()
        $enginesObj = Get-ObjectPropertyValue -Object $item -Names @('engines') -Default $null

        if ($null -eq $enginesObj) { continue }

        $engineKeys = @()
        if ($enginesObj -is [System.Collections.IDictionary]) {
            foreach ($k in $enginesObj.Keys) { $engineKeys += [string]$k }
        }
        else {
            foreach ($p in $enginesObj.PSObject.Properties) { $engineKeys += [string]$p.Name }
        }

        foreach ($engNameRaw in $engineKeys) {
            $engName = $engNameRaw.ToLowerInvariant()
            $eng = Get-ObjectPropertyValue -Object $enginesObj -Names @($engNameRaw) -Default $null
            if ($null -eq $eng) { continue }

            $state = ([string](Get-ObjectPropertyValue -Object $eng -Names @('state') -Default 'UNKNOWN')).ToUpperInvariant()
            $five = ConvertTo-NullableDouble (Get-ObjectPropertyValue -Object $eng -Names @('fiveHourPct', 'five_hour_pct') -Default $null)
            $week = ConvertTo-NullableDouble (Get-ObjectPropertyValue -Object $eng -Names @('weekPct', 'week_pct') -Default $null)
            $plan = [string](Get-ObjectPropertyValue -Object $eng -Names @('plan') -Default '')
            $note = [string](Get-ObjectPropertyValue -Object $eng -Names @('note') -Default '')
            $acct = [string](Get-ObjectPropertyValue -Object $eng -Names @('accountKey') -Default '')

            # modelHint=lighter only applies when a capability record carries real Claude usage percentages.
            # The built-in probes (Get-ClaudeCapability, Linux probe) do not query Claude quota and report
            # note=quota_not_queried with null percentages, so for them the hint always stays 'default'.
            $modelHint = 'default'
            if ($engName -eq 'claude' -and (($null -ne $five -and $five -ge 95) -or ($null -ne $week -and $week -ge 95))) {
                $modelHint = 'lighter'
            }

            $engPrio = 9
            if ($enginePriorityMap.ContainsKey($engName)) {
                $engPrio = $enginePriorityMap[$engName]
            }
            $trPrio = 3
            if ($transportPriorityMap.ContainsKey($transport)) {
                $trPrio = $transportPriorityMap[$transport]
            }

            $usageScore = 100.0
            if ($null -ne $five -or $null -ne $week) {
                $fVal = 0.0
                $wVal = 0.0
                if ($null -ne $five) { $fVal = $five }
                if ($null -ne $week) { $wVal = $week }
                $usageScore = [Math]::Max($fVal, $wVal)
            }

            $cand = [PSCustomObject]@{
                Host              = $hostName
                Engine            = $engName
                Transport         = $transport
                State             = $state
                Plan              = $plan
                FiveHourPct       = $five
                WeekPct           = $week
                AccountKey        = $acct
                ModelHint         = $modelHint
                Note              = $note
                EnginePriority    = $engPrio
                TransportPriority = $trPrio
                UsageScore        = $usageScore
                Eligible          = $true
                ExcludeReason     = ''
            }

            if ($excludedStates -contains $state) {
                $cand.Eligible = $false
                $cand.ExcludeReason = "state=$state"
            }
            elseif ($null -ne $five -and $five -ge 99) {
                $cand.Eligible = $false
                $cand.ExcludeReason = "fiveHourPct=$five"
            }
            elseif ($null -ne $week -and $week -ge 99) {
                $cand.Eligible = $false
                $cand.ExcludeReason = "weekPct=$week"
            }
            elseif ($prefHostNorm -ne 'auto' -and $hostName.ToLowerInvariant() -ne $prefHostNorm) {
                $cand.Eligible = $false
                $cand.ExcludeReason = "host_mismatch"
            }
            elseif ($prefEngNorm -ne 'auto' -and $engName -ne $prefEngNorm) {
                $cand.Eligible = $false
                $cand.ExcludeReason = "engine_mismatch"
            }

            $allCandidates += $cand
            if ($cand.Eligible) {
                $eligible += $cand
            }
        }
    }

    if ($eligible.Count -eq 0) {
        return [PSCustomObject]@{
            Selected   = $false
            Host       = $null
            Engine     = $null
            Transport  = $null
            ModelHint  = 'default'
            Reason     = 'no_eligible_candidate'
            Candidates = @($allCandidates)
        }
    }

    $sorted = @($eligible | Sort-Object -Property @(
        @{ Expression = { $_.EnginePriority }; Ascending = $true },
        @{ Expression = { $_.TransportPriority }; Ascending = $true },
        @{ Expression = { $_.UsageScore }; Ascending = $true },
        @{ Expression = { $_.Host }; Ascending = $true }
    ))
    $best = $sorted[0]
    $reason = "engine=$($best.Engine);host=$($best.Host);transport=$($best.Transport);usage=$($best.UsageScore);modelHint=$($best.ModelHint)"
    return [PSCustomObject]@{
        Selected   = $true
        Host       = $best.Host
        Engine     = $best.Engine
        Transport  = $best.Transport
        ModelHint  = $best.ModelHint
        Reason     = $reason
        Candidates = @($sorted)
    }
}

function Build-AgentCommand {
    param(
        [Parameter(Mandatory = $true)]
        [ValidateSet('agy', 'claude', 'cursor')]
        [string]$Engine,
        [Parameter(Mandatory = $true)]
        [string]$Prompt,
        [string]$Cwd = '',
        [switch]$AllowWrite,
        [ValidateSet('default', 'lighter')]
        [string]$ModelHint = 'default',
        [ValidateSet('windows', 'linux')]
        [string]$Platform = 'windows',
        # Windows only: the generated script reads the prompt from its standard input (UTF-8, BOM tolerated)
        # instead of embedding it. Callers must then write the prompt bytes to the process stdin. This keeps
        # long prompts off the command line (cmd.exe 8191 / CreateProcess 32767 limits).
        [switch]$PromptFromStdin
    )
    $promptB64 = [Convert]::ToBase64String([System.Text.Encoding]::UTF8.GetBytes($Prompt))
    $modelFlag = ''
    if ($Engine -eq 'claude' -and $ModelHint -eq 'lighter') { $modelFlag = ' --model sonnet' }

    if ($Platform -eq 'linux') {
        $parts = @()
        $parts += 'export PATH=\"\$HOME/.local/bin:\$HOME/.npm-global/bin:/usr/local/bin:\$PATH\";'
        $parts += ('PROMPT=\$(printf ''%s'' ''' + $promptB64 + ''' | base64 -d; printf x);')
        $parts += 'PROMPT=\${PROMPT%x};'

        $execPrefix = ''
        if (-not [string]::IsNullOrWhiteSpace($Cwd)) {
            $cwdB64 = [Convert]::ToBase64String([System.Text.Encoding]::UTF8.GetBytes($Cwd))
            $parts += ('CWD=\$(printf ''%s'' ''' + $cwdB64 + ''' | base64 -d; printf x);')
            $parts += 'CWD=\${CWD%x};'
            $execPrefix = 'cd -- \"\$CWD\" && '
        }

        $cmdCore = ''
        switch ($Engine) {
            'agy' {
                $cmdCore = 'agy -p \"\$PROMPT\" --output-format json'
            }
            'claude' {
                $permMode = 'plan'
                if ($AllowWrite) { $permMode = 'acceptEdits' }
                $cmdCore = 'claude -p \"\$PROMPT\" --output-format json --permission-mode ' + $permMode + $modelFlag
            }
            'cursor' {
                $forceFlag = ''
                if ($AllowWrite) { $forceFlag = ' --force' }
                $cmdCore = 'cursor-agent -p \"\$PROMPT\" --output-format json' + $forceFlag
            }
        }

        $inner = ($parts -join ' ') + ' ' + $execPrefix + $cmdCore
        return ('bash -lc "' + $inner + '"')
    }

    $lines = @()
    $lines += "`$ErrorActionPreference = 'Stop'"
    $lines += "[Console]::OutputEncoding = [System.Text.Encoding]::UTF8"
    if ($PromptFromStdin) {
        $lines += "`$stdinBuf = New-Object System.IO.MemoryStream"
        $lines += "[Console]::OpenStandardInput().CopyTo(`$stdinBuf)"
        $lines += "`$stdinBytes = `$stdinBuf.ToArray()"
        $lines += "`$stdinOff = 0"
        $lines += "if (`$stdinBytes.Length -ge 3 -and `$stdinBytes[0] -eq 0xEF -and `$stdinBytes[1] -eq 0xBB -and `$stdinBytes[2] -eq 0xBF) { `$stdinOff = 3 }"
        $lines += "`$promptText = [System.Text.Encoding]::UTF8.GetString(`$stdinBytes, `$stdinOff, `$stdinBytes.Length - `$stdinOff)"
    }
    else {
        $lines += "`$promptText = [System.Text.Encoding]::UTF8.GetString([Convert]::FromBase64String('$promptB64'))"
    }

    if (-not [string]::IsNullOrWhiteSpace($Cwd)) {
        $cwdB64 = [Convert]::ToBase64String([System.Text.Encoding]::UTF8.GetBytes($Cwd))
        $lines += "`$targetCwd = [System.Text.Encoding]::UTF8.GetString([Convert]::FromBase64String('$cwdB64'))"
        $lines += "Set-Location -LiteralPath `$targetCwd"
    }

    if ($Engine -eq 'agy' -or $Engine -eq 'cursor') {
        # M-4: agy / cursor-agent take the prompt as an argument. Never hand it to PowerShell 5.1 native
        # argument passing (splits on '"') nor to cmd.exe via a .cmd shim (runs '&' commands).
        $lines += (Get-SafeNativeLaunchScript)
    }

    switch ($Engine) {
        'agy' {
            $lines += "exit (Invoke-SafeNative -N 'agy' -A @('-p', `$promptText, '--output-format', 'json'))"
        }
        'claude' {
            $permMode = 'plan'
            if ($AllowWrite) { $permMode = 'acceptEdits' }
            # claude -p reads the prompt from stdin when no prompt argument is given. Piping avoids
            # Windows PowerShell 5.1 native-argument quoting, which corrupts prompts containing '"'.
            $lines += "`$OutputEncoding = New-Object System.Text.UTF8Encoding(`$false)"
            $lines += "`$promptText | & claude -p --output-format json --permission-mode $permMode$modelFlag"
        }
        'cursor' {
            $cursorArgs = "@('-p', `$promptText, '--output-format', 'json')"
            if ($AllowWrite) { $cursorArgs = "@('-p', `$promptText, '--output-format', 'json', '--force')" }
            $lines += "exit (Invoke-SafeNative -N 'cursor-agent' -A $cursorArgs)"
        }
    }

    $lines += "exit `$LASTEXITCODE"
    return ($lines -join "`n")
}

function Get-SafeNativeLaunchScript {
    # Script fragment (M-4) defining Invoke-SafeNative: resolves a CLI to a real executable and starts it
    # with System.Diagnostics.Process and MSVCRT/CommandLineToArgvW quoting, so every list item stays one argv
    # entry. npm-style .cmd shims are bypassed by launching node.exe on the shim's target script. Other
    # .cmd/.bat launchers are only used when no argument holds a character cmd.exe would interpret.
    # Kept compact: Windows targets receive this script on the 8191-char cmd.exe command line (-EncodedCommand).
    return @'
function QA([string]$v){if($v.Length -gt 0 -and $v -notmatch '[\s"]'){return $v};$v=[regex]::Replace($v,'(\\*)"',{param($m)($m.Groups[1].Value*2)+'\"'});$v=[regex]::Replace($v,'(\\+)$',{param($m)$m.Groups[1].Value*2});'"'+$v+'"'}
function Invoke-SafeNative([string]$N,[string[]]$A){
$w=$false;$c=Get-Command $N -CommandType Application -EA 0|Select-Object -First 1;if(!$c){throw "$N not found on PATH"}
$f=[string]$c.Source;$x=[IO.Path]::GetExtension($f).ToLowerInvariant()
if($x -eq '.cmd' -or $x -eq '.bat'){$d=Split-Path -Parent $f;$m=[regex]::Match([IO.File]::ReadAllText($f),'"%~?dp0%?\\?([^"%]+\.[cm]?js)"');$j=$null;if($m.Success){$j=Join-Path $d $m.Groups[1].Value}
if($j -and (Test-Path -LiteralPath $j)){$nd=Join-Path $d 'node.exe';if(!(Test-Path -LiteralPath $nd)){$nd=[string](Get-Command node.exe -CommandType Application -EA 0|Select-Object -First 1).Source};if(!$nd){throw 'node.exe not found'};$A=@($j)+$A;$f=$nd}
else{foreach($q in $A){if($q -match '["%!^&|<>\r\n]'){throw "$N is a cmd.exe launcher ($f); refusing an argument with cmd.exe metacharacters"}};$w=$true}}
$s=(($A|ForEach-Object{QA $_}) -join ' ');if($w){$s='/d /s /c "'+(QA $f)+' '+$s+'"';$f=$env:ComSpec}
$i=New-Object Diagnostics.ProcessStartInfo;$i.FileName=$f;$i.Arguments=$s;$i.UseShellExecute=$false;$i.WorkingDirectory=(Get-Location).ProviderPath
$p=[Diagnostics.Process]::Start($i);$p.WaitForExit();$p.ExitCode}
'@
}

function Get-HubRecoveryReadiness {
    # Can this hub be recovered from outside after a reboot, with nobody in front of it? Read-only, no admin needed.
    # Every item must be ok: one missing link (for example no stored RustDesk password) means a locked-out hub.
    param(
        [Parameter(Mandatory = $true)][bool]$PasswordStored,
        [string]$Root = (Get-BridgeRoot),
        [int]$Port = 8766
    )
    $items = New-Object System.Collections.Generic.List[object]
    $add = {
        param([string]$Id, [bool]$Ok, [string]$Label)
        $items.Add([PSCustomObject]@{ id = $Id; ok = $Ok; label = $Label })
    }

    & $add 'rustdesk-password' $PasswordStored 'RustDesk permanent password is stored'

    $rd = Get-Service -Name 'RustDesk' -ErrorAction SilentlyContinue
    & $add 'rustdesk-service' ($null -ne $rd -and $rd.Status -eq 'Running' -and $rd.StartType -eq 'Automatic') 'RustDesk service is running and starts automatically'

    $ts = Get-Service -Name 'Tailscale' -ErrorAction SilentlyContinue
    & $add 'tailscale-service' ($null -ne $ts -and $ts.Status -eq 'Running' -and $ts.StartType -eq 'Automatic') 'Tailscale service is running and starts automatically'

    $unattended = $false
    $connected = $false
    $tsExe = Join-Path $env:ProgramFiles 'Tailscale\tailscale.exe'
    if (Test-Path -LiteralPath $tsExe) {
        try {
            $prefs = (& $tsExe debug prefs 2>$null | Out-String) | ConvertFrom-Json
            $unattended = [bool](Get-ObjectPropertyValue -Object $prefs -Names @('ForceDaemon') -Default $false)
        } catch { $unattended = $false }
        try {
            $tsState = (& $tsExe status --json --peers=false 2>$null | Out-String) | ConvertFrom-Json
            $connected = ([string](Get-ObjectPropertyValue -Object $tsState -Names @('BackendState') -Default '')) -eq 'Running'
            $expiry = Get-ObjectPropertyValue -Object (Get-ObjectPropertyValue -Object $tsState -Names @('Self')) -Names @('KeyExpiry')
            # An expired key locks everyone out, so it has to be renewed at least 14 days ahead.
            if ($null -ne $expiry -and ([datetime]$expiry).ToUniversalTime() -lt [datetime]::UtcNow.AddDays(14)) { $connected = $false }
        } catch { $connected = $false }
    }
    & $add 'tailscale-connected' $connected 'Tailscale is logged in and its key is valid for 14 more days'
    & $add 'tailscale-unattended' $unattended 'Tailscale connects before anyone logs in (unattended mode)'

    $autostart = $false
    $lnk = Join-Path ([Environment]::GetFolderPath('Startup')) 'MeshDeck Hub.lnk'
    if (Test-Path -LiteralPath $lnk) {
        try {
            $sc = (New-Object -ComObject WScript.Shell).CreateShortcut($lnk)
            $scArgs = [string]$sc.Arguments
            $autostart = ($scArgs.IndexOf((Join-Path $Root 'dashboard\server.ps1'), [System.StringComparison]::OrdinalIgnoreCase) -ge 0) -and ($scArgs -match "-Port $Port\s*$")
        } catch { $autostart = $false }
    }
    & $add 'hub-autostart' $autostart 'The hub starts automatically at login'

    return $items.ToArray()
}

Export-ModuleMember -Function @(
    'Get-HubRecoveryReadiness',
    'Get-BridgeRoot',
    'Get-BridgeHosts',
    'Get-NormalizedHosts',
    'Test-TcpPort',
    'Resolve-BridgeHost',
    'Get-LocalCapabilities',
    'Get-AllCapabilities',
    'Select-AgentTarget',
    'Build-AgentCommand',
    'ConvertTo-EncodedPsCommand',
    'Get-HubHost',
    'Get-HubDashboardPort',
    'Test-IsSelfHost',
    'Resolve-SelfHostId',
    'ConvertTo-HostId',
    'Get-HubEndpoint',
    'Get-PeerRootCandidatesScript'
)
