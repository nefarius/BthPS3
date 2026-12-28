#Requires -Version 7.0
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$here = Split-Path -Parent $MyInvocation.MyCommand.Path
. (Join-Path $here 'SetupRelease.ps1')

function Assert-Equal($Actual, $Expected, [string] $Name) {
    if ($Actual -cne $Expected) {
        throw "FAIL ${Name}: expected '${Expected}', got '${Actual}'"
    }
    Write-Output "PASS $Name"
}

function Assert-True([bool] $Condition, [string] $Name) {
    if (-not $Condition) {
        throw "FAIL $Name"
    }
    Write-Output "PASS $Name"
}

function Assert-Throws([scriptblock] $Action, [string] $Name) {
    $threw = $false
    try {
        & $Action
    }
    catch {
        $threw = $true
    }

    if (-not $threw) {
        throw "FAIL ${Name}: expected an exception"
    }

    Write-Output "PASS $Name"
}

function New-TestDriverPackage {
    param([string] $Root)

    New-Item -ItemType Directory -Force -Path @(
        (Join-Path $Root 'BthPS3\x64')
        (Join-Path $Root 'BthPS3\ARM64')
        (Join-Path $Root 'BthPS3PSM\x64')
        (Join-Path $Root 'BthPS3PSM\ARM64')
    ) | Out-Null
    Set-Content -LiteralPath (Join-Path $Root 'BthPS3\BthPS3.inf') -Value 'inf' -Encoding utf8
    Set-Content -LiteralPath (Join-Path $Root 'BthPS3\BthPS3_PDO_NULL_Device.inf') -Value 'null' -Encoding utf8
    Set-Content -LiteralPath (Join-Path $Root 'BthPS3\x64\BthPS3.sys') -Value 'sys' -Encoding utf8
    Set-Content -LiteralPath (Join-Path $Root 'BthPS3\ARM64\BthPS3.sys') -Value 'sys' -Encoding utf8
    Set-Content -LiteralPath (Join-Path $Root 'BthPS3PSM\BthPS3PSM.inf') -Value 'inf' -Encoding utf8
    Set-Content -LiteralPath (Join-Path $Root 'BthPS3PSM\x64\BthPS3PSM.sys') -Value 'sys' -Encoding utf8
    Set-Content -LiteralPath (Join-Path $Root 'BthPS3PSM\ARM64\BthPS3PSM.sys') -Value 'sys' -Encoding utf8
    return $Root
}

function New-TestPublisherCertificate {
    param(
        [string] $SimpleName,
        [string] $Subject = '',
        [string] $Thumbprint = 'DEADBEEF'
    )

    $cert = [pscustomobject]@{
        Subject         = $Subject
        Thumbprint      = $Thumbprint
        SimpleNameValue = $SimpleName
    }
    $cert | Add-Member -MemberType ScriptMethod -Name GetNameInfo -Value {
        param($nameType, $forIssuer)
        if ($nameType -ne [System.Security.Cryptography.X509Certificates.X509NameType]::SimpleName -or $forIssuer -ne $false) {
            throw "GetNameInfo expected SimpleName and forIssuer=`$false, got nameType='$nameType' forIssuer='$forIssuer'."
        }
        [string]$this.SimpleNameValue
    }
    return $cert
}

Assert-True (Test-BthPS3IsAllowlistedPublisher -Certificate (New-TestPublisherCertificate `
            -SimpleName 'Nefarius Software Solutions e.U.' `
            -Subject 'CN=Nefarius Software Solutions e.U., O=Nefarius Software Solutions e.U.')) 'allowlists publisher by simple name'
Assert-True (-not (Test-BthPS3IsAllowlistedPublisher -Certificate (New-TestPublisherCertificate `
                -SimpleName 'Some Other Signer' `
                -Subject 'CN=Some Other Signer'))) 'rejects signer that is not allowlisted'
Assert-True (-not (Test-BthPS3IsAllowlistedPublisher -Certificate (New-TestPublisherCertificate `
                -SimpleName 'Evil Corp' `
                -Subject 'CN=Evil Corp, OU=Nefarius Software Solutions e.U.'))) 'rejects subject substring that is not the simple name'
Assert-Throws {
    Assert-BthPS3AllowlistedPublisher `
        -Certificate (New-TestPublisherCertificate -SimpleName 'Some Other Signer' -Subject 'CN=Some Other Signer') `
        -Path 'setup.msi'
} 'unsigned-identity MSI signer rejected'

$publisherCert = New-TestPublisherCertificate `
    -SimpleName 'Nefarius Software Solutions e.U.' `
    -Subject 'CN=Nefarius Software Solutions e.U., O=Nefarius Software Solutions e.U.'
$wixCert = New-TestPublisherCertificate `
    -SimpleName 'WiX Toolset (.NET Foundation)' `
    -Subject 'CN=WiX Toolset (.NET Foundation), O=WiX Toolset (.NET Foundation)'
