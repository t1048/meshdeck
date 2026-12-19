Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

$Port = 8766
$HealthUrl = "http://127.0.0.1:$Port/api/health"
$ServerScript = Join-Path $PSScriptRoot "server.ps1"
$TokenFile = Join-Path $PSScriptRoot "token.txt"

function Test-DashboardHealth {
    try {
        $resp = Invoke-WebRequest -Uri $HealthUrl -UseBasicParsing -TimeoutSec 2 -ErrorAction Stop
        if ($resp.StatusCode -eq 200) {
            return $true
        }
    } catch { }
    return $false
}

if (-not (Test-DashboardHealth)) {
    $argsList = @(
        "-NoProfile",
        "-ExecutionPolicy", "Bypass",
        "-File", "`"$ServerScript`"",
        "-Port", "$Port"
    )
    Start-Process -FilePath "powershell.exe" -ArgumentList $argsList -WindowStyle Hidden -WorkingDirectory $PSScriptRoot | Out-Null

    $deadline = (Get-Date).AddSeconds(6)
    while ((Get-Date) -lt $deadline) {
        Start-Sleep -Milliseconds 300
        if (Test-DashboardHealth) {
            break
        }
    }
}

$url = "http://127.0.0.1:$Port/"
if (Test-Path -LiteralPath $TokenFile -PathType Leaf) {
    $tok = ([System.IO.File]::ReadAllText($TokenFile, [System.Text.Encoding]::UTF8)).Trim()
    if (-not [string]::IsNullOrWhiteSpace($tok)) {
        $url = "http://127.0.0.1:$Port/?token=" + [System.Uri]::EscapeDataString($tok)
    }
}

Start-Process -FilePath $url | Out-Null
