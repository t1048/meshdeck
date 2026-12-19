Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$script:BridgeRoot = Split-Path -Parent $PSScriptRoot
$script:ModulePath = Join-Path (Join-Path $script:BridgeRoot 'lib') 'Capability.psm1'
$script:PcScript = Join-Path $script:BridgeRoot 'pc.ps1'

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

function New-MockHostsObject {
    return ([PSCustomObject]@{
        'new-pc' = [PSCustomObject]@{
            hostname      = 'HUB-PC'
            user          = 'alice'
            lanIp         = '192.0.2.10'
            tailscaleHost = 'hub-pc'
            mac           = 'AA:BB:CC:DD:EE:01'
            sshPort       = 22
        }
        'old-pc' = [PSCustomObject]@{
            hostname      = 'PEER-WIN'
            user          = 'alice'
            lanIp         = '192.0.2.11'
            tailscaleHost = 'peer-win'
            mac           = 'AA:BB:CC:DD:EE:02'
            sshPort       = 22
        }
    })
}

# --- 1. Get-BridgeHosts ---
Invoke-TestCase -Name 'Get-BridgeHosts loads new-pc and old-pc with users/IPs/MACs' -Body {
    $realHostsPath = Join-Path (Join-Path $script:BridgeRoot 'config') 'hosts.json'
    if (Test-Path -LiteralPath $realHostsPath) {
        $hostsObj = Get-BridgeHosts
        $norm = @(Get-NormalizedHosts -Hosts $hostsObj)
        $newPc = $norm | Where-Object { $_.Name -eq 'new-pc' } | Select-Object -First 1
        $oldPc = $norm | Where-Object { $_.Name -eq 'old-pc' } | Select-Object -First 1
        Assert-True ($null -ne $newPc) 'Missing new-pc entry in hosts.json'
        Assert-True ($null -ne $oldPc) 'Missing old-pc entry in hosts.json'
        Assert-True (-not [string]::IsNullOrWhiteSpace($newPc.User)) 'new-pc user is empty'
        Assert-True (-not [string]::IsNullOrWhiteSpace($oldPc.User)) 'old-pc user is empty'
        Assert-True (-not [string]::IsNullOrWhiteSpace($newPc.LanIp)) 'new-pc lanIp is empty'
        Assert-True (-not [string]::IsNullOrWhiteSpace($oldPc.LanIp)) 'old-pc lanIp is empty'
        Assert-True ($null -ne $newPc.PSObject.Properties['Mac']) 'new-pc mac property missing'
        Assert-True ($null -ne $oldPc.PSObject.Properties['Mac']) 'old-pc mac property missing'
    }
    else {
        Write-Output "  [INFO] config/hosts.json not present yet; verifying with temp fixture"
        $tmpFile = Join-Path ([System.IO.Path]::GetTempPath()) ("bridge-hosts-test-" + [Guid]::NewGuid().ToString('N') + ".json")
        try {
            $fixture = New-MockHostsObject | ConvertTo-Json -Depth 4
            [System.IO.File]::WriteAllText($tmpFile, $fixture, (New-Object System.Text.UTF8Encoding($false)))
            $hostsObj = Get-BridgeHosts -Path $tmpFile
            $norm = @(Get-NormalizedHosts -Hosts $hostsObj)
            $newPc = $norm | Where-Object { $_.Name -eq 'new-pc' } | Select-Object -First 1
            $oldPc = $norm | Where-Object { $_.Name -eq 'old-pc' } | Select-Object -First 1
            Assert-True ($null -ne $newPc) 'Missing new-pc entry'
            Assert-True ($null -ne $oldPc) 'Missing old-pc entry'
            Assert-Equal $newPc.User 'alice' 'new-pc user'
            Assert-Equal $oldPc.User 'alice' 'old-pc user'
            Assert-Equal $newPc.LanIp '192.0.2.10' 'new-pc lanIp'
            Assert-Equal $oldPc.LanIp '192.0.2.11' 'old-pc lanIp'
            Assert-Equal $newPc.Mac 'AA:BB:CC:DD:EE:01' 'new-pc mac'
            Assert-Equal $oldPc.Mac 'AA:BB:CC:DD:EE:02' 'old-pc mac'
        }
        finally {
            if (Test-Path -LiteralPath $tmpFile) { Remove-Item -LiteralPath $tmpFile -Force }
        }
    }
}

