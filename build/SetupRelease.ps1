#Requires -Version 7.0
<#
.SYNOPSIS
    Resolves setup tags, stages attested payloads, and writes setup provenance.

.DESCRIPTION
    Driver tags stay vMAJOR.MINOR.PATCH. The first setup tag for that payload is
    setup-vMAJOR.MINOR.PATCH; later setup-only re-spins use -r1, -r2, and so on.
    The MSI product version remains MAJOR.MINOR.PATCH.

    Assert-BthPS3SetupVersionNotRegressed guards against dispatching a driver
    tag whose MAJOR.MINOR.PATCH is lower than a setup version already
    published (setup-v* tag anywhere in history, not just re-spins of the
    current version). Windows Installer treats a lower ProductVersion as a
    downgrade and blocks it, so this must fail fast instead of quietly
    producing an MSI nobody who already updated can install.
#>
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

function Get-BthPS3RequiredAttestedDriverFiles {
    @(
        'BthPS3\BthPS3.inf'
        'BthPS3\BthPS3_PDO_NULL_Device.inf'
        'BthPS3\x64\BthPS3.sys'
        'BthPS3\ARM64\BthPS3.sys'
        'BthPS3PSM\BthPS3PSM.inf'
        'BthPS3PSM\x64\BthPS3PSM.sys'
        'BthPS3PSM\ARM64\BthPS3PSM.sys'
    )
}

function Get-BthPS3RequiredAttestedDriverBinaries {
    @(
        'BthPS3\x64\BthPS3.sys'
        'BthPS3\ARM64\BthPS3.sys'
        'BthPS3PSM\x64\BthPS3PSM.sys'
        'BthPS3PSM\ARM64\BthPS3PSM.sys'
    )
}

function Get-BthPS3SetupMsiFileName {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string] $SetupVersion
    )

    if ($SetupVersion -notmatch '^\d+\.\d+\.\d+$') {
        throw "SetupVersion must be MAJOR.MINOR.PATCH. Got: '$SetupVersion'."
    }

    "Nefarius_BthPS3_Drivers_x64_arm64_v$SetupVersion.msi"
}

function ConvertTo-BthPS3SetupReleaseIdentity {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [AllowEmptyString()]
        [string] $DriverTag
    )

    $tag = $DriverTag.Trim()
    if ($tag -match '^refs/tags/(.+)$') {
        $tag = $Matches[1]
    }

    if ($tag -notmatch '^v(\d+)\.(\d+)\.(\d+)$') {
        throw "Driver tags must be vMAJOR.MINOR.PATCH (example: v2.12.0). Got: '$DriverTag'."
    }

    $setup = $tag.Substring(1)
    return [pscustomobject]@{
        DriverTag     = $tag
        SetupVersion  = $setup
        SetupTagBase  = "setup-v$setup"
    }
}

function Get-BthPS3NextSetupReleaseTag {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string] $SetupVersion,

        [AllowEmptyCollection()]
        [AllowNull()]
        [string[]] $ExistingTags = @()
    )

    if ($SetupVersion -notmatch '^\d+\.\d+\.\d+$') {
        throw "SetupVersion must be MAJOR.MINOR.PATCH. Got: '$SetupVersion'."
    }

    if ($null -eq $ExistingTags) {
        $ExistingTags = @()
    }

    $base = "setup-v$SetupVersion"
    $escaped = [regex]::Escape($SetupVersion)
    $occupied = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    foreach ($raw in $ExistingTags) {
        if ([string]::IsNullOrWhiteSpace($raw)) {
            continue
        }

        $name = $raw.Trim()
        if ($name -match '^refs/tags/(.+)$') {
            $name = $Matches[1]
        }

        if ($name -eq $base -or $name -match "^setup-v$escaped-r([1-9][0-9]*)$") {
            [void]$occupied.Add($name)
        }
    }

    if (-not $occupied.Contains($base)) {
        return $base
    }

    $revision = 1
    while ($occupied.Contains("$base-r$revision")) {
        $revision++
    }

    return "$base-r$revision"
}

function ConvertTo-BthPS3SetupVersionFromTag {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [AllowEmptyString()]
        [string] $Tag
    )

    $name = $Tag.Trim()
    if ($name -match '^refs/tags/(.+)$') {
        $name = $Matches[1]
    }

    # Accepts both the current setup-vMAJOR.MINOR.PATCH[-rN] scheme and legacy
    # setup-v* tags with an extra 4th component (e.g. setup-v2.10.371.0). The
    # fourth component is dropped so comparison uses the three-part
    # ProductVersion that SetupVersion / MSI actually ship.
    if ($name -notmatch '^setup-v(\d+)\.(\d+)\.(\d+)(?:\.\d+)?(?:-r[1-9][0-9]*)?$') {
        return $null
    }

    return [version]"$($Matches[1]).$($Matches[2]).$($Matches[3])"
}

function Get-BthPS3HighestSetupVersion {
    [CmdletBinding()]
    param(
        [AllowNull()]
        [AllowEmptyCollection()]
        [string[]] $Tags = @()
    )

    if ($null -eq $Tags) {
        $Tags = @()
    }

    $highest = $null
    foreach ($tag in $Tags) {
        $version = ConvertTo-BthPS3SetupVersionFromTag -Tag $tag
        if ($null -eq $version) {
            continue
        }

        if ($null -eq $highest -or $version -gt $highest) {
            $highest = $version
        }
    }

    return $highest
}

function Assert-BthPS3SetupVersionNotRegressed {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string] $SetupVersion,

        [AllowNull()]
        [version] $HighestPublishedVersion
    )

    if ($SetupVersion -notmatch '^\d+\.\d+\.\d+$') {
        throw "SetupVersion must be MAJOR.MINOR.PATCH. Got: '$SetupVersion'."
    }

    if ($null -eq $HighestPublishedVersion) {
        return
    }

    $candidate = [version]$SetupVersion
    if ($candidate -lt $HighestPublishedVersion) {
        $lines = @(
            "Setup version $SetupVersion is older than the highest already-published setup-v$HighestPublishedVersion."
            'Windows Installer treats a lower ProductVersion as a downgrade and blocks it for anyone already on the newer build.'
            "Dispatch a driver tag whose MAJOR.MINOR.PATCH exceeds $HighestPublishedVersion. If the driver's own version"
            "numbering has not caught up, bump its major version (e.g. v3.0.0) instead of adding a version offset;"
            'that stays correct permanently without ongoing bookkeeping.'
        )
        throw ($lines -join ' ')
    }
}

function Get-BthPS3AllSetupReleaseTags {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string] $Repository
    )

    $pages = gh api --paginate --slurp "repos/$Repository/git/matching-refs/tags/setup-v" | ConvertFrom-Json
    if ($LASTEXITCODE) {
        throw 'Failed to list setup-v* tags.'
    }

    @(
        foreach ($page in @($pages)) {
            foreach ($item in @($page)) {
                [string]$item.ref -replace '^refs/tags/', ''
            }
        }
    )
}

function Assert-BthPS3ReleaseMetadataMatchesTag {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        $Metadata,

        [Parameter(Mandatory)]
        [string] $DriverTag
    )

    $identity = ConvertTo-BthPS3SetupReleaseIdentity -DriverTag $DriverTag
    $tag = [string]$Metadata.tag
    $setup = [string]$Metadata.setupVersion
    $driver = [string]$Metadata.driverVersion
    $commit = [string]$Metadata.commit

    if ($tag -ne $identity.DriverTag) {
        throw "Release metadata tag '$tag' does not match requested driver tag '$($identity.DriverTag)'."
    }

    if ($setup -ne $identity.SetupVersion) {
        throw "Release metadata setupVersion '$setup' must be '$($identity.SetupVersion)'."
    }

    if ($driver -notmatch '^\d+\.\d+\.\d+\.\d+$') {
        throw "Release metadata driverVersion is invalid: '$driver'."
    }

    if (-not $driver.StartsWith("$($identity.SetupVersion).", [StringComparison]::Ordinal)) {
        throw "Release metadata driverVersion '$driver' is not derived from setupVersion '$($identity.SetupVersion)'."
    }

    if ($commit -notmatch '^[0-9a-f]{40}$') {
        throw "Release metadata commit is missing or not a full SHA: '$commit'."
    }
}

function Find-BthPS3ExistingFile {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string] $Root,

        [Parameter(Mandatory)]
        [string[]] $RelativeCandidates
    )

    foreach ($relative in $RelativeCandidates) {
        $path = Join-Path $Root $relative
        if (Test-Path -LiteralPath $path -PathType Leaf) {
            return (Resolve-Path -LiteralPath $path).Path
        }
    }

    if (-not (Test-Path -LiteralPath $Root -PathType Container)) {
        return $null
    }

    foreach ($relative in $RelativeCandidates) {
        $leaf = Split-Path -Leaf $relative
        $normalized = $relative.Replace('\', '/')
        $match = Get-ChildItem -LiteralPath $Root -Recurse -File -Filter $leaf -ErrorAction SilentlyContinue |
            Where-Object {
                $_.FullName.Replace('\', '/').EndsWith($normalized, [StringComparison]::OrdinalIgnoreCase)
            } |
            Select-Object -First 1
        if ($match) {
            return $match.FullName
        }
    }

    return $null
}

function Resolve-BthPS3AttestedDriversRoot {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string] $Source
    )

    if (Test-Path -LiteralPath (Join-Path $Source 'BthPS3\BthPS3.inf') -PathType Leaf) {
        return (Resolve-Path -LiteralPath $Source).Path
    }

    $inf = Find-BthPS3ExistingFile -Root $Source -RelativeCandidates @('BthPS3\BthPS3.inf')
    if (-not $inf) {
        throw "Microsoft-attested drivers were not found under $Source."
    }

    $package = Split-Path -Parent $inf
    $root = Split-Path -Parent $package
    if (-not (Test-Path -LiteralPath (Join-Path $root 'BthPS3PSM\BthPS3PSM.inf') -PathType Leaf)) {
        throw "Could not find both BthPS3 and BthPS3PSM packages under $Source."
    }

    return $root
}

