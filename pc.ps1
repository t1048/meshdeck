param(
    [Parameter(Position = 0)]
    [string]$Command = 'help',
    [Parameter(ValueFromRemainingArguments = $true)]
    [string[]]$Rest = @()
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$script:BridgeRoot = $PSScriptRoot
$script:ModulePath = Join-Path (Join-Path $script:BridgeRoot 'lib') 'Capability.psm1'
Import-Module $script:ModulePath -Force -DisableNameChecking | Out-Null

function Get-Utf8NoBom {
    return (New-Object System.Text.UTF8Encoding($false))
}

function Write-Utf8File {
    param(
        [string]$Path,
        [string]$Content
    )
    $dir = Split-Path -Parent $Path
    if (-not [string]::IsNullOrWhiteSpace($dir) -and -not (Test-Path -LiteralPath $dir)) {
        [void](New-Item -ItemType Directory -Path $dir -Force)
    }
    [System.IO.File]::WriteAllText($Path, $Content, (Get-Utf8NoBom))
}

function Read-Utf8File {
    param(
        [string]$Path
    )
    if (-not (Test-Path -LiteralPath $Path)) { return '' }
    return [System.IO.File]::ReadAllText($Path, [System.Text.Encoding]::UTF8)
}

function Get-PreferredPowerShell {
    $pwsh = Get-Command -Name 'pwsh' -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($null -ne $pwsh) { return $pwsh.Source }
    return 'powershell.exe'
}

function Get-LocalHostNameKey {
    param(
        [object]$Hosts
    )
    $comp = $env:COMPUTERNAME
    if ([string]::IsNullOrWhiteSpace($comp)) { $comp = 'localhost' }
    if ($null -ne $Hosts) {
        foreach ($e in @(Get-NormalizedHosts -Hosts $Hosts)) {
            if ([string]::Equals($e.Hostname, $comp, [System.StringComparison]::OrdinalIgnoreCase)) {
                return $e.Name
            }
        }
    }
    return $comp.ToLowerInvariant()
}

function Split-RemoteSpec {
    param(
        [Parameter(Mandatory = $true)]
        [string]$Spec
    )
    $idx = $Spec.IndexOf(':')
    if ($idx -gt 1) {
        $hostPart = $Spec.Substring(0, $idx)
        $pathPart = $Spec.Substring($idx + 1)
        if ($hostPart -match '^[A-Za-z0-9._-]+$' -and -not [string]::IsNullOrWhiteSpace($pathPart)) {
            return [PSCustomObject]@{
                IsRemote = $true
                Host     = $hostPart
                Path     = $pathPart
            }
        }
    }
    return [PSCustomObject]@{
        IsRemote = $false
        Host     = ''
        Path     = $Spec
    }
}

function Invoke-SshScript {
    param(
        [Parameter(Mandatory = $true)]
        [string]$Alias,
        [Parameter(Mandatory = $true)]
        [string]$Script,
        [int]$ConnectTimeout = 8,
        [int]$TimeoutMs = 120000
    )
    $encCmd = ConvertTo-EncodedPsCommand -Script $Script -Shell 'powershell'
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = 'ssh.exe'
    $psi.Arguments = "-o BatchMode=yes -o ConnectTimeout=$ConnectTimeout $Alias `"$encCmd`""
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.StandardOutputEncoding = [System.Text.Encoding]::UTF8
    $psi.StandardErrorEncoding = [System.Text.Encoding]::UTF8

    $proc = New-Object System.Diagnostics.Process
    $proc.StartInfo = $psi
    try {
        [void]$proc.Start()
        $outTask = $proc.StandardOutput.ReadToEndAsync()
        $errTask = $proc.StandardError.ReadToEndAsync()
        $done = $proc.WaitForExit($TimeoutMs)
        if (-not $done) {
            try { $proc.Kill() } catch {}
            return [PSCustomObject]@{
                ExitCode = 124
                Stdout   = ''
                Stderr   = "SSH command timed out after ${TimeoutMs}ms"
                TimedOut = $true
            }
        }
        $proc.WaitForExit()
        return [PSCustomObject]@{
            ExitCode = $proc.ExitCode
            Stdout   = $outTask.GetAwaiter().GetResult()
            Stderr   = $errTask.GetAwaiter().GetResult()
            TimedOut = $false
        }
    }
    finally {
        $proc.Dispose()
    }
}

function Get-ResolvedHostPlatform {
    param([object]$Resolved)
    if ($null -eq $Resolved) { return 'windows' }
    if ($null -ne $Resolved.PSObject.Properties['Platform'] -and -not [string]::IsNullOrWhiteSpace([string]$Resolved.Platform)) {
        $v = ([string]$Resolved.Platform).Trim().ToLowerInvariant()
        if ($v -eq 'linux' -or $v -eq 'windows') { return $v }
    }
    if ($null -ne $Resolved.PSObject.Properties['Config'] -and $null -ne $Resolved.Config) {
        foreach ($propName in @('Platform', 'platform')) {
            $p = $Resolved.Config.PSObject.Properties[$propName]
            if ($null -ne $p -and -not [string]::IsNullOrWhiteSpace([string]$p.Value)) {
                $v = ([string]$p.Value).Trim().ToLowerInvariant()
                if ($v -eq 'linux' -or $v -eq 'windows') { return $v }
            }
        }
    }
    return 'windows'
}

function Get-ResolvedHostIdeSsh {
    param([object]$Resolved)
    if ($null -eq $Resolved) { return $false }
    if ($null -ne $Resolved.PSObject.Properties['AntigravityRemoteSsh'] -and $null -ne $Resolved.AntigravityRemoteSsh) {
        return [bool]$Resolved.AntigravityRemoteSsh
    }
    if ($null -ne $Resolved.PSObject.Properties['Config'] -and $null -ne $Resolved.Config) {
        foreach ($propName in @('AntigravityRemoteSsh', 'antigravityRemoteSsh')) {
            $p = $Resolved.Config.PSObject.Properties[$propName]
            if ($null -ne $p -and $null -ne $p.Value) {
                return [bool]$p.Value
            }
        }
    }
    return ((Get-ResolvedHostPlatform -Resolved $Resolved) -eq 'linux')
}

function Split-PosixPath {
    param([Parameter(Mandatory = $true)][string]$Path)
    $norm = $Path -replace '\\', '/'
    if ($norm.Length -gt 1) { $norm = $norm.TrimEnd('/') }
    $idx = $norm.LastIndexOf('/')
    if ($idx -lt 0) {
        return [PSCustomObject]@{ Parent = '.'; Leaf = $norm }
    }
    if ($idx -eq 0) {
        return [PSCustomObject]@{ Parent = '/'; Leaf = $norm.Substring(1) }
    }
    return [PSCustomObject]@{ Parent = $norm.Substring(0, $idx); Leaf = $norm.Substring($idx + 1) }
}

function Join-PosixPath {
    param(
        [string]$Parent,
        [string]$Leaf
    )
    $p = ($Parent -replace '\\', '/')
    if ($p.Length -gt 1) { $p = $p.TrimEnd('/') }
    if ([string]::IsNullOrEmpty($p) -or $p -eq '/') { return '/' + $Leaf }
    if ($p -eq '.') { return $Leaf }
    return "$p/$Leaf"
}

function ConvertTo-PosixSingleQuoted {
    param([string]$Value)
    return "'" + ($Value -replace "'", "'\''") + "'"
}

function Invoke-SshBashScript {
    param(
        [Parameter(Mandatory = $true)]
        [string]$Alias,
        [Parameter(Mandatory = $true)]
        [string]$Script,
        [int]$ConnectTimeout = 8,
        [int]$TimeoutMs = 120000
    )
    $lfScript = $Script -replace "`r`n", "`n"
    $b64 = [Convert]::ToBase64String([System.Text.Encoding]::UTF8.GetBytes($lfScript))
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = 'ssh.exe'
    $psi.Arguments = "-o BatchMode=yes -o ConnectTimeout=$ConnectTimeout $Alias `"bash -lc 'printf %s $b64 | base64 -d | bash'`""
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.StandardOutputEncoding = [System.Text.Encoding]::UTF8
    $psi.StandardErrorEncoding = [System.Text.Encoding]::UTF8

    $proc = New-Object System.Diagnostics.Process
    $proc.StartInfo = $psi
    try {
        [void]$proc.Start()
        $outTask = $proc.StandardOutput.ReadToEndAsync()
        $errTask = $proc.StandardError.ReadToEndAsync()
        $done = $proc.WaitForExit($TimeoutMs)
        if (-not $done) {
            try { $proc.Kill() } catch {}
            return [PSCustomObject]@{
                ExitCode = 124
                Stdout   = ''
                Stderr   = "SSH bash command timed out after ${TimeoutMs}ms"
                TimedOut = $true
            }
        }
        $proc.WaitForExit()
        return [PSCustomObject]@{
            ExitCode = $proc.ExitCode
            Stdout   = $outTask.GetAwaiter().GetResult()
            Stderr   = $errTask.GetAwaiter().GetResult()
            TimedOut = $false
        }
    }
    finally {
        $proc.Dispose()
    }
}

function Invoke-LocalScript {
    param(
        [Parameter(Mandatory = $true)]
        [string]$Script,
        [int]$TimeoutMs = 120000
    )
    $bytes = [System.Text.Encoding]::Unicode.GetBytes($Script)
    $b64 = [Convert]::ToBase64String($bytes)
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = (Get-PreferredPowerShell)
    $psi.Arguments = "-NoProfile -NonInteractive -ExecutionPolicy Bypass -EncodedCommand $b64"
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.StandardOutputEncoding = [System.Text.Encoding]::UTF8
    $psi.StandardErrorEncoding = [System.Text.Encoding]::UTF8

    $proc = New-Object System.Diagnostics.Process
    $proc.StartInfo = $psi
    try {
        [void]$proc.Start()
        $outTask = $proc.StandardOutput.ReadToEndAsync()
        $errTask = $proc.StandardError.ReadToEndAsync()
        $done = $proc.WaitForExit($TimeoutMs)
        if (-not $done) {
            try { $proc.Kill() } catch {}
            return [PSCustomObject]@{
                ExitCode = 124
                Stdout   = ''
                Stderr   = "Local command timed out after ${TimeoutMs}ms"
                TimedOut = $true
            }
        }
        $proc.WaitForExit()
        return [PSCustomObject]@{
            ExitCode = $proc.ExitCode
            Stdout   = $outTask.GetAwaiter().GetResult()
            Stderr   = $errTask.GetAwaiter().GetResult()
            TimedOut = $false
        }
    }
    finally {
        $proc.Dispose()
    }
}

function Show-Help {
    $helpText = @"
MeshDeck CLI (pc.ps1) - Windows + Linux Fleet

Usage:
  pc status
  pc sh <host> [-- <command...>]
  pc ps <windows-host> <scriptBlockText>
  pc push <localPath> <host>:<remotePath>
  pc pull <host>:<remotePath> <localPath>
  pc agent <host|auto> -Engine <agy|claude|cursor|auto> -Prompt <text> [-Cwd <path>] [-AllowWrite] [-Background] [-UseRunner] [-Json] [-TimeoutSec <sec>]
  pc ide <linux-host> [remotePath]
  pc runs
  pc wait <runId> [-TimeoutSec <sec>]
  pc logs <runId>
  pc quota [-Fresh] [-Json]
  pc gui <host> [-Rdp] [-Force] [-NoAutoProvision]
  pc gui-pw setup <host> [-Rotate] [-Password <pw>]
  pc gui-pw show <host> [-Copy]
  pc gui-pw list
  pc doctor [host]
  pc wake <host>
  pc help

Examples:
  pc status
  pc quota -Fresh
  pc sh win-peer -- hostname
  pc sh linux-peer -- uname -a
  pc ps win-peer "Get-Process | Select-Object -First 5"
  pc push .\file.txt win-peer:C:\Temp\file.txt
  pc push .\file.txt linux-peer:/tmp/file.txt
  pc pull linux-peer:/tmp/dir .\dir
  pc agent auto -Engine auto -Prompt "Summarize repo status"
  pc agent win-peer -Engine claude -Prompt "Fix bug" -Cwd C:\repo -AllowWrite -UseRunner
  pc agent linux-peer -Engine claude -Prompt "Review repo" -Cwd /home/user/repo
  pc ide linux-peer /home/user/repo
  pc gui win-peer -Rdp
  pc gui-pw setup win-peer
  pc gui-pw list
  pc wake win-peer
"@
    Write-Output $helpText
}

function Invoke-Status {
    $hosts = Get-BridgeHosts
    $localKey = Get-LocalHostNameKey -Hosts $hosts
    $entries = @(Get-NormalizedHosts -Hosts $hosts)

    Write-Output "=== Bridge Hosts (local: $localKey) ==="
    Write-Output ("{0,-12} {1,-8} {2,-7} {3,-10} {4,-12} {5,-16} {6,-9} {7}" -f 'HOST', 'PLATFORM', 'IDE-SSH', 'STATE', 'ALIAS', 'ADDR', 'TRANSPORT', 'REACHABLE')
    foreach ($e in $entries) {
        $plat = if ([string]::IsNullOrWhiteSpace($e.Platform)) { 'windows' } else { $e.Platform.ToLowerInvariant() }
        $ideCol = if ($e.AntigravityRemoteSsh) { 'YES' } else { '-' }
        if ([string]::Equals($e.Name, $localKey, [System.StringComparison]::OrdinalIgnoreCase)) {
            Write-Output ("{0,-12} {1,-8} {2,-7} {3,-10} {4,-12} {5,-16} {6,-9} {7}" -f $e.Name, $plat, $ideCol, 'LOCAL', '-', $e.LanIp, 'local', 'True')
            continue
        }
        $resolved = Resolve-BridgeHost -Target $e.Name -Hosts $hosts
        $sshState = 'N/A'
        if ($resolved.Reachable) {
            if ($plat -eq 'linux') {
                $probe = Invoke-SshBashScript -Alias $resolved.Alias -Script 'echo OK' -ConnectTimeout 4 -TimeoutMs 10000
            }
            else {
                $probe = Invoke-SshScript -Alias $resolved.Alias -Script 'Write-Output OK' -ConnectTimeout 4 -TimeoutMs 10000
            }
            if ($probe.ExitCode -eq 0 -and $probe.Stdout.Trim() -match 'OK') {
                $sshState = 'SSH_OK'
            }
            else {
                $sshState = 'SSH_FAIL'
            }
        }
        else {
            $sshState = 'OFFLINE'
        }
        Write-Output ("{0,-12} {1,-8} {2,-7} {3,-10} {4,-12} {5,-16} {6,-9} {7}" -f $e.Name, $plat, $ideCol, $sshState, $resolved.Alias, $resolved.Address, $resolved.Transport, $resolved.Reachable)
    }

    $cachePath = Join-Path (Join-Path $script:BridgeRoot 'state') 'capabilities.json'
    Write-Output ""
    Write-Output "=== Cached Agent States ==="
    if (Test-Path -LiteralPath $cachePath) {
        try {
            $fi = Get-Item -LiteralPath $cachePath
            Write-Output ("cache: {0} (updated {1})" -f $cachePath, $fi.LastWriteTime.ToString('yyyy-MM-dd HH:mm:ss'))
            $raw = Read-Utf8File -Path $cachePath
            $caps = @($raw | ConvertFrom-Json)
            Write-QuotaTable -Capabilities $caps
        }
        catch {
            Write-Output "Failed to read capabilities cache: $($_.Exception.Message)"
        }
    }
    else {
        Write-Output "(no cache yet; run 'pc quota -Fresh')"
    }
}

function Write-QuotaTable {
    param(
        [object[]]$Capabilities
    )
    Write-Output ("{0,-10} {1,-8} {2,-12} {3,-6} {4,-6} {5,-14} {6}" -f 'HOST', 'ENGINE', 'PLAN', '5H', 'WEEK', 'STATE', 'NOTE')
    foreach ($h in @($Capabilities)) {
        if ($null -eq $h) { continue }
        $hName = [string]$h.host
        foreach ($en in @('claude', 'agy', 'cursor')) {
            $eng = $null
            if ($null -ne $h.engines -and $null -ne $h.engines.PSObject.Properties[$en]) {
                $eng = $h.engines.PSObject.Properties[$en].Value
            }
            if ($null -eq $eng) { continue }
            $plan = if ([string]::IsNullOrWhiteSpace([string]$eng.plan)) { '-' } else { [string]$eng.plan }
            $five = if ($null -eq $eng.fiveHourPct) { '-' } else { "$($eng.fiveHourPct)%" }
            $week = if ($null -eq $eng.weekPct) { '-' } else { "$($eng.weekPct)%" }
            $state = [string]$eng.state
            $note = [string]$eng.note
            Write-Output ("{0,-10} {1,-8} {2,-12} {3,-6} {4,-6} {5,-14} {6}" -f $hName, $en, $plan, $five, $week, $state, $note)
        }
    }
}

function Invoke-Sh {
    param([string[]]$ArgsList)
    if ($ArgsList.Count -lt 1) {
        throw "Usage: pc sh <host> [-- <command...>]"
    }
    $target = $ArgsList[0]
    $resolved = Resolve-BridgeHost -Target $target
    if (-not $resolved.Reachable) {
        Write-Error "Host unreachable: $target"
        exit 1
    }
    $cmdParts = @()
    $startIdx = 1
    if ($ArgsList.Count -gt 1 -and $ArgsList[1] -eq '--') {
        $startIdx = 2
    }
    for ($i = $startIdx; $i -lt $ArgsList.Count; $i++) {
        $cmdParts += $ArgsList[$i]
    }
    if ($cmdParts.Count -eq 0) {
        & ssh.exe $resolved.Alias
        exit $LASTEXITCODE
    }
    else {
        $remoteCmd = ($cmdParts -join ' ')
        & ssh.exe -o BatchMode=yes $resolved.Alias $remoteCmd
        exit $LASTEXITCODE
    }
}

function Invoke-PsRemote {
    param([string[]]$ArgsList)
    if ($ArgsList.Count -lt 2) {
        throw "Usage: pc ps <host> <scriptBlockText>"
    }
    $target = $ArgsList[0]
    $scriptText = ($ArgsList[1..($ArgsList.Count - 1)] -join ' ')
    $resolved = Resolve-BridgeHost -Target $target
    $platform = Get-ResolvedHostPlatform -Resolved $resolved
    if ($platform -eq 'linux') {
        throw "PowerShell remoting ('pc ps') is Windows-only. Host '$($resolved.Host)' is Linux; use 'pc sh $($resolved.Host) -- <cmd>' instead."
    }
    if (-not $resolved.Reachable) {
        Write-Error "Host unreachable: $target"
        exit 1
    }
    $pwsh = Get-Command -Name 'pwsh' -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($null -eq $pwsh) {
        Write-Output "pwsh (PowerShell 7) not found locally; falling back to SSH encoded PowerShell."
        $res = Invoke-SshScript -Alias $resolved.Alias -Script $scriptText -TimeoutMs 120000
        if (-not [string]::IsNullOrEmpty($res.Stdout)) { Write-Output $res.Stdout.TrimEnd() }
        if (-not [string]::IsNullOrEmpty($res.Stderr)) { [Console]::Error.WriteLine($res.Stderr.TrimEnd()) }
        exit $res.ExitCode
    }
    $sbB64 = [Convert]::ToBase64String([System.Text.Encoding]::UTF8.GetBytes($scriptText))
    $aliasEsc = $resolved.Alias -replace "'", "''"
    $wrapper = "`$code = [System.Text.Encoding]::UTF8.GetString([Convert]::FromBase64String('$sbB64')); Invoke-Command -HostName '$aliasEsc' -ScriptBlock ([scriptblock]::Create(`$code))"
    & $pwsh.Source -NoProfile -Command $wrapper
    exit $LASTEXITCODE
}

function Get-RemotePathStats {
    param(
        [string]$Alias,
        [string]$RemotePath
    )
    $pathB64 = [Convert]::ToBase64String([System.Text.Encoding]::UTF8.GetBytes($RemotePath))
    $ps = @"
`$p = [System.Text.Encoding]::UTF8.GetString([Convert]::FromBase64String('$pathB64'))
if (-not (Test-Path -LiteralPath `$p)) { Write-Output 'MISSING'; exit 2 }
`$it = Get-Item -LiteralPath `$p -Force
if (`$it.PSIsContainer) {
    `$files = @(Get-ChildItem -LiteralPath `$p -Recurse -File -Force -ErrorAction SilentlyContinue)
    `$sum = 0L
    foreach (`$f in `$files) { `$sum += [int64]`$f.Length }
    [PSCustomObject]@{ kind = 'dir'; count = `$files.Count; bytes = `$sum; sha256 = '' } | ConvertTo-Json -Compress
} else {
    `$h = (Get-FileHash -LiteralPath `$p -Algorithm SHA256).Hash.ToLowerInvariant()
    [PSCustomObject]@{ kind = 'file'; count = 1; bytes = [int64]`$it.Length; sha256 = `$h } | ConvertTo-Json -Compress
}
"@
    $res = Invoke-SshScript -Alias $Alias -Script $ps -TimeoutMs 60000
    if ($res.ExitCode -ne 0) {
        return $null
    }
    $line = ($res.Stdout.Trim() -split "`r?`n") | Where-Object { $_.Trim().StartsWith('{') } | Select-Object -Last 1
    if ([string]::IsNullOrWhiteSpace($line)) { return $null }
    return ($line | ConvertFrom-Json)
}

function Get-RemoteLinuxPathStats {
    param(
        [string]$Alias,
        [string]$RemotePath
    )
    $pathB64 = [Convert]::ToBase64String([System.Text.Encoding]::UTF8.GetBytes($RemotePath))
    $bashLines = @(
        'set -e'
        "P=`$(printf '%s' '$pathB64' | base64 -d; printf x)"
        'P=${P%x}'
        'if [ ! -e "$P" ]; then echo MISSING; exit 2; fi'
        'if [ -d "$P" ]; then'
        '  CNT=$(find "$P" -type f -printf . | wc -c | tr -d " ")'
        '  BYTES=$(find "$P" -type f -printf "%s\n" | awk "{s+=\$1} END {printf \"%.0f\", s+0}")'
        '  printf "{\"kind\":\"dir\",\"count\":%s,\"bytes\":%s,\"sha256\":\"\"}\n" "$CNT" "$BYTES"'
        'else'
        '  BYTES=$(stat -c "%s" -- "$P")'
        '  HASH=$(sha256sum -- "$P" | awk "{print tolower(\$1)}")'
        '  printf "{\"kind\":\"file\",\"count\":1,\"bytes\":%s,\"sha256\":\"%s\"}\n" "$BYTES" "$HASH"'
        'fi'
    )
    $res = Invoke-SshBashScript -Alias $Alias -Script ($bashLines -join "`n") -TimeoutMs 60000
    if ($res.ExitCode -ne 0) {
        return $null
    }
    $line = ($res.Stdout.Trim() -split "`r?`n") | Where-Object { $_.Trim().StartsWith('{') } | Select-Object -Last 1
    if ([string]::IsNullOrWhiteSpace($line)) { return $null }
    return ($line | ConvertFrom-Json)
}

function Get-LocalPathStats {
    param([string]$LocalPath)
    if (-not (Test-Path -LiteralPath $LocalPath)) { return $null }
    $it = Get-Item -LiteralPath $LocalPath -Force
    if ($it.PSIsContainer) {
        $files = @(Get-ChildItem -LiteralPath $LocalPath -Recurse -File -Force -ErrorAction SilentlyContinue)
        $sum = 0L
        foreach ($f in $files) { $sum += [int64]$f.Length }
        return [PSCustomObject]@{ kind = 'dir'; count = $files.Count; bytes = $sum; sha256 = '' }
    }
    $h = (Get-FileHash -LiteralPath $LocalPath -Algorithm SHA256).Hash.ToLowerInvariant()
    return [PSCustomObject]@{ kind = 'file'; count = 1; bytes = [int64]$it.Length; sha256 = $h }
}

function Quote-CmdArg {
    param([string]$Value)
    return '"' + ($Value -replace '"', '\"') + '"'
}

function Invoke-Push {
    param([string[]]$ArgsList)
    if ($ArgsList.Count -ne 2) {
        throw "Usage: pc push <localPath> <host>:<remotePath>"
    }
    $localPath = $ArgsList[0]
    $spec = Split-RemoteSpec -Spec $ArgsList[1]
    if (-not $spec.IsRemote) {
        throw "Destination must be <host>:<remotePath>"
    }
    if (-not (Test-Path -LiteralPath $localPath)) {
        throw "Local path not found: $localPath"
    }
    $resolvedLocal = (Resolve-Path -LiteralPath $localPath).Path
    $localItem = Get-Item -LiteralPath $resolvedLocal -Force
    $resolvedHost = Resolve-BridgeHost -Target $spec.Host
    if (-not $resolvedHost.Reachable) {
        throw "Host unreachable: $($spec.Host)"
    }

    $platform = Get-ResolvedHostPlatform -Resolved $resolvedHost
    $localStats = Get-LocalPathStats -LocalPath $resolvedLocal
    $remotePath = $spec.Path
    $remotePathB64 = [Convert]::ToBase64String([System.Text.Encoding]::UTF8.GetBytes($remotePath))

    if ($platform -eq 'linux') {
        if ($localItem.PSIsContainer) {
            $prepScript = "P=`$(printf '%s' '$remotePathB64' | base64 -d; printf x); P=`${P%x}; mkdir -p -- `"`$P`""
            $prep = Invoke-SshBashScript -Alias $resolvedHost.Alias -Script $prepScript
            if ($prep.ExitCode -ne 0) { throw "Failed to prepare remote Linux directory: $($prep.Stderr)" }

            $remoteTarCmd = "tar -xf - -C " + (ConvertTo-PosixSingleQuoted -Value $remotePath)
            $pipe = "tar.exe -cf - -C " + (Quote-CmdArg $resolvedLocal) + " . | ssh.exe -o BatchMode=yes " + $resolvedHost.Alias + " " + (Quote-CmdArg $remoteTarCmd)
            & cmd.exe /d /c $pipe
            if ($LASTEXITCODE -ne 0) { throw "tar stream push failed with exit $LASTEXITCODE" }

            $remoteStats = Get-RemoteLinuxPathStats -Alias $resolvedHost.Alias -RemotePath $remotePath
            if ($null -eq $remoteStats) { throw "Failed to verify remote Linux directory stats." }
            if ($localStats.count -eq $remoteStats.count -and $localStats.bytes -eq $remoteStats.bytes) {
                Write-Output "PUSH OK (dir verified): files=$($remoteStats.count) bytes=$($remoteStats.bytes)"
                exit 0
            }
            throw "PUSH VERIFY MISMATCH: local(files=$($localStats.count), bytes=$($localStats.bytes)) vs remote(files=$($remoteStats.count), bytes=$($remoteStats.bytes))"
        }
        else {
            $localDir = Split-Path -Parent $resolvedLocal
            $localLeaf = Split-Path -Leaf $resolvedLocal
            $posixParts = Split-PosixPath -Path $remotePath
            $remoteParent = $posixParts.Parent
            $remoteLeaf = $posixParts.Leaf

            $prepScript = "DST=`$(printf '%s' '$remotePathB64' | base64 -d; printf x); DST=`${DST%x}; mkdir -p -- `"`$(dirname -- `"`$DST`")`""
            $prep = Invoke-SshBashScript -Alias $resolvedHost.Alias -Script $prepScript
            if ($prep.ExitCode -ne 0) { throw "Failed to prepare remote Linux parent dir: $($prep.Stderr)" }

            $remoteTarCmd = "tar -xf - -C " + (ConvertTo-PosixSingleQuoted -Value $remoteParent)
            $pipe = "tar.exe -cf - -C " + (Quote-CmdArg $localDir) + " " + (Quote-CmdArg $localLeaf) + " | ssh.exe -o BatchMode=yes " + $resolvedHost.Alias + " " + (Quote-CmdArg $remoteTarCmd)
            & cmd.exe /d /c $pipe
            if ($LASTEXITCODE -ne 0) { throw "tar stream push failed with exit $LASTEXITCODE" }

            $verifyPath = Join-PosixPath -Parent $remoteParent -Leaf $localLeaf
            if (-not [string]::Equals($localLeaf, $remoteLeaf, [System.StringComparison]::Ordinal)) {
                $srcB64 = [Convert]::ToBase64String([System.Text.Encoding]::UTF8.GetBytes($verifyPath))
                $mvScript = "S=`$(printf '%s' '$srcB64' | base64 -d; printf x); S=`${S%x}; D=`$(printf '%s' '$remotePathB64' | base64 -d; printf x); D=`${D%x}; mv -f -- `"`$S`" `"`$D`""
                $mv = Invoke-SshBashScript -Alias $resolvedHost.Alias -Script $mvScript
                if ($mv.ExitCode -ne 0) { throw "Remote Linux rename failed: $($mv.Stderr)" }
                $verifyPath = $remotePath
            }

            $remoteStats = Get-RemoteLinuxPathStats -Alias $resolvedHost.Alias -RemotePath $verifyPath
            if ($null -eq $remoteStats) { throw "Failed to verify remote Linux file hash." }
            if ($localStats.sha256 -eq $remoteStats.sha256) {
                Write-Output "PUSH OK (SHA-256 verified): $($remoteStats.sha256) bytes=$($remoteStats.bytes)"
                exit 0
            }
            throw "PUSH SHA-256 MISMATCH: local=$($localStats.sha256) remote=$($remoteStats.sha256)"
        }
    }

    if ($localItem.PSIsContainer) {
        $prep = Invoke-SshScript -Alias $resolvedHost.Alias -Script "`$p=[Text.Encoding]::UTF8.GetString([Convert]::FromBase64String('$remotePathB64')); if(-not(Test-Path -LiteralPath `$p)){ New-Item -ItemType Directory -Path `$p -Force | Out-Null }"
        if ($prep.ExitCode -ne 0) { throw "Failed to prepare remote directory: $($prep.Stderr)" }

        $remoteTarCmd = "tar.exe -xf - -C `"$remotePath`""
        $pipe = "tar.exe -cf - -C " + (Quote-CmdArg $resolvedLocal) + " . | ssh.exe -o BatchMode=yes " + $resolvedHost.Alias + " " + (Quote-CmdArg $remoteTarCmd)
        & cmd.exe /d /c $pipe
        if ($LASTEXITCODE -ne 0) { throw "tar stream push failed with exit $LASTEXITCODE" }

        $remoteStats = Get-RemotePathStats -Alias $resolvedHost.Alias -RemotePath $remotePath
        if ($null -eq $remoteStats) { throw "Failed to verify remote directory stats." }
        if ($localStats.count -eq $remoteStats.count -and $localStats.bytes -eq $remoteStats.bytes) {
            Write-Output "PUSH OK (dir verified): files=$($remoteStats.count) bytes=$($remoteStats.bytes)"
            exit 0
        }
        throw "PUSH VERIFY MISMATCH: local(files=$($localStats.count), bytes=$($localStats.bytes)) vs remote(files=$($remoteStats.count), bytes=$($remoteStats.bytes))"
    }
    else {
        $localDir = Split-Path -Parent $resolvedLocal
        $localLeaf = Split-Path -Leaf $resolvedLocal
        $remoteParent = Split-Path -Parent $remotePath
        $remoteLeaf = Split-Path -Leaf $remotePath
        if ([string]::IsNullOrWhiteSpace($remoteParent)) { $remoteParent = '.' }

        $prepScript = @"
`$dst = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String('$remotePathB64'))
`$parent = Split-Path -Parent `$dst
if (-not [string]::IsNullOrWhiteSpace(`$parent) -and -not (Test-Path -LiteralPath `$parent)) {
    New-Item -ItemType Directory -Path `$parent -Force | Out-Null
}
"@
        $prep = Invoke-SshScript -Alias $resolvedHost.Alias -Script $prepScript
        if ($prep.ExitCode -ne 0) { throw "Failed to prepare remote parent dir: $($prep.Stderr)" }

        $remoteTarCmd = "tar.exe -xf - -C `"$remoteParent`""
        $pipe = "tar.exe -cf - -C " + (Quote-CmdArg $localDir) + " " + (Quote-CmdArg $localLeaf) + " | ssh.exe -o BatchMode=yes " + $resolvedHost.Alias + " " + (Quote-CmdArg $remoteTarCmd)
        & cmd.exe /d /c $pipe
        if ($LASTEXITCODE -ne 0) { throw "tar stream push failed with exit $LASTEXITCODE" }

        $verifyPath = Join-Path $remoteParent $localLeaf
        if (-not [string]::Equals($localLeaf, $remoteLeaf, [System.StringComparison]::Ordinal)) {
            $srcB64 = [Convert]::ToBase64String([System.Text.Encoding]::UTF8.GetBytes($verifyPath))
            $mv = Invoke-SshScript -Alias $resolvedHost.Alias -Script "`$s=[Text.Encoding]::UTF8.GetString([Convert]::FromBase64String('$srcB64')); `$d=[Text.Encoding]::UTF8.GetString([Convert]::FromBase64String('$remotePathB64')); Move-Item -LiteralPath `$s -Destination `$d -Force"
            if ($mv.ExitCode -ne 0) { throw "Remote rename failed: $($mv.Stderr)" }
            $verifyPath = $remotePath
        }

        $remoteStats = Get-RemotePathStats -Alias $resolvedHost.Alias -RemotePath $verifyPath
        if ($null -eq $remoteStats) { throw "Failed to verify remote file hash." }
        if ($localStats.sha256 -eq $remoteStats.sha256) {
            Write-Output "PUSH OK (SHA-256 verified): $($remoteStats.sha256) bytes=$($remoteStats.bytes)"
            exit 0
        }
        throw "PUSH SHA-256 MISMATCH: local=$($localStats.sha256) remote=$($remoteStats.sha256)"
    }
}

function Invoke-Pull {
    param([string[]]$ArgsList)
    if ($ArgsList.Count -ne 2) {
        throw "Usage: pc pull <host>:<remotePath> <localPath>"
    }
    $spec = Split-RemoteSpec -Spec $ArgsList[0]
    if (-not $spec.IsRemote) {
        throw "Source must be <host>:<remotePath>"
    }
    $localPath = $ArgsList[1]
    $resolvedHost = Resolve-BridgeHost -Target $spec.Host
    if (-not $resolvedHost.Reachable) {
        throw "Host unreachable: $($spec.Host)"
    }

    $platform = Get-ResolvedHostPlatform -Resolved $resolvedHost
    if ($platform -eq 'linux') {
        $remoteStats = Get-RemoteLinuxPathStats -Alias $resolvedHost.Alias -RemotePath $spec.Path
        if ($null -eq $remoteStats) {
            throw "Remote path not found or inaccessible: $($spec.Path)"
        }

        if ($remoteStats.kind -eq 'dir') {
            if (-not (Test-Path -LiteralPath $localPath)) {
                [void](New-Item -ItemType Directory -Path $localPath -Force)
            }
            $localFull = (Resolve-Path -LiteralPath $localPath).Path
            $remoteTarCmd = "tar -cf - -C " + (ConvertTo-PosixSingleQuoted -Value $spec.Path) + " ."
            $pipe = "ssh.exe -o BatchMode=yes " + $resolvedHost.Alias + " " + (Quote-CmdArg $remoteTarCmd) + " | tar.exe -xf - -C " + (Quote-CmdArg $localFull)
            & cmd.exe /d /c $pipe
            if ($LASTEXITCODE -ne 0) { throw "tar stream pull failed with exit $LASTEXITCODE" }

            $localStats = Get-LocalPathStats -LocalPath $localFull
            if ($localStats.count -eq $remoteStats.count -and $localStats.bytes -eq $remoteStats.bytes) {
                Write-Output "PULL OK (dir verified): files=$($localStats.count) bytes=$($localStats.bytes)"
                exit 0
            }
            throw "PULL VERIFY MISMATCH: remote(files=$($remoteStats.count), bytes=$($remoteStats.bytes)) vs local(files=$($localStats.count), bytes=$($localStats.bytes))"
        }
        else {
            $posixParts = Split-PosixPath -Path $spec.Path
            $remoteParent = $posixParts.Parent
            $remoteLeaf = $posixParts.Leaf
            $targetIsDir = (Test-Path -LiteralPath $localPath) -and ((Get-Item -LiteralPath $localPath -Force).PSIsContainer)
            $extractDir = ''
            $finalFile = ''
            if ($targetIsDir) {
                $extractDir = (Resolve-Path -LiteralPath $localPath).Path
                $finalFile = Join-Path $extractDir $remoteLeaf
            }
            else {
                $parent = Split-Path -Parent $localPath
                if ([string]::IsNullOrWhiteSpace($parent)) { $parent = (Get-Location).Path }
                if (-not (Test-Path -LiteralPath $parent)) {
                    [void](New-Item -ItemType Directory -Path $parent -Force)
                }
                $extractDir = (Resolve-Path -LiteralPath $parent).Path
                $finalFile = Join-Path $extractDir (Split-Path -Leaf $localPath)
            }

            $remoteTarCmd = "tar -cf - -C " + (ConvertTo-PosixSingleQuoted -Value $remoteParent) + " " + (ConvertTo-PosixSingleQuoted -Value $remoteLeaf)
            $pipe = "ssh.exe -o BatchMode=yes " + $resolvedHost.Alias + " " + (Quote-CmdArg $remoteTarCmd) + " | tar.exe -xf - -C " + (Quote-CmdArg $extractDir)
            & cmd.exe /d /c $pipe
            if ($LASTEXITCODE -ne 0) { throw "tar stream pull failed with exit $LASTEXITCODE" }

            $extractedFile = Join-Path $extractDir $remoteLeaf
            if (-not [string]::Equals($extractedFile, $finalFile, [System.StringComparison]::OrdinalIgnoreCase)) {
                Move-Item -LiteralPath $extractedFile -Destination $finalFile -Force
            }

            $localStats = Get-LocalPathStats -LocalPath $finalFile
            if ($localStats.sha256 -eq $remoteStats.sha256) {
                Write-Output "PULL OK (SHA-256 verified): $($localStats.sha256) bytes=$($localStats.bytes)"
                exit 0
            }
            throw "PULL SHA-256 MISMATCH: remote=$($remoteStats.sha256) local=$($localStats.sha256)"
        }
    }

    $remoteStats = Get-RemotePathStats -Alias $resolvedHost.Alias -RemotePath $spec.Path
    if ($null -eq $remoteStats) {
        throw "Remote path not found or inaccessible: $($spec.Path)"
    }

    if ($remoteStats.kind -eq 'dir') {
        if (-not (Test-Path -LiteralPath $localPath)) {
            [void](New-Item -ItemType Directory -Path $localPath -Force)
        }
        $localFull = (Resolve-Path -LiteralPath $localPath).Path
        $remoteTarCmd = "tar.exe -cf - -C `"$($spec.Path)`" ."
        $pipe = "ssh.exe -o BatchMode=yes " + $resolvedHost.Alias + " " + (Quote-CmdArg $remoteTarCmd) + " | tar.exe -xf - -C " + (Quote-CmdArg $localFull)
        & cmd.exe /d /c $pipe
        if ($LASTEXITCODE -ne 0) { throw "tar stream pull failed with exit $LASTEXITCODE" }

        $localStats = Get-LocalPathStats -LocalPath $localFull
        if ($localStats.count -eq $remoteStats.count -and $localStats.bytes -eq $remoteStats.bytes) {
            Write-Output "PULL OK (dir verified): files=$($localStats.count) bytes=$($localStats.bytes)"
            exit 0
        }
        throw "PULL VERIFY MISMATCH: remote(files=$($remoteStats.count), bytes=$($remoteStats.bytes)) vs local(files=$($localStats.count), bytes=$($localStats.bytes))"
    }
    else {
        $remoteParent = Split-Path -Parent $spec.Path
        $remoteLeaf = Split-Path -Leaf $spec.Path
        $targetIsDir = (Test-Path -LiteralPath $localPath) -and ((Get-Item -LiteralPath $localPath -Force).PSIsContainer)
        $extractDir = ''
        $finalFile = ''
        if ($targetIsDir) {
            $extractDir = (Resolve-Path -LiteralPath $localPath).Path
            $finalFile = Join-Path $extractDir $remoteLeaf
        }
        else {
            $parent = Split-Path -Parent $localPath
            if ([string]::IsNullOrWhiteSpace($parent)) { $parent = (Get-Location).Path }
            if (-not (Test-Path -LiteralPath $parent)) {
                [void](New-Item -ItemType Directory -Path $parent -Force)
            }
            $extractDir = (Resolve-Path -LiteralPath $parent).Path
            $finalFile = Join-Path $extractDir (Split-Path -Leaf $localPath)
        }

        $remoteTarCmd = "tar.exe -cf - -C `"$remoteParent`" `"$remoteLeaf`""
        $pipe = "ssh.exe -o BatchMode=yes " + $resolvedHost.Alias + " " + (Quote-CmdArg $remoteTarCmd) + " | tar.exe -xf - -C " + (Quote-CmdArg $extractDir)
        & cmd.exe /d /c $pipe
        if ($LASTEXITCODE -ne 0) { throw "tar stream pull failed with exit $LASTEXITCODE" }

        $extractedFile = Join-Path $extractDir $remoteLeaf
        if (-not [string]::Equals($extractedFile, $finalFile, [System.StringComparison]::OrdinalIgnoreCase)) {
            Move-Item -LiteralPath $extractedFile -Destination $finalFile -Force
        }

        $localStats = Get-LocalPathStats -LocalPath $finalFile
        if ($localStats.sha256 -eq $remoteStats.sha256) {
            Write-Output "PULL OK (SHA-256 verified): $($localStats.sha256) bytes=$($localStats.bytes)"
            exit 0
        }
        throw "PULL SHA-256 MISMATCH: remote=$($remoteStats.sha256) local=$($localStats.sha256)"
    }
}

function New-RunId {
    $ts = (Get-Date).ToString('yyyyMMdd-HHmmss')
    $rand = -join ((1..4) | ForEach-Object { '{0:x}' -f (Get-Random -Maximum 16) })
    return "$ts-$rand"
}

function Invoke-Agent {
    param([string[]]$ArgsList)
    if ($ArgsList.Count -lt 1) {
        throw "Usage: pc agent <host|auto> -Engine <agy|claude|cursor|auto> -Prompt <text> [-Cwd <path>] [-AllowWrite] [-Background] [-UseRunner] [-Json] [-TimeoutSec <sec>]"
    }
    $targetHost = $ArgsList[0]
    $engine = 'auto'
    $prompt = ''
    $cwd = ''
    $allowWrite = $false
    $background = $false
    $useRunner = $false
    $jsonMode = $false
    $timeoutSec = 300

    $i = 1
    while ($i -lt $ArgsList.Count) {
        $tok = $ArgsList[$i]
        $low = $tok.TrimStart('-').ToLowerInvariant()
        switch ($low) {
            'engine'     { $i++; $engine = $ArgsList[$i] }
            'prompt'     { $i++; $prompt = $ArgsList[$i] }
            'cwd'        { $i++; $cwd = $ArgsList[$i] }
            'timeoutsec' { $i++; $timeoutSec = [int]$ArgsList[$i] }
            'allowwrite' { $allowWrite = $true }
            'background' { $background = $true }
            'userunner'  { $useRunner = $true }
            'json'       { $jsonMode = $true }
            default      { throw "Unknown option for agent: $tok" }
        }
        $i++
    }

    if ([string]::IsNullOrWhiteSpace($prompt)) {
        throw "-Prompt is required."
    }

    $hosts = Get-BridgeHosts
    $localKey = Get-LocalHostNameKey -Hosts $hosts
    $modelHint = 'default'
    $selectionReason = 'explicit'

    if ($targetHost.ToLowerInvariant() -eq 'auto' -or $engine.ToLowerInvariant() -eq 'auto') {
        $caps = Get-AllCapabilities -Hosts $hosts
        $sel = Select-AgentTarget -Capabilities $caps -PreferredHost $targetHost -PreferredEngine $engine
        if (-not $sel.Selected) {
            throw "No eligible agent target found (host=$targetHost engine=$engine reason=$($sel.Reason)). Run 'pc quota -Fresh' to inspect."
        }
        $targetHost = $sel.Host
        $engine = $sel.Engine
        $modelHint = $sel.ModelHint
        $selectionReason = $sel.Reason
    }

    $isLocal = [string]::Equals($targetHost, $localKey, [System.StringComparison]::OrdinalIgnoreCase)
    $resolved = $null
    $platform = 'windows'
    if (-not $isLocal) {
        $resolved = Resolve-BridgeHost -Target $targetHost -Hosts $hosts
        if (-not $resolved.Reachable) {
            throw "Selected host unreachable: $targetHost"
        }
        $platform = Get-ResolvedHostPlatform -Resolved $resolved
    }

    if ($useRunner -and $platform -eq 'linux') {
        throw "Runner mode (-UseRunner) uses Windows DPAPI credentials and is Windows-only. Omit -UseRunner for Linux host '$targetHost'."
    }

    $runId = New-RunId
    $runsRoot = Join-Path (Join-Path $script:BridgeRoot 'state') 'runs'
    $runDir = Join-Path $runsRoot $runId
    [void](New-Item -ItemType Directory -Path $runDir -Force)

    $requestObj = [PSCustomObject]@{
        runId           = $runId
        createdAt       = (Get-Date).ToUniversalTime().ToString('o')
        host            = $targetHost
        platform        = $platform
        alias           = if ($isLocal) { 'local' } else { $resolved.Alias }
        transport       = if ($isLocal) { 'local' } else { $resolved.Transport }
        engine          = $engine
        modelHint       = $modelHint
        cwd             = $cwd
        allowWrite      = $allowWrite
        useRunner       = $useRunner
        background      = $background
        selectionReason = $selectionReason
        prompt          = $prompt
    }
    $reqPath = Join-Path $runDir 'request.json'
    Write-Utf8File -Path $reqPath -Content ($requestObj | ConvertTo-Json -Depth 6)

    $stdoutPath = Join-Path $runDir 'stdout.json'
    $stderrPath = Join-Path $runDir 'stderr.log'
    $exitPath = Join-Path $runDir 'exit.txt'

    if ($useRunner) {
        if ($isLocal) {
            $queueDir = Join-Path (Join-Path $script:BridgeRoot 'runner') 'queue'
            if (-not (Test-Path -LiteralPath $queueDir)) { [void](New-Item -ItemType Directory -Path $queueDir -Force) }
            $jobPath = Join-Path $queueDir "$runId.job.json"
            Write-Utf8File -Path $jobPath -Content ($requestObj | ConvertTo-Json -Depth 6)
            if ($background) {
                Write-Output "STARTED (runner/local): runId=$runId host=$targetHost engine=$engine"
                exit 0
            }
            $doneDir = Join-Path (Join-Path $script:BridgeRoot 'runner') 'done'
            $resFile = Join-Path $doneDir "$runId.result.json"
            $deadline = (Get-Date).AddSeconds($timeoutSec)
            while ((Get-Date) -lt $deadline) {
                if (Test-Path -LiteralPath $resFile) {
                    $rObj = (Read-Utf8File -Path $resFile) | ConvertFrom-Json
                    $outF = Join-Path $doneDir "$runId.stdout"
                    $errF = Join-Path $doneDir "$runId.stderr"
                    if (Test-Path -LiteralPath $outF) { Copy-Item -LiteralPath $outF -Destination $stdoutPath -Force }
                    if (Test-Path -LiteralPath $errF) { Copy-Item -LiteralPath $errF -Destination $stderrPath -Force }
                    Write-Utf8File -Path $exitPath -Content ([string]$rObj.exitCode)
                    Show-RunResult -RunId $runId -RunDir $runDir -JsonMode $jsonMode
                    exit ([int]$rObj.exitCode)
                }
                Start-Sleep -Seconds 2
            }
            Write-Utf8File -Path $exitPath -Content '124'
            throw "Runner job timed out after ${timeoutSec}s (runId=$runId)"
        }
        else {
            $jobB64 = [Convert]::ToBase64String((Get-Utf8NoBom).GetBytes(($requestObj | ConvertTo-Json -Depth 6)))
            $remoteQueueScript = @"
`$ErrorActionPreference = 'Stop'
`$base = Join-Path `$env:USERPROFILE 'Documents\PCsetup\runner'
if (-not (Test-Path -LiteralPath `$base)) { `$alt = Join-Path `$env:USERPROFILE 'Documents\meshdeck\runner'; if (Test-Path -LiteralPath `$alt) { `$base = `$alt } }
# legacy layout (bridge\ subfolder)
if (-not (Test-Path -LiteralPath `$base)) { foreach (`$leg in @('Documents\PCsetup\bridge\runner', 'Documents\meshdeck\bridge\runner')) { `$alt = Join-Path `$env:USERPROFILE `$leg; if (Test-Path -LiteralPath `$alt) { `$base = `$alt; break } } }
`$q = Join-Path `$base 'queue'
if (-not (Test-Path -LiteralPath `$q)) { New-Item -ItemType Directory -Path `$q -Force | Out-Null }
`$bytes = [Convert]::FromBase64String('$jobB64')
[IO.File]::WriteAllBytes((Join-Path `$q '$runId.job.json'), `$bytes)
Write-Output 'QUEUED'
"@
            $qRes = Invoke-SshScript -Alias $resolved.Alias -Script $remoteQueueScript -TimeoutMs 30000
            if ($qRes.ExitCode -ne 0) {
                throw "Failed to enqueue remote runner job: $($qRes.Stderr)"
            }
            if ($background) {
                Write-Output "STARTED (runner/remote): runId=$runId host=$targetHost engine=$engine"
                exit 0
            }
            $deadline = (Get-Date).AddSeconds($timeoutSec)
            while ((Get-Date) -lt $deadline) {
                $pollScript = @"
`$base = Join-Path `$env:USERPROFILE 'Documents\PCsetup\runner\done'
if (-not (Test-Path -LiteralPath `$base)) { `$alt = Join-Path `$env:USERPROFILE 'Documents\meshdeck\runner\done'; if (Test-Path -LiteralPath `$alt) { `$base = `$alt } }
# legacy layout (bridge\ subfolder)
if (-not (Test-Path -LiteralPath `$base)) { foreach (`$leg in @('Documents\PCsetup\bridge\runner\done', 'Documents\meshdeck\bridge\runner\done')) { `$alt = Join-Path `$env:USERPROFILE `$leg; if (Test-Path -LiteralPath `$alt) { `$base = `$alt; break } } }
`$rf = Join-Path `$base '$runId.result.json'
if (-not (Test-Path -LiteralPath `$rf)) { Write-Output 'PENDING'; exit 0 }
`$r = [IO.File]::ReadAllText(`$rf, [Text.Encoding]::UTF8) | ConvertFrom-Json
`$of = Join-Path `$base '$runId.stdout'
`$ef = Join-Path `$base '$runId.stderr'
`$ob = if (Test-Path -LiteralPath `$of) { [Convert]::ToBase64String([IO.File]::ReadAllBytes(`$of)) } else { '' }
`$eb = if (Test-Path -LiteralPath `$ef) { [Convert]::ToBase64String([IO.File]::ReadAllBytes(`$ef)) } else { '' }
[PSCustomObject]@{ ready = `$true; exitCode = [int]`$r.exitCode; stdoutB64 = `$ob; stderrB64 = `$eb } | ConvertTo-Json -Compress
"@
                $pRes = Invoke-SshScript -Alias $resolved.Alias -Script $pollScript -TimeoutMs 30000
                if ($pRes.ExitCode -eq 0 -and $pRes.Stdout.Trim() -ne 'PENDING') {
                    $line = ($pRes.Stdout.Trim() -split "`r?`n") | Where-Object { $_.Trim().StartsWith('{') } | Select-Object -Last 1
                    if (-not [string]::IsNullOrWhiteSpace($line)) {
                        $pr = $line | ConvertFrom-Json
                        $outText = ''
                        $errText = ''
                        if (-not [string]::IsNullOrEmpty($pr.stdoutB64)) {
                            $outText = [System.Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($pr.stdoutB64))
                        }
                        if (-not [string]::IsNullOrEmpty($pr.stderrB64)) {
                            $errText = [System.Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($pr.stderrB64))
                        }
                        Write-Utf8File -Path $stdoutPath -Content $outText
                        Write-Utf8File -Path $stderrPath -Content $errText
                        Write-Utf8File -Path $exitPath -Content ([string]$pr.exitCode)
                        Show-RunResult -RunId $runId -RunDir $runDir -JsonMode $jsonMode
                        exit ([int]$pr.exitCode)
                    }
                }
                Start-Sleep -Seconds 2
            }
            Write-Utf8File -Path $exitPath -Content '124'
            throw "Remote runner job timed out after ${timeoutSec}s (runId=$runId)"
        }
    }

    $agentScript = Build-AgentCommand -Engine $engine -Prompt $prompt -Cwd $cwd -AllowWrite:$allowWrite -ModelHint $modelHint -Platform $platform

    if ($background) {
        $bgScriptPath = Join-Path $runDir 'bg-worker.ps1'
        $modEsc = $script:ModulePath -replace "'", "''"
        $outEsc = $stdoutPath -replace "'", "''"
        $errEsc = $stderrPath -replace "'", "''"
        $exitEsc = $exitPath -replace "'", "''"
        if ($isLocal) {
            $agentB64 = [Convert]::ToBase64String([System.Text.Encoding]::Unicode.GetBytes($agentScript))
            $bgBody = @"
`$ErrorActionPreference = 'Continue'
`$psi = New-Object System.Diagnostics.ProcessStartInfo
`$psi.FileName = 'powershell.exe'
`$psi.Arguments = '-NoProfile -NonInteractive -ExecutionPolicy Bypass -EncodedCommand $agentB64'
`$psi.UseShellExecute = `$false
`$psi.CreateNoWindow = `$true
`$psi.RedirectStandardOutput = `$true
`$psi.RedirectStandardError = `$true
`$psi.StandardOutputEncoding = [Text.Encoding]::UTF8
`$psi.StandardErrorEncoding = [Text.Encoding]::UTF8
`$p = [System.Diagnostics.Process]::Start(`$psi)
`$o = `$p.StandardOutput.ReadToEnd()
`$e = `$p.StandardError.ReadToEnd()
`$p.WaitForExit()
`$enc = New-Object Text.UTF8Encoding(`$false)
[IO.File]::WriteAllText('$outEsc', `$o, `$enc)
[IO.File]::WriteAllText('$errEsc', `$e, `$enc)
[IO.File]::WriteAllText('$exitEsc', [string]`$p.ExitCode, `$enc)
"@
        }
        elseif ($platform -eq 'linux') {
            $aliasEsc = $resolved.Alias -replace "'", "''"
            $agentCmdB64 = [Convert]::ToBase64String([System.Text.Encoding]::UTF8.GetBytes($agentScript))
            $bgBody = @"
`$ErrorActionPreference = 'Continue'
`$psi = New-Object System.Diagnostics.ProcessStartInfo
`$psi.FileName = 'ssh.exe'
`$psi.Arguments = '-o BatchMode=yes -o ConnectTimeout=8 $aliasEsc "bash -lc ''printf %s $agentCmdB64 | base64 -d | bash''"'
`$psi.UseShellExecute = `$false
`$psi.CreateNoWindow = `$true
`$psi.RedirectStandardOutput = `$true
`$psi.RedirectStandardError = `$true
`$psi.StandardOutputEncoding = [Text.Encoding]::UTF8
`$psi.StandardErrorEncoding = [Text.Encoding]::UTF8
`$p = [System.Diagnostics.Process]::Start(`$psi)
`$o = `$p.StandardOutput.ReadToEnd()
`$e = `$p.StandardError.ReadToEnd()
`$p.WaitForExit()
`$enc = New-Object Text.UTF8Encoding(`$false)
[IO.File]::WriteAllText('$outEsc', `$o, `$enc)
[IO.File]::WriteAllText('$errEsc', `$e, `$enc)
[IO.File]::WriteAllText('$exitEsc', [string]`$p.ExitCode, `$enc)
"@
        }
        else {
            $aliasEsc = $resolved.Alias -replace "'", "''"
            $agentB64 = [Convert]::ToBase64String([System.Text.Encoding]::Unicode.GetBytes($agentScript))
            $bgBody = @"
`$ErrorActionPreference = 'Continue'
`$psi = New-Object System.Diagnostics.ProcessStartInfo
`$psi.FileName = 'ssh.exe'
`$psi.Arguments = '-o BatchMode=yes -o ConnectTimeout=8 $aliasEsc "powershell -NoProfile -NonInteractive -ExecutionPolicy Bypass -EncodedCommand $agentB64"'
`$psi.UseShellExecute = `$false
`$psi.CreateNoWindow = `$true
`$psi.RedirectStandardOutput = `$true
`$psi.RedirectStandardError = `$true
`$psi.StandardOutputEncoding = [Text.Encoding]::UTF8
`$psi.StandardErrorEncoding = [Text.Encoding]::UTF8
`$p = [System.Diagnostics.Process]::Start(`$psi)
`$o = `$p.StandardOutput.ReadToEnd()
`$e = `$p.StandardError.ReadToEnd()
`$p.WaitForExit()
`$enc = New-Object Text.UTF8Encoding(`$false)
[IO.File]::WriteAllText('$outEsc', `$o, `$enc)
[IO.File]::WriteAllText('$errEsc', `$e, `$enc)
[IO.File]::WriteAllText('$exitEsc', [string]`$p.ExitCode, `$enc)
"@
        }
        Write-Utf8File -Path $bgScriptPath -Content $bgBody
        Start-Process -FilePath (Get-PreferredPowerShell) -ArgumentList "-NoProfile -ExecutionPolicy Bypass -File `"$bgScriptPath`"" -WindowStyle Hidden | Out-Null
        Write-Output "STARTED (background): runId=$runId host=$targetHost platform=$platform engine=$engine modelHint=$modelHint"
        exit 0
    }

    if ($isLocal) {
        $execRes = Invoke-LocalScript -Script $agentScript -TimeoutMs ($timeoutSec * 1000)
    }
    elseif ($platform -eq 'linux') {
        $execRes = Invoke-SshBashScript -Alias $resolved.Alias -Script $agentScript -TimeoutMs ($timeoutSec * 1000)
    }
    else {
        $execRes = Invoke-SshScript -Alias $resolved.Alias -Script $agentScript -TimeoutMs ($timeoutSec * 1000)
    }
    Write-Utf8File -Path $stdoutPath -Content $execRes.Stdout
    Write-Utf8File -Path $stderrPath -Content $execRes.Stderr
    Write-Utf8File -Path $exitPath -Content ([string]$execRes.ExitCode)
    Show-RunResult -RunId $runId -RunDir $runDir -JsonMode $jsonMode
    exit $execRes.ExitCode
}

function Show-RunResult {
    param(
        [string]$RunId,
        [string]$RunDir,
        [bool]$JsonMode = $false
    )
    $stdoutPath = Join-Path $RunDir 'stdout.json'
    $stderrPath = Join-Path $RunDir 'stderr.log'
    $exitPath = Join-Path $RunDir 'exit.txt'
    $out = Read-Utf8File -Path $stdoutPath
    $err = Read-Utf8File -Path $stderrPath
    $code = (Read-Utf8File -Path $exitPath).Trim()
    if ($JsonMode) {
        if (-not [string]::IsNullOrEmpty($out)) { Write-Output $out.TrimEnd() }
        if (-not [string]::IsNullOrEmpty($err)) { [Console]::Error.WriteLine($err.TrimEnd()) }
        return
    }
    Write-Output "runId=$RunId exit=$code"
    if (-not [string]::IsNullOrWhiteSpace($out)) { Write-Output $out.TrimEnd() }
    if (-not [string]::IsNullOrWhiteSpace($err)) { [Console]::Error.WriteLine($err.TrimEnd()) }
}

function Invoke-Runs {
    $runsRoot = Join-Path (Join-Path $script:BridgeRoot 'state') 'runs'
    if (-not (Test-Path -LiteralPath $runsRoot)) {
        Write-Output "(no runs yet)"
        return
    }
    $dirs = @(Get-ChildItem -LiteralPath $runsRoot -Directory | Sort-Object -Property Name -Descending)
    if ($dirs.Count -eq 0) {
        Write-Output "(no runs yet)"
        return
    }
    Write-Output ("{0,-21} {1,-10} {2,-8} {3,-10} {4}" -f 'RUN_ID', 'HOST', 'ENGINE', 'STATUS', 'PROMPT')
    foreach ($d in $dirs) {
        $reqPath = Join-Path $d.FullName 'request.json'
        $exitPath = Join-Path $d.FullName 'exit.txt'
        $h = '-'
        $e = '-'
        $p = ''
        if (Test-Path -LiteralPath $reqPath) {
            try {
                $r = (Read-Utf8File -Path $reqPath) | ConvertFrom-Json
                $h = [string]$r.host
                $e = [string]$r.engine
                $p = ([string]$r.prompt -replace "`r?`n", ' ')
                if ($p.Length -gt 50) { $p = $p.Substring(0, 47) + '...' }
            }
            catch {}
        }
        $st = 'RUNNING'
        if (Test-Path -LiteralPath $exitPath) {
            $st = 'EXIT:' + (Read-Utf8File -Path $exitPath).Trim()
        }
        Write-Output ("{0,-21} {1,-10} {2,-8} {3,-10} {4}" -f $d.Name, $h, $e, $st, $p)
    }
}

function Invoke-Wait {
    param([string[]]$ArgsList)
    if ($ArgsList.Count -lt 1) {
        throw "Usage: pc wait <runId> [-TimeoutSec 300]"
    }
    $runId = $ArgsList[0]
    $timeoutSec = 300
    $i = 1
    while ($i -lt $ArgsList.Count) {
        if ($ArgsList[$i].TrimStart('-').ToLowerInvariant() -eq 'timeoutsec') {
            $i++
            $timeoutSec = [int]$ArgsList[$i]
        }
        $i++
    }
    $runDir = Join-Path (Join-Path (Join-Path $script:BridgeRoot 'state') 'runs') $runId
    if (-not (Test-Path -LiteralPath $runDir)) {
        throw "Run not found: $runId"
    }
    $exitPath = Join-Path $runDir 'exit.txt'
    $deadline = (Get-Date).AddSeconds($timeoutSec)
    while ((Get-Date) -lt $deadline) {
        if (Test-Path -LiteralPath $exitPath) {
            Show-RunResult -RunId $runId -RunDir $runDir -JsonMode $false
            $code = 0
            [void][int]::TryParse((Read-Utf8File -Path $exitPath).Trim(), [ref]$code)
            exit $code
        }
        Start-Sleep -Seconds 2
    }
    Write-Error "Timed out waiting for runId=$runId after ${timeoutSec}s"
    exit 124
}

function Invoke-Logs {
    param([string[]]$ArgsList)
    if ($ArgsList.Count -lt 1) {
        throw "Usage: pc logs <runId>"
    }
    $runId = $ArgsList[0]
    $runDir = Join-Path (Join-Path (Join-Path $script:BridgeRoot 'state') 'runs') $runId
    if (-not (Test-Path -LiteralPath $runDir)) {
        throw "Run not found: $runId"
    }
    foreach ($name in @('request.json', 'exit.txt', 'stdout.json', 'stderr.log')) {
        $p = Join-Path $runDir $name
        Write-Output "=== $name ==="
        if (Test-Path -LiteralPath $p) {
            Write-Output (Read-Utf8File -Path $p)
        }
        else {
            Write-Output "(not present)"
        }
    }
}

function Invoke-Quota {
    param([string[]]$ArgsList)
    $fresh = $false
    $json = $false
    foreach ($tok in $ArgsList) {
        $low = $tok.TrimStart('-').ToLowerInvariant()
        if ($low -eq 'fresh') { $fresh = $true }
        elseif ($low -eq 'json') { $json = $true }
    }
    $caps = Get-AllCapabilities -Fresh:$fresh
    if ($json) {
        Write-Output (ConvertTo-Json -InputObject @($caps) -Depth 8)
    }
    else {
        Write-QuotaTable -Capabilities @($caps)
    }
}

function Invoke-Ide {
    param([string[]]$ArgsList)
    if ($ArgsList.Count -lt 1) {
        throw "Usage: pc ide <host> [remotePath]"
    }
    $target = $ArgsList[0]
    $remotePath = ''
    if ($ArgsList.Count -ge 2) {
        $remotePath = $ArgsList[1]
    }
    $resolved = Resolve-BridgeHost -Target $target
    $platform = Get-ResolvedHostPlatform -Resolved $resolved
    $ideSsh = Get-ResolvedHostIdeSsh -Resolved $resolved

    if ($platform -ne 'linux' -and -not $ideSsh) {
        Write-Output "Antigravity official Connect over SSH is only supported for Linux remote hosts."
        Write-Output "Host '$($resolved.Host)' has platform='$platform' (antigravityRemoteSsh=false)."
        Write-Output "Use 'pc agent $($resolved.Host) ...' or 'pc gui $($resolved.Host)' instead."
        exit 1
    }

    $exe = $null
    $cmd = Get-Command -Name 'antigravity.cmd', 'antigravity.exe', 'antigravity' -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($null -ne $cmd -and -not [string]::IsNullOrWhiteSpace($cmd.Source)) {
        $exe = $cmd.Source
    }
    if ([string]::IsNullOrWhiteSpace($exe)) {
        $candidates = @(
            (Join-Path (Join-Path (Join-Path $env:LOCALAPPDATA 'Programs') 'antigravity') 'bin\antigravity.cmd'),
            (Join-Path (Join-Path (Join-Path $env:LOCALAPPDATA 'Programs') 'antigravity') 'Antigravity.exe')
        )
        foreach ($cand in $candidates) {
            if (-not [string]::IsNullOrWhiteSpace($cand) -and (Test-Path -LiteralPath $cand)) {
                $exe = $cand
                break
            }
        }
    }

    $sshArg = "--ssh-host=$($resolved.Alias)"
    if (-not [string]::IsNullOrWhiteSpace($exe)) {
        Write-Output "Launching Antigravity Connect over SSH -> $($resolved.Alias)"
        if (-not [string]::IsNullOrWhiteSpace($remotePath)) {
            Write-Output "Remote path: $remotePath"
        }
        & $exe $sshArg
        exit $LASTEXITCODE
    }

    Write-Output "Antigravity CLI ('antigravity') was not found on this machine."
    Write-Output "Install Antigravity or run manually:"
    Write-Output "  antigravity $sshArg"
    if (-not [string]::IsNullOrWhiteSpace($remotePath)) {
        Write-Output "Remote path: $remotePath"
    }
    Write-Output "Or in Antigravity UI, use: Create New Project > SSH Host... -> $($resolved.Alias)"
}

function Get-RustDeskPasswordStorePath {
    return (Join-Path (Join-Path $PSScriptRoot 'state') 'rustdesk-passwords.json')
}

function ConvertTo-NormalizedRustDeskHostId {
    param([string]$HostId)
    if ([string]::IsNullOrWhiteSpace($HostId)) { return '' }
    $norm = $HostId.Trim().ToLowerInvariant()
    if ($norm.Length -gt 3 -and $norm.EndsWith('-ts', [System.StringComparison]::Ordinal)) {
        $norm = $norm.Substring(0, $norm.Length - 3)
    }
    return $norm
}

function Test-ValidRustDeskPassword {
    param([string]$Password)
    if ([string]::IsNullOrEmpty($Password)) { return $false }
    return ($Password -cmatch '^[A-Za-z0-9]{12,64}$')
}

function New-RustDeskRandomPassword {
    param(
        [int]$Length = 24
    )
    if ($Length -lt 12 -or $Length -gt 64) {
        throw "Password length must be between 12 and 64."
    }
    $chars = 'ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789'
    $charCount = $chars.Length
    $limit = [int]([Math]::Floor(256 / $charCount) * $charCount)
    $rng = [System.Security.Cryptography.RandomNumberGenerator]::Create()
    $buf = New-Object byte[] 1
    $sb = New-Object System.Text.StringBuilder
    try {
        while ($sb.Length -lt $Length) {
            $rng.GetBytes($buf)
            $b = [int]$buf[0]
            if ($b -lt $limit) {
                [void]$sb.Append($chars[$b % $charCount])
            }
        }
        return $sb.ToString()
    }
    finally {
        $rng.Dispose()
    }
}

function Read-RustDeskPasswordStore {
    $path = Get-RustDeskPasswordStorePath
    $passwords = [ordered]@{}
    if (Test-Path -LiteralPath $path) {
        $raw = Read-Utf8File -Path $path
        if (-not [string]::IsNullOrWhiteSpace($raw)) {
            $parsed = $raw | ConvertFrom-Json
            if ($null -ne $parsed -and $null -ne $parsed.PSObject.Properties['passwords'] -and $null -ne $parsed.passwords) {
                foreach ($prop in $parsed.passwords.PSObject.Properties) {
                    $normKey = ConvertTo-NormalizedRustDeskHostId -HostId $prop.Name
                    if ([string]::IsNullOrWhiteSpace($normKey)) { continue }
                    $val = $prop.Value
                    if ($null -eq $val) { continue }
                    $pwVal = ''
                    if ($null -ne $val.PSObject.Properties['password'] -and $null -ne $val.password) {
                        $pwVal = [string]$val.password
                    }
                    $updVal = ''
                    if ($null -ne $val.PSObject.Properties['updatedAt'] -and $null -ne $val.updatedAt) {
                        $updVal = [string]$val.updatedAt
                    }
                    $provVal = $false
                    if ($null -ne $val.PSObject.Properties['provisioned'] -and $null -ne $val.provisioned) {
                        $provVal = [bool]$val.provisioned
                    }
                    $passwords[$normKey] = [ordered]@{
                        password    = $pwVal
                        updatedAt   = $updVal
                        provisioned = $provVal
                    }
                }
            }
        }
    }
    return [ordered]@{
        version   = 1
        passwords = $passwords
    }
}

function Write-RustDeskPasswordStore {
    param(
        [Parameter(Mandatory = $true)]
        [object]$Store
    )
    $path = Get-RustDeskPasswordStorePath
    $json = $Store | ConvertTo-Json -Depth 6
    Write-Utf8File -Path $path -Content ($json + "`n")
    try {
        if (-not [string]::IsNullOrWhiteSpace($env:USERNAME)) {
            $userGrant = "$($env:USERNAME):(F)"
            $null = & icacls.exe $path /inheritance:r /grant:r $userGrant 'SYSTEM:(F)' 2>&1
            if ($LASTEXITCODE -ne 0) {
                Write-Warning "Failed to restrict ACL on $path (icacls exit $LASTEXITCODE)."
            }
        }
    }
    catch {
        Write-Warning "Failed to restrict ACL on ${path}: $($_.Exception.Message)"
    }
}

function Get-StoredRustDeskPassword {
    param(
        [Parameter(Mandatory = $true)]
        [string]$HostId
    )
    $norm = ConvertTo-NormalizedRustDeskHostId -HostId $HostId
    if ([string]::IsNullOrWhiteSpace($norm)) { return $null }
    $store = Read-RustDeskPasswordStore
    if ($store.passwords.Contains($norm)) {
        $entry = $store.passwords[$norm]
        if ($null -ne $entry -and -not [string]::IsNullOrWhiteSpace([string]$entry['password'])) {
            return [PSCustomObject]@{
                password    = [string]$entry['password']
                updatedAt   = [string]$entry['updatedAt']
                provisioned = [bool]$entry['provisioned']
            }
        }
    }
    return $null
}

function Set-LocalRustDeskTomlOption {
    param(
        [Parameter(Mandatory = $true)][string]$Path,
        [Parameter(Mandatory = $true)][string]$Key,
        [Parameter(Mandatory = $true)][string]$Value
    )
    $parent = Split-Path -Parent $Path
    if (-not [string]::IsNullOrWhiteSpace($parent) -and -not (Test-Path -LiteralPath $parent)) {
        [void](New-Item -ItemType Directory -Path $parent -Force)
    }
    $utf8NoBom = Get-Utf8NoBom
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
            if ($lines[$i] -match '^\s*\[options\]\s*$') {
                $optIdx = $i
                break
            }
        }
        if ($optIdx -ge 0) {
            $lines.Insert($optIdx + 1, "$Key = '$Value'")
        }
        else {
            if ($lines.Count -gt 0 -and -not [string]::IsNullOrWhiteSpace($lines[$lines.Count - 1])) {
                $lines.Add('')
            }
            $lines.Add('[options]')
            $lines.Add("$Key = '$Value'")
        }
    }
    [System.IO.File]::WriteAllText($Path, (($lines.ToArray()) -join "`n") + "`n", $utf8NoBom)
}

function Invoke-SshWithStdin {
    param(
        [Parameter(Mandatory = $true)][string]$Alias,
        [Parameter(Mandatory = $true)][string]$RemoteCommand,
        [Parameter(Mandatory = $true)][string]$StdinText,
        [int]$ConnectTimeout = 8,
        [int]$TimeoutMs = 60000
    )
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = 'ssh.exe'
    $psi.Arguments = "-o BatchMode=yes -o ConnectTimeout=$ConnectTimeout $Alias " + (Quote-CmdArg $RemoteCommand)
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true
    $psi.RedirectStandardInput = $true
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.StandardOutputEncoding = [System.Text.Encoding]::UTF8
    $psi.StandardErrorEncoding = [System.Text.Encoding]::UTF8

    $proc = New-Object System.Diagnostics.Process
    $proc.StartInfo = $psi
    try {
        [void]$proc.Start()
        $outTask = $proc.StandardOutput.ReadToEndAsync()
        $errTask = $proc.StandardError.ReadToEndAsync()
        $writer = New-Object System.IO.StreamWriter($proc.StandardInput.BaseStream, (Get-Utf8NoBom))
        try {
            $writer.Write($StdinText)
            $writer.Flush()
        }
        finally {
            $writer.Close()
        }
        $done = $proc.WaitForExit($TimeoutMs)
        if (-not $done) {
            try { $proc.Kill() } catch {}
            return [PSCustomObject]@{
                ExitCode = 124
                Stdout   = ''
                Stderr   = "SSH command timed out after ${TimeoutMs}ms"
                TimedOut = $true
            }
        }
        $proc.WaitForExit()
        return [PSCustomObject]@{
            ExitCode = $proc.ExitCode
            Stdout   = $outTask.GetAwaiter().GetResult()
            Stderr   = $errTask.GetAwaiter().GetResult()
            TimedOut = $false
        }
    }
    finally {
        $proc.Dispose()
    }
}

function Resolve-RustDeskExecutable {
    $rd = Get-Command -Name 'rustdesk.exe' -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($null -ne $rd -and -not [string]::IsNullOrWhiteSpace($rd.Source)) {
        return $rd.Source
    }
    if (Test-Path -LiteralPath 'C:\Program Files\RustDesk\rustdesk.exe') {
        return 'C:\Program Files\RustDesk\rustdesk.exe'
    }
    return $null
}

function Invoke-GuiPw {
    param([string[]]$ArgsList)
    if ($ArgsList.Count -lt 1) {
        throw "Usage: pc gui-pw <setup <host> [-Rotate] [-Password <pw>] | show <host> [-Copy] | list>"
    }
    $sub = $ArgsList[0].ToLowerInvariant()
    $hosts = Get-BridgeHosts
    $localKey = ConvertTo-NormalizedRustDeskHostId -HostId (Get-LocalHostNameKey -Hosts $hosts)

    if ($sub -eq 'list') {
        $store = Read-RustDeskPasswordStore
        $entries = @(Get-NormalizedHosts -Hosts $hosts)
        Write-Output ("{0,-20} {1,-10} {2,-12} {3}" -f 'HOST', 'PLATFORM', 'STATUS', 'UPDATED_AT')
        foreach ($e in $entries) {
            $key = ConvertTo-NormalizedRustDeskHostId -HostId $e.Name
            $plat = if ([string]::IsNullOrWhiteSpace($e.Platform)) { 'windows' } else { $e.Platform.ToLowerInvariant() }
            $status = 'not-set'
            $updatedAt = '-'
            if ($store.passwords.Contains($key)) {
                $item = $store.passwords[$key]
                if ($null -ne $item -and -not [string]::IsNullOrWhiteSpace([string]$item['password'])) {
                    $status = 'configured'
                    if (-not [string]::IsNullOrWhiteSpace([string]$item['updatedAt'])) {
                        $updatedAt = [string]$item['updatedAt']
                    }
                }
            }
            Write-Output ("{0,-20} {1,-10} {2,-12} {3}" -f $e.Name, $plat, $status, $updatedAt)
        }
        return
    }

    if ($sub -eq 'show') {
        if ($ArgsList.Count -lt 2) {
            throw "Usage: pc gui-pw show <host> [-Copy]"
        }
        $target = $ArgsList[1]
        $copy = $false
        for ($i = 2; $i -lt $ArgsList.Count; $i++) {
            $flag = $ArgsList[$i].TrimStart('-').ToLowerInvariant()
            if ($flag -eq 'copy') { $copy = $true }
            else { throw "Unknown option for gui-pw show: $($ArgsList[$i])" }
        }
        $hostKey = ''
        if ([string]::Equals($target.Trim(), 'local', [System.StringComparison]::OrdinalIgnoreCase)) {
            $hostKey = $localKey
        }
        else {
            $resolvedShow = Resolve-BridgeHost -Target $target -Hosts $hosts
            $hostKey = ConvertTo-NormalizedRustDeskHostId -HostId $resolvedShow.Host
        }
        $entry = Get-StoredRustDeskPassword -HostId $hostKey
        if ($null -eq $entry) {
            throw "No stored RustDesk password for host '$hostKey'. Run: pc gui-pw setup $hostKey"
        }
        if ($copy) {
            Set-Clipboard -Value $entry.password
            Write-Output "Copied RustDesk password for $hostKey to clipboard (********)."
        }
        else {
            Write-Output $entry.password
        }
        return
    }

    if ($sub -ne 'setup') {
        throw "Unknown gui-pw subcommand: $sub. Usage: pc gui-pw <setup|show|list>"
    }

    if ($ArgsList.Count -lt 2) {
        throw "Usage: pc gui-pw setup <host> [-Rotate] [-Password <pw>]"
    }
    $target = $ArgsList[1]
    $rotate = $false
    $explicitPassword = ''
    $hasExplicitPassword = $false
    $i = 2
    while ($i -lt $ArgsList.Count) {
        $flag = $ArgsList[$i].TrimStart('-').ToLowerInvariant()
        if ($flag -eq 'rotate') {
            $rotate = $true
        }
        elseif ($flag -eq 'password') {
            $i++
            if ($i -ge $ArgsList.Count) {
                throw "-Password requires a value."
            }
            $explicitPassword = $ArgsList[$i]
            $hasExplicitPassword = $true
        }
        else {
            throw "Unknown option for gui-pw setup: $($ArgsList[$i])"
        }
        $i++
    }

    $isLocal = $false
    $hostKey = ''
    $resolved = $null
    if ([string]::Equals($target.Trim(), 'local', [System.StringComparison]::OrdinalIgnoreCase)) {
        $isLocal = $true
        $hostKey = $localKey
    }
    else {
        $resolved = Resolve-BridgeHost -Target $target -Hosts $hosts
        $hostKey = ConvertTo-NormalizedRustDeskHostId -HostId $resolved.Host
        if ([string]::Equals($hostKey, $localKey, [System.StringComparison]::OrdinalIgnoreCase)) {
            $isLocal = $true
        }
    }

    $pw = ''
    if ($hasExplicitPassword) {
        if (-not (Test-ValidRustDeskPassword -Password $explicitPassword)) {
            throw "Invalid password format. Must match ^[A-Za-z0-9]{12,64}$."
        }
        $pw = $explicitPassword
    }
    elseif (-not $rotate) {
        $existing = Get-StoredRustDeskPassword -HostId $hostKey
        if ($null -ne $existing -and (Test-ValidRustDeskPassword -Password $existing.password)) {
            $pw = $existing.password
        }
        else {
            $pw = New-RustDeskRandomPassword -Length 24
        }
    }
    else {
        $pw = New-RustDeskRandomPassword -Length 24
    }

    if ($isLocal) {
        $rdPath = Resolve-RustDeskExecutable
        if ([string]::IsNullOrWhiteSpace($rdPath)) {
            throw "rustdesk.exe not found in PATH or C:\Program Files\RustDesk\rustdesk.exe"
        }
        $null = & $rdPath --password $pw 2>&1
        if ($LASTEXITCODE -ne 0) {
            throw "Failed to set local RustDesk password via rustdesk.exe (exit $LASTEXITCODE)."
        }

        $usrCfg = Join-Path $env:APPDATA 'RustDesk\config\RustDesk2.toml'
        Set-LocalRustDeskTomlOption -Path $usrCfg -Key 'verification-method' -Value 'use-both-passwords'

        $svcCfg = 'C:\Windows\ServiceProfiles\LocalService\AppData\Roaming\RustDesk\config\RustDesk2.toml'
        try {
            Set-LocalRustDeskTomlOption -Path $svcCfg -Key 'verification-method' -Value 'use-both-passwords'
            $rdSvc = Get-Service -Name 'RustDesk' -ErrorAction SilentlyContinue
            if ($null -ne $rdSvc) {
                Restart-Service -Name 'RustDesk' -Force -ErrorAction Stop
            }
        }
        catch {
            throw "Local RustDesk service config/restart requires Administrator privileges ($($_.Exception.Message)). Re-run in an elevated PowerShell or run: Install-Bridge.ps1 -RepairRustDesk -RustDeskPassword <password>"
        }
    }
    else {
        if (-not $resolved.Reachable) {
            throw "Host unreachable: $target"
        }
        $platform = Get-ResolvedHostPlatform -Resolved $resolved
        if ($platform -eq 'linux') {
            $remoteUser = ''
            if ($null -ne $resolved.PSObject.Properties['User'] -and -not [string]::IsNullOrWhiteSpace([string]$resolved.User)) {
                $remoteUser = [string]$resolved.User
            }
            if (-not [string]::IsNullOrWhiteSpace($remoteUser)) {
                $remoteCmd = 'sudo -n /usr/local/bin/pc-bridge-set-rustdesk-pw ' + (ConvertTo-PosixSingleQuoted -Value $remoteUser)
            }
            else {
                $remoteCmd = 'sudo -n /usr/local/bin/pc-bridge-set-rustdesk-pw "$(id -un)"'
            }
            $res = Invoke-SshWithStdin -Alias $resolved.Alias -RemoteCommand $remoteCmd -StdinText ($pw + "`n") -TimeoutMs 60000
            if ($res.ExitCode -ne 0) {
                $errDetail = ($res.Stderr.Trim() + ' ' + $res.Stdout.Trim()).Trim()
                throw "Failed to configure RustDesk password on Linux peer '$hostKey' (exit $($res.ExitCode)): $errDetail`nIf the helper wrapper or sudoers rule is missing, run on peer:`n  bash ~/PCsetup/setup/install-bridge.sh --repair-rustdesk --allow-bridge-sudo`n  (legacy layout: ~/PCsetup/bridge/setup/install-bridge.sh)"
            }
        }
        else {
            $remotePs = @'
$ErrorActionPreference = 'Stop'
$pw = [Console]::In.ReadLine()
if ($null -eq $pw) { $pw = '' }
$pw = $pw.Trim()
if ($pw -cnotmatch '^[A-Za-z0-9]{12,64}$') {
    [Console]::Error.WriteLine('INVALID_PASSWORD')
    exit 2
}
$rdPath = $null
$rdCmd = Get-Command -Name 'rustdesk.exe' -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
if ($null -ne $rdCmd -and -not [string]::IsNullOrWhiteSpace($rdCmd.Source)) {
    $rdPath = $rdCmd.Source
} elseif (Test-Path -LiteralPath 'C:\Program Files\RustDesk\rustdesk.exe') {
    $rdPath = 'C:\Program Files\RustDesk\rustdesk.exe'
}
if ([string]::IsNullOrWhiteSpace($rdPath)) {
    [Console]::Error.WriteLine('RUSTDESK_NOT_FOUND')
    exit 3
}
$null = & $rdPath --password $pw 2>&1
if ($LASTEXITCODE -ne 0) {
    [Console]::Error.WriteLine("RUSTDESK_SET_PW_FAILED:$LASTEXITCODE")
    exit 4
}
function Set-TomlOpt {
    param([string]$Path, [string]$Key, [string]$Value)
    $parent = Split-Path -Parent $Path
    if (-not [string]::IsNullOrWhiteSpace($parent) -and -not (Test-Path -LiteralPath $parent)) {
        [void](New-Item -ItemType Directory -Path $parent -Force)
    }
    $enc = New-Object System.Text.UTF8Encoding($false)
    $lines = New-Object System.Collections.Generic.List[string]
    if (Test-Path -LiteralPath $Path) {
        foreach ($ln in [System.IO.File]::ReadAllLines($Path, $enc)) { $lines.Add($ln) }
    }
    $esc = [regex]::Escape($Key)
    $updated = $false
    for ($i = 0; $i -lt $lines.Count; $i++) {
        if ($lines[$i] -match "^\s*$esc\s*=") {
            $lines[$i] = "$Key = '$Value'"
            $updated = $true
            break
        }
    }
    if (-not $updated) {
        $optIdx = -1
        for ($i = 0; $i -lt $lines.Count; $i++) {
            if ($lines[$i] -match '^\s*\[options\]\s*$') { $optIdx = $i; break }
        }
        if ($optIdx -ge 0) {
            $lines.Insert($optIdx + 1, "$Key = '$Value'")
        } else {
            if ($lines.Count -gt 0 -and -not [string]::IsNullOrWhiteSpace($lines[$lines.Count - 1])) { $lines.Add('') }
            $lines.Add('[options]')
            $lines.Add("$Key = '$Value'")
        }
    }
    [System.IO.File]::WriteAllText($Path, (($lines.ToArray()) -join "`n") + "`n", $enc)
}
$usrCfg = Join-Path $env:APPDATA 'RustDesk\config\RustDesk2.toml'
Set-TomlOpt -Path $usrCfg -Key 'verification-method' -Value 'use-both-passwords'
$svcCfg = 'C:\Windows\ServiceProfiles\LocalService\AppData\Roaming\RustDesk\config\RustDesk2.toml'
try {
    Set-TomlOpt -Path $svcCfg -Key 'verification-method' -Value 'use-both-passwords'
    $rdSvc = Get-Service -Name 'RustDesk' -ErrorAction SilentlyContinue
    if ($null -ne $rdSvc) {
        Restart-Service -Name 'RustDesk' -Force -ErrorAction Stop
    }
} catch {
    [Console]::Error.WriteLine("ADMIN_REQUIRED: $($_.Exception.Message)")
    exit 5
}
Write-Output 'OK'
'@
            $encCmd = ConvertTo-EncodedPsCommand -Script $remotePs -Shell 'powershell'
            $res = Invoke-SshWithStdin -Alias $resolved.Alias -RemoteCommand $encCmd -StdinText ($pw + "`n") -TimeoutMs 60000
            if ($res.ExitCode -ne 0) {
                $errDetail = $res.Stderr.Trim()
                if ($res.ExitCode -eq 5 -or $errDetail -match 'ADMIN_REQUIRED|Access is denied|UnauthorizedAccess') {
                    throw "Insufficient privileges to configure RustDesk service on Windows peer '$hostKey' ($errDetail).`nRun as Administrator on '$hostKey':`n  Install-Bridge.ps1 -RepairRustDesk -RustDeskPassword <password>"
                }
                throw "Failed to configure RustDesk password on Windows peer '$hostKey' (exit $($res.ExitCode)): $errDetail"
            }
        }
    }

    $store = Read-RustDeskPasswordStore
    $store.passwords[$hostKey] = [ordered]@{
        password    = $pw
        updatedAt   = (Get-Date).ToString('o')
        provisioned = $true
    }
    Write-RustDeskPasswordStore -Store $store
    Write-Output "Configured RustDesk permanent password for $hostKey."
}

function Invoke-Gui {
    param([string[]]$ArgsList)
    if ($ArgsList.Count -lt 1) {
        throw "Usage: pc gui <host> [-Rdp] [-Force] [-NoAutoProvision]"
    }
    $target = $ArgsList[0]
    $rdp = $false
    $force = $false
    $noAutoProvision = $false
    for ($i = 1; $i -lt $ArgsList.Count; $i++) {
        $flag = $ArgsList[$i].TrimStart('-').ToLowerInvariant()
        if ($flag -eq 'rdp') { $rdp = $true }
        elseif ($flag -eq 'force') { $force = $true }
        elseif ($flag -eq 'noautoprovision' -or $flag -eq 'no-auto-provision') { $noAutoProvision = $true }
    }
    $resolved = Resolve-BridgeHost -Target $target
    if ([string]::IsNullOrWhiteSpace($resolved.Address)) {
        throw "Cannot resolve IP/address for host: $target"
    }
    if ($rdp) {
        Start-Process -FilePath 'mstsc.exe' -ArgumentList "/v:$($resolved.Address)" | Out-Null
        Write-Output "Launched RDP -> $($resolved.Address)"
        return
    }
    if (-not $force) {
        $portOk = $false
        $tcp = New-Object System.Net.Sockets.TcpClient
        try {
            $iar = $tcp.BeginConnect($resolved.Address, 21118, $null, $null)
            if ($iar.AsyncWaitHandle.WaitOne(2000, $false) -and $tcp.Connected) {
                $tcp.EndConnect($iar)
                $portOk = $true
            }
        } catch {
            $portOk = $false
        } finally {
            $tcp.Close()
        }
        if (-not $portOk) {
            $fixHint = if ($resolved.Platform -eq 'linux') {
                "Run on peer: bash ~/PCsetup/setup/install-bridge.sh --repair-rustdesk (legacy layout: ~/PCsetup/bridge/setup/install-bridge.sh)"
            } else {
                "Run as Admin on peer: Install-Bridge.ps1 -RepairRustDesk"
            }
            throw "RustDesk Direct IP port 21118 is NOT reachable on $($resolved.Address) (host=$($resolved.Host)).`nCheck: pc doctor $($resolved.Host)`nFix: $fixHint`n(Use -Force to launch RustDesk anyway.)"
        }
    }
    $rdPath = Resolve-RustDeskExecutable
    if ([string]::IsNullOrWhiteSpace($rdPath)) {
        throw "rustdesk.exe not found in PATH or C:\Program Files\RustDesk\rustdesk.exe (try -Rdp)"
    }
    $pwEntry = Get-StoredRustDeskPassword -HostId $resolved.Host
    if (($null -eq $pwEntry -or [string]::IsNullOrWhiteSpace([string]$pwEntry.password)) -and -not $noAutoProvision) {
        try {
            Invoke-GuiPw -ArgsList @('setup', $resolved.Host)
            $pwEntry = Get-StoredRustDeskPassword -HostId $resolved.Host
        }
        catch {
            Write-Warning "Auto-provisioning RustDesk password for $($resolved.Host) failed: $($_.Exception.Message)"
        }
    }
    if ($null -ne $pwEntry -and -not [string]::IsNullOrWhiteSpace([string]$pwEntry.password)) {
        Start-Process -FilePath $rdPath -ArgumentList @('--connect', $resolved.Address, '--password', [string]$pwEntry.password) | Out-Null
        Write-Output "Launched RustDesk (auto-login) -> $($resolved.Address)"
    }
    else {
        Start-Process -FilePath $rdPath -ArgumentList @('--connect', $resolved.Address) | Out-Null
        Write-Output "Launched RustDesk -> $($resolved.Address)"
        Write-Output "Tip: Run 'pc gui-pw setup $($resolved.Host)' to enable auto-login."
    }
}

function Invoke-Doctor {
    param([string[]]$ArgsList)
    $testScript = Join-Path (Join-Path $PSScriptRoot 'setup') 'Test-Bridge.ps1'
    if (-not (Test-Path -LiteralPath $testScript)) {
        throw "Test-Bridge.ps1 not found at $testScript"
    }
    if ($ArgsList.Count -ge 1 -and -not [string]::IsNullOrWhiteSpace($ArgsList[0])) {
        & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $testScript -Local -Peer $ArgsList[0]
    } else {
        & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $testScript -Local
    }
    if ($LASTEXITCODE -ne 0) {
        exit $LASTEXITCODE
    }
}

function Send-MagicPacket {
    param(
        [byte[]]$Packet,
        [string]$BroadcastAddress,
        [int]$Port = 9
    )
    $udp = New-Object System.Net.Sockets.UdpClient
    try {
        $udp.EnableBroadcast = $true
        $ep = New-Object System.Net.IPEndPoint([System.Net.IPAddress]::Parse($BroadcastAddress), $Port)
        [void]$udp.Send($Packet, $Packet.Length, $ep)
    }
    finally {
        $udp.Close()
    }
}

function Invoke-Wake {
    param([string[]]$ArgsList)
    if ($ArgsList.Count -lt 1) {
        throw "Usage: pc wake <host>"
    }
    $target = $ArgsList[0]
    $hosts = Get-BridgeHosts
    $matched = $null
    foreach ($e in @(Get-NormalizedHosts -Hosts $hosts)) {
        if ([string]::Equals($e.Name, $target, [System.StringComparison]::OrdinalIgnoreCase) -or
            [string]::Equals($e.Hostname, $target, [System.StringComparison]::OrdinalIgnoreCase)) {
            $matched = $e
            break
        }
    }
    if ($null -eq $matched) {
        throw "Host not found in hosts.json: $target"
    }
    if ([string]::IsNullOrWhiteSpace($matched.Mac)) {
        throw "No MAC address configured for host: $($matched.Name)"
    }
    $hex = ($matched.Mac -replace '[^0-9A-Fa-f]', '')
    if ($hex.Length -ne 12) {
        throw "Invalid MAC address format for $($matched.Name): $($matched.Mac)"
    }
    $macBytes = New-Object byte[] 6
    for ($b = 0; $b -lt 6; $b++) {
        $macBytes[$b] = [Convert]::ToByte($hex.Substring($b * 2, 2), 16)
    }
    $packet = New-Object byte[] 102
    for ($b = 0; $b -lt 6; $b++) { $packet[$b] = 0xFF }
    for ($r = 0; $r -lt 16; $r++) {
        [Array]::Copy($macBytes, 0, $packet, 6 + ($r * 6), 6)
    }

    $targets = @('255.255.255.255')
    if (-not [string]::IsNullOrWhiteSpace($matched.SubnetBroadcast)) {
        $targets += $matched.SubnetBroadcast
    }
    elseif ($matched.LanIp -match '^(\d+\.\d+\.\d+)\.\d+$') {
        $targets += ($Matches[1] + '.255')
    }

    foreach ($t in ($targets | Select-Object -Unique)) {
        Send-MagicPacket -Packet $packet -BroadcastAddress $t -Port 9
        Write-Output "Sent Wake-on-LAN packet for $($matched.Name) ($($matched.Mac)) -> ${t}:9"
    }
}

try {
    switch ($Command.ToLowerInvariant()) {
        'status' { Invoke-Status }
        'sh'     { Invoke-Sh -ArgsList $Rest }
        'ps'     { Invoke-PsRemote -ArgsList $Rest }
        'push'   { Invoke-Push -ArgsList $Rest }
        'pull'   { Invoke-Pull -ArgsList $Rest }
        'agent'  { Invoke-Agent -ArgsList $Rest }
        'ide'    { Invoke-Ide -ArgsList $Rest }
        'runs'   { Invoke-Runs }
        'wait'   { Invoke-Wait -ArgsList $Rest }
        'logs'   { Invoke-Logs -ArgsList $Rest }
        'quota'  { Invoke-Quota -ArgsList $Rest }
        'gui'    { Invoke-Gui -ArgsList $Rest }
        'gui-pw' { Invoke-GuiPw -ArgsList $Rest }
        'doctor' { Invoke-Doctor -ArgsList $Rest }
        'wake'   { Invoke-Wake -ArgsList $Rest }
        'help'   { Show-Help; exit 0 }
        '-h'     { Show-Help; exit 0 }
        '--help' { Show-Help; exit 0 }
        default  {
            Write-Error "Unknown command: $Command"
            Show-Help
            exit 1
        }
    }
}
catch {
    Write-Error $_.Exception.Message
    exit 1
}
