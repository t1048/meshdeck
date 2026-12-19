Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

$Port = 8766
$HealthUrl = "http://127.0.0.1:$Port/api/health"
$ServerScript = Join-Path $PSScriptRoot "server.ps1"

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

# Spec 4.3 (m-4): open the plain loopback URL. The UI fetches the token from /api/status on loopback,
# so no ?token= is put in the address bar, history or logs.
$url = "http://127.0.0.1:$Port/"

Start-Process -FilePath $url | Out-Null
