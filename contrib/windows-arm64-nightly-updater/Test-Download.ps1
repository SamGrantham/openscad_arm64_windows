$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'Update-OpenSCADNightly.ps1') -LibraryOnly

function Assert-Test {
    param([bool]$Condition, [string]$Message)
    if (-not $Condition) { throw "FAIL: $Message" }
}
function Assert-Throws {
    param([scriptblock]$Action, [string]$Pattern)
    $failure = $null
    try { & $Action } catch { $failure = $_ }
    Assert-Test ($null -ne $failure -and $failure.Exception.Message -match $Pattern) "Expected error: $Pattern"
}
$root = Join-Path ([IO.Path]::GetTempPath()) ('OpenSCADDownload-test-' + [guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path $root | Out-Null
try {
    $repository = 'example/openscad'
    $commit = 'e' * 40
    $upstream = 'a' * 40
    $version = '2026.12.27'
    $tag = "windows-arm64-build-$version-$($commit.Substring(0, 12))"
    $script:metadata = [pscustomobject]@{
        version = $version; source_commit = $commit; upstream_commit = $upstream
        architecture = 'ARM64'; standalone = $true
        tests_passed = @('render-cgal_cube-tests', 'render-manifold_cube-tests', 'render-stl_cube10', 'validatestl_binary_solid')
        archive_sha256 = ('f' * 64); workflow_run = "https://github.com/$repository/actions/runs/123"
    }
    $script:clean = [pscustomobject]@{
        result = 'passed'; source_commit = $commit; archive_sha256 = $script:metadata.archive_sha256
        dependency_installation = $false
        checks = @('manifest', 'version', 'CGAL cube STL', 'Manifold cube STL', 'Qt GUI startup')
    }
    $script:run = [pscustomobject]@{
        status = 'completed'; conclusion = 'success'; path = '.github/workflows/windows-arm64-pilot.yml'; head_branch = 'windows-arm64'
    }
    $script:assets = @{}
    function New-TestAsset {
        param([string]$Name, [byte[]]$Bytes)
        $hash = [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData($Bytes)).ToLowerInvariant()
        $script:assets[$Name] = $Bytes
        [pscustomobject]@{name = $Name; size = $Bytes.Length; digest = "sha256:$hash"
            browser_download_url = "https://github.com/$repository/releases/download/$tag/$Name"}
    }
    function Update-TestRelease {
        $script:release = [pscustomobject]@{
            draft = $false; tag_name = $tag; html_url = "https://github.com/$repository/releases/tag/$tag"
            assets = @(
                New-TestAsset 'provenance.json' ([Text.Encoding]::UTF8.GetBytes(($script:metadata | ConvertTo-Json -Depth 4)))
                New-TestAsset 'clean-validation.json' ([Text.Encoding]::UTF8.GetBytes(($script:clean | ConvertTo-Json -Depth 4)))
                [pscustomobject]@{name = "OpenSCAD-$version-$($commit.Substring(0, 12))-ARM64.zip"
                    size = $script:zipSize; digest = "sha256:$($script:metadata.archive_sha256)"
                    browser_download_url = "https://github.com/$repository/releases/download/$tag/OpenSCAD-$version-$($commit.Substring(0, 12))-ARM64.zip"}
            )
        }
    }
    function Get-OpenSCADGitHubHeaders { @{} }
    function Test-CommitAncestor { $true }
    function Invoke-RestMethod {
        param($Uri, $Headers, $TimeoutSec)
        if ($Uri -match '/actions/runs/') { return $script:run }
        Write-Output -NoEnumerate @($script:release,
            [pscustomobject]@{draft = $false; tag_name = 'windows-arm64-build-2026.12.26-aaaaaaaaaaaa'})
    }
    function Invoke-WebRequest {
        param($Uri, $OutFile, $TimeoutSec)
        if ($OutFile) { Copy-Item -LiteralPath $script:zip -Destination $OutFile; return }
        $name = ($Uri -split '/')[-1]
        [pscustomobject]@{Content = $script:assets[$name]}
    }
    $git = Join-Path $root 'git.cmd'
    [IO.File]::WriteAllText($git, "@echo off`nif `"%3`"==`"rev-parse`" echo $commit`nexit /b 0`n")
    $package = Join-Path $root 'package'
    New-Item -ItemType Directory -Path $package | Out-Null
    foreach ($name in 'color-schemes', 'examples', 'fonts', 'libraries', 'locale', 'shaders', 'templates',
        'plugins\platforms', 'etc\fonts') {
        New-Item -ItemType Directory -Path (Join-Path $package $name) -Force | Out-Null
    }
    $bytes = [byte[]]::new(128)
    $bytes[0] = 0x4d; $bytes[1] = 0x5a; $bytes[0x3c] = 0x40
    $bytes[0x40] = 0x50; $bytes[0x41] = 0x45; $bytes[0x44] = 0x64; $bytes[0x45] = 0xaa
    foreach ($name in 'openscad.exe', 'openscad.com', 'Qt6Core.dll', 'plugins\platforms\qwindows.dll') {
        [IO.File]::WriteAllBytes((Join-Path $package $name), $bytes)
    }
    foreach ($name in 'qt.conf', 'run-openscad-arm64.cmd', 'etc\fonts\fonts.conf') {
        [IO.File]::WriteAllText((Join-Path $package $name), 'fixture')
    }
    $manifest = @(Get-ChildItem -LiteralPath $package -Recurse -File | ForEach-Object {
        @{path = [IO.Path]::GetRelativePath($package, $_.FullName); sha256 = (Get-FileHash $_.FullName).Hash.ToLowerInvariant()}
    })
    Write-UpdaterJson (Join-Path $package 'runtime-manifest.json') $manifest
    $script:zip = Join-Path $root 'package.zip'
    [IO.Compression.ZipFile]::CreateFromDirectory($package, $script:zip)
    $script:metadata.archive_sha256 = (Get-FileHash $script:zip).Hash.ToLowerInvariant()
    $script:clean.archive_sha256 = $script:metadata.archive_sha256
    $script:zipSize = (Get-Item $script:zip).Length
    Update-TestRelease
    $found = Get-OpenSCADARM64Release $git $root "https://github.com/$repository.git" $version $upstream
    Assert-Test ($found.metadata.source_commit -ceq $commit) 'Selects validated release matching nightly source'
    $download = Receive-OpenSCADARM64Release $found $root
    Assert-Test (Test-Path (Join-Path $download.path 'openscad.exe')) 'Verifies and extracts the portable package'
    $script:run.conclusion = 'failure'
    Assert-Throws { Get-OpenSCADARM64Release $git $root "https://github.com/$repository.git" $version $upstream } 'workflow has not completed successfully'
    $script:run.conclusion = 'success'
    $script:clean.result = 'failed'
    Update-TestRelease
    Assert-Throws { Get-OpenSCADARM64Release $git $root "https://github.com/$repository.git" $version $upstream } 'clean-runtime validation'
    $script:clean.result = 'passed'
    $script:clean.checks[4] = 'manifest'
    Update-TestRelease
    Assert-Throws { Get-OpenSCADARM64Release $git $root "https://github.com/$repository.git" $version $upstream } 'clean-runtime validation'
    $script:clean.checks[4] = 'Qt GUI startup'
    $script:metadata.upstream_commit = 'b' * 40
    Update-TestRelease
    Assert-Test ($null -eq (Get-OpenSCADARM64Release $git $root "https://github.com/$repository.git" $version $upstream)) 'Does not select a different nightly revision'
    $script:metadata.upstream_commit = $upstream
    Update-TestRelease
    [IO.File]::AppendAllText($script:zip, 'tampered')
    Assert-Throws { Receive-OpenSCADARM64Release $found $root } 'checksum or size mismatch'
    $unsafe = Join-Path $root 'unsafe.zip'
    $archive = [IO.Compression.ZipFile]::Open($unsafe, [IO.Compression.ZipArchiveMode]::Create)
    try { [void]$archive.CreateEntry('../escape.txt') } finally { $archive.Dispose() }
    $script:zip = $unsafe
    $found.asset.size = (Get-Item $unsafe).Length
    $found.metadata.archive_sha256 = (Get-FileHash $unsafe).Hash.ToLowerInvariant()
    Assert-Throws { Receive-OpenSCADARM64Release $found $root } 'Unsafe or oversized'
    Assert-Test (-not (Test-Path (Join-Path $root 'escape.txt'))) 'Unsafe archive cannot escape extraction directory'
    Write-Host 'PASS: validated release selection, portable download, workflow rejection, checksums and archive safety'
}
finally { Remove-Item -LiteralPath $root -Recurse -Force }
