#requires -Version 5.1

<#
.SYNOPSIS
    Validates that an unpackaged Ledge Windows bundle is complete.

.DESCRIPTION
    Checks the WinUI Ledge host, native runtime/helper, generated PRI/resources,
    .NET runtime metadata, Windows App SDK/WinUI runtime files, bundle manifest,
    hashes, entry-point layout, and the architecture of every PE exe/dll. The
    script emits exactly one JSON document and exits with code 1 when the bundle
    is incomplete or invalid.

    The script intentionally uses only Windows PowerShell 5.1-compatible APIs.

.EXAMPLE
    .\Validate-WindowsBundle.ps1 -BundlePath .\Windows\Artifacts\Ledge-WinUI3-x64 -Architecture x64
#>

[CmdletBinding()]
param(
    [Parameter(Mandatory = $true, Position = 0)]
    [string]$BundlePath,

    [ValidateSet("Auto", "x64", "ARM64")]
    [string]$Architecture = "Auto"
)

Set-StrictMode -Version 2.0

$script:ManifestName = "bundle.manifest.json"
$script:EffectiveArchitecture = "unknown"
$script:EffectiveArchitectureSource = "unresolved"

function New-Result {
    param(
        [bool]$Ok,
        [string]$ResolvedBundlePath,
        [string[]]$Errors,
        [System.Collections.ArrayList]$Checks
    )

    $missing = @($Checks | Where-Object { -not $_.present } | ForEach-Object {
        $_.relativePath
    })
    $failedChecks = @($Checks | Where-Object { -not $_.passed } | ForEach-Object {
        $_.relativePath
    })

    $status = "failed"
    if ($Ok) {
        $status = "passed"
    }

    return [ordered]@{
        schema = "ledge.windows.bundle-validation.v1"
        ok = $Ok
        status = $status
        bundlePath = $ResolvedBundlePath
        architecture = $Architecture
        effectiveArchitecture = $script:EffectiveArchitecture
        effectiveArchitectureSource = $script:EffectiveArchitectureSource
        checkedAtUtc = (Get-Date).ToUniversalTime().ToString("o")
        checks = @($Checks)
        missing = $missing
        failedChecks = $failedChecks
        errors = @($Errors)
    }
}

function Add-FileCheck {
    param(
        [System.Collections.ArrayList]$Checks,
        [string]$Category,
        [string]$RelativePath,
        [ValidateSet("file", "json")]
        [string]$Kind,
        [string]$BundleRoot
    )

    $fullPath = Join-Path -Path $BundleRoot -ChildPath $RelativePath
    $present = Test-Path -LiteralPath $fullPath -PathType Leaf
    $valid = $false
    $sizeBytes = $null
    $errorMessage = $null

    if ($present) {
        try {
            $item = Get-Item -LiteralPath $fullPath -ErrorAction Stop
            $sizeBytes = [int64]$item.Length
            $valid = ($sizeBytes -gt 0)

            if ($valid -and ($Kind -eq "json")) {
                $jsonText = Get-Content -LiteralPath $fullPath -Raw -ErrorAction Stop
                $null = $jsonText | ConvertFrom-Json -ErrorAction Stop
            }
        }
        catch {
            $valid = $false
            $errorMessage = $_.Exception.Message
        }
    }
    else {
        $errorMessage = "Required file is missing."
    }

    $check = [ordered]@{
        category = $Category
        relativePath = $RelativePath
        required = $true
        present = $present
        valid = $valid
        passed = ($present -and $valid)
        sizeBytes = $sizeBytes
    }
    if ($null -ne $errorMessage) {
        $check.error = $errorMessage
    }

    [void]$Checks.Add([pscustomobject]$check)
}

function Add-Check {
    param(
        [System.Collections.ArrayList]$Checks,
        [string]$Category,
        [string]$RelativePath,
        [bool]$Passed,
        [string]$ErrorMessage,
        [hashtable]$Details
    )

    $check = [ordered]@{
        category = $Category
        relativePath = $RelativePath
        required = $true
        present = $true
        valid = $Passed
        passed = $Passed
    }
    if ($null -ne $Details) {
        foreach ($key in $Details.Keys) { $check[$key] = $Details[$key] }
    }
    if ($null -ne $ErrorMessage) { $check.error = $ErrorMessage }
    [void]$Checks.Add([pscustomobject]$check)
}

function Test-PeFileRange {
    param(
        [int64]$FileLength,
        [int64]$Offset,
        [int64]$Size
    )

    # Use subtraction for the upper-bound check so malformed 32-bit PE fields
    # cannot wrap an offset + size calculation before it is compared.
    return (($Offset -ge 0) -and
        ($Size -ge 0) -and
        ($Offset -le $FileLength) -and
        ($Size -le ($FileLength - $Offset)))
}

