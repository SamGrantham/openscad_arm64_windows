function Get-OpenSCADGitHubHeaders {
    param([string]$Git)
    $prompt = $env:GIT_TERMINAL_PROMPT
    $interactive = $env:GCM_INTERACTIVE
    try {
        $env:GIT_TERMINAL_PROMPT = '0'
        $env:GCM_INTERACTIVE = 'Never'
        $credentials = @("protocol=https`nhost=github.com`n`n" | & $Git credential fill 2>$null)
        if ($LASTEXITCODE -ne 0) { throw 'GitHub credential lookup failed; sign in with Git Credential Manager.' }
        $password = @($credentials | Where-Object { $_ -like 'password=*' })
        if ($password.Count -ne 1) { throw 'No unambiguous GitHub credential is available.' }
        @{Authorization = 'Bearer ' + $password[0].Substring(9); Accept = 'application/vnd.github+json'}
    }
    finally {
        $env:GIT_TERMINAL_PROMPT = $prompt
        $env:GCM_INTERACTIVE = $interactive
    }
}

function Get-ReleaseAsset {
    param($Release, [string]$Name, [string]$Repository)
    $assets = @($Release.assets | Where-Object name -CEQ $Name)
    if ($assets.Count -ne 1 -or $assets[0].digest -cnotmatch '^sha256:[a-f0-9]{64}$' -or
        $assets[0].browser_download_url -cne "https://github.com/$Repository/releases/download/$($Release.tag_name)/$Name") {
        throw "Invalid or missing GitHub release asset: $Name"
    }
    $assets[0]
}

function Read-ReleaseJson {
    param($Asset)
    if ($Asset.size -le 0 -or $Asset.size -gt 1MB) { throw 'Release metadata exceeds its size limit.' }
    $response = Invoke-WebRequest $Asset.browser_download_url -TimeoutSec 120
    $bytes = if ($response.Content -is [byte[]]) { $response.Content } else {
        [Text.Encoding]::UTF8.GetBytes([string]$response.Content)
    }
    $hash = [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData($bytes)).ToLowerInvariant()
    if ("sha256:$hash" -cne $Asset.digest) { throw 'GitHub release metadata checksum mismatch.' }
    [Text.Encoding]::UTF8.GetString($bytes).TrimStart([char]0xfeff) | ConvertFrom-Json
}

function Get-OpenSCADARM64Release {
    param([string]$Git, [string]$Source, [string]$PushUrl, [string]$Version, [string]$Upstream)
    if ($PushUrl -cnotmatch '^https://github\.com/([A-Za-z0-9-]+/[A-Za-z0-9_.-]+)\.git$') {
        throw 'Invalid ARM64 release repository.'
    }
    $repository = $Matches[1]
    $headers = Get-OpenSCADGitHubHeaders $Git
    $api = "https://api.github.com/repos/$repository"
    for ($page = 1; $page -le 5; $page++) {
        $releases = @(Invoke-RestMethod "$api/releases?per_page=20&page=$page" -Headers $headers -TimeoutSec 60 |
            ForEach-Object { $_ })
        foreach ($release in $releases) {
            if ($release.draft -or $release.tag_name -cnotmatch
                ('^windows-arm64-build-' + [regex]::Escape($Version) + '-[0-9a-f]{12}$')) { continue }
            $metadata = Read-ReleaseJson (Get-ReleaseAsset $release 'provenance.json' $repository)
            if ($metadata.upstream_commit -cne $Upstream) { continue }
            $commit = $metadata.source_commit
            if ($commit -cnotmatch '^[0-9a-f]{40}$' -or $metadata.version -cne $Version -or
                $metadata.architecture -cne 'ARM64' -or $metadata.standalone -ne $true -or
                $release.tag_name -cne "windows-arm64-build-$Version-$($commit.Substring(0, 12))") {
                throw 'Release provenance does not identify one portable ARM64 candidate.'
            }
            $tests = @('render-cgal_cube-tests', 'render-manifold_cube-tests', 'render-stl_cube10', 'validatestl_binary_solid')
            if (@($metadata.tests_passed).Count -ne $tests.Count -or
                @($tests | Where-Object { $_ -cnotin $metadata.tests_passed }).Count) { throw 'Release build tests are incomplete.' }
            $clean = Read-ReleaseJson (Get-ReleaseAsset $release 'clean-validation.json' $repository)
            $checks = @('manifest', 'version', 'CGAL cube STL', 'Manifold cube STL', 'Qt GUI startup')
            if ($clean.result -cne 'passed' -or $clean.source_commit -cne $commit -or
                $clean.archive_sha256 -cne $metadata.archive_sha256 -or $clean.dependency_installation -ne $false -or
                @($clean.checks).Count -ne $checks.Count -or
                @($checks | Where-Object { $_ -cnotin $clean.checks }).Count) { throw 'Release clean-runtime validation is incomplete.' }
            if ($metadata.workflow_run -cnotmatch ('^https://github\.com/' + [regex]::Escape($repository) + '/actions/runs/(\d+)$')) {
                throw 'Release workflow provenance is invalid.'
            }
            $run = Invoke-RestMethod "$api/actions/runs/$($Matches[1])" -Headers $headers -TimeoutSec 60
            if ($run.status -cne 'completed' -or $run.conclusion -cne 'success' -or
                $run.path -cne '.github/workflows/windows-arm64-pilot.yml' -or $run.head_branch -cne 'windows-arm64') {
                throw 'Release workflow has not completed successfully on the ARM64 branch.'
            }
            & $Git -C $Source fetch --no-tags --no-recurse-submodules $PushUrl "refs/tags/$($release.tag_name)"
            if ($LASTEXITCODE -ne 0) { throw 'Could not fetch the published ARM64 source tag.' }
            $published = & $Git -C $Source rev-parse --verify 'FETCH_HEAD^{commit}'
            if ($LASTEXITCODE -ne 0 -or $published -cne $commit -or
                -not (Test-CommitAncestor $Git $Source $Upstream $commit)) { throw 'Release source tag does not match the tested nightly.' }
            $name = "OpenSCAD-$Version-$($commit.Substring(0, 12))-ARM64.zip"
            $asset = Get-ReleaseAsset $release $name $repository
            if ($metadata.archive_sha256 -cnotmatch '^[a-f0-9]{64}$' -or
                $asset.digest -cne "sha256:$($metadata.archive_sha256)" -or $asset.size -le 0 -or $asset.size -gt 1GB) {
                throw 'Release ZIP checksum or size is invalid.'
            }
            return [pscustomobject]@{asset = $asset; metadata = $metadata; url = $release.html_url; tag = $release.tag_name}
        }
        if ($releases.Count -lt 20) { return $null }
    }
    throw 'ARM64 release search exceeded its bounded history; inspect GitHub releases.'
}

