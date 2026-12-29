# Verifies the release artifact structure and that it matches the plugin layout.
$ErrorActionPreference = 'Stop'

$toolsDir = $PSScriptRoot
if (-not $toolsDir) { $toolsDir = Split-Path -Parent $MyInvocation.MyCommand.Path }
$root = Split-Path -Parent $toolsDir

$name = Split-Path $root -Leaf
$version = '0.0.0'
$infoPath = Join-Path $root 'info.toml'
if (Test-Path -LiteralPath $infoPath) {
    $info = Get-Content -LiteralPath $infoPath -Raw
    if ($info -match 'name\s*=\s*"([^"]+)"') { $name = $Matches[1] }
    if ($info -match 'version\s*=\s*"([^"]+)"') { $version = $Matches[1] }
}

$opName = "$($name.ToLower() -replace '\s+', '-')-v$version.op"
$opPath = Join-Path (Join-Path $root 'dist') $opName

if (-not (Test-Path -LiteralPath $opPath)) {
    Write-Error "Artifact not found: $opPath"
    exit 2
}

$size = (Get-Item -LiteralPath $opPath).Length
if ($size -lt 1024) {
    Write-Error "Artifact too small (<1KB): $size bytes"
    exit 3
}

Add-Type -AssemblyName System.IO.Compression
Add-Type -AssemblyName System.IO.Compression.FileSystem

$zip = [System.IO.Compression.ZipFile]::OpenRead($opPath)
try {
    $entries = @($zip.Entries | ForEach-Object { $_.FullName })
}
finally {
    $zip.Dispose()
}

$errors = New-Object System.Collections.Generic.List[string]

foreach ($required in @('info.toml', 'src/Main.as', 'assets/sounds/moon-notification.wav')) {
    if ($entries -notcontains $required) { $errors.Add("Missing required entry: $required") }
}

$backslashEntries = @($entries | Where-Object { $_ -match '\\' })
if ($backslashEntries.Count -gt 0) {
    $errors.Add("Entries use backslashes instead of forward slashes: $($backslashEntries -join ', ')")
}

$flattenedScripts = @($entries | Where-Object { $_ -match '^[^/]+\.as$' })
if ($flattenedScripts.Count -gt 0) {
    $errors.Add("Script files are flattened to the archive root: $($flattenedScripts -join ', ')")
}

$testEntries = @($entries | Where-Object { $_ -match '^tests/' })
if ($testEntries.Count -gt 0) {
    $errors.Add("Release artifact contains test files: $($testEntries -join ', ')")
}

$sourceEntries = @()
foreach ($relativeDir in @('src', 'assets')) {
    $dirPath = Join-Path $root $relativeDir
    if (-not (Test-Path -LiteralPath $dirPath -PathType Container)) { continue }
    Get-ChildItem -LiteralPath $dirPath -Recurse -File -Force | ForEach-Object {
        $rel = $_.FullName.Substring($root.Length + 1).Replace('\', '/')
        if ($rel -match '^assets/screenshots/') { return }
        $sourceEntries += $rel
    }
}
foreach ($expected in $sourceEntries) {
    if ($entries -notcontains $expected) { $errors.Add("Missing source entry: $expected") }
}
$archiveSourceEntries = @($entries | Where-Object { $_ -match '^(src|assets)/' })
foreach ($packaged in $archiveSourceEntries) {
    if ($sourceEntries -notcontains $packaged) { $errors.Add("Unexpected packaged entry: $packaged") }
}

if ($errors.Count -gt 0) {
    $errors | ForEach-Object { Write-Host "ERROR: $_" -ForegroundColor Red }
    exit 4
}

Write-Host "Artifact OK: $opPath ($size bytes)"
Write-Host "Contains:"
$entries | ForEach-Object { Write-Host " - $_" }
exit 0
