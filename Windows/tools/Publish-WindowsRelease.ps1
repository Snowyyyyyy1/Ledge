#requires -Version 5.1

<#
.SYNOPSIS
    Full Windows release orchestrator: build + verify the bundle, sign it, build
    the one-click NSIS installer, generate the WinSparkle appcast, upload every
    artifact to the public mirror repo, and publish the appcast to its gh-pages.

.DESCRIPTION
    This is the single entry point .github/workflows/windows-release.yml calls.
    It deliberately reuses the smaller, individually-testable tools:
      * Build-WindowsBundle.ps1        (CMake build + tests + validate + zip)
      * Build-WindowsInstaller.ps1     (makensis + Authenticode signing)
      * Generate-WindowsAppcast.ps1    (winsparkle-tool Ed25519 sign + feed merge)

    Secrets are read from the environment (never placed on a command line):
      LEDGE_SPARKLE_PUBLIC_ED_KEY   EdDSA public key baked into the exe (shared
                                    with the macOS Sparkle channel)
      LEDGE_SPARKLE_PRIVATE_ED_KEY  Ed25519 private key signing the appcast
      LEDGE_WIN_SIGNING_CERT_P12    base64 .pfx for Authenticode (self-signed
                                    today; a real OV/EV cert is a drop-in)
      LEDGE_WIN_SIGNING_CERT_PASSWORD certificate password
      LEDGE_RELEASE_TOKEN           fine-grained PAT with contents:write on the
                                    mirror repo (Ledge-releases)

    Run inside a x64 Visual Studio Developer PowerShell on a Windows build host;
    the script imports the per-architecture VS environment itself.
#>

[CmdletBinding()]
param(
    [string]$MirrorRepo = "Snowyyyyyy1/Ledge-releases",

    [string]$AppcastUrl = "https://snowyyyyyy1.github.io/Ledge-releases/windows-appcast.xml",

    [string]$Tag,

    [string]$Commit,

    [ValidateSet("true", "false", "unknown")]
    [string]$Dirty = "false",

    [string]$WinSparkleVersion = "0.9.4",

    [string]$DetoursSourceDir,

    # Release is x64-only: the x64 install runs natively on Intel and under
    # emulation on Windows 11 ARM, so no separate ARM64 build is shipped.
    # ARM64 remains buildable via the scripts (VM validation) but is not part
    # of the CI release.
    [ValidateSet("x64", "ARM64", "all")]
    [string]$Architectures = "x64",

    # Build + sign + generate the appcast, but do NOT upload to the mirror repo
    # or publish the gh-pages appcast. Use this to validate the hosted build
    # before a real run; artifacts stay under Windows/Artifacts.
    [switch]$DryRun
)

Set-StrictMode -Version 2.0
$ErrorActionPreference = "Stop"

$scriptRoot = Split-Path -Parent $MyInvocation.MyCommand.Path
$windowsRoot = Split-Path -Parent $scriptRoot

$pubKey = $env:LEDGE_SPARKLE_PUBLIC_ED_KEY
$privKey = $env:LEDGE_SPARKLE_PRIVATE_ED_KEY
# Windows Authenticode identity is its own secret (a self-signed .pfx today);
# the macOS release uses a different certificate secret. Swap the piped secret
# for a real OV/EV cert (or Azure Trusted Signing) later with no code change.
$certP12 = $env:LEDGE_WIN_SIGNING_CERT_P12
$certPw = $env:LEDGE_WIN_SIGNING_CERT_PASSWORD
$token = $env:LEDGE_RELEASE_TOKEN

if ([string]::IsNullOrWhiteSpace($Tag)) { $Tag = $env:GITHUB_REF_NAME }
if ([string]::IsNullOrWhiteSpace($Commit)) { $Commit = $env:GITHUB_SHA }

if ([string]::IsNullOrWhiteSpace($AppcastUrl)) {
    throw "A stable, HTTPS appcast URL is required (the update client polls it)."
}
if ([string]::IsNullOrWhiteSpace($pubKey)) { throw "LEDGE_SPARKLE_PUBLIC_ED_KEY is not set." }
if ([string]::IsNullOrWhiteSpace($privKey)) { throw "LEDGE_SPARKLE_PRIVATE_ED_KEY is not set." }
if ([string]::IsNullOrWhiteSpace($certP12)) { throw "LEDGE_WIN_SIGNING_CERT_P12 is not set." }
if ([string]::IsNullOrWhiteSpace($certPw)) { throw "LEDGE_WIN_SIGNING_CERT_PASSWORD is not set." }
if (-not $DryRun) {
    if ([string]::IsNullOrWhiteSpace($token)) { throw "LEDGE_RELEASE_TOKEN is not set." }
    if (-not (Get-Command "gh.exe" -CommandType Application -ErrorAction SilentlyContinue)) {
        throw "gh CLI not found. Install GitHub CLI (https://cli.github.com)."
    }
    $env:GH_TOKEN = $token
}

