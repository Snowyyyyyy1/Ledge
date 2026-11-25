#requires -Version 5.1

<#
.SYNOPSIS
    Builds the one-click LedgeSetup-<version>-<arch>.exe from a validated bundle.

.DESCRIPTION
    Consumes the output directory of Build-WindowsBundle.ps1 (a complete,
    validated bundle), signs the project-owned binaries, invokes NSIS to produce
    a per-user, no-UAC installer, and optionally signs the installer itself. The
    bundle directory is copied to a private staging tree first so the validated
    output is never mutated, and the bundle.manifest.json build record is not
    shipped inside the installer.

    Run inside a Visual Studio Developer PowerShell (or a shell with makensis on
    PATH and the Windows SDK for signtool).

    Example:
      .\Windows\tools\Build-WindowsInstaller.ps1 `
        -BundlePath Windows\Artifacts\Ledge-WinUI3-x64-20260909 `
        -Architecture x64 -Version 0.1.0 -OutputDir Windows\Artifacts `
        -CertBase64 $env:LEDGE_SIGNING_CERT_P12 -CertPassword $env:LEDGE_SIGNING_CERT_PASSWORD
#>

[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)]
    [string]$BundlePath,

    [Parameter(Mandatory = $true)]
    [ValidateSet("x64", "ARM64")]
    [string]$Architecture,

    [Parameter(Mandatory = $true)]
    [string]$Version,

    [string]$OutputDir,

    [string]$MakensisPath,

    [string]$SourceCommit,

    [ValidateSet("true", "false", "unknown")]
    [string]$SourceDirty = "unknown",

    [string]$CertFile,
    [string]$CertBase64,
    [string]$CertPassword,
    [string]$TimestampUrl = "http://timestamp.digicert.com"
)

Set-StrictMode -Version 2.0
$ErrorActionPreference = "Stop"

$scriptRoot = Split-Path -Parent $MyInvocation.MyCommand.Path
$windowsRoot = Split-Path -Parent $scriptRoot
$nsiScript = Join-Path $scriptRoot "LedgeSetup.nsi"
$signScript = Join-Path $scriptRoot "Sign-WindowsBundle.ps1"

function ConvertTo-FullPath {
    param([string]$Path)
    $expandedPath = [Environment]::ExpandEnvironmentVariables($Path)
    if ([System.IO.Path]::IsPathRooted($expandedPath)) {
        return [System.IO.Path]::GetFullPath($expandedPath)
    }
    return [System.IO.Path]::GetFullPath((Join-Path (Get-Location).ProviderPath $expandedPath))
}

if (-not (Test-Path -LiteralPath $BundlePath -PathType Container)) {
    throw "Bundle path not found: $BundlePath"
}
if (-not (Test-Path -LiteralPath (Join-Path $BundlePath "Ledge.exe") -PathType Leaf)) {
    throw "$BundlePath does not contain Ledge.exe; pass the single-process bundle directory from Build-WindowsBundle.ps1."
}
if (-not (Test-Path -LiteralPath (Join-Path $BundlePath "LedgeNative.dll") -PathType Leaf)) {
    throw "$BundlePath does not contain LedgeNative.dll; this is not a complete single-process bundle."
}
if (-not (Test-Path -LiteralPath (Join-Path $BundlePath "LedgeNative.exe") -PathType Leaf)) {
    throw "$BundlePath does not contain legacy LedgeNative.exe maintenance helper; old installation handshake cannot be preserved."
}
if ($Version -notmatch '^[0-9]+(\.[0-9]+){1,3}$') {
    throw "-Version must be a dotted numeric version (e.g. 0.1.0 or 1.2.3.4)."
}
if (-not (Test-Path -LiteralPath $nsiScript -PathType Leaf)) {
    throw "NSIS script not found: $nsiScript"
}

$outDir = $OutputDir
if ([string]::IsNullOrWhiteSpace($outDir)) {
    $outDir = Join-Path $windowsRoot "Artifacts"
}
$outDir = ConvertTo-FullPath -Path $outDir
if (-not (Test-Path -LiteralPath $outDir -PathType Container)) {
    New-Item -ItemType Directory -Path $outDir -Force | Out-Null
}

$archLower = $Architecture.ToLowerInvariant()
$setupName = "LedgeSetup-$Version-$archLower.exe"
$setupPath = Join-Path $outDir $setupName
if (Test-Path -LiteralPath $setupPath) {
    throw "Refusing to overwrite existing installer: $setupPath. Pick a new -Version or -OutputDir."
}

# Locate makensis.
$makensis = $MakensisPath
if ([string]::IsNullOrWhiteSpace($makensis)) {
    $command = Get-Command -Name "makensis.exe" -CommandType Application -ErrorAction SilentlyContinue |
        Select-Object -First 1
    if ($null -ne $command) {
        $makensis = [string]$command.Source
    }
    else {
        $makensis = @(
            Get-ChildItem "C:\Program Files (x86)\NSIS\makensis.exe" -ErrorAction SilentlyContinue |
                Select-Object -First 1 -ExpandProperty FullName
        ) | Where-Object { -not [string]::IsNullOrWhiteSpace($_) } | Select-Object -First 1
    }
    if (-not [string]::IsNullOrWhiteSpace($makensis) -and -not (Test-Path -LiteralPath $makensis -PathType Leaf)) {
        $makensis = $null
    }
    if ([string]::IsNullOrWhiteSpace($makensis)) {
        throw "makensis.exe not found. Install NSIS (https://nsis.sourceforge.io) and put it on PATH."
    }
}

# Stage a private copy so the validated bundle is not mutated and the manifest is
# not shipped inside the installer.
$stagingRoot = Join-Path $outDir (".Ledge-setup-stage-" + [guid]::NewGuid().ToString("N"))
New-Item -ItemType Directory -Path $stagingRoot -Force | Out-Null

# Will sign the project-owned binaries. Skip when no certificate is provided.
$signParams = @{}
$signingEnabled = (-not [string]::IsNullOrWhiteSpace($CertBase64)) -or
                  (-not [string]::IsNullOrWhiteSpace($CertFile))

try {
    # `-LiteralPath` treats the asterisk as a literal character on PowerShell
    # 5.1/7, so it cannot copy the bundle contents. Enumerate the validated
    # directory explicitly and copy each child into the private staging root.
    Get-ChildItem -LiteralPath $BundlePath -Force |
        Copy-Item -Destination $stagingRoot -Recurse -Force
    # The bundle.manifest.json is a build record (provenance); it is not shipped
    # inside the installer and its hashes become stale once binaries are signed.
    Remove-Item -LiteralPath (Join-Path $stagingRoot "bundle.manifest.json") -Force -ErrorAction SilentlyContinue

    if ($signingEnabled) {
        $signParams = @{
            BundlePath = $stagingRoot
            TimestampUrl = $TimestampUrl
        }
        if (-not [string]::IsNullOrWhiteSpace($CertFile)) { $signParams["CertFile"] = $CertFile }
        if (-not [string]::IsNullOrWhiteSpace($CertBase64)) { $signParams["CertBase64"] = $CertBase64 }
        if (-not [string]::IsNullOrWhiteSpace($CertPassword)) { $signParams["CertPassword"] = $CertPassword }
        & $signScript @signParams
        if ($LASTEXITCODE -ne 0) {
            throw "Bundle signing failed with exit code $LASTEXITCODE."
        }
    }
    else {
        Write-Host "No code-signing certificate provided; producing an unsigned installer."
    }

    # OutFile and the installer icon are injected as absolute paths so the
    # installer is written and branded exactly where we expect, regardless of
    # makensis' working directory (the script's own fallback for the icon is a
    # path relative to itself).
    $iconPath = Join-Path (Split-Path -Parent $PSScriptRoot) "Assets\Ledge.ico"
    if (-not (Test-Path -LiteralPath $iconPath -PathType Leaf)) {
        throw "Windows product icon is missing: $iconPath"
    }
    $makeArgs = @("/DVERSION=$Version", "/DARCH=$archLower", "/DSTAGE=$stagingRoot",
                  "/DSETUP_OUTFILE=$setupPath", "/DLEDGE_ICON=$iconPath", $nsiScript)
    Write-Host ("> makensis " + ($makeArgs -join " "))
    & $makensis @makeArgs
    if ($LASTEXITCODE -ne 0) {
        throw "makensis failed with exit code $LASTEXITCODE."
    }
    if (-not (Test-Path -LiteralPath $setupPath -PathType Leaf)) {
        throw "NSIS did not produce the installer at $setupPath."
    }

    if ($signingEnabled) {
        # Sign-WindowsBundle.ps1 uses mutually exclusive parameter sets for a
        # bundle directory and a single file. Do not reuse the bundle params
        # here; passing both BundlePath and Path makes PowerShell reject the
        # invocation before signtool starts.
        $installerSignParams = @{
            Path = $setupPath
            TimestampUrl = $TimestampUrl
        }
        if (-not [string]::IsNullOrWhiteSpace($CertFile)) { $installerSignParams["CertFile"] = $CertFile }
        if (-not [string]::IsNullOrWhiteSpace($CertBase64)) { $installerSignParams["CertBase64"] = $CertBase64 }
        if (-not [string]::IsNullOrWhiteSpace($CertPassword)) { $installerSignParams["CertPassword"] = $CertPassword }
        & $signScript @installerSignParams | Out-Null
        if ($LASTEXITCODE -ne 0) {
            throw "Installer signing failed with exit code $LASTEXITCODE."
        }
    }

    $sha256 = (Get-FileHash -LiteralPath $setupPath -Algorithm SHA256).Hash.ToLowerInvariant()
    Write-Host ("Installer: {0}" -f $setupPath)
    Write-Host ("SHA-256:   {0}" -f $sha256)
}
finally {
    if (Test-Path -LiteralPath $stagingRoot) {
        Remove-Item -LiteralPath $stagingRoot -Recurse -Force -ErrorAction SilentlyContinue
    }
}
