Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

$BridgeRoot = Split-Path -Parent $PSScriptRoot
$DashboardDir = Join-Path $BridgeRoot "dashboard"
$TargetCmd = Join-Path $DashboardDir "start-dashboard.cmd"
$DesktopDir = [Environment]::GetFolderPath("Desktop")
if ([string]::IsNullOrWhiteSpace($DesktopDir)) {
    $DesktopDir = Join-Path $env:USERPROFILE "Desktop"
}
# MIGRATION(shortcut-names): remove desktop shortcuts created under the pre-MeshDeck names.
foreach ($legacyName in @("TwoPC Bridge Dashboard.lnk", "PC Bridge Dashboard.lnk")) {
    $LegacyShortcutPath = Join-Path $DesktopDir $legacyName
    if (Test-Path -LiteralPath $LegacyShortcutPath) {
        Remove-Item -LiteralPath $LegacyShortcutPath -Force
        Write-Output "Removed legacy shortcut: $LegacyShortcutPath"
    }
}

$ShortcutPath = Join-Path $DesktopDir "MeshDeck Dashboard.lnk"

$wsh = New-Object -ComObject WScript.Shell
$shortcut = $wsh.CreateShortcut($ShortcutPath)
$shortcut.TargetPath = $TargetCmd
$shortcut.WorkingDirectory = $DashboardDir
$shortcut.WindowStyle = 7
$shortcut.Description = "Start and open MeshDeck Dashboard (http://localhost:8766/)"
$shortcut.IconLocation = "$env:SystemRoot\System32\shell32.dll,13"
$shortcut.Save()

if (Test-Path -LiteralPath $ShortcutPath -PathType Leaf) {
    Write-Output "Created shortcut: $ShortcutPath"
} else {
    Write-Error "Failed to verify shortcut at: $ShortcutPath"
    exit 1
}
