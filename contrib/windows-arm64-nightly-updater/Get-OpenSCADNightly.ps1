[CmdletBinding()]
param(
    [string]$SourceDirectory = 'C:\src\openscad_arm64_windows',
    [switch]$LibraryOnly
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

function Get-LatestNightlyName {
    param([string[]]$Links)
    $names = @($Links | Where-Object {
        $_ -cmatch '^OpenSCAD-\d{4}\.\d{2}\.\d{2}-x86-64\.zip$'
    } | Sort-Object -Descending -Unique)
    if ($names.Count -eq 0) { throw 'No published Windows nightly ZIP found.' }
    $names[0]
}

function Get-NightlyCommitFromText {
    param([string]$Text, [string]$Version)
    if ($Version -cnotmatch '^\d{4}\.\d{2}\.\d{2}$') { throw 'Invalid nightly version.' }
    $pattern = [regex]::Escape($Version) + '\x00([0-9a-f]{7,40})\x00 \(git '
    $commits = @([regex]::Matches($Text, $pattern) |
        ForEach-Object { $_.Groups[1].Value } | Sort-Object -Unique)
    if ($commits.Count -ne 1) {
        throw 'Could not identify one unambiguous nightly source commit in the executable.'
    }
    $commits[0]
}

function Get-NightlyCommitFromZip {
    param([string]$Path, [string]$Version)
    $archive = [IO.Compression.ZipFile]::OpenRead($Path)
    try {
        $entries = @($archive.Entries | Where-Object {
            $_.FullName -ceq "OpenSCAD-$Version-x86-64/openscad.exe"
        })
        if ($entries.Count -ne 1 -or $entries[0].Length -le 0 -or
            $entries[0].Length -gt 512MB) {
            throw 'Unexpected nightly executable in ZIP.'
        }
        $stream = $entries[0].Open()
        $memory = [IO.MemoryStream]::new()
        try {
            $stream.CopyTo($memory)
            if ($memory.Length -ne $entries[0].Length) { throw 'Incomplete executable in ZIP.' }
            $text = [Text.Encoding]::Latin1.GetString($memory.GetBuffer(), 0, [int]$memory.Length)
            Get-NightlyCommitFromText $text $Version
        }
        finally {
            $memory.Dispose()
            $stream.Dispose()
        }
    }
    finally { $archive.Dispose() }
}

function Get-OpenSCADNightly {
    $base = 'https://files.openscad.org/snapshots'
    $listing = Invoke-WebRequest "$base/" -TimeoutSec 60
    $name = Get-LatestNightlyName @($listing.Links.href)
    if ($name -cnotmatch '^OpenSCAD-(\d{4}\.\d{2}\.\d{2})-x86-64\.zip$') {
        throw 'Unexpected nightly filename.'
    }
    $version = $Matches[1]
    $checksum = (Invoke-WebRequest "$base/$name.sha256" -TimeoutSec 60).Content
    if ($checksum -is [byte[]]) { $checksum = [Text.Encoding]::ASCII.GetString($checksum) }
    if ($checksum.Trim() -cnotmatch ('^([a-f0-9]{64})\s+\*?' + [regex]::Escape($name) + '$')) {
        throw 'Unexpected nightly checksum response.'
    }
    $expectedHash = $Matches[1]
    $temporary = Join-Path ([IO.Path]::GetTempPath()) ("OpenSCAD-nightly-$([guid]::NewGuid().ToString('N')).zip")
    try {
        Invoke-WebRequest "$base/$name" -OutFile $temporary -TimeoutSec 900
        $actualHash = (Get-FileHash -LiteralPath $temporary -Algorithm SHA256).Hash.ToLowerInvariant()
        if ($actualHash -cne $expectedHash) { throw 'Nightly ZIP checksum mismatch.' }
        $commit = Get-NightlyCommitFromZip $temporary $version
        [pscustomobject]@{ version = $version; commit = $commit; zip_sha256 = $actualHash; url = "$base/$name" }
    }
    finally {
        if (Test-Path -LiteralPath $temporary) { Remove-Item -LiteralPath $temporary }
    }
}

function Get-SourceRelation {
    param([string]$Directory, [string]$Commit)
    $git = Get-Command git.exe -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
    if (-not $git) {
        $fallback = Join-Path $env:LOCALAPPDATA 'Programs\Git\cmd\git.exe'
        if (-not (Test-Path -LiteralPath $fallback)) { throw 'Git executable not found.' }
        $gitPath = $fallback
    }
    else { $gitPath = $git.Source }
    $inside = & $gitPath -C $Directory rev-parse --is-inside-work-tree 2>$null
    if ($LASTEXITCODE -ne 0 -or $inside -cne 'true') {
        throw "Source directory is not a Git worktree: $Directory"
    }
    $resolved = & $gitPath -C $Directory rev-parse --verify "$Commit^{commit}" 2>$null
    if ($LASTEXITCODE -ne 0) { return 'unknown: nightly commit not present locally' }
    & $gitPath -C $Directory merge-base --is-ancestor $resolved HEAD
    if ($LASTEXITCODE -eq 0) { return 'nightly commit is included in HEAD' }
    if ($LASTEXITCODE -eq 1) { return 'nightly commit is not included in HEAD' }
    throw 'Unable to compare nightly commit with source HEAD.'
}

if (-not $LibraryOnly) {
    $nightly = Get-OpenSCADNightly
    $nightly | Add-Member -NotePropertyName source_relation `
        -NotePropertyValue (Get-SourceRelation $SourceDirectory $nightly.commit)
    $nightly | Format-List
}
