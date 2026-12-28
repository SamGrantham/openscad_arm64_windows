$ErrorActionPreference = 'Stop'
$script:registered = $null

function Get-ScheduledTask {
    [CmdletBinding()]
    param([string]$TaskName)
    $script:registered
}
function New-ScheduledTaskAction {
    param($Execute, $Argument, $WorkingDirectory)
    [pscustomobject]@{Execute = $Execute; Arguments = $Argument; WorkingDirectory = $WorkingDirectory}
}
function New-ScheduledTaskTrigger {
    param([switch]$Daily, $At, [switch]$AtLogOn, $User)
    [pscustomobject]@{Delay = $null}
}
function New-ScheduledTaskPrincipal {
    param($UserId, $LogonType, $RunLevel)
    [pscustomobject]@{UserId = $UserId; LogonType = $LogonType; RunLevel = $RunLevel}
}
function New-ScheduledTaskSettingsSet {
    param([switch]$StartWhenAvailable, $MultipleInstances, [switch]$AllowStartIfOnBatteries,
        [switch]$DontStopIfGoingOnBatteries, $ExecutionTimeLimit)
    [pscustomobject]@{}
}
function New-ScheduledTask {
    param($Action, $Trigger, $Principal, $Settings, $Description)
    [pscustomobject]@{Actions = @($Action); Principal = $Principal; Description = $Description}
}
function Register-ScheduledTask {
    param($TaskName, $InputObject, [switch]$Force)
    $script:registered = $InputObject
}

$root = Join-Path ([IO.Path]::GetTempPath()) ('OpenSCADTask-test-' + [guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path $root | Out-Null
try {
    [IO.File]::WriteAllText((Join-Path $root 'state.json'), '{}')
    . (Join-Path $PSScriptRoot 'Register-OpenSCADNightlyTask.ps1') -StateDirectory $root | Out-Null
    $first = $script:registered.Actions[0].Arguments
    if ($first -match '-PublishSource\b') { throw 'FAIL: source publication requires opt-in' }
    if ($first -notmatch '-File\s+"([^"]+)"') { throw 'FAIL: first task action' }
    $firstScript = $Matches[1]
    if (-not (Test-Path -LiteralPath $firstScript)) { throw 'FAIL: first deployment missing' }

    $script:registered.Description = 'Build and validate OpenSCAD ARM64 nightlies; skip while OpenSCAD is open.'
    . (Join-Path $PSScriptRoot 'Register-OpenSCADNightlyTask.ps1') -StateDirectory $root -PublishSource | Out-Null
    if ($script:registered.Description -notlike 'Download validated*') { throw 'FAIL: task description migration' }
    $second = $script:registered.Actions[0].Arguments
    if ($second -notmatch ' -PublishSource$') { throw 'FAIL: publishing flag missing from task action' }
    if ($first -ceq $second -or -not (Test-Path -LiteralPath $firstScript)) {
        throw 'FAIL: re-registration must retain the previous deployment'
    }

    $script:registered.Description = 'An unrelated task'
    $failed = $false
    try { . (Join-Path $PSScriptRoot 'Register-OpenSCADNightlyTask.ps1') -StateDirectory $root }
    catch { $failed = $_.Exception.Message -match 'different scheduled task' }
    if (-not $failed) { throw 'FAIL: unrelated task must not be overwritten' }
    Write-Host 'PASS: task deployment, re-registration and task ownership checks'
}
finally {
    Remove-Item -LiteralPath $root -Recurse -Force
}
