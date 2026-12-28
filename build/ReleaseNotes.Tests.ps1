#Requires -Version 7.0
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$here = Split-Path -Parent $MyInvocation.MyCommand.Path
. (Join-Path $here 'ReleaseNotes.ps1')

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

$identity = ConvertTo-BthPS3SetupReleaseTagIdentity -Tag 'setup-v3.2.0'
Assert-Equal $identity.Tag 'setup-v3.2.0' 'parses setup tag'
Assert-Equal $identity.Version ([version]'3.2.0') 'parses setup version'
Assert-Equal $identity.Revision 0 'base tag is revision 0'

$respin = ConvertTo-BthPS3SetupReleaseTagIdentity -Tag 'refs/tags/setup-v3.0.0-r6'
Assert-Equal $respin.Tag 'setup-v3.0.0-r6' 'strips refs/tags from respin'
Assert-Equal $respin.Revision 6 'parses respin revision'
Assert-Equal (ConvertTo-BthPS3SetupReleaseTagIdentity -Tag 'v3.2.0') $null 'ignores driver tags'
Assert-Equal (ConvertTo-BthPS3SetupReleaseTagIdentity -Tag 'setup-v3.2.0-beta') $null 'ignores non-numeric suffix'

$tags = @(
    'v3.2.0'
    'setup-v2.17.0'
    'setup-v3.0.0'
    'setup-v3.0.0-r6'
    'setup-v3.2.0'
    'not-a-tag'
)
Assert-Equal (Get-BthPS3PreviousSetupReleaseTag -CurrentTag 'setup-v3.2.0' -Tags $tags) 'setup-v3.0.0-r6' 'previous tag is last setup release'
Assert-Equal (Get-BthPS3PreviousSetupReleaseTag -CurrentTag 'setup-v3.0.0-r6' -Tags $tags) 'setup-v3.0.0' 'respin compares to previous respin or base'
Assert-Equal (Get-BthPS3PreviousSetupReleaseTag -CurrentTag 'setup-v3.0.0-r1' -Tags @('setup-v3.0.0', 'setup-v3.0.0-r1')) 'setup-v3.0.0' 'first respin uses base tag'
Assert-Equal (Get-BthPS3PreviousSetupReleaseTag -CurrentTag 'setup-v2.0.0' -Tags @('setup-v2.0.0')) $null 'first setup tag has no previous'
Assert-Equal (Get-BthPS3PreviousSetupReleaseTag -CurrentTag 'setup-v3.1.0' -Tags @('setup-v3.0.0-r2', 'setup-v3.2.0')) 'setup-v3.0.0-r2' 'skips newer setup tags'
Assert-Throws { Get-BthPS3PreviousSetupReleaseTag -CurrentTag 'v3.2.0' -Tags $tags } 'driver tag rejected as current'

$template = @"
# v{{SetupVersion}} changelog

## ✨ Highlights

{{HIGHLIGHTS}}

{{WHATS_CHANGED}}
"@
$rendered = Format-BthPS3ReleaseNotes `
    -Template $template `
    -SetupVersion '3.2.0' `
    -Highlights "- One change" `
    -WhatsChanged "## What's Changed`n* Title by @user in https://github.com/nefarius/BthPS3/pull/1"
Assert-True ($rendered -match '# v3.2.0 changelog') 'renders version'
Assert-True ($rendered -match '- One change') 'renders highlights'
Assert-True ($rendered -match "What's Changed") 'renders generated notes'
Assert-Throws { Format-BthPS3ReleaseNotes -Template $template -SetupVersion '3.2' -Highlights 'x' -WhatsChanged 'y' } 'short version rejected'

$generated = @"
## What's Changed
* Wrap the install-method description by @nefarius in https://github.com/nefarius/BthPS3/pull/175
* diag: add structured PSM events by @nefarius in https://github.com/nefarius/BthPS3/pull/177

