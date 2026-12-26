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
    # Spec 2.2 (m-7): Resolve-SelfHostId first; when empty fall back to the lowercased computer name.
    $selfId = ''
    try { $selfId = [string](Resolve-SelfHostId -BridgeRoot $script:BridgeRoot -Config $Hosts) } catch { $selfId = '' }
    if (-not [string]::IsNullOrWhiteSpace($selfId)) { return $selfId }
    $comp = $env:COMPUTERNAME
    if ([string]::IsNullOrWhiteSpace($comp)) { $comp = 'localhost' }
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

function Set-StdinEncodingNoBom {
    # M-2: .NET Framework builds a redirected child's stdin writer from [Console]::InputEncoding. With a UTF-8
    # input console (chcp 65001) that encoding carries a BOM, which is then injected ahead of our raw bytes
    # (breaks tar streams and prompts). Switch to UTF-8 without BOM before Process.Start; returns the
    # previous encoding for Restore-StdinEncoding, or $null when nothing was changed.
    try {
        $prev = [Console]::InputEncoding
        if ($null -ne $prev -and $prev.GetPreamble().Length -gt 0) {
            [Console]::InputEncoding = (Get-Utf8NoBom)
            return $prev
        }
    }
    catch {}
    return $null
}

function Restore-StdinEncoding {
    param([object]$Previous)
    if ($null -eq $Previous) { return }
    try { [Console]::InputEncoding = [System.Text.Encoding]$Previous } catch {}
}

function Start-ProcessNoBom {
    # Process.Start with the M-2 guard when stdin is redirected.
    param([Parameter(Mandatory = $true)][System.Diagnostics.Process]$Process)
    $prevEnc = $null
    if ($Process.StartInfo.RedirectStandardInput) { $prevEnc = Set-StdinEncodingNoBom }
    try { [void]$Process.Start() }
    finally { Restore-StdinEncoding -Previous $prevEnc }
}

function Write-ProcessStdinBytes {
    # Feeds raw bytes (UTF-8 without BOM for prompts) to a started process and closes its stdin.
    param(
        [Parameter(Mandatory = $true)][System.Diagnostics.Process]$Process,
        [byte[]]$Bytes
    )
    try {
        $stream = $Process.StandardInput.BaseStream
        if ($null -ne $Bytes -and $Bytes.Length -gt 0) {
            $stream.Write($Bytes, 0, $Bytes.Length)
            $stream.Flush()
        }
    }
    catch {}
    finally {
        try { $Process.StandardInput.Close() } catch {}
    }
}

function Invoke-SshScript {
    param(
        [Parameter(Mandatory = $true)]
        [string]$Alias,
        [Parameter(Mandatory = $true)]
        [string]$Script,
        [int]$ConnectTimeout = 8,
        [int]$TimeoutMs = 120000,
        # When set, these bytes are sent on the remote script's standard input (used for agent prompts,
        # so the prompt never travels on the 8191-char cmd.exe command line of the Windows OpenSSH server).
        [byte[]]$StdinBytes = $null
    )
    Assert-SafeSshAlias -Alias $Alias
    $encCmd = ConvertTo-EncodedPsCommand -Script $Script -Shell 'powershell'
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = 'ssh.exe'
    $psi.Arguments = "-o BatchMode=yes -o ConnectTimeout=$ConnectTimeout $Alias `"$encCmd`""
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true
    $psi.RedirectStandardInput = ($null -ne $StdinBytes)
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.StandardOutputEncoding = [System.Text.Encoding]::UTF8
    $psi.StandardErrorEncoding = [System.Text.Encoding]::UTF8

    $proc = New-Object System.Diagnostics.Process
    $proc.StartInfo = $psi
    try {
        Start-ProcessNoBom -Process $proc
        $outTask = $proc.StandardOutput.ReadToEndAsync()
        $errTask = $proc.StandardError.ReadToEndAsync()
        if ($null -ne $StdinBytes) { Write-ProcessStdinBytes -Process $proc -Bytes $StdinBytes }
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
    Assert-SafeSshAlias -Alias $Alias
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
        [int]$TimeoutMs = 120000,
        [byte[]]$StdinBytes = $null
    )
    $bytes = [System.Text.Encoding]::Unicode.GetBytes($Script)
    $b64 = [Convert]::ToBase64String($bytes)
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = (Get-PreferredPowerShell)
    $psi.Arguments = "-NoProfile -NonInteractive -ExecutionPolicy Bypass -EncodedCommand $b64"
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true
    $psi.RedirectStandardInput = ($null -ne $StdinBytes)
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.StandardOutputEncoding = [System.Text.Encoding]::UTF8
    $psi.StandardErrorEncoding = [System.Text.Encoding]::UTF8

    $proc = New-Object System.Diagnostics.Process
    $proc.StartInfo = $psi
    try {
        Start-ProcessNoBom -Process $proc
        $outTask = $proc.StandardOutput.ReadToEndAsync()
        $errTask = $proc.StandardError.ReadToEndAsync()
        if ($null -ne $StdinBytes) { Write-ProcessStdinBytes -Process $proc -Bytes $StdinBytes }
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
  pc msg send <to> <text> [-Kind chat] [-Meta <json>] [-MetaFile <path|->] [-TextFile <path|->]
  pc msg inbox [-Since <n>] [-All] [-Everyone] [-Limit 100] [-Json]
  pc msg wait [-Since <n>] [-Timeout 120] [-PollSec 2] [-Everyone] [-Json]
  pc msg login <hubUrl> <msgToken> [-HostId <id>]
  pc msg whoami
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
  pc msg send hub-pc "tests failed; continue?" -Kind question -MetaFile .\meta.json
  pc msg wait -Timeout 600
  pc msg inbox -All -Json
"@
    Write-Output $helpText
}

function Invoke-Status {
    $hosts = Get-BridgeHosts
    $localKey = Get-LocalHostNameKey -Hosts $hosts
    $entries = @(Get-NormalizedHosts -Hosts $hosts)

    Write-Output "=== MeshDeck Hosts (local: $localKey) ==="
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
    Assert-SafeSshAlias -Alias $resolved.Alias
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

function ConvertTo-WinArg {
    # Quote a single argument for the Windows CommandLineToArgvW / MSVCRT rules (tar.exe, ssh.exe, node.exe ...).
    # No cmd.exe is involved, so &, |, %VAR%, $(...) and ' are passed through literally.
    param([AllowEmptyString()][AllowNull()][string]$Value)
    if ($null -eq $Value) { $Value = '' }
    if ($Value.Length -gt 0 -and $Value -notmatch '[\s"]') { return $Value }
    $escaped = [regex]::Replace($Value, '(\\*)"', { param($m) ($m.Groups[1].Value * 2) + '\"' })
    $escaped = [regex]::Replace($escaped, '(\\+)$', { param($m) $m.Groups[1].Value * 2 })
    return '"' + $escaped + '"'
}

function Join-WinArgs {
    param([string[]]$Values)
    return ((@($Values) | ForEach-Object { ConvertTo-WinArg -Value $_ }) -join ' ')
}

function Assert-SafeSshAlias {
    param([string]$Alias)
    # m-7: \z (not $) so a trailing newline is rejected; called by every ssh.exe launch path.
    if ([string]::IsNullOrWhiteSpace($Alias) -or $Alias -cnotmatch '^[A-Za-z0-9._@][A-Za-z0-9._@-]*\z') {
        throw "Unsafe SSH alias: '$Alias'"
    }
}

function ConvertTo-Utf8Base64 {
    param([AllowEmptyString()][string]$Value)
    return [Convert]::ToBase64String((Get-Utf8NoBom).GetBytes([string]$Value))
}

function Get-RemoteTarCommand {
    # Builds the remote-side command for a tar stream. The remote path only travels as Base64 and is
    # decoded on the remote host, so no shell (cmd.exe / bash) ever parses it.
    param(
        [Parameter(Mandatory = $true)][ValidateSet('windows', 'linux')][string]$Platform,
        [Parameter(Mandatory = $true)][ValidateSet('extract', 'create')][string]$Mode,
        [Parameter(Mandatory = $true)][string]$Dir,
        [string]$Leaf = ''
    )
    if ([string]::IsNullOrEmpty($Leaf)) { $Leaf = '.' }
    $dirB64 = ConvertTo-Utf8Base64 -Value $Dir
    $leafB64 = ConvertTo-Utf8Base64 -Value $Leaf

    if ($Platform -eq 'linux') {
        $lines = @(
            "D=`$(printf '%s' '$dirB64' | base64 -d; printf x); D=`${D%x}"
        )
        if ($Mode -eq 'extract') {
            $lines += 'exec tar -xf - -C "$D"'
        }
        else {
            $lines += "L=`$(printf '%s' '$leafB64' | base64 -d; printf x); L=`${L%x}"
            $lines += 'case "$L" in -*) L="./$L" ;; esac'
            $lines += 'exec tar -cf - -C "$D" "$L"'
        }
        $scriptB64 = ConvertTo-Utf8Base64 -Value (($lines -join "`n") + "`n")
        return "bash -c 'eval `"`$(printf %s $scriptB64 | base64 -d)`"'"
    }

    $template = @'
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
function Q([string]$v) {
    if ($v.Length -gt 0 -and $v -notmatch '[\s"]') { return $v }
    $v = [regex]::Replace($v, '(\\*)"', { param($m) ($m.Groups[1].Value * 2) + '\"' })
    $v = [regex]::Replace($v, '(\\+)$', { param($m) $m.Groups[1].Value * 2 })
    return '"' + $v + '"'
}
$d = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String('__DIR_B64__'))
$l = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String('__LEAF_B64__'))
if ($l.StartsWith('-')) { $l = '.\' + $l }
$psi = New-Object System.Diagnostics.ProcessStartInfo
$psi.FileName = 'tar.exe'
$psi.UseShellExecute = $false
if ('__MODE__' -eq 'extract') {
    $psi.Arguments = '-xf - -C ' + (Q $d)
    $psi.RedirectStandardInput = $true
    try { [Console]::InputEncoding = New-Object Text.UTF8Encoding($false) } catch {}
    $p = [System.Diagnostics.Process]::Start($psi)
    $src = [Console]::OpenStandardInput()
    $src.CopyTo($p.StandardInput.BaseStream, 65536)
    $p.StandardInput.Close()
}
else {
    $psi.Arguments = '-cf - -C ' + (Q $d) + ' ' + (Q $l)
    $psi.RedirectStandardOutput = $true
    $p = [System.Diagnostics.Process]::Start($psi)
    $dst = [Console]::OpenStandardOutput()
    $p.StandardOutput.BaseStream.CopyTo($dst, 65536)
    $dst.Flush()
}
$p.WaitForExit()
exit $p.ExitCode
'@
    $script = $template.Replace('__DIR_B64__', $dirB64).Replace('__LEAF_B64__', $leafB64).Replace('__MODE__', $Mode)
    return (ConvertTo-EncodedPsCommand -Script $script -Shell 'powershell')
}

