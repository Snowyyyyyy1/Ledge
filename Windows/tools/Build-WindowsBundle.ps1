#requires -Version 5.1

<#
.SYNOPSIS
    Builds, tests, publishes, and packages one complete Ledge Windows bundle.

.DESCRIPTION
    Runs a Release CMake build and CTest, publishes the self-contained
    WinUI Ledge host, copies the native runtime DLL and maintenance helper, writes a
    manifest with SHA-256 hashes, validates the staged bundle, and creates a
    zip whose root is the bundle contents. Existing output directories and zip
    files are never removed or overwritten.
#>

[CmdletBinding()]
param(
    [ValidateSet("x64", "ARM64")]
    [string]$Architecture = "x64",

    [string]$BundlePath,

    [string]$ZipPath,

    [string]$BuildRoot,

    [string]$Generator = "Visual Studio 17 2022",

    [int]$Parallel = 0,

    # Product version injected into the native VERSIONINFO resource. Release
    # orchestration passes the tag version; local/VM builds keep the project
    # default when this is omitted.
    [string]$Version = "0.1.0",

    # A shared-folder build may run on a Windows VM without Git installed.
    # The host can pass these values from its checkout so the bundle still
    # records the exact source state used for the build.
    [string]$SourceCommit,

    [ValidateSet("true", "false", "unknown")]
    [string]$SourceDirty = "unknown",

    # Update channel (WinSparkle). A release build fetches the per-architecture
    # WinSparkle .dll/.lib and bakes the appcast URL + EdDSA public key into the
    # native runtime. Passing empty AppcastUrl/EddsaPublicKey leaves the
    # channel disabled in the produced bundle (dev/VM builds).
    [string]$WinSparkleVersion = "0.9.4",

    [string]$AppcastUrl,

    [string]$EddsaPublicKey,

    # Exact pinned Microsoft Detours checkout used for the Explorer hook DLL.
    # The source itself is kept outside this repository; CMake verifies every
    # consumed file against DetoursPin.cmake.
    [string]$DetoursSourceDir
)

Set-StrictMode -Version 2.0
$ErrorActionPreference = "Stop"

$scriptRoot = Split-Path -Parent $MyInvocation.MyCommand.Path
$windowsRoot = Split-Path -Parent $scriptRoot
$repoRoot = Split-Path -Parent $windowsRoot
$settingsProject = Join-Path $windowsRoot "Settings\Ledge.Settings.csproj"
$settingsProtocolTestsProject = Join-Path $windowsRoot "Settings\tests\Ledge.Settings.ProtocolTests.csproj"
$validator = Join-Path $scriptRoot "Validate-WindowsBundle.ps1"