$unknownCert = New-TestPublisherCertificate `
    -SimpleName 'Some Other Signer' `
    -Subject 'CN=Some Other Signer'

Assert-True (Test-BthPS3IsAllowlistedWixExtensionSigner -Certificate $wixCert) 'allowlists WiX Toolset signer by simple name'
Assert-True (-not (Test-BthPS3IsAllowlistedWixExtensionSigner -Certificate $publisherCert)) 'publisher is not treated as the WiX extension signer'
Assert-True (-not (Test-BthPS3IsAllowlistedWixExtensionSigner -Certificate (New-TestPublisherCertificate `
                -SimpleName 'Evil Corp' `
                -Subject 'CN=Evil Corp, OU=WiX Toolset (.NET Foundation)'))) 'rejects WiX subject substring that is not the simple name'

Assert-BthPS3MsiEmbeddedStreamSigner -TableName 'MsiEmbeddedUI' -StreamName 'WixSharp_EmbeddedUI_Asm' `
    -Certificate $publisherCert -HasSfxCaCabinet
Write-Output 'PASS MsiEmbeddedUI with publisher signer and cabinet is accepted'
Assert-Throws {
    Assert-BthPS3MsiEmbeddedStreamSigner -TableName 'MsiEmbeddedUI' -StreamName 'WixSharp_EmbeddedUI_Asm' `
        -Certificate $wixCert -HasSfxCaCabinet
} 'MsiEmbeddedUI rejects WiX Toolset signer'
Assert-Throws {
    Assert-BthPS3MsiEmbeddedStreamSigner -TableName 'MsiEmbeddedUI' -StreamName 'WixSharp_EmbeddedUI_Asm' `
        -Certificate $unknownCert -HasSfxCaCabinet
} 'MsiEmbeddedUI rejects unknown signer'
Assert-Throws {
    Assert-BthPS3MsiEmbeddedStreamSigner -TableName 'MsiEmbeddedUI' -StreamName 'WixSharp_EmbeddedUI_Asm' `
        -Certificate $publisherCert
} 'MsiEmbeddedUI without an SfxCA cabinet is rejected'

Assert-BthPS3MsiEmbeddedStreamSigner -TableName 'Binary' -StreamName 'InstallDrivers_File' `
    -Certificate $publisherCert -HasSfxCaCabinet
Write-Output 'PASS Binary SfxCA stream with publisher signer is accepted'
Assert-Throws {
    Assert-BthPS3MsiEmbeddedStreamSigner -TableName 'Binary' -StreamName 'InstallDrivers_File' `
        -Certificate $wixCert -HasSfxCaCabinet
} 'Binary SfxCA stream rejects WiX Toolset signer'

Assert-BthPS3MsiEmbeddedStreamSigner -TableName 'Binary' -StreamName 'WixUiCa_X64' -Certificate $wixCert
Write-Output 'PASS WixUiCa_X64 with WiX Toolset signer is accepted'
Assert-BthPS3MsiEmbeddedStreamSigner -TableName 'Binary' -StreamName 'WixUiCa_X64' -Certificate $publisherCert
Write-Output 'PASS WixUiCa_X64 with publisher signer is accepted'
Assert-Throws {
    Assert-BthPS3MsiEmbeddedStreamSigner -TableName 'Binary' -StreamName 'WixUiCa_X64' -Certificate $unknownCert
} 'WixUiCa_X64 rejects unknown signer'
Assert-Throws {
    Assert-BthPS3MsiEmbeddedStreamSigner -TableName 'Binary' -StreamName 'Custom.dll' -Certificate $wixCert
} 'non-WixUiCa Binary stream rejects WiX Toolset signer'