function Assert-BthPS3DriverLayout {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string] $DriversRoot
    )

    $missing = @()
    foreach ($relative in Get-BthPS3RequiredAttestedDriverFiles) {
        $path = Join-Path $DriversRoot $relative
        if (-not (Test-Path -LiteralPath $path -PathType Leaf)) {
            $missing += $path
        }
    }

    if ($missing.Count -gt 0) {
        throw "Driver package is missing required files:`n$($missing -join [Environment]::NewLine)"
    }
}

function Copy-BthPS3SetupPayload {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string] $DriversSource,

        [Parameter(Mandatory)]
        [string] $ToolsSource,

        [Parameter(Mandatory)]
        [string] $SetupRoot
    )

    $driversRoot = Resolve-BthPS3AttestedDriversRoot -Source $DriversSource
    Assert-BthPS3DriverLayout -DriversRoot $driversRoot

    $cfgUi = Find-BthPS3ExistingFile -Root $ToolsSource -RelativeCandidates @(
        'bin\BthPS3CfgUI.exe'
        'BthPS3CfgUI.exe'
    )
    if (-not $cfgUi) {
        throw "Downloaded tools are missing BthPS3CfgUI.exe under $ToolsSource."
    }

    $setupDrivers = Join-Path $SetupRoot 'drivers'
    $setupBin = Join-Path $SetupRoot 'artifacts\bin'
    foreach ($path in @($setupDrivers, $setupBin)) {
        if (Test-Path -LiteralPath $path) {
            Remove-Item -LiteralPath $path -Recurse -Force
        }
    }

    New-Item -ItemType Directory -Force -Path (Split-Path -Parent $setupBin) | Out-Null
    Copy-Item -LiteralPath $driversRoot -Destination $setupDrivers -Recurse

    $binSource = Split-Path -Parent $cfgUi
    if ((Split-Path -Leaf $binSource) -eq 'bin') {
        Copy-Item -LiteralPath $binSource -Destination $setupBin -Recurse
    }
    else {
        New-Item -ItemType Directory -Force -Path $setupBin | Out-Null
        Copy-Item -LiteralPath $cfgUi -Destination (Join-Path $setupBin 'BthPS3CfgUI.exe')
    }

    Assert-BthPS3SetupPayload -SetupRoot $SetupRoot
}

function Get-BthPS3RequiredCustomActionAssemblies {
    @(
        'CliWrap.dll'
        'Microsoft.Bcl.AsyncInterfaces.dll'
        'Microsoft.Win32.Registry.dll'
        'Nefarius.BthPS3.Shared.dll'
        'Nefarius.Utilities.Bluetooth.dll'
        'Nefarius.Utilities.DeviceManagement.dll'
        'PInvoke.Kernel32.dll'
        'PInvoke.Windows.Core.dll'
        'System.Buffers.dll'
        'System.Memory.dll'
        'System.Numerics.Vectors.dll'
        'System.Runtime.CompilerServices.Unsafe.dll'
        'System.Threading.Tasks.Extensions.dll'
    )
}

function Get-BthPS3LfsTrackedPayloadFiles {
    @(
        'BthPS3Installer\nefcon\x64\nefconc.exe'
        'BthPS3Installer\nefcon\x64\nefconw.exe'
        'BthPS3Installer\nefcon\ARM64\nefconc.exe'
        'BthPS3Installer\nefcon\ARM64\nefconw.exe'
        'BthPS3Installer\nefarius_BthPS3_Updater.exe'
    )
}

function Test-BthPS3IsGitLfsPointer {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string] $Path
    )

    $file = Get-Item -LiteralPath $Path
    # Pointer files are small UTF-8 text blobs; real payload binaries are far larger.
    if ($file.Length -gt 1024) {
        return $false
    }

    $bytes = [IO.File]::ReadAllBytes($file.FullName)
    $text = [Text.Encoding]::ASCII.GetString($bytes)
    return $text.StartsWith('version https://git-lfs.github.com/spec/', [StringComparison]::Ordinal)
}

<#
.SYNOPSIS
    Fails when repository-tracked installer binaries are still Git LFS pointer stubs.

.DESCRIPTION
    nefcon and the updater are stored in Git LFS. A checkout without LFS leaves
    132-byte pointer files behind, and MSI happily packages those as unversioned
    files. Windows Installer then refuses to overwrite the versioned copy from an
    earlier setup ("higher versioned keyfile exists"), so nefconc.exe is never laid
    down and the deferred driver install fails with 1603.
#>
function Assert-BthPS3NoGitLfsPointers {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string] $RepositoryRoot,

        [AllowNull()]
        [AllowEmptyCollection()]
        [string[]] $RelativePaths
    )

    if ($null -eq $RelativePaths -or $RelativePaths.Count -eq 0) {
        $RelativePaths = Get-BthPS3LfsTrackedPayloadFiles
    }

    $missing = @()
    $pointers = @()
    foreach ($relative in $RelativePaths) {
        $path = Join-Path $RepositoryRoot $relative
        if (-not (Test-Path -LiteralPath $path -PathType Leaf)) {
            $missing += $relative
            continue
        }

        if (Test-BthPS3IsGitLfsPointer -Path $path) {
            $pointers += $relative
        }
    }

    if ($missing.Count -gt 0) {
        throw "Installer payload files are missing:`n$($missing -join [Environment]::NewLine)"
    }

    if ($pointers.Count -gt 0) {
        $lines = @(
            'Installer payload files are Git LFS pointer stubs, not real binaries:'
            ($pointers -join [Environment]::NewLine)
            "Check out with LFS enabled (actions/checkout 'lfs: true', or run 'git lfs pull')."
        )
        throw ($lines -join [Environment]::NewLine)
    }

    Write-Output "Installer payload binaries are real files (no Git LFS pointers): $($RelativePaths.Count) checked."
}

function Find-BthPS3CabinetRange {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [byte[]] $Bytes
    )

    for ($offset = 0; $offset -le $Bytes.Length - 36; $offset++) {
        if ($Bytes[$offset] -ne 0x4D -or $Bytes[$offset + 1] -ne 0x53 -or
            $Bytes[$offset + 2] -ne 0x43 -or $Bytes[$offset + 3] -ne 0x46) {
            continue
        }

        $length = [BitConverter]::ToUInt32($Bytes, $offset + 8)
        if ($length -ge 36 -and ($offset + $length) -le $Bytes.Length) {
            return [pscustomobject]@{
                Offset = $offset
                Length = [int]$length
            }
        }
    }

    return $null
}

function Expand-BthPS3SfxCaCabinet {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string] $Path
    )

    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) {
        throw "SfxCA payload was not found: $Path"
    }

    $bytes = [IO.File]::ReadAllBytes((Resolve-Path -LiteralPath $Path).Path)
    $range = Find-BthPS3CabinetRange -Bytes $bytes
    if ($null -eq $range) {
        throw "No appended cabinet was found in SfxCA payload: $Path"
    }

    $tempRoot = Join-Path ([IO.Path]::GetTempPath()) ("bthps3-sfxca-" + [guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory -Force -Path $tempRoot | Out-Null
    try {
        $cab = Join-Path $tempRoot 'package.cab'
        $extract = Join-Path $tempRoot 'files'
        New-Item -ItemType Directory -Force -Path $extract | Out-Null
        $cabBytes = New-Object byte[] $range.Length
        [Array]::Copy($bytes, $range.Offset, $cabBytes, 0, $range.Length)
        [IO.File]::WriteAllBytes($cab, $cabBytes)

        $expand = Join-Path $env:WINDIR 'System32\expand.exe'
        if (-not (Test-Path -LiteralPath $expand -PathType Leaf)) {
            throw "expand.exe was not found at $expand."
        }

        $null = & $expand $cab -F:* $extract
        if ($LASTEXITCODE) {
            throw "expand.exe failed to extract the SfxCA cabinet from $Path (exit $LASTEXITCODE)."
        }

        return [pscustomobject]@{
            TempRoot = $tempRoot
            Files    = @(Get-ChildItem -LiteralPath $extract -File)
        }
    }
    catch {
        if (Test-Path -LiteralPath $tempRoot) {
            Remove-Item -LiteralPath $tempRoot -Recurse -Force
        }
        throw
    }
}

function Get-BthPS3SfxCaCabinetFileNames {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string] $Path
    )

    $expanded = Expand-BthPS3SfxCaCabinet -Path $Path
    try {
        return @($expanded.Files | ForEach-Object { $_.Name })
    }
    finally {
        if ($expanded.TempRoot -and (Test-Path -LiteralPath $expanded.TempRoot)) {
            Remove-Item -LiteralPath $expanded.TempRoot -Recurse -Force
        }
    }
}

