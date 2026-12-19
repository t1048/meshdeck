Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

# Spec 7.3 / WP T: pc.ps1 and lib/Capability.psm1 are tested from a temporary copy of the repository root with the
# hub-pc / win-peer / linux-peer fixture (config/hosts.example.json). The real config/hosts.json, state/ and ~/.ssh
# are never read or written: the module is imported from the copy (its root is the copy) and every pc.ps1 child
# process gets a temporary USERPROFILE / HOME.

# Windows PowerShell 5.1 must not autoload PowerShell 7 modules (Get-FileHash etc. fail to load from a PS7
# PSModulePath). Drop PS7 entries for this process and for every child process.
if ($PSVersionTable.PSVersion.Major -le 5 -and -not [string]::IsNullOrEmpty($env:PSModulePath)) {
    $env:PSModulePath = (@($env:PSModulePath -split ';' | Where-Object {
                -not [string]::IsNullOrWhiteSpace($_) -and $_ -notmatch '\\PowerShell\\(7[^\\]*\\)?Modules\\?$' -and $_ -notmatch '(?i)\\microsoft\.powershell_[^\\]*\\Modules\\?$'
            }) -join ';')
}

$script:RepoRoot = Split-Path -Parent $PSScriptRoot
$script:Utf8NoBom = New-Object System.Text.UTF8Encoding($false)
$script:TmpParent = Join-Path ([System.IO.Path]::GetTempPath()) ('meshdeck-pc-test-' + [Guid]::NewGuid().ToString('N'))
$script:TestRoot = Join-Path $script:TmpParent 'root'
$script:TestProfile = Join-Path $script:TmpParent 'profile'

function New-PcTestRoot {
    # Copy of the files pc.ps1 needs (pc.ps1, lib/, runner/) plus config/hosts.json and an empty state/.
    param(
        [Parameter(Mandatory = $true)][string]$Path,
        [string]$HostsJson = ''
    )
    foreach ($sub in @('config', 'state', 'dashboard')) {
        New-Item -ItemType Directory -Path (Join-Path $Path $sub) -Force | Out-Null
    }
    Copy-Item -LiteralPath (Join-Path $script:RepoRoot 'pc.ps1') -Destination (Join-Path $Path 'pc.ps1') -Force
    Copy-Item -LiteralPath (Join-Path $script:RepoRoot 'lib') -Destination (Join-Path $Path 'lib') -Recurse -Force
    Copy-Item -LiteralPath (Join-Path $script:RepoRoot 'runner') -Destination (Join-Path $Path 'runner') -Recurse -Force
    if ([string]::IsNullOrEmpty($HostsJson)) {
        $HostsJson = [System.IO.File]::ReadAllText((Join-Path (Join-Path $script:RepoRoot 'config') 'hosts.example.json'), [System.Text.Encoding]::UTF8)
    }
    [System.IO.File]::WriteAllText((Join-Path (Join-Path $Path 'config') 'hosts.json'), $HostsJson, $script:Utf8NoBom)
}

New-Item -ItemType Directory -Path (Join-Path $script:TestProfile '.ssh') -Force | Out-Null
New-PcTestRoot -Path $script:TestRoot
$script:ModulePath = Join-Path (Join-Path $script:TestRoot 'lib') 'Capability.psm1'
$script:PcScript = Join-Path $script:TestRoot 'pc.ps1'
Import-Module $script:ModulePath -Force -DisableNameChecking | Out-Null

$script:Passed = 0
$script:Failed = 0
$script:Failures = @()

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

function ConvertTo-TestArg {
    # CommandLineToArgvW quoting (no cmd.exe involved), so arguments reach pc.ps1 unchanged.
    param([AllowEmptyString()][string]$Value)
    if ($Value.Length -gt 0 -and $Value -notmatch '[\s"]') { return $Value }
    $v = [regex]::Replace($Value, '(\\*)"', { param($m) ($m.Groups[1].Value * 2) + '\"' })
    $v = [regex]::Replace($v, '(\\+)$', { param($m) $m.Groups[1].Value * 2 })
    return '"' + $v + '"'
}

function Invoke-Pc {
    # Runs <Root>/pc.ps1 in Windows PowerShell 5.1 with an isolated profile. Returns ExitCode / Stdout / Stderr.
    param(
        [string[]]$Arguments = @(),
        [string]$Root = $script:TestRoot,
        [hashtable]$Env = @{},
        [string]$WorkingDirectory = '',
        [int]$TimeoutMs = 120000
    )
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = 'powershell.exe'
    $argText = '-NoProfile -ExecutionPolicy Bypass -File ' + (ConvertTo-TestArg (Join-Path $Root 'pc.ps1'))
    foreach ($a in $Arguments) { $argText += ' ' + (ConvertTo-TestArg $a) }
    $psi.Arguments = $argText
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.StandardOutputEncoding = [System.Text.Encoding]::UTF8
    $psi.StandardErrorEncoding = [System.Text.Encoding]::UTF8
    if (-not [string]::IsNullOrEmpty($WorkingDirectory)) { $psi.WorkingDirectory = $WorkingDirectory }
    $psi.EnvironmentVariables['USERPROFILE'] = $script:TestProfile
    $psi.EnvironmentVariables['HOME'] = $script:TestProfile
    $psi.EnvironmentVariables['PSModulePath'] = $env:PSModulePath
    foreach ($name in @('MESHDECK_HUB_URL', 'MESHDECK_MSG_TOKEN')) {
        if ($psi.EnvironmentVariables.ContainsKey($name)) { $psi.EnvironmentVariables.Remove($name) }
    }
    foreach ($k in $Env.Keys) { $psi.EnvironmentVariables[$k] = [string]$Env[$k] }
    $p = New-Object System.Diagnostics.Process
    $p.StartInfo = $psi
    [void]$p.Start()
    $outTask = $p.StandardOutput.ReadToEndAsync()
    $errTask = $p.StandardError.ReadToEndAsync()
    if (-not $p.WaitForExit($TimeoutMs)) {
        try { $p.Kill() } catch { }
        throw "pc.ps1 $($Arguments -join ' ') timed out after ${TimeoutMs}ms"
    }
    $p.WaitForExit()
    $r = [PSCustomObject]@{
        ExitCode = $p.ExitCode
        Stdout   = $outTask.GetAwaiter().GetResult()
        Stderr   = $errTask.GetAwaiter().GetResult()
    }
    $p.Dispose()
    return $r
}

function Get-PcFunctionText {
    # Function definitions from pc.ps1 (AST), to be dot-sourced into the calling test's scope.
    param([Parameter(Mandatory = $true)][string[]]$Names)
    $tokens = $null
    $parseErrors = $null
    $ast = [System.Management.Automation.Language.Parser]::ParseFile($script:PcScript, [ref]$tokens, [ref]$parseErrors)
    Assert-Equal $parseErrors.Count 0 'pc.ps1 should parse with zero syntax errors'
    $parts = @()
    foreach ($n in $Names) {
        $fnAst = $ast.Find({
                param($node)
                ($node -is [System.Management.Automation.Language.FunctionDefinitionAst]) -and ($node.Name -eq $n)
            }, $true)
        Assert-True ($null -ne $fnAst) "Function '$n' not found in pc.ps1"
        $parts += $fnAst.Extent.Text
    }
    return ($parts -join "`n`n")
}

function Write-TestFile {
    param([string]$Path, [string]$Content)
    $dir = Split-Path -Parent $Path
    if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
    [System.IO.File]::WriteAllText($Path, $Content, $script:Utf8NoBom)
}

function Invoke-WithStderrCapture {
    # Runs $Body while [Console]::Error is redirected; returns @{ Result; Stderr }.
    param([scriptblock]$Body)
    $sw = New-Object System.IO.StringWriter
    $prev = [Console]::Error
    [Console]::SetError($sw)
    try { $result = & $Body }
    finally { [Console]::SetError($prev) }
    return @{ Result = $result; Stderr = $sw.ToString() }
}

function New-MockHostsObject {
    return ([PSCustomObject]@{
        'hub-pc' = [PSCustomObject]@{
            hostname      = 'HUB-PC'
            user          = 'alice'
            lanIp         = '192.0.2.10'
            tailscaleHost = 'hub-pc'
            mac           = 'AA:BB:CC:DD:EE:01'
            sshPort       = 22
            role          = 'hub'
        }
        'win-peer' = [PSCustomObject]@{
            hostname      = 'WIN-PEER'
            user          = 'alice'
            lanIp         = '192.0.2.11'
            tailscaleHost = 'win-peer'
            mac           = 'AA:BB:CC:DD:EE:02'
            sshPort       = 22
        }
    })
}

function New-HostsConfig {
    # hosts.json-shaped object from a hashtable of id -> property hashtable.
    param([System.Collections.IDictionary]$Hosts)
    $inner = [ordered]@{}
    foreach ($k in $Hosts.Keys) { $inner[$k] = [PSCustomObject]$Hosts[$k] }
    return [PSCustomObject]@{ hosts = [PSCustomObject]$inner }
}

# =====================================================================================================
# 1. Fixture loading (no real config/hosts.json)
# =====================================================================================================

Invoke-TestCase -Name 'Get-BridgeHosts loads the hub-pc / win-peer / linux-peer fixture from the test root' -Body {
    Assert-Equal (Get-BridgeRoot) $script:TestRoot 'module root is the temporary copy'
    $hostsObj = Get-BridgeHosts
    $norm = @(Get-NormalizedHosts -Hosts $hostsObj)
    Assert-Equal $norm.Count 3 'three fixture hosts'
    $hub = $norm | Where-Object { $_.Name -eq 'hub-pc' } | Select-Object -First 1
    $win = $norm | Where-Object { $_.Name -eq 'win-peer' } | Select-Object -First 1
    $lin = $norm | Where-Object { $_.Name -eq 'linux-peer' } | Select-Object -First 1
    Assert-True ($null -ne $hub -and $null -ne $win -and $null -ne $lin) 'hub-pc, win-peer and linux-peer present'
    Assert-Equal $hub.Role 'hub' 'hub-pc role'
    Assert-Equal $win.Role 'peer' 'win-peer role'
    Assert-Equal $hub.LanIp '192.0.2.10' 'hub-pc lan'
    Assert-Equal $win.Mac '00-00-00-00-00-02' 'win-peer mac'
    Assert-Equal $lin.Platform 'linux' 'linux-peer platform'

    $tmpFile = Join-Path $script:TmpParent 'explicit-hosts.json'
    Write-TestFile -Path $tmpFile -Content (New-MockHostsObject | ConvertTo-Json -Depth 4)
    $norm2 = @(Get-NormalizedHosts -Hosts (Get-BridgeHosts -Path $tmpFile))
    $hub2 = $norm2 | Where-Object { $_.Name -eq 'hub-pc' } | Select-Object -First 1
    Assert-Equal $hub2.User 'alice' '-Path fixture user'
    Assert-Equal $hub2.Mac 'AA:BB:CC:DD:EE:01' '-Path fixture mac'
}

# =====================================================================================================
# 2. Resolve-BridgeHost / Select-AgentTarget / Build-AgentCommand (pure functions)
# =====================================================================================================

Invoke-TestCase -Name 'Resolve-BridgeHost picks LAN when LAN probe succeeds' -Body {
    $hosts = New-MockHostsObject
    $probe = { param($addr, $port, $ms) return ($addr -eq '192.0.2.11') }
    $r = Resolve-BridgeHost -Target 'win-peer' -Hosts $hosts -ProbeScript $probe
    Assert-True $r.Reachable 'Should be reachable'
    Assert-Equal $r.Transport 'lan' 'Transport'
    Assert-Equal $r.Alias 'win-peer' 'Alias'
    Assert-Equal $r.Address '192.0.2.11' 'Address'
}

