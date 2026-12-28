[CmdletBinding()]
param([Parameter(Mandatory)][string]$ArchiveDirectory, [string]$ExpectedCommit = $env:GITHUB_SHA)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
if ([Runtime.InteropServices.RuntimeInformation]::OSArchitecture -ne 'Arm64') {
    throw 'Package validation requires native Windows ARM64.'
}
$provenance = Get-Content -LiteralPath (Join-Path $ArchiveDirectory 'provenance.json') -Raw | ConvertFrom-Json
$archives = @(Get-ChildItem -LiteralPath $ArchiveDirectory -Filter 'OpenSCAD-*.zip' -File)
if ($archives.Count -ne 1 -or $provenance.standalone -ne $true) { throw 'Expected one standalone ARM64 package.' }
$archive = $archives[0]
$hash = (Get-FileHash $archive.FullName).Hash.ToLowerInvariant()
if ($hash -cne $provenance.archive_sha256 -or
    (Get-Content -LiteralPath ($archive.FullName + '.sha256') -Raw).Trim() -cne "$hash  $($archive.Name)") {
    throw 'Package checksum verification failed.'
}
if ($provenance.source_commit -cne $ExpectedCommit) { throw 'Package is not from the tested candidate revision.' }
$package = Join-Path $env:RUNNER_TEMP 'OpenSCAD portable validation'
Expand-Archive -LiteralPath $archive.FullName -DestinationPath $package
$manifest = @(Get-Content -LiteralPath (Join-Path $package 'runtime-manifest.json') -Raw | ConvertFrom-Json)
$files = @(Get-ChildItem -LiteralPath $package -Recurse -File |
    Where-Object FullName -NE (Join-Path $package 'runtime-manifest.json'))
if ($manifest.Count -ne $files.Count) { throw 'Package file count does not match its manifest.' }
$seen = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
foreach ($entry in $manifest) {
    $path = [IO.Path]::GetFullPath((Join-Path $package $entry.path))
    if (-not $path.StartsWith($package + '\', [StringComparison]::OrdinalIgnoreCase) -or -not $seen.Add($path)) {
        throw 'Invalid or duplicate package manifest path.'
    }
    if ((Get-FileHash -LiteralPath $path).Hash.ToLowerInvariant() -cne $entry.sha256) {
        throw "Package file hash mismatch: $($entry.path)"
    }
}
foreach ($required in 'openscad.exe', 'openscad.com', 'Qt6Core.dll', 'plugins\platforms\qwindows.dll',
    'qt.conf', 'COPYING', 'run-openscad-portable.cmd', 'run-openscad-arm64.cmd', 'etc\fonts\fonts.conf') {
    if (-not (Test-Path -LiteralPath (Join-Path $package $required) -PathType Leaf)) {
        throw "Missing package runtime: $required"
    }
}
foreach ($required in 'color-schemes', 'examples', 'fonts', 'libraries', 'locale', 'shaders', 'templates') {
    if (-not (Test-Path -LiteralPath (Join-Path $package $required) -PathType Container)) {
        throw "Missing package resource directory: $required"
    }
}

$env:PATH = "$env:SystemRoot\System32;$env:SystemRoot"
foreach ($name in 'QT_PLUGIN_PATH', 'QT_QPA_PLATFORM_PLUGIN_PATH', 'QML2_IMPORT_PATH', 'MSYSTEM') {
    if (Test-Path "Env:\$name") { Remove-Item "Env:\$name" }
}
$env:FONTCONFIG_PATH = Join-Path $package 'etc\fonts'
$env:FONTCONFIG_FILE = Join-Path $env:FONTCONFIG_PATH 'fonts.conf'
Set-Location -LiteralPath $env:RUNNER_TEMP
$logDirectory = Join-Path $ArchiveDirectory 'clean-validation'
New-Item -ItemType Directory -Path $logDirectory | Out-Null
$script:testNumber = 0
function Invoke-Package {
    param([string[]]$Arguments)
    $script:testNumber++
    $stdout = Join-Path $logDirectory "$script:testNumber-stdout.txt"
    $stderr = Join-Path $logDirectory "$script:testNumber-stderr.txt"
    $quoted = ($Arguments | ForEach-Object { '"' + $_.Replace('"', '\"') + '"' }) -join ' '
    $process = Start-Process -FilePath (Join-Path $package 'openscad.exe') -ArgumentList $quoted `
        -RedirectStandardOutput $stdout -RedirectStandardError $stderr -PassThru
    try {
        if (-not $process.WaitForExit(60000)) { throw 'Packaged OpenSCAD command timed out.' }
        $process.WaitForExit()
        Get-Content -LiteralPath $stdout, $stderr | Out-Host
        if ($process.ExitCode -ne 0) { throw "Packaged OpenSCAD failed: $($process.ExitCode)" }
        (Get-Content -LiteralPath $stdout, $stderr -Raw) -join "`n"
    }
    finally {
        if (-not $process.HasExited) { Stop-Process -Id $process.Id -Force }
        $process.Dispose()
    }
}
$version = Invoke-Package @('--version')
if ($version -notmatch [regex]::Escape($provenance.version)) { throw 'Packaged version mismatch.' }
$model = Join-Path $logDirectory 'cube.scad'
[IO.File]::WriteAllText($model, 'cube([10, 10, 10]);')
foreach ($backend in 'cgal', 'manifold') {
    $stl = Join-Path $logDirectory "$backend.stl"
    Invoke-Package @('--backend', $backend, '--export-format', 'binstl', '-o', $stl, $model) | Out-Null
    $bytes = [IO.File]::ReadAllBytes($stl)
    if ($bytes.Length -lt 84) { throw "Invalid $backend STL." }
    $triangles = [BitConverter]::ToUInt32($bytes, 80)
    if ($triangles -ne 12 -or $bytes.Length -ne (84 + 50 * $triangles)) {
        throw "Unexpected $backend cube STL geometry."
    }
}

