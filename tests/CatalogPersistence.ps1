$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSScriptRoot
$source = [IO.File]::ReadAllText((Join-Path $root 'FotoArchivo.ps1'))
. ([scriptblock]::Create(($source.Substring(0, $source.IndexOf('$script:Photos')).Replace('$PSScriptRoot', '$root'))))
$ast = [System.Management.Automation.Language.Parser]::ParseInput($source, [ref]$null, [ref]$null)
foreach ($function in $ast.EndBlock.Statements | Where-Object {
    $_ -is [System.Management.Automation.Language.FunctionDefinitionAst] -and
    $_.Name -in 'Save-Settings','Open-CatalogWriter','Write-CatalogRecord'
}) {
    . ([scriptblock]::Create($function.Extent.Text))
}

$temp = Join-Path ([IO.Path]::GetTempPath()) ([guid]::NewGuid().ToString('N'))
[void][IO.Directory]::CreateDirectory($temp)
$script:SettingsPath = Join-Path $temp 'settings.json'
$catalogPath = Join-Path $temp 'catalog.jsonl'
try {
    Save-Settings $temp @() $false $false
    Save-Settings $temp @('F:\fotos') $true $false
    $settings = [IO.File]::ReadAllText($script:SettingsPath) | ConvertFrom-Json
    if (-not $settings.AutoOrganize -or $settings.AdditionalFolders[0] -ne 'F:\fotos' -or
        @(Get-ChildItem -LiteralPath $temp -Filter '*.tmp').Count) { throw 'Settings replacement failed.' }

    $oldPath = Join-Path $temp 'original.jpg'
    $newPath = Join-Path $temp 'new.jpg'
    $date = ([datetime]'2023-09-18').ToBinary()
    $cache = Open-CatalogWriter $catalogPath $null
    try {
        Write-CatalogRecord $cache @{ Path = $oldPath; Date = $date }
        Write-CatalogRecord $cache @{ Path = $newPath; PreviousPath = $oldPath; Date = 'invalid' }
        if ($cache.Failed) { throw 'Catalog writer failed.' }
    } finally { if ($cache.Writer) { $cache.Writer.Dispose() } }
    $journal = [FotoArchivo.CatalogJournal]::new([string[]]@($temp))
    $journal.Read($catalogPath)
    if (-not $journal.Photos.ContainsKey($oldPath) -or $journal.Photos.ContainsKey($newPath)) {
        throw 'A damaged move must preserve the prior valid record.'
    }

    $cache = Open-CatalogWriter $catalogPath $null
    try {
        Write-CatalogRecord $cache @{ Path = $newPath; PreviousPath = $oldPath; Date = $date }
        if ($cache.Failed) { throw 'Catalog writer failed.' }
    } finally { if ($cache.Writer) { $cache.Writer.Dispose() } }
    $journal.Read($catalogPath)
    if ($journal.Photos.ContainsKey($oldPath) -or -not $journal.Photos.ContainsKey($newPath)) {
        throw 'A valid move must replace the prior record.'
    }
    'Catalog and settings persistence checks passed.'
} finally {
    [IO.File]::Delete($script:SettingsPath)
    [IO.File]::Delete($catalogPath)
    [IO.Directory]::Delete($temp)
}
