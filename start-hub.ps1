param(
    [int]$Port = 8765
)

$serverScript = Join-Path $PSScriptRoot "hub\server.ps1"
if (-not (Test-Path -LiteralPath $serverScript)) {
    throw "Server script not found: $serverScript"
}

& $serverScript -Port $Port -RootDir $PSScriptRoot