**Full Changelog**: https://github.com/nefarius/BthPS3/compare/setup-v3.0.0-r6...setup-v3.2.0
"@
Assert-True (Test-BthPS3GeneratedNotesHavePullRequests -GeneratedNotes $generated) 'detects PR lines'
Assert-True (-not (Test-BthPS3GeneratedNotesHavePullRequests -GeneratedNotes "## What's Changed`n")) 'empty generated notes have no PRs'
Assert-Equal (Get-BthPS3FallbackHighlights -SetupVersion '3.2.0' -PreviousSetupTag 'setup-v3.0.0-r6') '- 📦 **Packaging refresh** of v3.2.0 with no additional pull requests since `setup-v3.0.0-r6`.' 'fallback mentions previous tag'
Assert-Equal (Get-BthPS3FallbackHighlights -SetupVersion '3.2.0' -PreviousSetupTag '') '- 📦 **First packaged release** of v3.2.0.' 'first-release fallback uses prefix emoji'

$prompt = New-BthPS3CopilotHighlightsPrompt -SetupVersion '3.2.0' -GeneratedNotes $generated
Assert-True ($prompt -match 'MUST start with') 'prompt requires a prefix emoji on every bullet'
Assert-True ($prompt -match 'Unicode prefix emoji') 'prompt names Unicode prefix emoji'
Assert-True ($prompt -match ':shortcode:') 'prompt forbids shortcode emoji text'
Assert-True ($prompt -notmatch '(?i)emoji on bullets is optional') 'prompt no longer treats bullet emoji as optional'

Assert-True (Test-BthPS3StartsWithEmoji -Text '🧭 Improved ETW diagnostics') 'detects supplementary-plane emoji'
Assert-True (Test-BthPS3StartsWithEmoji -Text '❤️ Safer teardown') 'detects variation-selector emoji'
Assert-True (Test-BthPS3StartsWithEmoji -Text '✨ Highlights') 'detects BMP dingbat emoji'
Assert-True (Test-BthPS3StartsWithEmoji -Text '🛠️ Improved troubleshooting') 'detects emoji with variation selector'
Assert-True (-not (Test-BthPS3StartsWithEmoji -Text 'Improved ETW diagnostics')) 'plain text is not an emoji prefix'
Assert-True (-not (Test-BthPS3StartsWithEmoji -Text '**Improved ETW diagnostics**')) 'bold lead-in is not an emoji prefix'
Assert-True (-not (Test-BthPS3StartsWithEmoji -Text '`nefcon` update')) 'inline code is not an emoji prefix'
Assert-True (-not (Test-BthPS3StartsWithEmoji -Text '(note) still text')) 'punctuation is not an emoji prefix'
Assert-True (-not (Test-BthPS3StartsWithEmoji -Text '')) 'empty text is not an emoji prefix'

$plainBullets = Format-BthPS3HighlightsBulletEmoji -Highlights @"
This release focuses on diagnostics.

- Improved ETW diagnostics
- Cleaner idle-settings logging

Overall, this update is easier to diagnose.
"@
Assert-True ($plainBullets -match '(?m)^- 🔧 Improved ETW diagnostics\r?$') 'plain dash bullet receives default wrench emoji'
Assert-True ($plainBullets -match '(?m)^- 🔧 Cleaner idle-settings logging\r?$') 'second plain bullet receives default wrench emoji'
Assert-True ($plainBullets -match '(?m)^This release focuses on diagnostics\.\r?$') 'intro paragraph is left untouched'
Assert-True ($plainBullets -match '(?m)^Overall, this update is easier to diagnose\.\r?$') 'closing paragraph is left untouched'

$emojiBullets = Format-BthPS3HighlightsBulletEmoji -Highlights @"
- 🧭 **Improved ETW diagnostics** for Bluetooth connections.
- 🔗 **Added correlatable tracing events**.
"@
Assert-Equal $emojiBullets @"
- 🧭 **Improved ETW diagnostics** for Bluetooth connections.
- 🔗 **Added correlatable tracing events**.
"@ 'already prefixed bullets are preserved without a second emoji'

