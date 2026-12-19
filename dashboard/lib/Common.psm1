# MeshDeck dashboard: shared helpers used by server.ps1 and the dashboard/lib modules.
# Stateless (no paths or loggers); every input comes in through parameters.
Set-StrictMode -Version Latest

$script:Utf8NoBom = New-Object System.Text.UTF8Encoding($false)

function Get-Utf8NoBomEncoding {
    return $script:Utf8NoBom
}

function Get-PropVal {
    param(
        $Obj,
        [string]$Name,
        $Default = $null
    )
    if ($null -eq $Obj) { return $Default }
    if ($Obj -is [System.Collections.IDictionary]) {
        if ($Obj.Contains($Name) -and $null -ne $Obj[$Name]) { return $Obj[$Name] }
        return $Default
    }
    $prop = $Obj.PSObject.Properties[$Name]
    if ($null -ne $prop -and $null -ne $prop.Value) {
        return $prop.Value
    }
    return $Default
}

function Save-TextFileAtomic {
    # Spec 3.1 (m-10): write to a temp file in the same folder, then [IO.File]::Replace (existing) or [IO.File]::Move (new).
    # Full atomicity across a power loss is not guaranteed.
    param(
        [Parameter(Mandatory = $true)][string]$Path,
        [Parameter(Mandatory = $true)][string]$Text,
        [string]$TempPrefix = ".tmp-"
    )
    $dir = Split-Path -Parent $Path
    if (-not (Test-Path -LiteralPath $dir -PathType Container)) {
        New-Item -ItemType Directory -Path $dir -Force | Out-Null
    }
    $tmpPath = Join-Path $dir ($TempPrefix + [guid]::NewGuid().ToString("N") + ".tmp")
    try {
        [System.IO.File]::WriteAllText($tmpPath, $Text, $script:Utf8NoBom)
        if ([System.IO.File]::Exists($Path)) {
            # [NullString]::Value: a plain $null would be passed to .NET as "" and fail (no backup file wanted).
            [System.IO.File]::Replace($tmpPath, $Path, [NullString]::Value)
        } else {
            [System.IO.File]::Move($tmpPath, $Path)
        }
    } catch {
        if ([System.IO.File]::Exists($tmpPath)) {
            Remove-Item -LiteralPath $tmpPath -Force -ErrorAction SilentlyContinue
        }
        throw
    }
}

function Test-TokenEqual {
    # Constant-time string comparison (UTF-8 bytes).
    param([string]$Candidate, [string]$Expected)
    if ([string]::IsNullOrEmpty($Candidate) -or [string]::IsNullOrEmpty($Expected)) { return $false }
    $cBytes = $script:Utf8NoBom.GetBytes($Candidate)
    $eBytes = $script:Utf8NoBom.GetBytes($Expected)
    if ($cBytes.Length -ne $eBytes.Length) { return $false }
    $diff = 0
    for ($i = 0; $i -lt $cBytes.Length; $i++) {
        $diff = $diff -bor ($cBytes[$i] -bxor $eBytes[$i])
    }
    return ($diff -eq 0)
}

function Get-FileSha256Hex {
    param([string]$Path)
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { return "" }
    $sha = [System.Security.Cryptography.SHA256]::Create()
    $fs = [System.IO.File]::Open($Path, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]::Read)
    try {
        $hashBytes = $sha.ComputeHash($fs)
        return (($hashBytes | ForEach-Object { $_.ToString("x2") }) -join "")
    } finally {
        $fs.Dispose()
        $sha.Dispose()
    }
}

function Get-BytesSha256Hex {
    param([byte[]]$Bytes)
    if ($null -eq $Bytes) { $Bytes = [byte[]]@() }
    $sha = [System.Security.Cryptography.SHA256]::Create()
    try {
        $hashBytes = $sha.ComputeHash($Bytes)
        return (($hashBytes | ForEach-Object { $_.ToString("x2") }) -join "")
    } finally {
        $sha.Dispose()
    }
}

function ConvertTo-UtcDateTimeOffset {
    # Spec 3.2 (m-11): pwsh 7 turns ISO strings into DateTime, Windows PowerShell 5.1 keeps strings. Normalize both to UTC.
    param($Value)
    if ($null -eq $Value) { return $null }
    try {
        if ($Value -is [DateTimeOffset]) { return $Value.ToUniversalTime() }
        if ($Value -is [DateTime]) { return ([DateTimeOffset]::new($Value.ToUniversalTime())) }
        $s = ([string]$Value).Trim()
        if ([string]::IsNullOrWhiteSpace($s)) { return $null }
        return ([DateTimeOffset]::Parse($s, [System.Globalization.CultureInfo]::InvariantCulture)).ToUniversalTime()
    } catch {
        return $null
    }
}

function Format-UtcStamp {
    param([DateTimeOffset]$Value)
    return $Value.ToUniversalTime().ToString("yyyy-MM-ddTHH:mm:ssZ", [System.Globalization.CultureInfo]::InvariantCulture)
}

Export-ModuleMember -Function @(
    'Get-Utf8NoBomEncoding',
    'Get-PropVal',
    'Save-TextFileAtomic',
    'Test-TokenEqual',
    'Get-FileSha256Hex',
    'Get-BytesSha256Hex',
    'ConvertTo-UtcDateTimeOffset',
    'Format-UtcStamp'
)
