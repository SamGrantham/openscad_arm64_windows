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
    if ($script:running) { [pscustomobject]@{Id = 123} }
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
    Assert-Test (Test-Path (Join-Path $install 'previous.txt')) 'Running application leaves installation unchanged'
    $script:running = $false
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
    function Get-OpenSCADNightly { throw 'Network should not be called while OpenSCAD runs' }
    Invoke-OpenSCADUpdate -Source $root -Directory $state -Install $install
    Assert-Test (Test-Path (Join-Path $state 'notices.json')) 'Running application queues notice'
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
    Invoke-OpenSCADUpdate -Source $root -Directory $state -Install $install -CheckOnly
    Assert-Test ($script:builds -eq 0) 'Check-only does not build'
    $script:target = 'a' * 40
    Invoke-OpenSCADUpdate -Source $root -Directory $state -Install $install -CheckOnly
    Assert-Test (-not (Test-Path -LiteralPath $shortcutPath)) 'Check-only does not create a shortcut'
    Invoke-OpenSCADUpdate -Source $root -Directory $state -Install $install
    Assert-Test ($script:builds -eq 0) 'Same upstream commit does not build'
    Assert-Test (Test-Path -LiteralPath $shortcutPath) 'Up-to-date run repairs missing desktop shortcut'
    $script:target = 'b' * 40
    $script:allowAncestry = $false
    Assert-Throws { Invoke-OpenSCADUpdate -Source $root -Directory $state -Install $install } 'not on upstream master'
    Assert-Test ($script:builds -eq 0) 'Rejected source does not build'
    $script:allowAncestry = $true
    function Assert-Arm64 {}
    function Build-Nightly {
        $script:builds++
        [pscustomobject]@{path = $build; log = (Join-Path $root 'build.log')}
    }
    Use-TestShortcut $shortcutPath {
        param($shortcut)
        $shortcut.TargetPath = Join-Path $root 'another-app.exe'
        $shortcut.Save()
    }
    Assert-Throws { Invoke-OpenSCADUpdate -Source $root -Directory $state -Install $install -PublishSource } 'installed successfully.*shortcut update failed.*another application'
    $published = Join-Path $root 'published.txt'
    Assert-Test (-not (Test-Path $published)) 'Source is not pushed before shortcut finalization'
    $installedState = Get-Content -LiteralPath (Join-Path $state 'state.json') -Raw | ConvertFrom-Json
    Assert-Test ($installedState.upstream_commit -ceq $script:target) 'Shortcut failure does not roll back a completed installation'
    Assert-Test (-not (Test-Path (Join-Path $state 'needs-attention.json'))) 'Shortcut failure does not leave an installation latch'
    $events = @(Get-Content -LiteralPath (Join-Path $state 'updater.jsonl') | ConvertFrom-Json)
    Assert-Test (@($events | Where-Object event -eq 'installed').Count -eq 1) 'Completed installation is recorded before shortcut failure'
    Use-TestShortcut $shortcutPath {
        param($shortcut)
        $shortcut.TargetPath = Join-Path $root 'scripts\run-windows-arm64.cmd'
        $shortcut.Save()
    }
    Invoke-OpenSCADUpdate -Source $root -Directory $state -Install $install -CheckOnly -PublishSource
    Assert-Test (-not (Test-Path $published)) 'Check-only never publishes installed source'
    $rejectPush = Join-Path $root 'reject-push'
    New-Item -ItemType File -Path $rejectPush | Out-Null
    Assert-Throws { Invoke-OpenSCADUpdate -Source $root -Directory $state -Install $install -PublishSource } 'local installation remains in place'
    Assert-Test (-not (Test-Path (Join-Path $state 'needs-attention.json'))) 'Publication failure does not latch installation'
    Remove-Item -LiteralPath $rejectPush
    Invoke-OpenSCADUpdate -Source $root -Directory $state -Install $install -PublishSource
    $pushes = @(Get-Content -LiteralPath $published)
    $expectedPush = "https://github.com/example/openscad.git $($script:target):refs/tags/windows-arm64-2026.12.27-bbbbbbbbbbbb"
    Assert-Test ($pushes.Count -eq 2 -and $pushes[0] -ceq $expectedPush -and $pushes[1] -ceq $expectedPush) "Retry pushes only the installed source tag: $($pushes -join '; ')"
    Assert-Test ($script:builds -eq 1) 'Publication retry does not rebuild'
    Use-TestShortcut $shortcutPath {
        param($shortcut)
        Assert-Test ($shortcut.TargetPath -ieq (Join-Path $install 'run-openscad-arm64.cmd')) 'Next up-to-date run retries shortcut update'
    }
    Write-Host 'PASS: updater checks, install, rollback, safety latch, process and tamper checks'
}
finally {
    Remove-Item -LiteralPath $root -Recurse -Force
}
