$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName System.IO.Compression, System.IO.Compression.FileSystem

$output = Join-Path (Split-Path -Parent $PSScriptRoot) 'outputs'
[void][IO.Directory]::CreateDirectory($output)
$destination = Join-Path $output 'Ikona-Portable.zip'
$temporary = Join-Path $output ('Ikona-Portable-' + [guid]::NewGuid().ToString('N') + '.zip')
$files = @('Abrir Ikona.cmd', 'FotoArchivo.ps1', 'Catalog.cs', 'FileActions.cs', 'Gallery.cs',
    'Gallery.xaml', 'Organization.ps1', 'PhotoMetadata.cs', 'Video.cs', 'OfflineLocalities.cs',
    'README.md', 'assets/Ikona.ico', 'assets/Ikona.png', 'assets/geonames-localities.tsv.gz')
try {
    $archive = [IO.Compression.ZipFile]::Open($temporary, [IO.Compression.ZipArchiveMode]::Create)
    try {
        foreach ($file in $files) {
            $source = Join-Path $PSScriptRoot $file
            [void][IO.Compression.ZipFileExtensions]::CreateEntryFromFile($archive, $source, "Ikona Portable/$file")
        }
    } finally { $archive.Dispose() }
    if ([IO.File]::Exists($destination)) { [IO.File]::Replace($temporary, $destination, [NullString]::Value) }
    else { [IO.File]::Move($temporary, $destination) }
    $destination
} finally {
    if ([IO.File]::Exists($temporary)) { [IO.File]::Delete($temporary) }
}