function Get-BthPS3MsiBinaryPayload {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string] $MsiPath,

        [Parameter(Mandatory)]
        [string] $BinaryName
    )

    if (-not (Test-Path -LiteralPath $MsiPath -PathType Leaf)) {
        throw "MSI was not found: $MsiPath"
    }

    if ($BinaryName -match "[^A-Za-z0-9_.-]") {
        throw "Binary name contains unsupported characters: '$BinaryName'."
    }

    $tempRoot = Join-Path ([IO.Path]::GetTempPath()) ("bthps3-msi-binary-" + [guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory -Force -Path $tempRoot | Out-Null
    $destination = Join-Path $tempRoot 'payload.bin'

    $installer = $null
    $database = $null
    $view = $null
    $record = $null
    try {
        $installer = New-Object -ComObject WindowsInstaller.Installer
        $database = $installer.OpenDatabase((Resolve-Path -LiteralPath $MsiPath).Path, 0)
        $view = $database.OpenView("SELECT ``Data`` FROM ``Binary`` WHERE ``Name``='$BinaryName'")
        [void]$view.Execute()
        $record = $view.Fetch()
        if ($null -eq $record) {
            throw "Binary '$BinaryName' was not found in $MsiPath."
        }

        $remaining = [int64]$record.DataSize(1)
        if ($remaining -le 0) {
            throw "Binary '$BinaryName' in $MsiPath is empty."
        }

        $output = [IO.File]::Create($destination)
        try {
            while ($remaining -gt 0) {
                $chunkSize = [int][Math]::Min(1048576L, $remaining)
                # Record.ReadStream(..., 1) returns a string whose Char values are the raw bytes.
                $chunk = $record.ReadStream(1, $chunkSize, 1)
                $bytes = [byte[]][char[]]$chunk
                if ($bytes.Length -le 0) {
                    throw "Windows Installer stopped streaming '$BinaryName' with $remaining bytes remaining."
                }

                $output.Write($bytes, 0, $bytes.Length)
                $remaining -= $bytes.Length
            }
        }
        finally {
            $output.Dispose()
        }

        return [pscustomobject]@{
            Path     = $destination
            TempRoot = $tempRoot
        }
    }
    catch {
        if (Test-Path -LiteralPath $tempRoot) {
            Remove-Item -LiteralPath $tempRoot -Recurse -Force
        }
        throw
    }
    finally {
        foreach ($comObject in @($record, $view, $database, $installer)) {
            if ($null -ne $comObject) {
                [void][Runtime.InteropServices.Marshal]::ReleaseComObject($comObject)
            }
        }
    }
}

function Get-BthPS3MsiPayloadFiles {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string] $MsiPath
    )

    if (-not (Test-Path -LiteralPath $MsiPath -PathType Leaf)) {
        throw "MSI was not found: $MsiPath"
    }

    $installer = $null
    $database = $null
    $view = $null
    try {
        $installer = New-Object -ComObject WindowsInstaller.Installer
        $database = $installer.OpenDatabase((Resolve-Path -LiteralPath $MsiPath).Path, 0)
        $view = $database.OpenView("SELECT ``File``,``FileName``,``FileSize``,``Version`` FROM ``File``")
        [void]$view.Execute()

        $rows = [System.Collections.Generic.List[object]]::new()
        while ($true) {
            $record = $view.Fetch()
            if ($null -eq $record) {
                break
            }

            try {
                # FileName is "short|long" when a short name was generated.
                $name = [string]$record.StringData(2)
                $long = $name.Split('|')[-1]
                $rows.Add([pscustomobject]@{
                        Key      = [string]$record.StringData(1)
                        FileName = $long
                        FileSize = [int64]$record.StringData(3)
                        Version  = [string]$record.StringData(4)
                    })
            }
            finally {
                [void][Runtime.InteropServices.Marshal]::ReleaseComObject($record)
            }
        }

        return $rows.ToArray()
    }
    finally {
        foreach ($comObject in @($view, $database, $installer)) {
            if ($null -ne $comObject) {
                [void][Runtime.InteropServices.Marshal]::ReleaseComObject($comObject)
            }
        }
    }
}

function Assert-BthPS3MsiBinariesVersioned {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [AllowEmptyCollection()]
        $PayloadFiles
    )

    $unversioned = @(
        foreach ($row in @($PayloadFiles)) {
            $extension = [IO.Path]::GetExtension([string]$row.FileName)
            if ($extension -notin @('.exe', '.dll', '.sys')) {
                continue
            }

            if ([string]::IsNullOrWhiteSpace($row.Version)) {
                "$($row.FileName) (size $($row.FileSize), no version)"
            }
        }
    )

    if ($unversioned.Count -gt 0) {
        $lines = @(
            'MSI packages executables without version resources:'
            ($unversioned -join [Environment]::NewLine)
            'This is what a Git LFS pointer stub looks like once packaged; Windows Installer'
            'will refuse to overwrite an existing versioned copy of these files.'
        )
        throw ($lines -join [Environment]::NewLine)
    }
}

function Test-BthPS3PackageContainsAssembly {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [System.Collections.Generic.HashSet[string]] $Present,

        [Parameter(Mandatory)]
        [string] $AssemblyFileName
    )

    $base = [IO.Path]::GetFileNameWithoutExtension($AssemblyFileName)
    return $Present.Contains($AssemblyFileName) -or
        $Present.Contains($base) -or
        $Present.Contains("$base.dll")
}

function Get-BthPS3CustomActionManifestAssemblies {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string] $ManifestPath
    )

    if (-not (Test-Path -LiteralPath $ManifestPath -PathType Leaf)) {
        throw "Custom-action manifest was not produced by the build: $ManifestPath"
    }

    $names = @(
        Get-Content -LiteralPath $ManifestPath |
            ForEach-Object { $_.Trim() } |
            Where-Object { $_ }
    )
    if ($names.Count -eq 0) {
        throw "Custom-action manifest is empty: $ManifestPath"
    }

    return $names
}

function Assert-BthPS3CustomActionPackageFiles {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [AllowEmptyCollection()]
        [string[]] $PackageFiles,

        # Closure emitted by the MSI build. Checking it keeps this guard honest when a new
        # or transitive dependency is added that the static baseline below does not name.
        [AllowNull()]
        [AllowEmptyCollection()]
        [string[]] $ExpectedAssemblies
    )

    $present = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    foreach ($name in @($PackageFiles)) {
        if (-not [string]::IsNullOrWhiteSpace($name)) {
            [void]$present.Add($name.Trim())
        }
    }

    $required = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    foreach ($name in @(Get-BthPS3RequiredCustomActionAssemblies) + @($ExpectedAssemblies)) {
        if (-not [string]::IsNullOrWhiteSpace($name)) {
            [void]$required.Add($name.Trim())
        }
    }

    $missing = @(
        $required |
            Where-Object { -not (Test-BthPS3PackageContainsAssembly -Present $present -AssemblyFileName $_) } |
            Sort-Object
    )
    if ($missing.Count -gt 0) {
        throw "Custom-action package is missing required assemblies:`n$($missing -join [Environment]::NewLine)"
    }
}

function Assert-BthPS3CustomActionPackage {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string] $MsiPath,

        [string] $BinaryName = 'InstallDrivers_File',

        [AllowNull()]
        [string] $ManifestPath
    )

    $expected = @()
    if ($ManifestPath) {
        $expected = Get-BthPS3CustomActionManifestAssemblies -ManifestPath $ManifestPath
        Write-Output "Custom-action manifest lists $($expected.Count) support assemblies."
    }

    $payload = Get-BthPS3MsiBinaryPayload -MsiPath $MsiPath -BinaryName $BinaryName
    try {
        $names = Get-BthPS3SfxCaCabinetFileNames -Path $payload.Path
        Assert-BthPS3CustomActionPackageFiles -PackageFiles $names -ExpectedAssemblies $expected
        Write-Output "Custom-action package $BinaryName contains required assemblies."
        foreach ($name in ($names | Sort-Object)) {
            Write-Output "  $name"
        }
    }
    finally {
        $tempRoot = $null
        if ($null -ne $payload -and $payload -isnot [array]) {
            $tempRoot = $payload.TempRoot
        }
        elseif ($payload -is [array]) {
            $tempRoot = @($payload | Where-Object { $_ -and $_.PSObject.Properties['TempRoot'] } | Select-Object -Last 1).TempRoot
        }

        if ($tempRoot -and (Test-Path -LiteralPath $tempRoot)) {
            Remove-Item -LiteralPath $tempRoot -Recurse -Force
        }
    }
}

function Assert-BthPS3SetupPayload {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string] $SetupRoot
    )

    $required = @(
        (Get-BthPS3RequiredAttestedDriverFiles | ForEach-Object { Join-Path 'drivers' $_ })
        'artifacts\bin\BthPS3CfgUI.exe'
    )
    $missing = @()
    foreach ($relative in $required) {
        $path = Join-Path $SetupRoot $relative
        if (-not (Test-Path -LiteralPath $path -PathType Leaf)) {
            $missing += $path
        }
    }

    if ($missing.Count -gt 0) {
        throw "Setup payload is incomplete, missing:`n$($missing -join [Environment]::NewLine)"
    }
}

function Get-BthPS3AllowlistedPublisherIdentities {
    [pscustomobject]@{
        Subjects    = @('Nefarius Software Solutions e.U.')
        Thumbprints = @()
    }
}

