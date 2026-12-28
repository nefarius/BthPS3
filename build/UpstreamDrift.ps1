. (Join-Path $PSScriptRoot 'SetupRelease.ps1')

function Read-BthPS3UpstreamManifest {
    param([string] $RepositoryRoot)

    $manifestPath = Join-Path $RepositoryRoot 'BthPS3Installer/upstream-binaries.json'
    $manifest = Get-Content -LiteralPath $manifestPath -Raw | ConvertFrom-Json -AsHashtable
    if ($manifest.releases -isnot [array] -or $manifest.releases.Count -eq 0) {
        throw 'The upstream manifest must list at least one release.'
    }

    $repos = @{}
    $paths = @{}
    foreach ($release in $manifest.releases) {
        $repo = "$($release.owner)/$($release.repo)"
        if ($repo -cnotmatch '^[A-Za-z0-9][A-Za-z0-9-]*/[A-Za-z0-9][A-Za-z0-9_.-]*$' -or
            $release.tag -cnotmatch '^v\d+\.\d+\.\d+$' -or
            $release.asset -cnotmatch '^[A-Za-z0-9][A-Za-z0-9_.-]*\.zip$' -or
            $release.assetSha256 -cnotmatch '^[0-9a-f]{64}$' -or
            $release.files -isnot [array] -or $release.files.Count -eq 0 -or $repos.ContainsKey($repo)) {
            throw "Invalid or duplicate upstream release pin: $repo."
        }
        $repos[$repo] = $true

        foreach ($file in $release.files) {
            if ($file.path -cnotmatch '^BthPS3Installer/(?:[A-Za-z0-9_-]+/)*[A-Za-z0-9_-]+\.exe$' -or
                $file.archiveEntry -cnotmatch '^(?:[A-Za-z0-9_-]+/)*[A-Za-z0-9_-]+\.exe$' -or
                $file.sha256 -cnotmatch '^[0-9a-f]{64}$' -or
                ($file.size -isnot [int] -and $file.size -isnot [long]) -or $file.size -le 0 -or
                $paths.ContainsKey($file.path)) {
                throw "Invalid or duplicate upstream binary pin: $($file.path)."
            }
            $paths[$file.path] = $true
        }
    }
    return $manifest
}

function Get-BthPS3RepoFileIdentity {
    param([string] $Path)

    if (Test-BthPS3IsGitLfsPointer -Path $Path) {
        $pointer = Get-Content -LiteralPath $Path -Raw
        if ($pointer -cnotmatch '\Aversion https://git-lfs\.github\.com/spec/v1\r?\noid sha256:(?<hash>[0-9a-f]{64})\r?\nsize (?<size>[1-9][0-9]*)\r?\n?\z') {
            throw "Malformed Git LFS pointer: $Path."
        }
        return @{ sha256 = $Matches.hash; size = [long]$Matches.size }
    }

    return @{
        sha256 = (Get-FileHash -LiteralPath $Path -Algorithm SHA256).Hash.ToLowerInvariant()
        size = (Get-Item -LiteralPath $Path).Length
    }
}

