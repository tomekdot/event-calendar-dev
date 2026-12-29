param (
    [switch]$IncludeTests,
    [switch]$DryRun
)

$ErrorActionPreference = 'Stop'

# Resolve the plugin root (the parent of this tools/ folder).
$root = if ($PSScriptRoot -match 'tools$') { Split-Path $PSScriptRoot } else { $PSScriptRoot }
$root = (Resolve-Path -LiteralPath $root).Path.TrimEnd('\', '/')
Set-Location -LiteralPath $root

# Read info.toml for name and version.
$name = Split-Path $root -Leaf
$version = '0.0.0'
$infoPath = Join-Path $root 'info.toml'
if (Test-Path -LiteralPath $infoPath) {
    $content = Get-Content -LiteralPath $infoPath -Raw
    if ($content -match 'name\s*=\s*"([^"]+)"') { $name = $Matches[1] }
    if ($content -match 'version\s*=\s*"([^"]+)"') { $version = $Matches[1] }
}

$zipName = "$($name.ToLower() -replace '\s+', '-')-v$version.op"
Write-Host "Building $zipName..." -ForegroundColor Cyan

# Collect files to package. Paths inside the archive must mirror the repo
# layout: info.toml at the root, scripts under src/, sounds under assets/sounds/.
# Flattening the files breaks asset lookups and makes the package differ from
# the folder plugin that is tested in game.
$rootFileNames = @(
    '.editorconfig',
    '.gitattributes',
    '.gitignore',
    'AGENTS.md',
    'CHANGELOG.md',
    'LICENSE',
    'README.md',
    'info.toml'
)
$includeDirs = @('assets', 'src', 'tools', '.github')
if ($IncludeTests) { $includeDirs += 'tests' }
$excludeRelativePatterns = @(
    '^dist/',
    '^\.git/',
    '^\.stage/',
    '^assets/screenshots/',
    '\.op$'
)

function Get-RelativeArchivePath {
    param([string]$RootPath, [string]$FullPath)
    $prefix = $RootPath.TrimEnd('\', '/') + [IO.Path]::DirectorySeparatorChar
    if (-not $FullPath.StartsWith($prefix, [StringComparison]::OrdinalIgnoreCase)) {
        throw "File is outside the plugin root: $FullPath"
    }
    return $FullPath.Substring($prefix.Length).Replace('\', '/')
}

$entries = New-Object System.Collections.Generic.List[object]

foreach ($fileName in $rootFileNames) {
    $full = Join-Path $root $fileName
    if (Test-Path -LiteralPath $full -PathType Leaf) {
        $entries.Add([PSCustomObject]@{ Entry = $fileName; FullName = $full })
    }
}

foreach ($dirName in $includeDirs) {
    $dirPath = Join-Path $root $dirName
    if (-not (Test-Path -LiteralPath $dirPath -PathType Container)) { continue }
    $dirFull = (Resolve-Path -LiteralPath $dirPath).Path.TrimEnd('\', '/')
    Get-ChildItem -LiteralPath $dirFull -Recurse -File -Force | ForEach-Object {
        $entryPath = Get-RelativeArchivePath -RootPath $root -FullPath $_.FullName
        if ($entryPath -match '^assets/screenshots/') { return }
        foreach ($pattern in $excludeRelativePatterns) {
            if ($entryPath -match $pattern) { return }
        }
        $entries.Add([PSCustomObject]@{ Entry = $entryPath; FullName = $_.FullName })
    }
}

$entries = @($entries | Sort-Object -Property Entry)
if ($entries.Count -eq 0) { throw 'No files found to package.' }

foreach ($required in @('info.toml', 'src/Main.as', 'assets/sounds/moon-notification.wav')) {
    if (-not ($entries | Where-Object { $_.Entry -eq $required })) {
        throw "Required plugin file is missing: $required"
    }
}

if ($DryRun) {
    $entries | ForEach-Object { Write-Host "Dry-run: $($_.Entry)" }
    return
}

# Build the zip with explicit forward-slash entry names. Windows PowerShell's
# Compress-Archive flattens files passed as a list, which is what produced the
# broken 1.2.0/1.3.0 packages, so use System.IO.Compression directly instead.
Add-Type -AssemblyName System.IO.Compression
Add-Type -AssemblyName System.IO.Compression.FileSystem

$distDir = Join-Path $root 'dist'
New-Item -ItemType Directory -Force -Path $distDir | Out-Null
$destPath = Join-Path $distDir $zipName
$tmpPath = Join-Path $distDir ($zipName + '.tmp')

if (Test-Path -LiteralPath $tmpPath) { Remove-Item -LiteralPath $tmpPath -Force }

$archive = [System.IO.Compression.ZipFile]::Open($tmpPath, [System.IO.Compression.ZipArchiveMode]::Create)
try {
    foreach ($item in $entries) {
        $entry = $archive.CreateEntry($item.Entry, [System.IO.Compression.CompressionLevel]::Optimal)
        $inputStream = [System.IO.File]::Open($item.FullName, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]::ReadWrite)
        $entryStream = $entry.Open()
        try {
            $inputStream.CopyTo($entryStream)
        }
        finally {
            $entryStream.Dispose()
            $inputStream.Dispose()
        }
    }
}
finally {
    $archive.Dispose()
}

# Verify the archive before replacing the previous artifact.
$zip = [System.IO.Compression.ZipFile]::OpenRead($tmpPath)
try {
    $builtEntries = @($zip.Entries | ForEach-Object { $_.FullName })
}
finally {
    $zip.Dispose()
}

$expectedEntries = @($entries | ForEach-Object { $_.Entry })
$missingEntries = @($expectedEntries | Where-Object { $builtEntries -notcontains $_ })
$extraEntries = @($builtEntries | Where-Object { $expectedEntries -notcontains $_ })
$backslashEntries = @($builtEntries | Where-Object { $_ -match '\\' })
$rootScripts = @($builtEntries | Where-Object { $_ -match '^[^/]+\.as$' })
if ($missingEntries.Count -gt 0) { throw "Archive is missing entries: $($missingEntries -join ', ')" }
if ($extraEntries.Count -gt 0) { throw "Archive has unexpected entries: $($extraEntries -join ', ')" }
if ($backslashEntries.Count -gt 0) { throw "Archive entries must use forward slashes: $($backslashEntries -join ', ')" }
if ($rootScripts.Count -gt 0) { throw "Script files were flattened to the archive root: $($rootScripts -join ', ')" }

if (Test-Path -LiteralPath $destPath) { Remove-Item -LiteralPath $destPath -Force }
Move-Item -LiteralPath $tmpPath -Destination $destPath

Write-Host "Done! File created at: $destPath" -ForegroundColor Green
Write-Host "Entries: $($builtEntries.Count)"
