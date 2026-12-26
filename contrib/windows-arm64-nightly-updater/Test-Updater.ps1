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
    New-Item -ItemType Directory -Path $install, $build, $state -Force | Out-Null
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
if "%3"=="remote" echo https://github.com/openscad/openscad.git
if "%3"=="rev-parse" echo bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb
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
    Invoke-OpenSCADUpdate -Source $root -Directory $state -Install $install
    Assert-Test ($script:builds -eq 0) 'Same upstream commit does not build'
    $script:target = 'b' * 40
    $script:allowAncestry = $false
    Assert-Throws { Invoke-OpenSCADUpdate -Source $root -Directory $state -Install $install } 'not on upstream master'
    Assert-Test ($script:builds -eq 0) 'Rejected source does not build'
    Write-Host 'PASS: updater checks, install, rollback, safety latch, process and tamper checks'
}
finally {
    Remove-Item -LiteralPath $root -Recurse -Force
}
