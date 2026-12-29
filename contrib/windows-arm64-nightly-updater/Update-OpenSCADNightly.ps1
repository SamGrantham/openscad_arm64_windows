[CmdletBinding()]
param(
    [string]$SourceDirectory = 'C:\src\openscad_arm64_windows',
    [string]$StateDirectory = (Join-Path $env:LOCALAPPDATA 'OpenSCADNightlyUpdater'),
    [switch]$CheckOnly,
    [switch]$ValidateOnly,
    [string]$InitializeInstalledCommit,
    [switch]$PublishSource,
    [switch]$BuildLocally,
    [switch]$LibraryOnly
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
$updaterLibraryOnly = $LibraryOnly
$updaterSourceDirectory = $SourceDirectory
. (Join-Path $PSScriptRoot 'Get-OpenSCADNightly.ps1') -LibraryOnly
$LibraryOnly = $updaterLibraryOnly
$SourceDirectory = $updaterSourceDirectory
. (Join-Path $PSScriptRoot 'Get-OpenSCADARM64Release.ps1')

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

function Get-SourcePushUrl {
    param([string]$Git, [string]$Source)
    $urls = @(& $Git -C $Source remote get-url --push --all origin)
    if ($LASTEXITCODE -ne 0 -or $urls.Count -ne 1 -or
        $urls[0] -cnotmatch '^https://github\.com/[A-Za-z0-9-]+/[A-Za-z0-9_.-]+\.git$' -or
        $urls[0] -ieq 'https://github.com/openscad/openscad.git') {
        throw 'Publication requires a single HTTPS GitHub origin other than upstream OpenSCAD.'
    }
    $urls[0]
}

function Get-OpenSCADProcesses {
    @(Get-Process -Name 'openscad' -ErrorAction SilentlyContinue)
}

function Write-OpenSCADProcessEvent {
    param([string]$Directory, [string]$Stage, [object[]]$Processes)
    $metadataError = $null
    try {
        $metadata = @(Get-CimInstance Win32_Process `
            -Filter "Name='openscad.exe' OR Name='openscad.com'" -ErrorAction Stop)
    }
    catch {
        $metadata = @()
        $metadataError = $_.Exception.Message
    }
    $details = @($Processes | ForEach-Object {
        $process = $_
        $match = @($metadata | Where-Object { $_.ProcessId -eq $process.Id } | Select-Object -First 1)
        if ($match.Count) {
            [ordered]@{
                pid = $process.Id; parent_pid = $match[0].ParentProcessId
                executable_path = $match[0].ExecutablePath; command_line = $match[0].CommandLine
                started_at = $match[0].CreationDate; session_id = $match[0].SessionId
                metadata_status = $(if ($null -eq $match[0].ExecutablePath -or
                    $null -eq $match[0].CommandLine) { 'partially_unavailable' } else { 'available' })
            }
        }
        else {
            [ordered]@{pid = $process.Id; metadata_status = 'unavailable'}
        }
    })
    Write-UpdaterEvent $Directory 'skipped_running' @{
        stage = $Stage; processes = $details; metadata_error = $metadataError
    }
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

function New-NightlyCandidate {
    param([string]$Git, [string]$Source, [string]$Checkout, [string]$Commit, [string]$PushUrl, [string]$Log)
    Invoke-Checked $Git @('-c', 'core.longpaths=true', 'clone', '--shared', '--no-checkout', '--', $Source, $Checkout) $Log
    Invoke-Checked $Git @('-C', $Checkout, 'fetch', '--no-tags', $PushUrl, 'refs/heads/windows-arm64') $Log
    Invoke-Checked $Git @('-C', $Checkout, 'checkout', '--detach', 'FETCH_HEAD') $Log
    $name = & $Git -C $Source config user.name
    if ($LASTEXITCODE -ne 0 -or -not $name) { throw 'Git user.name is required to create the ARM64 candidate.' }
    $email = & $Git -C $Source config user.email
    if ($LASTEXITCODE -ne 0 -or -not $email) { throw 'Git user.email is required to create the ARM64 candidate.' }
    $identity = @('-c', "user.name=$name", '-c', "user.email=$email")
    Invoke-Checked $Git (@('-C', $Checkout) + $identity + @('merge', '--no-ff', '--no-commit', $Commit)) $Log

    $manifold = & $Git -C $Checkout rev-parse ':submodules/manifold'
    if ($LASTEXITCODE -ne 0) { throw 'Could not inspect the candidate Manifold submodule.' }
    if ($manifold -ceq 'ea1edffdc6f1e1584613d0ddfe5d1708bc952452') {
        $upstreamManifold = & $Git -C $Checkout rev-parse "${Commit}:submodules/manifold"
        if ($LASTEXITCODE -ne 0 -or $upstreamManifold -cnotmatch '^[0-9a-f]{40}$') {
            throw 'Could not resolve the upstream Manifold submodule.'
        }
        Invoke-Checked $Git @('-C', $Checkout, 'update-index', '--cacheinfo',
            "160000,$upstreamManifold,submodules/manifold") $Log
    }
    Apply-BuildPatch $Git $Checkout (Join-Path $PSScriptRoot 'patches\printutils.patch') $Log
    Invoke-Checked $Git @('-C', $Checkout, 'add', '--', 'src/utils/printutils.h') $Log
    & $Git -C $Checkout diff --cached --quiet
    $changed = $LASTEXITCODE
    if ($changed -gt 1) { throw 'Could not inspect candidate changes.' }
    & $Git -C $Checkout rev-parse --verify -q MERGE_HEAD 2>$null | Out-Null
    $merging = $LASTEXITCODE -eq 0
    if ($changed -eq 1 -or $merging) {
        $message = "Update Windows ARM64 nightly source $($Commit.Substring(0, 12))"
        $body = "Upstream: $Commit`n`nCo-authored-by: Copilot <223556219+Copilot@users.noreply.github.com>"
        Invoke-Checked $Git (@('-C', $Checkout) + $identity + @('commit', '-m', $message, '-m', $body)) $Log
    }
    Resolve-Commit $Git $Checkout 'HEAD'
}

function Build-Nightly {
    param([string]$Git, [string]$Source, [string]$Directory, [string]$Commit, [string]$Version, [string]$PushUrl)
    $id = [datetime]::UtcNow.ToString('yyyyMMddTHHmmssfffZ') + '-' + [guid]::NewGuid().ToString('N').Substring(0, 8)
    $run = Join-Path $Directory "runs\$id"
    $checkout = Join-Path $run 'source'
    $build = Join-Path $run 'build'
    $output = Join-Path $run 'install'
    $log = Join-Path $run 'build.log'
    New-Item -ItemType Directory -Path $run -Force | Out-Null
    $oldPath = $env:PATH
    $oldSystem = $env:MSYSTEM
    $oldPrompt = $env:GIT_TERMINAL_PROMPT
    $oldInteractive = $env:GCM_INTERACTIVE
    try {
        $env:PATH = "C:\msys64\clangarm64\bin;C:\msys64\usr\bin;$([IO.Path]::GetDirectoryName($Git));$oldPath"
        $env:MSYSTEM = 'CLANGARM64'
        $env:GIT_TERMINAL_PROMPT = '0'
        $env:GCM_INTERACTIVE = 'Never'
        $cmake = 'C:\msys64\clangarm64\bin\cmake.exe'
        $ctest = 'C:\msys64\clangarm64\bin\ctest.exe'
        foreach ($tool in @($cmake, $ctest, 'C:\msys64\clangarm64\bin\ninja.exe')) {
            if (-not (Test-Path -LiteralPath $tool)) { throw "Required ARM64 build tool not found: $tool" }
        }
        Assert-Arm64 'C:\msys64\clangarm64\bin\Qt6Core.dll'
        $candidate = New-NightlyCandidate $Git $Source $checkout $Commit $PushUrl $log
        Invoke-Checked $Git @('-C', $checkout, 'submodule', 'update', '--init', '--recursive', '--jobs', '4') $log
        Apply-BuildPatch $Git (Join-Path $checkout 'submodules\Clipper2') (Join-Path $checkout 'scripts\windows-arm64-clipper2.patch') $log
        Apply-BuildPatch $Git (Join-Path $checkout 'submodules\manifold') (Join-Path $checkout 'scripts\windows-arm64-manifold.patch') $log
        Invoke-Checked $cmake @('-S', $checkout, '-B', $build, '-G', 'Ninja', '-DCMAKE_BUILD_TYPE=Release',
            '-DEXPERIMENTAL=ON', '-DSNAPSHOT=ON', "-DOPENSCAD_VERSION=$Version", "-DOPENSCAD_COMMIT=$candidate") $log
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
        [pscustomobject]@{path = $output; log = $log; run = $run; checkout = $checkout; commit = $candidate}
    }
    finally {
        $env:PATH = $oldPath
        $env:MSYSTEM = $oldSystem
        $env:GIT_TERMINAL_PROMPT = $oldPrompt
        $env:GCM_INTERACTIVE = $oldInteractive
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
    $processes = @(Get-OpenSCADProcesses)
    if ($processes.Count) {
        Write-OpenSCADProcessEvent $Directory 'before_install' $processes
        throw 'OpenSCAD is running; installation cancelled.'
    }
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
    $processes = @(Get-OpenSCADProcesses)
    if ($processes.Count) {
        Write-OpenSCADProcessEvent $Directory 'after_staging' $processes
        throw 'OpenSCAD opened during staging; installation cancelled.'
    }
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
    # Staged outside the Desktop so OneDrive cannot lock it and leave it behind.
    $temporary = Join-Path ([IO.Path]::GetTempPath()) ("OpenSCAD.$([guid]::NewGuid().ToString('N')).tmp.lnk")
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
                if ($existing.TargetPath -ieq $launcher -and $existing.WorkingDirectory -ieq $Install -and
                    $existing.IconLocation -ieq "$exe,0") { return }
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
        for ($attempt = 1; ; $attempt++) {
            try { [IO.File]::Move($temporary, $path, $true); break }
            catch {
                if ($attempt -ge 5) { throw }
                Start-Sleep -Seconds 1
            }
        }
    }
    finally {
        if (Test-Path -LiteralPath $temporary) { Remove-Item -LiteralPath $temporary -ErrorAction SilentlyContinue }
        [void][Runtime.InteropServices.Marshal]::FinalReleaseComObject($shell)
    }
}

function Publish-TestedSource {
    param([string]$Git, [string]$PushUrl, [string]$Directory, $Built, [string]$Version, [string]$Upstream)
    if ($Version -cnotmatch '^\d{4}\.\d{2}\.\d{2}$' -or
        $Built.commit -cnotmatch '^[0-9a-f]{40}$' -or $Upstream -cnotmatch '^[0-9a-f]{40}$') {
        throw 'Invalid tested version or source commit for GitHub publication.'
    }
    if ((Resolve-Commit $Git $Built.checkout 'HEAD') -cne $Built.commit -or
        -not (Test-CommitAncestor $Git $Built.checkout $Upstream $Built.commit)) {
        throw 'Tested source checkout no longer matches the candidate commit.'
    }
    $commit = $Built.commit
    $tag = "windows-arm64-build-$Version-$($commit.Substring(0, 12))"
    $previousPrompt = $env:GIT_TERMINAL_PROMPT
    $previousInteractive = $env:GCM_INTERACTIVE
    try {
        $env:GIT_TERMINAL_PROMPT = '0'
        $env:GCM_INTERACTIVE = 'Never'
        $output = & $Git -C $Built.checkout push --atomic --porcelain --no-follow-tags --recurse-submodules=no `
            $PushUrl "${commit}:refs/heads/windows-arm64" "${commit}:refs/tags/$tag" 2>&1
        if ($LASTEXITCODE -ne 0) {
            throw "Could not publish tested ARM64 source; installation was not attempted. $($output -join ' ')"
        }
        Write-UpdaterEvent $Directory 'source_published' @{tag = $tag; commit = $commit; upstream_commit = $Upstream}
    }
    finally {
        $env:GIT_TERMINAL_PROMPT = $previousPrompt
        $env:GCM_INTERACTIVE = $previousInteractive
    }
}

function Invoke-OpenSCADUpdate {
    param([string]$Source, [string]$Directory, [string]$Install, [switch]$CheckOnly,
        [switch]$ValidateOnly, [string]$InitializeInstalledCommit, [switch]$PublishSource, [switch]$BuildLocally)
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
        $processes = @(Get-OpenSCADProcesses)
        if ($processes.Count) {
            Write-OpenSCADProcessEvent $Directory 'before_check' $processes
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
        if (-not $BuildLocally) {
            $release = Get-OpenSCADARM64Release $git $Source (Get-SourcePushUrl $git $Source) $nightly.version $target
            if ($null -eq $release) {
                Write-UpdaterEvent $Directory 'waiting_for_build' @{version = $nightly.version; commit = $target}
                Add-UpdaterNotice $Directory "The published nightly $($nightly.version) has no validated GitHub ARM64 release yet. The installed application was not changed."
                if ($CheckOnly) { Write-Output 'Waiting for a validated GitHub ARM64 release.' }
                return
            }
            if ($state.PSObject.Properties['distribution'] -and $state.distribution -ceq 'github' -and
                $state.source_commit -ceq $release.metadata.source_commit -and -not $ValidateOnly) {
                if (-not $CheckOnly) { Update-OpenSCADDesktopShortcut (Get-OpenSCADDesktop) $Install $Source }
                Write-UpdaterEvent $Directory 'up_to_date' @{version = $state.version; commit = $state.source_commit}
                if ($CheckOnly) { Write-Output "Up to date: $($state.version) ($($state.source_commit))" }
                return
            }
            if ($CheckOnly) {
                Write-UpdaterEvent $Directory 'update_available' @{version = $nightly.version; commit = $release.metadata.source_commit}
                Write-Output "Validated GitHub ARM64 update available: $($release.url)"
                return
            }
            $package = Receive-OpenSCADARM64Release $release $Directory
            Write-UpdaterEvent $Directory 'download_validated' @{commit = $package.commit; release = $package.url}
            if ($ValidateOnly) {
                Write-Output "Downloaded package validation passed: $($package.path)"
                return
            }
            $record = [ordered]@{
                upstream_commit = $target; source_commit = $package.commit; version = $nightly.version
                executable_sha256 = (Get-FileHash -LiteralPath (Join-Path $package.path 'openscad.exe')).Hash
                installed_at = [datetime]::UtcNow.ToString('o'); distribution = 'github'
                release_url = $package.url; archive_sha256 = $release.metadata.archive_sha256
            }
            $backup = Install-Nightly $package.path $Install $Directory $record $state.executable_sha256
            Write-UpdaterEvent $Directory 'installed' @{version = $nightly.version; commit = $package.commit; backup = $backup}
            try { Update-OpenSCADDesktopShortcut (Get-OpenSCADDesktop) $Install $Source }
            catch { throw "OpenSCAD installed successfully, but the desktop shortcut update failed: $($_.Exception.Message)" }
            Add-UpdaterNotice $Directory "OpenSCAD ARM64 updated from GitHub to $($nightly.version). The previous installation is retained at $backup."
            return
        }
        $hasCandidate = $state.PSObject.Properties['source_commit'] -and
            $state.source_commit -cmatch '^[0-9a-f]{40}$'
        if ($target -ceq $current -and $hasCandidate -and -not $ValidateOnly) {
            if (-not $CheckOnly) {
                Update-OpenSCADDesktopShortcut (Get-OpenSCADDesktop) $Install $Source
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
        $pushUrl = Get-SourcePushUrl $git $Source
        $built = Build-Nightly $git $Source $Directory $target $nightly.version $pushUrl
        if ($ValidateOnly) {
            Write-UpdaterEvent $Directory 'validation_passed' @{version = $nightly.version; commit = $target; log = $built.log}
            Write-Output "Validation passed: $($built.log)"
            return
        }
        $record = [ordered]@{
            upstream_commit = $target; source_commit = $built.commit; version = $nightly.version
            executable_sha256 = (Get-FileHash -LiteralPath (Join-Path $built.path 'openscad.exe')).Hash
            installed_at = [datetime]::UtcNow.ToString('o'); build_log = $built.log
        }
        Assert-Arm64 'C:\msys64\clangarm64\bin\Qt6Core.dll'
        Publish-TestedSource $git $pushUrl $Directory $built $nightly.version $target
        $backup = Install-Nightly $built.path $Install $Directory $record $state.executable_sha256
        Write-UpdaterEvent $Directory 'installed' @{version = $nightly.version; commit = $target; backup = $backup}
        try { Update-OpenSCADDesktopShortcut (Get-OpenSCADDesktop) $Install $Source }
        catch { throw "OpenSCAD installed successfully, but the desktop shortcut update failed: $($_.Exception.Message)" }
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
            -PublishSource:$PublishSource -BuildLocally:$BuildLocally
    }
    finally { Show-UpdaterNotices $StateDirectory }
}
