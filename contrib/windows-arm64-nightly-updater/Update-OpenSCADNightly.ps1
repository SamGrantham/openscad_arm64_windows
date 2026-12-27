[CmdletBinding()]
param(
    [string]$SourceDirectory = 'C:\src\openscad_arm64_windows',
    [string]$StateDirectory = (Join-Path $env:LOCALAPPDATA 'OpenSCADNightlyUpdater'),
    [switch]$CheckOnly,
    [switch]$ValidateOnly,
    [string]$InitializeInstalledCommit,
    [switch]$PublishSource,
    [switch]$LibraryOnly
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
$updaterLibraryOnly = $LibraryOnly
$updaterSourceDirectory = $SourceDirectory
. (Join-Path $PSScriptRoot 'Get-OpenSCADNightly.ps1') -LibraryOnly
$LibraryOnly = $updaterLibraryOnly
$SourceDirectory = $updaterSourceDirectory

function Write-UpdaterJson {
    param([string]$Path, $Value)
    $temporary = "$Path.$([guid]::NewGuid().ToString('N')).tmp"
    [IO.File]::WriteAllText($temporary, (ConvertTo-Json -InputObject $Value -Depth 12),
        [Text.UTF8Encoding]::new($false))
    [IO.File]::Move($temporary, $Path, $true)
}

function Write-UpdaterEvent {
    param([string]$Directory, [string]$Event, $Details)
    $record = @{time = [datetime]::UtcNow.ToString('o'); event = $Event; details = $Details}
    Add-Content -LiteralPath (Join-Path $Directory 'updater.jsonl') `
        -Value ($record | ConvertTo-Json -Depth 12 -Compress) -Encoding utf8
}

function Add-UpdaterNotice {
    param([string]$Directory, [string]$Message)
    $path = Join-Path $Directory 'notices.json'
    $notices = @(if (Test-Path -LiteralPath $path) {
        Get-Content -LiteralPath $path -Raw | ConvertFrom-Json
    })
    if ($Message -cnotin @($notices | ForEach-Object { $_.message })) {
        $notices += @{time = [datetime]::UtcNow.ToString('o'); message = $Message}
        Write-UpdaterJson $path @($notices)
    }
}

function Show-UpdaterNotices {
    param([string]$Directory)
    $path = Join-Path $Directory 'notices.json'
    if (-not (Test-Path -LiteralPath $path)) { return }
    $notices = @(Get-Content -LiteralPath $path -Raw | ConvertFrom-Json)
    if ($notices.Count -eq 0) { return }
    $shell = New-Object -ComObject WScript.Shell
    try {
        $message = ($notices | ForEach-Object { $_.message }) -join "`r`n`r`n"
        $answer = $shell.Popup("$message`r`n`r`nDetails: $Directory", 45, 'OpenSCAD ARM64 updater', 48)
        if ($answer -ne -1) { Write-UpdaterJson $path @() }
    }
    finally { [void][Runtime.InteropServices.Marshal]::FinalReleaseComObject($shell) }
}

function Get-GitPath {
    $command = Get-Command git.exe -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($command) { return $command.Source }
    $path = Join-Path $env:LOCALAPPDATA 'Programs\Git\cmd\git.exe'
    if (-not (Test-Path -LiteralPath $path)) { throw 'Git executable not found.' }
    $path
}

function Get-OpenSCADProcesses {
    @(Get-Process -Name 'openscad' -ErrorAction SilentlyContinue)
}

function Assert-Arm64 {
    param([string]$Path)
    $stream = [IO.File]::OpenRead($Path)
    $reader = [IO.BinaryReader]::new($stream)
    try {
        if ($reader.ReadUInt16() -ne 0x5A4D) { throw 'Executable is not a Windows PE binary.' }
        $stream.Position = 0x3c
        $offset = $reader.ReadInt32()
        if ($offset -lt 0 -or $offset -gt $stream.Length - 6) { throw 'Invalid PE header offset.' }
        $stream.Position = $offset
        if ($reader.ReadUInt32() -ne 0x4550 -or $reader.ReadUInt16() -ne 0xAA64) {
            throw 'Executable is not native Windows ARM64.'
        }
    }
    finally { $reader.Dispose() }
}

function Invoke-Checked {
    param([string]$File, [string[]]$Arguments, [string]$Log)
    & $File @Arguments 2>&1 | Tee-Object -FilePath $Log -Append | Out-Host
    if ($LASTEXITCODE -ne 0) { throw "$([IO.Path]::GetFileName($File)) failed with exit code $LASTEXITCODE. See $Log" }
}

function Resolve-Commit {
    param([string]$Git, [string]$Directory, [string]$Commit)
    if ($Commit -cne 'HEAD' -and $Commit -cnotmatch '^[0-9a-f]{7,40}$') {
        throw 'Invalid commit identifier.'
    }
    $full = & $Git -C $Directory rev-parse --verify "$Commit^{commit}" 2>$null
    if ($LASTEXITCODE -ne 0 -or $full -cnotmatch '^[0-9a-f]{40}$') {
        throw "Cannot resolve one source commit: $Commit"
    }
    $full
}

function Test-CommitAncestor {
    param([string]$Git, [string]$Directory, [string]$Ancestor, [string]$Descendant)
    & $Git -C $Directory merge-base --is-ancestor $Ancestor $Descendant
    if ($LASTEXITCODE -eq 0) { return $true }
    if ($LASTEXITCODE -eq 1) { return $false }
    throw 'Unable to compare source commits.'
}

function Initialize-InstalledState {
    param([string]$Git, [string]$Source, [string]$Install, [string]$Directory, [string]$Commit)
    $statePath = Join-Path $Directory 'state.json'
    if (Test-Path -LiteralPath $statePath) { throw 'Installed state already exists; refusing to overwrite it.' }
    $installed = Join-Path $Install 'openscad.exe'
    $built = Join-Path $Source 'build-arm64\install\openscad.exe'
    Assert-Arm64 $installed
    Assert-Arm64 (Join-Path $Install 'openscad.com')
    if ((Get-FileHash -LiteralPath $installed).Hash -cne (Get-FileHash -LiteralPath $built).Hash) {
        throw 'Installed executable does not match the existing local build.'
    }
    if ((Get-FileHash -LiteralPath (Join-Path $Install 'openscad.com')).Hash -cne
        (Get-FileHash -LiteralPath (Join-Path $Source 'build-arm64\install\openscad.com')).Hash) {
        throw 'Installed console launcher does not match the existing local build.'
    }
    $head = Resolve-Commit $Git $Source 'HEAD'
    $revision = Resolve-Commit $Git $Source $Commit
    if (-not (Test-CommitAncestor $Git $Source $revision $head)) {
        throw 'The specified upstream revision is not included in the local build source.'
    }
    $base = & $Git -C $Source merge-base $head refs/remotes/upstream/master
    if ($LASTEXITCODE -ne 0 -or $base -cne $revision) {
        throw 'The specified revision is not the local build source upstream merge base.'
    }
    $oldPath = $env:PATH
    try {
        $env:PATH = "C:\msys64\clangarm64\bin;C:\msys64\usr\bin;$oldPath"
        $info = & (Join-Path $Install 'openscad.com') --info 2>&1 | Out-String
        if ($LASTEXITCODE -ne 0 -or $info -notmatch 'OpenSCAD Version: (\d{4}\.\d{2}\.\d{2}) \(git ([0-9a-f]+)\)') {
            throw 'Cannot determine the installed build revision and version.'
        }
        $version = $Matches[1]
        $embedded = Resolve-Commit $Git $Source $Matches[2]
        if ($embedded -cne $head) { throw 'Installed build revision does not match the current source HEAD.' }
    }
    finally { $env:PATH = $oldPath }
    $state = [ordered]@{
        upstream_commit = $revision; version = $version
        executable_sha256 = (Get-FileHash -LiteralPath $installed).Hash
        initialized_at = [datetime]::UtcNow.ToString('o')
    }
    Write-UpdaterJson $statePath $state
    Write-UpdaterEvent $Directory 'initialized' $state
}

function Apply-BuildPatch {
    param([string]$Git, [string]$Directory, [string]$Patch, [string]$Log)
    & $Git -C $Directory apply --check $Patch 2>$null
    if ($LASTEXITCODE -eq 0) {
        Invoke-Checked $Git @('-C', $Directory, 'apply', $Patch) $Log
        return
    }
    & $Git -C $Directory apply --reverse --check $Patch 2>$null
    if ($LASTEXITCODE -ne 0) { throw "ARM64 patch no longer applies cleanly: $Patch" }
}

function Copy-BuildConsole {
    param([string]$Build)
    $console = Join-Path $Build 'winconsole\openscad.com'
    if (-not (Test-Path -LiteralPath $console -PathType Leaf)) {
        throw "Built console launcher not found: $console"
    }
    Copy-Item -LiteralPath $console -Destination (Join-Path $Build 'openscad.com')
}

function Build-Nightly {
    param([string]$Git, [string]$Source, [string]$Directory, [string]$Commit, [string]$Version)
    $id = [datetime]::UtcNow.ToString('yyyyMMddTHHmmssfffZ') + '-' + [guid]::NewGuid().ToString('N').Substring(0, 8)
    $run = Join-Path $Directory "runs\$id"
    $checkout = Join-Path $run 'source'
    $build = Join-Path $run 'build'
    $output = Join-Path $run 'install'
    $log = Join-Path $run 'build.log'
    New-Item -ItemType Directory -Path $run -Force | Out-Null
    $oldPath = $env:PATH
    $oldSystem = $env:MSYSTEM
    try {
        $env:PATH = "C:\msys64\clangarm64\bin;C:\msys64\usr\bin;$([IO.Path]::GetDirectoryName($Git));$oldPath"
        $env:MSYSTEM = 'CLANGARM64'
        $cmake = 'C:\msys64\clangarm64\bin\cmake.exe'
        $ctest = 'C:\msys64\clangarm64\bin\ctest.exe'
        foreach ($tool in @($cmake, $ctest, 'C:\msys64\clangarm64\bin\ninja.exe')) {
            if (-not (Test-Path -LiteralPath $tool)) { throw "Required ARM64 build tool not found: $tool" }
        }
        Assert-Arm64 'C:\msys64\clangarm64\bin\Qt6Core.dll'
        Invoke-Checked $Git @('-c', 'core.longpaths=true', 'clone', '--shared', '--no-checkout', '--', $Source, $checkout) $log
        Invoke-Checked $Git @('-C', $checkout, 'checkout', '--detach', $Commit) $log
        Invoke-Checked $Git @('-C', $checkout, 'submodule', 'update', '--init', '--recursive', '--jobs', '4') $log
        Apply-BuildPatch $Git $checkout (Join-Path $PSScriptRoot 'patches\printutils.patch') $log
        Apply-BuildPatch $Git (Join-Path $checkout 'submodules\Clipper2') (Join-Path $PSScriptRoot 'patches\clipper2.patch') $log
        Apply-BuildPatch $Git (Join-Path $checkout 'submodules\manifold') (Join-Path $PSScriptRoot 'patches\manifold.patch') $log
        Invoke-Checked $cmake @('-S', $checkout, '-B', $build, '-G', 'Ninja', '-DCMAKE_BUILD_TYPE=Release',
            '-DEXPERIMENTAL=ON', '-DSNAPSHOT=ON', "-DOPENSCAD_VERSION=$Version", "-DOPENSCAD_COMMIT=$Commit") $log
        Invoke-Checked $cmake @('--build', $build, '--parallel', '6') $log
        Copy-BuildConsole $build
        foreach ($test in @('render-cgal_cube-tests', 'render-manifold_cube-tests', 'render-stl_cube10', 'validatestl_binary_solid')) {
            Invoke-Checked $ctest @('--test-dir', $build, '--output-on-failure', '--no-tests=error', '-R', "^$test$") $log
        }
        Invoke-Checked $cmake @('--install', $build, '--prefix', $output) $log
        Copy-Item -LiteralPath (Join-Path $PSScriptRoot 'run-openscad-arm64.cmd') -Destination $output
        Assert-Arm64 (Join-Path $output 'openscad.exe')
        Assert-Arm64 (Join-Path $output 'openscad.com')
        $result = & (Join-Path $output 'openscad.com') --version 2>&1 | Out-String
        if ($LASTEXITCODE -ne 0 -or $result -notmatch ('OpenSCAD version ' + [regex]::Escape($Version))) {
            throw 'Built application did not report the expected nightly version.'
        }
        [pscustomobject]@{path = $output; log = $log; run = $run}
    }
    finally {
        $env:PATH = $oldPath
        $env:MSYSTEM = $oldSystem
    }
}

function Get-InstallManifest {
    param([string]$Directory)
    $root = [IO.Path]::GetFullPath($Directory).TrimEnd('\')
    $result = [ordered]@{}
    $queue = [Collections.Generic.Queue[string]]::new()
    $queue.Enqueue($root)
    while ($queue.Count) {
        $folder = $queue.Dequeue()
        foreach ($item in (Get-ChildItem -LiteralPath $folder -Force)) {
            $relative = [IO.Path]::GetRelativePath($root, $item.FullName)
            if ($item.Attributes -band [IO.FileAttributes]::ReparsePoint) {
                throw "Refusing an installation reparse point: $relative"
            }
            if ($item.PSIsContainer) { $queue.Enqueue($item.FullName) }
            else { $result[$relative] = (Get-FileHash -LiteralPath $item.FullName).Hash }
        }
    }
    $result
}

function Assert-InstallCopy {
    param([System.Collections.IDictionary]$Before, [System.Collections.IDictionary]$After)
    if ($Before.Count -ne $After.Count) { throw 'Staged installation file count differs from the validated build.' }
    foreach ($key in $Before.Keys) {
        if (-not $After.Contains($key) -or $Before[$key] -cne $After[$key]) {
            throw "Staged installation differs from the validated build: $key"
        }
    }
}

function Assert-InstallLayout {
    param([string]$Directory)
    foreach ($name in @('openscad.exe', 'openscad.com', 'run-openscad-arm64.cmd')) {
        if (-not (Test-Path -LiteralPath (Join-Path $Directory $name) -PathType Leaf)) {
            throw "Required installed file is missing: $name"
        }
    }
    foreach ($name in @('color-schemes', 'examples', 'fonts', 'libraries', 'locale', 'shaders', 'templates')) {
        if (-not (Test-Path -LiteralPath (Join-Path $Directory $name) -PathType Container)) {
            throw "Required installed resource directory is missing: $name"
        }
    }
}

function Install-Nightly {
    param([string]$Build, [string]$Install, [string]$Directory, $State, [string]$ExpectedInstalledHash)
    $parent = Split-Path -Parent $Install
    $id = [guid]::NewGuid().ToString('N')
    $staging = Join-Path $parent "OpenSCAD Nightly ARM64.staging-$id"
    $backup = Join-Path $parent "OpenSCAD Nightly ARM64.backup-$id"
    $failed = Join-Path $parent "OpenSCAD Nightly ARM64.failed-$id"
    $latch = Join-Path $Directory 'needs-attention.json'
    if (@(Get-OpenSCADProcesses).Count) { throw 'OpenSCAD is running; installation cancelled.' }
    $manifest = Get-InstallManifest $Build
    New-Item -ItemType Directory -Path $staging | Out-Null
    foreach ($item in (Get-ChildItem -LiteralPath $Build -Force)) {
        Copy-Item -LiteralPath $item.FullName -Destination $staging -Recurse -Force
    }
    Assert-InstallCopy $manifest (Get-InstallManifest $staging)
    Assert-InstallLayout $staging
    $newExe = Join-Path $staging 'openscad.exe'
    Assert-Arm64 $newExe
    Assert-Arm64 (Join-Path $staging 'openscad.com')
    if ((Get-FileHash -LiteralPath $newExe).Hash -cne $State.executable_sha256) {
        throw 'Staged executable does not match the validated build.'
    }
    if (@(Get-OpenSCADProcesses).Count) { throw 'OpenSCAD opened during staging; installation cancelled.' }
    if ((Get-FileHash -LiteralPath (Join-Path $Install 'openscad.exe')).Hash -cne $ExpectedInstalledHash) {
        throw 'Installed executable changed during the build; installation cancelled.'
    }
    Write-UpdaterJson $latch @{reason = 'Installation in progress or interrupted'; backup = $backup; staging = $staging; failed = $failed}
    $oldMoved = $false
    $newMoved = $false
    try {
        [IO.Directory]::Move($Install, $backup)
        $oldMoved = $true
        [IO.Directory]::Move($staging, $Install)
        $newMoved = $true
        if ((Get-FileHash -LiteralPath (Join-Path $Install 'openscad.exe')).Hash -cne $State.executable_sha256) {
            throw 'Installed executable differs from the validated build.'
        }
        Write-UpdaterJson (Join-Path $Directory 'state.json') $State
        Remove-Item -LiteralPath $latch
    }
    catch {
        if ($newMoved) { [IO.Directory]::Move($Install, $failed) }
        if ($oldMoved) { [IO.Directory]::Move($backup, $Install) }
        throw
    }
    $backup
}

function Get-OpenSCADDesktop {
    [Environment]::GetFolderPath('DesktopDirectory')
}

function Update-OpenSCADDesktopShortcut {
    param([string]$Desktop, [string]$Install, [string]$Source)
    if (-not (Test-Path -LiteralPath $Desktop -PathType Container)) {
        throw "Desktop directory not found: $Desktop"
    }
    $path = Join-Path $Desktop 'OpenSCAD.lnk'
    $launcher = Join-Path $Install 'run-openscad-arm64.cmd'
    $exe = Join-Path $Install 'openscad.exe'
    foreach ($file in @($launcher, $exe)) {
        if (-not (Test-Path -LiteralPath $file -PathType Leaf)) { throw "Shortcut target missing: $file" }
    }
    $temporary = Join-Path $Desktop ("OpenSCAD.$([guid]::NewGuid().ToString('N')).tmp.lnk")
    $shell = New-Object -ComObject WScript.Shell
    try {
        if (Test-Path -LiteralPath $path) {
            $item = Get-Item -LiteralPath $path -Force
            if ($item.PSIsContainer -or ($item.Attributes -band [IO.FileAttributes]::ReparsePoint)) {
                throw "Refusing to overwrite an unsafe desktop shortcut: $path"
            }
            $existing = $shell.CreateShortcut($path)
            try {
                $legacy = Join-Path $Source 'scripts\run-windows-arm64.cmd'
                if ($existing.TargetPath -ine $launcher -and $existing.TargetPath -ine $legacy) {
                    throw "Desktop shortcut points to another application; not overwriting: $path"
                }
                if ($existing.Arguments -ne '') {
                    throw "Desktop shortcut has custom arguments; not overwriting: $path"
                }
            }
            finally { [void][Runtime.InteropServices.Marshal]::FinalReleaseComObject($existing) }
            Copy-Item -LiteralPath $path -Destination $temporary
        }
        $shortcut = $shell.CreateShortcut($temporary)
        try {
            $shortcut.TargetPath = $launcher
            $shortcut.Arguments = ''
            $shortcut.WorkingDirectory = $Install
            $shortcut.IconLocation = "$exe,0"
            $shortcut.Save()
        }
        finally { [void][Runtime.InteropServices.Marshal]::FinalReleaseComObject($shortcut) }
        $verified = $shell.CreateShortcut($temporary)
        try {
            if ($verified.TargetPath -ine $launcher -or $verified.WorkingDirectory -ine $Install -or
                $verified.Arguments -ne '') {
                throw 'Desktop shortcut verification failed.'
            }
        }
        finally { [void][Runtime.InteropServices.Marshal]::FinalReleaseComObject($verified) }
        [IO.File]::Move($temporary, $path, $true)
    }
    finally {
        if (Test-Path -LiteralPath $temporary) { Remove-Item -LiteralPath $temporary }
        [void][Runtime.InteropServices.Marshal]::FinalReleaseComObject($shell)
    }
}

function Publish-InstalledSource {
    param([string]$Git, [string]$Source, [string]$Directory, $State)
    # Initialization can adopt a manual build; only updater-validated installs are published.
    if (-not $State.PSObject.Properties['build_log'] -or -not $State.build_log) { return }
    if ($State.version -cnotmatch '^\d{4}\.\d{2}\.\d{2}$' -or
        $State.upstream_commit -cnotmatch '^[0-9a-f]{40}$') {
        throw 'Invalid installed version or source commit for GitHub publication.'
    }
    $urls = @(& $Git -C $Source remote get-url --push --all origin)
    if ($LASTEXITCODE -ne 0 -or $urls.Count -ne 1 -or
        $urls[0] -cnotmatch '^https://github\.com/[A-Za-z0-9-]+/[A-Za-z0-9_.-]+\.git$' -or
        $urls[0] -ieq 'https://github.com/openscad/openscad.git') {
        throw 'Publication requires a single HTTPS GitHub origin other than upstream OpenSCAD.'
    }
    $commit = $State.upstream_commit
    $tag = "windows-arm64-$($State.version)-$($commit.Substring(0, 12))"
    $previousPrompt = $env:GIT_TERMINAL_PROMPT
    $previousInteractive = $env:GCM_INTERACTIVE
    try {
        $env:GIT_TERMINAL_PROMPT = '0'
        $env:GCM_INTERACTIVE = 'Never'
        $output = & $Git -C $Source push --porcelain --no-follow-tags --recurse-submodules=no `
            $urls[0] "${commit}:refs/tags/$tag" 2>&1
        if ($LASTEXITCODE -ne 0) {
            throw "Could not publish installed source tag $tag. The local installation remains in place; a later run will retry. $($output -join ' ')"
        }
        if (@($output | Where-Object { "$_" -match '^\*\s' }).Count) {
            Write-UpdaterEvent $Directory 'source_published' @{tag = $tag; commit = $commit}
        }
    }
    finally {
        $env:GIT_TERMINAL_PROMPT = $previousPrompt
        $env:GCM_INTERACTIVE = $previousInteractive
    }
}