$mixedBullets = Format-BthPS3HighlightsBulletEmoji -Highlights @"
- 🧭 **Improved ETW diagnostics** for Bluetooth connections.
- Cleaner idle-settings logging
* 🛠️ **Improved troubleshooting data**
* Fixed installer text layout
"@
Assert-True ($mixedBullets -match '(?m)^- 🧭 \*\*Improved ETW diagnostics\*\* for Bluetooth connections\.\r?$') 'mixed list keeps an existing dash-bullet emoji'
Assert-True ($mixedBullets -match '(?m)^- 🔧 Cleaner idle-settings logging\r?$') 'mixed list prefixes only the missing dash bullet'
Assert-True ($mixedBullets -match '(?m)^\* 🛠️ \*\*Improved troubleshooting data\*\*\r?$') 'mixed list keeps an existing star-bullet emoji'
Assert-True ($mixedBullets -match '(?m)^\* 🔧 Fixed installer text layout\r?$') 'mixed list prefixes only the missing star bullet'

$ok = Assert-BthPS3HighlightsMarkdown -Highlights @"
## ✨ Highlights

This release focuses on diagnostics.

- Improved ETW diagnostics
- Cleaner idle-settings logging
"@
Assert-True ($ok -match 'Improved ETW diagnostics') 'accepts typical highlights'
Assert-True ($ok -notmatch '✨ Highlights') 'strips highlights heading'
Assert-True ($ok -match '(?m)^- 🔧 Improved ETW diagnostics$') 'assert auto-prepends a prefix emoji to plain bullets'
Assert-True ($ok -match '(?m)^- 🔧 Cleaner idle-settings logging$') 'assert auto-prepends a prefix emoji to every plain bullet'

$alreadyPrefixed = Assert-BthPS3HighlightsMarkdown -Highlights @"
- 🧭 **Improved ETW diagnostics** for Bluetooth connections.
- 🔗 **Added correlatable tracing events**.
"@
Assert-True ($alreadyPrefixed -match '(?m)^- 🧭 \*\*Improved ETW diagnostics\*\*') 'assert keeps an existing prefix emoji'
Assert-True ($alreadyPrefixed -notmatch '🔧') 'assert does not add a default emoji when one is already present'

Assert-Throws { Assert-BthPS3HighlightsMarkdown -Highlights '' } 'empty highlights rejected'
Assert-Throws { Assert-BthPS3HighlightsMarkdown -Highlights 'Just a sentence.' } 'highlights require a bullet'
Assert-Throws { Assert-BthPS3HighlightsMarkdown -Highlights "- Fine`n`n## What's Changed`n* injected" } 'whats-changed injection rejected'
Assert-Throws { Assert-BthPS3HighlightsMarkdown -Highlights "- Fine`n`n**Full Changelog**: https://example.test" } 'changelog injection rejected'
Assert-Throws { Assert-BthPS3HighlightsMarkdown -Highlights "- Fine`n`n## Extra Section" } 'extra heading rejected'
Assert-Throws { Assert-BthPS3HighlightsMarkdown -Highlights '- {{HIGHLIGHTS}}' } 'placeholder injection rejected'
Assert-Throws { Assert-BthPS3HighlightsMarkdown -Highlights '- <script>alert(1)</script>' } 'html injection rejected'

$draftView = ConvertFrom-BthPS3GitHubReleaseView -ExitCode 0 -Stdout '{"isDraft":true,"tagName":"setup-v3.2.0","name":"BthPS3 Bluetooth Drivers v3.2.0"}' -Stderr ''
Assert-True ([bool]$draftView.isDraft) 'release view JSON exposes isDraft'
Assert-Equal $draftView.tagName 'setup-v3.2.0' 'release view JSON exposes tagName'
Assert-Equal (ConvertFrom-BthPS3GitHubReleaseView -ExitCode 1 -Stdout '' -Stderr 'release not found') $null 'missing release is null'
Assert-Equal (ConvertFrom-BthPS3GitHubReleaseView -ExitCode 1 -Stdout '' -Stderr 'HTTP 404: Not Found') $null 'HTTP 404 is treated as missing'
Assert-Throws { ConvertFrom-BthPS3GitHubReleaseView -ExitCode 1 -Stdout '' -Stderr 'HTTP 401: Bad credentials' } 'auth failure is not treated as missing'
Assert-Throws { ConvertFrom-BthPS3GitHubReleaseView -ExitCode 1 -Stdout '' -Stderr 'dial tcp: lookup api.github.com' } 'network failure is not treated as missing'
Assert-Throws { ConvertFrom-BthPS3GitHubReleaseView -ExitCode 0 -Stdout '' -Stderr '' } 'empty successful view is rejected'

