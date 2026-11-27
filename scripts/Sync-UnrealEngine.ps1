#requires -Version 7.0
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $false

$upstreamRepository = 'EpicGames/UnrealEngine'
$forkRepository = 'greybodygames/UnrealEngine'
$failureCount = 0

if ([string]::IsNullOrWhiteSpace($env:UPSTREAM_GH_TOKEN)) {
    throw 'UNREAL_ENGINE_UPSTREAM_TOKEN is missing or empty'
}
if ([string]::IsNullOrWhiteSpace($env:FORK_GH_TOKEN)) {
    throw 'GITHUB_TOKEN is missing or empty'
}

# Finish both paginated inventories before writing. Git branch names are case-sensitive.
$branches = @{}
foreach ($repository in $upstreamRepository, $forkRepository) {
    $env:GH_TOKEN = if ($repository -eq $upstreamRepository) { $env:UPSTREAM_GH_TOKEN } else { $env:FORK_GH_TOKEN }
    $json = gh api "repos/$repository/branches?per_page=100" --paginate --slurp
    if ($LASTEXITCODE -ne 0) { throw "Branch listing failed: $repository" }

    $branches[$repository] = [System.Collections.Generic.Dictionary[string, string]]::new([StringComparer]::Ordinal)
    foreach ($page in (ConvertFrom-Json -InputObject ($json -join "`n"))) {
        foreach ($branch in $page) {
            $branches[$repository][$branch.name] = $branch.commit.sha
        }
    }
}
# All comparisons and mutations target the fork using only GITHUB_TOKEN.
$env:GH_TOKEN = $env:FORK_GH_TOKEN
$upstreamBranches = $branches[$upstreamRepository]
$forkBranches = $branches[$forkRepository]
$names = @($upstreamBranches.Keys) + @($forkBranches.Keys) | Sort-Object -CaseSensitive -Unique

@'
## Unreal Engine branch synchronization

| Branch | Result |
| --- | --- |
'@ | Add-Content -LiteralPath $env:GITHUB_STEP_SUMMARY -Encoding utf8

foreach ($name in $names) {
    try {
        if ($name -ceq 'greybodygames-release') {
            $status = 'Preserved: customized engine branch'
        }
        elseif (-not $upstreamBranches.ContainsKey($name)) {
            $status = 'Preserved: fork only'
        }
        elseif (-not $forkBranches.ContainsKey($name)) {
            gh api "repos/$forkRepository/git/refs" --method POST --silent `
                --raw-field "ref=refs/heads/$name" --raw-field "sha=$($upstreamBranches[$name])"
            if ($LASTEXITCODE -ne 0) { throw 'Branch creation failed' }
            $status = 'Created'
        }
        elseif ($forkBranches[$name] -ceq $upstreamBranches[$name]) {
            $status = 'Identical'
        }
        else {
            # Compare immutable SHAs: base = fork, head = upstream.
            $forkSha = $forkBranches[$name]
            $upstreamSha = $upstreamBranches[$name]
            $json = gh api "repos/$forkRepository/compare/${forkSha}...${upstreamSha}?per_page=1"
            if ($LASTEXITCODE -ne 0) { throw 'Comparison failed' }
            $comparison = ConvertFrom-Json -InputObject ($json -join "`n")

            if ($comparison.status -eq 'ahead' -and $comparison.behind_by -eq 0) {
                $encodedName = [Uri]::EscapeDataString($name)
                # Typed false makes GitHub enforce fast-forward safety against concurrent pushes.
                gh api "repos/$forkRepository/git/refs/heads/$encodedName" --method PATCH --silent `
                    --raw-field "sha=$upstreamSha" --field 'force=false'
                if ($LASTEXITCODE -ne 0) { throw 'Fast-forward failed' }
                $status = 'Fast-forwarded'
            }
            elseif ($comparison.status -in 'behind', 'diverged') {
                $status = 'Skipped: fork-specific commits or divergent history'
            }
            elseif ($comparison.status -eq 'identical') {
                $status = 'Identical'
            }
            else {
                throw "Unexpected comparison result: $($comparison.status)"
            }
        }
    }
    catch {
        $failureCount++
        $status = "Error: $($_.Exception.Message)"
    }
    # Escape HTML and Markdown so branch names cannot alter the summary table.
    $cells = foreach ($value in $name, $status) {
        [System.Net.WebUtility]::HtmlEncode($value) -replace '([\\`*_{}\[\]()!|])', '\$1' -replace '\r?\n', '<br>'
    }
    "| $($cells -join ' | ') |" | Add-Content -LiteralPath $env:GITHUB_STEP_SUMMARY -Encoding utf8
}

if ($failureCount -gt 0) { exit 1 }