function Receive-OpenSCADARM64Release {
    param($Release, [string]$Directory)
    $run = [IO.Path]::GetFullPath((Join-Path $Directory ('downloads\' + [guid]::NewGuid().ToString('N'))))
    New-Item -ItemType Directory -Path $run -Force | Out-Null
    $zip = Join-Path $run 'package.zip'
    Invoke-WebRequest $Release.asset.browser_download_url -OutFile $zip -TimeoutSec 900
    if ((Get-Item -LiteralPath $zip).Length -ne $Release.asset.size -or
        (Get-FileHash -LiteralPath $zip).Hash.ToLowerInvariant() -cne $Release.metadata.archive_sha256) {
        throw 'Downloaded ARM64 package checksum or size mismatch.'
    }
    $install = Join-Path $run 'install'
    $archive = [IO.Compression.ZipFile]::OpenRead($zip)
    try {
        $total = 0L
        $names = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
        if ($archive.Entries.Count -gt 30000) { throw 'ARM64 archive contains too many entries.' }
        foreach ($entry in $archive.Entries) {
            $relative = $entry.FullName.Replace('/', '\')
            $path = [IO.Path]::GetFullPath((Join-Path $install $relative))
            $total += $entry.Length
            if (-not $path.StartsWith($install + '\', [StringComparison]::OrdinalIgnoreCase) -or
                $relative.Contains(':') -or -not $names.Add($path) -or $total -gt 2GB -or
                (($entry.ExternalAttributes -shr 16) -band 0xf000) -eq 0xa000) {
                throw 'Unsafe or oversized ARM64 archive entry.'
            }
        }
    }
    finally { $archive.Dispose() }
    [IO.Compression.ZipFile]::ExtractToDirectory($zip, $install)
    $manifest = @(Get-Content -LiteralPath (Join-Path $install 'runtime-manifest.json') -Raw | ConvertFrom-Json)
    $files = Get-InstallManifest $install
    if ($manifest.Count -ne $files.Count - 1) { throw 'Downloaded package file count differs from its manifest.' }
    $seen = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    foreach ($entry in $manifest) {
        if (-not $seen.Add($entry.path) -or $entry.sha256 -cnotmatch '^[a-f0-9]{64}$' -or
            -not $files.Contains($entry.path) -or $files[$entry.path].ToLowerInvariant() -cne $entry.sha256) {
            throw "Downloaded package manifest mismatch: $($entry.path)"
        }
    }
    Assert-InstallLayout $install
    foreach ($file in (Get-ChildItem -LiteralPath $install -Recurse -File | Where-Object Extension -In '.exe', '.com', '.dll')) {
        Assert-Arm64 $file.FullName
    }
    foreach ($file in 'Qt6Core.dll', 'qt.conf', 'plugins\platforms\qwindows.dll', 'etc\fonts\fonts.conf') {
        if (-not (Test-Path -LiteralPath (Join-Path $install $file) -PathType Leaf)) { throw "Portable runtime missing: $file" }
    }
    [pscustomobject]@{path = $install; commit = $Release.metadata.source_commit; url = $Release.url}
}
