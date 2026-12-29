$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'Update-OpenSCADNightly.ps1') -LibraryOnly -SourceDirectory 'test-source'
if ($SourceDirectory -cne 'test-source') { throw 'FAIL: updater source argument was overwritten' }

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

function Get-OpenSCADProcesses {
    if ($script:running -or $script:processChecksUntilRunning-- -eq 1) {
        [pscustomobject]@{Id = 123}
    }
}

function Get-CimInstance {
    param($ClassName, $Filter)
    if ($script:metadataFails) { throw 'Diagnostic query failed' }
    if ($script:metadataPresent) {
        [pscustomobject]@{
            ProcessId = 123; ParentProcessId = 42; ExecutablePath = 'C:\test\openscad.exe'
            CommandLine = 'openscad.exe --version'; CreationDate = [datetime]'2026-12-28T11:00:00'
            SessionId = 1
        }
        [pscustomobject]@{
            ProcessId = 124; ParentProcessId = 43; ExecutablePath = $null
            CommandLine = $null; CreationDate = $null; SessionId = 1
        }
    }
}

function Get-OpenSCADDesktop {
    $script:desktop
}

function Use-TestShortcut {
    param([string]$Path, [scriptblock]$Action)
    $shell = New-Object -ComObject WScript.Shell
    try {
        $shortcut = $shell.CreateShortcut($Path)
        try { & $Action $shortcut }
        finally { [void][Runtime.InteropServices.Marshal]::FinalReleaseComObject($shortcut) }
    }
    finally { [void][Runtime.InteropServices.Marshal]::FinalReleaseComObject($shell) }
}