Assert-Equal (Resolve-BthPS3DraftReleaseAction -ExistingRelease $null) 'create' 'missing release creates draft'
Assert-Equal (Resolve-BthPS3DraftReleaseAction -ExistingRelease ([pscustomobject]@{ draft = $true; tag_name = 'setup-v3.2.0' })) 'update' 'draft is updated'
Assert-Equal (Resolve-BthPS3DraftReleaseAction -ExistingRelease ([pscustomobject]@{ isDraft = $true })) 'update' 'isDraft alias is accepted'
Assert-Throws { Resolve-BthPS3DraftReleaseAction -ExistingRelease ([pscustomobject]@{ draft = $false; tag_name = 'setup-v3.2.0' }) } 'published release is protected'

$temp = Join-Path ([IO.Path]::GetTempPath()) ("bthps3-notes-tests-" + [guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Force -Path $temp | Out-Null
try {
    $templatePath = Join-Path $temp 'release-notes.md'
    [IO.File]::WriteAllText($templatePath, $template, [Text.UTF8Encoding]::new($false))
    $notes = New-BthPS3ReleaseNotes `
        -SetupVersion '3.2.0' `
        -SetupTag 'setup-v3.2.0' `
        -Repository 'nefarius/BthPS3' `
        -TemplatePath $templatePath `
        -SetupTags $tags `
        -GenerateNotes { param($Repository, $SetupTag, $Previous) "$Repository $SetupTag $Previous`n* Title by @user in https://github.com/nefarius/BthPS3/pull/1" } `
        -HighlightsProvider { '- From provider' }
    Assert-Equal $notes.PreviousSetupTag 'setup-v3.0.0-r6' 'generator selects previous setup tag'
    Assert-Equal $notes.Title 'BthPS3 Bluetooth Drivers v3.2.0' 'generator title'
    Assert-True ($notes.Body -match '- 🔧 From provider') 'plain provider bullets receive a prefix emoji'
    Assert-True ($notes.WhatsChanged -match 'setup-v3.0.0-r6') 'generate-notes receives previous tag'

    $emojiNotes = New-BthPS3ReleaseNotes `
        -SetupVersion '3.2.0' `
        -SetupTag 'setup-v3.2.0' `
        -Repository 'nefarius/BthPS3' `
        -TemplatePath $templatePath `
        -SetupTags $tags `
        -GenerateNotes { param($Repository, $SetupTag, $Previous) "$Repository $SetupTag $Previous`n* Title by @user in https://github.com/nefarius/BthPS3/pull/1" } `
        -HighlightsProvider { '- 🧭 **Improved ETW diagnostics** for Bluetooth connections.' }
    Assert-True ($emojiNotes.Body -match '- 🧭 \*\*Improved ETW diagnostics\*\* for Bluetooth connections\.') 'emoji-prefixed provider bullets are preserved'
    Assert-True ($emojiNotes.Highlights -notmatch '🔧') 'emoji-prefixed provider bullets are not given a second emoji'

    $fallbackNotes = New-BthPS3ReleaseNotes `
        -SetupVersion '3.2.0' `
        -SetupTag 'setup-v3.2.0' `
        -Repository 'nefarius/BthPS3' `
        -TemplatePath $templatePath `
        -SetupTags $tags `
        -GenerateNotes { "## What's Changed" } `
        -HighlightsProvider { throw 'Copilot should not run when there are no PRs' }
    Assert-True ($fallbackNotes.Highlights -match 'no additional pull requests') 'empty PR history uses fallback highlights'
    Assert-True ($fallbackNotes.Highlights -match '📦 \*\*Packaging refresh\*\*') 'fallback highlights include a prefix emoji'

    $repoRootTemplate = Join-Path (Split-Path -Parent $here) '.github\release-notes.md'
    $fromRepo = Get-BthPS3ReleaseNotesTemplate -Path $repoRootTemplate
    Assert-True ($fromRepo -match 'BthPS3 Bluetooth Drivers changelog') 'repo template has product title'
    Assert-True ($fromRepo -match '\{\{HIGHLIGHTS\}\}') 'repo template has highlights placeholder'
    Assert-True ($fromRepo -match '\{\{WHATS_CHANGED\}\}') 'repo template has generated-notes placeholder'

    $metadataPath = Join-Path $temp 'setup-metadata.json'
    $msiPath = Join-Path $temp 'Nefarius_BthPS3_Drivers_x64_arm64_v3.2.0.msi'
    [IO.File]::WriteAllText($msiPath, 'msi-bytes', [Text.UTF8Encoding]::new($false))
    $sha = (Get-FileHash -LiteralPath $msiPath -Algorithm SHA256).Hash.ToLowerInvariant()
    $metadata = [pscustomobject]@{
        setupTag     = 'setup-v3.2.0'
        setupVersion = '3.2.0'
        files        = [pscustomobject]@{
            msi = [pscustomobject]@{
                name   = 'Nefarius_BthPS3_Drivers_x64_arm64_v3.2.0.msi'
                sha256 = $sha
            }
        }
    }
    [IO.File]::WriteAllText($metadataPath, ($metadata | ConvertTo-Json -Depth 5), [Text.UTF8Encoding]::new($false))
    $read = Read-BthPS3SetupMetadataFile -Path $temp
    $artifact = Assert-BthPS3SetupReleaseArtifact -Metadata $read -ArtifactDirectory $temp
    Assert-Equal $artifact.MsiName 'Nefarius_BthPS3_Drivers_x64_arm64_v3.2.0.msi' 'artifact name'
    Assert-Equal $artifact.MsiSha256 $sha 'artifact hash'

    $bad = $metadata | ConvertTo-Json -Depth 5 | ConvertFrom-Json
    $bad.files.msi.sha256 = '0' * 64
    Assert-Throws { Assert-BthPS3SetupReleaseArtifact -Metadata $bad -ArtifactDirectory $temp } 'hash mismatch rejected'

    $notesPath = Join-Path $temp 'notes.md'
    Export-BthPS3ReleaseNotes -Path $notesPath -Body $notes.Body
    $bytes = [IO.File]::ReadAllBytes($notesPath)
    Assert-True (-not ($bytes.Length -ge 3 -and $bytes[0] -eq 0xEF -and $bytes[1] -eq 0xBB -and $bytes[2] -eq 0xBF)) 'notes file has no UTF-8 BOM'

    $created = [System.Collections.Generic.List[object]]::new()
    $createAction = Publish-BthPS3DraftRelease `
        -Repository 'nefarius/BthPS3' `
        -Tag 'setup-v3.2.0' `
        -Title $notes.Title `
        -NotesPath $notesPath `
        -MsiPath $msiPath `
        -GetExistingRelease { $null } `
        -GitHubCommand { param($Arguments) $created.Add(@($Arguments)) }
    Assert-Equal $createAction 'create' 'publish creates missing draft'
    Assert-Equal $created[0][1] 'create' 'create uses gh release create'

    $updated = [System.Collections.Generic.List[object]]::new()
    $updateAction = Publish-BthPS3DraftRelease `
        -Repository 'nefarius/BthPS3' `
        -Tag 'setup-v3.2.0' `
        -Title $notes.Title `
        -NotesPath $notesPath `
        -MsiPath $msiPath `
        -GetExistingRelease { [pscustomobject]@{ draft = $true; tag_name = 'setup-v3.2.0' } } `
        -GitHubCommand { param($Arguments) $updated.Add(@($Arguments)) }
    Assert-Equal $updateAction 'update' 'publish updates existing draft'
    Assert-Equal $updated[0][1] 'edit' 'update edits notes'
    Assert-Equal $updated[1][1] 'upload' 'update reclobbers MSI'

    Assert-Throws {
        Publish-BthPS3DraftRelease `
            -Repository 'nefarius/BthPS3' `
            -Tag 'setup-v3.2.0' `
            -Title $notes.Title `
            -NotesPath $notesPath `
            -MsiPath $msiPath `
            -GetExistingRelease { [pscustomobject]@{ draft = $false; tag_name = 'setup-v3.2.0' } } `
            -GitHubCommand { throw 'gh must not run for a published release' }
    } 'publish refuses a published release'
}
finally {
    Remove-Item -LiteralPath $temp -Recurse -Force -ErrorAction SilentlyContinue
}

Write-Output 'PASS ReleaseNotes.Tests.ps1'