function Test-BthPS3IsAllowlistedPublisher {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        $Certificate
    )

    $allow = Get-BthPS3AllowlistedPublisherIdentities
    $thumbprint = [string]$Certificate.Thumbprint
    $simpleName = ''
    try {
        $simpleName = [string]$Certificate.GetNameInfo(
            [System.Security.Cryptography.X509Certificates.X509NameType]::SimpleName,
            $false)
    }
    catch {
        $simpleName = ''
    }

    foreach ($name in @($allow.Subjects)) {
        if ($simpleName -and $simpleName.Equals($name, [StringComparison]::OrdinalIgnoreCase)) {
            return $true
        }
    }

    foreach ($thumb in @($allow.Thumbprints)) {
        if ($thumbprint -and $thumbprint.Equals($thumb, [StringComparison]::OrdinalIgnoreCase)) {
            return $true
        }
    }

    return $false
}

function Assert-BthPS3AllowlistedPublisher {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        $Certificate,

        [Parameter(Mandatory)]
        [string] $Path
    )

    if (Test-BthPS3IsAllowlistedPublisher -Certificate $Certificate) {
        return
    }

    throw "Signer on $Path is not the allowlisted publisher: Subject='$($Certificate.Subject)'; Thumbprint='$($Certificate.Thumbprint)'."
}

function Get-BthPS3CertificateSimpleName {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        $Certificate
    )

    try {
        return [string]$Certificate.GetNameInfo(
            [System.Security.Cryptography.X509Certificates.X509NameType]::SimpleName,
            $false)
    }
    catch {
        return ''
    }
}

function Test-BthPS3CertificateMatchesAllowlist {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        $Certificate,

        [Parameter(Mandatory)]
        $Allowlist
    )

    $thumbprint = [string]$Certificate.Thumbprint
    $simpleName = Get-BthPS3CertificateSimpleName -Certificate $Certificate

    foreach ($name in @($Allowlist.Subjects)) {
        if ($simpleName -and $simpleName.Equals($name, [StringComparison]::OrdinalIgnoreCase)) {
            return $true
        }
    }

    foreach ($thumb in @($Allowlist.Thumbprints)) {
        if ($thumbprint -and $thumbprint.Equals($thumb, [StringComparison]::OrdinalIgnoreCase)) {
            return $true
        }
    }

    return $false
}

function Get-BthPS3AllowlistedWixExtensionSignerIdentities {
    [pscustomobject]@{
        Subjects    = @('WiX Toolset (.NET Foundation)')
        Thumbprints = @()
    }
}

function Test-BthPS3IsAllowlistedWixExtensionSigner {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        $Certificate
    )

    return Test-BthPS3CertificateMatchesAllowlist `
        -Certificate $Certificate `
        -Allowlist (Get-BthPS3AllowlistedWixExtensionSignerIdentities)
}

function Test-BthPS3IsWixUiCaBinaryName {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string] $Name
    )

    return $Name -match '^WixUiCa_(X86|X64|ARM64)$'
}

function Test-BthPS3PeHasSfxCaCabinet {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string] $Path
    )

    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) {
        throw "PE image was not found: $Path"
    }

    $bytes = [IO.File]::ReadAllBytes((Resolve-Path -LiteralPath $Path).Path)
    return $null -ne (Find-BthPS3CabinetRange -Bytes $bytes)
}

function Assert-BthPS3MsiEmbeddedStreamSigner {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [ValidateSet('Binary', 'MsiEmbeddedUI')]
        [string] $TableName,

        [Parameter(Mandatory)]
        [string] $StreamName,

        [Parameter(Mandatory)]
        $Certificate,

        [switch] $HasSfxCaCabinet
    )

    $isPublisher = Test-BthPS3IsAllowlistedPublisher -Certificate $Certificate
    $isWix = Test-BthPS3IsAllowlistedWixExtensionSigner -Certificate $Certificate
    $label = "$TableName/$StreamName"
    $simpleName = Get-BthPS3CertificateSimpleName -Certificate $Certificate

    if ($TableName -eq 'MsiEmbeddedUI') {
        if (-not $HasSfxCaCabinet) {
            throw "Embedded UI stream $label is missing an SfxCA cabinet."
        }

        if (-not $isPublisher) {
            throw "Embedded UI stream $label must be signed by the allowlisted publisher: SimpleName='$simpleName'; Subject='$($Certificate.Subject)'."
        }

        return
    }

    if ($HasSfxCaCabinet) {
        if (-not $isPublisher) {
            throw "SfxCA Binary stream $label must be signed by the allowlisted publisher: SimpleName='$simpleName'; Subject='$($Certificate.Subject)'."
        }

        return
    }

    if (Test-BthPS3IsWixUiCaBinaryName -Name $StreamName) {
        if ($isWix -or $isPublisher) {
            return
        }

        throw "WiX UI custom-action stream $label must be signed by WiX Toolset (.NET Foundation) or the allowlisted publisher: SimpleName='$simpleName'; Subject='$($Certificate.Subject)'."
    }

    if (-not $isPublisher) {
        throw "Binary stream $label must be signed by the allowlisted publisher: SimpleName='$simpleName'; Subject='$($Certificate.Subject)'."
    }
}

function Assert-BthPS3AttestedDriverSignatures {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string] $DriversRoot
    )

    foreach ($relative in Get-BthPS3RequiredAttestedDriverBinaries) {
        $file = Join-Path $DriversRoot $relative
        if (-not (Test-Path -LiteralPath $file -PathType Leaf)) {
            throw "Missing attested driver file: $file"
        }

        $sig = Get-AuthenticodeSignature -LiteralPath $file
        if ($sig.Status -ne 'Valid' -or -not $sig.SignerCertificate) {
            throw "Attested binary is not validly signed: $file (Status=$($sig.Status))."
        }

        $subject = $sig.SignerCertificate.Subject
        if ($subject -notmatch 'Nefarius Software Solutions e\.U\.' -and $subject -notmatch 'Microsoft') {
            throw "Unexpected signer on $file : $subject"
        }

        Write-Output "Valid: $file ($subject)"
    }
}

function New-BthPS3SetupProvenance {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string] $DriverTag,

        [Parameter(Mandatory)]
        [string] $SetupVersion,

        [Parameter(Mandatory)]
        [string] $SetupTag,

        [Parameter(Mandatory)]
        [string] $DriverVersion,

        [Parameter(Mandatory)]
        [string] $DriverCommit,

        [Parameter(Mandatory)]
        [string] $SetupCommit,

        [Parameter(Mandatory)]
        [long] $BuildRunId,

        [Parameter(Mandatory)]
        [long] $DriversRunId,

        [Parameter(Mandatory)]
        [string] $Repository,

        [Parameter(Mandatory)]
        [string] $MsiName,

        [Parameter(Mandatory)]
        [string] $MsiSha256
    )

    $identity = ConvertTo-BthPS3SetupReleaseIdentity -DriverTag $DriverTag
    if ($SetupVersion -ne $identity.SetupVersion) {
        throw "SetupVersion '$SetupVersion' does not match driver tag '$($identity.DriverTag)'."
    }

    $escaped = [regex]::Escape($identity.SetupVersion)
    if ($SetupTag -ne $identity.SetupTagBase -and $SetupTag -notmatch "^setup-v$escaped-r([1-9][0-9]*)$") {
        throw "Setup tag '$SetupTag' is not $($identity.SetupTagBase) or a -rN re-spin."
    }

    if ($DriverVersion -notmatch '^\d+\.\d+\.\d+\.\d+$' -or
        -not $DriverVersion.StartsWith("$($identity.SetupVersion).", [StringComparison]::Ordinal)) {
        throw "DriverVersion '$DriverVersion' is not derived from '$($identity.SetupVersion)'."
    }

    foreach ($name in @('DriverCommit', 'SetupCommit')) {
        $value = Get-Variable $name -ValueOnly
        if ($value -notmatch '^[0-9a-f]{40}$') {
            throw "$name is missing or not a full SHA: '$value'."
        }
    }

    if ($BuildRunId -le 0 -or $DriversRunId -le 0) {
        throw 'BuildRunId and DriversRunId must be positive.'
    }

    if ($MsiName -ne (Get-BthPS3SetupMsiFileName -SetupVersion $identity.SetupVersion)) {
        throw "MSI name '$MsiName' does not match setup version '$($identity.SetupVersion)'."
    }

    if ($MsiSha256 -notmatch '^[0-9a-f]{64}$') {
        throw "MSI SHA-256 is invalid: '$MsiSha256'."
    }

    [ordered]@{
        schemaVersion = 1
        driverTag     = $identity.DriverTag
        setupVersion  = $identity.SetupVersion
        setupTag      = $SetupTag
        driverVersion = $DriverVersion
        driverCommit  = $DriverCommit
        setupCommit   = $SetupCommit
        buildRunId    = $BuildRunId
        driversRunId  = $DriversRunId
        repository    = $Repository
        files         = [ordered]@{
            msi = [ordered]@{
                name   = $MsiName
                sha256 = $MsiSha256
            }
        }
    }
}

function Write-BthPS3Utf8NoBomJson {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        $Object,

        [Parameter(Mandatory)]
        [string] $Path
    )

    $directory = Split-Path -Parent $Path
    if ($directory -and -not (Test-Path -LiteralPath $directory)) {
        New-Item -ItemType Directory -Force -Path $directory | Out-Null
    }

    $json = $Object | ConvertTo-Json -Depth 8
    [IO.File]::WriteAllText($Path, $json, [Text.UTF8Encoding]::new($false))
}

