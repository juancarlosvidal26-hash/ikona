param([string]$SourceImage)
$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName System.Drawing

$assetDirectory = Join-Path $PSScriptRoot 'assets'
$pngPath = Join-Path $assetDirectory 'Ikona.png'
$inputPath = if ($SourceImage) { (Resolve-Path -LiteralPath $SourceImage).Path } else { $pngPath }
$inputStream = [IO.MemoryStream]::new([IO.File]::ReadAllBytes($inputPath))
$source = [Drawing.Image]::FromStream($inputStream)

function Export-IconFrame([Drawing.Image]$Image, [int]$Size) {
    $bitmap = [Drawing.Bitmap]::new($Size, $Size, [Drawing.Imaging.PixelFormat]::Format32bppArgb)
    $graphics = [Drawing.Graphics]::FromImage($bitmap)
    $stream = [IO.MemoryStream]::new()
    try {
        $graphics.CompositingMode = 'SourceCopy'
        $graphics.InterpolationMode = 'HighQualityBicubic'
        $graphics.PixelOffsetMode = 'HighQuality'
        $scale = $Size / [Math]::Max($Image.Width, $Image.Height)
        $width = [int]($Image.Width * $scale)
        $height = [int]($Image.Height * $scale)
        $graphics.DrawImage($Image, [Drawing.Rectangle]::new([int](($Size - $width) / 2), [int](($Size - $height) / 2), $width, $height))
        $bitmap.Save($stream, [Drawing.Imaging.ImageFormat]::Png)
        return ,$stream.ToArray()
    } finally {
        $stream.Dispose()
        $graphics.Dispose()
        $bitmap.Dispose()
    }
}

try {
    $frames = @(foreach ($size in 16, 24, 32, 48, 64, 128, 256) {
        [pscustomobject]@{ Size = $size; Bytes = (Export-IconFrame $source $size) }
    })
} finally {
    $source.Dispose()
    $inputStream.Dispose()
}
if ($SourceImage) { [IO.File]::WriteAllBytes($pngPath, $frames[-1].Bytes) }

$icon = [IO.MemoryStream]::new()
$writer = [IO.BinaryWriter]::new($icon)
try {
    $writer.Write([UInt16]0)
    $writer.Write([UInt16]1)
    $writer.Write([UInt16]$frames.Count)
    $offset = 6 + 16 * $frames.Count
    foreach ($frame in $frames) {
        $dimension = if ($frame.Size -eq 256) { [byte]0 } else { [byte]$frame.Size }
        $writer.Write($dimension)
        $writer.Write($dimension)
        $writer.Write([byte]0)
        $writer.Write([byte]0)
        $writer.Write([UInt16]1)
        $writer.Write([UInt16]32)
        $writer.Write([UInt32]$frame.Bytes.Length)
        $writer.Write([UInt32]$offset)
        $offset += $frame.Bytes.Length
    }
    foreach ($frame in $frames) { $writer.Write([byte[]]$frame.Bytes) }
    $writer.Flush()
    [IO.File]::WriteAllBytes((Join-Path $assetDirectory 'Ikona.ico'), $icon.ToArray())
} finally {
    $writer.Dispose()
    $icon.Dispose()
}