function Get-PeInfo {
    param(
        [string]$Path
    )

    $stream = $null
    $reader = $null
    $result = [ordered]@{
        architecture = "unknown"
        machine = "unknown"
        dosSignature = $null
        peOffset = $null
        optionalHeaderMagic = $null
        managed = $false
        corFlags = $null
        chpeMetadata = $false
        error = $null
    }

    try {
        $stream = New-Object -TypeName System.IO.FileStream -ArgumentList @(
            $Path,
            [System.IO.FileMode]::Open,
            [System.IO.FileAccess]::Read,
            [System.IO.FileShare]::ReadWrite
        )
        $reader = New-Object -TypeName System.IO.BinaryReader -ArgumentList @($stream)

        $fileLength = [int64]$stream.Length
        if ($fileLength -lt 64) {
            throw "File is too small to be a PE executable."
        }

        $null = $stream.Seek(0, [System.IO.SeekOrigin]::Begin)
        $dosMagic = [uint16]$reader.ReadUInt16()
        $result.dosSignature = ("0x{0:X4}" -f $dosMagic)
        if ($dosMagic -ne 0x5A4D) {
            throw "DOS header signature was not found; expected MZ."
        }

        if (-not (Test-PeFileRange -FileLength $fileLength -Offset 0x3C -Size 4)) {
            throw "PE header offset field is truncated."
        }
        $null = $stream.Seek(0x3C, [System.IO.SeekOrigin]::Begin)
        $peOffset = [int64]$reader.ReadUInt32()
        $result.peOffset = $peOffset
        if (($peOffset -lt 64) -or (-not (Test-PeFileRange -FileLength $fileLength -Offset $peOffset -Size 4))) {
            throw "PE header offset is invalid or the PE signature is truncated."
        }

        $null = $stream.Seek($peOffset, [System.IO.SeekOrigin]::Begin)
        $signatureBytes = $reader.ReadBytes(4)
        if ($signatureBytes.Length -ne 4) {
            throw "PE signature is truncated."
        }
        if (($signatureBytes[0] -ne 0x50) -or
            ($signatureBytes[1] -ne 0x45) -or
            ($signatureBytes[2] -ne 0x00) -or
            ($signatureBytes[3] -ne 0x00)) {
            throw "PE signature was not found."
        }
        if (-not (Test-PeFileRange -FileLength $fileLength -Offset $peOffset -Size 24)) {
            throw "PE/COFF header is truncated."
        }

        # IMAGE_FILE_HEADER starts immediately after the four-byte PE
        # signature: Machine +4, NumberOfSections +6, and
        # SizeOfOptionalHeader +20 relative to the PE signature.
        $null = $stream.Seek($peOffset + 4, [System.IO.SeekOrigin]::Begin)
        $machineValue = [uint16]$reader.ReadUInt16()
        $result.machine = ("0x{0:X4}" -f $machineValue)
        $null = $stream.Seek($peOffset + 6, [System.IO.SeekOrigin]::Begin)
        $sectionCount = [uint16]$reader.ReadUInt16()
        $null = $stream.Seek($peOffset + 20, [System.IO.SeekOrigin]::Begin)
        $optionalHeaderSize = [uint16]$reader.ReadUInt16()
        $optionalHeaderOffset = $peOffset + 24
        $optionalHeaderEnd = $optionalHeaderOffset + $optionalHeaderSize
        if (($optionalHeaderSize -lt 2) -or
            (-not (Test-PeFileRange -FileLength $fileLength -Offset $optionalHeaderOffset -Size ([int64]$optionalHeaderSize)))) {
            throw "PE optional header is truncated or outside the file."
        }
        if ($sectionCount -eq 0) {
            throw "PE file has no section headers."
        }

        $null = $stream.Seek($optionalHeaderOffset, [System.IO.SeekOrigin]::Begin)
        $optionalMagic = [uint16]$reader.ReadUInt16()
        $result.optionalHeaderMagic = ("0x{0:X4}" -f $optionalMagic)
        $dataDirectoryOffset = $null
        $numberOfRvaAndSizesOffset = $null
        if ($optionalMagic -eq 0x10B) {
            $dataDirectoryOffset = $optionalHeaderOffset + 96
            $numberOfRvaAndSizesOffset = $optionalHeaderOffset + 92
        }
        elseif ($optionalMagic -eq 0x20B) {
            $dataDirectoryOffset = $optionalHeaderOffset + 112
            $numberOfRvaAndSizesOffset = $optionalHeaderOffset + 108
        }
        else {
            throw ("Unsupported PE optional-header magic: 0x{0:X4}." -f $optionalMagic)
        }

        $expectedOptionalMagic = $null
        switch ($machineValue) {
            0x014c {
                $result.architecture = "x86"
                $expectedOptionalMagic = 0x10B
                break
            }
            0x8664 {
                $result.architecture = "x64"
                $expectedOptionalMagic = 0x20B
                break
            }
            0xAA64 {
                $result.architecture = "ARM64"
                $expectedOptionalMagic = 0x20B
                break
            }
            0x01C4 {
                $result.architecture = "ARM"
                $expectedOptionalMagic = 0x10B
                break
            }
            default {
                $result.architecture = "unknown"
                break
            }
        }
        if (($null -ne $expectedOptionalMagic) -and ($optionalMagic -ne $expectedOptionalMagic)) {
            throw ("PE machine {0} requires optional-header magic 0x{1:X3}, found 0x{2:X3}." -f $result.machine, $expectedOptionalMagic, $optionalMagic)
        }

        if (-not (Test-PeFileRange -FileLength $optionalHeaderEnd -Offset $numberOfRvaAndSizesOffset -Size 4)) {
            throw "PE optional header does not contain NumberOfRvaAndSizes."
        }
        $null = $stream.Seek($numberOfRvaAndSizesOffset, [System.IO.SeekOrigin]::Begin)
        $numberOfRvaAndSizes = [uint32]$reader.ReadUInt32()
        if ($numberOfRvaAndSizes -gt 16) {
            throw "PE declares more than 16 data-directory entries."
        }
        $dataDirectorySize = [int64]$numberOfRvaAndSizes * 8
        if (-not (Test-PeFileRange -FileLength $optionalHeaderEnd -Offset $dataDirectoryOffset -Size $dataDirectorySize)) {
            throw "PE data-directory table is truncated."
        }

        $sectionHeaderOffset = $optionalHeaderEnd
        $sectionHeadersSize = [int64]$sectionCount * 40
        if (-not (Test-PeFileRange -FileLength $fileLength -Offset $sectionHeaderOffset -Size $sectionHeadersSize)) {
            throw "PE section headers are outside the file."
        }

        $sections = New-Object System.Collections.ArrayList
        for ($sectionIndex = 0; $sectionIndex -lt $sectionCount; $sectionIndex++) {
            $sectionOffset = $sectionHeaderOffset + ([int64]$sectionIndex * 40)
            $null = $stream.Seek($sectionOffset + 8, [System.IO.SeekOrigin]::Begin)
            $virtualSize = [int64]$reader.ReadUInt32()
            $virtualAddress = [int64]$reader.ReadUInt32()
            $sizeOfRawData = [int64]$reader.ReadUInt32()
            $pointerToRawData = [int64]$reader.ReadUInt32()
            [void]$sections.Add([pscustomobject]@{
                virtualAddress = $virtualAddress
                virtualSize = $virtualSize
                sizeOfRawData = $sizeOfRawData
                pointerToRawData = $pointerToRawData
            })
        }

        # The CLR directory is data-directory index 14. Read its RVA only
        # when the optional header explicitly contains that entry, then map
        # the RVA through the section table before reading CorFlags.
        if ($numberOfRvaAndSizes -gt 14) {
            $null = $stream.Seek($dataDirectoryOffset + (14 * 8), [System.IO.SeekOrigin]::Begin)
            $clrHeaderRva = [int64]$reader.ReadUInt32()
            $clrHeaderSize = [int64]$reader.ReadUInt32()
            if (($clrHeaderRva -ne 0) -or ($clrHeaderSize -ne 0)) {
                if (($clrHeaderRva -eq 0) -or ($clrHeaderSize -eq 0)) {
                    throw "PE CLR directory has an incomplete RVA or size."
                }

                $clrHeaderFileOffset = $null
                foreach ($section in $sections) {
                    $sectionSpan = [Math]::Max($section.virtualSize, $section.sizeOfRawData)
                    $sectionEndRva = $section.virtualAddress + $sectionSpan
                    if (($clrHeaderRva -ge $section.virtualAddress) -and ($clrHeaderRva -lt $sectionEndRva)) {
                        $delta = $clrHeaderRva - $section.virtualAddress
                        if (($delta -lt $section.sizeOfRawData) -and (($section.pointerToRawData + $delta) -lt $fileLength)) {
                            $clrHeaderFileOffset = $section.pointerToRawData + $delta
                        }
                        break
                    }
                }

                if ($null -eq $clrHeaderFileOffset) {
                    throw "PE CLR directory RVA does not map to file data."
                }
                if (($clrHeaderSize -lt 20) -or (-not (Test-PeFileRange -FileLength $fileLength -Offset $clrHeaderFileOffset -Size $clrHeaderSize))) {
                    throw "PE CLR directory is too small or outside the file."
                }

                $null = $stream.Seek($clrHeaderFileOffset, [System.IO.SeekOrigin]::Begin)
                $clrHeaderDeclaredSize = [uint32]$reader.ReadUInt32()
                if (($clrHeaderDeclaredSize -lt 20) -or ($clrHeaderDeclaredSize -gt $clrHeaderSize)) {
                    throw "PE CLR header is too small."
                }
                $null = $stream.Seek($clrHeaderFileOffset + 16, [System.IO.SeekOrigin]::Begin)
                $corFlags = [uint32]$reader.ReadUInt32()
                $result.managed = $true
                $result.corFlags = ("0x{0:X8}" -f $corFlags)

                # A managed I386 PE is architecture-neutral only when its
                # CLR flags prove AnyCPU.  32-bit-required and 32-bit-
                # preferred assemblies must not be accepted in x64/ARM64
                # bundles merely because they contain a CLR header.
                $ilOnly = (($corFlags -band 0x00000001) -ne 0)
                $requires32Bit = (($corFlags -band 0x00000002) -ne 0)
                $prefers32Bit = (($corFlags -band 0x00020000) -ne 0)
                if (($machineValue -eq 0x014c) -and $ilOnly -and (-not $requires32Bit) -and (-not $prefers32Bit)) {
                    $result.architecture = "neutral"
                }
            }
        }

        # The load-config directory is data-directory index 10. Its
        # CHPEMetadataPointer, at 0xC8 in the 64-bit layout, is what
        # distinguishes an ARM64EC/ARM64X image from a plain ARM64 one:
        # hybrid images carry x64-compatible code and are a legitimate part of
        # an x64 payload, while a plain ARM64 binary in an x64 bundle is the
        # defect this validator exists to catch. Only PE32+ is inspected —
        # ARM64EC does not exist in 32-bit form.
        if (($optionalMagic -eq 0x20B) -and ($numberOfRvaAndSizes -gt 10)) {
            $null = $stream.Seek($dataDirectoryOffset + (10 * 8), [System.IO.SeekOrigin]::Begin)
            $loadConfigRva = [int64]$reader.ReadUInt32()
            $loadConfigSize = [int64]$reader.ReadUInt32()
            if (($loadConfigRva -ne 0) -and ($loadConfigSize -ge 4)) {
                $loadConfigFileOffset = $null
                foreach ($section in $sections) {
                    $sectionSpan = [Math]::Max($section.virtualSize, $section.sizeOfRawData)
                    $sectionEndRva = $section.virtualAddress + $sectionSpan
                    if (($loadConfigRva -ge $section.virtualAddress) -and ($loadConfigRva -lt $sectionEndRva)) {
                        $delta = $loadConfigRva - $section.virtualAddress
                        if (($delta -lt $section.sizeOfRawData) -and (($section.pointerToRawData + $delta) -lt $fileLength)) {
                            $loadConfigFileOffset = $section.pointerToRawData + $delta
                        }
                        break
                    }
                }

                # A load-config directory that does not map to file data is not
                # treated as an error here: it says nothing about the machine
                # type, and the architecture check below stays strict either way.
                if ($null -ne $loadConfigFileOffset) {
                    $chpeFieldOffset = $loadConfigFileOffset + 0xC8
                    if (Test-PeFileRange -FileLength $fileLength -Offset $loadConfigFileOffset -Size 4) {
                        $null = $stream.Seek($loadConfigFileOffset, [System.IO.SeekOrigin]::Begin)
                        $loadConfigDeclaredSize = [int64][uint32]$reader.ReadUInt32()
                        $available = [Math]::Min($loadConfigDeclaredSize, $loadConfigSize)
                        if (($available -ge 0xD0) -and
                            (Test-PeFileRange -FileLength $fileLength -Offset $chpeFieldOffset -Size 8)) {
                            $null = $stream.Seek($chpeFieldOffset, [System.IO.SeekOrigin]::Begin)
                            if ([uint64]$reader.ReadUInt64() -ne 0) {
                                $result.chpeMetadata = $true
                            }
                        }
                    }
                }
            }
        }
        if (($machineValue -eq 0xAA64) -and $result.chpeMetadata) {
            $result.architecture = "ARM64EC"
        }
    }
    catch {
        $result.error = $_.Exception.Message
    }
    finally {
        if ($null -ne $reader) {
            $reader.Dispose()
        }
        elseif ($null -ne $stream) {
            $stream.Dispose()
        }
    }

    return [pscustomobject]$result
}

