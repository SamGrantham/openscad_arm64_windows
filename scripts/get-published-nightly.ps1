function Get-PublishedNightly {
    $base = 'https://files.openscad.org/snapshots'
    $listing = Invoke-WebRequest "$base/" -TimeoutSec 60
    $names = @($listing.Links.href | Where-Object {
        $_ -cmatch '^OpenSCAD-\d{4}\.\d{2}\.\d{2}-x86-64\.zip$'
    } | Sort-Object -Descending -Unique)
    if (-not $names.Count) { throw 'No published Windows nightly ZIP found.' }
    $name = $names[0]
    if ($name -cnotmatch '^OpenSCAD-(\d{4}\.\d{2}\.\d{2})-x86-64\.zip$') { throw 'Invalid nightly filename.' }
    $version = $Matches[1]
    $checksum = (Invoke-WebRequest "$base/$name.sha256" -TimeoutSec 60).Content
    if ($checksum -is [byte[]]) { $checksum = [Text.Encoding]::ASCII.GetString($checksum) }
    if ($checksum.Trim() -cnotmatch ('^([a-f0-9]{64})\s+\*?' + [regex]::Escape($name) + '$')) {
        throw 'Invalid published nightly checksum.'
    }
    $hash = $Matches[1]
    $path = Join-Path $env:RUNNER_TEMP ('nightly-' + [guid]::NewGuid().ToString('N') + '.zip')
    try {
        Invoke-WebRequest "$base/$name" -OutFile $path -TimeoutSec 900
        if ((Get-FileHash $path).Hash.ToLowerInvariant() -cne $hash) { throw 'Published nightly checksum mismatch.' }
        $archive = [IO.Compression.ZipFile]::OpenRead($path)
        try {
            $entries = @($archive.Entries | Where-Object FullName -CEQ "OpenSCAD-$version-x86-64/openscad.exe")
            if ($entries.Count -ne 1 -or $entries[0].Length -le 0 -or $entries[0].Length -gt 512MB) {
                throw 'Invalid published nightly executable.'
            }
            $stream = $entries[0].Open()
            $memory = [IO.MemoryStream]::new()
            try {
                $stream.CopyTo($memory)
                if ($memory.Length -ne $entries[0].Length) { throw 'Incomplete published executable.' }
                $text = [Text.Encoding]::Latin1.GetString($memory.GetBuffer(), 0, [int]$memory.Length)
                $pattern = [regex]::Escape($version) + '\x00([0-9a-f]{7,40})\x00 \(git '
                $commits = @([regex]::Matches($text, $pattern) |
                    ForEach-Object { $_.Groups[1].Value } | Sort-Object -Unique)
                if ($commits.Count -ne 1) { throw 'Nightly source revision is ambiguous.' }
                [pscustomobject]@{version = $version; commit = $commits[0]}
            }
            finally { $memory.Dispose(); $stream.Dispose() }
        }
        finally { $archive.Dispose() }
    }
    finally { if (Test-Path $path) { Remove-Item -LiteralPath $path } }
}
