$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'UpstreamDrift.ps1')

function Assert-True([bool] $Condition, [string] $Message) {
    if (-not $Condition) { throw $Message }
}

function Assert-Throws([scriptblock] $Action, [string] $Pattern) {
    try { & $Action | Out-Null }
    catch {
        if ($_.Exception.Message -like $Pattern) { return }
        throw
    }
    throw "Expected an error matching '$Pattern'."
}

$root = Split-Path -Parent $PSScriptRoot
Assert-BthPS3UpstreamManifestMatchesRepo -RepositoryRoot $root
$manifest = Read-BthPS3UpstreamManifest -RepositoryRoot $root
$temp = New-Item -ItemType Directory -Path (Join-Path ([IO.Path]::GetTempPath()) ([guid]::NewGuid()))
$previousOutput = $env:GITHUB_OUTPUT
try {
    $files = @($manifest.releases | ForEach-Object { $_.files })
    foreach ($file in $files) {
        $path = Join-Path $temp.FullName $file.path
        $null = New-Item -ItemType Directory -Force -Path (Split-Path -Parent $path)
        Set-Content -LiteralPath $path -Encoding ascii -Value @(
            'version https://git-lfs.github.com/spec/v1'
            "oid sha256:$($file.sha256)"
            "size $($file.size)"
        )
    }
    $fixture = Join-Path $temp.FullName 'BthPS3Installer/upstream-binaries.json'
    function Save-Fixture {
        $manifest | ConvertTo-Json -Depth 8 | Set-Content -LiteralPath $fixture
    }
    Save-Fixture
    Assert-BthPS3UpstreamManifestMatchesRepo -RepositoryRoot $temp.FullName

    $first = $files[0]
    $firstPath = Join-Path $temp.FullName $first.path
    $pointer = Get-Content -LiteralPath $firstPath -Raw
    Set-Content -LiteralPath $firstPath -Value ($pointer -replace 'oid sha256:', 'oid ')
    Assert-Throws { Get-BthPS3RepoFileIdentity -Path $firstPath } '*Malformed Git LFS pointer*'
    Set-Content -LiteralPath $firstPath -Value ($pointer.Replace("size $($first.size)", 'size 1')) -NoNewline
    Assert-Throws { Assert-BthPS3UpstreamManifestMatchesRepo $temp.FullName } '*hash or size*'

    $pinHash = $first.sha256
    $pinSize = $first.size
    [IO.File]::WriteAllBytes($firstPath, [byte[]]@(1, 2, 3))
    $first.sha256 = '039058c6f2c0cb492c533b0a4d14ef77cc0f78abccced5287d84a1a2011cfb81'
    $first.size = 3
    Save-Fixture
    Assert-BthPS3UpstreamManifestMatchesRepo -RepositoryRoot $temp.FullName
    [IO.File]::WriteAllBytes($firstPath, [byte[]]@(1, 2, 4))
    Assert-Throws { Assert-BthPS3UpstreamManifestMatchesRepo $temp.FullName } '*hash or size*'
    Remove-Item -LiteralPath $firstPath
    Assert-Throws { Assert-BthPS3UpstreamManifestMatchesRepo $temp.FullName } '*Missing pinned installer binary*'

    $first.sha256 = $pinHash
    $first.size = $pinSize
    $originalPath = $first.path
    $first.path = 'BthPS3Installer/unexpected.exe'
    Save-Fixture
    Assert-Throws { Assert-BthPS3UpstreamManifestMatchesRepo $temp.FullName } '*does not match the installer payload list*'
    $first.path = $originalPath
    Save-Fixture

    $env:GITHUB_OUTPUT = Join-Path $temp.FullName 'output'
    $latest = { param($a) ($manifest.releases | Where-Object { $a[1] -eq "repos/$($_.owner)/$($_.repo)/releases/latest" }).tag }
    Assert-True (@(Get-BthPS3UpstreamDriftReport $temp.FullName -RunGh $latest).Count -eq 0) 'Matching releases must produce no drift.'
    $drift = @(Get-BthPS3UpstreamDriftReport $temp.FullName -RunGh { 'v9.0.0' })
    Assert-True ($drift.Count -eq 2 -and $drift[0] -like '*https://github.com/*/releases/tag/v9.0.0*') 'Drift must report both pins with links.'
    Assert-Throws {
        Get-BthPS3UpstreamDriftReport $temp.FullName -RunGh {
            param($a)
            if ($a[1] -like '*/vicius/*') { throw 'Mock API error' }
            'v9.0.0'
        }
    } '*latest release lookups failed*'
    Assert-True ((Get-Content -LiteralPath $env:GITHUB_OUTPUT -Raw) -like '*could not read the latest*nefcon*latest*v9.0.0*') 'A failed lookup must retain results for other releases.'

    $tagDetails = {
        param($a)
        $pin = $manifest.releases | Where-Object { $a[1] -eq "repos/$($_.owner)/$($_.repo)/releases/tags/$($_.tag)" }
        @{ tag_name = $pin.tag; draft = $false; prerelease = $false; assets = @(
            @{ name = $pin.asset; digest = "sha256:$($pin.assetSha256)" }
        ) } | ConvertTo-Json -Compress
    }
    Assert-BthPS3UpstreamReleaseAssets $temp.FullName -RunGh $tagDetails
    Assert-Throws {
        Assert-BthPS3UpstreamReleaseAssets $temp.FullName -RunGh {
            param($a)
            (& $tagDetails $a) -replace 'sha256:[0-9a-f]{64}', 'sha256:wrong'
        }
    } '*Digest mismatch*'
    $manifest.releases[0].assetSha256 = '039058c6f2c0cb492c533b0a4d14ef77cc0f78abccced5287d84a1a2011cfb81'
    Save-Fixture
    Assert-BthPS3UpstreamReleaseAssets $temp.FullName -RunGh {
        param($a)
        if ($a[0] -eq 'release' -and $a[1] -eq 'download') {
            [IO.File]::WriteAllBytes((Join-Path $a[-1] $a[-3]), [byte[]]@(1, 2, 3))
        } elseif ($a[1] -like '*/vicius/*') {
            $release = & $tagDetails $a | ConvertFrom-Json -AsHashtable
            $release.assets[0].Remove('digest')
            $release | ConvertTo-Json -Depth 4 -Compress
        } else {
            & $tagDetails $a
        }
    }

    $calls = [Collections.Generic.List[string[]]]::new()
    $state = @{ pages = '[[],[]]' }
    $issues = {
        param($a)
        if ($a[0] -eq 'api') { return $state.pages }
        $calls.Add($a)
    }
    $sync = @{ Repository = 'nefarius/BthPS3'; VerifyOK = $true; NewerOK = $true; Newer = ''; RunGh = $issues }
    Sync-BthPS3UpstreamDriftIssue @sync
    Assert-True ($calls.Count -eq 0) 'Clean run with no issue must do nothing.'
    $sync.Newer = $drift -join "`n"
    Assert-Throws { Sync-BthPS3UpstreamDriftIssue @sync } '*drift or verification errors remain*'
    Assert-True ($calls.Count -eq 1 -and $calls[0][1] -eq 'create') 'Drift must create an issue.'

    $createdBody = $calls[0][-1]
    $unrelated = @{ title = 'Upstream drift'; number = 1; body = 'Unrelated issue' }
    $tracked = @{ title = 'Upstream drift'; number = 42; body = $createdBody }
    $state.pages = ConvertTo-Json -Depth 5 -InputObject @(@($unrelated), @($tracked))
    Assert-Throws { Sync-BthPS3UpstreamDriftIssue @sync } '*drift or verification errors remain*'
    Assert-True ($calls.Count -eq 1) 'Unchanged drift must not edit the issue.'
    $sync.Newer = ''
    $sync.VerifyOK = $false
    Assert-Throws { Sync-BthPS3UpstreamDriftIssue @sync } '*drift or verification errors remain*'
    Assert-True ($calls.Count -eq 2 -and $calls[1][1] -eq 'edit' -and $calls[1][2] -eq '42') 'Verification failures must update the managed issue.'
    $sync.VerifyOK = $true
    Sync-BthPS3UpstreamDriftIssue @sync
    Assert-True ($calls.Count -eq 3 -and $calls[2][1] -eq 'close' -and $calls[2][2] -eq '42') 'A clean run must close the managed issue only.'
} finally {
    $env:GITHUB_OUTPUT = $previousOutput
    Remove-Item -LiteralPath $temp.FullName -Recurse -Force
}

Write-Output 'Upstream drift tests passed.'