function Invoke-OpenSCADUpdate {
    param([string]$Source, [string]$Directory, [string]$Install, [switch]$CheckOnly,
        [switch]$ValidateOnly, [string]$InitializeInstalledCommit, [switch]$PublishSource)
    New-Item -ItemType Directory -Path $Directory -Force | Out-Null
    $lease = $null
    try {
        try { $lease = [IO.File]::Open((Join-Path $Directory 'updater.lock'), 'OpenOrCreate', 'ReadWrite', 'None') }
        catch [IO.IOException] { throw 'Another updater holds the lock.' }
        if (Test-Path -LiteralPath (Join-Path $Directory 'needs-attention.json')) {
            throw 'A previous installation needs attention; review needs-attention.json before retrying.'
        }
        $git = Get-GitPath
        if ($InitializeInstalledCommit) {
            Initialize-InstalledState $git $Source $Install $Directory $InitializeInstalledCommit
            return
        }
        $statePath = Join-Path $Directory 'state.json'
        if (-not (Test-Path -LiteralPath $statePath)) { throw 'Installed build provenance has not been initialized.' }
        $state = Get-Content -LiteralPath $statePath -Raw | ConvertFrom-Json
        $installed = Join-Path $Install 'openscad.exe'
        Assert-Arm64 $installed
        if ((Get-FileHash -LiteralPath $installed).Hash -cne $state.executable_sha256) {
            throw 'Installed executable differs from recorded state; refusing to replace it.'
        }
        if (@(Get-OpenSCADProcesses).Count) {
            Write-UpdaterEvent $Directory 'skipped_running' 'OpenSCAD is open.'
            Add-UpdaterNotice $Directory 'OpenSCAD nightly update skipped because OpenSCAD is open. It was not closed.'
            return
        }
        $nightly = Get-OpenSCADNightly
        $upstreamUrl = & $git -C $Source remote get-url upstream
        if ($LASTEXITCODE -ne 0 -or $upstreamUrl -cne 'https://github.com/openscad/openscad.git') {
            throw 'The source checkout upstream remote is not the expected OpenSCAD repository.'
        }
        & $git -C $Source fetch --no-recurse-submodules upstream master
        if ($LASTEXITCODE -ne 0) { throw 'Failed to fetch the upstream source repository.' }
        $target = Resolve-Commit $git $Source $nightly.commit
        $current = Resolve-Commit $git $Source $state.upstream_commit
        $upstream = & $git -C $Source rev-parse --verify 'refs/remotes/upstream/master^{commit}'
        if ($LASTEXITCODE -ne 0 -or -not (Test-CommitAncestor $git $Source $target $upstream)) {
            throw 'Published nightly commit is not on upstream master.'
        }
        if (-not (Test-CommitAncestor $git $Source $current $target)) {
            throw 'Published nightly is not a descendant of the installed source; refusing a downgrade or rewrite.'
        }
        if ($target -ceq $current -and -not $ValidateOnly) {
            if (-not $CheckOnly) {
                Update-OpenSCADDesktopShortcut (Get-OpenSCADDesktop) $Install $Source
                if ($PublishSource) { Publish-InstalledSource $git $Source $Directory $state }
            }
            Write-UpdaterEvent $Directory 'up_to_date' @{version = $state.version; commit = $current}
            if ($CheckOnly) { Write-Output "Up to date: $($state.version) ($current)" }
            return
        }
        if ($CheckOnly) {
            Write-UpdaterEvent $Directory 'update_available' @{version = $nightly.version; commit = $target}
            Write-Output "Update available: $($nightly.version) ($target)"
            return
        }
        if ($PublishSource -and -not $ValidateOnly) {
            # Retry the previous install before it can be superseded in state.json.
            Publish-InstalledSource $git $Source $Directory $state
        }
        $built = Build-Nightly $git $Source $Directory $target $nightly.version
        if ($ValidateOnly) {
            Write-UpdaterEvent $Directory 'validation_passed' @{version = $nightly.version; commit = $target; log = $built.log}
            Write-Output "Validation passed: $($built.log)"
            return
        }
        $record = [ordered]@{
            upstream_commit = $target; version = $nightly.version
            executable_sha256 = (Get-FileHash -LiteralPath (Join-Path $built.path 'openscad.exe')).Hash
            installed_at = [datetime]::UtcNow.ToString('o'); build_log = $built.log
        }
        Assert-Arm64 'C:\msys64\clangarm64\bin\Qt6Core.dll'
        $backup = Install-Nightly $built.path $Install $Directory $record $state.executable_sha256
        Write-UpdaterEvent $Directory 'installed' @{version = $nightly.version; commit = $target; backup = $backup}
        try { Update-OpenSCADDesktopShortcut (Get-OpenSCADDesktop) $Install $Source }
        catch { throw "OpenSCAD installed successfully, but the desktop shortcut update failed: $($_.Exception.Message)" }
        if ($PublishSource) {
            Publish-InstalledSource $git $Source $Directory ([pscustomobject]$record)
        }
        Add-UpdaterNotice $Directory "OpenSCAD ARM64 updated to $($nightly.version). The previous installation is retained at $backup."
    }
    catch {
        Write-UpdaterEvent $Directory 'error' $_.Exception.Message
        Add-UpdaterNotice $Directory "OpenSCAD ARM64 update failed: $($_.Exception.Message)"
        throw
    }
    finally { if ($null -ne $lease) { $lease.Dispose() } }
}

if (-not $LibraryOnly) {
    if (([int][bool]$CheckOnly + [int][bool]$ValidateOnly + [int][bool]$InitializeInstalledCommit) -gt 1) {
        throw 'CheckOnly, ValidateOnly, and InitializeInstalledCommit are mutually exclusive.'
    }
    $install = Join-Path $env:LOCALAPPDATA 'Programs\OpenSCAD Nightly ARM64'
    try {
        Invoke-OpenSCADUpdate -Source $SourceDirectory -Directory $StateDirectory -Install $install `
            -CheckOnly:$CheckOnly -ValidateOnly:$ValidateOnly -InitializeInstalledCommit $InitializeInstalledCommit `
            -PublishSource:$PublishSource
    }
    finally { Show-UpdaterNotices $StateDirectory }
}
