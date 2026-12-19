param(
    [switch]$InstallTask,
    [switch]$Once,
    [int]$PollSec = 2
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$script:RunnerRoot = $PSScriptRoot
$script:QueueDir = Join-Path $script:RunnerRoot 'queue'
$script:DoneDir = Join-Path $script:RunnerRoot 'done'
$script:BridgeRoot = Split-Path -Parent $script:RunnerRoot
$script:ModulePath = Join-Path (Join-Path $script:BridgeRoot 'lib') 'Capability.psm1'

function Ensure-RunnerDirs {
    if (-not (Test-Path -LiteralPath $script:QueueDir)) {
        [void](New-Item -ItemType Directory -Path $script:QueueDir -Force)
    }
    if (-not (Test-Path -LiteralPath $script:DoneDir)) {
        [void](New-Item -ItemType Directory -Path $script:DoneDir -Force)
    }
}

function Write-Utf8NoBom {
    param(
        [string]$Path,
        [string]$Content
    )
    $enc = New-Object System.Text.UTF8Encoding($false)
    [System.IO.File]::WriteAllText($Path, $Content, $enc)
}

function Install-RunnerTask {
    $taskName = 'MeshDeck-AgentRunner'
    # MIGRATION(legacy-task-name): remove the pre-MeshDeck task (it points at the old runner path) before registering the new one.
    $legacyTaskName = 'TwoPC-Bridge-AgentRunner'
    $scriptPath = $PSCommandPath
    $psExe = 'powershell.exe'
    $pwsh = Get-Command -Name 'pwsh' -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($null -ne $pwsh) {
        $psExe = $pwsh.Source
    }
    $argStr = "-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File `"$scriptPath`" -PollSec $PollSec"
    $currentUser = $env:USERNAME
    if (-not [string]::IsNullOrWhiteSpace($env:USERDOMAIN)) {
        $currentUser = "$($env:USERDOMAIN)\$($env:USERNAME)"
    }

    try {
        $legacyTask = Get-ScheduledTask -TaskName $legacyTaskName -ErrorAction SilentlyContinue
        if ($null -ne $legacyTask) {
            Unregister-ScheduledTask -TaskName $legacyTaskName -Confirm:$false -ErrorAction Stop
            Write-Output "Removed legacy Scheduled Task '$legacyTaskName'."
        }
        $action = New-ScheduledTaskAction -Execute $psExe -Argument $argStr -WorkingDirectory $script:RunnerRoot
        $trigger = New-ScheduledTaskTrigger -AtLogOn -User $currentUser
        $settings = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -StartWhenAvailable -ExecutionTimeLimit ([TimeSpan]::Zero)
        $principal = New-ScheduledTaskPrincipal -UserId $currentUser -LogonType Interactive -RunLevel Limited
        Register-ScheduledTask -TaskName $taskName -Action $action -Trigger $trigger -Settings $settings -Principal $principal -Force | Out-Null
        Write-Output "Registered Scheduled Task '$taskName' for user '$currentUser' (interactive logon, limited privileges)."
        Write-Output "Start now with: Start-ScheduledTask -TaskName '$taskName'"
    }
    catch {
        Write-Warning "Failed to register Scheduled Task '$taskName': $($_.Exception.Message)"
        Write-Warning "If policy restricts task registration for standard users, re-run in an elevated PowerShell prompt or launch manually via Startup folder."
        exit 1
    }
}

function Invoke-RunnerJob {
    param(
        [System.IO.FileInfo]$JobFile
    )
    $runningPath = [System.IO.Path]::ChangeExtension($JobFile.FullName, '.running')
    try {
        Move-Item -LiteralPath $JobFile.FullName -Destination $runningPath -ErrorAction Stop
    }
    catch {
        # Another runner instance may have already claimed this job.
        return
    }

    $runId = [System.IO.Path]::GetFileNameWithoutExtension($JobFile.Name)
    if ($runId.EndsWith('.job', [System.StringComparison]::OrdinalIgnoreCase)) {
        $runId = $runId.Substring(0, $runId.Length - 4)
    }

    $startedAt = (Get-Date).ToUniversalTime().ToString('o')
    $stdoutText = ''
    $stderrText = ''
    $exitCode = 1

    try {
        $raw = [System.IO.File]::ReadAllText($runningPath, [System.Text.Encoding]::UTF8)
        $job = $raw | ConvertFrom-Json
        if ($null -ne $job.PSObject.Properties['runId'] -and -not [string]::IsNullOrWhiteSpace([string]$job.runId)) {
            $runId = [string]$job.runId
        }
        $engine = [string]$job.engine
        $prompt = [string]$job.prompt
        $cwd = ''
        if ($null -ne $job.PSObject.Properties['cwd']) { $cwd = [string]$job.cwd }
        $allowWrite = $false
        if ($null -ne $job.PSObject.Properties['allowWrite']) { $allowWrite = [bool]$job.allowWrite }
        $modelHint = 'default'
        if ($null -ne $job.PSObject.Properties['modelHint'] -and -not [string]::IsNullOrWhiteSpace([string]$job.modelHint)) {
            $modelHint = [string]$job.modelHint
        }

        $agentScript = Build-AgentCommand -Engine $engine -Prompt $prompt -Cwd $cwd -AllowWrite:$allowWrite -ModelHint $modelHint
        $agentB64 = [Convert]::ToBase64String([System.Text.Encoding]::Unicode.GetBytes($agentScript))

        $psExe = 'powershell.exe'
        $pwsh = Get-Command -Name 'pwsh' -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
        if ($null -ne $pwsh) {
            $psExe = $pwsh.Source
        }

        $psi = New-Object System.Diagnostics.ProcessStartInfo
        $psi.FileName = $psExe
        $psi.Arguments = "-NoProfile -NonInteractive -ExecutionPolicy Bypass -EncodedCommand $agentB64"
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
            $proc.WaitForExit()
            $stdoutText = $outTask.GetAwaiter().GetResult()
            $stderrText = $errTask.GetAwaiter().GetResult()
            $exitCode = $proc.ExitCode
        }
        finally {
            $proc.Dispose()
        }
    }
    catch {
        $stderrText = $_.Exception.Message
        $exitCode = 1
    }

    $finishedAt = (Get-Date).ToUniversalTime().ToString('o')
    $stdoutFile = Join-Path $script:DoneDir "$runId.stdout"
    $stderrFile = Join-Path $script:DoneDir "$runId.stderr"
    $resultFile = Join-Path $script:DoneDir "$runId.result.json"
    $doneJobFile = Join-Path $script:DoneDir "$runId.job.done.json"

    Write-Utf8NoBom -Path $stdoutFile -Content $stdoutText
    Write-Utf8NoBom -Path $stderrFile -Content $stderrText

    $resultObj = [PSCustomObject]@{
        runId      = $runId
        startedAt  = $startedAt
        finishedAt = $finishedAt
        exitCode   = $exitCode
        stdoutFile = "$runId.stdout"
        stderrFile = "$runId.stderr"
    }
    Write-Utf8NoBom -Path $resultFile -Content ($resultObj | ConvertTo-Json -Depth 4)

    try {
        Move-Item -LiteralPath $runningPath -Destination $doneJobFile -Force
    }
    catch {}
}

Ensure-RunnerDirs

if ($InstallTask) {
    Install-RunnerTask
    exit 0
}

Import-Module $script:ModulePath -Force -DisableNameChecking | Out-Null

if ($PollSec -lt 1) { $PollSec = 1 }

Write-Output "agent-runner started (queue=$($script:QueueDir), poll=${PollSec}s, once=$Once)"

do {
    try {
        $jobs = @(Get-ChildItem -LiteralPath $script:QueueDir -Filter '*.job.json' -File -ErrorAction SilentlyContinue | Sort-Object -Property Name)
        foreach ($jobFile in $jobs) {
            Invoke-RunnerJob -JobFile $jobFile
        }
    }
    catch {
        Write-Warning "Runner loop error: $($_.Exception.Message)"
    }
    if (-not $Once) {
        Start-Sleep -Seconds $PollSec
    }
} while (-not $Once)