function Write-BthPS3GitHubOutput {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [hashtable] $Values,

        [Parameter(Mandatory)]
        [string] $GitHubOutput
    )

    $directory = Split-Path -Parent $GitHubOutput
    if ($directory -and -not (Test-Path -LiteralPath $directory)) {
        New-Item -ItemType Directory -Force -Path $directory | Out-Null
    }

    $lines = foreach ($key in $Values.Keys) {
        "$key=$($Values[$key])"
    }

    Add-Content -LiteralPath $GitHubOutput -Value $lines -Encoding utf8
    return $lines
}

function Get-BthPS3GitHubArtifactNames {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string] $Repository,

        [Parameter(Mandatory)]
        [long] $RunId
    )

    $payload = gh api "repos/$Repository/actions/runs/$RunId/artifacts" | ConvertFrom-Json
    if ($LASTEXITCODE) {
        throw "Failed to list artifacts for run $RunId."
    }

    @($payload.artifacts | Where-Object { -not $_.expired } | ForEach-Object { [string]$_.name })
}

function Save-BthPS3GitHubArtifact {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string] $Repository,

        [Parameter(Mandatory)]
        [long] $RunId,

        [Parameter(Mandatory)]
        [string] $Name,

        [Parameter(Mandatory)]
        [string] $Directory
    )

    if (Test-Path -LiteralPath $Directory) {
        Remove-Item -LiteralPath $Directory -Recurse -Force
    }

    New-Item -ItemType Directory -Force -Path $Directory | Out-Null
    gh run download $RunId --repo $Repository --name $Name --dir $Directory *>$null
    if ($LASTEXITCODE) {
        throw "Failed to download artifact '$Name' from run $RunId."
    }
}

function Read-BthPS3ReleaseMetadataFile {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string] $Path
    )

    $file = Get-ChildItem -LiteralPath $Path -Recurse -File -Filter 'release-metadata.json' |
        Select-Object -First 1
    if (-not $file) {
        throw "release-metadata.json was not found under $Path."
    }

    Get-Content -LiteralPath $file.FullName -Raw | ConvertFrom-Json
}

function Get-BthPS3ExistingSetupReleaseTags {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string] $Repository,

        [Parameter(Mandatory)]
        [string] $SetupVersion
    )

    if ($SetupVersion -notmatch '^\d+\.\d+\.\d+$') {
        throw "SetupVersion must be MAJOR.MINOR.PATCH. Got: '$SetupVersion'."
    }

    $prefix = "setup-v$SetupVersion"
    $refs = gh api "repos/$Repository/git/matching-refs/tags/$prefix" | ConvertFrom-Json
    if ($LASTEXITCODE) {
        throw "Failed to list tags matching $prefix."
    }

    @($refs | ForEach-Object { [string]$_.ref -replace '^refs/tags/', '' })
}

function Resolve-BthPS3SetupArtifactRuns {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string] $Repository,

        [Parameter(Mandatory)]
        [string] $DriverTag
    )

    $identity = ConvertTo-BthPS3SetupReleaseIdentity -DriverTag $DriverTag
    $seen = [System.Collections.Generic.HashSet[long]]::new()
    $candidates = [System.Collections.Generic.List[object]]::new()

    # Call gh directly. A PowerShell array-of-arrays flattens, and splatting a
    # string then invokes `gh r u n` ("unknown command r").
    $jsonFields = 'databaseId,headSha,createdAt,event,headBranch,url'
    $listedJson = [System.Collections.Generic.List[string]]::new()
    $listedJson.Add([string](gh run list --repo $Repository --workflow build.yml --branch $identity.DriverTag --status success --limit 20 --json $jsonFields))
    if ($LASTEXITCODE) {
        throw "Failed to list Build workflow runs for $($identity.DriverTag)."
    }

    $listedJson.Add([string](gh run list --repo $Repository --workflow build.yml --event workflow_dispatch --status success --limit 30 --json $jsonFields))
    if ($LASTEXITCODE) {
        throw "Failed to list Build workflow runs for $($identity.DriverTag)."
    }

    foreach ($json in $listedJson) {
        $runs = $json | ConvertFrom-Json
        foreach ($run in @($runs)) {
            $id = [int64]$run.databaseId
            if ($seen.Add($id)) {
                $candidates.Add($run)
            }
        }
    }

    $candidates = @($candidates | Sort-Object { Get-Date $_.createdAt } -Descending)
    $stage = Join-Path ([IO.Path]::GetTempPath()) ("bthps3-setup-resolve-" + [guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory -Force -Path $stage | Out-Null

    try {
        foreach ($run in $candidates) {
            $runId = [int64]$run.databaseId
            $names = Get-BthPS3GitHubArtifactNames -Repository $Repository -RunId $runId
            if ($names -notcontains 'release-metadata' -or $names -notcontains 'bthps3-tools') {
                Write-Output "Skipping Build run $runId; missing release-metadata or bthps3-tools."
                continue
            }

            $metaDir = Join-Path $stage "build-$runId"
            Save-BthPS3GitHubArtifact -Repository $Repository -RunId $runId -Name 'release-metadata' -Directory $metaDir
            $metadata = Read-BthPS3ReleaseMetadataFile -Path $metaDir
            try {
                Assert-BthPS3ReleaseMetadataMatchesTag -Metadata $metadata -DriverTag $identity.DriverTag
            }
            catch {
                Write-Output "Skipping Build run ${runId}: $($_.Exception.Message)"
                continue
            }

            $driversRunId = $null
            if ($names -contains 'bthps3-microsoft-drivers') {
                $driversRunId = $runId
            }
            else {
                $driversRunId = Find-BthPS3MicrosoftDriversRun -Repository $Repository -DriverTag $identity.DriverTag -Stage $stage
            }

            if (-not $driversRunId) {
                throw "Build run $runId has tools for $($identity.DriverTag), but bthps3-microsoft-drivers is missing. Wait for Partner Center signing to finish, then re-dispatch."
            }

            return [pscustomobject]@{
                BuildRunId    = $runId
                DriversRunId  = [int64]$driversRunId
                DriverVersion = [string]$metadata.driverVersion
                DriverCommit  = [string]$metadata.commit
                Metadata      = $metadata
            }
        }
    }
    finally {
        if (Test-Path -LiteralPath $stage) {
            Remove-Item -LiteralPath $stage -Recurse -Force
        }
    }

    throw "No successful Build run with release-metadata and bthps3-tools was found for $($identity.DriverTag)."
}

function Find-BthPS3MicrosoftDriversRun {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string] $Repository,

        [Parameter(Mandatory)]
        [string] $DriverTag,

        [Parameter(Mandatory)]
        [string] $Stage
    )

    $identity = ConvertTo-BthPS3SetupReleaseIdentity -DriverTag $DriverTag
    $partnerRuns = gh run list --repo $Repository --workflow partner-signing.yml --status success --limit 50 --json databaseId,createdAt |
        ConvertFrom-Json
    if ($LASTEXITCODE) {
        throw 'Failed to list Partner Center signing runs.'
    }

    foreach ($run in @($partnerRuns | Sort-Object { Get-Date $_.createdAt } -Descending)) {
        $runId = [int64]$run.databaseId
        $names = Get-BthPS3GitHubArtifactNames -Repository $Repository -RunId $runId
        if ($names -notcontains 'bthps3-microsoft-drivers') {
            continue
        }

        if ($names -notcontains 'release-metadata') {
            Write-Host "Partner Center run $runId has attested drivers but no release-metadata; skipping identity check fallback."
            continue
        }

        $metaDir = Join-Path $Stage "partner-$runId"
        Save-BthPS3GitHubArtifact -Repository $Repository -RunId $runId -Name 'release-metadata' -Directory $metaDir
        $metadata = Read-BthPS3ReleaseMetadataFile -Path $metaDir
        try {
            Assert-BthPS3ReleaseMetadataMatchesTag -Metadata $metadata -DriverTag $identity.DriverTag
        }
        catch {
            Write-Host "Skipping Partner Center run ${runId}: $($_.Exception.Message)"
            continue
        }

        return $runId
    }

    return $null
}

function New-BthPS3SetupGitTag {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string] $Repository,

        [Parameter(Mandatory)]
        [string] $Tag,

        [Parameter(Mandatory)]
        [string] $Sha
    )

    if ($Sha -notmatch '^[0-9a-f]{40}$') {
        throw "Tag target SHA is missing or not a full commit: '$Sha'."
    }

    if ($Tag -notmatch '^setup-v\d+\.\d+\.\d+$' -and $Tag -notmatch '^setup-v\d+\.\d+\.\d+-r[1-9][0-9]*$') {
        throw "Refusing to create unexpected setup tag '$Tag'."
    }

    gh api -X POST "repos/$Repository/git/refs" -f ref="refs/tags/$Tag" -f sha=$Sha
    if ($LASTEXITCODE) {
        throw "Failed to create tag $Tag at $Sha."
    }

    return $Tag
}