function Resolve-EffectiveArchitecture {
    param(
        [string]$BundleRoot,
        [string]$RequestedArchitecture
    )

    $resolution = [ordered]@{
        architecture = "unknown"
        source = "unresolved"
        evidence = $null
        manifestArchitecture = $null
        manifestError = $null
        stableEntryArchitecture = $null
        stableEntryError = $null
    }

    if ($RequestedArchitecture -ne "Auto") {
        $resolution.architecture = $RequestedArchitecture
        $resolution.source = "explicit"
        $resolution.evidence = "-Architecture"
        return [pscustomobject]$resolution
    }

    $manifestPath = Join-Path -Path $BundleRoot -ChildPath $script:ManifestName
    if (Test-Path -LiteralPath $manifestPath -PathType Leaf) {
        try {
            $manifest = Get-Content -LiteralPath $manifestPath -Raw -ErrorAction Stop | ConvertFrom-Json -ErrorAction Stop
            if (($null -ne $manifest) -and ($null -ne $manifest.PSObject.Properties["architecture"])) {
                $resolution.manifestArchitecture = [string]$manifest.architecture
            }
            else {
                $resolution.manifestError = "Manifest architecture is missing."
            }
        }
        catch {
            $resolution.manifestError = $_.Exception.Message
        }
    }
    else {
        $resolution.manifestError = "Bundle manifest is missing."
    }

    $stableEntryPath = Join-Path -Path $BundleRoot -ChildPath "Ledge.exe"
    if (Test-Path -LiteralPath $stableEntryPath -PathType Leaf) {
        $stableEntryInfo = Get-PeInfo -Path $stableEntryPath
        $resolution.stableEntryArchitecture = $stableEntryInfo.architecture
        $resolution.stableEntryError = $stableEntryInfo.error
        if ($null -eq $resolution.stableEntryError -and
            @("x64", "ARM64") -contains $resolution.stableEntryArchitecture) {
            # The manifest is the declarative source of truth when it carries a
            # valid architecture.  The WinUI host is the stable fallback and
            # also serves as an independent consistency check below.
            if (@("x64", "ARM64") -contains $resolution.manifestArchitecture) {
                $resolution.architecture = [string]$resolution.manifestArchitecture
                $resolution.source = "manifest"
                $resolution.evidence = $script:ManifestName
            }
            else {
                $resolution.architecture = [string]$resolution.stableEntryArchitecture
                $resolution.source = "stable-entry"
                $resolution.evidence = "Ledge.exe"
            }
        }
    }
    else {
        $resolution.stableEntryError = "Stable Ledge host entry is missing."
    }

    if ($resolution.source -eq "unresolved" -and
        @("x64", "ARM64") -contains $resolution.manifestArchitecture) {
        $resolution.architecture = [string]$resolution.manifestArchitecture
        $resolution.source = "manifest"
        $resolution.evidence = $script:ManifestName
    }

    return [pscustomobject]$resolution
}

function Test-ArchitectureCompatibility {
    param(
        [string]$ActualArchitecture,
        [string]$ExpectedArchitecture,
        # ARM64EC/ARM64X dependencies are accepted only in the whole-bundle
        # sweep. The entry points stay strict: an ARM64EC Ledge.exe runs
        # on ARM64 Windows and not on an Intel machine, which is exactly the
        # mistake an x64 bundle must not be able to ship.
        [switch]$AllowHybrid
    )

    if (@("x64", "ARM64") -notcontains $ExpectedArchitecture) {
        return $false
    }

    # CLR AnyCPU assemblies are reported as neutral.  Keep that existing
    # compatibility for both explicit and Auto target architectures; native
    # entry points are separately required to be target-specific.
    if (($ActualArchitecture -eq $ExpectedArchitecture) -or ($ActualArchitecture -eq "neutral")) {
        return $true
    }

    # The Windows App SDK's own x64 payload contains one ARM64EC sibling
    # (Microsoft.Windows.Workloads.Resources_ec.dll) next to the plain x64
    # file. It is selected by the loader only when an x64 process runs on
    # ARM64 Windows, so its presence does not make the bundle unusable on an
    # Intel machine, and rejecting it blocked every x64 bundle.
    return ($AllowHybrid.IsPresent -and ($ActualArchitecture -eq "ARM64EC"))
}

