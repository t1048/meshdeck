# MeshDeck dashboard: setup package (spec 3.6) and bootstrap scripts (spec 3.4).
# Call Initialize-SetupPackage once (paths, port, logger) before using the other functions.
# Bootstrap templates are read from ../templates relative to this module ($PSScriptRoot), not from -BridgeRoot.
Set-StrictMode -Version Latest

Import-Module (Join-Path $PSScriptRoot 'Common.psm1') -DisableNameChecking

$script:TemplatesDir = Join-Path (Split-Path -Parent $PSScriptRoot) 'templates'
$script:Cfg = $null
$script:SetupLogger = $null

function Initialize-SetupPackage {
    param(
        [Parameter(Mandatory = $true)][string]$BridgeRoot,
        [Parameter(Mandatory = $true)][string]$OutgoingDir,
        [Parameter(Mandatory = $true)][string]$SetupZipFile,
        [Parameter(Mandatory = $true)][string]$HostsFile,
        [Parameter(Mandatory = $true)][string]$HubPubKeyFile,
        [Parameter(Mandatory = $true)][int]$Port,
        [Parameter(Mandatory = $true)][string]$HostIdPattern,
        [scriptblock]$Logger = $null
    )
    $script:Cfg = @{
        BridgeRoot = $BridgeRoot
        OutgoingDir = $OutgoingDir
        SetupZipFile = $SetupZipFile
        HostsFile = $HostsFile
        HubPubKeyFile = $HubPubKeyFile
        Port = $Port
        HostIdPattern = $HostIdPattern
    }
    $script:SetupLogger = $Logger
}

function Get-SetupCfg {
    if ($null -eq $script:Cfg) {
        throw "SetupPackage: Initialize-SetupPackage has not been called"
    }
    return $script:Cfg
}

function Write-SetupLog {
    param([string]$Message)
    if ($null -ne $script:SetupLogger) {
        try { & $script:SetupLogger $Message } catch { }
    }
}

function Get-SetupZipSkillDocs {
    # Spec 3.6: only the skill document(s) docs/*SKILL.md (case-insensitive, e.g. docs/agent-skill.md) go into the zip.
    $docsDir = Join-Path (Get-SetupCfg).BridgeRoot "docs"
    if (-not (Test-Path -LiteralPath $docsDir -PathType Container)) { return @() }
    return @(Get-ChildItem -LiteralPath $docsDir -File -Filter "*SKILL.md" -ErrorAction SilentlyContinue |
        Where-Object { $_.Name -like "*skill.md" })
}

function Test-SetupZipExcludedName {
    # Spec 3.6: never ship logs, git metadata or token files even if they sit inside an included folder.
    param([string]$Name)
    if ([string]::IsNullOrWhiteSpace($Name)) { return $true }
    if ($Name -like ".git*") { return $true }
    if ($Name -like "*.log") { return $true }
    if ($Name -like "*.tmp") { return $true }
    if ($Name -ieq "token.txt") { return $true }
    return $false
}

function Test-SetupZipStale {
    $cfg = Get-SetupCfg
    $setupZipFile = $cfg.SetupZipFile
    if (-not (Test-Path -LiteralPath $setupZipFile -PathType Leaf)) {
        return $true
    }
    try {
        $zipTime = (Get-Item -LiteralPath $setupZipFile -ErrorAction Stop).LastWriteTimeUtc
    } catch {
        return $true
    }
    foreach ($topFile in @("pc.cmd", "pc.ps1", "pc.sh")) {
        $full = Join-Path $cfg.BridgeRoot $topFile
        if (Test-Path -LiteralPath $full -PathType Leaf) {
            if ((Get-Item -LiteralPath $full).LastWriteTimeUtc -gt $zipTime) {
                return $true
            }
        }
    }
    # Spec 3.6: watch pc.*, lib/runner/setup, docs/*SKILL.md, config/hosts.json and the hub key (not tests/ or docs/ as a whole).
    foreach ($sub in @("setup", "lib", "runner")) {
        $subPath = Join-Path $cfg.BridgeRoot $sub
        if (-not (Test-Path -LiteralPath $subPath -PathType Container)) { continue }
        $files = @(Get-ChildItem -LiteralPath $subPath -File -Recurse -ErrorAction SilentlyContinue)
        foreach ($f in $files) {
            if ($f.LastWriteTimeUtc -gt $zipTime) {
                return $true
            }
        }
    }
    foreach ($f in @(Get-SetupZipSkillDocs)) {
        if ($f.LastWriteTimeUtc -gt $zipTime) { return $true }
    }
    if (Test-Path -LiteralPath $cfg.HostsFile -PathType Leaf) {
        if ((Get-Item -LiteralPath $cfg.HostsFile).LastWriteTimeUtc -gt $zipTime) {
            return $true
        }
    }
    if (Test-Path -LiteralPath $cfg.HubPubKeyFile -PathType Leaf) {
        if ((Get-Item -LiteralPath $cfg.HubPubKeyFile).LastWriteTimeUtc -gt $zipTime) {
            return $true
        }
    }
    return $false
}