$summary = Format-BthPS3SignedFilesSummary -Entries @(
    [pscustomobject]@{
        Category = 'Staged drivers & payload'
        File     = 'drivers/BthPS3/x64/BthPS3.sys'
        Action   = 'existing'
        Signer   = 'Nefarius Software Solutions e.U.'
        Sha256   = ''
    }
    [pscustomobject]@{
        Category = 'Installer assemblies'
        File     = 'Nefarius.BthPS3.Shared.dll'
        Action   = 'signed'
        Signer   = 'Nefarius Software Solutions e.U.'
        Sha256   = ''
    }
    [pscustomobject]@{
        Category = 'Installer assemblies'
        File     = 'System.Memory.dll'
        Action   = 'existing'
        Signer   = '.NET'
        Sha256   = ''
    }
    [pscustomobject]@{
        Category = 'Embedded MSI PE streams & SfxCA cabinet contents'
        File     = 'Binary/WixUiCa_X64'
        Action   = 'existing'
        Signer   = 'WiX Toolset (.NET Foundation)'
        Sha256   = ''
    }
    [pscustomobject]@{
        Category = 'Final MSI'
        File     = 'Nefarius_BthPS3_Drivers_x64_arm64_v3.2.1.msi'
        Action   = 'signed'
        Signer   = 'Nefarius Software Solutions e.U.'
        Sha256   = 'abc123'
    }
)
Assert-True ($summary.Contains('# Signed files')) 'summary includes the signed-files heading'
Assert-True ($summary.Contains('## Staged drivers & payload (1)')) 'summary includes staged payload section'
Assert-True ($summary.Contains('## Installer assemblies (2)')) 'summary includes installer assemblies section'
Assert-True ($summary.Contains('## Embedded MSI PE streams & SfxCA cabinet contents (1)')) 'summary includes embedded MSI section'
Assert-True ($summary.Contains('## Final MSI (1)')) 'summary includes final MSI section'
Assert-True ($summary.Contains('Nefarius.BthPS3.Shared.dll')) 'summary lists a freshly signed installer assembly'
Assert-True ($summary.Contains('| signed |')) 'summary marks freshly signed files'
Assert-True ($summary.Contains('| existing |')) 'summary marks already signed files'
Assert-True ($summary.Contains('WiX Toolset (.NET Foundation)')) 'summary includes the WiX Toolset signer'
Assert-True ($summary.Contains('abc123')) 'summary includes the final MSI SHA-256'

$identity = ConvertTo-BthPS3SetupReleaseIdentity -DriverTag 'v2.12.0'
Assert-Equal $identity.DriverTag 'v2.12.0' 'identity tag'
Assert-Equal $identity.SetupVersion '2.12.0' 'identity setup version'
Assert-Equal $identity.SetupTagBase 'setup-v2.12.0' 'identity setup tag base'

$fromRef = ConvertTo-BthPS3SetupReleaseIdentity -DriverTag 'refs/tags/v2.12.0'
Assert-Equal $fromRef.SetupVersion '2.12.0' 'identity strips refs/tags prefix'

Assert-Throws { ConvertTo-BthPS3SetupReleaseIdentity -DriverTag '2.12.0' } 'bare version rejected'
Assert-Throws { ConvertTo-BthPS3SetupReleaseIdentity -DriverTag 'setup-v2.12.0' } 'setup tag rejected as driver tag'
Assert-Throws { ConvertTo-BthPS3SetupReleaseIdentity -DriverTag 'v2.12.0.1' } 'four-part tag rejected'
Assert-Throws { ConvertTo-BthPS3SetupReleaseIdentity -DriverTag 'v2.12.0-pre1' } 'prerelease tag rejected'
Assert-Throws { ConvertTo-BthPS3SetupReleaseIdentity -DriverTag 'v2.12.0-r1' } 'revision suffix rejected as driver tag'

Assert-Equal (Get-BthPS3NextSetupReleaseTag -SetupVersion '2.12.0' -ExistingTags @()) 'setup-v2.12.0' 'first setup tag'
Assert-Equal (Get-BthPS3NextSetupReleaseTag -SetupVersion '2.12.0' -ExistingTags @('setup-v2.12.0')) 'setup-v2.12.0-r1' 'first re-spin'
Assert-Equal (Get-BthPS3NextSetupReleaseTag -SetupVersion '2.12.0' -ExistingTags @('setup-v2.12.0', 'setup-v2.12.0-r1')) 'setup-v2.12.0-r2' 'second re-spin'
Assert-Equal (Get-BthPS3NextSetupReleaseTag -SetupVersion '2.12.0' -ExistingTags @('setup-v2.12.0', 'setup-v2.12.0-r2')) 'setup-v2.12.0-r1' 'fills revision gap'
Assert-Equal (Get-BthPS3NextSetupReleaseTag -SetupVersion '2.12.0' -ExistingTags @('setup-v2.12.1', 'v2.12.0', 'setup-v2.12.0-beta')) 'setup-v2.12.0' 'unrelated tags ignored'
Assert-Equal (Get-BthPS3NextSetupReleaseTag -SetupVersion '2.12.0' -ExistingTags @('refs/tags/setup-v2.12.0')) 'setup-v2.12.0-r1' 'refs/tags prefix occupies base tag'
Assert-Throws { Get-BthPS3NextSetupReleaseTag -SetupVersion '2.12' -ExistingTags @() } 'short setup version rejected'

$metadata = [pscustomobject]@{
    tag           = 'v2.12.0'
    setupVersion  = '2.12.0'
    driverVersion = '2.12.0.2012'
    commit        = '0123456789abcdef0123456789abcdef01234567'
}
Assert-BthPS3ReleaseMetadataMatchesTag -Metadata $metadata -DriverTag 'v2.12.0'
Write-Output 'PASS metadata matches driver tag'

