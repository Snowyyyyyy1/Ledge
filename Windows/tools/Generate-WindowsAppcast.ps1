#requires -Version 5.1

<#
.SYNOPSIS
    Produces/updates the WinSparkle appcast feed (windows-appcast.xml) for one
    release, signing the update package with the Sparkle-compatible Ed25519 key.

.DESCRIPTION
    WinSparkle reuses the Sparkle update format: an RSS 2.0 appcast with a
    sparkle namespace. Each item names a version, the platform
    (windows-x64 / windows-arm64), silent installer arguments for NSIS (/S), and
    an <enclosure> carrying the download URL plus the Ed25519 signature.

    The Ed25519 private key is COMPATIBLE with the macOS Sparkle key: the repo
    publishes macOS and Windows from the same key pair, so a single secret
    (SPARKLE_PRIVATE_ED_KEY) signs both. The public key is baked into LedgeNative
    at release time (LEDGE_UPDATE_EDDSA_PUB_KEY), so the running app verifies the
    signature of the update it downloads.

    The feed is merged, not overwritten: previously published items are retained
    and a re-publish of the same (version, platform) replaces just that item.
#>

[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)]
    [string]$UpdatePath,

    [Parameter(Mandatory = $true)]
    [string]$Version,

    [Parameter(Mandatory = $true)]
    [ValidateSet("x64", "ARM64")]
    [string]$Architecture,

    [Parameter(Mandatory = $true)]
    [string]$DownloadUrl,

    [Parameter(Mandatory = $true)]
    [string]$WinSparkleTool,

    [string]$PrivateKey,

    [string]$PrivateKeyFile,

    [string]$ReleaseNotesUrl,

    [string]$ExistingAppcastPath,

    [string]$OutputPath = "windows-appcast.xml",

    [string]$MinimumSystemVersion = "10.0"
)

Set-StrictMode -Version 2.0
$ErrorActionPreference = "Stop"

if ([string]::IsNullOrWhiteSpace($PrivateKey) -and [string]::IsNullOrWhiteSpace($PrivateKeyFile)) {
    throw "Provide -PrivateKey (Ed25519 PEM content, from a secret) or -PrivateKeyFile."
}
if ($Version -notmatch '^[0-9]+(\.[0-9]+){1,3}$') {
    throw "-Version must be a dotted numeric version."
}
if (-not (Test-Path -LiteralPath $UpdatePath -PathType Leaf)) {
    throw "Update package not found: $UpdatePath"
}
if (-not (Test-Path -LiteralPath $WinSparkleTool -PathType Leaf)) {
    throw "winsparkle-tool not found: $WinSparkleTool"
}
if ($DownloadUrl -notmatch '^https://') {
    throw "-DownloadUrl must be an HTTPS URL."
}

$osValue = switch ($Architecture) {
    "x64" { "windows-x64"; break }
    "ARM64" { "windows-arm64"; break }
}

# --- 1. Sign the update package ------------------------------------------
$tempKey = $null
try {
    if (-not [string]::IsNullOrWhiteSpace($PrivateKey)) {
        $tempKey = Join-Path ([System.IO.Path]::GetTempPath()) ("ledge-ed-" + [guid]::NewGuid().ToString("N") + ".pem")
        [System.IO.File]::WriteAllText($tempKey, $PrivateKey, (New-Object System.Text.UTF8Encoding($false)))
        $keyArg = $tempKey
    }
    else {
        $keyArg = $PrivateKeyFile
    }

    $signOutput = & $WinSparkleTool sign --verbose --private-key-file $keyArg $UpdatePath 2>&1
    if ($LASTEXITCODE -ne 0) {
        throw ("winsparkle-tool sign failed with exit code {0}: {1}" -f $LASTEXITCODE, ($signOutput -join " "))
    }
    $signLine = ($signOutput | Where-Object { $_ -match 'sparkle:edSignature=' } | Select-Object -First 1)
    if ($null -eq $signLine) {
        throw "winsparkle-tool did not emit a sparkle:edSignature signature line."
    }
    if ($signLine -notmatch 'sparkle:edSignature="([^"]+)"') {
        throw "Could not parse sparkle:edSignature from: $signLine"
    }
    $edSignature = $Matches[1]
}
finally {
    if ($null -ne $tempKey -and (Test-Path -LiteralPath $tempKey)) {
        Remove-Item -LiteralPath $tempKey -Force -ErrorAction SilentlyContinue
    }
}