function Add-ArchitectureResolutionCheck {
    param(
        [System.Collections.ArrayList]$Checks,
        [string]$RequestedArchitecture,
        [object]$Resolution
    )

    $effectiveArchitecture = [string]$Resolution.architecture
    $effectiveValid = @("x64", "ARM64") -contains $effectiveArchitecture
    $manifestValid = @("x64", "ARM64") -contains [string]$Resolution.manifestArchitecture
    $stableEntryValid = @("x64", "ARM64") -contains [string]$Resolution.stableEntryArchitecture
    $anchorsAgree = $true
    if ($manifestValid -and $stableEntryValid) {
        $anchorsAgree = ([string]$Resolution.manifestArchitecture -eq [string]$Resolution.stableEntryArchitecture)
    }
    $passed = ($effectiveValid -and $anchorsAgree)
    $message = $null
    if (-not $passed) {
        if (-not $effectiveValid) {
            $message = "Unable to derive a single effective x64 or ARM64 bundle architecture from the manifest or stable native entry."
        }
        else {
            $message = "Manifest architecture and stable native entry architecture disagree."
        }
    }

    $relativePath = "architecture"
    if ($Resolution.source -eq "manifest") { $relativePath = $script:ManifestName }
    elseif ($Resolution.source -eq "stable-entry") { $relativePath = "Ledge.exe" }
    Add-Check -Checks $Checks -Category "architecture-resolution" -RelativePath $relativePath -Passed $passed -ErrorMessage $message -Details @{
        requested = $RequestedArchitecture
        effective = $effectiveArchitecture
        source = [string]$Resolution.source
        evidence = [string]$Resolution.evidence
        manifestArchitecture = [string]$Resolution.manifestArchitecture
        stableEntryArchitecture = [string]$Resolution.stableEntryArchitecture
        anchorsAgree = $anchorsAgree
        manifestError = [string]$Resolution.manifestError
        stableEntryError = [string]$Resolution.stableEntryError
    }
}

function Add-ExecutableArchitectureCheck {
    param(
        [System.Collections.ArrayList]$Checks,
        [string]$RelativePath,
        [string]$BundleRoot,
        [string]$ExpectedArchitecture,
        [ValidateSet("Any", "Managed", "Native")]
        [string]$Kind = "Any"
    )

    $fullPath = Join-Path -Path $BundleRoot -ChildPath $RelativePath
    $present = Test-Path -LiteralPath $fullPath -PathType Leaf
    $actualArchitecture = "unknown"
    $machine = "unknown"
    $dosSignature = $null
    $peOffset = $null
    $optionalHeaderMagic = $null
    $managed = $false
    $corFlags = $null
    $errorMessage = $null

    if ($present) {
        $peInfo = Get-PeInfo -Path $fullPath
        $actualArchitecture = $peInfo.architecture
        $machine = $peInfo.machine
        $dosSignature = $peInfo.dosSignature
        $peOffset = $peInfo.peOffset
        $optionalHeaderMagic = $peInfo.optionalHeaderMagic
        $managed = $peInfo.managed
        $corFlags = $peInfo.corFlags
        $errorMessage = $peInfo.error
    }
    else {
        $errorMessage = "Required executable is missing."
    }

    $matchesExpected = Test-ArchitectureCompatibility -ActualArchitecture $actualArchitecture -ExpectedArchitecture $ExpectedArchitecture
    if (($Kind -eq "Managed") -and (-not $managed)) {
        $matchesExpected = $false
        if ($null -eq $errorMessage) { $errorMessage = "Expected a managed PE assembly." }
    }
    elseif (($Kind -eq "Native") -and $managed) {
        $matchesExpected = $false
        if ($null -eq $errorMessage) { $errorMessage = "Expected a native PE executable." }
    }
    if (($null -ne $errorMessage) -and $present) {
        $matchesExpected = $false
    }
    if (-not $matchesExpected -and ($null -eq $errorMessage)) {
        if (@("x64", "ARM64") -notcontains $ExpectedArchitecture) {
            $errorMessage = "Effective bundle architecture is unavailable; cannot validate PE architecture."
        }
        else {
            $errorMessage = "Expected $ExpectedArchitecture-compatible PE but detected $actualArchitecture."
        }
    }

    $check = [ordered]@{
        category = "architecture"
        relativePath = $RelativePath
        required = $true
        present = $present
        valid = $matchesExpected
        passed = ($present -and $matchesExpected)
        expected = $ExpectedArchitecture
        expectedKind = $Kind
        actual = $actualArchitecture
        machine = $machine
        dosSignature = $dosSignature
        peOffset = $peOffset
        optionalHeaderMagic = $optionalHeaderMagic
        managed = $managed
        corFlags = $corFlags
    }
    if ($null -ne $errorMessage) {
        $check.error = $errorMessage
    }

    [void]$Checks.Add([pscustomobject]$check)
}

