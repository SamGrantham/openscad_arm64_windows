$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'Get-OpenSCADNightly.ps1') -LibraryOnly

function Assert-Test {
    param([bool]$Condition, [string]$Message)
    if (-not $Condition) { throw "FAIL: $Message" }
}

function Assert-Throws {
    param([scriptblock]$Action)
    $failed = $false
    try { & $Action } catch { $failed = $true }
    Assert-Test $failed 'Expected an error.'
}

$links = @('OpenSCAD-2026.12.25-x86-64.zip', 'OpenSCAD-2026.12.26-x86-64.zip',
    'OpenSCAD-2026.12.27-x86-64.zip.sha256', 'OpenSCAD-2026.12.28.dmg')
Assert-Test ((Get-LatestNightlyName $links) -ceq 'OpenSCAD-2026.12.26-x86-64.zip') 'Latest ZIP selection'
Assert-Throws { Get-LatestNightlyName @('other.zip') }
$text = "before2026.12.26`0" + "2c46d805`0 (git after"
Assert-Test ((Get-NightlyCommitFromText $text '2026.12.26') -ceq '2c46d805') 'Commit extraction'
Assert-Throws { Get-NightlyCommitFromText $text '2026.12.25' }
$ambiguous = $text + "2026.12.26`0" + "12345678`0 (git "
Assert-Throws { Get-NightlyCommitFromText $ambiguous '2026.12.26' }
Assert-Throws { Get-SourceRelation (Join-Path $env:TEMP ([guid]::NewGuid().ToString('N'))) '2c46d805' }

$zip = Join-Path $env:TEMP ("OpenSCAD-checker-test-$([guid]::NewGuid().ToString('N')).zip")
try {
    $archive = [IO.Compression.ZipFile]::Open($zip, [IO.Compression.ZipArchiveMode]::Create)
    try {
        $entry = $archive.CreateEntry('OpenSCAD-2026.12.26-x86-64/openscad.exe')
        $writer = [IO.StreamWriter]::new($entry.Open(), [Text.Encoding]::ASCII)
        try { $writer.Write($text) } finally { $writer.Dispose() }
    }
    finally { $archive.Dispose() }
    Assert-Test ((Get-NightlyCommitFromZip $zip '2026.12.26') -ceq '2c46d805') 'ZIP revision extraction'
    Assert-Throws { Get-NightlyCommitFromZip $zip '2026.12.25' }
}
finally {
    if (Test-Path -LiteralPath $zip) { Remove-Item -LiteralPath $zip }
}
Write-Host 'PASS: nightly selection and revision identification'