$length = (Get-Item -LiteralPath $UpdatePath).Length
$pubDate = (Get-Date).ToUniversalTime().ToString("ddd, dd MMM yyyy HH:mm:ss 'GMT'")

# --- 2. Build the new item -----------------------------------------------
$itemLines = New-Object System.Collections.ArrayList
[void]$itemLines.Add("    <item>")
[void]$itemLines.Add("      <title>Version $Version</title>")
[void]$itemLines.Add("      <sparkle:version>$Version</sparkle:version>")
[void]$itemLines.Add("      <sparkle:os>$osValue</sparkle:os>")
[void]$itemLines.Add("      <sparkle:minimumSystemVersion>$MinimumSystemVersion</sparkle:minimumSystemVersion>")
[void]$itemLines.Add("      <sparkle:installerArguments>/S</sparkle:installerArguments>")
if (-not [string]::IsNullOrWhiteSpace($ReleaseNotesUrl)) {
    [void]$itemLines.Add("      <sparkle:releaseNotesLink>$ReleaseNotesUrl</sparkle:releaseNotesLink>")
}
[void]$itemLines.Add("      <pubDate>$pubDate</pubDate>")
[void]$itemLines.Add("      <enclosure url=`"$DownloadUrl`" sparkle:edSignature=`"$edSignature`" length=`"$length`" type=`"application/octet-stream`" />")
[void]$itemLines.Add("    </item>")
$item = ($itemLines -join "`n")

# --- 3. Merge into the existing feed -------------------------------------
$existingItems = New-Object System.Collections.ArrayList
if (-not [string]::IsNullOrWhiteSpace($ExistingAppcastPath) -and (Test-Path -LiteralPath $ExistingAppcastPath -PathType Leaf)) {
    $raw = Get-Content -LiteralPath $ExistingAppcastPath -Raw
    try {
        $existing = [xml]$raw
    }
    catch {
        throw "Existing appcast is not valid XML: $ExistingAppcastPath"
    }
    $nodes = $existing.SelectNodes("//*[local-name()='item']")
    foreach ($node in $nodes) {
        $vNode = $node.SelectSingleNode("*[local-name()='version']")
        $osNode = $node.SelectSingleNode("*[local-name()='os']")
        $v = if ($null -ne $vNode) { $vNode.InnerText } else { "" }
        $o = if ($null -ne $osNode) { $osNode.InnerText } else { "" }
        # OuterXml re-declares the sparkle prefix on each prefixed element. The
        # feed root already declares it, so strip the inline redeclaration to
        # keep the merged feed readable (it is still valid XML either way).
        $normalized = $node.OuterXml -replace ' xmlns:sparkle="http://www\.andymatuschak\.org/xml-namespaces/sparkle"', ''
        [void]$existingItems.Add([pscustomobject]@{
            key = ($v + "|" + $o)
            xml = $normalized
        })
    }
}

# Dedupe: drop any prior item with the same (version, platform) being published.
$dropKey = "$Version|$osValue"
$keptItems = @($existingItems | Where-Object { $_.key -ne $dropKey })
$allItems = New-Object System.Collections.ArrayList
[void]$allItems.Add($item)
foreach ($kept in $keptItems) {
    [void]$allItems.Add($kept.xml)
}

$body = ($allItems -join "`n")
$feed = @"
<?xml version="1.0" encoding="UTF-8"?>
<rss version="2.0" xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle">
  <channel>
    <title>Ledge</title>
    <description>Ledge releases</description>
    <language>en</language>
$body
  </channel>
</rss>
"@

# --- 4. Validate the produced feed --------------------------------------
try {
    $null = [xml]$feed
}
catch {
    throw "Produced appcast is not valid XML: $($_.Exception.Message)"
}

$utf8NoBom = New-Object System.Text.UTF8Encoding($false)
[System.IO.File]::WriteAllText($OutputPath, $feed, $utf8NoBom)

Write-Host ("Appcast:     {0}" -f (Resolve-Path -LiteralPath $OutputPath).Path)
Write-Host ("Platform:    {0}" -f $osValue)
Write-Host ("Version:     {0}" -f $Version)
Write-Host ("EdSignature: {0}" -f $edSignature)
Write-Host ("Item count:  {0}" -f $allItems.Count)
