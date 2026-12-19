param(
    [switch]$InstallTask,
    [switch]$Once,
    [int]$PollSec = 2,
    # Default job time limit; a job JSON may override it with jobTimeoutSec (pc agent -UseRunner -TimeoutSec).
    [int]$JobTimeoutSec = 3600,
    # runner\done housekeeping: drop results older than this many days, and keep at most this many runs.
    [int]$DoneRetentionDays = 7,
    [int]$DoneMaxRuns = 200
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

function Stop-ProcessTree {
    param([System.Diagnostics.Process]$Process)
    try {
        if ($Process.HasExited) { return }
        $null = & taskkill.exe /PID $Process.Id /T /F 2>&1
    }
    catch {}
    try { if (-not $Process.HasExited) { $Process.Kill() } } catch {}
    try { [void]$Process.WaitForExit(5000) } catch {}
}

function Clear-RunnerDone {
    # Deletes runner\done files older than DoneRetentionDays, then trims to the newest DoneMaxRuns runs.
    param(
        [string]$DoneDir = $script:DoneDir,
        [int]$RetentionDays = $DoneRetentionDays,
        [int]$MaxRuns = $DoneMaxRuns
    )
    if (-not (Test-Path -LiteralPath $DoneDir)) { return 0 }
    $removed = 0
    $files = @(Get-ChildItem -LiteralPath $DoneDir -File -ErrorAction SilentlyContinue)
    $cutoff = (Get-Date).AddDays(-1 * [Math]::Max(0, $RetentionDays))
    $groups = @{}
    foreach ($f in $files) {
        $id = ($f.Name -split '\.', 2)[0]
        if (-not $groups.ContainsKey($id)) { $groups[$id] = New-Object System.Collections.Generic.List[System.IO.FileInfo] }
        $groups[$id].Add($f)
    }
    $runs = @()
    foreach ($id in $groups.Keys) {
        $latest = ($groups[$id] | Measure-Object -Property LastWriteTime -Maximum).Maximum
        $runs += [PSCustomObject]@{ Id = $id; Latest = $latest; Files = $groups[$id] }
    }
    $runs = @($runs | Sort-Object -Property Latest -Descending)
    for ($i = 0; $i -lt $runs.Count; $i++) {
        $run = $runs[$i]
        if ($run.Latest -lt $cutoff -or ($MaxRuns -gt 0 -and $i -ge $MaxRuns)) {
            foreach ($f in $run.Files) {
                try { Remove-Item -LiteralPath $f.FullName -Force -ErrorAction Stop; $removed++ } catch {}
            }
        }
    }
    return $removed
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

        $timeoutSec = $JobTimeoutSec
        if ($null -ne $job.PSObject.Properties['jobTimeoutSec']) {
            $jt = 0
            if ([int]::TryParse([string]$job.jobTimeoutSec, [ref]$jt) -and $jt -gt 0) { $timeoutSec = $jt }
        }

        # The prompt is fed on stdin (UTF-8, no BOM) so it never hits the command-line length limit.
        $agentScript = Build-AgentCommand -Engine $engine -Prompt $prompt -Cwd $cwd -AllowWrite:$allowWrite -ModelHint $modelHint -PromptFromStdin
        $promptBytes = (New-Object System.Text.UTF8Encoding($false)).GetBytes($prompt)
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
            try {
                $proc.StandardInput.BaseStream.Write($promptBytes, 0, $promptBytes.Length)
                $proc.StandardInput.BaseStream.Flush()
            }
            catch {}
            finally {
                try { $proc.StandardInput.Close() } catch {}
            }
            if ($proc.WaitForExit($timeoutSec * 1000)) {
                $proc.WaitForExit()
                $stdoutText = $outTask.GetAwaiter().GetResult()
                $stderrText = $errTask.GetAwaiter().GetResult()
                $exitCode = $proc.ExitCode
            }
            else {
                Stop-ProcessTree -Process $proc
                # Grandchildren may still hold the pipes briefly; do not block forever on them.
                if ($outTask.Wait(5000)) { $stdoutText = $outTask.Result }
                if ($errTask.Wait(5000)) { $stderrText = $errTask.Result }
                $stderrText = ([string]$stderrText).TrimEnd() + "`nrunner: job timed out after ${timeoutSec}s and was killed`n"
                $exitCode = 124
            }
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

Write-Output "agent-runner started (queue=$($script:QueueDir), poll=${PollSec}s, once=$Once, jobTimeout=${JobTimeoutSec}s, doneRetention=${DoneRetentionDays}d/${DoneMaxRuns} runs)"

$lastCleanup = [datetime]::MinValue
do {
    if (((Get-Date) - $lastCleanup).TotalMinutes -ge 10) {
        try {
            $n = Clear-RunnerDone
            if ($n -gt 0) { Write-Output "runner: removed $n old file(s) from $($script:DoneDir)" }
        }
        catch { Write-Warning "Runner done cleanup error: $($_.Exception.Message)" }
        $lastCleanup = Get-Date
    }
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