$badTag = [pscustomobject]@{
    tag           = 'v2.11.0'
    setupVersion  = '2.11.0'
    driverVersion = '2.11.0.2012'
    commit        = $metadata.commit
}
Assert-Throws { Assert-BthPS3ReleaseMetadataMatchesTag -Metadata $badTag -DriverTag 'v2.12.0' } 'metadata tag mismatch'

$badDriver = [pscustomobject]@{
    tag           = 'v2.12.0'
    setupVersion  = '2.12.0'
    driverVersion = '2.11.0.2012'
    commit        = $metadata.commit
}
Assert-Throws { Assert-BthPS3ReleaseMetadataMatchesTag -Metadata $badDriver -DriverTag 'v2.12.0' } 'metadata driver version mismatch'

$badCommit = [pscustomobject]@{
    tag           = 'v2.12.0'
    setupVersion  = '2.12.0'
    driverVersion = '2.12.0.2012'
    commit        = 'abc'
}
Assert-Throws { Assert-BthPS3ReleaseMetadataMatchesTag -Metadata $badCommit -DriverTag 'v2.12.0' } 'short commit rejected'

Assert-Equal (Get-BthPS3SetupMsiFileName -SetupVersion '2.12.0') 'Nefarius_BthPS3_Drivers_x64_arm64_v2.12.0.msi' 'msi file name'

Assert-Equal (ConvertTo-BthPS3SetupVersionFromTag -Tag 'setup-v2.17.0') ([version]'2.17.0') 'parses plain setup tag'
Assert-Equal (ConvertTo-BthPS3SetupVersionFromTag -Tag 'setup-v2.12.0-r3') ([version]'2.12.0') 'parses re-spin tag, drops -rN'
Assert-Equal (ConvertTo-BthPS3SetupVersionFromTag -Tag 'setup-v2.10.371.0') ([version]'2.10.371') 'parses legacy 4-component tag as ProductVersion'
Assert-Equal (ConvertTo-BthPS3SetupVersionFromTag -Tag 'refs/tags/setup-v2.17.0') ([version]'2.17.0') 'strips refs/tags prefix'
Assert-Equal (ConvertTo-BthPS3SetupVersionFromTag -Tag 'v2.17.0') $null 'ignores non-setup tags'
Assert-Equal (ConvertTo-BthPS3SetupVersionFromTag -Tag 'setup-v2.17.0-beta') $null 'ignores non-numeric suffix'

Assert-Equal (Get-BthPS3HighestSetupVersion -Tags @()) $null 'highest version of empty set is null'
Assert-Equal (Get-BthPS3HighestSetupVersion -Tags @('setup-v2.12.0', 'setup-v2.17.0', 'setup-v2.9.336')) ([version]'2.17.0') 'highest version picks max'
Assert-Equal (Get-BthPS3HighestSetupVersion -Tags @('setup-v2.10.371.0', 'setup-v2.10.371', 'not-a-tag')) ([version]'2.10.371') 'highest version ignores unrelated tags'
$legacyHighest = Get-BthPS3HighestSetupVersion -Tags @('setup-v2.10.371.0')
Assert-Equal $legacyHighest ([version]'2.10.371') 'legacy four-component tag normalizes to ProductVersion'
Assert-BthPS3SetupVersionNotRegressed -SetupVersion '2.10.371' -HighestPublishedVersion $legacyHighest
Write-Output 'PASS regression guard treats setup-v2.10.371.0 as ProductVersion 2.10.371'

Assert-BthPS3SetupVersionNotRegressed -SetupVersion '2.17.0' -HighestPublishedVersion $null
Write-Output 'PASS regression guard allows first-ever setup version'
Assert-BthPS3SetupVersionNotRegressed -SetupVersion '2.18.0' -HighestPublishedVersion ([version]'2.17.0')
Write-Output 'PASS regression guard allows newer version'
Assert-BthPS3SetupVersionNotRegressed -SetupVersion '2.17.0' -HighestPublishedVersion ([version]'2.17.0')
Write-Output 'PASS regression guard allows re-spin of the current highest version'
Assert-Throws { Assert-BthPS3SetupVersionNotRegressed -SetupVersion '2.13.0' -HighestPublishedVersion ([version]'2.17.0') } 'regression guard rejects older version'
Assert-Throws { Assert-BthPS3SetupVersionNotRegressed -SetupVersion '2.12' -HighestPublishedVersion $null } 'regression guard rejects malformed setup version'