Invoke-TestCase -Name 'Resolve-BridgeHost falls back to Tailscale when LAN fails' -Body {
    $hosts = New-MockHostsObject
    $probe = { param($addr, $port, $ms) return ($addr -eq 'win-peer') }
    $r = Resolve-BridgeHost -Target 'win-peer' -Hosts $hosts -ProbeScript $probe
    Assert-True $r.Reachable 'Should be reachable'
    Assert-Equal $r.Transport 'tailscale' 'Transport'
    Assert-Equal $r.Alias 'win-peer-ts' 'Alias'
    Assert-Equal $r.Address 'win-peer' 'Address'
}

Invoke-TestCase -Name 'Resolve-BridgeHost returns unreachable when both fail' -Body {
    $hosts = New-MockHostsObject
    $probe = { param($addr, $port, $ms) return $false }
    $r = Resolve-BridgeHost -Target 'win-peer' -Hosts $hosts -ProbeScript $probe
    Assert-True (-not $r.Reachable) 'Should not be reachable'
    Assert-Equal $r.Transport 'none' 'Transport'
}

Invoke-TestCase -Name 'Resolve-BridgeHost respects -ts suffix directly' -Body {
    $hosts = New-MockHostsObject
    $probed = New-Object System.Collections.Generic.List[string]
    $probe = {
        param($addr, $port, $ms)
        $probed.Add($addr)
        return ($addr -eq 'win-peer')
    }
    $r = Resolve-BridgeHost -Target 'win-peer-ts' -Hosts $hosts -ProbeScript $probe
    Assert-True $r.Reachable 'Should be reachable'
    Assert-Equal $r.Transport 'tailscale' 'Transport'
    Assert-Equal $r.Alias 'win-peer-ts' 'Alias'
    Assert-True (-not ($probed -contains '192.0.2.11')) 'Should NOT probe LAN when -ts suffix specified'
}

function New-CapEntry {
    param(
        [string]$HostName,
        [string]$Transport = 'lan',
        [hashtable]$Claude = @{ state = 'NOT_INSTALLED'; fiveHourPct = $null; weekPct = $null },
        [hashtable]$Agy = @{ state = 'NOT_INSTALLED'; fiveHourPct = $null; weekPct = $null },
        [hashtable]$Cursor = @{ state = 'NOT_INSTALLED'; fiveHourPct = $null; weekPct = $null }
    )
    return [PSCustomObject]@{
        host      = $HostName
        transport = $Transport
        engines   = [PSCustomObject]@{
            claude = [PSCustomObject]$Claude
            agy    = [PSCustomObject]$Agy
            cursor = [PSCustomObject]$Cursor
        }
    }
}

