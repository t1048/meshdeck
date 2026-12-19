param(
    [int]$Port = 8765,
    [string]$InterfaceAlias = "Wi-Fi",
    [switch]$SetPrivate
)

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

$isAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
if (-not $isAdmin) {
    Write-Host "ERROR: Please run this script in an Administrator PowerShell window." -ForegroundColor Red
    exit 1
}

$profile = Get-NetConnectionProfile -InterfaceAlias $InterfaceAlias -ErrorAction SilentlyContinue
if ($profile) {
    Write-Host "Current network profile on '$InterfaceAlias': $($profile.Name) ($($profile.NetworkCategory))"
    if ($SetPrivate -and $profile.NetworkCategory -ne "Private") {
        Set-NetConnectionProfile -InterfaceAlias $InterfaceAlias -NetworkCategory Private
        Write-Host "Changed '$InterfaceAlias' to Private." -ForegroundColor Green
    }
}

$ruleName = "Antigravity-LAN-Handoff-$Port"
$existing = Get-NetFirewallRule -DisplayName $ruleName -ErrorAction SilentlyContinue
if ($existing) {
    Remove-NetFirewallRule -DisplayName $ruleName
}

$fwProfile = if ($SetPrivate) { "Private" } else { "Private,Public" }
New-NetFirewallRule `
    -DisplayName $ruleName `
    -Description "Temporary LAN-only inbound rule for PCsetup Antigravity handoff hub (TCP $Port)." `
    -Direction Inbound `
    -Action Allow `
    -Protocol TCP `
    -LocalPort $Port `
    -RemoteAddress LocalSubnet `
    -Profile $fwProfile | Out-Null

Write-Host "Firewall rule '$ruleName' created (TCP $Port, RemoteAddress=LocalSubnet, Profile=$fwProfile)." -ForegroundColor Green
Write-Host ""
Write-Host "When handover is finished, remove this rule with:"
Write-Host "  Remove-NetFirewallRule -DisplayName '$ruleName'"