function Get-TarStreamPlan {
    # Returns the two processes (producer | consumer) of a push or pull tar stream.
    # Every argument is quoted with ConvertTo-WinArg; nothing is concatenated into a cmd.exe line.
    param(
        [Parameter(Mandatory = $true)][ValidateSet('push', 'pull')][string]$Direction,
        [Parameter(Mandatory = $true)][string]$Alias,
        [Parameter(Mandatory = $true)][ValidateSet('windows', 'linux')][string]$Platform,
        [Parameter(Mandatory = $true)][string]$LocalDir,
        [string]$LocalLeaf = '',
        [Parameter(Mandatory = $true)][string]$RemoteDir,
        [string]$RemoteLeaf = ''
    )
    Assert-SafeSshAlias -Alias $Alias
    if ($Direction -eq 'push') {
        $leaf = $LocalLeaf
        if ([string]::IsNullOrEmpty($leaf)) { $leaf = '.' }
        elseif ($leaf.StartsWith('-')) { $leaf = '.\' + $leaf }
        $remoteCmd = Get-RemoteTarCommand -Platform $Platform -Mode 'extract' -Dir $RemoteDir
        return [PSCustomObject]@{
            RemoteCommand = $remoteCmd
            Producer      = [PSCustomObject]@{ FileName = 'tar.exe'; Arguments = (Join-WinArgs @('-cf', '-', '-C', $LocalDir, $leaf)) }
            Consumer      = [PSCustomObject]@{ FileName = 'ssh.exe'; Arguments = (Join-WinArgs @('-o', 'BatchMode=yes', $Alias, $remoteCmd)) }
        }
    }
    $remoteCmd = Get-RemoteTarCommand -Platform $Platform -Mode 'create' -Dir $RemoteDir -Leaf $RemoteLeaf
    return [PSCustomObject]@{
        RemoteCommand = $remoteCmd
        Producer      = [PSCustomObject]@{ FileName = 'ssh.exe'; Arguments = (Join-WinArgs @('-o', 'BatchMode=yes', $Alias, $remoteCmd)) }
        Consumer      = [PSCustomObject]@{ FileName = 'tar.exe'; Arguments = (Join-WinArgs @('-xf', '-', '-C', $LocalDir)) }
    }
}

function Invoke-StreamPipe {
    # Runs "producer | consumer" with two System.Diagnostics.Process objects whose streams are copied directly.
    param(
        [Parameter(Mandatory = $true)][object]$Producer,
        [Parameter(Mandatory = $true)][object]$Consumer
    )
    $cpsi = New-Object System.Diagnostics.ProcessStartInfo
    $cpsi.FileName = $Consumer.FileName
    $cpsi.Arguments = $Consumer.Arguments
    $cpsi.UseShellExecute = $false
    $cpsi.RedirectStandardInput = $true
    $ppsi = New-Object System.Diagnostics.ProcessStartInfo
    $ppsi.FileName = $Producer.FileName
    $ppsi.Arguments = $Producer.Arguments
    $ppsi.UseShellExecute = $false
    $ppsi.RedirectStandardOutput = $true

    $prevEnc = Set-StdinEncodingNoBom
    try { $consumerProc = [System.Diagnostics.Process]::Start($cpsi) }
    finally { Restore-StdinEncoding -Previous $prevEnc }
    $producerProc = $null
    $copyError = ''
    try {
        $producerProc = [System.Diagnostics.Process]::Start($ppsi)
        try {
            $producerProc.StandardOutput.BaseStream.CopyTo($consumerProc.StandardInput.BaseStream, 65536)
        }
        catch {
            $copyError = $_.Exception.Message
        }
        finally {
            try { $consumerProc.StandardInput.Close() } catch {}
        }
        if (-not [string]::IsNullOrEmpty($copyError)) {
            try { if (-not $producerProc.HasExited) { $producerProc.Kill() } } catch {}
        }
        $producerProc.WaitForExit()
        $consumerProc.WaitForExit()
        return [PSCustomObject]@{
            ProducerExit = $producerProc.ExitCode
            ConsumerExit = $consumerProc.ExitCode
            CopyError    = $copyError
            ExitCode     = $(if ($producerProc.ExitCode -ne 0) { $producerProc.ExitCode } elseif ($consumerProc.ExitCode -ne 0) { $consumerProc.ExitCode } elseif ($copyError) { 1 } else { 0 })
        }
    }
    catch {
        try { if (-not $consumerProc.HasExited) { $consumerProc.Kill() } } catch {}
        throw
    }
    finally {
        if ($null -ne $producerProc) { $producerProc.Dispose() }
        $consumerProc.Dispose()
    }
}

function Invoke-TarTransfer {
    param(
        [Parameter(Mandatory = $true)][ValidateSet('push', 'pull')][string]$Direction,
        [Parameter(Mandatory = $true)][string]$Alias,
        [Parameter(Mandatory = $true)][string]$Platform,
        [Parameter(Mandatory = $true)][string]$LocalDir,
        [string]$LocalLeaf = '',
        [Parameter(Mandatory = $true)][string]$RemoteDir,
        [string]$RemoteLeaf = ''
    )
    $plan = Get-TarStreamPlan -Direction $Direction -Alias $Alias -Platform $Platform -LocalDir $LocalDir -LocalLeaf $LocalLeaf -RemoteDir $RemoteDir -RemoteLeaf $RemoteLeaf
    $res = Invoke-StreamPipe -Producer $plan.Producer -Consumer $plan.Consumer
    if ($res.ExitCode -ne 0) {
        $detail = "producer=$($res.ProducerExit) consumer=$($res.ConsumerExit)"
        if ($res.CopyError) { $detail += " copy=$($res.CopyError)" }
        throw "tar stream $Direction failed ($detail)"
    }
}

function Split-RemotePathParts {
    param(
        [Parameter(Mandatory = $true)][string]$Platform,
        [Parameter(Mandatory = $true)][string]$Path
    )
    if ($Platform -eq 'linux') { return (Split-PosixPath -Path $Path) }
    $trimmed = $Path.TrimEnd('\', '/')
    if ($trimmed.Length -eq 0) { $trimmed = $Path }
    $idx = $trimmed.LastIndexOfAny([char[]]@('\', '/'))
    if ($idx -lt 0) { return [PSCustomObject]@{ Parent = '.'; Leaf = $trimmed } }
    $parent = $trimmed.Substring(0, $idx)
    if ($parent.Length -eq 0 -or $parent -match '^[A-Za-z]:$') { $parent = $parent + '\' }
    return [PSCustomObject]@{ Parent = $parent; Leaf = $trimmed.Substring($idx + 1) }
}

function Join-RemotePath {
    param(
        [Parameter(Mandatory = $true)][string]$Platform,
        [string]$Parent,
        [string]$Leaf
    )
    if ($Platform -eq 'linux') { return (Join-PosixPath -Parent $Parent -Leaf $Leaf) }
    if ([string]::IsNullOrEmpty($Parent) -or $Parent -eq '.') { return $Leaf }
    return [System.IO.Path]::Combine($Parent, $Leaf)
}

function Initialize-RemoteDirectory {
    param(
        [Parameter(Mandatory = $true)][string]$Alias,
        [Parameter(Mandatory = $true)][string]$Platform,
        [Parameter(Mandatory = $true)][string]$Path
    )
    $b64 = ConvertTo-Utf8Base64 -Value $Path
    if ($Platform -eq 'linux') {
        $res = Invoke-SshBashScript -Alias $Alias -Script "P=`$(printf '%s' '$b64' | base64 -d; printf x); P=`${P%x}; mkdir -p -- `"`$P`""
    }
    else {
        $res = Invoke-SshScript -Alias $Alias -Script "`$p=[Text.Encoding]::UTF8.GetString([Convert]::FromBase64String('$b64')); if(-not(Test-Path -LiteralPath `$p)){ New-Item -ItemType Directory -Path `$p -Force | Out-Null }"
    }
    if ($res.ExitCode -ne 0) { throw "Failed to prepare remote directory: $($res.Stderr)" }
}

function Move-RemoteItem {
    param(
        [Parameter(Mandatory = $true)][string]$Alias,
        [Parameter(Mandatory = $true)][string]$Platform,
        [Parameter(Mandatory = $true)][string]$Source,
        [Parameter(Mandatory = $true)][string]$Destination
    )
    $s = ConvertTo-Utf8Base64 -Value $Source
    $d = ConvertTo-Utf8Base64 -Value $Destination
    if ($Platform -eq 'linux') {
        $res = Invoke-SshBashScript -Alias $Alias -Script "S=`$(printf '%s' '$s' | base64 -d; printf x); S=`${S%x}; D=`$(printf '%s' '$d' | base64 -d; printf x); D=`${D%x}; mv -f -- `"`$S`" `"`$D`""
    }
    else {
        $res = Invoke-SshScript -Alias $Alias -Script "`$s=[Text.Encoding]::UTF8.GetString([Convert]::FromBase64String('$s')); `$d=[Text.Encoding]::UTF8.GetString([Convert]::FromBase64String('$d')); Move-Item -LiteralPath `$s -Destination `$d -Force"
    }
    if ($res.ExitCode -ne 0) { throw "Remote rename failed: $($res.Stderr)" }
}

function Remove-RemoteItem {
    # Best-effort recursive removal (used for the staging folder of single-file push).
    param(
        [Parameter(Mandatory = $true)][string]$Alias,
        [Parameter(Mandatory = $true)][string]$Platform,
        [Parameter(Mandatory = $true)][string]$Path
    )
    $b = ConvertTo-Utf8Base64 -Value $Path
    if ($Platform -eq 'linux') {
        $res = Invoke-SshBashScript -Alias $Alias -Script "P=`$(printf '%s' '$b' | base64 -d; printf x); P=`${P%x}; rm -rf -- `"`$P`""
    }
    else {
        $res = Invoke-SshScript -Alias $Alias -Script "`$p=[Text.Encoding]::UTF8.GetString([Convert]::FromBase64String('$b')); if(Test-Path -LiteralPath `$p){ Remove-Item -LiteralPath `$p -Recurse -Force }"
    }
    if ($res.ExitCode -ne 0) { throw "Remote cleanup failed: $($res.Stderr)" }
}

function New-TransferStagingName {
    # Unique staging folder name created next to the destination (B-2): the archive is extracted there,
    # so an existing file with the source's name in the destination folder is never overwritten.
    param([string]$Kind = 'xfer')
    return ('.pc-' + $Kind + '-' + [guid]::NewGuid().ToString('N').Substring(0, 12))
}

function Get-RemoteStatsForPlatform {
    param(
        [Parameter(Mandatory = $true)][string]$Alias,
        [Parameter(Mandatory = $true)][string]$Platform,
        [Parameter(Mandatory = $true)][string]$Path
    )
    if ($Platform -eq 'linux') { return (Get-RemoteLinuxPathStats -Alias $Alias -RemotePath $Path) }
    return (Get-RemotePathStats -Alias $Alias -RemotePath $Path)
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

    $alias = $resolvedHost.Alias
    $platform = Get-ResolvedHostPlatform -Resolved $resolvedHost
    $localStats = Get-LocalPathStats -LocalPath $resolvedLocal
    $remotePath = $spec.Path

    if ($localItem.PSIsContainer) {
        Initialize-RemoteDirectory -Alias $alias -Platform $platform -Path $remotePath
        Invoke-TarTransfer -Direction 'push' -Alias $alias -Platform $platform -LocalDir $resolvedLocal -RemoteDir $remotePath
        $remoteStats = Get-RemoteStatsForPlatform -Alias $alias -Platform $platform -Path $remotePath
        if ($null -eq $remoteStats) { throw "Failed to verify remote directory stats." }
        if ($localStats.count -eq $remoteStats.count -and $localStats.bytes -eq $remoteStats.bytes) {
            Write-Output "PUSH OK (dir verified): files=$($remoteStats.count) bytes=$($remoteStats.bytes)"
            exit 0
        }
        throw "PUSH VERIFY MISMATCH: local(files=$($localStats.count), bytes=$($localStats.bytes)) vs remote(files=$($remoteStats.count), bytes=$($remoteStats.bytes))"
    }

    $localDir = Split-Path -Parent $resolvedLocal
    $localLeaf = Split-Path -Leaf $resolvedLocal
    $parts = Split-RemotePathParts -Platform $platform -Path $remotePath
    # B-2: extract into a unique staging folder inside the destination folder, then move the single file
    # to the requested path. Files that share the source's name in the destination folder stay untouched.
    $stageDir = Join-RemotePath -Platform $platform -Parent $parts.Parent -Leaf (New-TransferStagingName -Kind 'push')
    Initialize-RemoteDirectory -Alias $alias -Platform $platform -Path $stageDir
    try {
        Invoke-TarTransfer -Direction 'push' -Alias $alias -Platform $platform -LocalDir $localDir -LocalLeaf $localLeaf -RemoteDir $stageDir
        $stagedFile = Join-RemotePath -Platform $platform -Parent $stageDir -Leaf $localLeaf
        Move-RemoteItem -Alias $alias -Platform $platform -Source $stagedFile -Destination $remotePath
    }
    finally {
        try { Remove-RemoteItem -Alias $alias -Platform $platform -Path $stageDir } catch { [Console]::Error.WriteLine("WARNING: failed to remove remote staging folder ${stageDir}: $($_.Exception.Message)") }
    }
    $verifyPath = $remotePath
    $remoteStats = Get-RemoteStatsForPlatform -Alias $alias -Platform $platform -Path $verifyPath
    if ($null -eq $remoteStats) { throw "Failed to verify remote file hash." }
    if ($localStats.sha256 -eq $remoteStats.sha256) {
        Write-Output "PUSH OK (SHA-256 verified): $($remoteStats.sha256) bytes=$($remoteStats.bytes)"
        exit 0
    }
    throw "PUSH SHA-256 MISMATCH: local=$($localStats.sha256) remote=$($remoteStats.sha256)"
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

    $alias = $resolvedHost.Alias
    $platform = Get-ResolvedHostPlatform -Resolved $resolvedHost
    $remoteStats = Get-RemoteStatsForPlatform -Alias $alias -Platform $platform -Path $spec.Path
    if ($null -eq $remoteStats) {
        throw "Remote path not found or inaccessible: $($spec.Path)"
    }

    if ($remoteStats.kind -eq 'dir') {
        if (-not (Test-Path -LiteralPath $localPath)) {
            [void](New-Item -ItemType Directory -Path $localPath -Force)
        }
        $localFull = (Resolve-Path -LiteralPath $localPath).Path
        Invoke-TarTransfer -Direction 'pull' -Alias $alias -Platform $platform -LocalDir $localFull -RemoteDir $spec.Path
        $localStats = Get-LocalPathStats -LocalPath $localFull
        if ($localStats.count -eq $remoteStats.count -and $localStats.bytes -eq $remoteStats.bytes) {
            Write-Output "PULL OK (dir verified): files=$($localStats.count) bytes=$($localStats.bytes)"
            exit 0
        }
        throw "PULL VERIFY MISMATCH: remote(files=$($remoteStats.count), bytes=$($remoteStats.bytes)) vs local(files=$($localStats.count), bytes=$($localStats.bytes))"
    }

    $parts = Split-RemotePathParts -Platform $platform -Path $spec.Path
    $targetIsDir = (Test-Path -LiteralPath $localPath) -and ((Get-Item -LiteralPath $localPath -Force).PSIsContainer)
    if ($targetIsDir) {
        $extractDir = (Resolve-Path -LiteralPath $localPath).Path
        $finalFile = Join-Path $extractDir $parts.Leaf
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

    # B-2: extract into a unique staging folder next to the destination, then move the single file to the
    # requested path. An existing local file that shares the remote file's name is never overwritten.
    $stageDir = Join-Path $extractDir (New-TransferStagingName -Kind 'pull')
    [void](New-Item -ItemType Directory -Path $stageDir -Force)
    try {
        Invoke-TarTransfer -Direction 'pull' -Alias $alias -Platform $platform -LocalDir $stageDir -RemoteDir $parts.Parent -RemoteLeaf $parts.Leaf
        $extractedFile = Join-Path $stageDir $parts.Leaf
        if (-not (Test-Path -LiteralPath $extractedFile)) { throw "Pulled file not found in staging folder: $($parts.Leaf)" }
        Move-Item -LiteralPath $extractedFile -Destination $finalFile -Force
    }
    finally {
        try { Remove-Item -LiteralPath $stageDir -Recurse -Force -ErrorAction Stop } catch { [Console]::Error.WriteLine("WARNING: failed to remove staging folder ${stageDir}: $($_.Exception.Message)") }
    }
    $localStats = Get-LocalPathStats -LocalPath $finalFile
    if ($localStats.sha256 -eq $remoteStats.sha256) {
        Write-Output "PULL OK (SHA-256 verified): $($localStats.sha256) bytes=$($localStats.bytes)"
        exit 0
    }
    throw "PULL SHA-256 MISMATCH: remote=$($remoteStats.sha256) local=$($localStats.sha256)"
}

function New-RunId {
    $ts = (Get-Date).ToString('yyyyMMdd-HHmmss')
    $rand = -join ((1..4) | ForEach-Object { '{0:x}' -f (Get-Random -Maximum 16) })
    return "$ts-$rand"
}

function Get-RunsRoot {
    return (Join-Path (Join-Path $script:BridgeRoot 'state') 'runs')
}

function Save-RunOutcome {
    param(
        [Parameter(Mandatory = $true)][string]$RunDir,
        [AllowEmptyString()][string]$Stdout = '',
        [AllowEmptyString()][string]$Stderr = '',
        [int]$ExitCode
    )
    Write-Utf8File -Path (Join-Path $RunDir 'stdout.json') -Content $Stdout
    Write-Utf8File -Path (Join-Path $RunDir 'stderr.log') -Content $Stderr
    # exit.txt last: its presence marks the run as finished.
    Write-Utf8File -Path (Join-Path $RunDir 'exit.txt') -Content ([string]$ExitCode)
}

function Read-RunnerInfo {
    param([Parameter(Mandatory = $true)][string]$RunDir)
    $p = Join-Path $RunDir 'runner.json'
    if (-not (Test-Path -LiteralPath $p)) { return $null }
    try { return ((Read-Utf8File -Path $p) | ConvertFrom-Json) } catch { return $null }
}

function Get-RemoteRunnerPollScript {
    param(
        [Parameter(Mandatory = $true)][string]$RootPick,
        [Parameter(Mandatory = $true)][string]$RunId
    )
    $runIdEsc = $RunId -replace "'", "''"
    return @"
$RootPick
if (-not `$meshdeckRoot) { Write-Output 'PENDING'; exit 0 }
`$base = Join-Path (Join-Path `$meshdeckRoot 'runner') 'done'
`$rf = Join-Path `$base '$runIdEsc.result.json'
if (-not (Test-Path -LiteralPath `$rf)) { Write-Output 'PENDING'; exit 0 }
`$r = [IO.File]::ReadAllText(`$rf, [Text.Encoding]::UTF8) | ConvertFrom-Json
`$of = Join-Path `$base '$runIdEsc.stdout'
`$ef = Join-Path `$base '$runIdEsc.stderr'
`$ob = if (Test-Path -LiteralPath `$of) { [Convert]::ToBase64String([IO.File]::ReadAllBytes(`$of)) } else { '' }
`$eb = if (Test-Path -LiteralPath `$ef) { [Convert]::ToBase64String([IO.File]::ReadAllBytes(`$ef)) } else { '' }
[PSCustomObject]@{ ready = `$true; exitCode = [int]`$r.exitCode; stdoutB64 = `$ob; stderrB64 = `$eb } | ConvertTo-Json -Compress
"@
}

function Receive-RunnerResult {
    # Collects a runner job result (local runner\done or remote runner\done over SSH) into state/runs/<id>.
    # Returns $true once exit.txt exists for the run.
    param(
        [Parameter(Mandatory = $true)][string]$RunDir,
        [object]$RunnerInfo = $null,
        [hashtable]$HostCache = $null
    )
    if (Test-Path -LiteralPath (Join-Path $RunDir 'exit.txt')) { return $true }
    if ($null -eq $RunnerInfo) { $RunnerInfo = Read-RunnerInfo -RunDir $RunDir }
    if ($null -eq $RunnerInfo) { return $false }
    $runId = [string]$RunnerInfo.runId

    if ([string]$RunnerInfo.location -eq 'local') {
        $doneDir = [string]$RunnerInfo.doneDir
        if ([string]::IsNullOrWhiteSpace($doneDir)) { $doneDir = Join-Path (Join-Path $script:BridgeRoot 'runner') 'done' }
        $resFile = Join-Path $doneDir "$runId.result.json"
        if (-not (Test-Path -LiteralPath $resFile)) { return $false }
        $rObj = (Read-Utf8File -Path $resFile) | ConvertFrom-Json
        $outText = Read-Utf8File -Path (Join-Path $doneDir "$runId.stdout")
        $errText = Read-Utf8File -Path (Join-Path $doneDir "$runId.stderr")
        Save-RunOutcome -RunDir $RunDir -Stdout $outText -Stderr $errText -ExitCode ([int]$rObj.exitCode)
        return $true
    }

    $hostName = [string]$RunnerInfo.host
    $resolved = $null
    if ($null -ne $HostCache -and $HostCache.ContainsKey($hostName)) {
        $resolved = $HostCache[$hostName]
    }
    else {
        $resolved = Resolve-BridgeHost -Target $hostName
        if ($null -ne $HostCache) { $HostCache[$hostName] = $resolved }
    }
    if ($null -eq $resolved -or -not $resolved.Reachable) { return $false }
    $rootPick = Get-PeerRootCandidatesScript -HostEntry $resolved.Config -Marker 'runner\agent-runner.ps1'
    $pRes = Invoke-SshScript -Alias $resolved.Alias -Script (Get-RemoteRunnerPollScript -RootPick $rootPick -RunId $runId) -TimeoutMs 30000
    if ($pRes.ExitCode -ne 0 -or $pRes.Stdout.Trim() -eq 'PENDING') { return $false }
    $line = ($pRes.Stdout.Trim() -split "`r?`n") | Where-Object { $_.Trim().StartsWith('{') } | Select-Object -Last 1
    if ([string]::IsNullOrWhiteSpace($line)) { return $false }
    $pr = $line | ConvertFrom-Json
    $outText = ''
    $errText = ''
    if (-not [string]::IsNullOrEmpty($pr.stdoutB64)) {
        $outText = [System.Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($pr.stdoutB64))
    }
    if (-not [string]::IsNullOrEmpty($pr.stderrB64)) {
        $errText = [System.Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($pr.stderrB64))
    }
    Save-RunOutcome -RunDir $RunDir -Stdout $outText -Stderr $errText -ExitCode ([int]$pr.exitCode)
    return $true
}

function Get-BackgroundWorkerScript {
    # Detached worker: runs one process, optionally feeds the prompt (from request.json) on stdin,
    # then records stdout/stderr/exit into the run directory.
    param(
        [Parameter(Mandatory = $true)][string]$FileName,
        [Parameter(Mandatory = $true)][string]$Arguments,
        [Parameter(Mandatory = $true)][string]$RunDir,
        [bool]$PromptOnStdin = $false
    )
    $template = @'
$ErrorActionPreference = 'Continue'
$runDir = '__RUN_DIR__'
$enc = New-Object Text.UTF8Encoding($false)
$psi = New-Object System.Diagnostics.ProcessStartInfo
$psi.FileName = '__FILE__'
$psi.Arguments = '__ARGS__'
$psi.UseShellExecute = $false
$psi.CreateNoWindow = $true
$psi.RedirectStandardInput = $true
$psi.RedirectStandardOutput = $true
$psi.RedirectStandardError = $true
$psi.StandardOutputEncoding = [Text.Encoding]::UTF8
$psi.StandardErrorEncoding = [Text.Encoding]::UTF8
try { [Console]::InputEncoding = $enc } catch {}
$p = [System.Diagnostics.Process]::Start($psi)
$ot = $p.StandardOutput.ReadToEndAsync()
$et = $p.StandardError.ReadToEndAsync()
try {
    if ('__STDIN__' -eq '1') {
        $req = [IO.File]::ReadAllText((Join-Path $runDir 'request.json'), [Text.Encoding]::UTF8) | ConvertFrom-Json
        $pb = $enc.GetBytes([string]$req.prompt)
        $p.StandardInput.BaseStream.Write($pb, 0, $pb.Length)
        $p.StandardInput.BaseStream.Flush()
    }
}
catch {}
finally {
    try { $p.StandardInput.Close() } catch {}
}
$p.WaitForExit()
[IO.File]::WriteAllText((Join-Path $runDir 'stdout.json'), $ot.GetAwaiter().GetResult(), $enc)
[IO.File]::WriteAllText((Join-Path $runDir 'stderr.log'), $et.GetAwaiter().GetResult(), $enc)
[IO.File]::WriteAllText((Join-Path $runDir 'exit.txt'), [string]$p.ExitCode, $enc)
'@
    $stdinFlag = if ($PromptOnStdin) { '1' } else { '0' }
    return $template.Replace('__RUN_DIR__', ($RunDir -replace "'", "''")).Replace('__FILE__', ($FileName -replace "'", "''")).Replace('__ARGS__', ($Arguments -replace "'", "''")).Replace('__STDIN__', $stdinFlag)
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
    $timeoutExplicit = $false

    $i = 1
    while ($i -lt $ArgsList.Count) {
        $tok = $ArgsList[$i]
        $low = $tok.TrimStart('-').ToLowerInvariant()
        switch ($low) {
            'engine'     { $i++; $engine = $ArgsList[$i] }
            'prompt'     { $i++; $prompt = $ArgsList[$i] }
            'cwd'        { $i++; $cwd = $ArgsList[$i] }
            'timeoutsec' { $i++; $timeoutSec = [int]$ArgsList[$i]; $timeoutExplicit = $true }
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
        throw "Runner mode (-UseRunner) queues the job for the Windows agent-runner Scheduled Task (runs in the user's interactive logon session) and is Windows-only. Omit -UseRunner for Linux host '$targetHost'."
    }

    $runId = New-RunId
    $runDir = Join-Path (Get-RunsRoot) $runId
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
    if ($useRunner -and $timeoutExplicit) {
        # The runner kills the job after this many seconds (runner default applies otherwise).
        $requestObj | Add-Member -NotePropertyName 'jobTimeoutSec' -NotePropertyValue $timeoutSec
    }
    $reqPath = Join-Path $runDir 'request.json'
    $requestJson = $requestObj | ConvertTo-Json -Depth 6
    Write-Utf8File -Path $reqPath -Content $requestJson

    if ($useRunner) {
        $hostCache = @{}
        if ($isLocal) {
            $runnerBase = Join-Path $script:BridgeRoot 'runner'
            $queueDir = Join-Path $runnerBase 'queue'
            if (-not (Test-Path -LiteralPath $queueDir)) { [void](New-Item -ItemType Directory -Path $queueDir -Force) }
            Write-Utf8File -Path (Join-Path $queueDir "$runId.job.json") -Content $requestJson
            $runnerInfo = [PSCustomObject]@{
                runId    = $runId
                location = 'local'
                host     = $targetHost
                alias    = 'local'
                doneDir  = (Join-Path $runnerBase 'done')
                queuedAt = (Get-Date).ToUniversalTime().ToString('o')
            }
        }
        else {
            # M-3: the job JSON (with the prompt) travels on stdin, never on the 8191-char cmd.exe command line.
            $jobBytes = (Get-Utf8NoBom).GetBytes($requestJson)
            # Spec 6.1 (M-5): bridgePath -> %USERPROFILE%\meshdeck -> legacy roots; first one with runner\agent-runner.ps1.
            $rootPick = Get-PeerRootCandidatesScript -HostEntry $resolved.Config -Marker 'runner\agent-runner.ps1'
            $remoteQueueScript = @"
`$ErrorActionPreference = 'Stop'
$rootPick
if (-not `$meshdeckRoot) { throw 'remote_runner_not_found: runner\agent-runner.ps1 not found under bridgePath, %USERPROFILE%\meshdeck or legacy roots' }
`$base = Join-Path `$meshdeckRoot 'runner'
`$q = Join-Path `$base 'queue'
if (-not (Test-Path -LiteralPath `$q)) { New-Item -ItemType Directory -Path `$q -Force | Out-Null }
`$ms = New-Object IO.MemoryStream
[Console]::OpenStandardInput().CopyTo(`$ms)
`$bytes = `$ms.ToArray()
if (`$bytes.Length -ge 3 -and `$bytes[0] -eq 0xEF -and `$bytes[1] -eq 0xBB -and `$bytes[2] -eq 0xBF) { `$bytes = `$bytes[3..(`$bytes.Length - 1)] }
if (`$bytes.Length -eq 0) { throw 'empty job on stdin' }
`$tmp = Join-Path `$q '$runId.job.tmp'
[IO.File]::WriteAllBytes(`$tmp, [byte[]]`$bytes)
Move-Item -LiteralPath `$tmp -Destination (Join-Path `$q '$runId.job.json') -Force
Write-Output 'QUEUED'
"@
            $qRes = Invoke-SshScript -Alias $resolved.Alias -Script $remoteQueueScript -TimeoutMs 30000 -StdinBytes $jobBytes
            if ($qRes.ExitCode -ne 0) {
                throw "Failed to enqueue remote runner job: $($qRes.Stderr)"
            }
            $runnerInfo = [PSCustomObject]@{
                runId    = $runId
                location = 'remote'
                host     = $targetHost
                alias    = $resolved.Alias
                doneDir  = ''
                queuedAt = (Get-Date).ToUniversalTime().ToString('o')
            }
            $hostCache[$targetHost] = $resolved
        }
        Write-Utf8File -Path (Join-Path $runDir 'runner.json') -Content ($runnerInfo | ConvertTo-Json -Depth 4)

        if ($background) {
            Write-Output "STARTED (runner/$($runnerInfo.location)): runId=$runId host=$targetHost engine=$engine"
            Write-Output "Collect the result with: pc wait $runId   (or pc logs $runId)"
            exit 0
        }
        $deadline = (Get-Date).AddSeconds($timeoutSec)
        while ((Get-Date) -lt $deadline) {
            if (Receive-RunnerResult -RunDir $runDir -RunnerInfo $runnerInfo -HostCache $hostCache) {
                Show-RunResult -RunId $runId -RunDir $runDir -JsonMode $jsonMode
                $code = 0
                [void][int]::TryParse((Read-Utf8File -Path (Join-Path $runDir 'exit.txt')).Trim(), [ref]$code)
                exit $code
            }
            Start-Sleep -Seconds 2
        }
        throw "Runner job not finished after ${timeoutSec}s (runId=$runId). It keeps running in the runner; collect it later with: pc wait $runId"
    }

    # Windows targets read the prompt from stdin (not from the command line); Linux keeps the bash/base64 form.
    $promptOnStdin = ($platform -ne 'linux')
    $agentScript = Build-AgentCommand -Engine $engine -Prompt $prompt -Cwd $cwd -AllowWrite:$allowWrite -ModelHint $modelHint -Platform $platform -PromptFromStdin:$promptOnStdin
    $promptBytes = (Get-Utf8NoBom).GetBytes($prompt)

    if ($background) {
        $bgScriptPath = Join-Path $runDir 'bg-worker.ps1'
        if ($isLocal) {
            $agentB64 = [Convert]::ToBase64String([System.Text.Encoding]::Unicode.GetBytes($agentScript))
            $bgBody = Get-BackgroundWorkerScript -FileName 'powershell.exe' -Arguments "-NoProfile -NonInteractive -ExecutionPolicy Bypass -EncodedCommand $agentB64" -RunDir $runDir -PromptOnStdin $true
        }
        elseif ($platform -eq 'linux') {
            Assert-SafeSshAlias -Alias $resolved.Alias
            $agentCmdB64 = [Convert]::ToBase64String([System.Text.Encoding]::UTF8.GetBytes($agentScript))
            $bgBody = Get-BackgroundWorkerScript -FileName 'ssh.exe' -Arguments "-o BatchMode=yes -o ConnectTimeout=8 $($resolved.Alias) `"bash -lc 'printf %s $agentCmdB64 | base64 -d | bash'`"" -RunDir $runDir -PromptOnStdin $false
        }
        else {
            Assert-SafeSshAlias -Alias $resolved.Alias
            $encCmd = ConvertTo-EncodedPsCommand -Script $agentScript -Shell 'powershell'
            $bgBody = Get-BackgroundWorkerScript -FileName 'ssh.exe' -Arguments "-o BatchMode=yes -o ConnectTimeout=8 $($resolved.Alias) `"$encCmd`"" -RunDir $runDir -PromptOnStdin $true
        }
        Write-Utf8File -Path $bgScriptPath -Content $bgBody
        Start-Process -FilePath (Get-PreferredPowerShell) -ArgumentList "-NoProfile -ExecutionPolicy Bypass -File `"$bgScriptPath`"" -WindowStyle Hidden | Out-Null
        Write-Output "STARTED (background): runId=$runId host=$targetHost platform=$platform engine=$engine modelHint=$modelHint"
        exit 0
    }

    if ($isLocal) {
        $execRes = Invoke-LocalScript -Script $agentScript -TimeoutMs ($timeoutSec * 1000) -StdinBytes $promptBytes
    }
    elseif ($platform -eq 'linux') {
        $execRes = Invoke-SshBashScript -Alias $resolved.Alias -Script $agentScript -TimeoutMs ($timeoutSec * 1000)
    }
    else {
        $execRes = Invoke-SshScript -Alias $resolved.Alias -Script $agentScript -TimeoutMs ($timeoutSec * 1000) -StdinBytes $promptBytes
    }
    Save-RunOutcome -RunDir $runDir -Stdout $execRes.Stdout -Stderr $execRes.Stderr -ExitCode $execRes.ExitCode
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

$script:RunLostAfterDays = 7

function Invoke-Runs {
    $runsRoot = Get-RunsRoot
    if (-not (Test-Path -LiteralPath $runsRoot)) {
        Write-Output "(no runs yet)"
        return
    }
    $dirs = @(Get-ChildItem -LiteralPath $runsRoot -Directory | Sort-Object -Property Name -Descending)
    if ($dirs.Count -eq 0) {
        Write-Output "(no runs yet)"
        return
    }
    $hostCache = @{}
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
        if (-not (Test-Path -LiteralPath $exitPath)) {
            # Runner jobs (-UseRunner, incl. -Background) are collected from runner\done on demand.
            try { [void](Receive-RunnerResult -RunDir $d.FullName -HostCache $hostCache) } catch {}
        }
        $st = 'RUNNING'
        if (Test-Path -LiteralPath $exitPath) {
            $st = 'EXIT:' + (Read-Utf8File -Path $exitPath).Trim()
        }
        elseif (((Get-Date) - $d.LastWriteTime).TotalDays -gt $script:RunLostAfterDays) {
            # m-4: the runner prunes runner\done after 7 days; a run with no result after that is lost.
            $st = 'LOST'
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
    $runDir = Join-Path (Get-RunsRoot) $runId
    if (-not (Test-Path -LiteralPath $runDir)) {
        throw "Run not found: $runId"
    }
    $exitPath = Join-Path $runDir 'exit.txt'
    $runnerInfo = Read-RunnerInfo -RunDir $runDir
    $hostCache = @{}
    $deadline = (Get-Date).AddSeconds($timeoutSec)
    while ((Get-Date) -lt $deadline) {
        if (-not (Test-Path -LiteralPath $exitPath) -and $null -ne $runnerInfo) {
            try { [void](Receive-RunnerResult -RunDir $runDir -RunnerInfo $runnerInfo -HostCache $hostCache) }
            catch { Write-Warning "Runner result poll failed: $($_.Exception.Message)" }
        }
        if (Test-Path -LiteralPath $exitPath) {
            Show-RunResult -RunId $runId -RunDir $runDir -JsonMode $false
            $code = 0
            [void][int]::TryParse((Read-Utf8File -Path $exitPath).Trim(), [ref]$code)
            exit $code
        }
        Start-Sleep -Seconds 2
    }
    # m-1: Write-Error would throw under $ErrorActionPreference='Stop' and turn this into exit 1.
    [Console]::Error.WriteLine("Timed out waiting for runId=$runId after ${timeoutSec}s")
    exit 124
}

function Invoke-Logs {
    param([string[]]$ArgsList)
    if ($ArgsList.Count -lt 1) {
        throw "Usage: pc logs <runId>"
    }
    $runId = $ArgsList[0]
    $runDir = Join-Path (Get-RunsRoot) $runId
    if (-not (Test-Path -LiteralPath $runDir)) {
        throw "Run not found: $runId"
    }
    if (-not (Test-Path -LiteralPath (Join-Path $runDir 'exit.txt'))) {
        try { [void](Receive-RunnerResult -RunDir $runDir) }
        catch { Write-Warning "Runner result poll failed: $($_.Exception.Message)" }
    }
    foreach ($name in @('request.json', 'runner.json', 'exit.txt', 'stdout.json', 'stderr.log')) {
        $p = Join-Path $runDir $name
        if ($name -eq 'runner.json' -and -not (Test-Path -LiteralPath $p)) { continue }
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

    $ideArgs = @(Get-IdeLaunchArgs -Alias $resolved.Alias -RemotePath $remotePath)
    if (-not [string]::IsNullOrWhiteSpace($exe)) {
        Write-Output "Launching Antigravity Connect over SSH -> $($resolved.Alias)"
        if (-not [string]::IsNullOrWhiteSpace($remotePath)) {
            Write-Output "Remote path: $remotePath"
        }
        & $exe @ideArgs
        exit $LASTEXITCODE
    }

    Write-Output "Antigravity CLI ('antigravity') was not found on this machine."
    Write-Output "Install Antigravity or run manually:"
    Write-Output "  antigravity $($ideArgs -join ' ')"
    Write-Output "Or in Antigravity UI, use: Create New Project > SSH Host... -> $($resolved.Alias)"
}

function Get-IdeLaunchArgs {
    # Without a path: --ssh-host=<alias>. With a path: the VS Code-family remote folder URI
    # (vscode-remote://ssh-remote+<alias>/<abs path>), each path segment percent-encoded.
    param(
        [Parameter(Mandatory = $true)][string]$Alias,
        [string]$RemotePath = ''
    )
    Assert-SafeSshAlias -Alias $Alias
    if ([string]::IsNullOrWhiteSpace($RemotePath)) {
        return @("--ssh-host=$Alias")
    }
    $norm = $RemotePath -replace '\\', '/'
    if (-not $norm.StartsWith('/')) {
        throw "Remote path must be absolute (start with '/'): $RemotePath"
    }
    $encoded = (($norm -split '/') | ForEach-Object { [Uri]::EscapeDataString($_) }) -join '/'
    return @('--folder-uri', "vscode-remote://ssh-remote+$Alias$encoded")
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

function Test-IsWindowsHost {
    return ([System.Environment]::OSVersion.Platform -eq [System.PlatformID]::Win32NT)
}

function Initialize-DpapiType {
    if (-not ('System.Security.Cryptography.ProtectedData' -as [type])) {
        Add-Type -AssemblyName System.Security
    }
}

function Protect-RustDeskSecret {
    # Windows: DPAPI (CurrentUser) -> "dpapi:<base64>". Other platforms: returned as-is (file is chmod 600).
    param([AllowEmptyString()][string]$PlainText)
    if ([string]::IsNullOrEmpty($PlainText) -or -not (Test-IsWindowsHost)) { return $PlainText }
    if ($PlainText.StartsWith('dpapi:', [System.StringComparison]::Ordinal)) { return $PlainText }
    Initialize-DpapiType
    $bytes = (Get-Utf8NoBom).GetBytes($PlainText)
    $enc = [System.Security.Cryptography.ProtectedData]::Protect($bytes, $null, [System.Security.Cryptography.DataProtectionScope]::CurrentUser)
    return ('dpapi:' + [Convert]::ToBase64String($enc))
}

function Unprotect-RustDeskSecret {
    param([AllowEmptyString()][string]$StoredValue)
    if ([string]::IsNullOrEmpty($StoredValue) -or -not $StoredValue.StartsWith('dpapi:', [System.StringComparison]::Ordinal)) {
        return $StoredValue
    }
    if (-not (Test-IsWindowsHost)) {
        throw "RustDesk password store holds a DPAPI-encrypted value, which can only be decrypted on Windows by the same user."
    }
    Initialize-DpapiType
    $enc = [Convert]::FromBase64String($StoredValue.Substring(6))
    $bytes = [System.Security.Cryptography.ProtectedData]::Unprotect($enc, $null, [System.Security.Cryptography.DataProtectionScope]::CurrentUser)
    return (Get-Utf8NoBom).GetString($bytes)
}

function Read-RustDeskPasswordStore {
    # Returns plaintext passwords in memory. On Windows, a store that still holds plaintext values
    # is rewritten once in DPAPI-encrypted form (automatic migration).
    $path = Get-RustDeskPasswordStorePath
    $passwords = [ordered]@{}
    $needsMigration = $false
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
                    $rawVal = ''
                    if ($null -ne $val.PSObject.Properties['password'] -and $null -ne $val.password) {
                        $storedPw = [string]$val.password
                        if (-not [string]::IsNullOrEmpty($storedPw) -and -not $storedPw.StartsWith('dpapi:', [System.StringComparison]::Ordinal)) {
                            $needsMigration = $true
                        }
                        # M-6: one undecryptable value (other user / other PC / corrupted) must not stop gui-pw or gui.
                        # The entry is treated as not set; the original stored value is kept for write-back.
                        try {
                            $pwVal = Unprotect-RustDeskSecret -StoredValue $storedPw
                        }
                        catch {
                            $pwVal = ''
                            $rawVal = $storedPw
                            [Console]::Error.WriteLine("WARNING: cannot decrypt the stored RustDesk password for '$normKey' (treated as not set; run: pc gui-pw setup $normKey -Rotate): $(([string]$_.Exception.Message).Trim())")
                        }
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
                        rawPassword = $rawVal
                    }
                }
            }
        }
    }
    $store = [ordered]@{
        version   = 1
        passwords = $passwords
    }
    if ($needsMigration -and (Test-IsWindowsHost)) {
        try {
            Write-RustDeskPasswordStore -Store $store
        }
        catch {
            Write-Warning "Failed to migrate RustDesk password store to DPAPI: $($_.Exception.Message)"
        }
    }
    return $store
}

function Write-RustDeskPasswordStore {
    # Takes plaintext passwords; on Windows each value is written DPAPI-encrypted ("dpapi:" prefix).
    param(
        [Parameter(Mandatory = $true)]
        [object]$Store
    )
    $path = Get-RustDeskPasswordStorePath
    $outPasswords = [ordered]@{}
    foreach ($key in @($Store.passwords.Keys)) {
        $entry = $Store.passwords[$key]
        if ($null -eq $entry) { continue }
        $plain = [string]$entry['password']
        $storedOut = ''
        if (-not [string]::IsNullOrEmpty($plain)) {
            $storedOut = Protect-RustDeskSecret -PlainText $plain
        }
        elseif ($entry.Contains('rawPassword') -and -not [string]::IsNullOrEmpty([string]$entry['rawPassword'])) {
            # M-6: keep a value we could not decrypt exactly as it was stored.
            $storedOut = [string]$entry['rawPassword']
        }
        $outPasswords[$key] = [ordered]@{
            password    = $storedOut
            updatedAt   = [string]$entry['updatedAt']
            provisioned = [bool]$entry['provisioned']
        }
    }
    $outStore = [ordered]@{
        version   = 1
        passwords = $outPasswords
    }
    $json = $outStore | ConvertTo-Json -Depth 6
    # m-2: temp file + replace, so a crash mid-write never loses the existing store.
    Write-MsgStateFileAtomic -Path $path -Content ($json + "`n")
    if (-not (Test-IsWindowsHost)) {
        try { & chmod 600 -- $path 2>&1 | Out-Null } catch { Write-Warning "Failed to chmod 600 ${path}: $($_.Exception.Message)" }
        return
    }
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
    Assert-SafeSshAlias -Alias $Alias
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = 'ssh.exe'
    $psi.Arguments = "-o BatchMode=yes -o ConnectTimeout=$ConnectTimeout $Alias " + (ConvertTo-WinArg -Value $RemoteCommand)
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
        Start-ProcessNoBom -Process $proc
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

function Invoke-GuiPwLocked {
    # One setup at a time: two runs would generate different passwords (target and store disagree) or lose an entry.
    param([string[]]$ArgsList)
    if ($ArgsList.Count -lt 1 -or $ArgsList[0].ToLowerInvariant() -ne 'setup') { Invoke-GuiPw -ArgsList $ArgsList; return }
    $stateDir = Split-Path -Parent (Get-RustDeskPasswordStorePath)
    if (-not (Test-Path -LiteralPath $stateDir)) { [void](New-Item -ItemType Directory -Path $stateDir -Force) }
    $lockPath = Join-Path $stateDir 'gui-pw.lock'
    $lock = $null
    $deadline = (Get-Date).AddSeconds(50)
    while ($null -eq $lock) {
        try { $lock = [System.IO.File]::Open($lockPath, [System.IO.FileMode]::OpenOrCreate, [System.IO.FileAccess]::ReadWrite, [System.IO.FileShare]::None) }
        catch [System.IO.IOException] {
            if ((Get-Date) -gt $deadline) { throw 'Another RustDesk password setup is still running. Try again in a minute.' }
            Start-Sleep -Milliseconds 300
        }
    }
    try { Invoke-GuiPw -ArgsList $ArgsList }
    finally { $lock.Dispose() }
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

    # M-6: validate that the password store can be read and written (DPAPI) BEFORE the password on the
    # target is changed, so a store problem never leaves a new password that was not saved.
    try {
        $null = Read-RustDeskPasswordStore
        $null = Protect-RustDeskSecret -PlainText 'store-check-0000'
    }
    catch {
        throw "RustDesk password store is not usable; the password on '$hostKey' was NOT changed: $($_.Exception.Message)"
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
        # rustdesk.exe exits 0 even on failure; only "Done!" means that the password was really set.
        $rdOut = (& $rdPath --password $pw 2>&1 | Out-String).Trim()
        if ($rdOut -notmatch 'Done!') {
            throw "RustDesk did not accept the password: $($rdOut.Replace($pw, '***')). Run as Administrator with the RustDesk service running."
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
            $userArg = '"$(id -un)"'
            if (-not [string]::IsNullOrWhiteSpace($remoteUser)) {
                $userArg = ConvertTo-PosixSingleQuoted -Value $remoteUser
            }
            # Spec 6.1: try the MeshDeck helper first; on failure retry the legacy helper exactly once.
            $helpers = @('/usr/local/bin/meshdeck-set-rustdesk-pw')
            # MIGRATION(legacy-rustdesk-helper): peers not yet migrated still have only the old helper/sudoers rule.
            $helpers += '/usr/local/bin/pc-bridge-set-rustdesk-pw'
            $res = $null
            $errDetails = @()
            foreach ($helper in $helpers) {
                $remoteCmd = 'sudo -n ' + $helper + ' ' + $userArg
                $res = Invoke-SshWithStdin -Alias $resolved.Alias -RemoteCommand $remoteCmd -StdinText ($pw + "`n") -TimeoutMs 60000
                if ($res.ExitCode -eq 0) { break }
                $errDetails += ("{0}: exit {1}: {2}" -f $helper, $res.ExitCode, ($res.Stderr.Trim() + ' ' + $res.Stdout.Trim()).Trim())
            }
            if ($res.ExitCode -ne 0) {
                $errDetail = ($errDetails -join '; ')
                throw "Failed to configure RustDesk password on Linux peer '$hostKey' (exit $($res.ExitCode)): $errDetail`nIf the helper wrapper or sudoers rule is missing, run on peer:`n  bash ~/meshdeck/setup/install-bridge.sh --repair-rustdesk --allow-bridge-sudo"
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
$rdOut = (& $rdPath --password $pw 2>&1 | Out-String).Trim()
if ($rdOut -notmatch 'Done!') {
    [Console]::Error.WriteLine("RUSTDESK_SET_PW_FAILED:" + $rdOut.Replace($pw, '***'))
    if ($rdOut -match 'administrative privileges') { [Console]::Error.WriteLine('ADMIN_REQUIRED') }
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

    try {
        $store = Read-RustDeskPasswordStore
        $store.passwords[$hostKey] = [ordered]@{
            password    = $pw
            updatedAt   = (Get-Date).ToString('o')
            provisioned = $true
        }
        Write-RustDeskPasswordStore -Store $store
    }
    catch {
        throw "The RustDesk password on '$hostKey' was changed but could not be saved locally ($($_.Exception.Message)). Fix the store, then run: pc gui-pw setup $hostKey -Rotate"
    }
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
                "Run on peer: bash ~/meshdeck/setup/install-bridge.sh --repair-rustdesk"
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

function Get-LegacyLeftoverWarnings {
    # Spec 6.2 step 4: read-only scan for pre-MeshDeck names left on this machine. Never changes anything.
    $warnings = @()
    try {
        # MIGRATION(legacy-names): old scheduled tasks (TwoPC-Bridge-AgentRunner etc.).
        $oldTasks = @(Get-ScheduledTask -TaskName 'TwoPC-Bridge-*' -ErrorAction SilentlyContinue)
        foreach ($t in $oldTasks) {
            $warnings += "legacy scheduled task '$($t.TaskName)' still registered (re-run setup/Install-Bridge.ps1 or Unregister-ScheduledTask)"
        }
    }
    catch { }
    try {
        # MIGRATION(legacy-names): old firewall rules.
        $oldRules = @(Get-NetFirewallRule -Name 'TwoPC-Bridge-*' -ErrorAction SilentlyContinue)
        foreach ($r in $oldRules) {
            $warnings += "legacy firewall rule '$($r.Name)' still present (re-run setup/Install-Bridge.ps1 as Administrator)"
        }
    }
    catch { }
    $markerFiles = @(
        (Join-Path (Join-Path $env:USERPROFILE '.ssh') 'config'),
        (Join-Path (Join-Path $env:ProgramData 'ssh') 'sshd_config')
    )
    foreach ($f in $markerFiles) {
        if ([string]::IsNullOrWhiteSpace($f)) { continue }
        try {
            if (-not (Test-Path -LiteralPath $f)) { continue }
            $text = [System.IO.File]::ReadAllText($f)
            # MIGRATION(legacy-names): old managed-block markers in ssh_config / sshd_config.
            if ($text -match '#\s*BEGIN\s+(TWO-)?PC-BRIDGE') {
                $warnings += "legacy managed-block marker found in $f (re-run setup/Install-Bridge.ps1 / setup/Register-PeerKey.ps1)"
            }
        }
        catch { }
    }
    try {
        $userPath = [Environment]::GetEnvironmentVariable('Path', 'User')
        foreach ($item in @(([string]$userPath) -split ';')) {
            $trimmed = $item.Trim().TrimEnd('\')
            # MIGRATION(legacy-names): old bridge folder on the user PATH.
            if ($trimmed.EndsWith('\PCsetup\bridge', [System.StringComparison]::OrdinalIgnoreCase)) {
                $warnings += "legacy User PATH entry '$trimmed' (re-run setup/Install-Bridge.ps1 to replace it with the MeshDeck root)"
            }
        }
    }
    catch { }
    return $warnings
}

function Invoke-Doctor {
    param([string[]]$ArgsList)
    foreach ($w in @(Get-LegacyLeftoverWarnings)) {
        Write-Warning "doctor: $w"
    }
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


# ---------------------------------------------------------------------------
# pc msg (spec docs/design/messaging.md 5.5 / 5.6)
# Exit codes: 0 ok, 1 usage / invalid input / HTTP 400-class, 2 wait timed out,
#             3 hub not configured / unreachable, 4 authentication error (401/403)
# ---------------------------------------------------------------------------

$script:MsgUsage = @"
Usage:
  pc msg send <to> <text> [-Kind chat] [-Meta '<json>'] [-MetaFile <path|->] [-TextFile <path|->]
  pc msg inbox [-Since <n>] [-All] [-Everyone] [-Limit 100] [-Json]
  pc msg wait [-Since <n>] [-Timeout 120] [-PollSec 2] [-Everyone] [-Json]
  pc msg login <hubUrl> <msgToken> [-HostId <id>]
  pc msg whoami
"@

$script:MsgKinds = @('chat', 'question', 'answer', 'done', 'manifest', 'status')
$script:MsgRequestTimeoutMs = 35000

# PowerShell 7 turns ISO-8601 strings into DateTime unless -DateKind String (7.5+) is given.
$script:MsgJsonHasDateKind = (Get-Command -Name ConvertFrom-Json).Parameters.ContainsKey('DateKind')

function ConvertFrom-MsgJson {
    param([string]$Text)
    if ($script:MsgJsonHasDateKind) {
        return ($Text | ConvertFrom-Json -DateKind String)
    }
    return ($Text | ConvertFrom-Json)
}

function Format-MsgTs {
    param([object]$Value)
    if ($Value -is [DateTime]) {
        return $Value.ToUniversalTime().ToString("yyyy-MM-dd'T'HH:mm:ss'Z'", [System.Globalization.CultureInfo]::InvariantCulture)
    }
    return [string]$Value
}

function Write-MsgError {
    param([string]$Message)
    [Console]::Error.WriteLine("ERROR: $Message")
}

function Get-MsgStateDir {
    return (Join-Path $script:BridgeRoot 'state')
}

function Read-StdinUtf8 {
    $stream = [Console]::OpenStandardInput()
    $ms = New-Object System.IO.MemoryStream
    try {
        $stream.CopyTo($ms)
        $bytes = $ms.ToArray()
    }
    finally {
        $ms.Dispose()
    }
    $text = (New-Object System.Text.UTF8Encoding($false)).GetString($bytes)
    if ($text.Length -gt 0 -and $text[0] -eq [char]0xFEFF) { $text = $text.Substring(1) }
    return $text
}

function Read-MsgInputFile {
    param([string]$Path)
    if ($Path -eq '-') { return (Read-StdinUtf8) }
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) {
        throw "file not found: $Path"
    }
    return [System.IO.File]::ReadAllText((Resolve-Path -LiteralPath $Path).ProviderPath, [System.Text.Encoding]::UTF8)
}

function Write-MsgStateFileAtomic {
    # Write UTF-8 (no BOM) to a temp file in the same folder, then replace/move into place.
    param(
        [string]$Path,
        [string]$Content
    )
    $dir = Split-Path -Parent $Path
    if (-not (Test-Path -LiteralPath $dir)) {
        [void](New-Item -ItemType Directory -Path $dir -Force)
    }
    $tmp = Join-Path $dir ('.' + [System.IO.Path]::GetFileName($Path) + '.' + [guid]::NewGuid().ToString('N') + '.tmp')
    [System.IO.File]::WriteAllText($tmp, $Content, (Get-Utf8NoBom))
    try {
        if (Test-Path -LiteralPath $Path -PathType Leaf) {
            [System.IO.File]::Replace($tmp, $Path, [NullString]::Value)
        }
        else {
            [System.IO.File]::Move($tmp, $Path)
        }
    }
    catch {
        Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue
        throw
    }
    $onLinux = $false
    $isLinuxVar = Get-Variable -Name 'IsLinux' -ErrorAction SilentlyContinue
    if ($null -ne $isLinuxVar -and $isLinuxVar.Value) { $onLinux = $true }
    if ($onLinux) {
        try { & chmod 600 $Path } catch {}
    }
}

function ConvertFrom-MsgArgs {
    # Parses $Rest-style arguments. Option names are case-insensitive and may start with '-' or '--'.
    # Only names listed in $ValueOptions / $SwitchOptions are options; anything else is positional.
    param(
        [string[]]$ArgsList,
        [string[]]$ValueOptions = @(),
        [string[]]$SwitchOptions = @()
    )
    $opts = @{}
    $pos = @()
    $endOfOptions = $false
    $i = 0
    while ($i -lt $ArgsList.Count) {
        $tok = [string]$ArgsList[$i]
        if (-not $endOfOptions -and $tok -eq '--') {
            $endOfOptions = $true
            $i++
            continue
        }
        if (-not $endOfOptions -and $tok.Length -gt 1 -and $tok.StartsWith('-')) {
            $name = $tok.TrimStart('-')
            $inlineVal = $null
            $colon = $name.IndexOf(':')
            if ($colon -gt 0) {
                $inlineVal = $name.Substring($colon + 1)
                $name = $name.Substring(0, $colon)
            }
            $low = $name.ToLowerInvariant()
            if ($ValueOptions -contains $low) {
                if ($opts.ContainsKey($low)) { throw "option -$name given more than once" }
                if ($null -ne $inlineVal) {
                    $opts[$low] = $inlineVal
                }
                else {
                    if ($i + 1 -ge $ArgsList.Count) { throw "option -$name requires a value" }
                    $i++
                    $opts[$low] = [string]$ArgsList[$i]
                }
                $i++
                continue
            }
            if ($SwitchOptions -contains $low) {
                $opts[$low] = $true
                $i++
                continue
            }
            if ($tok.StartsWith('-') -and $tok -match '^--?[A-Za-z][A-Za-z-]*$') {
                throw "unknown option: $tok"
            }
        }
        $pos += $tok
        $i++
    }
    return [PSCustomObject]@{ Options = $opts; Positional = [string[]]@($pos) }
}

function ConvertTo-MsgInt {
    param(
        [string]$Value,
        [string]$Name,
        [long]$Min,
        [long]$Max
    )
    $s = ([string]$Value).Trim()
    if ($s -notmatch '^\d{1,10}$') { throw "-$Name must be an integer between $Min and $Max" }
    $n = [long]$s
    if ($n -lt $Min -or $n -gt $Max) { throw "-$Name must be an integer between $Min and $Max" }
    return $n
}

function Get-MsgEndpointOrExit {
    $ep = Get-HubEndpoint -BridgeRoot $script:BridgeRoot
    if ($ep.ExitCode -ne 0) {
        Write-MsgError $ep.Error
        exit ([int]$ep.ExitCode)
    }
    return $ep
}

function Invoke-HubRequestOnce {
    # One HTTP request. Returns Status (0 when no response was received), Body, Json, Transient, Error.
    param(
        [object]$Endpoint,
        [string]$Method,
        [string]$PathAndQuery,
        [string]$Body = '',
        [int]$TimeoutMs = 35000
    )
    $url = $Endpoint.BaseUrl.TrimEnd('/') + $PathAndQuery
    $status = 0
    $text = ''
    $transient = $false
    $err = ''
    try {
        $req = [System.Net.HttpWebRequest]::Create($url)
        $req.Method = $Method
        $req.Proxy = $null
        $req.Timeout = $TimeoutMs
        $req.ReadWriteTimeout = $TimeoutMs
        $req.KeepAlive = $false
        $req.Accept = 'application/json'
        $req.Headers.Add('X-MeshDeck-Token', $Endpoint.Token)
        if (-not [string]::IsNullOrEmpty($Body)) {
            $bytes = (New-Object System.Text.UTF8Encoding($false)).GetBytes($Body)
            $req.ContentType = 'application/json'
            $req.ContentLength = $bytes.Length
            $rs = $req.GetRequestStream()
            try { $rs.Write($bytes, 0, $bytes.Length) } finally { $rs.Dispose() }
        }
        $resp = $req.GetResponse()
        try {
            $status = [int]$resp.StatusCode
            $sr = New-Object System.IO.StreamReader($resp.GetResponseStream(), [System.Text.Encoding]::UTF8)
            try { $text = $sr.ReadToEnd() } finally { $sr.Dispose() }
        }
        finally {
            $resp.Close()
        }
    }
    catch {
        $ex = $_.Exception
        while ($null -ne $ex -and -not ($ex -is [System.Net.WebException]) -and $null -ne $ex.InnerException) {
            $ex = $ex.InnerException
        }
        if ($ex -is [System.Net.WebException] -and $null -ne $ex.Response) {
            $resp = $ex.Response
            try {
                $status = [int]$resp.StatusCode
                $sr = New-Object System.IO.StreamReader($resp.GetResponseStream(), [System.Text.Encoding]::UTF8)
                try { $text = $sr.ReadToEnd() } finally { $sr.Dispose() }
            }
            catch {
                $text = ''
            }
            finally {
                $resp.Close()
            }
        }
        else {
            $transient = $true
            $err = $_.Exception.Message
        }
    }
    $json = $null
    if (-not [string]::IsNullOrWhiteSpace($text)) {
        try { $json = ConvertFrom-MsgJson -Text $text } catch { $json = $null }
    }
    if ($status -ge 500) { $transient = $true }
    return [PSCustomObject]@{
        Status    = $status
        Body      = $text
        Json      = $json
        Transient = $transient
        Error     = $err
        Url       = $url
    }
}

function Get-HubErrorText {
    param([object]$Result)
    if ($Result.Status -eq 0) {
        return ("hub unreachable ({0}): {1}" -f $Result.Url, $Result.Error)
    }
    $code = ''
    $message = ''
    if ($null -ne $Result.Json) {
        $code = [string](Get-ObjectPropertyValueLocal -Object $Result.Json -Name 'error')
        $message = [string](Get-ObjectPropertyValueLocal -Object $Result.Json -Name 'message')
    }
    $s = "HTTP $($Result.Status)"
    if (-not [string]::IsNullOrWhiteSpace($code)) { $s += " $code" }
    if (-not [string]::IsNullOrWhiteSpace($message)) { $s += ": $message" }
    elseif ([string]::IsNullOrWhiteSpace($code) -and -not [string]::IsNullOrWhiteSpace($Result.Body)) {
        $b = $Result.Body.Trim()
        if ($b.Length -gt 200) { $b = $b.Substring(0, 200) + '...' }
        $s += ": $b"
    }
    return $s
}

function Get-ObjectPropertyValueLocal {
    param(
        [object]$Object,
        [string]$Name
    )
    if ($null -eq $Object) { return $null }
    $p = $Object.PSObject.Properties[$Name]
    if ($null -eq $p) { return $null }
    return $p.Value
}

function Get-HubResultExitCode {
    # Maps a final (non-2xx) result to the pc msg exit code.
    param([object]$Result)
    if ($Result.Status -eq 401 -or $Result.Status -eq 403) { return 4 }
    if ($Result.Status -ge 400 -and $Result.Status -lt 500) { return 1 }
    return 3
}

function Invoke-HubRequestWithRetry {
    # send / inbox: 35 s per request; a transient failure is retried once (U-07).
    param(
        [object]$Endpoint,
        [string]$Method,
        [string]$PathAndQuery,
        [string]$Body = ''
    )
    $r = Invoke-HubRequestOnce -Endpoint $Endpoint -Method $Method -PathAndQuery $PathAndQuery -Body $Body -TimeoutMs $script:MsgRequestTimeoutMs
    if ($r.Transient) {
        Start-Sleep -Seconds 1
        $r = Invoke-HubRequestOnce -Endpoint $Endpoint -Method $Method -PathAndQuery $PathAndQuery -Body $Body -TimeoutMs $script:MsgRequestTimeoutMs
    }
    return $r
}

function Get-MsgSeq {
    param([object]$Message)
    $v = Get-ObjectPropertyValueLocal -Object $Message -Name 'seq'
    if ($null -eq $v) { return [long]0 }
    try { return [long]$v } catch { return [long]0 }
}

function Get-HubMessagesAll {
    # GET /api/messages from $Since, following more:true until everything is read.
    # Returns Ok, Result (last HTTP result), LastSeq, Gap, Messages, MaxSeq.
    param(
        [object]$Endpoint,
        [long]$Since,
        [int]$Limit = 100,
        [switch]$NoRetry,
        [int]$TimeoutMs = 35000
    )
    $all = New-Object System.Collections.ArrayList
    $cur = $Since
    $lastSeq = [long]0
    $gap = $false
    $maxSeq = $Since
    $first = $true
    while ($true) {
        $q = '/api/messages?since={0}&limit={1}' -f $cur, $Limit
        if ($NoRetry) {
            $r = Invoke-HubRequestOnce -Endpoint $Endpoint -Method 'GET' -PathAndQuery $q -TimeoutMs $TimeoutMs
        }
        else {
            $r = Invoke-HubRequestWithRetry -Endpoint $Endpoint -Method 'GET' -PathAndQuery $q
        }
        if ($r.Status -lt 200 -or $r.Status -ge 300 -or $null -eq $r.Json) {
            if ($r.Status -ge 200 -and $r.Status -lt 300) { $r.Status = 502; $r.Transient = $true; $r.Error = 'invalid JSON response' }
            if ($first) {
                return [PSCustomObject]@{ Ok = $false; Result = $r; LastSeq = $lastSeq; Gap = $gap; Messages = @(); MaxSeq = $maxSeq }
            }
            return [PSCustomObject]@{ Ok = $false; Result = $r; LastSeq = $lastSeq; Gap = $gap; Messages = @($all.ToArray()); MaxSeq = $maxSeq }
        }
        $first = $false
        $ls = Get-ObjectPropertyValueLocal -Object $r.Json -Name 'lastSeq'
        if ($null -ne $ls) { try { $lastSeq = [long]$ls } catch {} }
        if ([bool](Get-ObjectPropertyValueLocal -Object $r.Json -Name 'gap')) { $gap = $true }
        $batch = @()
        $mm = Get-ObjectPropertyValueLocal -Object $r.Json -Name 'messages'
        if ($null -ne $mm) { $batch = @($mm) }
        $batchMax = $cur
        foreach ($m in $batch) {
            [void]$all.Add($m)
            $s = Get-MsgSeq -Message $m
            if ($s -gt $batchMax) { $batchMax = $s }
        }
        if ($batchMax -gt $maxSeq) { $maxSeq = $batchMax }
        $more = [bool](Get-ObjectPropertyValueLocal -Object $r.Json -Name 'more')
        if (-not $more -or $batch.Count -eq 0 -or $batchMax -le $cur) { break }
        $cur = $batchMax
    }
    return [PSCustomObject]@{ Ok = $true; Result = $r; LastSeq = $lastSeq; Gap = $gap; Messages = @($all.ToArray()); MaxSeq = $maxSeq }
}

function Get-MsgCursorPath {
    return (Join-Path (Get-MsgStateDir) 'msg-cursor.json')
}

function Read-MsgCursor {
    # Returns lastSeq for the current hub; 0 when missing, broken, or written for another hub (M-9).
    param([string]$HubId)
    $obj = $null
    $p = Get-MsgCursorPath
    if (Test-Path -LiteralPath $p -PathType Leaf) {
        try { $obj = (Read-Utf8File -Path $p) | ConvertFrom-Json } catch { $obj = $null }
    }
    if ($null -eq $obj) { return [long]0 }
    $cHub = [string](Get-ObjectPropertyValueLocal -Object $obj -Name 'hubId')
    if (-not [string]::Equals($cHub, [string]$HubId, [System.StringComparison]::OrdinalIgnoreCase)) { return [long]0 }
    $v = Get-ObjectPropertyValueLocal -Object $obj -Name 'lastSeq'
    if ($null -eq $v) { return [long]0 }
    try {
        $n = [long]$v
        if ($n -lt 0) { return [long]0 }
        return $n
    }
    catch { return [long]0 }
}

function Write-MsgCursor {
    param(
        [string]$HubId,
        [long]$LastSeq
    )
    $obj = [ordered]@{ version = 1; hubId = [string]$HubId; lastSeq = $LastSeq }
    Write-MsgStateFileAtomic -Path (Get-MsgCursorPath) -Content (($obj | ConvertTo-Json -Compress) + "`n")
}

function Test-MsgRelevantToSelf {
    # m-17: to is self or 'all', or from is self.
    param(
        [object]$Message,
        [string]$SelfId
    )
    $to = [string](Get-ObjectPropertyValueLocal -Object $Message -Name 'to')
    $from = [string](Get-ObjectPropertyValueLocal -Object $Message -Name 'from')
    if ([string]::Equals($to, 'all', [System.StringComparison]::OrdinalIgnoreCase)) { return $true }
    if ([string]::Equals($to, $SelfId, [System.StringComparison]::OrdinalIgnoreCase)) { return $true }
    if ([string]::Equals($from, $SelfId, [System.StringComparison]::OrdinalIgnoreCase)) { return $true }
    return $false
}

function Select-MsgVisible {
    # Hub-side default filter (m-17) applies only with the admin token; a message token is already
    # filtered by the server.
    param(
        [object[]]$Messages,
        [object]$Endpoint,
        [bool]$Everyone
    )
    # M-1: drop $null so an empty result stays an empty array under PS 5.1.
    $list = @($Messages | Where-Object { $null -ne $_ })
    if ($Everyone -or $Endpoint.TokenKind -ne 'admin' -or [string]::IsNullOrWhiteSpace($Endpoint.SelfId)) {
        return $list
    }
    return @($list | Where-Object { Test-MsgRelevantToSelf -Message $_ -SelfId $Endpoint.SelfId })
}

function Write-MsgList {
    param(
        [object[]]$Messages,
        [string]$SelfId,
        [bool]$Json
    )
    # M-1: zero messages must print [] and exit 0 under PS 5.1 (no $null element, no .Count on $null).
    $list = @($Messages | Where-Object { $null -ne $_ })
    if ($Json) {
        if ($list.Count -eq 0) {
            Write-Output '[]'
        }
        else {
            Write-Output (ConvertTo-Json -InputObject $list -Depth 12)
        }
        return
    }
    foreach ($m in $list) {
        $from = [string](Get-ObjectPropertyValueLocal -Object $m -Name 'from')
        $text = [string](Get-ObjectPropertyValueLocal -Object $m -Name 'text')
        $firstLine = ($text -split "`r?`n", 2)[0]
        $line = '#{0} {1} {2} -> {3} [{4}] {5}' -f (Get-MsgSeq -Message $m), (Format-MsgTs -Value (Get-ObjectPropertyValueLocal -Object $m -Name 'ts')), $from, [string](Get-ObjectPropertyValueLocal -Object $m -Name 'to'), [string](Get-ObjectPropertyValueLocal -Object $m -Name 'kind'), $firstLine
        if (-not [string]::IsNullOrWhiteSpace($SelfId) -and [string]::Equals($from, $SelfId, [System.StringComparison]::OrdinalIgnoreCase)) {
            $line = '> ' + $line
        }
        Write-Output $line
    }
}

function ConvertTo-MsgMetaJson {
    # Returns the trimmed JSON text when it is a strict JSON object, otherwise $null.
    # ConvertFrom-Json alone is lenient (accepts {a:1}, which is what cmd/PS 5.1 leave after dropping quotes),
    # so the text is also checked with the strict DataContract JSON reader.
    param([string]$Text)
    $t = ([string]$Text).Trim()
    if (-not $t.StartsWith('{')) { return $null }
    try {
        Add-Type -AssemblyName System.Runtime.Serialization -ErrorAction SilentlyContinue
        $bytes = (New-Object System.Text.UTF8Encoding($false)).GetBytes($t)
        $reader = [System.Runtime.Serialization.Json.JsonReaderWriterFactory]::CreateJsonReader($bytes, [System.Xml.XmlDictionaryReaderQuotas]::Max)
        try { while ($reader.Read()) { } } finally { $reader.Close() }
        $parsed = $t | ConvertFrom-Json
        if (-not ($parsed -is [System.Management.Automation.PSCustomObject])) { return $null }
    }
    catch {
        return $null
    }
    return $t
}

function Invoke-MsgSend {
    param([string[]]$ArgsList)
    try {
        $p = ConvertFrom-MsgArgs -ArgsList $ArgsList -ValueOptions @('kind', 'meta', 'metafile', 'textfile')
        $o = $p.Options
        $pos = $p.Positional
        if ($o.ContainsKey('meta') -and $o.ContainsKey('metafile')) { throw 'use either -Meta or -MetaFile, not both' }
        if ($pos.Count -lt 1) { throw 'missing <to>' }
        $to = $pos[0].Trim()
        if ([string]::IsNullOrWhiteSpace($to)) { throw 'missing <to>' }
        $text = $null
        if ($o.ContainsKey('textfile')) {
            if ($pos.Count -gt 1) { throw 'use either <text> or -TextFile, not both' }
            $text = Read-MsgInputFile -Path $o['textfile']
        }
        else {
            if ($pos.Count -lt 2) { throw 'missing <text> (or -TextFile <path>)' }
            if ($pos.Count -gt 2) { throw ('too many arguments: ' + (($pos | Select-Object -Skip 2) -join ' ') + ' (quote the text)') }
            $text = $pos[1]
        }
        if ([string]::IsNullOrEmpty($text)) { throw 'text is empty' }
        $kind = 'chat'
        if ($o.ContainsKey('kind')) { $kind = ([string]$o['kind']).Trim().ToLowerInvariant() }
        if ($script:MsgKinds -notcontains $kind) { throw ("invalid -Kind '{0}' (allowed: {1})" -f $o['kind'], ($script:MsgKinds -join ', ')) }

        $metaRaw = $null
        if ($o.ContainsKey('meta')) {
            $metaRaw = ConvertTo-MsgMetaJson -Text ([string]$o['meta'])
            if ($null -eq $metaRaw) { throw '-Meta is not valid JSON (use -MetaFile to avoid shell quoting issues)' }
        }
        elseif ($o.ContainsKey('metafile')) {
            $metaRaw = ConvertTo-MsgMetaJson -Text (Read-MsgInputFile -Path $o['metafile'])
            if ($null -eq $metaRaw) { throw "-MetaFile does not contain a JSON object: $($o['metafile'])" }
        }
    }
    catch {
        Write-MsgError $_.Exception.Message
        [Console]::Error.WriteLine($script:MsgUsage)
        exit 1
    }

    $ep = Get-MsgEndpointOrExit
    # The meta JSON text is embedded as-is (already validated as an object) so its contents reach the hub unchanged.
    $bodyObj = [ordered]@{ to = $to; kind = $kind; text = $text }
    $body = ConvertTo-Json -InputObject $bodyObj -Compress
    if ($null -ne $metaRaw) {
        $body = $body.Substring(0, $body.Length - 1) + ',"meta":' + $metaRaw + '}'
    }
    $r = Invoke-HubRequestWithRetry -Endpoint $ep -Method 'POST' -PathAndQuery '/api/messages' -Body $body
    if ($r.Status -ge 200 -and $r.Status -lt 300) {
        $m = Get-ObjectPropertyValueLocal -Object $r.Json -Name 'message'
        if ($null -ne $m) {
            Write-Output ('sent #{0} {1} -> {2} [{3}]' -f (Get-MsgSeq -Message $m), [string](Get-ObjectPropertyValueLocal -Object $m -Name 'from'), [string](Get-ObjectPropertyValueLocal -Object $m -Name 'to'), [string](Get-ObjectPropertyValueLocal -Object $m -Name 'kind'))
        }
        else {
            Write-Output 'sent'
        }
        exit 0
    }
    Write-MsgError (Get-HubErrorText -Result $r)
    exit (Get-HubResultExitCode -Result $r)
}

function Invoke-MsgInbox {
    param([string[]]$ArgsList)
    try {
        $p = ConvertFrom-MsgArgs -ArgsList $ArgsList -ValueOptions @('since', 'limit') -SwitchOptions @('all', 'everyone', 'json')
        if ($p.Positional.Count -gt 0) { throw ('unexpected argument: ' + $p.Positional[0]) }
        $o = $p.Options
        $since = $null
        if ($o.ContainsKey('since')) { $since = ConvertTo-MsgInt -Value $o['since'] -Name 'Since' -Min 0 -Max 9999999999 }
        $limit = 100
        if ($o.ContainsKey('limit')) { $limit = [int](ConvertTo-MsgInt -Value $o['limit'] -Name 'Limit' -Min 1 -Max 500) }
        if ($o.ContainsKey('all') -and $null -ne $since) { throw 'use either -All or -Since, not both' }
    }
    catch {
        Write-MsgError $_.Exception.Message
        [Console]::Error.WriteLine($script:MsgUsage)
        exit 1
    }
    $everyone = $o.ContainsKey('everyone')
    $json = $o.ContainsKey('json')
    $ep = Get-MsgEndpointOrExit

    $useCursor = ($null -eq $since -and -not $o.ContainsKey('all'))
    $from = [long]0
    if ($null -ne $since) { $from = [long]$since }
    elseif ($useCursor) { $from = Read-MsgCursor -HubId $ep.HubId }

    $res = Get-HubMessagesAll -Endpoint $ep -Since $from -Limit $limit
    if ($res.Ok -and $useCursor -and $from -gt 0 -and $res.LastSeq -lt $from) {
        # M-9: the hub's numbering went backwards; read again from 0.
        [Console]::Error.WriteLine("WARNING: hub lastSeq ($($res.LastSeq)) is below the read position ($from); reading from 0")
        $from = [long]0
        $res = Get-HubMessagesAll -Endpoint $ep -Since 0 -Limit $limit
    }
    if (-not $res.Ok) {
        Write-MsgError (Get-HubErrorText -Result $res.Result)
        exit (Get-HubResultExitCode -Result $res.Result)
    }
    if ($res.Gap) {
        [Console]::Error.WriteLine('WARNING: some older messages were rotated out on the hub (gap)')
    }
    $visible = Select-MsgVisible -Messages $res.Messages -Endpoint $ep -Everyone $everyone
    Write-MsgList -Messages $visible -SelfId $ep.SelfId -Json $json
    if ($useCursor) {
        # m-17: the read position advances to the largest seq before filtering.
        Write-MsgCursor -HubId $ep.HubId -LastSeq $res.MaxSeq
    }
    exit 0
}

function Invoke-MsgWait {
    param([string[]]$ArgsList)
    try {
        $p = ConvertFrom-MsgArgs -ArgsList $ArgsList -ValueOptions @('since', 'timeout', 'pollsec') -SwitchOptions @('everyone', 'json')
        if ($p.Positional.Count -gt 0) { throw ('unexpected argument: ' + $p.Positional[0]) }
        $o = $p.Options
        $since = $null
        if ($o.ContainsKey('since')) { $since = ConvertTo-MsgInt -Value $o['since'] -Name 'Since' -Min 0 -Max 9999999999 }
        $timeoutSec = 120
        if ($o.ContainsKey('timeout')) { $timeoutSec = [int](ConvertTo-MsgInt -Value $o['timeout'] -Name 'Timeout' -Min 1 -Max 86400) }
        $pollSec = 2
        if ($o.ContainsKey('pollsec')) { $pollSec = [int](ConvertTo-MsgInt -Value $o['pollsec'] -Name 'PollSec' -Min 1 -Max 60) }
    }
    catch {
        Write-MsgError $_.Exception.Message
        [Console]::Error.WriteLine($script:MsgUsage)
        exit 1
    }
    $everyone = $o.ContainsKey('everyone')
    $json = $o.ContainsKey('json')
    $ep = Get-MsgEndpointOrExit

    $cursor = Read-MsgCursor -HubId $ep.HubId
    $useCursor = ($null -eq $since)
    $base = $cursor
    if (-not $useCursor) { $base = [long]$since }
    $deadline = [DateTime]::UtcNow.AddSeconds($timeoutSec)
    $gotResponse = $false
    $lastErr = $null

    while ($true) {
        $remainMs = [int][Math]::Floor(($deadline - [DateTime]::UtcNow).TotalMilliseconds)
        if ($remainMs -le 0) { break }
        $reqTimeout = [Math]::Max(1000, [Math]::Min($script:MsgRequestTimeoutMs, $remainMs))
        $res = Get-HubMessagesAll -Endpoint $ep -Since $base -NoRetry -TimeoutMs $reqTimeout
        if ($res.Ok) {
            $gotResponse = $true
            if ($useCursor -and $base -gt 0 -and $res.LastSeq -lt $base) {
                # M-9: numbering went backwards on the hub; read again from 0.
                [Console]::Error.WriteLine("WARNING: hub lastSeq ($($res.LastSeq)) is below the read position ($base); reading from 0")
                $base = [long]0
                $cursor = [long]0
                continue
            }
            $visible = Select-MsgVisible -Messages $res.Messages -Endpoint $ep -Everyone $everyone
            $fresh = @($visible | Where-Object {
                    -not [string]::Equals([string](Get-ObjectPropertyValueLocal -Object $_ -Name 'from'), [string]$ep.SelfId, [System.StringComparison]::OrdinalIgnoreCase)
                })
            if ($fresh.Count -gt 0) {
                Write-MsgList -Messages $fresh -SelfId $ep.SelfId -Json $json
                # m-5: shown messages always advance the read position when they are past it (also with -Since).
                if ($res.MaxSeq -gt $cursor) { Write-MsgCursor -HubId $ep.HubId -LastSeq $res.MaxSeq }
                exit 0
            }
            if ($res.MaxSeq -gt $base) { $base = $res.MaxSeq }
        }
        else {
            $r = $res.Result
            if (-not $r.Transient) {
                Write-MsgError (Get-HubErrorText -Result $r)
                exit (Get-HubResultExitCode -Result $r)
            }
            $lastErr = $r
        }
        $remainMs = [int][Math]::Floor(($deadline - [DateTime]::UtcNow).TotalMilliseconds)
        if ($remainMs -le 0) { break }
        Start-Sleep -Milliseconds ([Math]::Min($pollSec * 1000, $remainMs))
    }
    if (-not $gotResponse) {
        if ($null -ne $lastErr) {
            Write-MsgError (Get-HubErrorText -Result $lastErr)
        }
        else {
            Write-MsgError "hub unreachable: $($ep.BaseUrl)"
        }
        exit 3
    }
    exit 2
}

function Invoke-MsgLogin {
    param([string[]]$ArgsList)
    try {
        $p = ConvertFrom-MsgArgs -ArgsList $ArgsList -ValueOptions @('hostid')
        $pos = $p.Positional
        if ($pos.Count -ne 2) { throw 'usage: pc msg login <hubUrl> <msgToken> [-HostId <id>]' }
        $url = $pos[0].Trim()
        $token = $pos[1].Trim()
        # m-8: never echo a message token in an error (e.g. when the two arguments are swapped).
        if ($url.StartsWith('msg_', [System.StringComparison]::OrdinalIgnoreCase)) { throw 'invalid hub URL: (looks like a message token; hidden) - usage: pc msg login <hubUrl> <msgToken>' }
        if ($url -notmatch '^http://[A-Za-z0-9.\-\[\]:]+/?$') { throw "invalid hub URL: $url (expected http://<host>[:<port>])" }
        if ($token -cnotmatch '^msg_[A-Za-z0-9_-]{43}$') { throw 'invalid message token (expected msg_ followed by 43 base64url characters)' }
        $hostId = ''
        if ($p.Options.ContainsKey('hostid')) {
            $hostId = ([string]$p.Options['hostid']).Trim()
            if ($hostId -cnotmatch '^[a-z0-9][a-z0-9-]{1,31}$') { throw "invalid -HostId: $hostId" }
        }
        $hp = $url.Substring(7).TrimEnd('/')
        $hostPart = $hp
        $port = 80
        if ($hp.StartsWith('[')) {
            $close = $hp.IndexOf(']')
            if ($close -lt 2) { throw "invalid hub URL: $url" }
            $hostPart = $hp.Substring(1, $close - 1)
            $restPart = $hp.Substring($close + 1)
            if ($restPart.Length -gt 0) {
                if ($restPart -notmatch '^:(\d{1,5})$') { throw "invalid hub URL: $url" }
                $port = [int]$Matches[1]
            }
        }
        else {
            if (@($hp.ToCharArray() | Where-Object { $_ -eq ':' }).Count -gt 1 -or $hp.Contains('[') -or $hp.Contains(']')) { throw "invalid hub URL: $url" }
            $colon = $hp.IndexOf(':')
            if ($colon -ge 0) {
                $hostPart = $hp.Substring(0, $colon)
                $portText = $hp.Substring($colon + 1)
                if ($portText -notmatch '^\d{1,5}$') { throw "invalid hub URL: $url" }
                $port = [int]$portText
            }
        }
        if ([string]::IsNullOrWhiteSpace($hostPart)) { throw "invalid hub URL: $url" }
        if ($port -lt 1 -or $port -gt 65535) { throw "invalid port in hub URL: $url" }
    }
    catch {
        Write-MsgError $_.Exception.Message
        [Console]::Error.WriteLine($script:MsgUsage)
        exit 1
    }
    if ([string]::IsNullOrWhiteSpace($hostId)) {
        $hostId = Resolve-SelfHostId -BridgeRoot $script:BridgeRoot
    }
    $linkPath = Join-Path (Get-MsgStateDir) 'hub-link.json'
    $obj = [ordered]@{
        version       = 1
        hostId        = [string]$hostId
        hubId         = ''
        hubLan        = $hostPart
        hubTailscale  = ''
        dashboardPort = $port
        msgToken      = $token
        issuedAt      = [DateTime]::UtcNow.ToString("yyyy-MM-dd'T'HH:mm:ss'Z'", [System.Globalization.CultureInfo]::InvariantCulture)
    }
    try {
        Write-MsgStateFileAtomic -Path $linkPath -Content (($obj | ConvertTo-Json) + "`n")
    }
    catch {
        Write-MsgError ("failed to write {0}: {1}" -f $linkPath, $_.Exception.Message)
        exit 1
    }
    $hostShown = $hostId
    if ([string]::IsNullOrWhiteSpace($hostShown)) { $hostShown = '(unknown; pass -HostId <id>)' }
    Write-Output ("saved {0} (hub {1}, hostId {2})" -f $linkPath, ('http://{0}:{1}' -f $(if ($hostPart.Contains(':')) { "[$hostPart]" } else { $hostPart }), $port), $hostShown)
    exit 0
}

function Invoke-MsgWhoami {
    param([string[]]$ArgsList)
    if (@($ArgsList).Count -gt 0) {
        Write-MsgError ('unexpected argument: ' + $ArgsList[0])
        [Console]::Error.WriteLine($script:MsgUsage)
        exit 1
    }
    $ep = Get-HubEndpoint -BridgeRoot $script:BridgeRoot
    $show = {
        param([string]$v)
        if ([string]::IsNullOrWhiteSpace($v)) { return '(unknown)' }
        return $v
    }
    $kind = $ep.TokenKind
    if ([string]::IsNullOrWhiteSpace($ep.Token)) { $kind = '(none)' }
    Write-Output ("self:   {0}" -f (& $show $ep.SelfId))
    Write-Output ("hub:    {0}" -f (& $show $ep.HubId))
    Write-Output ("url:    {0}" -f (& $show $ep.BaseUrl))
    Write-Output ("token:  {0}" -f $kind)
    Write-Output ("source: {0}" -f (& $show $ep.Source))
    if ($ep.ExitCode -ne 0) {
        Write-MsgError $ep.Error
        exit ([int]$ep.ExitCode)
    }
    exit 0
}

function Invoke-Msg {
    param([string[]]$ArgsList)
    $list = @($ArgsList)
    if ($list.Count -lt 1) {
        Write-MsgError 'missing subcommand'
        [Console]::Error.WriteLine($script:MsgUsage)
        exit 1
    }
    $sub = ([string]$list[0]).ToLowerInvariant()
    $subArgs = [string[]]@()
    if ($list.Count -gt 1) { $subArgs = [string[]]@($list[1..($list.Count - 1)]) }
    switch ($sub) {
        'send'   { Invoke-MsgSend -ArgsList $subArgs }
        'inbox'  { Invoke-MsgInbox -ArgsList $subArgs }
        'wait'   { Invoke-MsgWait -ArgsList $subArgs }
        'login'  { Invoke-MsgLogin -ArgsList $subArgs }
        'whoami' { Invoke-MsgWhoami -ArgsList $subArgs }
        { $_ -in @('help', '-h', '--help') } { Write-Output $script:MsgUsage; exit 0 }
        default {
            Write-MsgError "unknown msg subcommand: $sub"
            [Console]::Error.WriteLine($script:MsgUsage)
            exit 1
        }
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
        'gui-pw' { Invoke-GuiPwLocked -ArgsList $Rest }
        'doctor' { Invoke-Doctor -ArgsList $Rest }
        'wake'   { Invoke-Wake -ArgsList $Rest }
        'msg'    { Invoke-Msg -ArgsList $Rest }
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