$provenance = New-BthPS3SetupProvenance `
    -DriverTag 'v2.12.0' `
    -SetupVersion '2.12.0' `
    -SetupTag 'setup-v2.12.0-r1' `
    -DriverVersion '2.12.0.2012' `
    -DriverCommit $metadata.commit `
    -SetupCommit 'fedcba9876543210fedcba9876543210fedcba98' `
    -BuildRunId 11 `
    -DriversRunId 22 `
    -Repository 'nefarius/BthPS3' `
    -MsiName 'Nefarius_BthPS3_Drivers_x64_arm64_v2.12.0.msi' `
    -MsiSha256 ('a' * 64)
Assert-Equal $provenance.setupTag 'setup-v2.12.0-r1' 'provenance setup tag'
Assert-Equal $provenance.files.msi.sha256 ('a' * 64) 'provenance msi hash'
try {
    New-BthPS3SetupProvenance `
        -DriverTag 'v2.12.0' `
        -SetupVersion '2.12.0' `
        -SetupTag 'setup-v2.12.1' `
        -DriverVersion '2.12.0.2012' `
        -DriverCommit $metadata.commit `
        -SetupCommit $metadata.commit `
        -BuildRunId 11 `
        -DriversRunId 22 `
        -Repository 'nefarius/BthPS3' `
        -MsiName 'Nefarius_BthPS3_Drivers_x64_arm64_v2.12.0.msi' `
        -MsiSha256 ('a' * 64)
    throw 'FAIL provenance rejects foreign setup tag: expected an exception'
}
catch {
    if ($_.Exception.Message -eq 'FAIL provenance rejects foreign setup tag: expected an exception') {
        throw
    }
    if ($_.Exception.Message -cne "Setup tag 'setup-v2.12.1' is not setup-v2.12.0 or a -rN re-spin.") {
        throw "FAIL provenance interpolates SetupTagBase: $($_.Exception.Message)"
    }
    Write-Output 'PASS provenance rejects foreign setup tag'
    Write-Output 'PASS provenance interpolates SetupTagBase'
}