function Get-BthPS3MsiTableRows {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string] $MsiPath,

        [Parameter(Mandatory)]
        [string] $Sql,

        # Windows Installer's Record COM object does not expose FieldCount through
        # PowerShell's COM adapter, so the selected column count has to be passed in.
        [ValidateRange(1, 16)]
        [int] $ColumnCount = 1
    )

    if (-not (Test-Path -LiteralPath $MsiPath -PathType Leaf)) {
        throw "MSI was not found: $MsiPath"
    }

    $installer = $null
    $database = $null
    $view = $null
    try {
        $installer = New-Object -ComObject WindowsInstaller.Installer
        $database = $installer.OpenDatabase((Resolve-Path -LiteralPath $MsiPath).Path, 0)
        $view = $database.OpenView($Sql)
        [void]$view.Execute()

        $rows = [System.Collections.Generic.List[object]]::new()
        while ($true) {
            $record = $view.Fetch()
            if ($null -eq $record) {
                break
            }

            try {
                $values = @(
                    for ($i = 1; $i -le $ColumnCount; $i++) {
                        [string]$record.StringData($i)
                    }
                )
                $rows.Add($values)
            }
            finally {
                [void][Runtime.InteropServices.Marshal]::ReleaseComObject($record)
            }
        }

        return $rows.ToArray()
    }
    finally {
        foreach ($comObject in @($view, $database, $installer)) {
            if ($null -ne $comObject) {
                [void][Runtime.InteropServices.Marshal]::ReleaseComObject($comObject)
            }
        }
    }
}

function Test-BthPS3IsPeImage {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string] $Path
    )

    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) {
        return $false
    }

    $stream = [IO.File]::Open($Path, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::ReadWrite)
    try {
        if ($stream.Length -lt 68) {
            return $false
        }

        $header = New-Object byte[] 64
        if ($stream.Read($header, 0, 64) -ne 64 -or $header[0] -ne 0x4D -or $header[1] -ne 0x5A) {
            return $false
        }

        $lfanew = [BitConverter]::ToInt32($header, 0x3C)
        if ($lfanew -lt 0 -or ($lfanew + 4) -gt $stream.Length) {
            return $false
        }

        $stream.Position = $lfanew
        $signature = New-Object byte[] 4
        if ($stream.Read($signature, 0, 4) -ne 4) {
            return $false
        }

        return $signature[0] -eq 0x50 -and $signature[1] -eq 0x45 -and $signature[2] -eq 0 -and $signature[3] -eq 0
    }
    finally {
        $stream.Dispose()
    }
}

function Test-BthPS3AuthenticodeExtension {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string] $Path
    )

    $extension = [IO.Path]::GetExtension($Path)
    return $extension -match '^\.(exe|dll|sys|ocx|mui|scr|efi)$'
}

function Get-BthPS3AuthenticodeProbePath {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string] $Path
    )

    if (Test-BthPS3AuthenticodeExtension -Path $Path) {
        return [pscustomobject]@{
            Path     = $Path
            TempRoot = $null
        }
    }

    # Get-AuthenticodeSignature ignores images whose extension it does not
    # recognize, including the extensionless assemblies MakeSfxCA sometimes stores.
    $tempRoot = Join-Path ([IO.Path]::GetTempPath()) ("bthps3-pe-probe-" + [guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory -Force -Path $tempRoot | Out-Null
    $probe = Join-Path $tempRoot (([IO.Path]::GetFileName($Path)) + '.dll')
    Copy-Item -LiteralPath $Path -Destination $probe
    return [pscustomobject]@{
        Path     = $probe
        TempRoot = $tempRoot
    }
}

function Get-BthPS3PeSignature {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string] $Path
    )

    $probe = Get-BthPS3AuthenticodeProbePath -Path $Path
    try {
        return Get-AuthenticodeSignature -LiteralPath $probe.Path
    }
    finally {
        if ($probe.TempRoot -and (Test-Path -LiteralPath $probe.TempRoot)) {
            Remove-Item -LiteralPath $probe.TempRoot -Recurse -Force
        }
    }
}

function Assert-BthPS3PeSignature {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string] $Path,

        [switch] $RequireAllowlistedPublisher
    )

    $signature = Get-BthPS3PeSignature -Path $Path
    if ($signature.Status -ne 'Valid' -or -not $signature.SignerCertificate) {
        throw "PE image is not validly signed: $Path (Status=$($signature.Status))."
    }

    if ($RequireAllowlistedPublisher) {
        Assert-BthPS3AllowlistedPublisher -Certificate $signature.SignerCertificate -Path $Path
    }

    return $signature
}

function Assert-BthPS3TrustedOrPublisherSignature {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string] $Path
    )

    $signature = Assert-BthPS3PeSignature -Path $Path
    $subject = [string]$signature.SignerCertificate.Subject
    if ((Test-BthPS3IsAllowlistedPublisher -Certificate $signature.SignerCertificate) -or
        $subject -match 'Microsoft') {
        Write-Output "Valid: $Path ($subject)"
        return
    }

    throw "Unexpected signer on $Path : $subject"
}

function Get-BthPS3UnsignedPeFiles {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string] $Directory
    )

    if (-not (Test-Path -LiteralPath $Directory -PathType Container)) {
        throw "PE directory was not found: $Directory"
    }

    $unsigned = [System.Collections.Generic.List[string]]::new()
    $files = @(
        Get-ChildItem -LiteralPath $Directory -File |
            Where-Object { $_.Extension -match '^\.(exe|dll)$' -and (Test-BthPS3IsPeImage -Path $_.FullName) }
    )
    foreach ($file in $files) {
        $signature = Get-AuthenticodeSignature -LiteralPath $file.FullName
        if ($signature.Status -eq 'Valid') {
            continue
        }

        if ($signature.Status -eq 'NotSigned') {
            $unsigned.Add($file.FullName)
            continue
        }

        throw "Unexpected Authenticode status $($signature.Status) on $($file.FullName)."
    }

    return @($unsigned)
}

function Assert-BthPS3DirectoryPeSignatures {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string] $Directory,

        [AllowNull()]
        [AllowEmptyCollection()]
        [string[]] $PublisherOwnedFiles
    )

    if (-not (Test-Path -LiteralPath $Directory -PathType Container)) {
        throw "PE directory was not found: $Directory"
    }

    $owned = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    foreach ($name in @($PublisherOwnedFiles)) {
        if (-not [string]::IsNullOrWhiteSpace($name)) {
            [void]$owned.Add($name)
        }
    }

    $files = @(Get-ChildItem -LiteralPath $Directory -File | Where-Object { $_.Extension -match '^\.(exe|dll)$' })
    if ($files.Count -eq 0) {
        throw "No PE images were found in $Directory."
    }

    foreach ($file in $files) {
        $requirePublisher = $owned.Contains($file.Name)
        Assert-BthPS3PeSignature -Path $file.FullName -RequireAllowlistedPublisher:$requirePublisher | Out-Null
        Write-Output "Valid: $($file.FullName)"
    }
}

function Resolve-BthPS3WxsSourceFile {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string] $WxsPath,

        [Parameter(Mandatory)]
        [string] $SourceFile
    )

    if ([IO.Path]::IsPathRooted($SourceFile)) {
        return [IO.Path]::GetFullPath($SourceFile)
    }

    $base = Split-Path -Parent (Resolve-Path -LiteralPath $WxsPath).Path
    return [IO.Path]::GetFullPath((Join-Path $base $SourceFile))
}

function Get-BthPS3WxsEmbeddedPeFiles {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string] $WxsPath
    )

    if (-not (Test-Path -LiteralPath $WxsPath -PathType Leaf)) {
        throw "WiX source was not found: $WxsPath"
    }

    $xml = New-Object System.Xml.XmlDocument
    $xml.Load((Resolve-Path -LiteralPath $WxsPath).Path)

    $resolved = [System.Collections.Generic.List[string]]::new()
    foreach ($elementName in @('EmbeddedUI', 'Binary')) {
        $nodes = @($xml.SelectNodes("//*[local-name()='$elementName']"))
        $peFiles = [System.Collections.Generic.List[string]]::new()
        foreach ($node in $nodes) {
            $source = [string]$node.GetAttribute('SourceFile')
            if ([string]::IsNullOrWhiteSpace($source)) {
                continue
            }

            $full = Resolve-BthPS3WxsSourceFile -WxsPath $WxsPath -SourceFile $source
            if (-not (Test-Path -LiteralPath $full -PathType Leaf)) {
                throw "WiX $elementName SourceFile does not exist: $full"
            }

            if (Test-BthPS3IsPeImage -Path $full) {
                $peFiles.Add($full)
            }
        }

        if ($peFiles.Count -eq 0) {
            throw "WiX source has no $elementName PE image: $WxsPath"
        }

        foreach ($path in $peFiles) {
            $resolved.Add($path)
        }
    }

    return @($resolved | Select-Object -Unique)
}