# --- 2. Resolve-BridgeHost ---
Invoke-TestCase -Name 'Resolve-BridgeHost picks LAN when LAN probe succeeds' -Body {
    $hosts = New-MockHostsObject
    $probe = { param($addr, $port, $ms) return ($addr -eq '192.0.2.11') }
    $r = Resolve-BridgeHost -Target 'old-pc' -Hosts $hosts -ProbeScript $probe
    Assert-True $r.Reachable 'Should be reachable'
    Assert-Equal $r.Transport 'lan' 'Transport'
    Assert-Equal $r.Alias 'old-pc' 'Alias'
    Assert-Equal $r.Address '192.0.2.11' 'Address'
}

Invoke-TestCase -Name 'Resolve-BridgeHost falls back to Tailscale when LAN fails' -Body {
    $hosts = New-MockHostsObject
    $probe = { param($addr, $port, $ms) return ($addr -eq 'peer-win') }
    $r = Resolve-BridgeHost -Target 'old-pc' -Hosts $hosts -ProbeScript $probe
    Assert-True $r.Reachable 'Should be reachable'
    Assert-Equal $r.Transport 'tailscale' 'Transport'
    Assert-Equal $r.Alias 'old-pc-ts' 'Alias'
    Assert-Equal $r.Address 'peer-win' 'Address'
}

Invoke-TestCase -Name 'Resolve-BridgeHost returns unreachable when both fail' -Body {
    $hosts = New-MockHostsObject
    $probe = { param($addr, $port, $ms) return $false }
    $r = Resolve-BridgeHost -Target 'old-pc' -Hosts $hosts -ProbeScript $probe
    Assert-True (-not $r.Reachable) 'Should not be reachable'
    Assert-Equal $r.Transport 'none' 'Transport'
}

Invoke-TestCase -Name 'Resolve-BridgeHost respects -ts suffix directly' -Body {
    $hosts = New-MockHostsObject
    $probed = New-Object System.Collections.Generic.List[string]
    $probe = {
        param($addr, $port, $ms)
        $probed.Add($addr)
        return ($addr -eq 'peer-win')
    }
    $r = Resolve-BridgeHost -Target 'old-pc-ts' -Hosts $hosts -ProbeScript $probe
    Assert-True $r.Reachable 'Should be reachable'
    Assert-Equal $r.Transport 'tailscale' 'Transport'
    Assert-Equal $r.Alias 'old-pc-ts' 'Alias'
    Assert-True (-not ($probed -contains '192.0.2.11')) 'Should NOT probe LAN when -ts suffix specified'
}

