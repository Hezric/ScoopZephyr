#requires -Version 7.0
$ErrorActionPreference = 'Stop'

if (-not $env:GITHUB_TOKEN) { throw 'GITHUB_TOKEN is required.' }
if ($env:GITHUB_REF_TYPE -ne 'branch' -or -not $env:GITHUB_REF_NAME) {
    throw 'Excavator must run on a branch ref.'
}
if (-not $env:GITHUB_REPOSITORY -or $env:GITHUB_REPOSITORY -notmatch '^[^/]+/[^/]+$') {
    throw 'GITHUB_REPOSITORY must be owner/repository.'
}

$repository = $env:GITHUB_REPOSITORY
$targetBranch = $env:GITHUB_REF_NAME
if ($env:GITHUB_RUN_ID -notmatch '^\d+$' -or $env:GITHUB_RUN_ATTEMPT -notmatch '^\d+$') {
    throw 'A GitHub Actions run ID and attempt are required.'
}
$branchPrefix = "chore/update-apps-$env:GITHUB_RUN_ID-$env:GITHUB_RUN_ATTEMPT"
$apiBase = if ($env:GITHUB_API_URL) { $env:GITHUB_API_URL.TrimEnd('/') } else { 'https://api.github.com' }
$workspace = $env:GITHUB_WORKSPACE
if (-not $workspace) { throw 'GITHUB_WORKSPACE is required.' }

$headers = @{
    Accept = 'application/vnd.github+json'
    Authorization = "Bearer $env:GITHUB_TOKEN"
    'X-GitHub-Api-Version' = '2022-11-28'
    'User-Agent' = 'zephyr-excavator'
}

function New-CommitMessage {
    param([string]$App, [string]$Version)
    if ($Version) { "chore(bucket): update ``$App`` to ``$Version``" }
    else { "chore(bucket): update ``$App`` manifest" }
}

function New-ContentsUpdateBody {
    param(
        [string]$App,
        [string]$Version,
        [byte[]]$ContentBytes,
        [string]$BlobSha,
        [string]$Branch
    )
    [ordered]@{
        message = New-CommitMessage -App $App -Version $Version
        content = [Convert]::ToBase64String($ContentBytes)
        sha = $BlobSha
        branch = $Branch
    }
}

function Invoke-GitHubApi {
    param([string]$Method, [string]$Uri, [string]$Body)

    if ($PSBoundParameters.ContainsKey('Body')) {
        Invoke-RestMethod -Method $Method -Uri $Uri -Headers $headers -ErrorAction Stop -Body $Body -ContentType 'application/json; charset=utf-8'
    } else {
        Invoke-RestMethod -Method $Method -Uri $Uri -Headers $headers -ErrorAction Stop
    }
}

function Assert-VerifiedBotCommit {
    param([object]$Commit, [string]$ExpectedMessage)

    $rawCommit = if ($Commit.commit) { $Commit.commit } else { $Commit }
    if ($rawCommit.message -ne $ExpectedMessage) {
        throw "GitHub returned an unexpected commit message: $($rawCommit.message)"
    }
    if ($rawCommit.verification.verified -ne $true) {
        throw "GitHub commit $($rawCommit.sha) is not Verified."
    }

    $author = $Commit.author.login
    if (-not $author) { $author = $rawCommit.author.name }
    if ($author -ne 'github-actions[bot]') {
        throw "GitHub commit author is '$author', expected 'github-actions[bot]'."
    }
}

function Get-ContentsUri {
    param([string]$Path)
    $encodedPath = ($Path -split '/' | ForEach-Object { [uri]::EscapeDataString($_) }) -join '/'
    $ref = [uri]::EscapeDataString($branch)
    "$apiBase/repos/$repository/contents/${encodedPath}?ref=$ref"
}

$changedPaths = @(& git diff --name-only HEAD --)
if ($LASTEXITCODE -ne 0) { throw 'Could not read the checkout diff.' }