$env:QT_QPA_PLATFORM = 'offscreen'
$env:QT_DEBUG_PLUGINS = '1'
$guiError = Join-Path $logDirectory 'gui-stderr.txt'
$gui = Start-Process -FilePath (Join-Path $package 'openscad.exe') -ArgumentList ('"' + $model + '"') `
    -RedirectStandardError $guiError -PassThru
try {
    Start-Sleep -Seconds 10
    if ($gui.HasExited) { throw "Packaged GUI exited during startup: $($gui.ExitCode)" }
    $loadedModules = @($gui.Modules | ForEach-Object { $_.FileName })
    foreach ($requiredModule in 'Qt6Core.dll', 'plugins\platforms\qoffscreen.dll') {
        if ($loadedModules -inotcontains (Join-Path $package $requiredModule)) {
            throw "Packaged GUI did not load its bundled runtime: $requiredModule"
        }
    }
    $loadedModules | Set-Content -LiteralPath (Join-Path $logDirectory 'gui-loaded-modules.txt') -Encoding utf8
}
finally {
    if (-not $gui.HasExited) { Stop-Process -Id $gui.Id -Force }
    $gui.Dispose()
}
@{
    source_commit = $provenance.source_commit
    archive_sha256 = $hash
    result = 'passed'
    checks = @('manifest', 'version', 'CGAL cube STL', 'Manifold cube STL', 'Qt GUI startup')
    dependency_installation = $false
    path = $env:PATH
    gui_platform = 'offscreen; interactive desktop validation remains separate'
} | ConvertTo-Json -Depth 3 | Set-Content -LiteralPath (Join-Path $logDirectory 'result.json') -Encoding utf8
Write-Output 'PASS: portable ARM64 package validated without MSYS2 on PATH or installed dependencies.'