# --- 3. Select-AgentTarget ---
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
        (New-CapEntry -HostName 'old-pc' `
            -Claude @{ state = 'OK'; fiveHourPct = 40; weekPct = 50 } `
            -Agy @{ state = 'OK'; fiveHourPct = 10; weekPct = 10 } `
            -Cursor @{ state = 'OK'; fiveHourPct = $null; weekPct = $null })
    )
    $s1 = Select-AgentTarget -Capabilities $caps
    Assert-True $s1.Selected 'Expected selection'
    Assert-Equal $s1.Engine 'claude' 'Expected claude first'
    Assert-Equal $s1.ModelHint 'default' 'Expected default model hint'

    $caps2 = @(
        (New-CapEntry -HostName 'old-pc' `
            -Claude @{ state = 'NOT_INSTALLED'; fiveHourPct = $null; weekPct = $null } `
            -Agy @{ state = 'OK'; fiveHourPct = 20; weekPct = 30 } `
            -Cursor @{ state = 'OK'; fiveHourPct = $null; weekPct = $null })
    )
    $s2 = Select-AgentTarget -Capabilities $caps2
    Assert-Equal $s2.Engine 'agy' 'Expected agy second'

    $caps3 = @(
        (New-CapEntry -HostName 'old-pc' `
            -Claude @{ state = 'NOT_LOGGED_IN'; fiveHourPct = $null; weekPct = $null } `
            -Agy @{ state = 'OFFLINE'; fiveHourPct = $null; weekPct = $null } `
            -Cursor @{ state = 'OK'; fiveHourPct = $null; weekPct = $null })
    )
    $s3 = Select-AgentTarget -Capabilities $caps3
    Assert-Equal $s3.Engine 'cursor' 'Expected cursor third'
}

Invoke-TestCase -Name 'Select-AgentTarget excludes >=99% quota and sets lighter at 95-98%' -Body {
    $capsLighter = @(
        (New-CapEntry -HostName 'old-pc' `
            -Claude @{ state = 'OK'; fiveHourPct = 96; weekPct = 40 } `
            -Agy @{ state = 'OK'; fiveHourPct = 10; weekPct = 10 })
    )
    $s1 = Select-AgentTarget -Capabilities $capsLighter
    Assert-True $s1.Selected 'Expected selection'
    Assert-Equal $s1.Engine 'claude' 'Should still pick claude at 96%'
    Assert-Equal $s1.ModelHint 'lighter' 'Should set ModelHint=lighter at 95-98%'

    $capsFull = @(
        (New-CapEntry -HostName 'old-pc' `
            -Claude @{ state = 'OK'; fiveHourPct = 99; weekPct = 40 } `
            -Agy @{ state = 'OK'; fiveHourPct = 10; weekPct = 10 })
    )
    $s2 = Select-AgentTarget -Capabilities $capsFull
    Assert-Equal $s2.Engine 'agy' 'Should exclude claude at >=99% 5h'

    $capsWeekFull = @(
        (New-CapEntry -HostName 'old-pc' `
            -Claude @{ state = 'OK'; fiveHourPct = 10; weekPct = 99 } `
            -Agy @{ state = 'OK'; fiveHourPct = 10; weekPct = 10 })
    )
    $s3 = Select-AgentTarget -Capabilities $capsWeekFull
    Assert-Equal $s3.Engine 'agy' 'Should exclude claude at >=99% week'
}

Invoke-TestCase -Name 'Select-AgentTarget prefers LAN over Tailscale then lower usage and respects PreferredHost' -Body {
    $caps = @(
        (New-CapEntry -HostName 'old-pc' -Transport 'tailscale' -Claude @{ state = 'OK'; fiveHourPct = 10; weekPct = 10 }),
        (New-CapEntry -HostName 'new-pc' -Transport 'lan' -Claude @{ state = 'OK'; fiveHourPct = 50; weekPct = 50 })
    )
    $s1 = Select-AgentTarget -Capabilities $caps
    Assert-Equal $s1.Host 'new-pc' 'Should prefer LAN over Tailscale'

    $s2 = Select-AgentTarget -Capabilities $caps -PreferredHost 'old-pc'
    Assert-Equal $s2.Host 'old-pc' 'Should respect PreferredHost'

    $capsTie = @(
        (New-CapEntry -HostName 'old-pc' -Transport 'lan' -Claude @{ state = 'OK'; fiveHourPct = 15; weekPct = 20 }),
        (New-CapEntry -HostName 'new-pc' -Transport 'lan' -Claude @{ state = 'OK'; fiveHourPct = 60; weekPct = 60 })
    )
    $s3 = Select-AgentTarget -Capabilities $capsTie
    Assert-Equal $s3.Host 'old-pc' 'Should prefer lower usage when transport ties'
}

Invoke-TestCase -Name 'Select-AgentTarget handles empty candidates gracefully' -Body {
    $s = Select-AgentTarget -Capabilities @()
    Assert-True (-not $s.Selected) 'Expected Selected=false'
    Assert-Equal $s.Reason 'no_eligible_candidate' 'Reason'
}

# --- 4. Build-AgentCommand ---
Invoke-TestCase -Name 'Build-AgentCommand Base64-encodes Japanese, quotes, $var, newlines safely' -Body {
    $jp = [string][char]0x65E5 + [string][char]0x672C + [string][char]0x8A9E
    $prompt = "Test $jp 'single' `"double`" `$HOME`nline2"
    $cmd = Build-AgentCommand -Engine 'claude' -Prompt $prompt -Cwd 'C:\temp\my dir'

    # Ensure generated command parses with zero PowerShell syntax errors
    $tokens = $null
    $parseErrors = $null
    [void][System.Management.Automation.Language.Parser]::ParseInput($cmd, [ref]$tokens, [ref]$parseErrors)
    Assert-Equal $parseErrors.Count 0 'Generated script must have zero syntax errors'

    # Ensure prompt round-trips identically through Base64
    Assert-True ($cmd -match "FromBase64String\('([A-Za-z0-9+/=]+)'\)") 'Base64 prompt expression missing'
    $decoded = [System.Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($Matches[1]))
    Assert-Equal $decoded $prompt 'Decoded prompt must match original verbatim'

    # Read-only claude flags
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

# --- 5. pc.ps1 help ---
Invoke-TestCase -Name 'pc.ps1 help exits 0 and prints subcommands' -Body {
    $outLines = & powershell -NoProfile -ExecutionPolicy Bypass -File $script:PcScript help 2>&1
    $exit = $LASTEXITCODE
    Assert-Equal $exit 0 'pc.ps1 help exit code'
    $text = ($outLines -join "`n")
    foreach ($sub in @('status', 'sh', 'ps', 'push', 'pull', 'agent', 'runs', 'wait', 'logs', 'quota', 'gui', 'doctor', 'wake')) {
        Assert-True ($text -match "\b$sub\b") "Help output missing subcommand: $sub"
    }
}

# --- 6. Mixed Windows + Linux fleet ---
Invoke-TestCase -Name 'Get-NormalizedHosts normalizes Linux host and Windows host defaults' -Body {
    $mixed = [PSCustomObject]@{
        'new-pc' = [PSCustomObject]@{
            hostname      = 'HUB-PC'
            user          = 'alice'
            lan           = '192.0.2.10'
            tailscaleHost = 'hub-pc'
        }
        'mint-box' = [PSCustomObject]@{
            hostname      = 'MINT-XFCE'
            user          = 'alice'
            lan           = '192.0.2.12'
            tailscaleHost = 'mint-xfce'
            platform      = 'Linux'
        }
    }
    $norm = @(Get-NormalizedHosts -Hosts $mixed)
    $win = $norm | Where-Object { $_.Name -eq 'new-pc' } | Select-Object -First 1
    $lin = $norm | Where-Object { $_.Name -eq 'mint-box' } | Select-Object -First 1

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
        (New-CapEntry -HostName 'new-pc' -Transport 'lan' -Claude @{ state = 'OK'; fiveHourPct = 99; weekPct = 50 } -Agy @{ state = 'OK'; fiveHourPct = 15; weekPct = 20 }),
        (New-CapEntry -HostName 'old-pc' -Transport 'tailscale' -Claude @{ state = 'OK'; fiveHourPct = 20; weekPct = 30 }),
        (New-CapEntry -HostName 'mint-box' -Transport 'lan' -Claude @{ state = 'OK'; fiveHourPct = 10; weekPct = 15 } -Cursor @{ state = 'OK'; fiveHourPct = $null; weekPct = $null })
    )
    $s1 = Select-AgentTarget -Capabilities $caps
    Assert-True $s1.Selected 'Expected selection in 3-node fleet'
    Assert-Equal $s1.Host 'mint-box' 'Expected Linux LAN host with available claude'
    Assert-Equal $s1.Engine 'claude' 'Expected claude engine'

    $s2 = Select-AgentTarget -Capabilities $caps -PreferredHost 'old-pc'
    Assert-Equal $s2.Host 'old-pc' 'Expected PreferredHost old-pc'

    $capsLighter = @(
        (New-CapEntry -HostName 'new-pc' -Transport 'lan' -Claude @{ state = 'OFFLINE'; fiveHourPct = $null; weekPct = $null }),
        (New-CapEntry -HostName 'old-pc' -Transport 'lan' -Claude @{ state = 'NOT_LOGGED_IN'; fiveHourPct = $null; weekPct = $null }),
        (New-CapEntry -HostName 'mint-box' -Transport 'lan' -Claude @{ state = 'OK'; fiveHourPct = 96; weekPct = 40 })
    )
    $s3 = Select-AgentTarget -Capabilities $capsLighter
    Assert-Equal $s3.Host 'mint-box' 'Expected mint-box selected'
    Assert-Equal $s3.ModelHint 'lighter' 'Expected lighter model hint at 96%'
}

Invoke-TestCase -Name 'pc.ps1 help exits 0 and mentions ide' -Body {
    $outLines = & powershell -NoProfile -ExecutionPolicy Bypass -File $script:PcScript help 2>&1
    $exit = $LASTEXITCODE
    Assert-Equal $exit 0 'pc.ps1 help exit code'
    $text = ($outLines -join "`n")
    Assert-True ($text -match '\bide\b') 'Help output missing ide subcommand'
}

# --- 7. RustDesk permanent password (gui-pw) ---
Invoke-TestCase -Name 'pc.ps1 help exits 0 and mentions gui-pw subcommand' -Body {
    $outLines = & powershell -NoProfile -ExecutionPolicy Bypass -File $script:PcScript help 2>&1
    $exit = $LASTEXITCODE
    Assert-Equal $exit 0 'pc.ps1 help exit code'
    $text = ($outLines -join "`n")
    Assert-True ($text -match '\bgui-pw\b') 'Help output missing gui-pw subcommand'
    Assert-True ($text.Contains('-NoAutoProvision')) 'Help output missing -NoAutoProvision option'
}

Invoke-TestCase -Name 'pc.ps1 gui-pw list exits 0 and lists hosts without exposing passwords' -Body {
    $realHostsPath = Join-Path (Join-Path $script:BridgeRoot 'config') 'hosts.json'
    if (-not (Test-Path -LiteralPath $realHostsPath)) {
        Write-Output "  [INFO] config/hosts.json not present; skipping gui-pw list host check"
        return
    }
    $hostsObj = Get-BridgeHosts
    $norm = @(Get-NormalizedHosts -Hosts $hostsObj)

    $outLines = & powershell -NoProfile -ExecutionPolicy Bypass -File $script:PcScript gui-pw list 2>&1
    $exit = $LASTEXITCODE
    Assert-Equal $exit 0 'pc.ps1 gui-pw list exit code'
    $text = ($outLines -join "`n")

    Assert-True ($text -match '\bHOST\b' -and $text -match '\bPLATFORM\b' -and $text -match '\bSTATUS\b' -and $text -match '\bUPDATED_AT\b') 'gui-pw list header missing'
    foreach ($entry in $norm) {
        Assert-True ($text.Contains($entry.Name)) "gui-pw list output missing host: $($entry.Name)"
    }

    # Ensure no stored plaintext password is ever printed by gui-pw list
    $storePath = Join-Path (Join-Path $script:BridgeRoot 'state') 'rustdesk-passwords.json'
    if (Test-Path -LiteralPath $storePath) {
        $rawStore = [System.IO.File]::ReadAllText($storePath, (New-Object System.Text.UTF8Encoding($false)))
        if (-not [string]::IsNullOrWhiteSpace($rawStore)) {
            $parsed = $rawStore | ConvertFrom-Json
            if ($null -ne $parsed -and $null -ne $parsed.PSObject.Properties['passwords'] -and $null -ne $parsed.passwords) {
                foreach ($p in $parsed.passwords.PSObject.Properties) {
                    $pw = ''
                    if ($null -ne $p.Value -and $null -ne $p.Value.PSObject.Properties['password']) {
                        $pw = [string]$p.Value.password
                    }
                    if (-not [string]::IsNullOrWhiteSpace($pw)) {
                        Assert-True (-not $text.Contains($pw)) "gui-pw list must not expose stored password for $($p.Name)"
                    }
                }
            }
        }
    }
}

function Import-PcPs1Function {
    param(
        [Parameter(Mandatory = $true)]
        [string]$FunctionName
    )
    $tokens = $null
    $parseErrors = $null
    $ast = [System.Management.Automation.Language.Parser]::ParseFile($script:PcScript, [ref]$tokens, [ref]$parseErrors)
    Assert-Equal $parseErrors.Count 0 'pc.ps1 should parse with zero syntax errors'
    $fnAst = $ast.Find({
        param($node)
        ($node -is [System.Management.Automation.Language.FunctionDefinitionAst]) -and ($node.Name -eq $FunctionName)
    }, $true)
    Assert-True ($null -ne $fnAst) "Function '$FunctionName' not found in pc.ps1"
    return $fnAst.Extent.Text
}

Invoke-TestCase -Name 'New-RustDeskRandomPassword generates 24-char alphanumeric password' -Body {
    $fnDef = Import-PcPs1Function -FunctionName 'New-RustDeskRandomPassword'
    Invoke-Expression $fnDef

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
    $fnDef = Import-PcPs1Function -FunctionName 'Test-ValidRustDeskPassword'
    Invoke-Expression $fnDef

    # Valid inputs (12 to 64 ASCII alphanumeric)
    Assert-True (Test-ValidRustDeskPassword -Password 'Abcd1234Efgh') '12-char alphanumeric should be accepted'
    Assert-True (Test-ValidRustDeskPassword -Password 'AbCdEfGh12345678IjKlMnOp') '24-char alphanumeric should be accepted'
    Assert-True (Test-ValidRustDeskPassword -Password ('A' * 64)) '64-char alphanumeric should be accepted'

    # Invalid inputs (empty, too short, too long, symbols/spaces)
    Assert-True (-not (Test-ValidRustDeskPassword -Password '')) 'Empty string should be rejected'
    Assert-True (-not (Test-ValidRustDeskPassword -Password 'Abcd1234Efg')) '11-char password should be rejected'
    Assert-True (-not (Test-ValidRustDeskPassword -Password ('A' * 65))) '65-char password should be rejected'
    Assert-True (-not (Test-ValidRustDeskPassword -Password 'Abcd1234!@#$')) 'Password with symbols should be rejected'
    Assert-True (-not (Test-ValidRustDeskPassword -Password 'Abcd-1234-Efgh')) 'Password with hyphens should be rejected'
    Assert-True (-not (Test-ValidRustDeskPassword -Password 'Abcd 1234 Efgh')) 'Password with spaces should be rejected'
}

Invoke-TestCase -Name 'pc.ps1 gui-pw show <unregistered-host> exits non-zero with error' -Body {
    $prevEap = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try {
        $outLines = & powershell -NoProfile -ExecutionPolicy Bypass -File $script:PcScript gui-pw show no-such-unregistered-host-xyz 2>&1
        $exit = $LASTEXITCODE
    }
    finally {
        $ErrorActionPreference = $prevEap
    }
    Assert-True ($exit -ne 0) 'Unregistered host should exit non-zero'
    $text = (($outLines | ForEach-Object { $_.ToString() }) -join "`n")
    Assert-True (-not [string]::IsNullOrWhiteSpace($text)) 'Error output should not be empty'
    Assert-True ($text -match '(?i)(unknown|not found|no stored|no-such-unregistered-host-xyz)') "Unexpected error message: $text"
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