function Add-AllPeArchitectureChecks {
    param(
        [System.Collections.ArrayList]$Checks,
        [string]$BundleRoot,
        [string]$ExpectedArchitecture
    )

    $peFiles = @(Get-ChildItem -LiteralPath $BundleRoot -Recurse -File -ErrorAction SilentlyContinue |
        Where-Object { $_.Extension -match '^\.(exe|dll)$' } |
        Sort-Object FullName)
    foreach ($file in $peFiles) {
        $relative = $file.FullName.Substring($BundleRoot.Length).TrimStart('\', '/') -replace '\\', '/'
        $peInfo = Get-PeInfo -Path $file.FullName
        $actual = $peInfo.architecture
        $passed = ($null -eq $peInfo.error) -and (Test-ArchitectureCompatibility -ActualArchitecture $actual -ExpectedArchitecture $ExpectedArchitecture -AllowHybrid)
        $message = $null
        if ($null -ne $peInfo.error) { $message = $peInfo.error }
        elseif (-not $passed) {
            if (@("x64", "ARM64") -notcontains $ExpectedArchitecture) {
                $message = "Effective bundle architecture is unavailable; cannot validate PE architecture."
            }
            else {
                $message = "Expected $ExpectedArchitecture-compatible PE but detected $actual."
            }
        }
        Add-Check -Checks $Checks -Category "architecture-all-pe" -RelativePath $relative -Passed $passed -ErrorMessage $message -Details @{
            actual = $actual
            machine = $peInfo.machine
            dosSignature = $peInfo.dosSignature
            peOffset = $peInfo.peOffset
            optionalHeaderMagic = $peInfo.optionalHeaderMagic
            chpeMetadata = $peInfo.chpeMetadata
            managed = $peInfo.managed
            corFlags = $peInfo.corFlags
            sizeBytes = [int64]$file.Length
        }
    }
}

function Add-EntryPointLayoutChecks {
    param(
        [System.Collections.ArrayList]$Checks,
        [string]$BundleRoot
    )

    foreach ($entryPoint in @("Ledge.exe", "LedgeNative.dll", "LedgeNative.exe")) {
        $matches = @(Get-ChildItem -LiteralPath $BundleRoot -Recurse -File -Filter $entryPoint -ErrorAction SilentlyContinue)
        $rootPath = Join-Path $BundleRoot $entryPoint
        $rootCount = @($matches | Where-Object { $_.FullName -eq $rootPath }).Count
        $passed = ($matches.Count -eq 1 -and $rootCount -eq 1)
        $message = $null
        if (-not $passed) {
            $locations = @($matches | ForEach-Object { $_.FullName.Substring($BundleRoot.Length).TrimStart('\', '/') -replace '\\', '/' })
            $message = "$entryPoint must occur exactly once at the bundle root. Found: $($locations -join ', ')"
        }
        Add-Check -Checks $Checks -Category "entry-point-layout" -RelativePath $entryPoint -Passed $passed -ErrorMessage $message -Details @{ count = $matches.Count; rootCount = $rootCount }
    }
}

function Test-ManifestProperty {
    param(
        [object]$Object,
        [string]$Name
    )

    return ($null -ne $Object -and $null -ne $Object.PSObject.Properties[$Name])
}

function ConvertTo-CanonicalSourceRelativePath {
    param([string]$Path)

    if ([string]::IsNullOrWhiteSpace($Path)) {
        throw "Source digest path cannot be empty."
    }

    # Keep this rule identical to Build-WindowsBundle.ps1. Digest paths are
    # workspace-relative, slash-separated paths and are validated lexically
    # so the result is stable regardless of the host path implementation.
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

function ConvertTo-CanonicalBundleRelativePath {
    param([string]$Path)

    if ([string]::IsNullOrWhiteSpace($Path)) {
        throw "Bundle manifest path cannot be empty."
    }

    # Bundle paths are generated with forward slashes and are always relative
    # to the bundle root. Keep the check lexical so a path cannot escape the
    # root through a drive, UNC prefix, alternate separator, or dot segment.
    $canonical = $Path.Replace('\', '/')
    if ($canonical -ne $Path -or
        $canonical.StartsWith('/') -or
        $canonical -match '^[A-Za-z]:' -or
        $canonical.Contains(':') -or
        $canonical.Contains("`r") -or
        $canonical.Contains("`n")) {
        throw ("Bundle manifest path is not canonical: {0}" -f $Path)
    }

    $segments = @($canonical.Split('/'))
    foreach ($segment in $segments) {
        if ([string]::IsNullOrWhiteSpace($segment) -or $segment -eq '.' -or $segment -eq '..') {
            throw ("Bundle manifest path is not canonical: {0}" -f $Path)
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

function Add-ProvenanceChecks {
    param(
        [System.Collections.ArrayList]$Checks,
        [object]$Manifest
    )

    $provenance = if (Test-ManifestProperty -Object $Manifest -Name "provenance") { $Manifest.provenance } else { $null }
    $source = if (Test-ManifestProperty -Object $provenance -Name "source") { $provenance.source } else { $null }
    $digest = if (Test-ManifestProperty -Object $provenance -Name "sourceInputDigest") { $provenance.sourceInputDigest } else { $null }
    $toolchain = if (Test-ManifestProperty -Object $provenance -Name "toolchain") { $provenance.toolchain } else { $null }

    $sourceProvider = if (Test-ManifestProperty -Object $source -Name "provider") { [string]$source.provider } else { $null }
    $sourceStatus = if (Test-ManifestProperty -Object $source -Name "status") { [string]$source.status } else { $null }
    $commit = if (Test-ManifestProperty -Object $source -Name "commit") { $source.commit } else { $null }
    $dirty = if (Test-ManifestProperty -Object $source -Name "dirty") { $source.dirty } else { $null }
    $untracked = if (Test-ManifestProperty -Object $source -Name "untracked") { $source.untracked } else { $null }
    $reproducibility = if (Test-ManifestProperty -Object $source -Name "reproducibility") { [string]$source.reproducibility } else { $null }

    $commitPresent = ($null -ne $commit)
    $commitValid = ($null -eq $commit -or ([string]$commit -match '^[0-9a-fA-F]{40}$'))
    $commitIsFull = ($commitValid -and $commitPresent)
    $dirtyValid = ($null -eq $dirty -or $dirty -is [bool])
    $untrackedValid = ($null -eq $untracked -or $untracked -is [bool])
    $providerValid = @("git", "caller-override", "unavailable") -contains $sourceProvider
    $statusValid = @("git-clean", "git-dirty", "caller-override", "unknown") -contains $sourceStatus
    $dirtyIsFalse = ($dirty -is [bool] -and -not [bool]$dirty)
    $reproducibilitySemanticsValid = $false
    switch ($reproducibility) {
        "commit-pinned" {
            $reproducibilitySemanticsValid = ($sourceProvider -eq "git" -and $sourceStatus -eq "git-clean" -and $commitIsFull -and $dirtyIsFalse -and $untracked -is [bool] -and -not [bool]$untracked)
        }
        "commit-pinned-status-unverified" {
            $reproducibilitySemanticsValid = ($commitIsFull -and $dirtyIsFalse)
        }
        "clean-status-unverified" {
            # A clean status without a commit identifies a status claim only;
            # it must never be accepted as a commit-pinned build.
            $reproducibilitySemanticsValid = ((-not $commitPresent) -and $dirtyIsFalse)
        }
        "development-build" {
            $reproducibilitySemanticsValid = ($sourceProvider -ne "unavailable" -and -not $dirtyIsFalse)
        }
        "not-reproducible" {
            $reproducibilitySemanticsValid = ($sourceProvider -eq "unavailable" -and $sourceStatus -eq "unknown" -and $null -eq $commit -and $null -eq $dirty)
        }
        default {
            $reproducibilitySemanticsValid = $false
        }
    }
    $sourceValid = ($null -ne $source -and $providerValid -and $statusValid -and $commitValid -and $dirtyValid -and $untrackedValid -and $reproducibilitySemanticsValid)
    Add-Check -Checks $Checks -Category "provenance-source" -RelativePath $script:ManifestName -Passed $sourceValid -ErrorMessage $(if ($sourceValid) { $null } else { "Manifest provenance.source is missing or has invalid provider/status/commit fields or inconsistent reproducibility semantics." }) -Details @{
        provider = $sourceProvider
        status = $sourceStatus
        commitPresent = $commitPresent
        commitIsFull = $commitIsFull
        dirty = $dirty
        untracked = $untracked
        reproducibility = $reproducibility
        reproducibilitySemanticsValid = $reproducibilitySemanticsValid
    }

    $digestAggregate = if (Test-ManifestProperty -Object $digest -Name "aggregate") { [string]$digest.aggregate } else { $null }
    $digestAlgorithm = if (Test-ManifestProperty -Object $digest -Name "algorithm") { [string]$digest.algorithm } else { $null }
    $digestFiles = if (Test-ManifestProperty -Object $digest -Name "files") { @($digest.files) } else { @() }
    $digestFileCountRaw = if (Test-ManifestProperty -Object $digest -Name "fileCount") { $digest.fileCount } else { $null }
    $digestFileCount = $null
    $digestFileCountValid = $false
    if ($null -ne $digestFileCountRaw) {
        try {
            $digestFileCount = [decimal]$digestFileCountRaw
            $digestFileCountValid = ($digestFileCount -ge 1 -and [decimal]::Truncate($digestFileCount) -eq $digestFileCount)
        }
        catch {
            $digestFileCountValid = $false
        }
    }

    $digestPathsCanonical = $true
    $digestPathsUnique = $true
    $digestPathsSorted = $true
    $digestHashesValid = $true
    $digestErrors = New-Object 'System.Collections.Generic.List[string]'
    $digestPathSet = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::OrdinalIgnoreCase)
    $normalizedDigestRecords = New-Object System.Collections.ArrayList
    $canonicalPaths = New-Object System.Collections.ArrayList
    foreach ($record in @($digestFiles)) {
        $recordPathValue = if (Test-ManifestProperty -Object $record -Name "path") { $record.path } else { $null }
        $recordHashValue = if (Test-ManifestProperty -Object $record -Name "sha256") { $record.sha256 } else { $null }
        $recordPath = if ($null -ne $recordPathValue) { [string]$recordPathValue } else { "" }
        $recordHash = if ($null -ne $recordHashValue) { [string]$recordHashValue } else { "" }
        try {
            $canonicalPath = ConvertTo-CanonicalSourceRelativePath -Path $recordPath
            if ($recordPath -ne $canonicalPath) {
                $digestPathsCanonical = $false
                [void]$digestErrors.Add(("Path is not in canonical form: {0}" -f $recordPath))
            }
            if (-not $digestPathSet.Add($canonicalPath)) {
                $digestPathsUnique = $false
                [void]$digestErrors.Add(("Path is listed more than once: {0}" -f $canonicalPath))
            }
            [void]$canonicalPaths.Add($canonicalPath)
            if ($recordHash -notmatch '^[0-9a-f]{64}$') {
                $digestHashesValid = $false
                [void]$digestErrors.Add(("SHA-256 is not canonical lowercase hexadecimal: {0}" -f $canonicalPath))
            }
            [void]$normalizedDigestRecords.Add([pscustomobject]@{ path = $canonicalPath; sha256 = $recordHash })
        }
        catch {
            $digestPathsCanonical = $false
            [void]$digestErrors.Add($_.Exception.Message)
        }
    }

    $sortedCanonicalPaths = @($canonicalPaths | Sort-Object)
    if ($sortedCanonicalPaths.Count -ne $canonicalPaths.Count) {
        $digestPathsSorted = $false
    }
    else {
        for ($pathIndex = 0; $pathIndex -lt $canonicalPaths.Count; $pathIndex++) {
            if ([string]$canonicalPaths[$pathIndex] -ne [string]$sortedCanonicalPaths[$pathIndex]) {
                $digestPathsSorted = $false
                break
            }
        }
    }
    if (-not $digestPathsSorted) {
        [void]$digestErrors.Add("Source digest paths are not sorted by the Build canonical path order.")
    }

    $digestRecordCount = @($digestFiles).Count
    $recomputedAggregate = $null
    $aggregateMatches = $false
    if ($null -ne $digest -and $digestAlgorithm -eq "SHA256" -and $digestAggregate -match '^[0-9a-f]{64}$' -and $digestFileCountValid -and $digestFileCount -eq $digestRecordCount -and $digestPathsCanonical -and $digestPathsUnique -and $digestPathsSorted -and $digestHashesValid) {
        try {
            $recomputedAggregate = Get-SourceInputDigestAggregate -Records @($normalizedDigestRecords)
            $aggregateMatches = ($recomputedAggregate -eq $digestAggregate)
            if (-not $aggregateMatches) {
                [void]$digestErrors.Add("Source digest aggregate does not match the canonical path/hash records.")
            }
        }
        catch {
            [void]$digestErrors.Add($_.Exception.Message)
        }
    }
    else {
        [void]$digestErrors.Add("Source digest records are not valid enough to recompute the aggregate.")
    }

    $digestValid = ($null -ne $digest -and $digestAlgorithm -eq "SHA256" -and $digestAggregate -match '^[0-9a-f]{64}$' -and $digestFileCountValid -and $digestFileCount -eq $digestRecordCount -and $digestPathsCanonical -and $digestPathsUnique -and $digestPathsSorted -and $digestHashesValid -and $aggregateMatches)
    Add-Check -Checks $Checks -Category "provenance-source-digest" -RelativePath $script:ManifestName -Passed $digestValid -ErrorMessage $(if ($digestValid) { $null } else { "Manifest provenance.sourceInputDigest is missing, non-canonical, inconsistent, or does not match its recomputed aggregate." }) -Details @{
        algorithm = $digestAlgorithm
        aggregate = $digestAggregate
        recomputedAggregate = $recomputedAggregate
        fileCount = $digestFileCountRaw
        recordCount = $digestRecordCount
        pathsCanonical = $digestPathsCanonical
        pathsUnique = $digestPathsUnique
        pathsSorted = $digestPathsSorted
        hashesCanonical = $digestHashesValid
        aggregateMatches = $aggregateMatches
        errors = @($digestErrors)
    }

    $toolchainRequired = @("generator", "targetArchitecture", "compiler", "cmake", "ctest", "dotnet", "windowsSdkDir", "dotnetSdks")
    $missingToolchainFields = @($toolchainRequired | Where-Object {
        (-not (Test-ManifestProperty -Object $toolchain -Name $_)) -or
        ($null -eq $toolchain.$_) -or
        (($toolchain.$_ -is [string]) -and [string]::IsNullOrWhiteSpace([string]$toolchain.$_))
    })
    $missingToolchainFieldCount = @($missingToolchainFields).Count
    $toolchainArchitecture = if (Test-ManifestProperty -Object $toolchain -Name "targetArchitecture") { [string]$toolchain.targetArchitecture } else { $null }
    $toolchainArchitectureValid = ($toolchainArchitecture -eq [string]$Manifest.architecture)
    $dotnetSdksValid = ($null -ne $toolchain -and (Test-ManifestProperty -Object $toolchain -Name "dotnetSdks") -and @($toolchain.dotnetSdks).Count -gt 0 -and @($toolchain.dotnetSdks | Where-Object { [string]::IsNullOrWhiteSpace([string]$_) }).Count -eq 0)
    $toolchainValid = ($null -ne $toolchain -and $missingToolchainFieldCount -eq 0 -and $dotnetSdksValid -and $toolchainArchitectureValid)
    Add-Check -Checks $Checks -Category "provenance-toolchain" -RelativePath $script:ManifestName -Passed $toolchainValid -ErrorMessage $(if ($toolchainValid) { $null } else { "Manifest provenance.toolchain is missing required build-environment fields or does not match the bundle architecture." }) -Details @{ missing = @($missingToolchainFields); targetArchitecture = $toolchainArchitecture; targetArchitectureMatches = $toolchainArchitectureValid; dotnetSdksValid = $dotnetSdksValid }
}

function Add-ManifestChecks {
    param(
        [System.Collections.ArrayList]$Checks,
        [string]$BundleRoot,
        [string]$ExpectedArchitecture
    )

    $manifestPath = Join-Path $BundleRoot $script:ManifestName
    if (-not (Test-Path -LiteralPath $manifestPath -PathType Leaf)) {
        Add-Check -Checks $Checks -Category "manifest" -RelativePath $script:ManifestName -Passed $false -ErrorMessage "Bundle manifest is missing." -Details $null
        return
    }

    try {
        $manifest = Get-Content -LiteralPath $manifestPath -Raw -ErrorAction Stop | ConvertFrom-Json -ErrorAction Stop
        $manifestArchitecture = [string]$manifest.architecture
        $manifestArchitectureValid = (@("x64", "ARM64") -contains $manifestArchitecture)
        $architectureMatches = ($manifestArchitecture -eq $ExpectedArchitecture)
        $manifestValid = ($manifest.schema -eq "ledge.windows.bundle-manifest.v1" -and $manifestArchitectureValid -and $architectureMatches -and $null -ne $manifest.files)
        Add-Check -Checks $Checks -Category "manifest" -RelativePath $script:ManifestName -Passed $manifestValid -ErrorMessage $(if ($manifestValid) { $null } else { "Manifest schema or architecture is invalid." }) -Details @{ architecture = $manifestArchitecture; expectedArchitecture = $ExpectedArchitecture; files = @($manifest.files).Count }
        if (-not $manifestValid) { return }

        Add-ProvenanceChecks -Checks $Checks -Manifest $manifest

        $listed = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::OrdinalIgnoreCase)
        foreach ($record in @($manifest.files)) {
            $rawRelative = [string]$record.path
            $relative = $rawRelative.Replace('\', '/')
            try {
                $relative = ConvertTo-CanonicalBundleRelativePath -Path $rawRelative
                if ($relative -eq $script:ManifestName) {
                    throw "Bundle manifest cannot list itself as a payload file."
                }
            }
            catch {
                Add-Check -Checks $Checks -Category "manifest-entry" -RelativePath $relative -Passed $false -ErrorMessage $_.Exception.Message -Details @{ canonical = $false }
                continue
            }
            if (-not $listed.Add($relative)) {
                Add-Check -Checks $Checks -Category "manifest-entry" -RelativePath $relative -Passed $false -ErrorMessage "Manifest lists the path more than once." -Details @{ canonical = $true }
                continue
            }
            $fullPath = Join-Path $BundleRoot ($relative -replace '/', '\')
            $exists = Test-Path -LiteralPath $fullPath -PathType Leaf
            $hash = $null
            $size = $null
            if ($exists) {
                $item = Get-Item -LiteralPath $fullPath
                $size = [int64]$item.Length
                $hash = (Get-FileHash -LiteralPath $fullPath -Algorithm SHA256).Hash.ToLowerInvariant()
            }
            $passed = ($exists -and $size -eq [int64]$record.sizeBytes -and $hash -eq ([string]$record.sha256).ToLowerInvariant())
            Add-Check -Checks $Checks -Category "hash" -RelativePath $relative -Passed $passed -ErrorMessage $(if ($passed) { $null } else { "Manifest size or SHA-256 does not match the bundle." }) -Details @{ expectedSha256 = [string]$record.sha256; actualSha256 = $hash; expectedSizeBytes = [int64]$record.sizeBytes; actualSizeBytes = $size }
        }

        $actualFiles = @(Get-ChildItem -LiteralPath $BundleRoot -Recurse -File | ForEach-Object { $_.FullName.Substring($BundleRoot.Length).TrimStart('\', '/') -replace '\\', '/' } | Where-Object { $_ -ne $script:ManifestName })
        foreach ($extra in @($actualFiles | Where-Object { -not $listed.Contains($_) })) {
            Add-Check -Checks $Checks -Category "manifest-coverage" -RelativePath $extra -Passed $false -ErrorMessage "File is not listed in the bundle manifest." -Details $null
        }
    }
    catch {
        Add-Check -Checks $Checks -Category "manifest" -RelativePath $script:ManifestName -Passed $false -ErrorMessage $_.Exception.Message -Details $null
    }
}

function Add-DotNetRuntimeClosureChecks {
    param(
        [System.Collections.ArrayList]$Checks,
        [string]$BundleRoot,
        [string]$ExpectedArchitecture
    )

    $depsRelativePath = "Ledge.deps.json"
    $depsPath = Join-Path $BundleRoot $depsRelativePath
    $missingAssets = New-Object 'System.Collections.Generic.List[string]'
    $assetPaths = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::OrdinalIgnoreCase)
    $runtimeIdentifiers = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::OrdinalIgnoreCase)
    $runtimeTargetName = $null
    $expectedRid = $null
    $targetRid = $null
    $runtimeAssetCount = 0
    $nativeAssetCount = 0
    $runtimePackFound = $false

    try {
        if (-not (Test-Path -LiteralPath $depsPath -PathType Leaf)) {
            throw "Required .NET dependency graph is missing."
        }

        $deps = Get-Content -LiteralPath $depsPath -Raw -ErrorAction Stop | ConvertFrom-Json -ErrorAction Stop
        $runtimeTargetProperty = $deps.PSObject.Properties["runtimeTarget"]
        $targetsProperty = $deps.PSObject.Properties["targets"]
        if (($null -eq $runtimeTargetProperty) -or ($null -eq $targetsProperty)) {
            throw ".NET dependency graph is missing runtimeTarget or targets."
        }

        $runtimeTarget = $runtimeTargetProperty.Value
        $runtimeTargetName = [string]$runtimeTarget.name
        if ($runtimeTargetName -match "/(win-(x64|arm64))$") {
            $targetRid = [string]$matches[1]
            [void]$runtimeIdentifiers.Add($targetRid)
        }
        if (@("x64", "ARM64") -contains $ExpectedArchitecture) {
            $expectedRid = "win-" + $ExpectedArchitecture.ToLowerInvariant()
        }

        $targetProperties = @($targetsProperty.Value.PSObject.Properties | Where-Object { $_.Name -eq $runtimeTargetName })
        if ($targetProperties.Count -ne 1) {
            throw (".NET dependency graph does not contain the selected target: {0}." -f $runtimeTargetName)
        }

        foreach ($targetProperty in @($targetsProperty.Value.PSObject.Properties)) {
            if ([string]$targetProperty.Name -match "(win-(x64|arm64))") {
                [void]$runtimeIdentifiers.Add(([string]$matches[1]).ToLowerInvariant())
            }
        }

        $selectedTarget = $targetProperties[0].Value
        foreach ($libraryProperty in @($selectedTarget.PSObject.Properties)) {
            if ([string]$libraryProperty.Name -match "(win-(x64|arm64))") {
                [void]$runtimeIdentifiers.Add(([string]$matches[1]).ToLowerInvariant())
            }
            $libraryTarget = $libraryProperty.Value
            foreach ($assetKind in @("runtime", "native")) {
                $assetProperty = $libraryTarget.PSObject.Properties[$assetKind]
                if ($null -eq $assetProperty) { continue }

                foreach ($assetPropertyEntry in @($assetProperty.Value.PSObject.Properties)) {
                    $assetPath = [string]$assetPropertyEntry.Name
                    if ($assetPath -match "(?:^|/)runtimes/(win-(x64|arm64))(?:/|$)") {
                        [void]$runtimeIdentifiers.Add(([string]$matches[1]).ToLowerInvariant())
                    }
                    # deps.json uses forward-slash paths even on Windows;
                    # strip both slash styles explicitly instead of relying on
                    # the host platform's Path.DirectorySeparatorChar.
                    $assetLeaf = (($assetPath -replace '\\', '/') -replace '^.*/', '')
                    if ([string]::IsNullOrWhiteSpace($assetLeaf)) { continue }
                    if ($assetKind -eq "runtime") { $runtimeAssetCount++ }
                    else { $nativeAssetCount++ }
                    if (-not $assetPaths.Add($assetLeaf)) { continue }

                    $assetFilePath = Join-Path $BundleRoot $assetLeaf
                    if (-not (Test-Path -LiteralPath $assetFilePath -PathType Leaf)) {
                        [void]$missingAssets.Add($assetLeaf)
                    }
                }
            }
        }

        foreach ($libraryProperty in @($selectedTarget.PSObject.Properties)) {
            if (($null -ne $targetRid) -and $libraryProperty.Name.StartsWith(("runtimepack.Microsoft.NETCore.App.Runtime." + $targetRid + "/"), [System.StringComparison]::OrdinalIgnoreCase)) {
                $runtimePackFound = $true
                break
            }
        }

        $targetRidMatches = (($null -ne $targetRid) -and ($null -ne $expectedRid) -and ($targetRid -eq $expectedRid))
        $runtimeIdentifiersMatch = (($null -ne $expectedRid) -and ($runtimeIdentifiers.Count -eq 1) -and $runtimeIdentifiers.Contains($expectedRid))
        $closureValid = ($targetRidMatches -and $runtimeIdentifiersMatch -and $runtimePackFound -and ($assetPaths.Count -gt 0) -and ($missingAssets.Count -eq 0))
        $errorMessage = $null
        if (-not $closureValid) {
            $errorMessage = "Published .NET runtime/native assets are incomplete or target the wrong runtime identifier."
        }

        Add-Check -Checks $Checks -Category "dotnet-runtime-closure" -RelativePath $depsRelativePath -Passed $closureValid -ErrorMessage $errorMessage -Details @{
            runtimeTarget = $runtimeTargetName
            expectedRuntimeIdentifier = $expectedRid
            runtimeIdentifiers = @($runtimeIdentifiers | Sort-Object)
            runtimeIdentifiersMatch = $runtimeIdentifiersMatch
            runtimePackFound = $runtimePackFound
            runtimeAssetCount = $runtimeAssetCount
            nativeAssetCount = $nativeAssetCount
            checkedAssetCount = $assetPaths.Count
            missingAssets = @($missingAssets)
        }
    }
    catch {
        Add-Check -Checks $Checks -Category "dotnet-runtime-closure" -RelativePath $depsRelativePath -Passed $false -ErrorMessage $_.Exception.Message -Details @{
            runtimeTarget = $runtimeTargetName
            expectedRuntimeIdentifier = $expectedRid
            runtimeIdentifiers = @($runtimeIdentifiers | Sort-Object)
            runtimeIdentifiersMatch = $false
            runtimePackFound = $runtimePackFound
            runtimeAssetCount = $runtimeAssetCount
            nativeAssetCount = $nativeAssetCount
            checkedAssetCount = $assetPaths.Count
            missingAssets = @($missingAssets)
        }
    }
}

function Add-WinUiResourceClosureChecks {
    param(
        [System.Collections.ArrayList]$Checks,
        [string]$BundleRoot
    )

    $muiFiles = @(Get-ChildItem `
        -LiteralPath $BundleRoot `
        -Recurse `
        -File `
        -Filter "Microsoft.ui.xaml.dll.mui" `
        -ErrorAction SilentlyContinue)
    $nonEmptyMuiFiles = @($muiFiles | Where-Object { $_.Length -gt 0 })
    $cultures = @($muiFiles | ForEach-Object {
        $relative = $_.FullName.Substring($BundleRoot.Length).TrimStart('\', '/')
        $parts = $relative -split '[\\/]'
        if ($parts.Count -gt 1) { $parts[0] }
    } | Sort-Object -Unique)
    $passed = ($nonEmptyMuiFiles.Count -gt 0)

    Add-Check `
        -Checks $Checks `
        -Category "winui-mui" `
        -RelativePath "Microsoft.ui.xaml.dll.mui (recursive)" `
        -Passed $passed `
        -ErrorMessage $(if ($passed) { $null } else { "WinUI MUI satellite is missing or empty; the Ledge host cannot resolve localized resources reliably." }) `
        -Details @{ fileCount = $muiFiles.Count; nonEmptyFileCount = $nonEmptyMuiFiles.Count; cultures = $cultures }
}

$checks = New-Object System.Collections.ArrayList
$errors = New-Object System.Collections.ArrayList
$bundleRoot = $null

try {
    $resolvedPath = Resolve-Path -LiteralPath $BundlePath -ErrorAction Stop
    $bundleRoot = $resolvedPath.ProviderPath
    if (-not (Test-Path -LiteralPath $bundleRoot -PathType Container)) {
        throw "BundlePath is not a directory."
    }
}
catch {
    [void]$errors.Add($_.Exception.Message)
    $invalidResult = New-Result -Ok $false -ResolvedBundlePath $BundlePath -Errors @($errors) -Checks $checks
    $invalidResult | ConvertTo-Json -Depth 8
    exit 1
}

$architectureResolution = Resolve-EffectiveArchitecture -BundleRoot $bundleRoot -RequestedArchitecture $Architecture
$script:EffectiveArchitecture = [string]$architectureResolution.architecture
$script:EffectiveArchitectureSource = [string]$architectureResolution.source
Add-ArchitectureResolutionCheck -Checks $checks -RequestedArchitecture $Architecture -Resolution $architectureResolution

$requiredFiles = @(
    @{ category = "host"; path = "Ledge.exe"; kind = "file" }
    @{ category = "native"; path = "LedgeNative.dll"; kind = "file" }
    @{ category = "legacy-maintenance"; path = "LedgeNative.exe"; kind = "file" }
    @{ category = "host"; path = "Ledge.dll"; kind = "file" }
    @{ category = "host"; path = "Ledge.pri"; kind = "file" }
    @{ category = "localization"; path = "zh-Hans\Ledge.resources.dll"; kind = "file" }
    @{ category = "dotnet"; path = "Ledge.runtimeconfig.json"; kind = "json" }
    @{ category = "dotnet"; path = "Ledge.deps.json"; kind = "json" }
    @{ category = "dotnet-runtime"; path = "hostfxr.dll"; kind = "file" }
    @{ category = "dotnet-runtime"; path = "hostpolicy.dll"; kind = "file" }
    @{ category = "dotnet-runtime"; path = "coreclr.dll"; kind = "file" }
    @{ category = "dotnet-runtime"; path = "clrjit.dll"; kind = "file" }
    @{ category = "dotnet-runtime"; path = "System.Private.CoreLib.dll"; kind = "file" }

    # Windows App SDK / WinUI runtime files for the self-contained unpackaged app.
    @{ category = "windows-app-sdk"; path = "Microsoft.WindowsAppRuntime.dll"; kind = "file" }
    @{ category = "windows-app-sdk"; path = "Microsoft.WindowsAppRuntime.pri"; kind = "file" }
    @{ category = "windows-app-sdk"; path = "Microsoft.WindowsAppRuntime.Bootstrap.dll"; kind = "file" }
    @{ category = "windows-app-sdk"; path = "Microsoft.WindowsAppRuntime.Bootstrap.Net.dll"; kind = "file" }
    @{ category = "winui"; path = "Microsoft.UI.dll"; kind = "file" }
    @{ category = "winui"; path = "Microsoft.UI.pri"; kind = "file" }
    @{ category = "winui"; path = "Microsoft.UI.Xaml.Controls.dll"; kind = "file" }
    @{ category = "winui"; path = "Microsoft.UI.Xaml.Controls.pri"; kind = "file" }
    @{ category = "winui"; path = "Microsoft.UI.Xaml.Internal.dll"; kind = "file" }
    @{ category = "winui"; path = "Microsoft.WinUI.dll"; kind = "file" }
    @{ category = "webview2"; path = "Microsoft.Web.WebView2.Core.dll"; kind = "file" }
    @{ category = "webview2"; path = "WebView2Loader.dll"; kind = "file" }
    @{ category = "windows-app-sdk"; path = "CoreMessagingXP.dll"; kind = "file" }
    @{ category = "windows-app-sdk"; path = "DWriteCore.dll"; kind = "file" }
    @{ category = "windows-app-sdk"; path = "MRM.dll"; kind = "file" }
)

if ($script:EffectiveArchitecture -eq "ARM64") {
    $requiredFiles += @{ category = "native-hook"; path = "LedgeTaskbarHook.dll"; kind = "file" }
}

foreach ($requiredFile in $requiredFiles) {
    Add-FileCheck `
        -Checks $checks `
        -Category $requiredFile.category `
        -RelativePath $requiredFile.path `
        -Kind $requiredFile.kind `
        -BundleRoot $bundleRoot
}

Add-ExecutableArchitectureCheck `
    -Checks $checks `
    -RelativePath "Ledge.exe" `
    -BundleRoot $bundleRoot `
    -ExpectedArchitecture $script:EffectiveArchitecture `
    -Kind "Native"

if ($script:EffectiveArchitecture -eq "ARM64") {
    Add-ExecutableArchitectureCheck `
        -Checks $checks `
        -RelativePath "LedgeTaskbarHook.dll" `
        -BundleRoot $bundleRoot `
        -ExpectedArchitecture $script:EffectiveArchitecture `
        -Kind "Native"
}

Add-EntryPointLayoutChecks -Checks $checks -BundleRoot $bundleRoot
Add-AllPeArchitectureChecks -Checks $checks -BundleRoot $bundleRoot -ExpectedArchitecture $script:EffectiveArchitecture
Add-ManifestChecks -Checks $checks -BundleRoot $bundleRoot -ExpectedArchitecture $script:EffectiveArchitecture
Add-DotNetRuntimeClosureChecks -Checks $checks -BundleRoot $bundleRoot -ExpectedArchitecture $script:EffectiveArchitecture
Add-WinUiResourceClosureChecks -Checks $checks -BundleRoot $bundleRoot

Add-ExecutableArchitectureCheck `
    -Checks $checks `
    -RelativePath "Ledge.dll" `
    -BundleRoot $bundleRoot `
    -ExpectedArchitecture $script:EffectiveArchitecture `
    -Kind "Managed"

Add-ExecutableArchitectureCheck `
    -Checks $checks `
    -RelativePath "LedgeNative.dll" `
    -BundleRoot $bundleRoot `
    -ExpectedArchitecture $script:EffectiveArchitecture `
    -Kind "Native"

Add-ExecutableArchitectureCheck `
    -Checks $checks `
    -RelativePath "LedgeNative.exe" `
    -BundleRoot $bundleRoot `
    -ExpectedArchitecture $script:EffectiveArchitecture `
    -Kind "Native"

$ok = (@($checks | Where-Object { -not $_.passed }).Count -eq 0)
$result = New-Result -Ok $ok -ResolvedBundlePath $bundleRoot -Errors @($errors) -Checks $checks
$result | ConvertTo-Json -Depth 8

if ($ok) {
    exit 0
}

exit 1
