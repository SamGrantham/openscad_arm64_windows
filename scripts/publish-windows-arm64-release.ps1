[CmdletBinding()]
param([Parameter(Mandatory)][string]$ArchiveDirectory, [Parameter(Mandatory)][string]$ValidationDirectory)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
function Invoke-CheckedGit {
    param([string[]]$Arguments)
    & git @Arguments
    if ($LASTEXITCODE -ne 0) { throw 'ARM64 source publication failed; no release was published.' }
}
$metadata = Get-Content -LiteralPath (Join-Path $ArchiveDirectory 'provenance.json') -Raw | ConvertFrom-Json
$clean = Get-Content -LiteralPath (Join-Path $ValidationDirectory 'result.json') -Raw | ConvertFrom-Json
$commit = $metadata.source_commit
if ($commit -cnotmatch '^[0-9a-f]{40}$' -or $metadata.version -cnotmatch '^\d{4}\.\d{2}\.\d{2}$' -or
    $metadata.standalone -ne $true -or $metadata.architecture -cne 'ARM64' -or $clean.result -cne 'passed' -or
    $clean.source_commit -cne $commit -or $clean.archive_sha256 -cne $metadata.archive_sha256 -or
    $clean.dependency_installation -ne $false) { throw 'Candidate release failed provenance validation.' }
$name = "OpenSCAD-$($metadata.version)-$($commit.Substring(0, 12))-ARM64.zip"
$zip = Join-Path $ArchiveDirectory $name
if ((Get-FileHash -LiteralPath $zip).Hash.ToLowerInvariant() -cne $metadata.archive_sha256) {
    throw 'Release ZIP does not match the tested archive.'
}
$bundle = Join-Path $ArchiveDirectory 'candidate.bundle'
if (Test-Path -LiteralPath $bundle) {
    Invoke-CheckedGit @('bundle', 'verify', $bundle)
    Invoke-CheckedGit @('fetch', '--no-tags', $bundle, 'HEAD')
}
$resolved = & git rev-parse --verify "$commit^{commit}"
if ($LASTEXITCODE -ne 0 -or $resolved -cne $commit) { throw 'Tested candidate is not available for publication.' }
& git merge-base --is-ancestor $metadata.upstream_commit $commit
if ($LASTEXITCODE -ne 0) { throw 'Candidate does not include the published nightly.' }
$tag = "windows-arm64-build-$($metadata.version)-$($commit.Substring(0, 12))"
Invoke-CheckedGit @('push', '--atomic', '--no-follow-tags', '--recurse-submodules=no', 'origin',
    "${commit}:refs/heads/windows-arm64", "${commit}:refs/tags/$tag")
Copy-Item -LiteralPath (Join-Path $ValidationDirectory 'result.json') -Destination (Join-Path $ArchiveDirectory 'clean-validation.json')
$assets = @($zip, "$zip.sha256", (Join-Path $ArchiveDirectory 'provenance.json'),
    (Join-Path $ArchiveDirectory 'clean-validation.json'), (Join-Path $ArchiveDirectory 'packages.txt'))
& gh release create $tag --repo $env:GITHUB_REPOSITORY --verify-tag --draft --prerelease `
    --title "OpenSCAD $($metadata.version) Windows ARM64" `
    --notes "Native ARM64 portable build. All four build tests and separate clean-runtime validation passed. Source: $commit; upstream: $($metadata.upstream_commit)." @assets
if ($LASTEXITCODE -ne 0) { throw 'Could not create the ARM64 draft release; existing assets were not overwritten.' }
& gh release edit $tag --repo $env:GITHUB_REPOSITORY --draft=false
if ($LASTEXITCODE -ne 0) { throw 'ARM64 assets were uploaded, but the release remains a draft.' }
Write-Output "Published validated ARM64 release: $tag"