$version = $Tag.TrimStart('v')
if ($version -notmatch '^[0-9]+(\.[0-9]+){1,3}$') {
    throw "Tag '$Tag' does not yield a dotted numeric version."
}

$bundleScript = Join-Path $scriptRoot "Build-WindowsBundle.ps1"
$installerScript = Join-Path $scriptRoot "Build-WindowsInstaller.ps1"
$appcastScript = Join-Path $scriptRoot "Generate-WindowsAppcast.ps1"
foreach ($script in @($bundleScript, $installerScript, $appcastScript)) {
    if (-not (Test-Path -LiteralPath $script -PathType Leaf)) {
        throw "Required tool script not found: $script"
    }
}

$artifactDir = Join-Path $windowsRoot "Artifacts"
if (-not (Test-Path -LiteralPath $artifactDir -PathType Container)) {
    New-Item -ItemType Directory -Path $artifactDir -Force | Out-Null
}

function Import-VsDevEnv {
    param([string]$Arch)

    $vcvars = @(
        "C:\Program Files\Microsoft Visual Studio\2022\Enterprise\VC\Auxiliary\Build\vcvarsall.bat"
        "C:\Program Files\Microsoft Visual Studio\2022\Professional\VC\Auxiliary\Build\vcvarsall.bat"
        "C:\Program Files\Microsoft Visual Studio\2022\Community\VC\Auxiliary\Build\vcvarsall.bat"
        "C:\Program Files\Microsoft Visual Studio\2022\BuildTools\VC\Auxiliary\Build\vcvarsall.bat"
    ) | Where-Object { Test-Path -LiteralPath $_ -PathType Leaf } | Select-Object -First 1
    if ([string]::IsNullOrWhiteSpace($vcvars)) {
        throw "vcvarsall.bat not found. Install the Visual Studio 2022 Desktop C++ workload."
    }

    $archFlag = switch ($Arch) {
        "x64" { "amd64"; break }
        "ARM64" { "arm64"; break }
        default { throw "Unsupported VS arch: $Arch" }
    }

    Write-Host ("Importing VS dev environment for {0}" -f $archFlag)
    $envBlock = & cmd.exe /c "call `"$vcvars`" $archFlag >nul 2>&1 && set"
    if ($LASTEXITCODE -ne 0) {
        throw "vcvarsall.bat failed for architecture $archFlag (exit $LASTEXITCODE)."
    }
    foreach ($line in $envBlock) {
        if ($line -match '^([^=]+)=(.*)$') {
            [System.Environment]::SetEnvironmentVariable($Matches[1], $Matches[2], "Process")
        }
    }
}

function Invoke-ToolScript {
    param([string]$Path, [hashtable]$Script)

    & $Path @Script
    if ($LASTEXITCODE -ne 0) {
        throw ("{0} failed with exit code {1}" -f (Split-Path -Leaf $Path), $LASTEXITCODE)
    }
}

$archList = if ($Architectures -eq "all") { @("x64", "ARM64") } else { @($Architectures) }

$feedPath = Join-Path $artifactDir "windows-appcast.xml"
if (Test-Path -LiteralPath $feedPath) { Remove-Item -LiteralPath $feedPath -Force }

$setupFiles = [System.Collections.Generic.List[string]]::new()

# Resolve the (architecture-independent) winsparkle-tool once the first bundle
# build caches the release binaries.
$winSparkleTool = $null

foreach ($arch in $archList) {
    $archLower = $arch.ToLowerInvariant()

    Import-VsDevEnv -Arch $arch

    $bundleDir = Join-Path $artifactDir ("Ledge-WinUI3-$version-$archLower")
    $zipPath = Join-Path $artifactDir ("Ledge-WinUI3-$version-$archLower.zip")

    Invoke-ToolScript -Path $bundleScript -Script @{
        Architecture = $arch
        BundlePath = $bundleDir
        ZipPath = $zipPath
        Version = $version
        DetoursSourceDir = $DetoursSourceDir
        SourceCommit = $Commit
        SourceDirty = $Dirty
        WinSparkleVersion = $WinSparkleVersion
        AppcastUrl = $AppcastUrl
        EddsaPublicKey = $pubKey
    }

    if ($null -eq $winSparkleTool) {
        $winSparkleTool = Join-Path $windowsRoot ("Artifacts\.winsparkle-cache\" + $WinSparkleVersion + "\bin\winsparkle-tool.exe")
        if (-not (Test-Path -LiteralPath $winSparkleTool -PathType Leaf)) {
            throw "winsparkle-tool.exe not found at $winSparkleTool after the first bundle build."
        }
    }

    $setupPath = Join-Path $artifactDir ("LedgeSetup-$version-$archLower.exe")
    Invoke-ToolScript -Path $installerScript -Script @{
        BundlePath = $bundleDir
        Architecture = $arch
        Version = $version
        OutputDir = $artifactDir
        CertBase64 = $certP12
        CertPassword = $certPw
    }

    if (-not (Test-Path -LiteralPath $setupPath -PathType Leaf)) {
        throw "Expected installer was not produced: $setupPath"
    }
    [void]$setupFiles.Add($setupPath)

    $downloadUrl = "https://github.com/$MirrorRepo/releases/download/$Tag/LedgeSetup-$version-$archLower.exe"
    Invoke-ToolScript -Path $appcastScript -Script @{
        UpdatePath = $setupPath
        Version = $version
        Architecture = $arch
        DownloadUrl = $downloadUrl
        WinSparkleTool = $winSparkleTool
        PrivateKey = $privKey
        ExistingAppcastPath = $feedPath
        OutputPath = $feedPath
    }

    Write-Host ("✓ {0}: bundle + installer + appcast item" -f $arch)
}

if ($DryRun) {
    Write-Host ""
    Write-Host "DRY RUN — build/sign/appcast complete. Skipping mirror release upload and gh-pages publish."
    Write-Host ("Bundle(s) + appcast left at: {0}" -f $feedPath)
    Write-Host ("Setup installers: " + (($setupFiles | ForEach-Object { Split-Path $_ -Leaf }) -join ", "))
    exit 0
}

# --- Upload every artifact to the mirror release --------------------------
if (-not (Test-Path -LiteralPath $feedPath -PathType Leaf)) {
    throw "appcast was not generated at $feedPath"
}

# The macOS release workflow watches the same tag and publishes to the same
# mirror repo, so the release may already exist (mac went first) or not (we go
# first). Create when missing; otherwise upload with --clobber. Never rewrite
# the release notes/body — that is the macOS job.
Write-Host ("> gh release create $Tag ...")
& gh.exe release create $Tag $setupFiles --repo $MirrorRepo --title "Ledge $Tag" --notes "Windows 版本" 2>&1 | Out-Null
$created = ($LASTEXITCODE -eq 0)
Write-Host "gh release create exit: $LASTEXITCODE"

if (-not $created) {
    Write-Host "Release $Tag already exists; uploading Windows setup assets."
    $uploadArgs = @("release", "upload", $Tag, "--repo", $MirrorRepo, "--clobber") + $setupFiles
    & gh.exe @uploadArgs
    if ($LASTEXITCODE -ne 0) {
        throw "gh release upload failed for $Tag."
    }
}

# --- Publish the appcast to the mirror repo's gh-pages --------------------
& gh.exe api "repos/$MirrorRepo/branches/gh-pages" 2>$null | Out-Null
if ($LASTEXITCODE -ne 0) {
    throw "$MirrorRepo has no gh-pages branch. Create it and point Settings -> Pages at it."
}

$sha = (& gh.exe api "repos/$MirrorRepo/contents/windows-appcast.xml?ref=gh-pages" --jq .sha 2>$null | Out-String).Trim()
$content = [System.IO.File]::ReadAllText($feedPath)
$base64 = [Convert]::ToBase64String([System.Text.Encoding]::UTF8.GetBytes($content))

$apiArgs = @("-X", "PUT", "repos/$MirrorRepo/contents/windows-appcast.xml",
    "-f", "message=windows-appcast: $Tag",
    "-f", "branch=gh-pages",
    "-f", "content=$base64")
if (-not [string]::IsNullOrWhiteSpace($sha)) { $apiArgs += @("-f", "sha=$sha") }
& gh.exe api @apiArgs | Out-Null
if ($LASTEXITCODE -ne 0) {
    throw "Publishing windows-appcast.xml to gh-pages failed."
}

Write-Host "✓ Published windows-appcast.xml to $AppcastUrl"
Write-Host "Release: https://github.com/$MirrorRepo/releases/tag/$Tag"