if ([string]::IsNullOrWhiteSpace($BuildRoot)) {
    $BuildRoot = Join-Path $windowsRoot ("build-" + $Architecture.ToLowerInvariant())
}
if ([string]::IsNullOrWhiteSpace($BundlePath)) {
    $BundlePath = Join-Path $windowsRoot ("Artifacts\Ledge-WinUI3-" + $Architecture)
}
if ([string]::IsNullOrWhiteSpace($ZipPath)) {
    $ZipPath = $BundlePath.TrimEnd('\', '/') + ".zip"
}

function ConvertTo-FullPath {
    param([string]$Path)

    $expandedPath = [Environment]::ExpandEnvironmentVariables($Path)
    if ([System.IO.Path]::IsPathRooted($expandedPath)) {
        return [System.IO.Path]::GetFullPath($expandedPath)
    }

    return [System.IO.Path]::GetFullPath((Join-Path (Get-Location).ProviderPath $expandedPath))
}

function Invoke-External {
    param(
        [string]$FilePath,
        [string[]]$ArgumentList
    )

    Write-Host ("> " + $FilePath + " " + ($ArgumentList -join " "))
    & $FilePath @ArgumentList
    if ($LASTEXITCODE -ne 0) {
        throw ("Command failed with exit code {0}: {1}" -f $LASTEXITCODE, $FilePath)
    }
}

function Ensure-OutputDoesNotExist {
    param([string]$Path)
    if (Test-Path -LiteralPath $Path) {
        throw ("Refusing to overwrite existing output: {0}. Choose a new -BundlePath or -ZipPath." -f $Path)
    }
}

function Get-ApplicationPath {
    param([string]$Name)

    $command = Get-Command -Name $Name -CommandType Application -ErrorAction SilentlyContinue |
        Select-Object -First 1
    if ($null -ne $command) {
        return [string]$command.Source
    }
    return $null
}

function Get-SourceProvenance {
    param(
        [string]$RepositoryPath,
        [string]$CommitOverride,
        [string]$DirtyOverride
    )

    $hasCommitOverride = -not [string]::IsNullOrWhiteSpace($CommitOverride)
    $hasDirtyOverride = -not [string]::IsNullOrWhiteSpace($DirtyOverride) -and $DirtyOverride -ne "unknown"
    if ($hasCommitOverride -or $hasDirtyOverride) {
        if ($hasCommitOverride -and $CommitOverride.Trim() -notmatch '^[0-9a-fA-F]{40}$') {
            throw "-SourceCommit must be exactly 40 hexadecimal characters when provided."
        }
        if ($DirtyOverride -notin @("true", "false", "unknown")) {
            throw "-SourceDirty must be true, false, or unknown."
        }

        $dirtyValue = $null
        if ($DirtyOverride -eq "true") { $dirtyValue = $true }
        elseif ($DirtyOverride -eq "false") { $dirtyValue = $false }

        return [ordered]@{
            provider = "caller-override"
            status = "caller-override"
            gitAvailable = $false
            commit = if ($hasCommitOverride) { $CommitOverride.Trim() } else { $null }
            dirty = $dirtyValue
            untracked = $null
            reproducibility = if ($dirtyValue -eq $false) {
                if ($hasCommitOverride) { "commit-pinned-status-unverified" } else { "clean-status-unverified" }
            }
            else { "development-build" }
        }
    }

    $gitPath = Get-ApplicationPath -Name "git.exe"
    if ([string]::IsNullOrWhiteSpace($gitPath)) {
        return [ordered]@{
            provider = "unavailable"
            status = "unknown"
            gitAvailable = $false
            commit = $null
            dirty = $null
            untracked = $null
            reproducibility = "not-reproducible"
        }
    }

    $commit = [string](& $gitPath -C $RepositoryPath rev-parse --verify HEAD 2>$null | Select-Object -First 1)
    $commit = $commit.Trim()
    $commitExitCode = $LASTEXITCODE

    $statusLines = @(& $gitPath -C $RepositoryPath status --porcelain --untracked-files=all 2>$null)
    $statusExitCode = $LASTEXITCODE

    $statusIsKnown = ($statusExitCode -eq 0)
    $hasUntrackedFiles = if ($statusIsKnown) {
        @($statusLines | Where-Object { ([string]$_) -match '^\?\?\s' }).Count -gt 0
    }
    else { $null }

    return [ordered]@{
        provider = "git"
        status = if ($statusIsKnown -and $statusLines.Count -eq 0) { "git-clean" } elseif ($statusIsKnown) { "git-dirty" } else { "unknown" }
        gitAvailable = $true
        commit = if (($commitExitCode -eq 0) -and (-not [string]::IsNullOrWhiteSpace($commit))) { $commit } else { $null }
        dirty = if ($statusIsKnown) { $statusLines.Count -gt 0 } else { $null }
        untracked = $hasUntrackedFiles
        reproducibility = if ($statusIsKnown -and $statusLines.Count -eq 0 -and $commit -match '^[0-9a-fA-F]{40}$') { "commit-pinned" } else { "development-build" }
    }
}

function ConvertTo-CanonicalSourceRelativePath {
    param([string]$Path)

    if ([string]::IsNullOrWhiteSpace($Path)) {
        throw "Source digest path cannot be empty."
    }

    # Source digest paths are workspace-relative, slash-separated paths. Keep
    # this lexical validation independent of the host path implementation so
    # Build and Validate agree even when one runs outside Windows.
    $canonical = $Path.Replace('\', '/')
    if ($canonical -ne $Path -or
        $canonical.StartsWith('/') -or
        $canonical -match '^[A-Za-z]:' -or
        $canonical.Contains(':') -or
        $canonical.Contains("`r") -or
        $canonical.Contains("`n")) {
        throw ("Source digest path is not canonical: {0}" -f $Path)
    }

    $segments = @($canonical.Split('/'))
    foreach ($segment in $segments) {
        if ([string]::IsNullOrWhiteSpace($segment) -or $segment -eq '.' -or $segment -eq '..') {
            throw ("Source digest path is not canonical: {0}" -f $Path)
        }
    }

    return $canonical
}

function Get-SourceInputDigestAggregate {
    param([object[]]$Records)

    $canonicalLines = New-Object System.Text.StringBuilder
    foreach ($record in @($Records)) {
        $relative = ConvertTo-CanonicalSourceRelativePath -Path ([string]$record.path)
        $hash = ([string]$record.sha256).ToLowerInvariant()
        [void]$canonicalLines.Append($relative).Append("`t").Append($hash).Append("`n")
    }

    $sha256 = [System.Security.Cryptography.SHA256]::Create()
    try {
        $bytes = [System.Text.Encoding]::UTF8.GetBytes($canonicalLines.ToString())
        $aggregate = ([System.BitConverter]::ToString($sha256.ComputeHash($bytes))).Replace('-', '').ToLowerInvariant()
    }
    finally { $sha256.Dispose() }

    return $aggregate
}

function Get-SourceInputDigest {
    param([string]$WindowsRoot)

    $excludedDirectoryNames = @("Artifacts", "build", "bin", "obj", ".vs")
    $files = @(Get-ChildItem -LiteralPath $WindowsRoot -Recurse -File -ErrorAction Stop |
        Where-Object {
            $relative = $_.FullName.Substring($WindowsRoot.Length).TrimStart('\', '/') -replace '\\', '/'
            $segments = @($relative.Split('/'))
            $excluded = @($segments | Where-Object { $excludedDirectoryNames -contains $_ -or $_ -like 'build-*' }).Count -gt 0
            (-not $excluded)
        } |
        ForEach-Object {
            $relative = $_.FullName.Substring($WindowsRoot.Length).TrimStart('\', '/') -replace '\\', '/'
            [pscustomobject]@{
                file = $_
                path = ConvertTo-CanonicalSourceRelativePath -Path $relative
            }
        } |
        Sort-Object path)

    $records = New-Object System.Collections.ArrayList
    foreach ($entry in $files) {
        $hash = (Get-FileHash -LiteralPath $entry.file.FullName -Algorithm SHA256).Hash.ToLowerInvariant()
        [void]$records.Add([ordered]@{ path = $entry.path; sha256 = $hash })
    }

    return [ordered]@{
        algorithm = "SHA256"
        aggregate = Get-SourceInputDigestAggregate -Records @($records)
        fileCount = $records.Count
        files = @($records)
        excludedDirectories = @($excludedDirectoryNames + "build-*")
    }
}

function Assert-BuildEnvironment {
    param([string]$RequestedArchitecture, [string]$RequestedGenerator)

    if ($env:OS -ne "Windows_NT") {
        throw "Build-WindowsBundle.ps1 must run inside Windows PowerShell or PowerShell on Windows."
    }

    $toolPaths = [ordered]@{}
    foreach ($toolName in @("cmake.exe", "ctest.exe", "dotnet.exe")) {
        $toolPath = Get-ApplicationPath -Name $toolName
        if ([string]::IsNullOrWhiteSpace($toolPath)) {
            throw ("Required build tool was not found on PATH: {0}. Open a Developer PowerShell and install the required workload/SDK." -f $toolName)
        }
        $toolPaths[$toolName] = $toolPath
    }

    $compilerPaths = @(foreach ($compilerName in @("cl.exe", "clang-cl.exe", "clang++.exe")) {
        $compilerPath = Get-ApplicationPath -Name $compilerName
        if (-not [string]::IsNullOrWhiteSpace($compilerPath)) { $compilerPath }
    })
    if ($compilerPaths.Count -eq 0) {
        throw "No MSVC or LLVM compiler was found on PATH. Use a Visual Studio Developer PowerShell with the Desktop C++ workload."
    }

    $sdkToolPaths = @(foreach ($sdkToolName in @("rc.exe", "mt.exe")) {
        $sdkToolPath = Get-ApplicationPath -Name $sdkToolName
        if (-not [string]::IsNullOrWhiteSpace($sdkToolPath)) { $sdkToolPath }
    })
    $sdkRootAvailable = (-not [string]::IsNullOrWhiteSpace($env:WindowsSdkDir)) -and
        (Test-Path -LiteralPath $env:WindowsSdkDir -PathType Container)
    if (-not $sdkRootAvailable -and $sdkToolPaths.Count -eq 0) {
        throw "Windows SDK was not found. Use a Visual Studio Developer PowerShell with the Windows 10/11 SDK installed."
    }

    $dotnetSdkLines = @(& $toolPaths["dotnet.exe"] --list-sdks 2>$null)
    # The project targets net8.0, but a newer SDK is a valid and common
    # side-by-side build tool.  The VM currently has the .NET 9 SDK while
    # retaining the .NET 8 runtime packs, so rejecting anything except an
    # SDK whose text starts with 8.x makes the build preflight incorrect.
    $targetingSdkLines = @($dotnetSdkLines | Where-Object {
        $_ -match '^\s*(8|9|[1-9][0-9]+)\.'
    })
    if (($LASTEXITCODE -ne 0) -or ($targetingSdkLines.Count -eq 0)) {
        throw ".NET 8 or newer SDK was not found. Install a current .NET SDK before publishing the WinUI Ledge host."
    }

    $activeTargetArchitecture = [string]$env:VSCMD_ARG_TGT_ARCH
    if (-not [string]::IsNullOrWhiteSpace($activeTargetArchitecture)) {
        switch ($activeTargetArchitecture.ToLowerInvariant()) {
            "amd64" { $activeTargetArchitecture = "x64"; break }
            "x64" { $activeTargetArchitecture = "x64"; break }
            "arm64" { $activeTargetArchitecture = "ARM64"; break }
            default { $activeTargetArchitecture = $activeTargetArchitecture.ToLowerInvariant(); break }
        }
        if ($activeTargetArchitecture -ne $RequestedArchitecture) {
            throw ("Developer PowerShell targets {0}, but this bundle requests {1}. Open a matching -arch={1} shell or use a separate shell/build root." -f $activeTargetArchitecture, $RequestedArchitecture)
        }
    }

    $sdkDescription = $env:WindowsSdkDir
    if ([string]::IsNullOrWhiteSpace($sdkDescription)) { $sdkDescription = "PATH tools" }
    $targetDescription = $activeTargetArchitecture
    if ([string]::IsNullOrWhiteSpace($targetDescription)) { $targetDescription = "not declared" }
    Write-Host ("Toolchain: compiler={0}; WindowsSdkDir={1}; target={2}" -f $compilerPaths[0], $sdkDescription, $targetDescription)

    $script:toolchainMetadata = [ordered]@{
        generator = $RequestedGenerator
        targetArchitecture = $RequestedArchitecture
        developerShellTarget = $targetDescription
        compiler = $compilerPaths[0]
        cmake = $toolPaths["cmake.exe"]
        ctest = $toolPaths["ctest.exe"]
        dotnet = $toolPaths["dotnet.exe"]
        windowsSdkDir = $sdkDescription
        sdkTools = @($sdkToolPaths)
        dotnetSdks = @($dotnetSdkLines | ForEach-Object { [string]$_ })
        visualStudioVersion = if ([string]::IsNullOrWhiteSpace($env:VisualStudioVersion)) { $null } else { [string]$env:VisualStudioVersion }
        vcToolsVersion = if ([string]::IsNullOrWhiteSpace($env:VCToolsVersion)) { $null } else { [string]$env:VCToolsVersion }
        windowsSdkVersion = if ([string]::IsNullOrWhiteSpace($env:WindowsSDKVersion)) { $null } else { [string]$env:WindowsSDKVersion }
    }

    return $toolPaths
}

function Test-SameOrChildPath {
    param([string]$Root, [string]$Candidate)

    $normalizedRoot = (ConvertTo-FullPath -Path $Root).TrimEnd('\', '/')
    $normalizedCandidate = (ConvertTo-FullPath -Path $Candidate).TrimEnd('\', '/')
    return ([string]::Equals($normalizedRoot, $normalizedCandidate, [System.StringComparison]::OrdinalIgnoreCase) -or
        $normalizedCandidate.StartsWith($normalizedRoot + '\', [System.StringComparison]::OrdinalIgnoreCase))
}

function Assert-PathsDoNotOverlap {
    param(
        [string]$BuildPath,
        [string]$BundlePathValue,
        [string]$ZipPathValue
    )

    $paths = [ordered]@{
        BuildRoot = $BuildPath
        BundlePath = $BundlePathValue
        ZipPath = $ZipPathValue
    }
    $names = @($paths.Keys)
    for ($leftIndex = 0; $leftIndex -lt $names.Count; $leftIndex++) {
        for ($rightIndex = $leftIndex + 1; $rightIndex -lt $names.Count; $rightIndex++) {
            $leftName = $names[$leftIndex]
            $rightName = $names[$rightIndex]
            if ((Test-SameOrChildPath -Root $paths[$leftName] -Candidate $paths[$rightName]) -or
                (Test-SameOrChildPath -Root $paths[$rightName] -Candidate $paths[$leftName])) {
                throw ("{0} and {1} overlap. Use separate build, bundle, and zip paths so stale files cannot enter the release." -f $leftName, $rightName)
            }
        }
    }
}

function Get-CMakeCacheValue {
    param([string]$CachePath, [string]$Key)

    if (-not (Test-Path -LiteralPath $CachePath -PathType Leaf)) { return $null }
    foreach ($line in @(Get-Content -LiteralPath $CachePath -ErrorAction Stop)) {
        if ($line -match ("^{0}:[^=]*=(.*)$" -f [regex]::Escape($Key))) {
            return [string]$matches[1]
        }
    }
    return $null
}

function Assert-CMakeBuildRootCompatibility {
    param([string]$Path, [string]$RequestedGenerator, [string]$RequestedArchitecture)

    $cachePath = Join-Path $Path "CMakeCache.txt"
    if (-not (Test-Path -LiteralPath $cachePath -PathType Leaf)) { return }

    $cachedGenerator = Get-CMakeCacheValue -CachePath $cachePath -Key "CMAKE_GENERATOR"
    if (-not [string]::IsNullOrWhiteSpace($cachedGenerator) -and $cachedGenerator -ne $RequestedGenerator) {
        throw ("CMake build root {0} was generated with '{1}', but this run requests '{2}'. Choose a new -BuildRoot; the script will not delete the old tree." -f $Path, $cachedGenerator, $RequestedGenerator)
    }

    if ($RequestedGenerator -match '^Visual Studio ') {
        $cachedPlatform = Get-CMakeCacheValue -CachePath $cachePath -Key "CMAKE_GENERATOR_PLATFORM"
        if (-not [string]::IsNullOrWhiteSpace($cachedPlatform) -and $cachedPlatform -ne $RequestedArchitecture) {
            throw ("CMake build root {0} targets '{1}', but this run requests '{2}'. Choose a new -BuildRoot; the script will not delete the old tree." -f $Path, $cachedPlatform, $RequestedArchitecture)
        }
    }
}

function Get-RelativePath {
    param([string]$Root, [string]$Path)
    return ($Path.Substring($Root.Length).TrimStart('\', '/') -replace '\\', '/')
}

function Assert-ZipHasCleanRoot {
    param([string]$ArchivePath)

    Add-Type -AssemblyName System.IO.Compression.FileSystem
    $archive = [System.IO.Compression.ZipFile]::OpenRead($ArchivePath)
    try {
        $entryNames = @($archive.Entries | ForEach-Object { $_.FullName.Replace('\', '/') })
        if ($entryNames.Count -eq 0) { throw "Created zip is empty." }

        $seenNames = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::OrdinalIgnoreCase)
        foreach ($entryName in $entryNames) {
            $normalizedName = $entryName.Replace('\', '/')
            $hasRootedPrefix = ($entryName.StartsWith('/') -or $entryName -match '^[A-Za-z]:')
            $normalizedName = $normalizedName.Trim('/')
            $segments = @($normalizedName.Split('/'))
            $unsafeSegment = @($segments | Where-Object { $_ -eq '' -or $_ -eq '.' -or $_ -eq '..' }).Count -gt 0
            $hasWrapperRoot = ($segments.Count -gt 0 -and $segments[0] -like 'Ledge-WinUI3-*')
            if ([string]::IsNullOrWhiteSpace($normalizedName) -or $unsafeSegment -or $hasRootedPrefix -or $hasWrapperRoot -or (-not $seenNames.Add($normalizedName))) {
                throw ("Zip has an invalid wrapper or unsafe root entry: {0}" -f $entryName)
            }
        }

        $rootFiles = @($entryNames | Where-Object { $_ -notmatch '/$' -and $_ -notmatch '/' })
        if (-not (@($rootFiles | Where-Object { $_ -ieq "Ledge.exe" }).Count -eq 1) -or
            -not (@($rootFiles | Where-Object { $_ -ieq "LedgeNative.dll" }).Count -eq 1)) {
            throw "Zip root does not contain Ledge.exe, LedgeNative.dll, and the WinUI runtime closure."
        }
    }
    finally {
        $archive.Dispose()
    }
}

function Resolve-WinSparkle {
    param(
        [string]$WindowsRoot,
        [string]$Architecture,
        [string]$Version,
        [string]$AppcastUrl,
        [string]$EddsaPublicKey
    )

    # The update channel is only populated for a real release (a non-empty
    # appcast URL and EdDSA key). Dev / VM builds without those skip the fetch.
    $updateConfigured = (-not [string]::IsNullOrWhiteSpace($AppcastUrl)) -or
                        (-not [string]::IsNullOrWhiteSpace($EddsaPublicKey))
    if (-not $updateConfigured -or [string]::IsNullOrWhiteSpace($Version)) {
        return [ordered]@{
            configured = $false
            root = $null
            archDir = $null
            dll = $null
            tool = $null
        }
    }
    if ($AppcastUrl -match '[^ -~]') {
        throw "AppcastUrl contains non-ASCII characters; it must be a plain HTTPS URL."
    }

    $archDir = switch ($Architecture) {
        "ARM64" { "ARM64"; break }
        "x64" { "x64"; break }
        default { throw "Unsupported WinSparkle architecture: $Architecture" }
    }

    # Cache the per-architecture binaries under the (gitignored) Artifacts tree
    # so repeated builds reuse the fetch without redownloading ~27 MB.
    $cacheRoot = Join-Path $WindowsRoot ("Artifacts\.winsparkle-cache\" + $Version)
    $archRelease = Join-Path $cacheRoot ($archDir + "\Release")
    $dllPath = Join-Path $archRelease "WinSparkle.dll"
    $libPath = Join-Path $archRelease "WinSparkle.lib"
    $toolPath = Join-Path $cacheRoot "bin\winsparkle-tool.exe"

    if (-not (Test-Path -LiteralPath $dllPath -PathType Leaf) -or
        -not (Test-Path -LiteralPath $libPath -PathType Leaf) -or
        -not (Test-Path -LiteralPath $toolPath -PathType Leaf)) {
        $url = "https://github.com/vslavik/winsparkle/releases/download/v$Version/WinSparkle-$Version.zip"
        $zipPath = [System.IO.Path]::GetTempFileName() + ".zip"
        Write-Host ("Fetching WinSparkle {0} ..." -f $Version)
        Invoke-WebRequest -Uri $url -OutFile $zipPath -UseBasicParsing
        $extractRoot = Join-Path $cacheRoot "extract"
        if (Test-Path -LiteralPath $extractRoot) { Remove-Item -LiteralPath $extractRoot -Recurse -Force }
        Expand-Archive -LiteralPath $zipPath -DestinationPath $extractRoot -Force
        # Layout: WinSparkle-<ver>/{x64|ARM64}/Release/WinSparkle.{dll,lib}, bin/winsparkle-tool.exe
        $releaseBase = Join-Path $extractRoot ("WinSparkle-" + $Version)
        $srcRelease = Join-Path $releaseBase ($archDir + "\Release")
        if (-not (Test-Path -LiteralPath (Join-Path $srcRelease "WinSparkle.dll") -PathType Leaf)) {
            throw "WinSparkle release zip does not contain $archDir\Release\WinSparkle.dll (unexpected layout)."
        }
        New-Item -ItemType Directory -Path $archRelease -Force | Out-Null
        Copy-Item -LiteralPath (Join-Path $srcRelease "WinSparkle.dll") -Destination $dllPath -Force
        Copy-Item -LiteralPath (Join-Path $srcRelease "WinSparkle.lib") -Destination $libPath -Force
        $srcTool = Join-Path $releaseBase "bin\winsparkle-tool.exe"
        if (Test-Path -LiteralPath $srcTool -PathType Leaf) {
            $toolDir = Split-Path -Parent $toolPath
            New-Item -ItemType Directory -Path $toolDir -Force | Out-Null
            Copy-Item -LiteralPath $srcTool -Destination $toolPath -Force
        }
        Remove-Item -LiteralPath $zipPath -Force -ErrorAction SilentlyContinue
        Remove-Item -LiteralPath $extractRoot -Recurse -Force -ErrorAction SilentlyContinue
    }

    if (-not (Test-Path -LiteralPath $toolPath -PathType Leaf)) {
        throw "winsparkle-tool.exe not found; cannot sign the update for the appcast."
    }

    return [ordered]@{
        configured = $true
        root = $cacheRoot
        archDir = $archDir
        dll = $dllPath
        tool = $toolPath
    }
}

try {
    $BuildRoot = ConvertTo-FullPath -Path $BuildRoot
    $BundlePath = ConvertTo-FullPath -Path $BundlePath
    $ZipPath = ConvertTo-FullPath -Path $ZipPath
    if (-not [string]::IsNullOrWhiteSpace($DetoursSourceDir)) {
        $DetoursSourceDir = ConvertTo-FullPath -Path $DetoursSourceDir
    }
}
catch {
    throw ("Unable to resolve output paths: {0}" -f $_.Exception.Message)
}

if (-not (Test-Path -LiteralPath $settingsProject -PathType Leaf)) { throw "Settings project not found: $settingsProject" }
if (-not (Test-Path -LiteralPath $settingsProtocolTestsProject -PathType Leaf)) { throw "Settings protocol test project not found: $settingsProtocolTestsProject" }
if (-not (Test-Path -LiteralPath $validator -PathType Leaf)) { throw "Validator not found: $validator" }
if ($Parallel -lt 0) { throw "-Parallel must be zero or a positive integer." }
if ($Version -notmatch '^[0-9]+(\.[0-9]+){1,3}$') {
    throw "-Version must be a dotted numeric version (e.g. 0.1.0 or 1.2.3.4)."
}
if ([string]::IsNullOrWhiteSpace($DetoursSourceDir) -or
    -not (Test-Path -LiteralPath (Join-Path $DetoursSourceDir "src\detours.cpp") -PathType Leaf)) {
    throw "Pinned Detours checkout not found. Pass -DetoursSourceDir for the taskbar hook build."
}
Assert-PathsDoNotOverlap -BuildPath $BuildRoot -BundlePathValue $BundlePath -ZipPathValue $ZipPath
Ensure-OutputDoesNotExist -Path $BundlePath
Ensure-OutputDoesNotExist -Path $ZipPath

$tools = Assert-BuildEnvironment -RequestedArchitecture $Architecture -RequestedGenerator $Generator
$sourceProvenance = Get-SourceProvenance -RepositoryPath $repoRoot -CommitOverride $SourceCommit -DirtyOverride $SourceDirty
$sourceInputDigestBefore = Get-SourceInputDigest -WindowsRoot $windowsRoot
if ($sourceInputDigestBefore.fileCount -eq 0) {
    throw "No Windows source inputs were found for provenance digest."
}
Assert-CMakeBuildRootCompatibility -Path $BuildRoot -RequestedGenerator $Generator -RequestedArchitecture $Architecture

$bundleParent = Split-Path -Parent $BundlePath
$zipParent = Split-Path -Parent $ZipPath
if (-not [string]::IsNullOrWhiteSpace($bundleParent)) { New-Item -ItemType Directory -Path $bundleParent -Force | Out-Null }
if (-not [string]::IsNullOrWhiteSpace($zipParent)) { New-Item -ItemType Directory -Path $zipParent -Force | Out-Null }

# Stage beside the requested output path. This keeps a failed or interrupted
# publish from leaving a half-populated release directory that looks runnable,
# while keeping the final directory move on the same volume for atomic publish.
$stageParent = $bundleParent
if ([string]::IsNullOrWhiteSpace($stageParent)) {
    $stageParent = (Get-Location).ProviderPath
}
$stageRoot = Join-Path $stageParent (".Ledge-WindowsBundle-stage-" + [guid]::NewGuid().ToString("N"))
New-Item -ItemType Directory -Path $stageRoot -ErrorAction Stop | Out-Null
$zipStagePath = Join-Path $zipParent ((Split-Path -Leaf $ZipPath) + ".stage-" + [guid]::NewGuid().ToString("N") + ".zip")
Ensure-OutputDoesNotExist -Path $zipStagePath

try {
    $winSparkle = Resolve-WinSparkle -WindowsRoot $windowsRoot -Architecture $Architecture `
        -Version $WinSparkleVersion -AppcastUrl $AppcastUrl -EddsaPublicKey $EddsaPublicKey

    $cmakeArgs = @(
        "-S", $windowsRoot,
        "-B", $BuildRoot,
        "-G", $Generator,
        "-DLEDGE_WINDOWS_VERSION=$Version"
        "-DLEDGE_BUILD_TASKBAR_HOOK=ON"
        "-DDETOURS_SOURCE_DIR=$DetoursSourceDir"
    )
    if ($Generator -match '^Visual Studio ') {
        $cmakeArgs += @("-A", $Architecture)
    }
    if ($winSparkle.configured) {
        $cmakeArgs += @(
            "-DLEDGE_WINSPARKLE_ROOT=$($winSparkle.root)"
            "-DLEDGE_WINSPARKLE_ARCH=$($winSparkle.archDir)"
            "-DLEDGE_UPDATE_APPCAST_URL=$AppcastUrl"
            "-DLEDGE_UPDATE_EDDSA_PUB_KEY=$EddsaPublicKey"
        )
    }
    Invoke-External -FilePath $tools["cmake.exe"] -ArgumentList $cmakeArgs

    $buildArgs = @("--build", $BuildRoot, "--config", "Release")
    if ($Parallel -gt 0) { $buildArgs += @("--parallel", [string]$Parallel) }
    else { $buildArgs += "--parallel" }
    Invoke-External -FilePath $tools["cmake.exe"] -ArgumentList $buildArgs

    Invoke-External -FilePath $tools["ctest.exe"] -ArgumentList @("--test-dir", $BuildRoot, "-C", "Release", "--output-on-failure")

    Invoke-External -FilePath $tools["dotnet.exe"] -ArgumentList @(
        "restore", $settingsProtocolTestsProject
    )

    Invoke-External -FilePath $tools["dotnet.exe"] -ArgumentList @(
        "run", "--project", $settingsProtocolTestsProject,
        "-c", "Release", "--no-restore", "--no-launch-profile"
    )

    $runtimeIdentifier = "win-" + $Architecture.ToLowerInvariant()
    Invoke-External -FilePath $tools["dotnet.exe"] -ArgumentList @(
        "restore", $settingsProject,
        "-p:Platform=$Architecture",
        "-r", $runtimeIdentifier
    )

    Invoke-External -FilePath $tools["dotnet.exe"] -ArgumentList @(
        "publish", $settingsProject,
        "-c", "Release",
        "-p:Platform=$Architecture",
        "-p:Version=$Version",
        "-r", $runtimeIdentifier,
        "--self-contained", "true",
        "--no-restore",
        "-o", $stageRoot
    )

    # Exercise the real published WinUI process before the native runtime is
    # copied into the stage. This catches PRI/MUI/resource-closure failures
    # that a successful dotnet publish alone cannot detect.
    $settingsExecutable = Join-Path $stageRoot "Ledge.exe"
    if (-not (Test-Path -LiteralPath $settingsExecutable -PathType Leaf)) {
        throw "Published Ledge host executable not found: $settingsExecutable"
    }
    Invoke-External -FilePath $settingsExecutable -ArgumentList @("--validate-startup")

    $sourceInputDigestAfter = Get-SourceInputDigest -WindowsRoot $windowsRoot
    if ($sourceInputDigestBefore.aggregate -ne $sourceInputDigestAfter.aggregate) {
        throw "Windows source inputs changed during the build. Refusing to publish a bundle with an unstable source digest."
    }

    $nativeCandidatePaths = @(
        (Join-Path $BuildRoot "Native\Release\LedgeNative.exe")
        (Join-Path $BuildRoot "Native\LedgeNative.exe")
        (Join-Path $BuildRoot "Release\LedgeNative.exe")
    )
    $nativeCandidates = @($nativeCandidatePaths | Where-Object { Test-Path -LiteralPath $_ -PathType Leaf } | ForEach-Object { Get-Item -LiteralPath $_ })
    if ($nativeCandidates.Count -ne 1) {
        throw ("Expected exactly one legacy maintenance LedgeNative.exe under {0}, found {1}." -f $BuildRoot, $nativeCandidates.Count)
    }
    Copy-Item -LiteralPath $nativeCandidates[0].FullName -Destination (Join-Path $stageRoot "LedgeNative.exe") -Force

    $nativeDllCandidates = @(Get-ChildItem -LiteralPath $BuildRoot -Recurse -Filter "LedgeNative.dll" -File | Where-Object { $_.FullName -match "Release" })
    if ($nativeDllCandidates.Count -ne 1) {
        throw ("Expected exactly one Release LedgeNative.dll under {0}, found {1}. Native CMake must produce the runtime DLL." -f $BuildRoot, $nativeDllCandidates.Count)
    }
    Copy-Item -LiteralPath $nativeDllCandidates[0].FullName -Destination (Join-Path $stageRoot "LedgeNative.dll") -Force

    $hookPath = Join-Path $BuildRoot 'TaskbarHookAdapter\Release\LedgeTaskbarHook.dll'
    if (-not (Test-Path -LiteralPath $hookPath -PathType Leaf)) { throw "Missing $hookPath" }
    Copy-Item -LiteralPath $hookPath -Destination (Join-Path $stageRoot 'LedgeTaskbarHook.dll')
    $nativeProductVersion = [string]$nativeCandidates[0].VersionInfo.ProductVersion
    if ($nativeProductVersion -ne $Version) {
        throw "LedgeNative.exe ProductVersion '$nativeProductVersion' does not match requested version '$Version'."
    }

    # WinSparkle.dll is the runtime update engine; it must sit beside the exe in
    # the shipped bundle (the CMake post-build copy only targets the build tree).
    if ($winSparkle.configured) {
        if (-not (Test-Path -LiteralPath $winSparkle.dll -PathType Leaf)) {
            throw "WinSparkle.dll resolved but missing at $($winSparkle.dll)"
        }
        Copy-Item -LiteralPath $winSparkle.dll -Destination (Join-Path $stageRoot "WinSparkle.dll") -Force
    }

    $manifestRecords = New-Object System.Collections.ArrayList
    $stageFiles = @(Get-ChildItem -LiteralPath $stageRoot -Recurse -File | Sort-Object FullName)
    foreach ($file in $stageFiles) {
        $relative = Get-RelativePath -Root $stageRoot -Path $file.FullName
        $hash = (Get-FileHash -LiteralPath $file.FullName -Algorithm SHA256).Hash.ToLowerInvariant()
        [void]$manifestRecords.Add([ordered]@{
            path = $relative
            sizeBytes = [int64]$file.Length
            sha256 = $hash
        })
    }

    $manifest = [ordered]@{
        schema = "ledge.windows.bundle-manifest.v1"
        product = "Ledge"
        architecture = $Architecture
        configuration = "Release"
        generatedAtUtc = (Get-Date).ToUniversalTime().ToString("o")
        provenance = [ordered]@{
            source = $sourceProvenance
            sourceInputDigest = $sourceInputDigestBefore
            toolchain = $script:toolchainMetadata
        }
        files = @($manifestRecords)
    }
    $manifestPath = Join-Path $stageRoot "bundle.manifest.json"
    $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
    [System.IO.File]::WriteAllText($manifestPath, ($manifest | ConvertTo-Json -Depth 8), $utf8NoBom)

    & $validator -BundlePath $stageRoot -Architecture $Architecture
    if ($LASTEXITCODE -ne 0) { throw "Staged bundle validation failed." }

    # Compress the contents, not the staging directory, so extraction has a
    # clean root containing the single Ledge.exe host and native runtime DLL directly.
    $archiveInputs = @(Get-ChildItem -LiteralPath $stageRoot -Force | ForEach-Object { $_.FullName })
    Compress-Archive -Path $archiveInputs -DestinationPath $zipStagePath -CompressionLevel Optimal
    Assert-ZipHasCleanRoot -ArchivePath $zipStagePath

    # Publish only after the complete staged tree and zip pass validation. A
    # same-volume directory move is atomic and cannot overwrite an existing
    # bundle, so a failed or interrupted publish leaves the stage inspectable.
    Ensure-OutputDoesNotExist -Path $BundlePath
    [System.IO.Directory]::Move($stageRoot, $BundlePath)

    & $validator -BundlePath $BundlePath -Architecture $Architecture
    if ($LASTEXITCODE -ne 0) { throw "Final bundle validation failed after atomic publish." }

    Ensure-OutputDoesNotExist -Path $ZipPath
    [System.IO.File]::Move($zipStagePath, $ZipPath)
    $zipStagePath = $null

    Write-Host "Bundle: $BundlePath"
    Write-Host "Zip:    $ZipPath"
}
finally {
    # If publication did not move the stage, deliberately leave it in place.
    # It makes a failed build inspectable without deleting user or prior output.
    if (Test-Path -LiteralPath $stageRoot) {
        Write-Verbose "Staging directory retained at $stageRoot"
    }
    if (($null -ne $zipStagePath) -and (Test-Path -LiteralPath $zipStagePath)) {
        Write-Verbose "Staging zip retained at $zipStagePath"
    }
}