Invoke-TestCase -Name 'Select-AgentTarget prioritizes claude > agy > cursor' -Body {
    $caps = @(
        (New-CapEntry -HostName 'win-peer' `
            -Claude @{ state = 'OK'; fiveHourPct = 40; weekPct = 50 } `
            -Agy @{ state = 'OK'; fiveHourPct = 10; weekPct = 10 } `
            -Cursor @{ state = 'OK'; fiveHourPct = $null; weekPct = $null })
    )
    $s1 = Select-AgentTarget -Capabilities $caps
    Assert-True $s1.Selected 'Expected selection'
    Assert-Equal $s1.Engine 'claude' 'Expected claude first'
    Assert-Equal $s1.ModelHint 'default' 'Expected default model hint'

    $caps2 = @(
        (New-CapEntry -HostName 'win-peer' `
            -Claude @{ state = 'NOT_INSTALLED'; fiveHourPct = $null; weekPct = $null } `
            -Agy @{ state = 'OK'; fiveHourPct = 20; weekPct = 30 } `
            -Cursor @{ state = 'OK'; fiveHourPct = $null; weekPct = $null })
    )
    $s2 = Select-AgentTarget -Capabilities $caps2
    Assert-Equal $s2.Engine 'agy' 'Expected agy second'

    $caps3 = @(
        (New-CapEntry -HostName 'win-peer' `
            -Claude @{ state = 'NOT_LOGGED_IN'; fiveHourPct = $null; weekPct = $null } `
            -Agy @{ state = 'OFFLINE'; fiveHourPct = $null; weekPct = $null } `
            -Cursor @{ state = 'OK'; fiveHourPct = $null; weekPct = $null })
    )
    $s3 = Select-AgentTarget -Capabilities $caps3
    Assert-Equal $s3.Engine 'cursor' 'Expected cursor third'
}

Invoke-TestCase -Name 'Select-AgentTarget excludes >=99% quota and sets lighter at 95-98%' -Body {
    $capsLighter = @(
        (New-CapEntry -HostName 'win-peer' `
            -Claude @{ state = 'OK'; fiveHourPct = 96; weekPct = 40 } `
            -Agy @{ state = 'OK'; fiveHourPct = 10; weekPct = 10 })
    )
    $s1 = Select-AgentTarget -Capabilities $capsLighter
    Assert-True $s1.Selected 'Expected selection'
    Assert-Equal $s1.Engine 'claude' 'Should still pick claude at 96%'
    Assert-Equal $s1.ModelHint 'lighter' 'Should set ModelHint=lighter at 95-98%'

    $capsFull = @(
        (New-CapEntry -HostName 'win-peer' `
            -Claude @{ state = 'OK'; fiveHourPct = 99; weekPct = 40 } `
            -Agy @{ state = 'OK'; fiveHourPct = 10; weekPct = 10 })
    )
    $s2 = Select-AgentTarget -Capabilities $capsFull
    Assert-Equal $s2.Engine 'agy' 'Should exclude claude at >=99% 5h'

    $capsWeekFull = @(
        (New-CapEntry -HostName 'win-peer' `
            -Claude @{ state = 'OK'; fiveHourPct = 10; weekPct = 99 } `
            -Agy @{ state = 'OK'; fiveHourPct = 10; weekPct = 10 })
    )
    $s3 = Select-AgentTarget -Capabilities $capsWeekFull
    Assert-Equal $s3.Engine 'agy' 'Should exclude claude at >=99% week'
}

Invoke-TestCase -Name 'Select-AgentTarget prefers LAN over Tailscale then lower usage and respects PreferredHost' -Body {
    $caps = @(
        (New-CapEntry -HostName 'win-peer' -Transport 'tailscale' -Claude @{ state = 'OK'; fiveHourPct = 10; weekPct = 10 }),
        (New-CapEntry -HostName 'hub-pc' -Transport 'lan' -Claude @{ state = 'OK'; fiveHourPct = 50; weekPct = 50 })
    )
    $s1 = Select-AgentTarget -Capabilities $caps
    Assert-Equal $s1.Host 'hub-pc' 'Should prefer LAN over Tailscale'

    $s2 = Select-AgentTarget -Capabilities $caps -PreferredHost 'win-peer'
    Assert-Equal $s2.Host 'win-peer' 'Should respect PreferredHost'

    $capsTie = @(
        (New-CapEntry -HostName 'win-peer' -Transport 'lan' -Claude @{ state = 'OK'; fiveHourPct = 15; weekPct = 20 }),
        (New-CapEntry -HostName 'hub-pc' -Transport 'lan' -Claude @{ state = 'OK'; fiveHourPct = 60; weekPct = 60 })
    )
    $s3 = Select-AgentTarget -Capabilities $capsTie
    Assert-Equal $s3.Host 'win-peer' 'Should prefer lower usage when transport ties'
}

Invoke-TestCase -Name 'Select-AgentTarget handles empty candidates gracefully' -Body {
    $s = Select-AgentTarget -Capabilities @()
    Assert-True (-not $s.Selected) 'Expected Selected=false'
    Assert-Equal $s.Reason 'no_eligible_candidate' 'Reason'
}

Invoke-TestCase -Name 'Build-AgentCommand Base64-encodes Japanese, quotes, $var, newlines safely' -Body {
    $jp = [string][char]0x65E5 + [string][char]0x672C + [string][char]0x8A9E
    $prompt = "Test $jp 'single' `"double`" `$HOME`nline2"
    $cmd = Build-AgentCommand -Engine 'claude' -Prompt $prompt -Cwd 'C:\temp\my dir'

    $tokens = $null
    $parseErrors = $null
    [void][System.Management.Automation.Language.Parser]::ParseInput($cmd, [ref]$tokens, [ref]$parseErrors)
    Assert-Equal $parseErrors.Count 0 'Generated script must have zero syntax errors'

    Assert-True ($cmd -match "FromBase64String\('([A-Za-z0-9+/=]+)'\)") 'Base64 prompt expression missing'
    $decoded = [System.Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($Matches[1]))
    Assert-Equal $decoded $prompt 'Decoded prompt must match original verbatim'

    Assert-True ($cmd.Contains('--output-format json')) 'Missing --output-format json'
    Assert-True ($cmd.Contains('--permission-mode plan')) 'Missing --permission-mode plan for read-only'
    Assert-True (-not $cmd.Contains('--model sonnet')) 'Should not include --model sonnet by default'
    Assert-True ($cmd.Contains('Set-Location -LiteralPath')) 'Missing Set-Location when -Cwd provided'
}

Invoke-TestCase -Name 'Build-AgentCommand flags for AllowWrite, ModelHint, agy, cursor' -Body {
    $cWrite = Build-AgentCommand -Engine 'claude' -Prompt 'edit' -AllowWrite -ModelHint 'lighter'
    Assert-True ($cWrite.Contains('--permission-mode acceptEdits')) 'Missing acceptEdits for -AllowWrite'
    Assert-True ($cWrite.Contains('--model sonnet')) 'Missing --model sonnet for ModelHint=lighter'

    $agyCmd = Build-AgentCommand -Engine 'agy' -Prompt 'hello'
    # M-4: agy/cursor are started through Invoke-SafeNative (argv-quoted, no cmd.exe), never '& agy -p $promptText'.
    Assert-True ($agyCmd.Contains("Invoke-SafeNative -N 'agy' -A @('-p', `$promptText, '--output-format', 'json')")) 'Unexpected agy command'
    Assert-True (-not $agyCmd.Contains('& agy ')) 'agy must not be invoked through PowerShell native argument passing'

    $curRo = Build-AgentCommand -Engine 'cursor' -Prompt 'check'
    Assert-True ($curRo.Contains("'--output-format', 'json'")) 'Missing cursor json output'
    Assert-True (-not $curRo.Contains('--force')) 'cursor read-only must not include --force'

    $curRw = Build-AgentCommand -Engine 'cursor' -Prompt 'fix' -AllowWrite
    Assert-True ($curRw.Contains('--force')) 'cursor AllowWrite must include --force'
}

Invoke-TestCase -Name 'Get-NormalizedHosts normalizes Linux host and Windows host defaults' -Body {
    $mixed = [PSCustomObject]@{
        'hub-pc' = [PSCustomObject]@{
            hostname      = 'HUB-PC'
            user          = 'alice'
            lan           = '192.0.2.10'
            tailscaleHost = 'hub-pc'
        }
        'linux-peer' = [PSCustomObject]@{
            hostname      = 'LINUX-PEER'
            user          = 'alice'
            lan           = '192.0.2.12'
            tailscaleHost = 'linux-peer'
            platform      = 'Linux'
        }
    }
    $norm = @(Get-NormalizedHosts -Hosts $mixed)
    $win = $norm | Where-Object { $_.Name -eq 'hub-pc' } | Select-Object -First 1
    $lin = $norm | Where-Object { $_.Name -eq 'linux-peer' } | Select-Object -First 1

    Assert-True ($null -ne $win) 'Missing Windows host'
    Assert-True ($null -ne $lin) 'Missing Linux host'
    Assert-Equal $win.Platform 'windows' 'Windows default Platform'
    Assert-Equal $win.Role 'peer' 'Windows default Role'
    Assert-Equal $win.AntigravityRemoteSsh $false 'Windows default AntigravityRemoteSsh'
    Assert-Equal $lin.Platform 'linux' 'Linux normalized Platform'
    Assert-Equal $lin.Role 'peer' 'Linux default Role'
    Assert-Equal $lin.AntigravityRemoteSsh $true 'Linux default AntigravityRemoteSsh'
}

Invoke-TestCase -Name 'Build-AgentCommand -Platform linux encodes safely with bash/base64 and engine flags' -Body {
    $jp = [string][char]0x65E5 + [string][char]0x672C + [string][char]0x8A9E
    $prompt = "Test $jp 'single' `"double`" `$HOME`nline2"

    $cRo = Build-AgentCommand -Engine 'claude' -Prompt $prompt -Cwd '/home/alice/my repo' -Platform 'linux'
    Assert-True ($cRo.Contains('bash')) 'Linux command must invoke bash'
    Assert-True ($cRo.Contains('base64 -d')) 'Linux command must use base64 -d'
    Assert-True ($cRo -match "printf '%s' '([A-Za-z0-9+/=]+)' \| base64 -d") 'Base64 prompt decode missing'
    $decodedPrompt = [System.Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($Matches[1]))
    Assert-Equal $decodedPrompt $prompt 'Decoded Linux prompt must match original verbatim'
    Assert-True ($cRo.Contains('--output-format json')) 'Missing --output-format json'
    Assert-True ($cRo.Contains('--permission-mode plan')) 'Missing --permission-mode plan for read-only claude'
    Assert-True (-not $cRo.Contains('--model sonnet')) 'Should not include --model sonnet by default'
    Assert-True ($cRo.Contains('cd --')) 'Missing cd -- when -Cwd provided'

    $cRw = Build-AgentCommand -Engine 'claude' -Prompt 'edit' -AllowWrite -ModelHint 'lighter' -Platform 'linux'
    Assert-True ($cRw.Contains('--permission-mode acceptEdits')) 'Missing --permission-mode acceptEdits for -AllowWrite'
    Assert-True ($cRw.Contains('--model sonnet')) 'Missing --model sonnet for ModelHint=lighter'

    $curRo = Build-AgentCommand -Engine 'cursor' -Prompt 'check' -Platform 'linux'
    Assert-True ($curRo.Contains('cursor-agent')) 'Missing cursor-agent command'
    Assert-True ($curRo.Contains('--output-format json')) 'Missing cursor --output-format json'
    Assert-True (-not $curRo.Contains('--force')) 'cursor read-only must not include --force'

    $curRw = Build-AgentCommand -Engine 'cursor' -Prompt 'fix' -AllowWrite -Platform 'linux'
    Assert-True ($curRw.Contains('--force')) 'cursor -AllowWrite must include --force'

    $agyLin = Build-AgentCommand -Engine 'agy' -Prompt 'hello' -Platform 'linux'
    Assert-True ($agyLin.Contains('agy -p')) 'Missing agy -p'
    Assert-True ($agyLin.Contains('--output-format json')) 'Missing agy --output-format json'
}

Invoke-TestCase -Name 'Select-AgentTarget routes cleanly across a 3-node mixed fleet (2 Windows + 1 Linux)' -Body {
    $caps = @(
        (New-CapEntry -HostName 'hub-pc' -Transport 'lan' -Claude @{ state = 'OK'; fiveHourPct = 99; weekPct = 50 } -Agy @{ state = 'OK'; fiveHourPct = 15; weekPct = 20 }),
        (New-CapEntry -HostName 'win-peer' -Transport 'tailscale' -Claude @{ state = 'OK'; fiveHourPct = 20; weekPct = 30 }),
        (New-CapEntry -HostName 'linux-peer' -Transport 'lan' -Claude @{ state = 'OK'; fiveHourPct = 10; weekPct = 15 } -Cursor @{ state = 'OK'; fiveHourPct = $null; weekPct = $null })
    )
    $s1 = Select-AgentTarget -Capabilities $caps
    Assert-True $s1.Selected 'Expected selection in 3-node fleet'
    Assert-Equal $s1.Host 'linux-peer' 'Expected Linux LAN host with available claude'
    Assert-Equal $s1.Engine 'claude' 'Expected claude engine'

    $s2 = Select-AgentTarget -Capabilities $caps -PreferredHost 'win-peer'
    Assert-Equal $s2.Host 'win-peer' 'Expected PreferredHost win-peer'

    $capsLighter = @(
        (New-CapEntry -HostName 'hub-pc' -Transport 'lan' -Claude @{ state = 'OFFLINE'; fiveHourPct = $null; weekPct = $null }),
        (New-CapEntry -HostName 'win-peer' -Transport 'lan' -Claude @{ state = 'NOT_LOGGED_IN'; fiveHourPct = $null; weekPct = $null }),
        (New-CapEntry -HostName 'linux-peer' -Transport 'lan' -Claude @{ state = 'OK'; fiveHourPct = 96; weekPct = 40 })
    )
    $s3 = Select-AgentTarget -Capabilities $capsLighter
    Assert-Equal $s3.Host 'linux-peer' 'Expected linux-peer selected'
    Assert-Equal $s3.ModelHint 'lighter' 'Expected lighter model hint at 96%'
}

# =====================================================================================================
# 3. pc.ps1 help and gui-pw (run from the test root)
# =====================================================================================================

Invoke-TestCase -Name 'pc.ps1 help exits 0 and lists subcommands (incl. ide, gui-pw, msg)' -Body {
    $r = Invoke-Pc -Arguments @('help')
    Assert-Equal $r.ExitCode 0 'pc.ps1 help exit code'
    $text = $r.Stdout
    foreach ($sub in @('status', 'sh', 'ps', 'push', 'pull', 'agent', 'runs', 'wait', 'logs', 'quota', 'gui', 'doctor', 'wake', 'ide', 'gui-pw', 'msg')) {
        Assert-True ($text -match "\b$sub\b") "Help output missing subcommand: $sub"
    }
    Assert-True ($text.Contains('-NoAutoProvision')) 'Help output missing -NoAutoProvision option'
}

Invoke-TestCase -Name 'pc.ps1 gui-pw list lists the fixture hosts without exposing passwords' -Body {
    $storePath = Join-Path (Join-Path $script:TestRoot 'state') 'rustdesk-passwords.json'
    $secret = 'ListSecretPw1234567890AB'
    Write-TestFile -Path $storePath -Content ((@{ version = 1; passwords = @{ 'win-peer' = @{ password = $secret; updatedAt = '2026-12-19T06:00:00Z'; provisioned = $true } } }) | ConvertTo-Json -Depth 5)
    try {
        $r = Invoke-Pc -Arguments @('gui-pw', 'list')
        Assert-Equal $r.ExitCode 0 "gui-pw list exit code ($($r.Stderr))"
        $text = $r.Stdout
        Assert-True ($text -match '\bHOST\b' -and $text -match '\bPLATFORM\b' -and $text -match '\bSTATUS\b' -and $text -match '\bUPDATED_AT\b') 'gui-pw list header missing'
        foreach ($id in @('hub-pc', 'win-peer', 'linux-peer')) {
            Assert-True ($text.Contains($id)) "gui-pw list output missing host: $id"
        }
        Assert-True ($text -match 'win-peer\s+windows\s+configured\s+2026-12-19T06:00:00Z') 'win-peer shows configured with its timestamp'
        Assert-True (-not $text.Contains($secret)) 'gui-pw list must not print the stored password'
        Assert-True (-not $r.Stderr.Contains($secret)) 'gui-pw list must not print the password on stderr'
    }
    finally {
        Remove-Item -LiteralPath $storePath -Force -ErrorAction SilentlyContinue
    }
}

Invoke-TestCase -Name 'New-RustDeskRandomPassword generates 24-char alphanumeric password' -Body {
    . ([scriptblock]::Create((Get-PcFunctionText -Names @('New-RustDeskRandomPassword'))))
    $generated = @()
    for ($i = 0; $i -lt 5; $i++) {
        $pw = New-RustDeskRandomPassword
        Assert-Equal $pw.Length 24 'Default password length should be 24'
        Assert-True ($pw -cmatch '^[A-Za-z0-9]{24}$') "Generated password must match ^[A-Za-z0-9]{24}`$: $pw"
        $generated += $pw
    }
    $uniqueCount = @($generated | Select-Object -Unique).Count
    Assert-True ($uniqueCount -gt 1) 'Generated passwords should not all be identical'
}

Invoke-TestCase -Name 'Test-ValidRustDeskPassword accepts 12-64 alphanumeric and rejects invalid inputs' -Body {
    . ([scriptblock]::Create((Get-PcFunctionText -Names @('Test-ValidRustDeskPassword'))))
    Assert-True (Test-ValidRustDeskPassword -Password 'Abcd1234Efgh') '12-char alphanumeric should be accepted'
    Assert-True (Test-ValidRustDeskPassword -Password 'AbCdEfGh12345678IjKlMnOp') '24-char alphanumeric should be accepted'
    Assert-True (Test-ValidRustDeskPassword -Password ('A' * 64)) '64-char alphanumeric should be accepted'
    Assert-True (-not (Test-ValidRustDeskPassword -Password '')) 'Empty string should be rejected'
    Assert-True (-not (Test-ValidRustDeskPassword -Password 'Abcd1234Efg')) '11-char password should be rejected'
    Assert-True (-not (Test-ValidRustDeskPassword -Password ('A' * 65))) '65-char password should be rejected'
    Assert-True (-not (Test-ValidRustDeskPassword -Password 'Abcd1234!@#$')) 'Password with symbols should be rejected'
    Assert-True (-not (Test-ValidRustDeskPassword -Password 'Abcd-1234-Efgh')) 'Password with hyphens should be rejected'
    Assert-True (-not (Test-ValidRustDeskPassword -Password 'Abcd 1234 Efgh')) 'Password with spaces should be rejected'
}

Invoke-TestCase -Name 'pc.ps1 gui-pw show <unregistered-host> exits non-zero with error' -Body {
    $r = Invoke-Pc -Arguments @('gui-pw', 'show', 'no-such-unregistered-host-xyz')
    Assert-True ($r.ExitCode -ne 0) 'Unregistered host should exit non-zero'
    $text = $r.Stdout + "`n" + $r.Stderr
    Assert-True (-not [string]::IsNullOrWhiteSpace($text)) 'Error output should not be empty'
    Assert-True ($text -match '(?i)(unknown|not found|no stored|no-such-unregistered-host-xyz)') "Unexpected error message: $text"
}

# =====================================================================================================
# 4. Get-HubHost H1-H10 (spec 1.3, AC-02)
# =====================================================================================================

Invoke-TestCase -Name 'GetHubHost_BoundaryTable H1-H8, H10: Status / HubId / Candidates follow the spec table' -Body {
    $cases = @(
        @{ Id = 'H1'; Hosts = [ordered]@{ 'hub-pc' = @{ role = 'hub' }; 'win-peer' = @{ role = 'peer' } }; Status = 'ok'; Hub = 'hub-pc' },
        @{ Id = 'H2'; Hosts = [ordered]@{ 'new-pc' = @{ hostname = 'OLD-HUB' }; 'win-peer' = @{ role = 'peer' } }; Status = 'legacy'; Hub = 'new-pc' },
        @{ Id = 'H2 (blank role)'; Hosts = [ordered]@{ 'new-pc' = @{ role = '   ' } }; Status = 'legacy'; Hub = 'new-pc' },
        @{ Id = 'H3'; Hosts = [ordered]@{ 'new-pc' = @{ role = 'peer' }; 'win-peer' = @{ role = 'peer' } }; Status = 'none'; Hub = '' },
        @{ Id = 'H4'; Hosts = [ordered]@{ 'win-peer' = @{ role = 'peer' }; 'linux-peer' = @{} }; Status = 'none'; Hub = '' },
        @{ Id = 'H5'; Hosts = [ordered]@{ 'hub-pc' = @{ role = 'hub' }; 'hub-2' = @{ role = 'hub' } }; Status = 'ambiguous'; Hub = '' },
        @{ Id = 'H6'; Hosts = [ordered]@{ 'new-pc' = @{ hostname = 'OLD' }; 'hub-pc' = @{ role = 'hub' } }; Status = 'ok'; Hub = 'hub-pc' },
        @{ Id = 'H7'; Hosts = [ordered]@{ 'hub-pc' = @{ role = ' HUB ' }; 'win-peer' = @{} }; Status = 'ok'; Hub = 'hub-pc' },
        @{ Id = 'H8'; Hosts = [ordered]@{ 'hub-pc' = @{ role = 'hub' }; 'h8-peer' = @{ role = 'master' } }; Status = 'ok'; Hub = 'hub-pc' },
        @{ Id = 'H10'; Hosts = [ordered]@{ 'new-pc' = @{ role = 'h10-master' } }; Status = 'none'; Hub = '' }
    )
    foreach ($c in $cases) {
        $cap = Invoke-WithStderrCapture { Get-HubHost -Config (New-HostsConfig -Hosts $c.Hosts) }
        $res = $cap.Result
        Assert-Equal $res.Status $c.Status "$($c.Id) Status"
        Assert-Equal $res.HubId $c.Hub "$($c.Id) HubId"
        if ($c.Id -eq 'H5') {
            Assert-Equal ((@($res.Candidates) | Sort-Object) -join ',') 'hub-2,hub-pc' 'H5 Candidates'
            Assert-True ($res.Message.Contains('hub-2') -and $res.Message.Contains('hub-pc')) 'H5 message lists the candidates'
            $threw = $false
            try { [void](Get-HubHost -Config (New-HostsConfig -Hosts $c.Hosts) -Strict) } catch { $threw = $true }
            Assert-True $threw 'H5 -Strict throws'
        }
        elseif ($res.Status -ne 'ambiguous') {
            Assert-Equal @($res.Candidates).Count 0 "$($c.Id) Candidates empty"
        }
        if ($c.Id -eq 'H6') {
            $peer = @(Get-NormalizedHosts -Hosts (New-HostsConfig -Hosts $c.Hosts)) | Where-Object { $_.Name -eq 'new-pc' }
            Assert-Equal $peer.Role 'peer' 'H6 new-pc is a peer'
        }
        if ($c.Id -eq 'H8' -or $c.Id -eq 'H10') {
            Assert-True ($cap.Stderr -match "unknown role '[^']*master'") "$($c.Id) warns about the unknown role on stderr"
        }
        if ($c.Status -eq 'ok' -or $c.Status -eq 'legacy') {
            [void](Get-HubHost -Config (New-HostsConfig -Hosts $c.Hosts) -Strict)
        }
        if ($c.Status -eq 'none') {
            $threw = $false
            try { [void](Get-HubHost -Config (New-HostsConfig -Hosts $c.Hosts) -Strict) } catch { $threw = $true }
            Assert-True $threw "$($c.Id) -Strict throws"
        }
    }
    # The unknown-role warning is written once per host/value.
    $again = Invoke-WithStderrCapture { Get-HubHost -Config (New-HostsConfig -Hosts ([ordered]@{ 'hub-pc' = @{ role = 'hub' }; 'h8-peer' = @{ role = 'master' } })) }
    Assert-True (-not $again.Stderr.Contains('master')) 'H8 warning is not repeated'
    $legacy = Get-HubHost -Config (New-HostsConfig -Hosts ([ordered]@{ 'new-pc' = @{} }))
    Assert-True ($legacy.Message.Contains("legacy id 'new-pc'")) 'H2 message names the legacy id'
    Assert-Equal (Get-HubDashboardPort -Hub $null) 8766 'default dashboard port'
    $portHub = (Get-HubHost -Config (New-HostsConfig -Hosts ([ordered]@{ 'hub-pc' = @{ role = 'hub'; dashboardPort = 18080 } }))).Hub
    Assert-Equal (Get-HubDashboardPort -Hub $portHub) 18080 'dashboardPort from the hub row'
    $badPortHub = (Get-HubHost -Config (New-HostsConfig -Hosts ([ordered]@{ 'hub-pc' = @{ role = 'hub'; dashboardPort = 70000 } }))).Hub
    Assert-Equal (Get-HubDashboardPort -Hub $badPortHub) 8766 'out-of-range dashboardPort falls back to 8766'
}

Invoke-TestCase -Name 'GetHubHost H9: missing or invalid hosts.json is Status none (exception caught), -Strict rethrows' -Body {
    $hostsPath = Join-Path (Join-Path $script:TestRoot 'config') 'hosts.json'
    $backup = Join-Path $script:TmpParent 'hosts.json.h9-backup'
    Copy-Item -LiteralPath $hostsPath -Destination $backup -Force
    try {
        Remove-Item -LiteralPath $hostsPath -Force
        $missing = Get-HubHost
        Assert-Equal $missing.Status 'none' 'H9 missing file'
        Assert-Equal $missing.HubId '' 'H9 missing file HubId'
        Assert-True ($missing.Message.Contains('hosts.json')) 'H9 message mentions hosts.json'
        $threw = $false
        try { [void](Get-HubHost -Strict) } catch { $threw = $true }
        Assert-True $threw 'H9 -Strict rethrows for a missing file'

        Write-TestFile -Path $hostsPath -Content '{'
        $broken = Get-HubHost
        Assert-Equal $broken.Status 'none' "H9 '{' only"
        $threw2 = $false
        try { [void](Get-HubHost -Strict) } catch { $threw2 = $true }
        Assert-True $threw2 'H9 -Strict rethrows for invalid JSON'
    }
    finally {
        Copy-Item -LiteralPath $backup -Destination $hostsPath -Force
    }
    Assert-Equal (Get-HubHost).HubId 'hub-pc' 'fixture restored'
}

Invoke-TestCase -Name 'GetHubHost H2 legacy warning goes to stderr once (pc msg whoami), stdout stays clean' -Body {
    $legacyRoot = Join-Path $script:TmpParent 'legacy-root'
    New-PcTestRoot -Path $legacyRoot -HostsJson '{"hosts":{"new-pc":{"hostname":"LEGACY-HUB","lan":"192.0.2.50","tailscale":"legacy-hub"},"win-peer":{"hostname":"WIN-PEER","role":"peer","lan":"192.0.2.11"}}}'
    Write-TestFile -Path (Join-Path (Join-Path $legacyRoot 'state') 'self.json') -Content '{"version":1,"hostId":"win-peer"}'
    $r = Invoke-Pc -Root $legacyRoot -Arguments @('msg', 'whoami') -Env @{ MESHDECK_HUB_URL = 'http://127.0.0.1:1'; MESHDECK_MSG_TOKEN = ('msg_' + ('A' * 43)) }
    Assert-Equal $r.ExitCode 0 "whoami exit code ($($r.Stderr))"
    $warnLines = @($r.Stderr -split "`r?`n" | Where-Object { $_ -match "legacy id 'new-pc'" })
    Assert-Equal $warnLines.Count 1 'H2 warning printed exactly once on stderr'
    Assert-True ($warnLines[0].StartsWith('WARNING:')) 'warning prefix'
    Assert-True (-not $r.Stdout.Contains('legacy')) 'stdout has no warning'
    Assert-True ($r.Stdout -match 'hub:\s+new-pc') 'whoami shows the legacy hub id'
    Assert-True ($r.Stdout -match 'source:\s+env') 'whoami shows source env'
    Assert-True ($r.Stdout -match 'token:\s+msg') 'whoami shows the token kind only'
    Assert-True (-not $r.Stdout.Contains('AAAAAAAA')) 'whoami never prints the token value'
}

# =====================================================================================================
# 5. ConvertTo-HostId / Resolve-SelfHostId / Test-IsSelfHost (spec 2.2 / 2.3)
# =====================================================================================================

Invoke-TestCase -Name 'ConvertTo-HostId: WIN-PEER, Alice_PC.local, _, over 32 chars' -Body {
    Assert-Equal (ConvertTo-HostId -Hostname 'WIN-PEER') 'win-peer' 'WIN-PEER'
    Assert-Equal (ConvertTo-HostId -Hostname 'Alice_PC.local') 'alice-pc-local' 'Alice_PC.local'
    Assert-True ((ConvertTo-HostId -Hostname '_') -cmatch '^host-[0-9a-f]{6}$') "'_' becomes host-<6 hex>"
    Assert-True ((ConvertTo-HostId -Hostname '') -cmatch '^host-[0-9a-f]{6}$') "'' becomes host-<6 hex>"
    Assert-True ((ConvertTo-HostId -Hostname 'a') -cmatch '^host-[0-9a-f]{6}$') "single char becomes host-<6 hex>"
    Assert-Equal (ConvertTo-HostId -Hostname ('A' * 40)) ('a' * 32) '40 chars cut to 32'
    # 31 chars + '_' + 'xyz': the 32nd char becomes '-' and is trimmed after the cut.
    Assert-Equal (ConvertTo-HostId -Hostname (('b' * 31) + '_xyz')) ('b' * 31) 'trailing - trimmed after the cut'
    Assert-Equal (ConvertTo-HostId -Hostname '--My  PC__01--') 'my-pc-01' 'squeeze and trim'
    $id = ConvertTo-HostId -Hostname 'Very.Long_Host Name With Many Parts 1234567890'
    Assert-True ($id.Length -le 32) '<= 32 chars'
    Assert-True ($id -cmatch '^[a-z0-9][a-z0-9-]{1,31}$') "result matches the host id pattern: $id"
}

Invoke-TestCase -Name 'Resolve-SelfHostId: explicit > hub-link.json > self.json > hostname match > empty; Test-IsSelfHost' -Body {
    $root = Join-Path $script:TmpParent 'self-root'
    $state = Join-Path $root 'state'
    New-Item -ItemType Directory -Path $state -Force | Out-Null
    $cfg = New-HostsConfig -Hosts ([ordered]@{ 'hub-pc' = @{ hostname = 'HUB-PC'; role = 'hub' }; 'win-peer' = @{ hostname = 'WIN-PEER' } })
    $prevComputer = $env:COMPUTERNAME
    try {
        $env:COMPUTERNAME = 'win-peer'
        Write-TestFile -Path (Join-Path $state 'hub-link.json') -Content '{"version":1,"hostId":"from-link","hubId":"hub-pc"}'
        Write-TestFile -Path (Join-Path $state 'self.json') -Content '{"version":1,"hostId":"from-self"}'
        Assert-Equal (Resolve-SelfHostId -Explicit ' explicit-id ' -BridgeRoot $root -Config $cfg) 'explicit-id' '1. explicit'
        Assert-Equal (Resolve-SelfHostId -BridgeRoot $root -Config $cfg) 'from-link' '2. hub-link.json'
        Write-TestFile -Path (Join-Path $state 'hub-link.json') -Content '{"version":1,"hostId":"","hubId":"hub-pc"}'
        Assert-Equal (Resolve-SelfHostId -BridgeRoot $root -Config $cfg) 'from-self' '3. self.json (hub-link hostId empty)'
        Remove-Item -LiteralPath (Join-Path $state 'hub-link.json') -Force
        Write-TestFile -Path (Join-Path $state 'self.json') -Content 'not json'
        Assert-Equal (Resolve-SelfHostId -BridgeRoot $root -Config $cfg) 'win-peer' '4. hostname match (broken self.json ignored, case-insensitive)'
        Remove-Item -LiteralPath (Join-Path $state 'self.json') -Force
        $env:COMPUTERNAME = 'SOME-OTHER-PC'
        Assert-Equal (Resolve-SelfHostId -BridgeRoot $root -Config $cfg) '' '5. nothing matches'

        $hubEntry = @(Get-NormalizedHosts -Hosts $cfg) | Where-Object { $_.Name -eq 'hub-pc' }
        Assert-True (Test-IsSelfHost -HostEntry $hubEntry -SelfHostId 'HUB-PC') 'Test-IsSelfHost by id (case-insensitive)'
        Assert-True (-not (Test-IsSelfHost -HostEntry $hubEntry -SelfHostId 'win-peer')) 'other id, other hostname'
        Assert-True (-not (Test-IsSelfHost -HostEntry $hubEntry)) 'no id, hostname differs'
        $env:COMPUTERNAME = 'hub-pc'
        Assert-True (Test-IsSelfHost -HostEntry $hubEntry -SelfHostId 'win-peer') 'hostname match counts even with another id'
        Assert-True (Test-IsSelfHost -HostEntry $hubEntry) 'hostname match without id'
    }
    finally {
        $env:COMPUTERNAME = $prevComputer
    }
}

# =====================================================================================================
# 6. Get-HubEndpoint resolution order (spec 5.6, AC-32)
# =====================================================================================================

Invoke-TestCase -Name 'GetHubEndpoint_ResolutionOrder: env > hub-local > hub-link (lan, then tailscale) > hosts (exit 4) > unreachable (exit 3)' -Body {
    $root = Join-Path $script:TmpParent 'endpoint-root'
    $state = Join-Path $root 'state'
    New-Item -ItemType Directory -Path $state, (Join-Path $root 'dashboard') -Force | Out-Null
    $cfg = New-HostsConfig -Hosts ([ordered]@{
            'hub-pc'   = @{ hostname = 'HUB-PC'; role = 'hub'; lan = '192.0.2.10'; tailscale = 'hub-pc'; dashboardPort = 18766 }
            'win-peer' = @{ hostname = 'WIN-PEER'; role = 'peer'; lan = '192.0.2.11' }
        })
    $msgTok = 'msg_' + ('k' * 43)
    $prevUrl = $env:MESHDECK_HUB_URL
    $prevTok = $env:MESHDECK_MSG_TOKEN
    $prevComputer = $env:COMPUTERNAME
    try {
        $env:COMPUTERNAME = 'NOT-A-FIXTURE-HOST'
        $env:MESHDECK_HUB_URL = $null
        $env:MESHDECK_MSG_TOKEN = $null
        $allUp = { param($a, $p, $t) return $true }
        $noneUp = { param($a, $p, $t) return $false }

        # 1. environment (both variables)
        $env:MESHDECK_HUB_URL = 'http://192.0.2.99:9000/'
        $env:MESHDECK_MSG_TOKEN = $msgTok
        $e1 = Get-HubEndpoint -BridgeRoot $root -Config $cfg -SelfHostId 'hub-pc' -ProbeScript $allUp
        Assert-Equal $e1.Source 'env' '1. Source'
        Assert-Equal $e1.BaseUrl 'http://192.0.2.99:9000' '1. BaseUrl (trailing slash removed)'
        Assert-Equal $e1.TokenKind 'msg' '1. msg_ token kind'
        Assert-Equal $e1.HubId 'hub-pc' '1. HubId'
        Assert-Equal $e1.ExitCode 0 '1. ExitCode'
        $env:MESHDECK_MSG_TOKEN = 'plain-admin-token'
        Assert-Equal (Get-HubEndpoint -BridgeRoot $root -Config $cfg -ProbeScript $allUp).TokenKind 'admin' '1. non-msg_ token is admin'
        # Only one of the two variables: not used.
        $env:MESHDECK_MSG_TOKEN = $null

        # 2. this host is the hub -> 127.0.0.1:<dashboardPort> + dashboard/token.txt
        $noTok = Get-HubEndpoint -BridgeRoot $root -Config $cfg -SelfHostId 'hub-pc' -ProbeScript $allUp
        Assert-Equal $noTok.Source 'hub-local' '2. Source without token.txt'
        Assert-Equal $noTok.ExitCode 3 '2. missing token.txt is exit 3'
        Write-TestFile -Path (Join-Path (Join-Path $root 'dashboard') 'token.txt') -Content "0123456789abcdef0123456789abcdef`n"
        $e2 = Get-HubEndpoint -BridgeRoot $root -Config $cfg -SelfHostId 'hub-pc' -ProbeScript $noneUp
        Assert-Equal $e2.Source 'hub-local' '2. Source'
        Assert-Equal $e2.BaseUrl 'http://127.0.0.1:18766' '2. BaseUrl uses dashboardPort'
        Assert-Equal $e2.Token '0123456789abcdef0123456789abcdef' '2. admin token from dashboard/token.txt'
        Assert-Equal $e2.TokenKind 'admin' '2. TokenKind'
        Assert-Equal $e2.SelfId 'hub-pc' '2. SelfId'

        # 3. state/hub-link.json (peer): hubLan first, then hubTailscale
        Write-TestFile -Path (Join-Path $state 'hub-link.json') -Content ((@{ version = 1; hostId = 'win-peer'; hubId = 'hub-pc'; hubLan = '192.0.2.10'; hubTailscale = 'hub-pc'; dashboardPort = 8800; msgToken = $msgTok }) | ConvertTo-Json)
        $probed = New-Object System.Collections.Generic.List[string]
        $tsOnly = { param($a, $p, $t) $probed.Add("${a}:$p"); return ($a -eq 'hub-pc') }
        $e3 = Get-HubEndpoint -BridgeRoot $root -Config $cfg -ProbeScript $tsOnly
        Assert-Equal $e3.Source 'hub-link' '3. Source'
        Assert-Equal $e3.SelfId 'win-peer' '3. SelfId from hub-link.json'
        Assert-Equal $e3.BaseUrl 'http://hub-pc:8800' '3. falls back to hubTailscale'
        Assert-Equal $e3.Token $msgTok '3. msgToken'
        Assert-Equal $e3.TokenKind 'msg' '3. TokenKind'
        Assert-Equal (($probed.ToArray()) -join ',') '192.0.2.10:8800,hub-pc:8800' '3. probe order lan -> tailscale'
        $e3b = Get-HubEndpoint -BridgeRoot $root -Config $cfg -ProbeScript $allUp
        Assert-Equal $e3b.BaseUrl 'http://192.0.2.10:8800' '3. hubLan when reachable'
        $e3c = Get-HubEndpoint -BridgeRoot $root -Config $cfg -ProbeScript $noneUp
        Assert-Equal $e3c.ExitCode 3 '3. unreachable hub-link is exit 3'
        Write-TestFile -Path (Join-Path $state 'hub-link.json') -Content '{"version":1,"hostId":"win-peer","hubLan":"192.0.2.10","dashboardPort":8800,"msgToken":""}'
        Assert-Equal (Get-HubEndpoint -BridgeRoot $root -Config $cfg -ProbeScript $allUp).ExitCode 4 '3. hub-link without msgToken is exit 4'
        Remove-Item -LiteralPath (Join-Path $state 'hub-link.json') -Force

        # 4. hosts.json only: reachable but no token -> exit 4 with a login hint
        $e4 = Get-HubEndpoint -BridgeRoot $root -Config $cfg -SelfHostId 'win-peer' -ProbeScript $allUp
        Assert-Equal $e4.Source 'hosts' '4. Source'
        Assert-Equal $e4.ExitCode 4 '4. ExitCode'
        Assert-Equal $e4.BaseUrl 'http://192.0.2.10:18766' '4. BaseUrl from the hub row'
        Assert-True ($e4.Error.Contains('pc msg login')) '4. error suggests pc msg login'

        # 5. unreachable / hub not configured -> exit 3
        Assert-Equal (Get-HubEndpoint -BridgeRoot $root -Config $cfg -SelfHostId 'win-peer' -ProbeScript $noneUp).ExitCode 3 '5. unreachable'
        $noHub = New-HostsConfig -Hosts ([ordered]@{ 'win-peer' = @{ role = 'peer' } })
        $e5 = Get-HubEndpoint -BridgeRoot $root -Config $noHub -SelfHostId 'win-peer' -ProbeScript $allUp
        Assert-Equal $e5.ExitCode 3 '5. hub not configured'
        Assert-True ($e5.Error.Contains('hub not configured')) '5. message'
    }
    finally {
        $env:MESHDECK_HUB_URL = $prevUrl
        $env:MESHDECK_MSG_TOKEN = $prevTok
        $env:COMPUTERNAME = $prevComputer
    }
}

# =====================================================================================================
# 7. pc msg against a mock hub (System.Net.HttpListener)
# =====================================================================================================

function Get-FreeLoopbackPort {
    $l = New-Object System.Net.Sockets.TcpListener([System.Net.IPAddress]::Loopback, 0)
    $l.Start()
    $p = ([System.Net.IPEndPoint]$l.LocalEndpoint).Port
    $l.Stop()
    return $p
}

function Start-MockHub {
    # A minimal /api/messages: GET filters by since, POST appends with seq+1 and from = $State.From. LastSeqOverride
    # lets a test report a smaller lastSeq (server numbering went backwards, M-9). A token equal to $State.BadToken
    # gets 401.
    param([hashtable]$State)
    $port = Get-FreeLoopbackPort
    $listener = New-Object System.Net.HttpListener
    $listener.Prefixes.Add("http://localhost:$port/")
    $listener.Start()
    $rs = [runspacefactory]::CreateRunspace()
    $rs.Open()
    $ps = [powershell]::Create()
    $ps.Runspace = $rs
    [void]$ps.AddScript({
            param($listener, $state)
            while ($listener.IsListening) {
                $ctx = $null
                try { $ctx = $listener.GetContext() } catch { break }
                try {
                    $req = $ctx.Request
                    $body = ''
                    if ($req.HasEntityBody) {
                        $sr = New-Object System.IO.StreamReader($req.InputStream, [System.Text.Encoding]::UTF8)
                        $body = $sr.ReadToEnd()
                        $sr.Close()
                    }
                    $tok = [string]$req.Headers['X-MeshDeck-Token']
                    [void]$state.Requests.Add([PSCustomObject]@{ Method = $req.HttpMethod; Url = $req.RawUrl; Token = $tok; Body = $body })
                    $status = 404
                    $out = [ordered]@{ ok = $false; error = 'not_found' }
                    if (-not [string]::IsNullOrEmpty([string]$state.BadToken) -and $tok -eq $state.BadToken) {
                        $status = 401
                        $out = [ordered]@{ ok = $false; error = 'token_invalid' }
                    }
                    elseif ($req.Url.AbsolutePath -eq '/api/messages' -and $req.HttpMethod -eq 'GET') {
                        $since = [long]0
                        if (-not [string]::IsNullOrEmpty($req.QueryString['since'])) { $since = [long]$req.QueryString['since'] }
                        $last = [long]0
                        $oldest = [long]0
                        foreach ($m in $state.Messages) {
                            if ([long]$m.seq -gt $last) { $last = [long]$m.seq }
                            if ($oldest -eq 0 -or [long]$m.seq -lt $oldest) { $oldest = [long]$m.seq }
                        }
                        if ($null -ne $state.LastSeqOverride) { $last = [long]$state.LastSeqOverride }
                        $sel = @($state.Messages | Where-Object { [long]$_.seq -gt $since } | Sort-Object -Property { [long]$_.seq })
                        $status = 200
                        $out = [ordered]@{ ok = $true; lastSeq = $last; oldestSeq = $oldest; gap = $false; more = $false; messages = $sel }
                    }
                    elseif ($req.Url.AbsolutePath -eq '/api/messages' -and $req.HttpMethod -eq 'POST') {
                        $obj = $body | ConvertFrom-Json
                        $next = [long]1
                        foreach ($m in $state.Messages) { if ([long]$m.seq -ge $next) { $next = [long]$m.seq + 1 } }
                        $kind = 'chat'
                        if ($null -ne $obj.PSObject.Properties['kind']) { $kind = [string]$obj.kind }
                        $msg = [PSCustomObject]@{ seq = $next; ts = '2026-12-20T00:00:00Z'; from = [string]$state.From; to = [string]$obj.to; kind = $kind; text = [string]$obj.text }
                        [void]$state.Messages.Add($msg)
                        $status = 201
                        $out = [ordered]@{ ok = $true; message = $msg }
                    }
                    $bytes = [System.Text.Encoding]::UTF8.GetBytes((ConvertTo-Json -InputObject $out -Depth 8 -Compress))
                    $ctx.Response.StatusCode = $status
                    $ctx.Response.ContentType = 'application/json; charset=utf-8'
                    $ctx.Response.ContentLength64 = $bytes.Length
                    $ctx.Response.OutputStream.Write($bytes, 0, $bytes.Length)
                    $ctx.Response.OutputStream.Close()
                }
                catch {
                    try { $ctx.Response.Abort() } catch { }
                }
            }
        }).AddArgument($listener).AddArgument($State)
    $handle = $ps.BeginInvoke()
    return [PSCustomObject]@{ Listener = $listener; PowerShell = $ps; Runspace = $rs; Handle = $handle; Url = "http://localhost:$port" }
}

function Stop-MockHub {
    param([object]$Hub)
    if ($null -eq $Hub) { return }
    try { $Hub.Listener.Stop() } catch { }
    try { $Hub.Listener.Close() } catch { }
    try { [void]$Hub.Handle.AsyncWaitHandle.WaitOne(5000) } catch { }
    try { $Hub.PowerShell.Dispose() } catch { }
    try { $Hub.Runspace.Dispose() } catch { }
}

function New-MockMessage {
    param([long]$Seq, [string]$From, [string]$To, [string]$Text, [string]$Kind = 'chat')
    return [PSCustomObject]@{ seq = $Seq; ts = '2026-12-19T03:12:45Z'; from = $From; to = $To; kind = $Kind; text = $Text }
}

$script:MsgState = [hashtable]::Synchronized(@{
        Messages        = [System.Collections.ArrayList]::Synchronized((New-Object System.Collections.ArrayList))
        Requests        = [System.Collections.ArrayList]::Synchronized((New-Object System.Collections.ArrayList))
        LastSeqOverride = $null
        From            = 'win-peer'
        BadToken        = ('msg_' + ('B' * 43))
    })
$script:MockHub = $null
$script:PeerMsgToken = 'msg_' + ('p' * 43)
$script:SelfJsonPath = Join-Path (Join-Path $script:TestRoot 'state') 'self.json'
$script:CursorPath = Join-Path (Join-Path $script:TestRoot 'state') 'msg-cursor.json'

function Reset-MsgState {
    param([string]$SelfId = 'win-peer')
    $script:MsgState.Messages.Clear()
    $script:MsgState.Requests.Clear()
    $script:MsgState.LastSeqOverride = $null
    $script:MsgState.From = $SelfId
    Write-TestFile -Path $script:SelfJsonPath -Content ('{"version":1,"hostId":"' + $SelfId + '"}')
    Remove-Item -LiteralPath $script:CursorPath -Force -ErrorAction SilentlyContinue
}

function Invoke-PcMsg {
    param([string[]]$Arguments, [string]$Token = $script:PeerMsgToken, [string]$Url = '')
    if ([string]::IsNullOrEmpty($Url)) { $Url = $script:MockHub.Url }
    return (Invoke-Pc -Arguments (@('msg') + $Arguments) -Env @{ MESHDECK_HUB_URL = $Url; MESHDECK_MSG_TOKEN = $Token })
}

try {
    $script:MockHub = Start-MockHub -State $script:MsgState

    Invoke-TestCase -Name 'PcMsg_Ps1_Send: -MetaFile and -Kind reach the hub, exit 0, usage errors exit 1' -Body {
        Reset-MsgState -SelfId 'win-peer'
        $metaFile = Join-Path $script:TmpParent 'meta.json'
        Write-TestFile -Path $metaFile -Content '{"runId":"20261219-031200-ab12","n":1}'
        $r = Invoke-PcMsg -Arguments @('send', 'hub-pc', 'tests failed & continue? 100%', '-Kind', 'question', '-MetaFile', $metaFile)
        Assert-Equal $r.ExitCode 0 "send exit code ($($r.Stderr))"
        Assert-True ($r.Stdout -match 'sent #1 win-peer -> hub-pc \[question\]') "send output: $($r.Stdout)"
        $post = @($script:MsgState.Requests | Where-Object { $_.Method -eq 'POST' })
        Assert-Equal $post.Count 1 'one POST'
        Assert-Equal $post[0].Token $script:PeerMsgToken 'X-MeshDeck-Token header carries the message token'
        $sent = $post[0].Body | ConvertFrom-Json
        Assert-Equal ([string]$sent.to) 'hub-pc' 'to'
        Assert-Equal ([string]$sent.kind) 'question' 'kind'
        Assert-Equal ([string]$sent.text) 'tests failed & continue? 100%' 'text verbatim'
        Assert-Equal ([string]$sent.meta.runId) '20261219-031200-ab12' 'meta from -MetaFile'
        Assert-True ($null -eq $sent.PSObject.Properties['from']) 'the CLI never sends from'

        Assert-Equal (Invoke-PcMsg -Arguments @('send')).ExitCode 1 'send without arguments'
        Assert-Equal (Invoke-PcMsg -Arguments @('send', 'hub-pc', 'x', '-Kind', 'shout')).ExitCode 1 'invalid -Kind'
        $badMeta = Invoke-PcMsg -Arguments @('send', 'hub-pc', 'x', '-Meta', '{a:1}')
        Assert-Equal $badMeta.ExitCode 1 'invalid -Meta JSON'
        Assert-True ($badMeta.Stderr.Contains('-Meta is not valid JSON')) 'invalid -Meta message'
        Assert-Equal (Invoke-PcMsg -Arguments @('send', 'hub-pc', 'x', '-Meta', '{}', '-MetaFile', $metaFile)).ExitCode 1 '-Meta and -MetaFile together'
    }

    Invoke-TestCase -Name 'PcMsg_Ps1_Inbox: zero messages with -Json prints [] and exits 0' -Body {
        Reset-MsgState -SelfId 'win-peer'
        $r = Invoke-PcMsg -Arguments @('inbox', '-Json')
        Assert-Equal $r.ExitCode 0 "inbox exit code ($($r.Stderr))"
        Assert-Equal $r.Stdout.Trim() '[]' 'empty JSON array'
        $r2 = Invoke-PcMsg -Arguments @('inbox')
        Assert-Equal $r2.ExitCode 0 'plain inbox with zero messages'
        Assert-Equal $r2.Stdout.Trim() '' 'nothing printed'
    }

    Invoke-TestCase -Name 'PcMsg_Ps1_Inbox: cursor advances; lastSeq below the cursor (M-9) re-reads from 0' -Body {
        Reset-MsgState -SelfId 'win-peer'
        foreach ($i in 1..3) { [void]$script:MsgState.Messages.Add((New-MockMessage -Seq $i -From 'hub-pc' -To 'win-peer' -Text "m$i")) }
        $r1 = Invoke-PcMsg -Arguments @('inbox')
        Assert-Equal $r1.ExitCode 0 'first inbox'
        Assert-Equal @($r1.Stdout -split "`r?`n" | Where-Object { $_ -match '^#\d' }).Count 3 'three messages shown'
        Assert-True ($r1.Stdout -match '#1 2026-12-19T03:12:45Z hub-pc -> win-peer \[chat\] m1') "display format: $($r1.Stdout)"
        $cur = [System.IO.File]::ReadAllText($script:CursorPath) | ConvertFrom-Json
        Assert-Equal ([long]$cur.lastSeq) 3 'cursor advanced to 3'
        Assert-Equal ([string]$cur.hubId) 'hub-pc' 'cursor records the hub id'
        $r2 = Invoke-PcMsg -Arguments @('inbox')
        Assert-Equal $r2.Stdout.Trim() '' 'second inbox shows nothing new'

        # The hub was reset: numbering restarted (lastSeq 2) while the cursor says 50.
        Write-TestFile -Path $script:CursorPath -Content '{"version":1,"hubId":"hub-pc","lastSeq":50}'
        $script:MsgState.Messages.Clear()
        foreach ($i in 1..2) { [void]$script:MsgState.Messages.Add((New-MockMessage -Seq $i -From 'hub-pc' -To 'win-peer' -Text "new$i")) }
        $r3 = Invoke-PcMsg -Arguments @('inbox')
        Assert-Equal $r3.ExitCode 0 'inbox after rewind'
        Assert-True ($r3.Stderr.Contains('reading from 0')) "rewind warning on stderr: $($r3.Stderr)"
        Assert-True ($r3.Stdout.Contains('new1') -and $r3.Stdout.Contains('new2')) 'both messages re-read'
        Assert-Equal ([long](([System.IO.File]::ReadAllText($script:CursorPath) | ConvertFrom-Json).lastSeq)) 2 'cursor reset to the new numbering'

        # A cursor written for another hub is ignored (read from 0).
        Write-TestFile -Path $script:CursorPath -Content '{"version":1,"hubId":"other-hub","lastSeq":2}'
        $r4 = Invoke-PcMsg -Arguments @('inbox')
        Assert-True ($r4.Stdout.Contains('new1')) 'cursor of another hub ignored'

        # -Since / -All do not move the cursor.
        Write-TestFile -Path $script:CursorPath -Content '{"version":1,"hubId":"hub-pc","lastSeq":1}'
        $r5 = Invoke-PcMsg -Arguments @('inbox', '-All')
        Assert-True ($r5.Stdout.Contains('new1') -and $r5.Stdout.Contains('new2')) '-All shows everything'
        Assert-Equal ([long](([System.IO.File]::ReadAllText($script:CursorPath) | ConvertFrom-Json).lastSeq)) 1 '-All keeps the cursor'
        $r6 = Invoke-PcMsg -Arguments @('inbox', '-Since', '1', '-Json')
        $j6 = @($r6.Stdout | ConvertFrom-Json)
        Assert-Equal $j6.Count 1 '-Since 1 -Json returns one message'
        Assert-Equal ([long]$j6[0].seq) 2 '-Since 1 returns seq 2'
    }

    Invoke-TestCase -Name 'PcMsg_Ps1_HubFilter (m-17): on the hub (admin token) only own conversations unless -Everyone' -Body {
        Reset-MsgState -SelfId 'hub-pc'
        [void]$script:MsgState.Messages.Add((New-MockMessage -Seq 1 -From 'win-peer' -To 'linux-peer' -Text 'peer-to-peer'))
        [void]$script:MsgState.Messages.Add((New-MockMessage -Seq 2 -From 'win-peer' -To 'hub-pc' -Text 'to-hub'))
        [void]$script:MsgState.Messages.Add((New-MockMessage -Seq 3 -From 'linux-peer' -To 'all' -Text 'to-all'))
        [void]$script:MsgState.Messages.Add((New-MockMessage -Seq 4 -From 'hub-pc' -To 'win-peer' -Text 'from-hub'))
        $adminTok = '0123456789abcdef0123456789abcdef'
        $r = Invoke-PcMsg -Arguments @('inbox', '-All') -Token $adminTok
        Assert-Equal $r.ExitCode 0 "inbox exit ($($r.Stderr))"
        Assert-True (-not $r.Stdout.Contains('peer-to-peer')) 'other peers conversation hidden by default'
        Assert-True ($r.Stdout.Contains('to-hub') -and $r.Stdout.Contains('to-all')) 'own and all messages shown'
        Assert-True ($r.Stdout -match '(?m)^> #4 .* hub-pc -> win-peer \[chat\] from-hub') "own messages are marked with '>': $($r.Stdout)"
        $all = Invoke-PcMsg -Arguments @('inbox', '-All', '-Everyone') -Token $adminTok
        Assert-True ($all.Stdout.Contains('peer-to-peer')) '-Everyone shows everything'
        Assert-Equal @($all.Stdout -split "`r?`n" | Where-Object { $_ -match '#\d' }).Count 4 '-Everyone shows 4 lines'
        # The cursor advances to the largest seq before filtering.
        $c = Invoke-PcMsg -Arguments @('inbox') -Token $adminTok
        Assert-Equal $c.ExitCode 0 'cursor inbox'
        Assert-Equal ([long](([System.IO.File]::ReadAllText($script:CursorPath) | ConvertFrom-Json).lastSeq)) 4 'cursor = max seq before filtering'
    }

    Invoke-TestCase -Name 'PcMsg_Ps1_Wait: timeout exits 2, a new message from someone else exits 0, own messages do not count' -Body {
        Reset-MsgState -SelfId 'win-peer'
        [void]$script:MsgState.Messages.Add((New-MockMessage -Seq 1 -From 'win-peer' -To 'hub-pc' -Text 'my own'))
        $sw = [System.Diagnostics.Stopwatch]::StartNew()
        $r = Invoke-PcMsg -Arguments @('wait', '-Timeout', '2', '-PollSec', '1')
        $sw.Stop()
        Assert-Equal $r.ExitCode 2 "wait time-out exit code ($($r.Stderr))"
        Assert-Equal $r.Stdout.Trim() '' 'nothing printed on time-out'
        Assert-True ($sw.Elapsed.TotalSeconds -ge 2) 'waited at least the timeout'
        [void]$script:MsgState.Messages.Add((New-MockMessage -Seq 2 -From 'hub-pc' -To 'win-peer' -Text 'reply' -Kind 'answer'))
        $r2 = Invoke-PcMsg -Arguments @('wait', '-Timeout', '10', '-PollSec', '1')
        Assert-Equal $r2.ExitCode 0 'wait returns when a message arrives'
        Assert-True ($r2.Stdout -match 'hub-pc -> win-peer \[answer\] reply') "wait output: $($r2.Stdout)"
        Assert-Equal ([long](([System.IO.File]::ReadAllText($script:CursorPath) | ConvertFrom-Json).lastSeq)) 2 'wait advances the cursor'
        Assert-Equal (Invoke-PcMsg -Arguments @('wait', '-PollSec', '0')).ExitCode 1 '-PollSec out of range'
        Assert-Equal (Invoke-PcMsg -Arguments @('wait', '-Timeout', '0')).ExitCode 1 '-Timeout out of range'
    }

    Invoke-TestCase -Name 'PcMsg_Ps1_ExitCodes: unreachable hub 3, 401 from the hub 4' -Body {
        Reset-MsgState -SelfId 'win-peer'
        $r3 = Invoke-PcMsg -Arguments @('inbox') -Url 'http://127.0.0.1:1'
        Assert-Equal $r3.ExitCode 3 "unreachable hub ($($r3.Stderr))"
        Assert-True ($r3.Stderr.Contains('hub unreachable')) 'unreachable message'
        $r4 = Invoke-PcMsg -Arguments @('inbox') -Token $script:MsgState.BadToken
        Assert-Equal $r4.ExitCode 4 'HTTP 401 is exit 4'
        Assert-True ($r4.Stderr.Contains('HTTP 401 token_invalid')) "401 message: $($r4.Stderr)"
        $w3 = Invoke-PcMsg -Arguments @('wait', '-Timeout', '2', '-PollSec', '1') -Url 'http://127.0.0.1:1'
        Assert-Equal $w3.ExitCode 3 'wait with no response at all is exit 3'
    }

    Invoke-TestCase -Name 'PcMsg_Ps1_Login: writes state/hub-link.json, rejects malformed URL / token without echoing the token' -Body {
        Reset-MsgState -SelfId 'win-peer'
        $linkPath = Join-Path (Join-Path $script:TestRoot 'state') 'hub-link.json'
        try {
            $ok = Invoke-Pc -Arguments @('msg', 'login', 'http://192.0.2.10:8766/', $script:PeerMsgToken, '-HostId', 'win-peer')
            Assert-Equal $ok.ExitCode 0 "login exit ($($ok.Stderr))"
            $link = [System.IO.File]::ReadAllText($linkPath) | ConvertFrom-Json
            Assert-Equal ([string]$link.hubLan) '192.0.2.10' 'hubLan'
            Assert-Equal ([int]$link.dashboardPort) 8766 'dashboardPort'
            Assert-Equal ([string]$link.hostId) 'win-peer' 'hostId'
            Assert-Equal ([string]$link.msgToken) $script:PeerMsgToken 'msgToken'
            Assert-True (-not $ok.Stdout.Contains($script:PeerMsgToken)) 'login output does not echo the token'
            $swapped = Invoke-Pc -Arguments @('msg', 'login', $script:PeerMsgToken, 'http://192.0.2.10:8766')
            Assert-Equal $swapped.ExitCode 1 'swapped arguments'
            Assert-True (-not ($swapped.Stdout + $swapped.Stderr).Contains($script:PeerMsgToken)) 'error never echoes the token'
            Assert-Equal (Invoke-Pc -Arguments @('msg', 'login', 'https://192.0.2.10:8766', $script:PeerMsgToken)).ExitCode 1 'https URL rejected'
            Assert-Equal (Invoke-Pc -Arguments @('msg', 'login', 'http://192.0.2.10:8766', 'msg_short')).ExitCode 1 'short token rejected'
        }
        finally {
            Remove-Item -LiteralPath $linkPath -Force -ErrorAction SilentlyContinue
        }
    }
}
finally {
    Stop-MockHub -Hub $script:MockHub
    Remove-Item -LiteralPath $script:SelfJsonPath -Force -ErrorAction SilentlyContinue
    Remove-Item -LiteralPath $script:CursorPath -Force -ErrorAction SilentlyContinue
}

# =====================================================================================================
# 8. push / pull with special-character paths and same-name protection (B-2), via a local fake ssh.exe
# =====================================================================================================

$fakeSshSource = @'
using System;
using System.Diagnostics;
using System.IO;

public static class FakeSsh
{
    // Test double for OpenSSH: skips the options, takes the alias, and runs the remote command locally through
    // cmd.exe /c (what the Windows OpenSSH server does). stdin / stdout / stderr are inherited, so tar streams pass.
    public static int Main(string[] args)
    {
        int i = 0;
        while (i < args.Length && args[i].StartsWith("-"))
        {
            string a = args[i];
            if (a == "-o" || a == "-F" || a == "-p" || a == "-i" || a == "-l" || a == "-J") { i += 2; continue; }
            i++;
        }
        if (i >= args.Length) { Console.Error.WriteLine("fake ssh: no host"); return 255; }
        string host = args[i];
        i++;
        string cmd = string.Join(" ", args, i, args.Length - i);
        string log = Environment.GetEnvironmentVariable("FAKE_SSH_LOG");
        if (!string.IsNullOrEmpty(log)) { File.AppendAllText(log, host + "\t" + cmd.Length + "\n"); }
        ProcessStartInfo psi = new ProcessStartInfo("cmd.exe", "/d /s /c \"" + cmd + "\"");
        psi.UseShellExecute = false;
        Process p = Process.Start(psi);
        p.WaitForExit();
        return p.ExitCode;
    }
}
'@

$script:FakeSshDir = Join-Path $script:TmpParent 'fake-ssh'
$script:FakeSshLog = Join-Path $script:TmpParent 'fake-ssh.log'
$script:XferRoot = Join-Path $script:TmpParent 'xfer-root'
$script:SshProbeListener = $null
$script:XferReady = $false
$script:XferSetupError = ''
try {
    New-Item -ItemType Directory -Path $script:FakeSshDir -Force | Out-Null
    Add-Type -TypeDefinition $fakeSshSource -OutputAssembly (Join-Path $script:FakeSshDir 'ssh.exe') -OutputType ConsoleApplication
    # Resolve-BridgeHost probes <lan>:<sshPort> before ssh is started: a local listener stands in for sshd.
    $script:SshProbeListener = New-Object System.Net.Sockets.TcpListener([System.Net.IPAddress]::Loopback, 0)
    $script:SshProbeListener.Start()
    $probePort = ([System.Net.IPEndPoint]$script:SshProbeListener.LocalEndpoint).Port
    # A host id that never exists in a real ssh config, so nothing could ever reach a real peer.
    $xferHosts = '{"hosts":{"hub-pc":{"hostname":"HUB-PC","role":"hub","lan":"192.0.2.10"},"xfer-test-peer":{"hostname":"XFER-TEST-PEER","platform":"windows","role":"peer","lan":"127.0.0.1","sshPort":' + $probePort + '}}}'
    New-PcTestRoot -Path $script:XferRoot -HostsJson $xferHosts
    $script:XferReady = $true
}
catch {
    $script:XferSetupError = $_.Exception.Message
}

function Invoke-PcXfer {
    param([string[]]$Arguments)
    # The fake ssh.exe folder is the working directory (searched before PATH and System32\OpenSSH) and first on PATH.
    return (Invoke-Pc -Root $script:XferRoot -Arguments $Arguments -WorkingDirectory $script:FakeSshDir -Env @{
            PATH         = ($script:FakeSshDir + ';' + $env:PATH)
            FAKE_SSH_LOG = $script:FakeSshLog
        } -TimeoutMs 180000)
}

$jpName = [string][char]0x65E5 + [string][char]0x672C
$script:XferRemoteDir = Join-Path $script:TmpParent ("remote dir & 'r' %TEMP% (x) $jpName")
$script:XferLocalDir = Join-Path $script:TmpParent ("local dir & 'l' %PATH% `$x $jpName")

Invoke-TestCase -Name 'Push_SpecialPath_SameNameProtection: single file with special characters, same-named remote file untouched' -Body {
    Assert-True $script:XferReady "fake ssh setup failed: $script:XferSetupError"
    New-Item -ItemType Directory -Path $script:XferRemoteDir, $script:XferLocalDir -Force | Out-Null
    $leaf = "a b&c %PATH% 'q' `$x (1) $jpName.txt"
    $src = Join-Path $script:XferLocalDir $leaf
    Write-TestFile -Path $src -Content "push payload $jpName`n"
    $sameName = Join-Path $script:XferRemoteDir $leaf
    Write-TestFile -Path $sameName -Content "existing remote file`n"
    $dest = Join-Path $script:XferRemoteDir 'renamed copy.txt'
    Remove-Item -LiteralPath $script:FakeSshLog -Force -ErrorAction SilentlyContinue

    $r = Invoke-PcXfer -Arguments @('push', $src, "xfer-test-peer:$dest")
    Assert-Equal $r.ExitCode 0 "push exit ($($r.Stdout) $($r.Stderr))"
    Assert-True ($r.Stdout.Contains('PUSH OK (SHA-256 verified)')) "push output: $($r.Stdout)"
    Assert-True (Test-Path -LiteralPath $script:FakeSshLog) 'the fake ssh.exe was used'
    Assert-Equal ([System.IO.File]::ReadAllText($dest)) "push payload $jpName`n" 'destination content'
    Assert-Equal ([System.IO.File]::ReadAllText($sameName)) "existing remote file`n" 'same-named remote file untouched (B-2)'
    Assert-Equal @(Get-ChildItem -LiteralPath $script:XferRemoteDir -Force -Filter '.pc-push-*').Count 0 'staging folder removed'
}

Invoke-TestCase -Name 'Pull_SpecialPath_SameNameProtection: single file into another name, same-named local file untouched' -Body {
    Assert-True $script:XferReady "fake ssh setup failed: $script:XferSetupError"
    New-Item -ItemType Directory -Path $script:XferRemoteDir, $script:XferLocalDir -Force | Out-Null
    $leaf = "data 2&3 %USERNAME% $jpName.txt"
    $remoteFile = Join-Path $script:XferRemoteDir $leaf
    Write-TestFile -Path $remoteFile -Content "remote payload`n"
    $localSame = Join-Path $script:XferLocalDir $leaf
    Write-TestFile -Path $localSame -Content "local original`n"
    $dest = Join-Path $script:XferLocalDir 'pulled copy.txt'

    $r = Invoke-PcXfer -Arguments @('pull', "xfer-test-peer:$remoteFile", $dest)
    Assert-Equal $r.ExitCode 0 "pull exit ($($r.Stdout) $($r.Stderr))"
    Assert-True ($r.Stdout.Contains('PULL OK (SHA-256 verified)')) "pull output: $($r.Stdout)"
    Assert-Equal ([System.IO.File]::ReadAllText($dest)) "remote payload`n" 'pulled content'
    Assert-Equal ([System.IO.File]::ReadAllText($localSame)) "local original`n" 'same-named local file untouched (B-2)'
    Assert-Equal @(Get-ChildItem -LiteralPath $script:XferLocalDir -Force -Filter '.pc-pull-*').Count 0 'staging folder removed'

    # Pull into an existing folder keeps the remote leaf name.
    $intoDir = Join-Path $script:TmpParent 'pull-into'
    New-Item -ItemType Directory -Path $intoDir -Force | Out-Null
    $r2 = Invoke-PcXfer -Arguments @('pull', "xfer-test-peer:$remoteFile", $intoDir)
    Assert-Equal $r2.ExitCode 0 "pull into folder ($($r2.Stderr))"
    Assert-Equal ([System.IO.File]::ReadAllText((Join-Path $intoDir $leaf))) "remote payload`n" 'pulled into the folder with the remote name'
}

Invoke-TestCase -Name 'Push_Directory_SpecialNames: folder with leading-dash and special-character names is verified' -Body {
    Assert-True $script:XferReady "fake ssh setup failed: $script:XferSetupError"
    $srcDir = Join-Path $script:TmpParent "push src & dir $jpName"
    Write-TestFile -Path (Join-Path $srcDir '-dash.txt') -Content 'dash'
    Write-TestFile -Path (Join-Path $srcDir "sub %x%\it's (2).txt") -Content 'nested'
    $destDir = Join-Path $script:XferRemoteDir 'pushed dir'
    $r = Invoke-PcXfer -Arguments @('push', $srcDir, "xfer-test-peer:$destDir")
    Assert-Equal $r.ExitCode 0 "dir push exit ($($r.Stdout) $($r.Stderr))"
    Assert-True ($r.Stdout.Contains('PUSH OK (dir verified): files=2')) "dir push output: $($r.Stdout)"
    Assert-Equal ([System.IO.File]::ReadAllText((Join-Path $destDir '-dash.txt'))) 'dash' 'leading-dash file'
    Assert-Equal ([System.IO.File]::ReadAllText((Join-Path $destDir "sub %x%\it's (2).txt"))) 'nested' 'nested special file'
}

if ($null -ne $script:SshProbeListener) { try { $script:SshProbeListener.Stop() } catch { } }

# =====================================================================================================
# 9. DPAPI password store (temporary file only)
# =====================================================================================================

Invoke-TestCase -Name 'RustDesk store DPAPI: encrypt/decrypt, plaintext migration, corrupted value tolerated (temporary file)' -Body {
    . ([scriptblock]::Create((Get-PcFunctionText -Names @(
                    'Get-Utf8NoBom', 'Read-Utf8File', 'Write-MsgStateFileAtomic', 'ConvertTo-NormalizedRustDeskHostId', 'Test-IsWindowsHost',
                    'Initialize-DpapiType', 'Protect-RustDeskSecret', 'Unprotect-RustDeskSecret', 'Read-RustDeskPasswordStore',
                    'Write-RustDeskPasswordStore', 'Get-StoredRustDeskPassword'))))
    $script:DpapiStorePath = Join-Path (Join-Path $script:TmpParent 'dpapi-state') 'rustdesk-passwords.json'
    # Redirect the store to the temporary file (pc.ps1 would use <root>/state/rustdesk-passwords.json).
    function Get-RustDeskPasswordStorePath { return $script:DpapiStorePath }

    $plain = 'DpapiTestPw1234567890AB'
    $enc = Protect-RustDeskSecret -PlainText $plain
    Assert-True ($enc.StartsWith('dpapi:')) 'encrypted value has the dpapi: prefix'
    Assert-True (-not $enc.Contains($plain)) 'ciphertext does not contain the plaintext'
    Assert-Equal (Unprotect-RustDeskSecret -StoredValue $enc) $plain 'round trip'
    Assert-Equal (Protect-RustDeskSecret -PlainText $enc) $enc 'already-encrypted values are not encrypted twice'
    Assert-Equal (Unprotect-RustDeskSecret -StoredValue 'legacyPlain123456') 'legacyPlain123456' 'plaintext passes through'
    Assert-Equal (Protect-RustDeskSecret -PlainText '') '' 'empty stays empty'

    # Write: values land encrypted on disk; Read returns plaintext.
    $store = [ordered]@{ version = 1; passwords = [ordered]@{ 'win-peer' = [ordered]@{ password = $plain; updatedAt = '2026-12-19T06:00:00Z'; provisioned = $true } } }
    Write-RustDeskPasswordStore -Store $store
    $raw = [System.IO.File]::ReadAllText($script:DpapiStorePath)
    Assert-True (-not $raw.Contains($plain)) 'no plaintext on disk'
    Assert-True ($raw.Contains('"dpapi:')) 'dpapi value on disk'
    $back = Read-RustDeskPasswordStore
    Assert-Equal ([string]$back.passwords['win-peer']['password']) $plain 'read back plaintext'
    Assert-Equal ([string](Get-StoredRustDeskPassword -HostId 'WIN-PEER-ts').password) $plain 'lookup normalizes case and -ts'

    # Migration: a plaintext store is rewritten once in DPAPI form.
    $legacyPw = 'MigrateMe1234567890ABCD'
    [System.IO.File]::WriteAllText($script:DpapiStorePath, ('{"version":1,"passwords":{"linux-peer":{"password":"' + $legacyPw + '","updatedAt":"2026-01-01T00:00:00Z","provisioned":false}}}'), $script:Utf8NoBom)
    $migrated = Read-RustDeskPasswordStore
    Assert-Equal ([string]$migrated.passwords['linux-peer']['password']) $legacyPw 'plaintext value readable'
    $rawAfter = [System.IO.File]::ReadAllText($script:DpapiStorePath)
    Assert-True (-not $rawAfter.Contains($legacyPw)) 'plaintext removed from disk by the migration'
    Assert-True ($rawAfter.Contains('"dpapi:')) 'migrated value encrypted'
    Assert-Equal ([string](Read-RustDeskPasswordStore).passwords['linux-peer']['password']) $legacyPw 'migrated value decrypts'

    # Corruption: one undecryptable value does not break the store; it is kept as stored on write-back.
    $goodEnc = Protect-RustDeskSecret -PlainText $plain
    [System.IO.File]::WriteAllText($script:DpapiStorePath, ('{"version":1,"passwords":{"hub-pc":{"password":"dpapi:AAAAAAAA","updatedAt":"","provisioned":true},"win-peer":{"password":"' + $goodEnc + '","updatedAt":"","provisioned":true}}}'), $script:Utf8NoBom)
    $cap = Invoke-WithStderrCapture { Read-RustDeskPasswordStore }
    $corrupt = $cap.Result
    Assert-Equal ([string]$corrupt.passwords['hub-pc']['password']) '' 'undecryptable value treated as not set'
    Assert-Equal ([string]$corrupt.passwords['win-peer']['password']) $plain 'other values still readable'
    Assert-True ($cap.Stderr.Contains("cannot decrypt the stored RustDesk password for 'hub-pc'")) 'warning on stderr'
    $lookup = Invoke-WithStderrCapture { Get-StoredRustDeskPassword -HostId 'hub-pc' }
    Assert-True ($null -eq $lookup.Result) 'corrupted entry is not returned'
    Write-RustDeskPasswordStore -Store $corrupt
    Assert-True ([System.IO.File]::ReadAllText($script:DpapiStorePath).Contains('"dpapi:AAAAAAAA"')) 'corrupted value kept verbatim on write-back'
    [System.IO.File]::WriteAllText($script:DpapiStorePath, '{"version":1,"passwords":{"hub-pc":{"password":"dpapi:!!not-base64!!"}}}', $script:Utf8NoBom)
    $cap2 = Invoke-WithStderrCapture { Read-RustDeskPasswordStore }
    Assert-Equal ([string]$cap2.Result.passwords['hub-pc']['password']) '' 'invalid base64 tolerated'
}

# =====================================================================================================
# 10. pc wait time-out (exit 124)
# =====================================================================================================

Invoke-TestCase -Name 'pc wait <runId> -TimeoutSec 2 exits 124 when exit.txt never appears; unknown run exits 1' -Body {
    $runId = '20261220-000000-abcd'
    $runDir = Join-Path (Join-Path (Join-Path $script:TestRoot 'state') 'runs') $runId
    Write-TestFile -Path (Join-Path $runDir 'request.json') -Content ('{"runId":"' + $runId + '","host":"win-peer","engine":"claude","prompt":"x"}')
    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    $r = Invoke-Pc -Arguments @('wait', $runId, '-TimeoutSec', '2')
    $sw.Stop()
    Assert-Equal $r.ExitCode 124 "wait exit code ($($r.Stderr))"
    Assert-True ($r.Stderr.Contains("Timed out waiting for runId=$runId after 2s")) "time-out message: $($r.Stderr)"
    Assert-True ($sw.Elapsed.TotalSeconds -ge 2) 'waited at least 2 s'
    Write-TestFile -Path (Join-Path $runDir 'exit.txt') -Content '0'
    Write-TestFile -Path (Join-Path $runDir 'stdout.json') -Content '{"result":"ok"}'
    $done = Invoke-Pc -Arguments @('wait', $runId, '-TimeoutSec', '5')
    Assert-Equal $done.ExitCode 0 "wait returns the run exit code once exit.txt exists ($($done.Stderr))"
    $missing = Invoke-Pc -Arguments @('wait', '20261220-000000-ffff', '-TimeoutSec', '1')
    Assert-Equal $missing.ExitCode 1 'unknown runId'
}

try { Remove-Module Capability -Force -ErrorAction SilentlyContinue } catch { }
if (Test-Path -LiteralPath $script:TmpParent) {
    Remove-Item -LiteralPath $script:TmpParent -Recurse -Force -ErrorAction SilentlyContinue
}

Write-Output ""
Write-Output "Summary: Passed=$script:Passed Failed=$script:Failed"
if ($script:Failed -gt 0) {
    foreach ($f in $script:Failures) {
        Write-Output "  ERROR: $f"
    }
    exit 1
}
exit 0
