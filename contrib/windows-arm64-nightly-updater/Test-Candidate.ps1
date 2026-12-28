$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'Update-OpenSCADNightly.ps1') -LibraryOnly

function Assert-Test {
    param([bool]$Condition, [string]$Message)
    if (-not $Condition) { throw "FAIL: $Message" }
}

$git = Get-GitPath
$root = Join-Path ([IO.Path]::GetTempPath()) ('OpenSCADCandidate-test-' + [guid]::NewGuid().ToString('N'))
$source = Join-Path $root 'source'
$remote = Join-Path $root 'remote.git'
$checkout = Join-Path $root 'candidate'
$log = Join-Path $root 'git.log'
New-Item -ItemType Directory -Path $source -Force | Out-Null
try {
    function Invoke-TestGit {
        param([string[]]$Arguments)
        $result = & $git @Arguments 2>&1
        if ($LASTEXITCODE -ne 0) { throw "Git test setup failed: $result" }
        $result
    }

    Invoke-TestGit @('init', '--quiet', $source) | Out-Null
    Invoke-TestGit @('-C', $source, 'config', 'user.name', 'Updater Test') | Out-Null
    Invoke-TestGit @('-C', $source, 'config', 'user.email', 'test@example.invalid') | Out-Null
    Invoke-TestGit @('-C', $source, 'config', 'commit.gpgsign', 'false') | Out-Null
    New-Item -ItemType Directory -Path (Join-Path $source 'src\utils') -Force | Out-Null
    [IO.File]::WriteAllText((Join-Path $source 'src\utils\printutils.h'),
        "#pragma once`n`n#include <libintl.h>`n`n#include <clocale>`n#include <cstddef>`n#include <initializer_list>`n")
    Invoke-TestGit @('-C', $source, 'add', '.') | Out-Null
    Invoke-TestGit @('-C', $source, 'update-index', '--add', '--cacheinfo',
        ('160000,' + ('a' * 40) + ',submodules/manifold')) | Out-Null
    Invoke-TestGit @('-C', $source, 'commit', '--quiet', '-m', 'Initial source') | Out-Null
    Invoke-TestGit @('-C', $source, 'branch', '-M', 'master') | Out-Null
    Invoke-TestGit @('-C', $source, 'checkout', '-b', 'windows-arm64') | Out-Null
    [IO.File]::WriteAllText((Join-Path $source 'arm64.txt'), 'ARM64 changes')
    Invoke-TestGit @('-C', $source, 'add', 'arm64.txt') | Out-Null
    Invoke-TestGit @('-C', $source, 'commit', '--quiet', '-m', 'ARM64 changes') | Out-Null
    $branch = @(Invoke-TestGit @('-C', $source, 'rev-parse', 'HEAD'))[0]
    Invoke-TestGit @('init', '--bare', '--quiet', $remote) | Out-Null
    Invoke-TestGit @('-C', $source, 'push', '--quiet', $remote, 'HEAD:refs/heads/windows-arm64') | Out-Null
    Invoke-TestGit @('-C', $source, 'checkout', 'master') | Out-Null
    [IO.File]::WriteAllText((Join-Path $source 'upstream.txt'), 'Nightly changes')
    Invoke-TestGit @('-C', $source, 'add', 'upstream.txt') | Out-Null
    Invoke-TestGit @('-C', $source, 'commit', '--quiet', '-m', 'Nightly changes') | Out-Null
    $upstream = @(Invoke-TestGit @('-C', $source, 'rev-parse', 'HEAD'))[0]

    $candidate = New-NightlyCandidate $git $source $checkout $upstream $remote $log
    Assert-Test (Test-CommitAncestor $git $checkout $branch $candidate) 'Candidate retains ARM64 history'
    Assert-Test (Test-CommitAncestor $git $checkout $upstream $candidate) 'Candidate includes nightly history'
    $committedSource = Invoke-TestGit @('-C', $checkout, 'show', "${candidate}:src/utils/printutils.h")
    Assert-Test (($committedSource -join "`n") -match '#include <cstdio>') 'ARM64 source fix is committed'
    $built = [pscustomobject]@{checkout = $checkout; commit = $candidate}
    Publish-TestedSource $git $remote $root $built '2026.12.27' $upstream
    $published = @(Invoke-TestGit @("--git-dir=$remote", 'rev-parse', 'refs/heads/windows-arm64'))[0]
    $tag = "refs/tags/windows-arm64-build-2026.12.27-$($candidate.Substring(0, 12))"
    $tagged = @(Invoke-TestGit @("--git-dir=$remote", 'rev-parse', $tag))[0]
    Assert-Test ($published -ceq $candidate -and $tagged -ceq $candidate) 'Branch and tag identify the tested commit'

    Invoke-TestGit @('-C', $source, 'checkout', 'windows-arm64') | Out-Null
    [IO.File]::WriteAllText((Join-Path $source 'concurrent.txt'), 'Concurrent change')
    Invoke-TestGit @('-C', $source, 'add', 'concurrent.txt') | Out-Null
    Invoke-TestGit @('-C', $source, 'commit', '--quiet', '-m', 'Concurrent change') | Out-Null
    $concurrent = @(Invoke-TestGit @('-C', $source, 'rev-parse', 'HEAD'))[0]
    Invoke-TestGit @("--git-dir=$remote", 'fetch', '--quiet', $source,
        "${concurrent}:refs/heads/concurrent") | Out-Null
    Invoke-TestGit @("--git-dir=$remote", 'update-ref', 'refs/heads/windows-arm64', $concurrent) | Out-Null
    $failed = $false
    try { Publish-TestedSource $git $remote $root $built '2026.12.28' $upstream }
    catch { $failed = $_.Exception.Message -match 'installation was not attempted' }
    Assert-Test $failed 'A non-fast-forward push fails'
    $published = @(Invoke-TestGit @("--git-dir=$remote", 'rev-parse', 'refs/heads/windows-arm64'))[0]
    Assert-Test ($published -ceq $concurrent) 'Concurrent branch change is preserved'
    & $git "--git-dir=$remote" show-ref --verify --quiet "refs/tags/windows-arm64-build-2026.12.28-$($candidate.Substring(0, 12))"
    Assert-Test ($LASTEXITCODE -eq 1) 'Failed atomic push does not create the tag'
    Write-Host 'PASS: candidate merge and atomic source publication'
}
finally {
    Remove-Item -LiteralPath $root -Recurse -Force
}
