[CmdletBinding()]
param(
    [string]$StateDirectory = (Join-Path $env:LOCALAPPDATA 'OpenSCADNightlyUpdater'),
    [switch]$PublishSource
)

$ErrorActionPreference = 'Stop'
if (-not (Test-Path -LiteralPath (Join-Path $StateDirectory 'state.json'))) {
    throw 'Initialize the installed ARM64 build before registering the task.'
}
$deployments = [IO.Path]::GetFullPath((Join-Path $StateDirectory 'deployments')).TrimEnd('\') + '\'
$description = 'Download validated OpenSCAD ARM64 nightlies; skip while OpenSCAD is open.'
$previousDescription = 'Build and validate OpenSCAD ARM64 nightlies; skip while OpenSCAD is open.'
$sid = [Security.Principal.WindowsIdentity]::GetCurrent().User.Value
$existing = Get-ScheduledTask -TaskName 'OpenSCAD Nightly ARM64 Update' -ErrorAction SilentlyContinue
$expectedAction = '-File\s+"' + [regex]::Escape($deployments) + '[a-f0-9]{32}\\Update-OpenSCADNightly\.ps1"'
$existingSid = if ($null -ne $existing) {
    if ($existing.Principal.UserId -match '^S-\d-') { $existing.Principal.UserId }
    else { [Security.Principal.NTAccount]::new($existing.Principal.UserId).Translate([Security.Principal.SecurityIdentifier]).Value }
}
if ($null -ne $existing -and
    ($existing.Description -cnotin @($description, $previousDescription) -or @($existing.Actions).Count -ne 1 -or
     $existingSid -cne $sid -or $existing.Actions[0].Arguments -notmatch $expectedAction)) {
    throw 'A different scheduled task already uses the updater task name.'
}
$runtime = Join-Path $deployments ([guid]::NewGuid().ToString('N'))
$scriptPath = Join-Path $runtime 'Update-OpenSCADNightly.ps1'
New-Item -ItemType Directory -Path $runtime -Force | Out-Null
foreach ($name in @('Get-OpenSCADNightly.ps1', 'Get-OpenSCADARM64Release.ps1', 'Update-OpenSCADNightly.ps1', 'run-openscad-arm64.cmd')) {
    Copy-Item -LiteralPath (Join-Path $PSScriptRoot $name) -Destination $runtime -Force
}
$patches = Join-Path $runtime 'patches'
New-Item -ItemType Directory -Path $patches -Force | Out-Null
Get-ChildItem -LiteralPath (Join-Path $PSScriptRoot 'patches') -File |
    Copy-Item -Destination $patches -Force
$pwsh = (Get-Command pwsh.exe -CommandType Application -ErrorAction Stop | Select-Object -First 1).Source
$publishArgument = if ($PublishSource) { ' -PublishSource' } else { '' }
$action = New-ScheduledTaskAction -Execute $pwsh `
    -Argument "-NoLogo -NoProfile -NonInteractive -WindowStyle Hidden -File `"$scriptPath`" -StateDirectory `"$StateDirectory`"$publishArgument" `
    -WorkingDirectory $runtime
$daily = New-ScheduledTaskTrigger -Daily -At '04:00'
$logon = New-ScheduledTaskTrigger -AtLogOn -User $sid
$logon.Delay = 'PT1M'
$principal = New-ScheduledTaskPrincipal -UserId $sid -LogonType Interactive -RunLevel Limited
$settings = New-ScheduledTaskSettingsSet -StartWhenAvailable -MultipleInstances IgnoreNew `
    -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -ExecutionTimeLimit (New-TimeSpan -Hours 8)
$task = New-ScheduledTask -Action $action -Trigger @($daily, $logon) `
    -Principal $principal -Settings $settings `
    -Description $description
Register-ScheduledTask -TaskName 'OpenSCAD Nightly ARM64 Update' -InputObject $task -Force | Out-Null
Get-ScheduledTask -TaskName 'OpenSCAD Nightly ARM64 Update' |
    Select-Object TaskName, State, @{n = 'Script'; e = { $scriptPath }}