function Get-BthPS3MsiStreamPayload {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string] $MsiPath,

        [Parameter(Mandatory)]
        [string] $Sql,

        [Parameter(Mandatory)]
        [string] $Label
    )

    if (-not (Test-Path -LiteralPath $MsiPath -PathType Leaf)) {
        throw "MSI was not found: $MsiPath"
    }

    $tempRoot = Join-Path ([IO.Path]::GetTempPath()) ("bthps3-msi-stream-" + [guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory -Force -Path $tempRoot | Out-Null
    $destination = Join-Path $tempRoot 'payload.bin'

    $installer = $null
    $database = $null
    $view = $null
    $record = $null
    try {
        $installer = New-Object -ComObject WindowsInstaller.Installer
        $database = $installer.OpenDatabase((Resolve-Path -LiteralPath $MsiPath).Path, 0)
        $view = $database.OpenView($Sql)
        [void]$view.Execute()
        $record = $view.Fetch()
        if ($null -eq $record) {
            throw "Stream '$Label' was not found in $MsiPath."
        }

        $remaining = [int64]$record.DataSize(1)
        if ($remaining -le 0) {
            throw "Stream '$Label' in $MsiPath is empty."
        }

        $output = [IO.File]::Create($destination)
        try {
            while ($remaining -gt 0) {
                $chunkSize = [int][Math]::Min(1048576L, $remaining)
                # Record.ReadStream(..., 1) returns a string whose Char values are the raw bytes.
                $chunk = $record.ReadStream(1, $chunkSize, 1)
                $bytes = [byte[]][char[]]$chunk
                if ($bytes.Length -le 0) {
                    throw "Windows Installer stopped streaming '$Label' with $remaining bytes remaining."
                }

                $output.Write($bytes, 0, $bytes.Length)
                $remaining -= $bytes.Length
            }
        }
        finally {
            $output.Dispose()
        }

        return [pscustomobject]@{
            Path     = $destination
            TempRoot = $tempRoot
        }
    }
    catch {
        if (Test-Path -LiteralPath $tempRoot) {
            Remove-Item -LiteralPath $tempRoot -Recurse -Force
        }
        throw
    }
    finally {
        foreach ($comObject in @($record, $view, $database, $installer)) {
            if ($null -ne $comObject) {
                [void][Runtime.InteropServices.Marshal]::ReleaseComObject($comObject)
            }
        }
    }
}

function Assert-BthPS3SfxCaContentsSigned {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string] $Path,

        [switch] $RequireCabinet
    )

    $bytes = [IO.File]::ReadAllBytes((Resolve-Path -LiteralPath $Path).Path)
    if ($null -eq (Find-BthPS3CabinetRange -Bytes $bytes)) {
        if ($RequireCabinet) {
            throw "SfxCA package has no appended cabinet: $Path"
        }

        return @()
    }

    $expanded = Expand-BthPS3SfxCaCabinet -Path $Path
    try {
        $records = [System.Collections.Generic.List[object]]::new()
        foreach ($file in @($expanded.Files)) {
            if (-not (Test-BthPS3IsPeImage -Path $file.FullName)) {
                continue
            }

            $signature = Assert-BthPS3PeSignature -Path $file.FullName
            $records.Add([pscustomobject]@{
                    Name       = $file.Name
                    Status     = [string]$signature.Status
                    Signer     = Get-BthPS3CertificateSimpleName -Certificate $signature.SignerCertificate
                    Subject    = [string]$signature.SignerCertificate.Subject
                    Thumbprint = [string]$signature.SignerCertificate.Thumbprint
                })
        }

        if ($records.Count -eq 0) {
            throw "SfxCA package contains no PE images: $Path"
        }

        Write-Host "SfxCA package is signed inside: $Path ($($records.Count) PE images)"
        return @($records)
    }
    finally {
        if ($expanded.TempRoot -and (Test-Path -LiteralPath $expanded.TempRoot)) {
            Remove-Item -LiteralPath $expanded.TempRoot -Recurse -Force
        }
    }
}

function Assert-BthPS3MsiEmbeddedSignatures {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string] $MsiPath
    )

    $tables = @(
        Get-BthPS3MsiTableRows -MsiPath $MsiPath -Sql "SELECT ``Name`` FROM ``_Tables``" -ColumnCount 1 |
            ForEach-Object { $_[0] }
    )
    foreach ($required in @('Binary', 'MsiEmbeddedUI')) {
        if ($tables -notcontains $required) {
            throw "MSI is missing the $required table: $MsiPath"
        }
    }

    $records = [System.Collections.Generic.List[object]]::new()
    $checked = 0
    foreach ($table in @(
            @{ Name = 'Binary'; Key = 'Name' }
            @{ Name = 'MsiEmbeddedUI'; Key = 'MsiEmbeddedUI' }
        )) {
        $tableName = $table.Name
        $key = $table.Key
        $names = @(
            Get-BthPS3MsiTableRows -MsiPath $MsiPath -Sql "SELECT ``$key`` FROM ``$tableName``" -ColumnCount 1 |
                ForEach-Object { $_[0] }
        )
        $peCount = 0
        $sfxCaCount = 0
        foreach ($name in $names) {
            if ($name -match "'") {
                throw "MSI stream name contains a quote and cannot be queried safely: '$name'."
            }

            $payload = Get-BthPS3MsiStreamPayload `
                -MsiPath $MsiPath `
                -Sql "SELECT ``Data`` FROM ``$tableName`` WHERE ``$key``='$name'" `
                -Label "$tableName/$name"
            try {
                if (-not (Test-BthPS3IsPeImage -Path $payload.Path)) {
                    continue
                }

                $peCount++
                $hasCabinet = Test-BthPS3PeHasSfxCaCabinet -Path $payload.Path
                $signature = Assert-BthPS3PeSignature -Path $payload.Path
                Assert-BthPS3MsiEmbeddedStreamSigner `
                    -TableName $tableName `
                    -StreamName $name `
                    -Certificate $signature.SignerCertificate `
                    -HasSfxCaCabinet:$hasCabinet

                $records.Add((New-BthPS3SignedFileReportEntry `
                            -Category 'Embedded MSI PE streams & SfxCA cabinet contents' `
                            -File "$tableName/$name" `
                            -Action 'existing' `
                            -Signature $signature))

                if ($hasCabinet) {
                    $sfxCaCount++
                    $inner = @(Assert-BthPS3SfxCaContentsSigned -Path $payload.Path -RequireCabinet)
                    foreach ($entry in $inner) {
                        $records.Add([pscustomobject]@{
                                Category   = 'Embedded MSI PE streams & SfxCA cabinet contents'
                                File       = "$tableName/$name::$($entry.Name)"
                                Action     = 'existing'
                                Signer     = [string]$entry.Signer
                                Subject    = [string]$entry.Subject
                                Thumbprint = [string]$entry.Thumbprint
                                Sha256     = ''
                            })
                    }
                }

                $checked++
                Write-Host "Signed embedded ${tableName}: $name"
            }
            finally {
                if ($payload.TempRoot -and (Test-Path -LiteralPath $payload.TempRoot)) {
                    Remove-Item -LiteralPath $payload.TempRoot -Recurse -Force
                }
            }
        }

        if ($peCount -eq 0) {
            throw "MSI $tableName table has no embedded PE image: $MsiPath"
        }

        if ($sfxCaCount -eq 0) {
            throw "MSI $tableName table has no publisher-signed SfxCA package: $MsiPath"
        }
    }

    Write-Host "Embedded installer images are signed: $checked"
    return @($records)
}

function Assert-BthPS3StagedPayloadSignatures {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string] $RepositoryRoot,

        [Parameter(Mandatory)]
        [string] $SetupRoot
    )

    $publisherOwned = @(
        (Join-Path $SetupRoot 'artifacts\bin\BthPS3CfgUI.exe')
        (Join-Path $RepositoryRoot 'BthPS3Installer\nefcon\x64\nefconc.exe')
        (Join-Path $RepositoryRoot 'BthPS3Installer\nefcon\x64\nefconw.exe')
        (Join-Path $RepositoryRoot 'BthPS3Installer\nefcon\ARM64\nefconc.exe')
        (Join-Path $RepositoryRoot 'BthPS3Installer\nefcon\ARM64\nefconw.exe')
        (Join-Path $RepositoryRoot 'BthPS3Installer\nefarius_BthPS3_Updater.exe')
    )
    foreach ($file in $publisherOwned) {
        if (-not (Test-Path -LiteralPath $file -PathType Leaf)) {
            throw "Staged payload file is missing: $file"
        }

        Assert-BthPS3PeSignature -Path $file -RequireAllowlistedPublisher | Out-Null
        Write-Output "Publisher-signed: $file"
    }
}

function Write-BthPS3GitHubMultilineOutput {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string] $Name,

        [AllowNull()]
        [AllowEmptyCollection()]
        [string[]] $Values,

        [Parameter(Mandatory)]
        [string] $GitHubOutput
    )

    if ($Name -notmatch '^[A-Za-z0-9_-]+$') {
        throw "GitHub output name contains unsupported characters: '$Name'."
    }

    $directory = Split-Path -Parent $GitHubOutput
    if ($directory -and -not (Test-Path -LiteralPath $directory)) {
        New-Item -ItemType Directory -Force -Path $directory | Out-Null
    }

    $delimiter = "bthps3_$([guid]::NewGuid().ToString('N'))"
    $lines = @("$Name<<$delimiter") + @($Values) + @($delimiter)
    Add-Content -LiteralPath $GitHubOutput -Value $lines -Encoding utf8
}

function Get-BthPS3SignedFilesReportPath {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string] $RepositoryRoot
    )

    return Join-Path $RepositoryRoot 'signed-files-report.json'
}

function Initialize-BthPS3SignedFilesReport {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string] $Path
    )

    $directory = Split-Path -Parent $Path
    if ($directory -and -not (Test-Path -LiteralPath $directory)) {
        New-Item -ItemType Directory -Force -Path $directory | Out-Null
    }

    [IO.File]::WriteAllText($Path, '[]', [Text.UTF8Encoding]::new($false))
}

function New-BthPS3SignedFileReportEntry {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string] $Category,

        [Parameter(Mandatory)]
        [string] $File,

        [Parameter(Mandatory)]
        [ValidateSet('signed', 'existing')]
        [string] $Action,

        [Parameter(Mandatory)]
        $Signature,

        [string] $Sha256 = ''
    )

    $signer = ''
    $subject = ''
    $thumbprint = ''
    if ($Signature.SignerCertificate) {
        $signer = Get-BthPS3CertificateSimpleName -Certificate $Signature.SignerCertificate
        $subject = [string]$Signature.SignerCertificate.Subject
        $thumbprint = [string]$Signature.SignerCertificate.Thumbprint
    }

    return [pscustomobject]@{
        Category   = $Category
        File       = $File
        Action     = $Action
        Signer     = $signer
        Subject    = $subject
        Thumbprint = $thumbprint
        Sha256     = $Sha256
    }
}

function Get-BthPS3SignedFileReportEntryFromPath {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string] $Category,

        [Parameter(Mandatory)]
        [string] $Path,

        [Parameter(Mandatory)]
        [string] $File,

        [Parameter(Mandatory)]
        [ValidateSet('signed', 'existing')]
        [string] $Action,

        [string] $Sha256 = ''
    )

    $signature = Get-BthPS3PeSignature -Path $Path
    return New-BthPS3SignedFileReportEntry `
        -Category $Category `
        -File $File `
        -Action $Action `
        -Signature $signature `
        -Sha256 $Sha256
}

function Read-BthPS3SignedFilesReport {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string] $Path
    )

    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) {
        return @()
    }

    $raw = Get-Content -LiteralPath $Path -Raw
    if ([string]::IsNullOrWhiteSpace($raw)) {
        return @()
    }

    $parsed = $raw | ConvertFrom-Json
    if ($null -eq $parsed) {
        return @()
    }

    return @($parsed)
}

