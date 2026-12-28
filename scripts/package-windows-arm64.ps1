[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$Install,
    [Parameter(Mandatory)][string]$Toolchain,
    [Parameter(Mandatory)][string]$Log
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
$bin = Join-Path $Toolchain 'bin'
& (Join-Path $bin 'windeployqt.exe') --release --compiler-runtime --no-opengl-sw `
    --include-plugins qoffscreen `
    --dir $Install --plugindir (Join-Path $Install 'plugins') (Join-Path $Install 'openscad.exe') `
    2>&1 | Tee-Object -FilePath $Log -Append | Out-Host
if ($LASTEXITCODE -ne 0) { throw 'Qt runtime deployment failed.' }
[IO.File]::WriteAllText((Join-Path $Install 'qt.conf'), "[Paths]`nPrefix=.`nPlugins=plugins`nTranslations=translations`n")

$queue = [Collections.Generic.Queue[string]]::new()
$seen = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
foreach ($file in (Get-ChildItem -LiteralPath $Install -Recurse -File |
    Where-Object Extension -In '.exe', '.com', '.dll')) {
    $queue.Enqueue($file.FullName)
}
while ($queue.Count) {
    $file = $queue.Dequeue()
    if (-not $seen.Add($file)) { continue }
    $headers = & (Join-Path $bin 'llvm-objdump.exe') -p $file 2>&1
    if ($LASTEXITCODE -ne 0) { throw "Cannot inspect runtime dependencies: $file" }
    foreach ($line in $headers) {
        if ("$line" -cnotmatch '^\s*DLL Name:\s*(\S+)\s*$') { continue }
        $name = $Matches[1]
        if ($name -notmatch '^[A-Za-z0-9_.+-]+\.(dll|drv)$') { throw "Invalid dependency name: $name" }
        if ($name -match '^(api|ext)-ms-win-') { continue }
        $destination = Join-Path $Install $name
        $source = Join-Path $bin $name
        if (Test-Path -LiteralPath $destination -PathType Leaf) {
            $queue.Enqueue($destination)
        }
        elseif (Test-Path -LiteralPath (Join-Path $env:SystemRoot "System32\$name") -PathType Leaf) {
            continue
        }
        elseif (Test-Path -LiteralPath $source -PathType Leaf) {
            Copy-Item -LiteralPath $source -Destination $destination
            $queue.Enqueue($destination)
        }
        else { throw "Unresolved runtime dependency '$name' imported by '$file'." }
    }
}
foreach ($file in (Get-ChildItem -LiteralPath $Install -Recurse -File |
    Where-Object Extension -In '.exe', '.com', '.dll')) {
    $reader = [IO.BinaryReader]::new([IO.File]::OpenRead($file.FullName))
    try {
        if ($reader.ReadUInt16() -ne 0x5a4d) { throw "Not a PE runtime: $($file.Name)" }
        $reader.BaseStream.Position = 0x3c
        $offset = $reader.ReadInt32()
        if ($offset -lt 0 -or $offset -gt $reader.BaseStream.Length - 6) { throw "Invalid PE header: $($file.Name)" }
        $reader.BaseStream.Position = $offset
        if ($reader.ReadUInt32() -ne 0x4550 -or $reader.ReadUInt16() -ne 0xaa64) {
            throw "Non-ARM64 runtime in package: $($file.FullName)"
        }
    }
    finally { $reader.Dispose() }
}
Copy-Item -LiteralPath (Join-Path $Toolchain 'share\licenses') -Destination (Join-Path $Install 'licenses') -Recurse
New-Item -ItemType Directory -Path (Join-Path $Install 'etc') -Force | Out-Null
Copy-Item -LiteralPath (Join-Path $Toolchain 'etc\fonts') -Destination (Join-Path $Install 'etc\fonts') -Recurse
Copy-Item -LiteralPath (Join-Path (Split-Path -Parent $PSScriptRoot) 'COPYING') -Destination $Install
Copy-Item -LiteralPath (Join-Path $PSScriptRoot 'run-openscad-portable.cmd') -Destination $Install
Copy-Item -LiteralPath (Join-Path $PSScriptRoot 'run-openscad-portable.cmd') -Destination (Join-Path $Install 'run-openscad-arm64.cmd')
$manifest = @(Get-ChildItem -LiteralPath $Install -Recurse -File | Sort-Object FullName | ForEach-Object {
    @{path = [IO.Path]::GetRelativePath($Install, $_.FullName); sha256 = (Get-FileHash $_.FullName).Hash.ToLowerInvariant()}
})
ConvertTo-Json -InputObject $manifest -Depth 3 |
    Set-Content -LiteralPath (Join-Path $Install 'runtime-manifest.json') -Encoding utf8
Write-Output "Bundled and architecture-checked $($seen.Count) runtime files."