$tempRoot = Join-Path ([IO.Path]::GetTempPath()) ("bthps3-setup-tests-" + [guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Force -Path $tempRoot | Out-Null
try {
    $jsonPath = Join-Path $tempRoot 'setup-metadata.json'
    Write-BthPS3Utf8NoBomJson -Object $provenance -Path $jsonPath
    $bytes = [IO.File]::ReadAllBytes($jsonPath)
    Assert-True ($bytes.Length -gt 0 -and $bytes[0] -ne 0xEF) 'provenance json has no BOM'
    $roundTrip = Get-Content -LiteralPath $jsonPath -Raw | ConvertFrom-Json
    Assert-Equal $roundTrip.setupTag 'setup-v2.12.0-r1' 'provenance json round trip'

    $drivers = New-TestDriverPackage (Join-Path $tempRoot 'drivers-src')
    $tools = Join-Path $tempRoot 'tools-src\bin'
    New-Item -ItemType Directory -Force -Path $tools | Out-Null
    Set-Content -LiteralPath (Join-Path $tools 'BthPS3CfgUI.exe') -Value 'ui' -Encoding utf8
    $setup = Join-Path $tempRoot 'Setup'
    Copy-BthPS3SetupPayload -DriversSource $drivers -ToolsSource (Join-Path $tempRoot 'tools-src') -SetupRoot $setup
    Assert-BthPS3SetupPayload -SetupRoot $setup
    Write-Output 'PASS staged payload layout'

    Remove-Item -LiteralPath (Join-Path $setup 'drivers\BthPS3\x64\BthPS3.sys') -Force
    Assert-Throws { Assert-BthPS3SetupPayload -SetupRoot $setup } 'incomplete payload rejected'

    $nested = Join-Path $tempRoot 'nested\bthps3-microsoft-drivers'
    New-TestDriverPackage $nested | Out-Null
    $flatTools = Join-Path $tempRoot 'flat-tools'
    New-Item -ItemType Directory -Force -Path $flatTools | Out-Null
    Set-Content -LiteralPath (Join-Path $flatTools 'BthPS3CfgUI.exe') -Value 'ui' -Encoding utf8
    $setup2 = Join-Path $tempRoot 'Setup2'
    Copy-BthPS3SetupPayload -DriversSource (Split-Path -Parent $nested) -ToolsSource $flatTools -SetupRoot $setup2
    Assert-BthPS3SetupPayload -SetupRoot $setup2
    Write-Output 'PASS nested drivers and flat tools'

    $emptyTools = Join-Path $tempRoot 'empty-tools'
    New-Item -ItemType Directory -Force -Path $emptyTools | Out-Null
    Assert-Throws {
        Copy-BthPS3SetupPayload -DriversSource $drivers -ToolsSource $emptyTools -SetupRoot (Join-Path $tempRoot 'Setup3')
    } 'missing tools rejected'

    $requiredCa = Get-BthPS3RequiredCustomActionAssemblies
    Assert-True ($requiredCa -contains 'CliWrap.dll') 'required CA assemblies include CliWrap.dll'
    Assert-True ($requiredCa -contains 'Nefarius.Utilities.DeviceManagement.dll') 'required CA assemblies include DeviceManagement'
    Assert-True ($requiredCa -contains 'System.Numerics.Vectors.dll') 'required CA assemblies include System.Numerics.Vectors'

    $complete = @($requiredCa + 'BthPS3Installer.dll' + 'CustomActions.config')
    Assert-BthPS3CustomActionPackageFiles -PackageFiles $complete
    Write-Output 'PASS complete custom-action file list accepted'

    $extensionless = @($requiredCa | ForEach-Object {
            if ($_ -eq 'CliWrap.dll') { 'CliWrap' } else { $_ }
        })
    Assert-BthPS3CustomActionPackageFiles -PackageFiles $extensionless
    Write-Output 'PASS extensionless CliWrap name accepted'

    Assert-Throws {
        Assert-BthPS3CustomActionPackageFiles -PackageFiles @('BthPS3Installer.dll', 'CustomActions.config')
    } 'custom-action list missing CliWrap rejected'

    Assert-Throws {
        Assert-BthPS3CustomActionPackageFiles -PackageFiles $complete -ExpectedAssemblies @('Totally.New.Dependency.dll')
    } 'transitive dependency from build manifest enforced'

    $manifestPath = Join-Path $tempRoot 'ca-support-assemblies.txt'
    Set-Content -LiteralPath $manifestPath -Value @('CliWrap.dll', '', '  System.Numerics.Vectors.dll  ') -Encoding utf8
    $manifestNames = Get-BthPS3CustomActionManifestAssemblies -ManifestPath $manifestPath
    Assert-Equal $manifestNames.Count 2 'manifest skips blank lines'
    Assert-True ($manifestNames -contains 'System.Numerics.Vectors.dll') 'manifest entries are trimmed'

    Assert-Throws {
        Get-BthPS3CustomActionManifestAssemblies -ManifestPath (Join-Path $tempRoot 'absent-manifest.txt')
    } 'missing custom-action manifest rejected'

    $emptyManifest = Join-Path $tempRoot 'empty-manifest.txt'
    Set-Content -LiteralPath $emptyManifest -Value '' -Encoding utf8
    Assert-Throws {
        Get-BthPS3CustomActionManifestAssemblies -ManifestPath $emptyManifest
    } 'empty custom-action manifest rejected'

    $cabSource = Join-Path $tempRoot 'cab-src'
    $cabOut = Join-Path $tempRoot 'cab-out'
    New-Item -ItemType Directory -Force -Path @($cabSource, $cabOut) | Out-Null
    Set-Content -LiteralPath (Join-Path $cabSource 'CliWrap.dll') -Value 'cliwrap' -Encoding utf8
    Set-Content -LiteralPath (Join-Path $cabSource 'Nefarius.BthPS3.Shared.dll') -Value 'shared' -Encoding utf8
    $ddf = Join-Path $tempRoot 'package.ddf'
    @(
        '.OPTION EXPLICIT'
        ".Set CabinetNameTemplate=package.cab"
        ".Set DiskDirectoryTemplate=$cabOut"
        '.Set Cabinet=ON'
        '.Set Compress=ON'
        ('"{0}"' -f (Join-Path $cabSource 'CliWrap.dll'))
        ('"{0}"' -f (Join-Path $cabSource 'Nefarius.BthPS3.Shared.dll'))
    ) | Set-Content -LiteralPath $ddf -Encoding ascii
    $makecab = Join-Path $env:WINDIR 'System32\makecab.exe'
    $null = & $makecab /F $ddf
    $cab = Join-Path $cabOut 'package.cab'
    Assert-True (Test-Path -LiteralPath $cab -PathType Leaf) 'test cabinet created'

    $sfx = Join-Path $tempRoot 'InstallDrivers_File.bin'
    $stub = [Text.Encoding]::ASCII.GetBytes('SfxCA-stub')
    $cabBytes = [IO.File]::ReadAllBytes($cab)
    $payload = New-Object byte[] ($stub.Length + $cabBytes.Length)
    [Array]::Copy($stub, 0, $payload, 0, $stub.Length)
    [Array]::Copy($cabBytes, 0, $payload, $stub.Length, $cabBytes.Length)
    [IO.File]::WriteAllBytes($sfx, $payload)

    $names = Get-BthPS3SfxCaCabinetFileNames -Path $sfx
    Assert-True ($names -contains 'CliWrap.dll') 'SfxCA cabinet lister finds CliWrap.dll'
    Assert-True ($names -contains 'Nefarius.BthPS3.Shared.dll') 'SfxCA cabinet lister finds Shared.dll'

    Assert-Throws {
        Get-BthPS3SfxCaCabinetFileNames -Path (Join-Path $tempRoot 'missing.bin')
    } 'missing SfxCA payload rejected'
    $emptyPayload = Join-Path $tempRoot 'empty.bin'
    [IO.File]::WriteAllBytes($emptyPayload, [Text.Encoding]::ASCII.GetBytes('not-a-cabinet'))
    Assert-Throws { Get-BthPS3SfxCaCabinetFileNames -Path $emptyPayload } 'payload without cabinet rejected'

    $lfsRoot = Join-Path $tempRoot 'lfs-repo'
    $payloadRelative = @('BthPS3Installer\nefcon\x64\nefconc.exe', 'BthPS3Installer\nefarius_BthPS3_Updater.exe')
    foreach ($relative in $payloadRelative) {
        $path = Join-Path $lfsRoot $relative
        New-Item -ItemType Directory -Force -Path (Split-Path -Parent $path) | Out-Null
        [IO.File]::WriteAllBytes($path, (New-Object byte[] 4096))
    }
    Assert-BthPS3NoGitLfsPointers -RepositoryRoot $lfsRoot -RelativePaths $payloadRelative
    Write-Output 'PASS materialized payload binaries accepted'

    $pointerText = @(
        'version https://git-lfs.github.com/spec/v1'
        'oid sha256:b65013f08bef9d0ddcdeef7501fc6be346478b7b29b7730de97c496408ddf9b4'
        'size 1054688'
    ) -join "`n"
    [IO.File]::WriteAllText((Join-Path $lfsRoot $payloadRelative[0]), $pointerText)
    Assert-True (Test-BthPS3IsGitLfsPointer -Path (Join-Path $lfsRoot $payloadRelative[0])) 'pointer stub detected'
    Assert-Throws {
        Assert-BthPS3NoGitLfsPointers -RepositoryRoot $lfsRoot -RelativePaths $payloadRelative
    } 'Git LFS pointer payload rejected'
    Assert-Throws {
        Assert-BthPS3NoGitLfsPointers -RepositoryRoot $lfsRoot -RelativePaths @('BthPS3Installer\does-not-exist.exe')
    } 'missing payload file rejected'

    Assert-BthPS3MsiBinariesVersioned -PayloadFiles @(
        [pscustomobject]@{ FileName = 'nefconc.exe'; FileSize = 1054688; Version = '1.20.0.0' }
        [pscustomobject]@{ FileName = 'BthPS3.sys'; FileSize = 67712; Version = '3.0.0.2082' }
        [pscustomobject]@{ FileName = 'LICENSE'; FileSize = 1574; Version = '' }
        [pscustomobject]@{ FileName = 'BthPS3.man'; FileSize = 12453; Version = '' }
    )
    Write-Output 'PASS versioned MSI binaries accepted, unversioned data files ignored'

    Assert-Throws {
        Assert-BthPS3MsiBinariesVersioned -PayloadFiles @(
            [pscustomobject]@{ FileName = 'nefconc.exe'; FileSize = 132; Version = '' }
        )
    } 'unversioned MSI executable rejected'

    $mzOnly = [byte[]](0x4D, 0x5A, 0x90, 0x00)
    $peImage = New-Object byte[] 68
    $peImage[0] = 0x4D
    $peImage[1] = 0x5A
    [BitConverter]::GetBytes([int]64).CopyTo($peImage, 0x3C)
    $peImage[64] = 0x50
    $peImage[65] = 0x45
    $peFile = Join-Path $tempRoot 'extensionless-image'
    $textFile = Join-Path $tempRoot 'banner.bmp'
    $mzFile = Join-Path $tempRoot 'mz-only.dll'
    [IO.File]::WriteAllBytes($peFile, $peImage)
    [IO.File]::WriteAllBytes($mzFile, $mzOnly)
    [IO.File]::WriteAllBytes($textFile, [Text.Encoding]::ASCII.GetBytes('BM'))
    Assert-True (Test-BthPS3IsPeImage -Path $peFile) 'PE signature is a PE image'
    Assert-True (-not (Test-BthPS3IsPeImage -Path $mzFile)) 'MZ header alone is not a PE image'
    Assert-True (-not (Test-BthPS3IsPeImage -Path $textFile)) 'bitmap is not a PE image'
    Assert-True (-not (Test-BthPS3AuthenticodeExtension -Path $peFile)) 'extensionless image needs an Authenticode probe copy'
    Assert-Throws { Assert-BthPS3SfxCaContentsSigned -Path $peFile -RequireCabinet } 'SfxCA package without a cabinet is rejected when required'

    $cabBytes = [IO.File]::ReadAllBytes($cab)
    $withTrailer = New-Object byte[] ($cabBytes.Length + 48)
    [Array]::Copy($cabBytes, 0, $withTrailer, 0, $cabBytes.Length)
    $trailerRange = Find-BthPS3CabinetRange -Bytes $withTrailer
    Assert-Equal $trailerRange.Offset 0 'cabinet range stays at the start when a signature trailer follows'
    Assert-Equal $trailerRange.Length $cabBytes.Length 'cabinet range ignores trailing signature bytes'

    $signedSource = Join-Path (Split-Path -Parent $here) 'BthPS3Installer\nefcon\x64\nefconc.exe'
    if (Test-BthPS3IsGitLfsPointer -Path $signedSource) {
        Write-Output 'SKIP authenticode scanner requires materialized nefconc.exe'
    }
    else {
        $signDir = Join-Path $tempRoot 'sign-scan'
        New-Item -ItemType Directory -Force -Path $signDir | Out-Null
        Copy-Item -LiteralPath $signedSource -Destination (Join-Path $signDir 'AlreadySigned.exe')
        $unsignedPe = Join-Path $signDir 'Unsigned.dll'
        Copy-Item -LiteralPath $signedSource -Destination $unsignedPe
        $unsignedBytes = [IO.File]::ReadAllBytes($unsignedPe)
        $lfanew = [BitConverter]::ToInt32($unsignedBytes, 0x3C)
        $magic = [BitConverter]::ToUInt16($unsignedBytes, $lfanew + 24)
        $certDir = if ($magic -eq 0x20B) { $lfanew + 24 + 112 + 32 } else { $lfanew + 24 + 96 + 32 }
        [Array]::Clear($unsignedBytes, $certDir, 8)
        [IO.File]::WriteAllBytes($unsignedPe, $unsignedBytes)
        Set-Content -LiteralPath (Join-Path $signDir 'NotAPe.dll') -Value 'not a pe' -Encoding ascii
        Set-Content -LiteralPath (Join-Path $signDir 'notes.txt') -Value 'ignore' -Encoding ascii
        $unsigned = @(Get-BthPS3UnsignedPeFiles -Directory $signDir)
        Assert-Equal $unsigned.Count 1 'signed PE is skipped and non-PE files are ignored'
        Assert-True ($unsigned[0].EndsWith('Unsigned.dll')) 'unsigned dll is returned'
        $broken = Join-Path $signDir 'Broken.exe'
        Copy-Item -LiteralPath $signedSource -Destination $broken
        $brokenBytes = [IO.File]::ReadAllBytes($broken)
        $brokenBytes[0x200] = $brokenBytes[0x200] -bxor 0xFF
        [IO.File]::WriteAllBytes($broken, $brokenBytes)
        Assert-Throws { Get-BthPS3UnsignedPeFiles -Directory $signDir } 'broken Authenticode status is rejected'
    }

    $wxsDir = Join-Path $tempRoot 'wxs'
    New-Item -ItemType Directory -Force -Path $wxsDir | Out-Null
    $uiDll = Join-Path $wxsDir 'WixSharp.UI.CA.dll'
    $caDll = Join-Path $wxsDir 'InstallDrivers.CA.dll'
    $banner = Join-Path $wxsDir 'banner.bmp'
    [IO.File]::WriteAllBytes($uiDll, $peImage)
    [IO.File]::WriteAllBytes($caDll, $peImage)
    [IO.File]::WriteAllBytes($banner, [Text.Encoding]::ASCII.GetBytes('BM'))
    $wxs = Join-Path $wxsDir 'setup.wxs'
    @'
<Wix xmlns="http://wixtoolset.org/schemas/v4/wxs">
  <Package>
    <UI>
      <EmbeddedUI Id="WixSharp_EmbeddedUI_Asm" SourceFile="WixSharp.UI.CA.dll" />
    </UI>
    <Binary Id="Banner" SourceFile="banner.bmp" />
    <Binary Id="InstallDrivers" SourceFile="InstallDrivers.CA.dll" />
  </Package>
</Wix>
'@ | Set-Content -LiteralPath $wxs -Encoding utf8
    $embedded = @(Get-BthPS3WxsEmbeddedPeFiles -WxsPath $wxs)
    Assert-Equal $embedded.Count 2 'wxs parser returns EmbeddedUI and Binary PE images'
    Assert-True ($embedded -contains $uiDll) 'wxs parser keeps the embedded UI dll'
    Assert-True ($embedded -contains $caDll) 'wxs parser keeps the custom-action dll'
    Assert-True ($embedded -notcontains $banner) 'wxs parser ignores a non-PE binary'

    $missingUi = Join-Path $wxsDir 'missing-ui.wxs'
    @'
<Wix xmlns="http://wixtoolset.org/schemas/v4/wxs">
  <Package>
    <Binary Id="InstallDrivers" SourceFile="InstallDrivers.CA.dll" />
  </Package>
</Wix>
'@ | Set-Content -LiteralPath $missingUi -Encoding utf8
    $missingUiError = ''
    try {
        Get-BthPS3WxsEmbeddedPeFiles -WxsPath $missingUi
    }
    catch {
        $missingUiError = $_.Exception.Message
    }
    Assert-True ($missingUiError.Contains('no EmbeddedUI PE image')) 'wxs without an EmbeddedUI PE is rejected'
}
finally {
    if (Test-Path -LiteralPath $tempRoot) {
        Remove-Item -LiteralPath $tempRoot -Recurse -Force
    }
}

Write-Output 'SetupRelease tests passed'
