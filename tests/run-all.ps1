Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

# Runs every test suite in Windows PowerShell 5.1 and prints one combined summary.
#   powershell -NoProfile -ExecutionPolicy Bypass -File tests\run-all.ps1
# Exit code: 0 when every suite passed, 1 otherwise.
# The suites build their own temporary roots from fixtures; config/hosts.json, state/ and ~/.ssh are not used.

# When this is started from PowerShell 7 (or a shell that inherited its PSModulePath), PSModulePath lists PS7 module
# folders first and Windows PowerShell 5.1 autoloads PS7 modules from them (Get-FileHash then fails to load). Keep
# only the entries that are safe for 5.1; the child processes inherit the cleaned value.
$env:PSModulePath = (@($env:PSModulePath -split ';' | Where-Object {
            -not [string]::IsNullOrWhiteSpace($_) -and $_ -notmatch '\\PowerShell\\(7[^\\]*\\)?Modules\\?$' -and $_ -notmatch '(?i)\\microsoft\.powershell_[^\\]*\\Modules\\?$'
        }) -join ';')

$repoRoot = Split-Path -Parent $PSScriptRoot
$suites = @(
    @{ Name = 'pc.Tests.ps1'; Pattern = '^Summary: Passed=(\d+) Failed=(\d+)' },
    @{ Name = 'dashboard.Tests.ps1'; Pattern = '^Summary: (\d+) passed, (\d+) failed' }
)

$totalPassed = 0
$totalFailed = 0
$results = @()

foreach ($s in $suites) {
    $path = Join-Path $PSScriptRoot $s.Name
    Write-Output "=== $($s.Name) ==="
    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    $lines = @(& powershell.exe -NoProfile -ExecutionPolicy Bypass -File $path 2>&1 | ForEach-Object { [string]$_ })
    $code = $LASTEXITCODE
    $sw.Stop()
    $lines | ForEach-Object { Write-Output $_ }
    $passed = 0
    $failed = 0
    $found = $false
    foreach ($ln in $lines) {
        $m = [regex]::Match($ln, $s.Pattern)
        if ($m.Success) {
            $passed = [int]$m.Groups[1].Value
            $failed = [int]$m.Groups[2].Value
            $found = $true
        }
    }
    if (-not $found) {
        # A suite that crashed before its summary counts as one failure.
        $failed = [Math]::Max($failed, 1)
    }
    if ($code -ne 0 -and $failed -eq 0) { $failed = 1 }
    $totalPassed += $passed
    $totalFailed += $failed
    $results += [PSCustomObject]@{ Suite = $s.Name; Passed = $passed; Failed = $failed; ExitCode = $code; Seconds = [Math]::Round($sw.Elapsed.TotalSeconds, 1) }
}

# Shell syntax check of the shipped bash scripts, when bash is available.
$bash = Get-Command bash.exe -ErrorAction SilentlyContinue
if ($null -ne $bash) {
    foreach ($sh in @('pc.sh', 'setup/install-bridge.sh')) {
        $shPath = Join-Path $repoRoot $sh
        if (-not (Test-Path -LiteralPath $shPath)) { continue }
        Push-Location $repoRoot
        try {
            $out = & $bash.Source -n $sh 2>&1
            $code = $LASTEXITCODE
        }
        finally {
            Pop-Location
        }
        if ($code -eq 0) {
            $totalPassed++
            Write-Output "[PASS] bash -n $sh"
            $results += [PSCustomObject]@{ Suite = "bash -n $sh"; Passed = 1; Failed = 0; ExitCode = 0; Seconds = 0 }
        }
        else {
            $totalFailed++
            Write-Output "[FAIL] bash -n $sh - $out"
            $results += [PSCustomObject]@{ Suite = "bash -n $sh"; Passed = 0; Failed = 1; ExitCode = $code; Seconds = 0 }
        }
    }
}
else {
    Write-Output '[INFO] bash not found; skipping bash -n checks'
}

Write-Output ''
Write-Output '=== run-all summary ==='
$results | Format-Table -AutoSize | Out-String -Width 200 | Write-Output
Write-Output ("Total: Passed={0} Failed={1}" -f $totalPassed, $totalFailed)
if ($totalFailed -gt 0) { exit 1 }
exit 0