function New-HubHostJsonText {
    # Spec 3.6: config/hub-host.json = the hub entry only, without MAC / engines. '' when the hub is not resolvable.
    # $HubResult is the Get-HubHost result (HubId / Hub) resolved against this server's hosts.json.
    param($HubResult)
    if ($null -eq $HubResult) { return "" }
    $hubId = [string](Get-PropVal -Obj $HubResult -Name "HubId" -Default "")
    $hub = Get-PropVal -Obj $HubResult -Name "Hub" -Default $null
    if ([string]::IsNullOrWhiteSpace($hubId) -or $null -eq $hub) { return "" }
    $sshPort = 22
    try { if ([int]$hub.SshPort -gt 0) { $sshPort = [int]$hub.SshPort } } catch { }
    $plat = ([string]$hub.Platform).Trim().ToLowerInvariant()
    if ([string]::IsNullOrWhiteSpace($plat)) { $plat = "windows" }
    $obj = [ordered]@{
        version = 1
        id = $hubId
        host = [ordered]@{
            hostname = [string]$hub.Hostname
            user = [string]$hub.User
            lan = [string]$hub.LanIp
            tailscale = [string]$hub.TailscaleHost
            tailscaleIp = [string]$hub.TailscaleIp
            sshPort = $sshPort
            platform = $plat
            role = "hub"
            dashboardPort = (Get-SetupCfg).Port
        }
    }
    return (ConvertTo-Json -InputObject $obj -Depth 6)
}

