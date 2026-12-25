$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSScriptRoot
$source = [IO.File]::ReadAllText((Join-Path $root 'FotoArchivo.ps1'))
. ([scriptblock]::Create(($source.Substring(0, $source.IndexOf('$script:Photos')).Replace('$PSScriptRoot', '$root'))))
$ast = [System.Management.Automation.Language.Parser]::ParseInput($source, [ref]$null, [ref]$null)
foreach ($function in $ast.FindAll({param($node) $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -in @('Convert-ExifText','Read-PhotoMetadata','Get-CatalogPhoto','Get-PhotoMove')}, $true)) {
    . ([scriptblock]::Create($function.Extent.Text))
}
$tempFolder = Join-Path ([IO.Path]::GetTempPath()) ([guid]::NewGuid().ToString())
[void][IO.Directory]::CreateDirectory($tempFolder)
$path = Join-Path $tempFolder 'test.jpeg'
$videoPath = Join-Path $tempFolder 'test.mp4'
try {
    $metadata = [Windows.Media.Imaging.BitmapMetadata]::new('jpg')
    $metadata.SetQuery('/app1/ifd/exif/{ushort=36867}', '2024:09:29 13:52:36')
    $metadata.SetQuery('/app1/ifd/exif/{ushort=36868}', '2024:08:29 13:52:36')
    $metadata.SetQuery('/xmp/xmp:CreateDate', '2024-07-29T13:52:36')
    $bitmap = [Windows.Media.Imaging.BitmapSource]::Create(1, 1, 96, 96, [Windows.Media.PixelFormats]::Bgr24, $null, [byte[]]@(0,0,0), 3)
    $encoder = [Windows.Media.Imaging.JpegBitmapEncoder]::new()
    $encoder.Frames.Add([Windows.Media.Imaging.BitmapFrame]::Create($bitmap, $null, $metadata, $null))
    $stream = [IO.File]::Create($path)
    try { $encoder.Save($stream) } finally { $stream.Dispose() }
    [IO.File]::SetCreationTime($path, [datetime]'2026-01-05T13:02:00')
    [IO.File]::SetLastWriteTime($path, [datetime]'2023-09-18T14:12:00')
    $file = Get-Item -LiteralPath $path
    $capture = [datetime]'2024-07-29T13:52:36'
    $oldest = [datetime]'2023-09-18T14:12:00'
    $photo = Get-CatalogPhoto $file $null
    if ($photo.MetadataDate -ne $capture) { throw "Expected the oldest embedded date, found $($photo.MetadataDate)." }
    $legacy = Read-PhotoMetadata $file
    $legacy.DateTaken = $file.CreationTime
    $legacy.DateSource = 'Legacy'
    $legacy.MetadataDate = [datetime]'2024-09-29T13:52:36'
    $legacy.OldestDateRead = $false
    $legacy.Rotation = 90
    $cached = Get-CatalogPhoto $file $legacy
    if ($photo.DateTaken -ne $oldest -or $cached.DateTaken -ne $oldest -or $cached.MetadataDate -ne $capture -or $cached.Rotation -ne 90) {
        throw 'Fresh and legacy entries must use the oldest date and retain saved rotation.'
    }
    $cached.RootFolder = $tempFolder
    $reserved = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    $move = Get-PhotoMove $cached $reserved
    if ($move.Target -notlike '*\2023\09 - septiembre\Fotos\2023-09-18 -*') { throw "Unexpected destination $($move.Target)" }
    $fallback = [FotoArchivo.PhotoMetadata]::ApplyFileDate([FotoArchivo.Photo]::new(), $file)
    if ($fallback.DateTaken -ne $oldest) { throw 'The oldest Windows date must be used when metadata is missing.' }
    [IO.File]::SetLastWriteTime($path, [datetime]'2026-02-01')
    $file.Refresh()
    if ((Get-CatalogPhoto $file $null).DateTaken -ne $capture) { throw 'Embedded metadata must win when it is oldest.' }
    $fallback = [FotoArchivo.PhotoMetadata]::ApplyFileDate([FotoArchivo.Photo]::new(), $file)
    if ($fallback.DateTaken -ne $file.CreationTime) { throw 'Creation must win when it is oldest.' }
    [IO.File]::SetCreationTime($path, [datetime]'1980-01-01')
    $file.Refresh()
    $fallback = [FotoArchivo.PhotoMetadata]::ApplyFileDate([FotoArchivo.Photo]::new(), $file)
    if ($fallback.DateTaken -ne $file.LastWriteTime) { throw 'Modification must replace placeholder creation.' }
    $videoCapture = [datetime]'2024-09-29T13:52:36'
    $epoch = [datetime]::SpecifyKind([datetime]'1904-01-01', [DateTimeKind]::Utc)
    $seconds = [BitConverter]::GetBytes([uint32]($videoCapture.ToUniversalTime() - $epoch).TotalSeconds)
    [Array]::Reverse($seconds)
    # Minimal QuickTime movie header with a creation timestamp.
    [IO.File]::WriteAllBytes($videoPath, [byte[]](@(0,0,0,24,109,111,111,118,0,0,0,16,109,118,104,100,0,0,0,0) + $seconds))
    [IO.File]::SetCreationTime($videoPath, [datetime]'2026-01-05T13:02:00')
    [IO.File]::SetLastWriteTime($videoPath, $oldest)
    $videoFile = Get-Item -LiteralPath $videoPath
    $video = Get-CatalogPhoto $videoFile $null
    if (-not $video.IsVideo -or $video.MetadataDate -ne $videoCapture -or $video.DateTaken -ne $oldest) {
        throw 'Video modification must win over newer capture and creation dates.'
    }
    $video.OldestDateRead = $false
    $video.DateTaken = $videoCapture
    $video = Get-CatalogPhoto $videoFile $video
    if ($video.DateTaken -ne $oldest) { throw 'Legacy video must use the oldest date.' }
    $video.RootFolder = $tempFolder
    $move = Get-PhotoMove $video $reserved
    if ($move.Target -notlike '*\2023\09 - septiembre\Videos\2023-09-18 -*') { throw "Unexpected video destination $($move.Target)" }
    [IO.File]::SetLastWriteTime($videoPath, [datetime]'2026-02-01')
    $videoFile.Refresh()
    $video = Get-CatalogPhoto $videoFile $video
    if ($video.DateTaken -ne $videoCapture) { throw 'Video capture must win when it is oldest.' }
    [IO.File]::SetCreationTime($videoPath, [datetime]'2022-01-05')
    $videoFile.Refresh()
    $video = Get-CatalogPhoto $videoFile $video
    if ($video.DateTaken -ne $videoFile.CreationTime) { throw 'Video creation must win when it is oldest.' }
    'Photo and video date regression checks passed.'
}
finally {
    [IO.File]::Delete($path)
    [IO.File]::Delete($videoPath)
    [IO.Directory]::Delete($tempFolder)
}
