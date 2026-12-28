[CmdletBinding()]
param(
    [ValidatePattern('^$|^\d{4}\.\d{2}\.\d{2}$')]
    [string]$Version
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
if ($env:GITHUB_ACTIONS -ne 'true' -or
    [Runtime.InteropServices.RuntimeInformation]::OSArchitecture -ne 'Arm64') {
    throw 'This pilot requires a GitHub-hosted Windows ARM64 runner.'
}

$root = Split-Path -Parent $PSScriptRoot
Set-Location -LiteralPath $root
$log = Join-Path $root 'pilot-build.log'
function Invoke-Native {
    param([string]$File, [string[]]$Arguments)
    & $File @Arguments 2>&1 | Tee-Object -FilePath $log -Append | Out-Host
    if ($LASTEXITCODE -ne 0) { throw "$File failed with exit code $LASTEXITCODE. See $log" }
}

function Assert-Arm64 {
    param([string]$Path)
    $reader = [IO.BinaryReader]::new([IO.File]::OpenRead($Path))
    try {
        if ($reader.ReadUInt16() -ne 0x5a4d) { throw "Not a PE executable: $Path" }
        $reader.BaseStream.Position = 0x3c
        $offset = $reader.ReadInt32()
        if ($offset -lt 0 -or $offset -gt $reader.BaseStream.Length - 6) { throw "Invalid PE header: $Path" }
        $reader.BaseStream.Position = $offset
        if ($reader.ReadUInt32() -ne 0x4550 -or $reader.ReadUInt16() -ne 0xaa64) {
            throw "Not native ARM64: $Path"
        }
    }
    finally { $reader.Dispose() }
}

. (Join-Path $PSScriptRoot 'get-published-nightly.ps1')
$nightly = Get-PublishedNightly
if ($Version -and $Version -cne $nightly.version) { throw 'Requested version does not match the published nightly.' }
$Version = $nightly.version
$startingCommit = & git rev-parse HEAD
if ($LASTEXITCODE -ne 0) { throw 'Cannot resolve starting ARM64 branch revision.' }
Invoke-Native 'git' @('fetch', '--no-tags', '--no-recurse-submodules', 'https://github.com/openscad/openscad.git', 'master')
$upstream = & git rev-parse --verify "$($nightly.commit)^{commit}"
if ($LASTEXITCODE -ne 0 -or $upstream -cnotmatch '^[0-9a-f]{40}$') { throw 'Cannot resolve published nightly source.' }
& git merge-base --is-ancestor $upstream FETCH_HEAD
if ($LASTEXITCODE -ne 0) { throw 'Published nightly is not on upstream master.' }
$previousUpstream = & git merge-base HEAD FETCH_HEAD
if ($LASTEXITCODE -ne 0) { throw 'Cannot resolve current ARM64 upstream base.' }
& git merge-base --is-ancestor $previousUpstream $upstream
if ($LASTEXITCODE -ne 0) { throw 'Published nightly would downgrade or rewrite the ARM64 branch.' }
Invoke-Native 'git' @('config', 'user.name', 'github-actions[bot]')
Invoke-Native 'git' @('config', 'user.email', '41898282+github-actions[bot]@users.noreply.github.com')
Invoke-Native 'git' @('merge', '--no-ff', '--no-commit', $upstream)
& git rev-parse --verify -q MERGE_HEAD 2>$null | Out-Null
if ($LASTEXITCODE -eq 0) {
    Invoke-Native 'git' @('commit', '-m', "Merge published nightly $Version for ARM64",
        '-m', "Upstream: $upstream`n`nCo-authored-by: Copilot <223556219+Copilot@users.noreply.github.com>")
}
Invoke-Native 'git' @('submodule', 'update', '--init', '--recursive', '--jobs', '4')
$commit = & git rev-parse HEAD
if ($LASTEXITCODE -ne 0 -or $commit -cnotmatch '^[0-9a-f]{40}$') { throw 'Cannot resolve tested candidate.' }
if ($env:GITHUB_EVENT_NAME -eq 'schedule') {
    $tag = "windows-arm64-build-$Version-$($commit.Substring(0, 12))"
    $existing = & gh release list --repo $env:GITHUB_REPOSITORY --limit 100 --json tagName,isDraft --jq '.[] | select(.isDraft == false) | .tagName'
    if ($LASTEXITCODE -ne 0) { throw 'Cannot check existing ARM64 releases.' }
    if ($tag -cin $existing) {
        Add-Content -LiteralPath $env:GITHUB_OUTPUT -Value 'skipped=true'
        Write-Output 'This ARM64 candidate already has a published release; no rebuild needed.'
        return
    }
}

$release = Invoke-RestMethod 'https://api.github.com/repos/msys2/msys2-installer/releases/tags/nightly-x86_64'
$assets = @($release.assets | Where-Object name -CEQ 'msys2-arm64-latest.exe')
if ($assets.Count -ne 1 -or $assets[0].digest -cnotmatch '^sha256:([a-f0-9]{64})$') {
    throw 'Cannot identify a checksummed native MSYS2 ARM64 installer.'
}
$installerHash = $Matches[1]
$installer = Join-Path $env:RUNNER_TEMP 'msys2-arm64.exe'
Invoke-WebRequest $assets[0].browser_download_url -OutFile $installer -TimeoutSec 300
if ((Get-FileHash $installer).Hash.ToLowerInvariant() -cne $installerHash) {
    throw 'MSYS2 installer checksum mismatch.'
}
Assert-Arm64 $installer
$msys = Join-Path $env:RUNNER_TEMP 'openscad-msys64'
$process = Start-Process -FilePath $installer -ArgumentList @('in', '--confirm-command',
    '--accept-messages', '--root', $msys) -Wait -PassThru
if ($process.ExitCode -ne 0) { throw "MSYS2 installation failed: $($process.ExitCode)" }
$bash = Join-Path $msys 'usr\bin\bash.exe'
if (-not (Test-Path -LiteralPath $bash -PathType Leaf)) { throw 'MSYS2 Bash helper is missing.' }
$env:MSYSTEM = 'CLANGARM64'
$env:CHERE_INVOKING = '1'
Invoke-Native $bash @('-lc', 'pacman --noconfirm -Syu')
Invoke-Native $bash @('-lc', 'pacman --noconfirm -Syu')
Invoke-Native $bash @('-lc', 'env -u GITHUB_RUN_ID bash scripts/msys2-install-dependencies.sh')
$bin = Join-Path $msys 'clangarm64\bin'
$env:PATH = "$bin;$(Join-Path $msys 'usr\bin');$env:PATH"
Assert-Arm64 (Join-Path $bin 'clang++.exe')
Assert-Arm64 (Join-Path $bin 'Qt6Core.dll')

foreach ($module in 'Clipper2', 'manifold') {
    $patch = Join-Path $root "scripts\windows-arm64-$($module.ToLowerInvariant()).patch"
    $directory = Join-Path $root "submodules\$module"
    & git -C $directory apply --check $patch 2>$null
    if ($LASTEXITCODE -eq 0) {
        Invoke-Native 'git' @('-C', $directory, 'apply', $patch)
    }
    else {
        & git -C $directory apply --reverse --check $patch 2>$null
        if ($LASTEXITCODE -ne 0) { throw "ARM64 patch no longer applies: $module" }
    }
}

$build = Join-Path $root 'build-arm64'
$install = Join-Path $build 'install'
Invoke-Native (Join-Path $bin 'cmake.exe') @('-S', $root, '-B', $build, '-G', 'Ninja',
    '-DCMAKE_BUILD_TYPE=Release', '-DEXPERIMENTAL=ON', '-DSNAPSHOT=ON',
    "-DOPENSCAD_VERSION=$Version", "-DOPENSCAD_COMMIT=$commit")
Invoke-Native (Join-Path $bin 'cmake.exe') @('--build', $build, '--parallel', '4')
Copy-Item (Join-Path $build 'winconsole\openscad.com') (Join-Path $build 'openscad.com')
$mesaHash = '90145336fa754b454938318b8f2d9f58cc121ec7f27eed25eb4da387bad26ca8'
$mesa = Join-Path $env:RUNNER_TEMP 'mesa-llvmpipe-arm64.7z'
Invoke-WebRequest 'https://github.com/mmozeiko/build-mesa/releases/download/26.3.3/mesa-llvmpipe-arm64-26.3.3.7z' `
    -OutFile $mesa -TimeoutSec 300
if ((Get-FileHash $mesa).Hash.ToLowerInvariant() -cne $mesaHash) { throw 'Mesa archive checksum mismatch.' }
Invoke-Native 'C:\Program Files\7-Zip\7z.exe' @('x', $mesa, "-o$build", '-y')
Assert-Arm64 (Join-Path $build 'opengl32.dll')
$env:GALLIUM_DRIVER = 'llvmpipe'
$tests = @('render-cgal_cube-tests', 'render-manifold_cube-tests', 'render-stl_cube10', 'validatestl_binary_solid')
foreach ($test in $tests) {
    Invoke-Native (Join-Path $bin 'ctest.exe') @('--test-dir', $build, '--output-on-failure',
        '--no-tests=error', '-R', "^$test$")
}
Invoke-Native (Join-Path $bin 'cmake.exe') @('--install', $build, '--prefix', $install)
Copy-Item (Join-Path $build 'openscad.com') (Join-Path $install 'openscad.com')
Assert-Arm64 (Join-Path $install 'openscad.exe')
Assert-Arm64 (Join-Path $install 'openscad.com')
$reported = & (Join-Path $install 'openscad.com') --version 2>&1 | Out-String
if ($LASTEXITCODE -ne 0 -or $reported -notmatch ('OpenSCAD version ' + [regex]::Escape($Version))) {
    throw 'Built executable did not report the expected version.'
}
& (Join-Path $PSScriptRoot 'package-windows-arm64.ps1') -Install $install `
    -Toolchain (Join-Path $msys 'clangarm64') -Log $log

$artifacts = Join-Path $root 'pilot-artifacts'
New-Item -ItemType Directory -Path $artifacts | Out-Null
$zip = Join-Path $artifacts "OpenSCAD-$Version-$($commit.Substring(0, 12))-ARM64.zip"
[IO.Compression.ZipFile]::CreateFromDirectory($install, $zip)
if ($commit -cne $startingCommit) {
    Invoke-Native 'git' @('bundle', 'create', (Join-Path $artifacts 'candidate.bundle'), 'HEAD', "^$startingCommit")
}
$hash = (Get-FileHash $zip).Hash.ToLowerInvariant()
[IO.File]::WriteAllText("$zip.sha256", "$hash  $([IO.Path]::GetFileName($zip))`n")
@{
    version = $Version
    source_commit = $commit
    upstream_commit = $upstream
    architecture = 'ARM64'
    tests_passed = $tests
    archive_sha256 = $hash
    msys2_installer_sha256 = $installerHash
    test_renderer = 'Mesa 26.3.3 ARM64 llvmpipe'
    mesa_archive_sha256 = $mesaHash
    workflow_run = "https://github.com/$env:GITHUB_REPOSITORY/actions/runs/$env:GITHUB_RUN_ID"
    standalone = $true
    runtime_requirement = 'Windows ARM64; bundled DLLs, Qt plugins, and font configuration.'
    clean_machine_validation = 'Required in the separate clean-runtime job before use.'
} | ConvertTo-Json -Depth 4 | Set-Content (Join-Path $artifacts 'provenance.json') -Encoding utf8
& $bash -lc 'pacman -Q' | Set-Content (Join-Path $artifacts 'packages.txt') -Encoding utf8
if ($LASTEXITCODE -ne 0) { throw 'Could not record dependency package versions.' }
Add-Content -LiteralPath $env:GITHUB_OUTPUT -Value @("candidate=$commit", "version=$Version", 'skipped=false')
Write-Output "Pilot build and validation passed: $zip"