function Add-BthPS3SignedFilesReportEntries {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string] $Path,

        [AllowNull()]
        [AllowEmptyCollection()]
        $Entries
    )

    $existing = @(Read-BthPS3SignedFilesReport -Path $Path)
    $incoming = @($Entries | Where-Object { $null -ne $_ })
    $combined = @($existing + $incoming)
    $json = ConvertTo-Json -InputObject $combined -Depth 6
    [IO.File]::WriteAllText($Path, $json, [Text.UTF8Encoding]::new($false))
}

function ConvertTo-BthPS3MarkdownTableCell {
    [CmdletBinding()]
    param(
        [AllowNull()]
        [string] $Value
    )

    if ([string]::IsNullOrEmpty($Value)) {
        return ''
    }

    return $Value.Replace('|', '\|').Replace("`r", ' ').Replace("`n", ' ')
}

function Format-BthPS3SignedFilesSummary {
    [CmdletBinding()]
    param(
        [AllowNull()]
        [AllowEmptyCollection()]
        $Entries
    )

    $items = @($Entries | Where-Object { $null -ne $_ })
    $categories = @(
        'Staged drivers & payload'
        'Installer assemblies'
        'Embedded MSI PE streams & SfxCA cabinet contents'
        'Final MSI'
    )

    $lines = [System.Collections.Generic.List[string]]::new()
    $lines.Add('# Signed files')
    $lines.Add('')
    $lines.Add("Verified $($items.Count) signed file(s) during this setup build.")
    $lines.Add('')

    foreach ($category in $categories) {
        $group = @($items | Where-Object { [string]$_.Category -eq $category })
        $lines.Add("## $category ($($group.Count))")
        $lines.Add('')
        if ($group.Count -eq 0) {
            $lines.Add('_No files recorded for this stage yet._')
            $lines.Add('')
            continue
        }

        $includeSha = $category -eq 'Final MSI'
        if ($includeSha) {
            $lines.Add('| File | Action | Signer | SHA-256 |')
            $lines.Add('| --- | --- | --- | --- |')
        }
        else {
            $lines.Add('| File | Action | Signer |')
            $lines.Add('| --- | --- | --- |')
        }

        foreach ($entry in $group) {
            $file = ConvertTo-BthPS3MarkdownTableCell -Value ([string]$entry.File)
            $action = ConvertTo-BthPS3MarkdownTableCell -Value ([string]$entry.Action)
            $signer = ConvertTo-BthPS3MarkdownTableCell -Value ([string]$entry.Signer)
            if ($includeSha) {
                $sha = ConvertTo-BthPS3MarkdownTableCell -Value ([string]$entry.Sha256)
                $lines.Add("| $file | $action | $signer | $sha |")
            }
            else {
                $lines.Add("| $file | $action | $signer |")
            }
        }

        $lines.Add('')
    }

    return ($lines -join [Environment]::NewLine)
}

function Write-BthPS3SignedFilesJobSummary {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string] $ReportPath,

        [Parameter(Mandatory)]
        [string] $GitHubStepSummary
    )

    $markdown = Format-BthPS3SignedFilesSummary -Entries (Read-BthPS3SignedFilesReport -Path $ReportPath)
    Add-Content -LiteralPath $GitHubStepSummary -Value $markdown -Encoding utf8
}

function Get-BthPS3StagedPayloadSignedFileEntries {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string] $RepositoryRoot,

        [Parameter(Mandatory)]
        [string] $SetupRoot
    )

    $entries = [System.Collections.Generic.List[object]]::new()
    foreach ($relative in Get-BthPS3RequiredAttestedDriverBinaries) {
        $path = Join-Path $SetupRoot (Join-Path 'drivers' $relative)
        $entries.Add((Get-BthPS3SignedFileReportEntryFromPath `
                    -Category 'Staged drivers & payload' `
                    -Path $path `
                    -File ("drivers/$relative" -replace '\\', '/') `
                    -Action 'existing'))
    }

    $publisherOwned = @(
        @{ Path = (Join-Path $SetupRoot 'artifacts\bin\BthPS3CfgUI.exe'); File = 'artifacts/bin/BthPS3CfgUI.exe' }
        @{ Path = (Join-Path $RepositoryRoot 'BthPS3Installer\nefcon\x64\nefconc.exe'); File = 'BthPS3Installer/nefcon/x64/nefconc.exe' }
        @{ Path = (Join-Path $RepositoryRoot 'BthPS3Installer\nefcon\x64\nefconw.exe'); File = 'BthPS3Installer/nefcon/x64/nefconw.exe' }
        @{ Path = (Join-Path $RepositoryRoot 'BthPS3Installer\nefcon\ARM64\nefconc.exe'); File = 'BthPS3Installer/nefcon/ARM64/nefconc.exe' }
        @{ Path = (Join-Path $RepositoryRoot 'BthPS3Installer\nefcon\ARM64\nefconw.exe'); File = 'BthPS3Installer/nefcon/ARM64/nefconw.exe' }
        @{ Path = (Join-Path $RepositoryRoot 'BthPS3Installer\nefarius_BthPS3_Updater.exe'); File = 'BthPS3Installer/nefarius_BthPS3_Updater.exe' }
    )
    foreach ($item in $publisherOwned) {
        $entries.Add((Get-BthPS3SignedFileReportEntryFromPath `
                    -Category 'Staged drivers & payload' `
                    -Path $item.Path `
                    -File $item.File `
                    -Action 'existing'))
    }

    return @($entries)
}

function Get-BthPS3DirectorySignedFileEntries {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string] $Directory,

        [Parameter(Mandatory)]
        [string] $Category,

        [AllowNull()]
        [AllowEmptyCollection()]
        [string[]] $FreshlySignedFiles
    )

    $fresh = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    foreach ($path in @($FreshlySignedFiles)) {
        if (-not [string]::IsNullOrWhiteSpace($path)) {
            [void]$fresh.Add([IO.Path]::GetFullPath($path))
            [void]$fresh.Add([IO.Path]::GetFileName($path))
        }
    }

    $entries = [System.Collections.Generic.List[object]]::new()
    $files = @(Get-ChildItem -LiteralPath $Directory -File | Where-Object { $_.Extension -match '^\.(exe|dll)$' })
    foreach ($file in $files) {
        $action = if ($fresh.Contains($file.FullName) -or $fresh.Contains($file.Name)) { 'signed' } else { 'existing' }
        $entries.Add((Get-BthPS3SignedFileReportEntryFromPath `
                    -Category $Category `
                    -Path $file.FullName `
                    -File $file.Name `
                    -Action $action))
    }

    return @($entries)
}

function Get-BthPS3SfxCaPackageSignedFileEntries {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string[]] $Paths,

        [AllowNull()]
        [AllowEmptyCollection()]
        [string[]] $FreshlySignedFiles
    )

    $fresh = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    foreach ($path in @($FreshlySignedFiles)) {
        if (-not [string]::IsNullOrWhiteSpace($path)) {
            [void]$fresh.Add([IO.Path]::GetFullPath($path))
            [void]$fresh.Add([IO.Path]::GetFileName($path))
        }
    }

    $entries = [System.Collections.Generic.List[object]]::new()
    foreach ($path in @($Paths)) {
        $full = [IO.Path]::GetFullPath($path)
        $action = if ($fresh.Contains($full) -or $fresh.Contains([IO.Path]::GetFileName($full))) { 'signed' } else { 'existing' }
        $entries.Add((Get-BthPS3SignedFileReportEntryFromPath `
                    -Category 'Embedded MSI PE streams & SfxCA cabinet contents' `
                    -Path $full `
                    -File ([IO.Path]::GetFileName($full)) `
                    -Action $action))
    }

    return @($entries)
}