$root = Join-Path ([IO.Path]::GetTempPath()) ('OpenSCADUpdater-test-' + [guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path $root | Out-Null
try {
    $script:running = $false
    $script:processChecksUntilRunning = 0
    $script:metadataFails = $false
    $script:metadataPresent = $true
    $programs = Join-Path $root 'Programs'
    $blocker = Join-Path $root 'not-a-directory'
    [IO.File]::WriteAllText($blocker, 'file')
    $pwsh = (Get-Command pwsh.exe -CommandType Application | Select-Object -First 1).Source
    & $pwsh -NoProfile -NonInteractive -File (Join-Path $PSScriptRoot 'Update-OpenSCADNightly.ps1') `
        -CheckOnly -StateDirectory (Join-Path $blocker 'state') 2>&1 | Out-Null
    Assert-Test ($LASTEXITCODE -ne 0) 'Normal script invocation actually runs the updater'
    $install = Join-Path $programs 'OpenSCAD Nightly ARM64'
    $build = Join-Path $root 'build'
    $state = Join-Path $root 'state'
    $script:desktop = Join-Path $root 'desktop'
    New-Item -ItemType Directory -Path $install, $build, $state, $script:desktop -Force | Out-Null
    Write-OpenSCADProcessEvent $state 'test' @([pscustomobject]@{Id = 123}, [pscustomobject]@{Id = 124})
    $event = Get-Content -LiteralPath (Join-Path $state 'updater.jsonl') -Tail 1 | ConvertFrom-Json
    Assert-Test ($event.details.processes.Count -eq 2 -and
        $event.details.processes[1].metadata_status -ceq 'partially_unavailable') 'Multiple processes and restricted metadata are recorded'
    Assert-Throws { Copy-BuildConsole $build } 'console launcher not found'
    New-Item -ItemType Directory -Path (Join-Path $build 'winconsole') | Out-Null
    [IO.File]::WriteAllText((Join-Path $build 'winconsole\openscad.com'), 'test console')
    Copy-BuildConsole $build
    Assert-Test (Test-Path (Join-Path $build 'openscad.com')) 'Test console is placed beside GUI executable'
    [IO.File]::WriteAllText((Join-Path $install 'previous.txt'), 'old installation')
    [IO.File]::WriteAllText((Join-Path $build 'run-openscad-arm64.cmd'), 'launcher')
    $bytes = [byte[]]::new(128)
    $bytes[0] = 0x4d; $bytes[1] = 0x5a; $bytes[0x3c] = 0x40
    $bytes[0x40] = 0x50; $bytes[0x41] = 0x45; $bytes[0x44] = 0x64; $bytes[0x45] = 0xaa
    $exe = Join-Path $build 'openscad.exe'
    [IO.File]::WriteAllBytes($exe, $bytes)
    [IO.File]::WriteAllBytes((Join-Path $build 'openscad.com'), $bytes)
    [IO.File]::WriteAllBytes((Join-Path $install 'openscad.exe'), $bytes)
    $record = [ordered]@{
        upstream_commit = ('a' * 40); version = '2026.12.26'
        source_commit = ('c' * 40)
        executable_sha256 = (Get-FileHash $exe).Hash
    }
    Assert-Throws { Assert-InstallLayout $build } 'resource directory is missing'
    foreach ($name in @('color-schemes', 'examples', 'fonts', 'libraries', 'locale', 'shaders', 'templates')) {
        New-Item -ItemType Directory -Path (Join-Path $build $name) | Out-Null
    }

    $bad = Join-Path $root 'not-arm64.exe'
    $bytes[0x45] = 0x86
    [IO.File]::WriteAllBytes($bad, $bytes)
    Assert-Throws { Assert-Arm64 $bad } 'not native Windows ARM64'

    $script:running = $true
    Assert-Throws { Install-Nightly $build $install $state $record $record.executable_sha256 } 'running'
    $event = Get-Content -LiteralPath (Join-Path $state 'updater.jsonl') -Tail 1 | ConvertFrom-Json
    Assert-Test ($event.event -ceq 'skipped_running' -and $event.details.stage -ceq 'before_install' -and
        $event.details.processes[0].pid -eq 123 -and $event.details.processes[0].parent_pid -eq 42 -and
        $event.details.processes[0].executable_path -ceq 'C:\test\openscad.exe' -and
        $event.details.processes[0].command_line -ceq 'openscad.exe --version' -and
        $event.details.processes[0].metadata_status -ceq 'available') 'Install block logs process metadata'
    Assert-Test (Test-Path (Join-Path $install 'previous.txt')) 'Running application leaves installation unchanged'
    $script:running = $false
    $script:processChecksUntilRunning = 2
    $script:metadataPresent = $false
    Assert-Throws { Install-Nightly $build $install $state $record $record.executable_sha256 } 'during staging'
    $event = Get-Content -LiteralPath (Join-Path $state 'updater.jsonl') -Tail 1 | ConvertFrom-Json
    Assert-Test ($event.details.stage -ceq 'after_staging' -and $event.details.processes[0].pid -eq 123 -and
        $event.details.processes[0].metadata_status -ceq 'unavailable') 'Exited process retains PID and stage'
    Assert-Test (Test-Path (Join-Path $install 'previous.txt')) 'Process during staging prevents replacement'
    $script:metadataPresent = $true
    Assert-Throws { Install-Nightly $build $install $state $record ('0' * 64) } 'changed during the build'
    Assert-Test (Test-Path (Join-Path $install 'previous.txt')) 'Changed application leaves installation unchanged'
    $backup = Install-Nightly $build $install $state $record $record.executable_sha256
    Assert-Test (Test-Path (Join-Path $backup 'previous.txt')) 'Previous installation is retained'
    Assert-Test ((Get-FileHash (Join-Path $install 'openscad.exe')).Hash -ceq $record.executable_sha256) 'Validated binary installed'
    Assert-Test (-not (Test-Path (Join-Path $state 'needs-attention.json'))) 'Successful install clears latch'

    $shortcutPath = Join-Path $script:desktop 'OpenSCAD.lnk'
    Use-TestShortcut $shortcutPath {
        param($shortcut)
        $shortcut.TargetPath = Join-Path $root 'scripts\run-windows-arm64.cmd'
        $shortcut.Save()
    }
    Update-OpenSCADDesktopShortcut $script:desktop $install $root
    Use-TestShortcut $shortcutPath {
        param($shortcut)
        Assert-Test ($shortcut.TargetPath -ieq (Join-Path $install 'run-openscad-arm64.cmd')) 'Legacy desktop shortcut points to installed launcher'
        Assert-Test ($shortcut.WorkingDirectory -ieq $install) 'Shortcut working directory is updated'
    }
    $written = [datetime]'2020-01-01'
    (Get-Item -LiteralPath $shortcutPath).LastWriteTime = $written
    Update-OpenSCADDesktopShortcut $script:desktop $install $root
    Assert-Test ((Get-Item -LiteralPath $shortcutPath).LastWriteTime -eq $written) 'Correct shortcut is not rewritten'
    Use-TestShortcut $shortcutPath {
        param($shortcut)
        $shortcut.TargetPath = Join-Path $root 'scripts\run-windows-arm64.cmd'
        $shortcut.Save()
    }
    $lock = [IO.File]::Open($shortcutPath, 'Open', 'Read', 'Read')
    try { Assert-Throws { Update-OpenSCADDesktopShortcut $script:desktop $install $root } 'denied|being used' }
    finally { $lock.Dispose() }
    Assert-Test (@(Get-ChildItem -LiteralPath $script:desktop -Filter '*.tmp.lnk').Count -eq 0) 'Locked shortcut leaves no temporary file on the desktop'
    Use-TestShortcut $shortcutPath {
        param($shortcut)
        $shortcut.TargetPath = Join-Path $root 'another-app.exe'
        $shortcut.Save()
    }
    Assert-Throws { Update-OpenSCADDesktopShortcut $script:desktop $install $root } 'another application'
    Use-TestShortcut $shortcutPath {
        param($shortcut)
        Assert-Test ($shortcut.TargetPath -ieq (Join-Path $root 'another-app.exe')) 'Unrelated shortcut is preserved'
        $shortcut.TargetPath = Join-Path $install 'run-openscad-arm64.cmd'
        $shortcut.Arguments = '--custom'
        $shortcut.Save()
    }
    Assert-Throws { Update-OpenSCADDesktopShortcut $script:desktop $install $root } 'custom arguments'
    Use-TestShortcut $shortcutPath {
        param($shortcut)
        Assert-Test ($shortcut.Arguments -ceq '--custom') 'Custom shortcut arguments are preserved'
    }
    Remove-Item -LiteralPath $shortcutPath

    $script:originalWriter = (Get-Command Write-UpdaterJson).ScriptBlock
    function Write-UpdaterJson {
        param([string]$Path, $Value)
        if ($script:failState -and [IO.Path]::GetFileName($Path) -ceq 'state.json') {
            throw 'Injected state write failure'
        }
        & $script:originalWriter $Path $Value
    }
    $script:failState = $true
    [IO.File]::WriteAllText((Join-Path $install 'previous.txt'), 'rollback marker')
    Assert-Throws { Install-Nightly $build $install $state $record $record.executable_sha256 } 'Injected state write failure'
    Assert-Test ((Get-Content (Join-Path $install 'previous.txt') -Raw) -ceq 'rollback marker') 'Failed install restores previous directory'
    Assert-Test (Test-Path (Join-Path $state 'needs-attention.json')) 'Interrupted install blocks later updates'
    $script:failState = $false
    Remove-Item -LiteralPath (Join-Path $state 'needs-attention.json')

    $script:running = $true
    $script:metadataFails = $true
    function Get-OpenSCADNightly { throw 'Network should not be called while OpenSCAD runs' }
    Invoke-OpenSCADUpdate -Source $root -Directory $state -Install $install
    Assert-Test (Test-Path (Join-Path $state 'notices.json')) 'Running application queues notice'
    $event = Get-Content -LiteralPath (Join-Path $state 'updater.jsonl') -Tail 1 | ConvertFrom-Json
    Assert-Test ($event.event -ceq 'skipped_running' -and $event.details.stage -ceq 'before_check' -and
        $event.details.processes[0].pid -eq 123 -and $event.details.processes[0].metadata_status -ceq 'unavailable' -and
        $event.details.metadata_error -match 'Diagnostic query failed') 'Metadata query failure is logged and still blocks update'
    $script:metadataFails = $false
    $script:running = $false
    [IO.File]::AppendAllText((Join-Path $install 'openscad.exe'), 'changed')
    Assert-Throws { Invoke-OpenSCADUpdate -Source $root -Directory $state -Install $install } 'differs from recorded state'

    Copy-Item -LiteralPath $exe -Destination (Join-Path $install 'openscad.exe') -Force
    $fakeGit = Join-Path $root 'git.cmd'
    [IO.File]::WriteAllText($fakeGit, @'
@echo off
if "%3"=="remote" (
    if "%5"=="--push" (echo https://github.com/example/openscad.git) else (echo https://github.com/openscad/openscad.git)
)
if "%3"=="rev-parse" echo bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb
if "%3"=="push" (
    >>"%~dp0published.txt" echo %8 %9
    if exist "%~dp0reject-push" exit /b 1
)
exit /b 0
'@)
    $script:target = 'b' * 40
    $script:allowAncestry = $true
    $script:builds = 0
    function Get-GitPath { $fakeGit }
    function Get-OpenSCADNightly { [pscustomobject]@{commit = $script:target; version = '2026.12.27'} }
    function Resolve-Commit { param($Git, $Directory, $Commit) $Commit }
    function Test-CommitAncestor { $script:allowAncestry }
    function Build-Nightly { $script:builds++; throw 'Build must not run in these cases' }
    Invoke-OpenSCADUpdate -Source $root -Directory $state -Install $install -CheckOnly -BuildLocally
    Assert-Test ($script:builds -eq 0) 'Check-only does not build'
    $script:target = 'a' * 40
    Invoke-OpenSCADUpdate -Source $root -Directory $state -Install $install -CheckOnly -BuildLocally
    Assert-Test (-not (Test-Path -LiteralPath $shortcutPath)) 'Check-only does not create a shortcut'
    Invoke-OpenSCADUpdate -Source $root -Directory $state -Install $install -BuildLocally
    Assert-Test ($script:builds -eq 0) 'Same upstream commit does not build'
    Assert-Test (Test-Path -LiteralPath $shortcutPath) 'Up-to-date run repairs missing desktop shortcut'
    $script:target = 'b' * 40
    $script:allowAncestry = $false
    Assert-Throws { Invoke-OpenSCADUpdate -Source $root -Directory $state -Install $install } 'not on upstream master'
    Assert-Test ($script:builds -eq 0) 'Rejected source does not build'
    $script:allowAncestry = $true
    function Assert-Arm64 {}
    $script:steps = [Collections.Generic.List[string]]::new()
    $script:rejectPublication = $false
    function Build-Nightly {
        $script:builds++
        $script:steps.Add('build')
        [pscustomobject]@{path = $build; log = (Join-Path $root 'build.log'); commit = ('d' * 40); checkout = $root}
    }
    function Publish-TestedSource {
        param($Git, $PushUrl, $Directory, $Built, $Version, $Upstream)
        $script:steps.Add('publish')
        if ($script:rejectPublication) { throw 'Injected publication failure' }
        Assert-Test ($Built.commit -ceq ('d' * 40) -and $Upstream -ceq $script:target) 'Publishes tested candidate'
    }
    $script:originalInstall = (Get-Command Install-Nightly).ScriptBlock
    function Install-Nightly {
        param($Build, $Install, $Directory, $State, $ExpectedInstalledHash)
        $script:steps.Add('install')
        & $script:originalInstall $Build $Install $Directory $State $ExpectedInstalledHash
    }
    $script:originalShortcut = (Get-Command Update-OpenSCADDesktopShortcut).ScriptBlock
    function Update-OpenSCADDesktopShortcut {
        param($Desktop, $Install, $Source)
        $script:steps.Add('shortcut')
        & $script:originalShortcut $Desktop $Install $Source
    }
    Invoke-OpenSCADUpdate -Source $root -Directory $state -Install $install -ValidateOnly -BuildLocally
    Assert-Test (($script:steps -join ',') -ceq 'build') 'Validation does not publish or install'
    $script:steps.Clear()
    $script:rejectPublication = $true
    Assert-Throws { Invoke-OpenSCADUpdate -Source $root -Directory $state -Install $install -BuildLocally } 'Injected publication failure'
    Assert-Test (($script:steps -join ',') -ceq 'build,publish') 'Failed publication prevents installation and shortcut changes'
    $installedState = Get-Content -LiteralPath (Join-Path $state 'state.json') -Raw | ConvertFrom-Json
    Assert-Test ($installedState.upstream_commit -ceq ('a' * 40)) 'Failed publication preserves installed state'
    $script:rejectPublication = $false
    $script:steps.Clear()
    Use-TestShortcut $shortcutPath {
        param($shortcut)
        $shortcut.TargetPath = Join-Path $root 'another-app.exe'
        $shortcut.Save()
    }
    Assert-Throws { Invoke-OpenSCADUpdate -Source $root -Directory $state -Install $install -PublishSource -BuildLocally } 'installed successfully.*shortcut update failed.*another application'
    Assert-Test (($script:steps -join ',') -ceq 'build,publish,install,shortcut') 'Validated source is published before installation and shortcut'
    $installedState = Get-Content -LiteralPath (Join-Path $state 'state.json') -Raw | ConvertFrom-Json
    Assert-Test ($installedState.upstream_commit -ceq $script:target) 'Shortcut failure does not roll back a completed installation'
    Assert-Test ($installedState.source_commit -ceq ('d' * 40)) 'Installed state records tested candidate commit'
    Assert-Test (-not (Test-Path (Join-Path $state 'needs-attention.json'))) 'Shortcut failure does not leave an installation latch'
    $events = @(Get-Content -LiteralPath (Join-Path $state 'updater.jsonl') | ConvertFrom-Json)
    Assert-Test (@($events | Where-Object event -eq 'installed').Count -eq 1) 'Completed installation is recorded before shortcut failure'
    Use-TestShortcut $shortcutPath {
        param($shortcut)
        $shortcut.TargetPath = Join-Path $root 'scripts\run-windows-arm64.cmd'
        $shortcut.Save()
    }
    $script:steps.Clear()
    Invoke-OpenSCADUpdate -Source $root -Directory $state -Install $install -CheckOnly -PublishSource -BuildLocally
    Assert-Test ($script:steps.Count -eq 0) 'Check-only does not build, publish, install, or change the shortcut'
    Invoke-OpenSCADUpdate -Source $root -Directory $state -Install $install -PublishSource -BuildLocally
    Assert-Test (($script:steps -join ',') -ceq 'shortcut') 'Up-to-date run only repairs shortcut'
    Use-TestShortcut $shortcutPath {
        param($shortcut)
        Assert-Test ($shortcut.TargetPath -ieq (Join-Path $install 'run-openscad-arm64.cmd')) 'Next up-to-date run retries shortcut update'
    }
    $script:steps.Clear()
    $script:releaseReady = $false
    function Get-OpenSCADARM64Release {
        if ($script:releaseReady) {
            [pscustomobject]@{metadata = [pscustomobject]@{source_commit = ('e' * 40); archive_sha256 = ('f' * 64)};
                url = 'https://github.com/example/openscad/releases/tag/test'}
        }
    }
    function Receive-OpenSCADARM64Release {
        $script:steps.Add('download')
        [pscustomobject]@{path = $build; commit = ('e' * 40); url = 'https://github.com/example/openscad/releases/tag/test'}
    }
    Invoke-OpenSCADUpdate -Source $root -Directory $state -Install $install
    Assert-Test ($script:steps.Count -eq 0) 'Missing validated release does not build, install, or update shortcut'
    $script:releaseReady = $true
    Invoke-OpenSCADUpdate -Source $root -Directory $state -Install $install -CheckOnly
    Assert-Test ($script:steps.Count -eq 0) 'Download check-only does not download or install'
    Invoke-OpenSCADUpdate -Source $root -Directory $state -Install $install -ValidateOnly
    Assert-Test (($script:steps -join ',') -ceq 'download') 'Download validation does not install'
    $script:steps.Clear()
    Invoke-OpenSCADUpdate -Source $root -Directory $state -Install $install
    Assert-Test (($script:steps -join ',') -ceq 'download,install,shortcut') 'Download mode installs verified package and updates shortcut last'
    $installedState = Get-Content -LiteralPath (Join-Path $state 'state.json') -Raw | ConvertFrom-Json
    Assert-Test ($installedState.distribution -ceq 'github' -and $installedState.source_commit -ceq ('e' * 40)) 'Downloaded candidate provenance is recorded'
    $script:steps.Clear()
    Invoke-OpenSCADUpdate -Source $root -Directory $state -Install $install
    Assert-Test (($script:steps -join ',') -ceq 'shortcut') 'Current downloaded release does not download again'
    Write-Host 'PASS: updater checks, install, rollback, safety latch, process and tamper checks'
}
finally {
    Remove-Item -LiteralPath $root -Recurse -Force
}