foreach ($cp in $changedPaths) {
    if ($cp -notmatch '^bucket/(?:[^/]+/)*[^/]+\.json$') {
        throw 'Only changed bucket JSON manifests can be published.'
    }
}

if (-not $changedPaths) {
    Write-Host 'No manifest updates found.'
    exit 0
}

$baseSha = (& git rev-parse HEAD).Trim()
if ($LASTEXITCODE -ne 0 -or -not $baseSha) { throw 'Could not read the checkout SHA.' }
$repoUri = "$apiBase/repos/$repository"
$appIndex = 0

foreach ($path in $changedPaths) {
    $filePath = Join-Path $workspace ($path -replace '/', [IO.Path]::DirectorySeparatorChar)
    if (-not (Test-Path -LiteralPath $filePath -PathType Leaf)) {
        throw "Changed manifest is missing: $path"
    }

    & git diff --quiet --ignore-space-at-eol HEAD -- $path
    if ($LASTEXITCODE -eq 0) { continue }
    if ($LASTEXITCODE -ne 1) { throw "Could not compare manifest: $path" }

    $rawText = [IO.File]::ReadAllText($filePath)
    $manifest = $rawText | ConvertFrom-Json -ErrorAction Stop
    if (-not $manifest.version) { throw "Manifest has no version: $path" }
    $previousJson = & git show "HEAD:$path"
    if ($LASTEXITCODE -ne 0) { throw "Could not read the checkout manifest: $path" }
    $previous = ($previousJson -join "`n") | ConvertFrom-Json -ErrorAction Stop
    $version = if ($previous.version -ne $manifest.version) { [string]$manifest.version } else { $null }

    $baseBlobSha = (& git rev-parse "HEAD:$path").Trim()
    if ($LASTEXITCODE -ne 0 -or -not $baseBlobSha) {
        throw "Could not read the checkout base for $path."
    }

    # Contents API writes bypass Git's index newline normalization.
    $contentBytes = [Text.Encoding]::UTF8.GetBytes($rawText.Replace("`r`n", "`n"))
    $contentBase64 = [Convert]::ToBase64String($contentBytes)
    $app = [IO.Path]::GetFileNameWithoutExtension($path)
    $message = New-CommitMessage -App $app -Version $version
    $appIndex++
    $branch = $branchPrefix + $(if ($appIndex -gt 1) { "-$appIndex" })
    $tipSha = $baseSha
    $null = Invoke-GitHubApi -Method Post -Uri "$repoUri/git/refs" -Body (@{ ref = "refs/heads/$branch"; sha = $baseSha } | ConvertTo-Json -Compress)
    $contentsUri = Get-ContentsUri -Path $path
    $current = Invoke-GitHubApi -Method Get -Uri $contentsUri
    $currentBase64 = $current.content -replace '\s', ''

    if ($currentBase64 -ne $contentBase64) {
        if ($current.sha -ne $baseBlobSha) {
            throw "Concurrent update detected for $path; checkout SHA $baseBlobSha differs from remote SHA $($current.sha). No overwrite was attempted."
        }

        $body = New-ContentsUpdateBody -App $app -Version $version -ContentBytes $contentBytes -BlobSha $current.sha -Branch $branch
        $jsonBody = $body | ConvertTo-Json -Depth 4 -Compress

        # The base blob SHA makes conflicting writes fail; the next run uses a fresh checkout.
        $response = Invoke-GitHubApi -Method Put -Uri $contentsUri -Body $jsonBody
        Assert-VerifiedBotCommit -Commit $response.commit -ExpectedMessage $message
        $tipSha = $response.commit.sha
        Write-Host "Committed $path as $($response.commit.sha)"
    }

    if ($tipSha -ne $baseSha) {
        $title = $message
        $prBody = @{ head = $branch; base = $targetBranch; title = $title; body = 'Automated app manifest update, validated by the bucket tests and commit policy before squash merge.' }
        $pr = Invoke-GitHubApi -Method Post -Uri "$repoUri/pulls" -Body ($prBody | ConvertTo-Json -Compress)
        if ($pr.head.sha -ne $tipSha) { throw 'Update PR does not contain the signed head.' }
        $ready = $false
        $approvedRunId = $null
        for ($attempt = 0; $attempt -lt 120; $attempt++) {
            $runs = (Invoke-GitHubApi -Method Get -Uri "$repoUri/actions/workflows/ci.yml/runs?event=pull_request&head_sha=$tipSha").workflow_runs
            $native = $null
            foreach ($run in $runs) {
                if ($run.event -eq 'pull_request' -and $run.path -eq '.github/workflows/ci.yml' -and
                    $run.head_sha -eq $tipSha -and $run.head_branch -eq $branch -and
                    $run.head_repository.full_name -eq $repository -and $pr.number -in @($run.pull_requests.number)) {
                    $native = $run
                    break
                }
            }
            if ($native.conclusion -eq 'action_required' -and $native.id -ne $approvedRunId) {
                $null = Invoke-GitHubApi -Method Post -Uri "$repoUri/actions/runs/$($native.id)/approve"
                $approvedRunId = $native.id
            }
            if ($native.status -eq 'completed' -and $native.conclusion -notin @('success', 'action_required')) {
                throw "Native PR CI failed; update PR #$($pr.number) retained."
            }
            $checks = (Invoke-GitHubApi -Method Get -Uri "$repoUri/commits/$tipSha/check-runs").check_runs
            $passedCount = 0
            foreach ($name in @('test', 'policy')) {
                $check = $null
                foreach ($c in $checks) {
                    if ($c.name -eq $name -and $c.app.id -eq 15368 -and $c.head_sha -eq $tipSha) {
                        $check = $c
                        break
                    }
                }
                if ($check.status -eq 'completed' -and $check.conclusion -ne 'success') {
                    throw "Required check '$name' failed for $tipSha; staged branch $branch retained."
                }
                if ($check.status -eq 'completed' -and $check.conclusion -eq 'success') { $passedCount++ }
            }
            if ($passedCount -eq 2 -and $native.conclusion -eq 'success') { $ready = $true; break }
            Start-Sleep -Seconds 10
        }
        if (-not $ready) { throw "Timed out waiting for required checks; staged branch $branch retained." }
        $target = Invoke-GitHubApi -Method Get -Uri "$repoUri/git/ref/heads/$targetBranch"
        if ($target.object.sha -ne $baseSha) { throw "Main changed during excavation; staged branch $branch retained." }
        $currentPr = Invoke-GitHubApi -Method Get -Uri "$repoUri/pulls/$($pr.number)"
        if ($currentPr.head.sha -ne $tipSha -or $currentPr.title -ne $title -or $currentPr.base.ref -ne $targetBranch) { throw 'Update PR changed after policy validation.' }
        $result = Invoke-GitHubApi -Method Put -Uri "$repoUri/pulls/$($pr.number)/merge" -Body (@{ sha = $tipSha; merge_method = 'squash' } | ConvertTo-Json -Compress)
        if ($result.merged -ne $true) { throw 'Update PR was not merged.' }
        $commit = Invoke-GitHubApi -Method Get -Uri "$repoUri/commits/$($result.sha)"
        if ($commit.commit.verification.verified -ne $true) { throw 'The squash commit is not Verified.' }
        Write-Host "Squash-merged verified update PR #$($pr.number) as $($result.sha)."
    }
    try {
        $staged = Invoke-GitHubApi -Method Get -Uri "$repoUri/git/ref/heads/$branch"
        if ($staged.object.sha -ne $tipSha) { throw 'Staging branch changed; unmerged work retained.' }
        $null = Invoke-GitHubApi -Method Delete -Uri "$repoUri/git/refs/heads/$branch"
    } catch {
        # GitHub's automatic deletion may already have removed this merged branch.
        if ([int]$_.Exception.Response.StatusCode -ne 404) { throw }
    }
    if ($tipSha -ne $baseSha) { $baseSha = $result.sha }
}
