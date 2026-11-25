#requires -Version 5.1

<#
.SYNOPSIS
    Authenticode-signs the Ledge Windows binaries and/or a single file with
    signtool(1) from the Windows SDK.

.DESCRIPTION
    The code-signing identity is deliberately a single, replaceable input so a
    self-signed certificate today can be swapped for an OV/EV cert (or Azure
    Trusted Signing) later by changing only the piped secret — exactly like the
    macOS release certificate is delivered as a p12 secret.

    Signing has two distinct jobs, and this script covers both:
      * the bundle contents (Ledge.exe, LedgeNative.dll, LedgeNative.exe, WinSparkle.dll)
        before NSIS packages them, so installed binaries carry a publisher, and
      * the setup.exe itself, so the one-click install does not hit the
        SmartScreen "unrecognized publisher" block on a machine that has not
        seen a signed Ledge before.

    The certificate may be supplied as a file (-CertFile) or as a base64 payload
    from a CI secret (-CertBase64). signtool can sign directly from a .pfx, so no
    certificate-store import is required.

    Update integrity does NOT depend on this signature: WinSparkle verifies the
    EdDSA signature on the update package it downloads (see the appcast / the
    winsparkle-tool flow). This Authenticode signing is about publisher trust.
#>

[CmdletBinding()]
param(
    # A directory containing a Ledge bundle whose owned binaries should be signed.
    [Parameter(ParameterSetName = "Bundle")]
    [string]$BundlePath,

    # A single file to sign (e.g. the finished LedgeSetup-<ver>-<arch>.exe).
    [Parameter(ParameterSetName = "File")]
    [string]$Path,

    [string]$CertFile,

    # Base64 of the .pfx/.p12 (preferred for CI secrets). Mutually exclusive with
    # CertFile; CertFile wins when both are provided.
    [string]$CertBase64,

    [string]$CertPassword,

    # The Windows SDK signtool shipped on the hosted runner rejects the HTTPS
    # form of DigiCert's RFC 3161 endpoint before making the request. Keep the
    # endpoint configurable, but use the broadly compatible HTTP form here.
    [string]$TimestampUrl = "http://timestamp.digicert.com",

    [string]$Description = "Ledge Windows",

    [string]$ProductName = "Ledge",

    [string]$SignToolPath
)

Set-StrictMode -Version 2.0
$ErrorActionPreference = "Stop"

if ([string]::IsNullOrWhiteSpace($CertFile) -and [string]::IsNullOrWhiteSpace($CertBase64)) {
    throw "Provide -CertFile or -CertBase64 with -CertPassword."
}
if ([string]::IsNullOrWhiteSpace($CertPassword)) {
    throw "Provide -CertPassword for the signing certificate."
}
if ([string]::IsNullOrWhiteSpace($TimestampUrl)) {
    throw "Provide a -TimestampUrl; an untimestamped signature becomes invalid when the cert expires."
}

if (-not [string]::IsNullOrWhiteSpace($SignToolPath)) {
    $signtool = $SignToolPath
}
else {
    $command = Get-Command -Name "signtool.exe" -CommandType Application -ErrorAction SilentlyContinue |
        Select-Object -First 1
    if ($null -ne $command) {
        $signtool = [string]$command.Source
    }
    else {
        $signtool = @(
            Get-ChildItem "C:\Program Files (x86)\Windows Kits\10\bin\*\x64\signtool.exe" -ErrorAction SilentlyContinue |
                Sort-Object Name -Descending | Select-Object -First 1 -ExpandProperty FullName
        ) | Where-Object { -not [string]::IsNullOrWhiteSpace($_) } | Select-Object -First 1
    }
    if (-not [string]::IsNullOrWhiteSpace($signtool) -and -not (Test-Path -LiteralPath $signtool -PathType Leaf)) {
        $signtool = $null
    }
    if ([string]::IsNullOrWhiteSpace($signtool)) {
        throw "signtool.exe not found. Install the Windows SDK (Desktop C++ workload) and open a Developer PowerShell."
    }
}

# Resolve the signing certificate to a real .pfx file path.
$pfxPath = $null
if (-not [string]::IsNullOrWhiteSpace($CertFile)) {
    if (-not (Test-Path -LiteralPath $CertFile -PathType Leaf)) {
        throw "Certificate file not found: $CertFile"
    }
    $pfxPath = (Resolve-Path -LiteralPath $CertFile).Path
}
else {
    $tempPfx = Join-Path ([System.IO.Path]::GetTempPath()) ("ledge-sign-" + [guid]::NewGuid().ToString("N") + ".pfx")
    [System.IO.File]::WriteAllBytes($tempPfx, [System.Convert]::FromBase64String($CertBase64))
    $pfxPath = $tempPfx
}

function Invoke-OneSign {
    param([string]$File, [string]$SignTool, [string]$Pfx, [string]$Password,
          [string]$Timestamp, [string]$Description, [string]$ProductName)

    $args = @(
        "sign"
        "/f", $Pfx
        "/p", $Password
        "/fd", "SHA256"
        "/tr", $Timestamp
        "/td", "SHA256"
        "/d", $Description
        "/n", $ProductName
        $File
    )
    Write-Host ("> signtool sign [credentials redacted] {0}" -f $File)
    & $SignTool @args
    if ($LASTEXITCODE -ne 0) {
        throw ("signtool failed for {0} with exit code {1}" -f $File, $LASTEXITCODE)
    }
}

try {
    $targets = @()
    if ($PSBoundParameters.ContainsKey("Path")) {
        if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) {
            throw "Sign target not found: $Path"
        }
        $targets += (Resolve-Path -LiteralPath $Path).Path
    }
    elseif ($PSBoundParameters.ContainsKey("BundlePath")) {
        if (-not (Test-Path -LiteralPath $BundlePath -PathType Container)) {
            throw "Bundle path not found: $BundlePath"
        }
        # Sign only the binaries this project owns; the Windows App SDK / .NET
        # runtime files are already (or need not be) signed and re-signing them
        # can invalidate MS patches.
        foreach ($owned in @("Ledge.exe", "LedgeNative.dll", "LedgeNative.exe", "LedgeTaskbarHook.dll", "WinSparkle.dll")) {
            $candidate = Join-Path $BundlePath $owned
            if (Test-Path -LiteralPath $candidate -PathType Leaf) {
                $targets += $candidate
            }
        }
        if ($targets.Count -eq 0) {
            throw "No signed binaries found under bundle path: $BundlePath"
        }
    }
    else {
        throw "Provide -Path or -BundlePath."
    }

    foreach ($target in $targets) {
        Invoke-OneSign -File $target -SignTool $signtool -Pfx $pfxPath -Password $CertPassword `
            -Timestamp $TimestampUrl -Description $Description -ProductName $ProductName
        Write-Host ("✓ signed {0}" -f $target)
    }
}
finally {
    if ([string]::IsNullOrWhiteSpace($CertFile) -and -not [string]::IsNullOrWhiteSpace($pfxPath)) {
        Remove-Item -LiteralPath $pfxPath -Force -ErrorAction SilentlyContinue
    }
}