function Assert-BthPS3UpstreamManifestMatchesRepo {
    param([string] $RepositoryRoot)

    $manifest = Read-BthPS3UpstreamManifest -RepositoryRoot $RepositoryRoot
    $files = @($manifest.releases | ForEach-Object { $_.files })
    $expected = @(Get-BthPS3LfsTrackedPayloadFiles | ForEach-Object { $_.Replace('\', '/') })
    $difference = @(Compare-Object -ReferenceObject $expected -DifferenceObject @($files.path) -CaseSensitive)
    if ($difference.Count) {
        throw "The upstream manifest does not match the installer payload list: $($difference.InputObject -join ', ')."
    }

    foreach ($file in $files) {
        $path = Join-Path $RepositoryRoot $file.path
        if (-not (Test-Path -LiteralPath $path -PathType Leaf)) {
            throw "Missing pinned installer binary: $($file.path)."
        }
        $identity = Get-BthPS3RepoFileIdentity -Path $path
        if ($identity.sha256 -cne $file.sha256 -or $identity.size -ne $file.size) {
            throw "Installer binary hash or size differs from the upstream manifest: $($file.path)."
        }
    }
}

function Invoke-BthPS3DriftGh {
    param([string[]] $Arguments)

    $result = & gh @Arguments
    if ($LASTEXITCODE -ne 0) {
        throw "gh $($Arguments[0]) $($Arguments[1]) failed (exit $LASTEXITCODE)."
    }
    return $result
}

function Assert-BthPS3UpstreamReleaseAssets {
    param(
        [string] $RepositoryRoot,
        [scriptblock] $RunGh = ${function:Invoke-BthPS3DriftGh}
    )

    $manifest = Read-BthPS3UpstreamManifest -RepositoryRoot $RepositoryRoot
    $failures = foreach ($pin in $manifest.releases) {
        $repo = "$($pin.owner)/$($pin.repo)"
        try {
            $release = & $RunGh @('api', "repos/$repo/releases/tags/$($pin.tag)") | ConvertFrom-Json -AsHashtable
            if ($release.tag_name -cne $pin.tag -or $release.draft -or $release.prerelease) {
                throw 'Expected a published stable release.'
            }
            $assets = @($release.assets | Where-Object { $_.name -ceq $pin.asset })
            if ($assets.Count -ne 1) {
                throw "Expected one asset named $($pin.asset)."
            }

            $digest = $assets[0]['digest']
            if (-not $digest) {
                $temp = New-Item -ItemType Directory -Path (Join-Path ([IO.Path]::GetTempPath()) ([guid]::NewGuid()))
                try {
                    $null = & $RunGh @('release', 'download', $pin.tag, '--repo', $repo, '--pattern', $pin.asset, '--dir', $temp.FullName)
                    $digest = 'sha256:' + (Get-FileHash -LiteralPath (Join-Path $temp.FullName $pin.asset) -Algorithm SHA256).Hash
                } finally {
                    Remove-Item -LiteralPath $temp.FullName -Recurse -Force
                }
            }
            if ($digest -ne "sha256:$($pin.assetSha256)") {
                throw "Digest mismatch for $($pin.asset)."
            }
        } catch {
            "$repo $($pin.tag): $($_.Exception.Message)"
        }
    }
    if ($failures) {
        throw ($failures -join "`n")
    }
}

function Get-BthPS3UpstreamDriftReport {
    param(
        [string] $RepositoryRoot,
        [scriptblock] $RunGh = ${function:Invoke-BthPS3DriftGh}
    )

    $manifest = Read-BthPS3UpstreamManifest -RepositoryRoot $RepositoryRoot
    $failed = $false
    $notes = @(foreach ($pin in $manifest.releases) {
        $repo = "$($pin.owner)/$($pin.repo)"
        try {
            $latest = & $RunGh @('api', "repos/$repo/releases/latest", '--jq', '.tag_name')
            if ($latest -isnot [string] -or $latest -cnotmatch '^v\d+\.\d+\.\d+$') {
                throw 'Missing or unsupported latest release tag.'
            }
            if ($pin.tag -cne $latest) {
                "- $repo`: pinned [$($pin.tag)](https://github.com/$repo/releases/tag/$($pin.tag)), latest [$latest](https://github.com/$repo/releases/tag/$latest)."
            }
        } catch {
            $failed = $true
            "- $repo`: could not read the latest stable release (pinned $($pin.tag))."
            Write-Warning $_.Exception.Message
        }
    })
    if ($env:GITHUB_OUTPUT) {
        Write-BthPS3GitHubMultilineOutput -Name 'newer' -Values $notes -GitHubOutput $env:GITHUB_OUTPUT
    }
    $notes
    if ($failed) {
        throw 'One or more latest release lookups failed.'
    }
}

function Sync-BthPS3UpstreamDriftIssue {
    param(
        [string] $Repository,
        [bool] $VerifyOK,
        [bool] $NewerOK,
        [string] $Newer,
        [string] $RunUrl,
        [scriptblock] $RunGh = ${function:Invoke-BthPS3DriftGh}
    )

    $title = 'Upstream drift'
    $marker = '<!-- bthps3-upstream-drift -->'
    $problems = @(
        if (-not $VerifyOK) { 'Could not verify the pinned installer binaries or upstream release assets.' }
        if (-not $NewerOK) { 'Could not complete the latest-release comparison.' }
        if ($Newer.Trim()) { $Newer.Trim() }
    )
    $pages = & $RunGh @('api', '--paginate', '--slurp', "repos/$Repository/issues?state=open&labels=dependencies&per_page=100") |
        ConvertFrom-Json -NoEnumerate -AsHashtable
    $issues = foreach ($page in $pages) { $page }
    $existing = $issues |
        Where-Object { -not $_.Contains('pull_request') -and $_.title -ceq $title -and ([string]$_.body).StartsWith($marker) } |
        Sort-Object number | Select-Object -First 1

    if (-not $problems.Count) {
        if ($existing) {
            $null = & $RunGh @('issue', 'close', [string]$existing.number, '--repo', $Repository, '--comment', 'The upstream pins match again.')
        }
        return
    }

    $body = (@($marker) + $problems + @("See the [build and packaging notes](https://github.com/$Repository/blob/master/Setup/README.md#updating-bundled-tools).")) -join "`n`n"
    # Avoid editing the issue on every identical run.
    if (-not $existing) {
        $null = & $RunGh @('issue', 'create', '--repo', $Repository, '--title', $title, '--label', 'dependencies', '--body', $body)
    } elseif ($existing.body.Trim() -cne $body) {
        $null = & $RunGh @('issue', 'edit', [string]$existing.number, '--repo', $Repository, '--body', $body)
    }
    throw "Upstream drift or verification errors remain. $RunUrl"
}