function Build-SetupZip {
    # Spec 3.6: state/dist/meshdeck-setup.zip, root-relative entries (no bridge/ prefix), temp file -> replace.
    param($HubResult = $null)
    $cfg = Get-SetupCfg
    $bridgeRoot = $cfg.BridgeRoot
    $outgoingDir = $cfg.OutgoingDir
    $setupZipFile = $cfg.SetupZipFile
    $utf8 = Get-Utf8NoBomEncoding
    Add-Type -AssemblyName System.IO.Compression
    Add-Type -AssemblyName System.IO.Compression.FileSystem
    if (-not (Test-Path -LiteralPath $outgoingDir)) {
        New-Item -ItemType Directory -Path $outgoingDir -Force | Out-Null
    }
    $tmpZip = Join-Path $outgoingDir (".meshdeck-setup-" + [guid]::NewGuid().ToString("N") + ".tmp")
    $fs = [System.IO.File]::Open($tmpZip, [System.IO.FileMode]::Create, [System.IO.FileAccess]::Write, [System.IO.FileShare]::None)
    $zip = New-Object System.IO.Compression.ZipArchive($fs, [System.IO.Compression.ZipArchiveMode]::Create, $false)
    $addedEntries = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::OrdinalIgnoreCase)
    $manifestFiles = New-Object System.Collections.Generic.List[object]
    $bridgeFull = [System.IO.Path]::GetFullPath($bridgeRoot)
    if (-not $bridgeFull.EndsWith("\")) { $bridgeFull += "\" }
    $hubIdForManifest = ""
    try {
        $addFile = {
            param([string]$FullPath, [string]$EntryName)
            if (-not (Test-Path -LiteralPath $FullPath -PathType Leaf)) { return }
            if (-not $addedEntries.Add($EntryName)) { return }
            [void][System.IO.Compression.ZipFileExtensions]::CreateEntryFromFile($zip, $FullPath, $EntryName)
            $manifestFiles.Add([ordered]@{ path = $EntryName; sha256 = (Get-FileSha256Hex -Path $FullPath) })
        }
        $addBytes = {
            param([byte[]]$Bytes, [string]$EntryName, [bool]$InManifest)
            if (-not $addedEntries.Add($EntryName)) { return }
            $entry = $zip.CreateEntry($EntryName)
            $es = $entry.Open()
            try { $es.Write($Bytes, 0, $Bytes.Length) } finally { $es.Dispose() }
            if ($InManifest) {
                $manifestFiles.Add([ordered]@{ path = $EntryName; sha256 = (Get-BytesSha256Hex -Bytes $Bytes) })
            }
        }

        foreach ($topFile in @("pc.cmd", "pc.ps1", "pc.sh")) {
            & $addFile (Join-Path $bridgeRoot $topFile) $topFile
        }
        foreach ($sub in @("lib", "runner", "setup")) {
            $subPath = Join-Path $bridgeRoot $sub
            if (-not (Test-Path -LiteralPath $subPath -PathType Container)) { continue }
            $files = @(Get-ChildItem -LiteralPath $subPath -File -Recurse -ErrorAction SilentlyContinue | Sort-Object -Property FullName)
            foreach ($f in $files) {
                if (Test-SetupZipExcludedName -Name $f.Name) { continue }
                $rel = $f.FullName.Substring($bridgeFull.Length).Replace('\', '/')
                if ($rel.Split('/') | Where-Object { $_ -like ".git*" }) { continue }
                & $addFile $f.FullName $rel
            }
        }
        foreach ($f in @(Get-SetupZipSkillDocs)) {
            & $addFile $f.FullName ("docs/" + $f.Name)
        }

        $hubHostText = New-HubHostJsonText -HubResult $HubResult
        if (-not [string]::IsNullOrWhiteSpace($hubHostText)) {
            & $addBytes ($utf8.GetBytes($hubHostText + "`n")) "config/hub-host.json" $true
            try { $hubIdForManifest = [string](($hubHostText | ConvertFrom-Json).id) } catch { }
        } else {
            Write-SetupLog "WARN: hub is not configured; setup zip is built without config/hub-host.json"
        }
        # Spec 2.5: the hub public key is distributed as hub.pub.
        & $addFile $cfg.HubPubKeyFile "hub.pub"

        $manifest = [ordered]@{
            version = 1
            builtAt = (Get-Date).ToUniversalTime().ToString("yyyy-MM-ddTHH:mm:ssZ")
            hubId = $hubIdForManifest
            files = @($manifestFiles.ToArray())
        }
        $manifestText = ConvertTo-Json -InputObject $manifest -Depth 6
        & $addBytes ($utf8.GetBytes($manifestText + "`n")) "MANIFEST.json" $false
    } catch {
        $zip.Dispose()
        $fs.Dispose()
        if (Test-Path -LiteralPath $tmpZip) {
            Remove-Item -LiteralPath $tmpZip -Force -ErrorAction SilentlyContinue
        }
        throw
    }
    $zip.Dispose()
    $fs.Dispose()
    try {
        if ([System.IO.File]::Exists($setupZipFile)) {
            [System.IO.File]::Replace($tmpZip, $setupZipFile, [NullString]::Value)
        } else {
            [System.IO.File]::Move($tmpZip, $setupZipFile)
        }
    } catch {
        Remove-Item -LiteralPath $tmpZip -Force -ErrorAction SilentlyContinue
        throw
    }
    Write-SetupLog "Built setup zip at $setupZipFile ($($manifestFiles.Count) files)"
}

function ConvertTo-PsSingleQuoted {
    param([string]$Value)
    return "'" + ([string]$Value).Replace("'", "''") + "'"
}

function Get-BootstrapTemplateText {
    # Reads dashboard/templates/<Name> and normalizes its line endings to $Newline (git may check it out with CRLF or LF).
    param(
        [Parameter(Mandatory = $true)][string]$Name,
        [Parameter(Mandatory = $true)][string]$Newline
    )
    $path = Join-Path $script:TemplatesDir $Name
    if (-not (Test-Path -LiteralPath $path -PathType Leaf)) {
        throw "Bootstrap template not found: $path"
    }
    $text = [System.IO.File]::ReadAllText($path, (Get-Utf8NoBomEncoding))
    $text = $text.Replace("`r`n", "`n").Replace("`r", "`n")
    if ($Newline -ne "`n") { $text = $text.Replace("`n", $Newline) }
    return $text
}

function Expand-BootstrapTemplate {
    # Single pass {{NAME}} substitution: a value is never re-scanned, and an unknown placeholder is an error.
    param(
        [Parameter(Mandatory = $true)][string]$Text,
        [Parameter(Mandatory = $true)][hashtable]$Values
    )
    $missing = New-Object System.Collections.Generic.List[string]
    $result = [regex]::Replace($Text, '\{\{([A-Z0-9_]+)\}\}', {
            param($m)
            $key = $m.Groups[1].Value
            if ($Values.ContainsKey($key)) { return [string]$Values[$key] }
            $missing.Add($key)
            return $m.Value
        })
    if ($missing.Count -gt 0) {
        throw ("Bootstrap template has unknown placeholder(s): " + (($missing | Select-Object -Unique) -join ", "))
    }
    return $result
}

function Get-SafeBootstrapHostId {
    param([string]$HostId)
    if (-not [string]::IsNullOrWhiteSpace($HostId) -and $HostId -match (Get-SetupCfg).HostIdPattern) { return $HostId }
    return ""
}

function New-WindowsBootstrapScript {
    # Spec 3.4 (M-6, M-7): token-bound bootstrap. All embedded values are validated before they get here.
    param(
        [Parameter(Mandatory = $true)][string]$ServerUrl,
        [Parameter(Mandatory = $true)][string]$EnrollToken,
        [Parameter(Mandatory = $true)][string]$ZipSha256,
        [Parameter(Mandatory = $true)][string]$HubFingerprint,
        [string]$HostId = ""
    )
    $values = @{
        SERVER_URL = (ConvertTo-PsSingleQuoted $ServerUrl.TrimEnd('/'))
        ENROLL_TOKEN = (ConvertTo-PsSingleQuoted $EnrollToken)
        ZIP_SHA256 = (ConvertTo-PsSingleQuoted $ZipSha256.ToLowerInvariant())
        HUB_FINGERPRINT = (ConvertTo-PsSingleQuoted $HubFingerprint)
        TARGET_HOST_ID = (ConvertTo-PsSingleQuoted (Get-SafeBootstrapHostId $HostId))
    }
    $text = Get-BootstrapTemplateText -Name "setup-windows.ps1.tmpl" -Newline "`r`n"
    return (Expand-BootstrapTemplate -Text $text -Values $values)
}

function New-LinuxBootstrapScript {
    # Spec 3.4 (M-6, M-7): token-bound bootstrap for `curl ... | bash` (confirmation is read from /dev/tty).
    # Values go inside single quotes in the template; they are validated (URL / token / hex / fingerprint / host id) by the caller.
    param(
        [Parameter(Mandatory = $true)][string]$ServerUrl,
        [Parameter(Mandatory = $true)][string]$EnrollToken,
        [Parameter(Mandatory = $true)][string]$ZipSha256,
        [Parameter(Mandatory = $true)][string]$HubFingerprint,
        [string]$HostId = ""
    )
    $values = @{
        SERVER_URL = $ServerUrl.TrimEnd('/')
        ENROLL_TOKEN = $EnrollToken
        ZIP_SHA256 = $ZipSha256.ToLowerInvariant()
        HUB_FINGERPRINT = $HubFingerprint
        TARGET_HOST_ID = (Get-SafeBootstrapHostId $HostId)
    }
    $text = Get-BootstrapTemplateText -Name "setup-linux.sh.tmpl" -Newline "`n"
    return ((Expand-BootstrapTemplate -Text $text -Values $values).Replace("`r", ""))
}

Export-ModuleMember -Function @(
    'Initialize-SetupPackage',
    'Get-SetupZipSkillDocs',
    'Test-SetupZipExcludedName',
    'Test-SetupZipStale',
    'New-HubHostJsonText',
    'Build-SetupZip',
    'ConvertTo-PsSingleQuoted',
    'New-WindowsBootstrapScript',
    'New-LinuxBootstrapScript'
)
