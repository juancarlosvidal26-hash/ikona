param([switch]$Portable)

Add-Type -AssemblyName PresentationFramework, PresentationCore, WindowsBase, System.Drawing, System.Windows.Forms, System.Web.Extensions

if (-not ('FotoArchivo.Photo' -as [type])) {
    $sources = 'Catalog.cs', 'FileActions.cs', 'Gallery.cs', 'PhotoMetadata.cs', 'Video.cs', 'OfflineLocalities.cs' | ForEach-Object { Join-Path $PSScriptRoot $_ }
    Add-Type -Path $sources -ReferencedAssemblies @(
        'System.dll', 'System.Core.dll', 'System.Xaml.dll', 'System.Web.Extensions.dll', 'System.Xml.dll'
        [Windows.Window].Assembly.Location
        [Windows.Media.Imaging.BitmapImage].Assembly.Location
        [Windows.DependencyObject].Assembly.Location
    ) -ErrorAction Stop
}

$script:Photos = [System.Collections.Generic.List[FotoArchivo.Photo]]::new()
$script:LocationCache = @{}
$script:PlaceNames = [System.Collections.Generic.Dictionary[string, string]]::new([StringComparer]::Ordinal)
$script:GeocoderUrl = if ($env:FOTOARCHIVO_GEOCODER_URL) { $env:FOTOARCHIVO_GEOCODER_URL }
else { 'https://nominatim.openstreetmap.org/reverse' }
$script:PlaceWorker = $null
$script:PlacePending = $null
$script:PlaceUnavailable = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
$script:CurrentRoot = [Environment]::GetFolderPath('MyPictures', 'DoNotVerify')
if (-not $script:CurrentRoot) { $script:CurrentRoot = Join-Path ([Environment]::GetFolderPath('UserProfile')) 'Pictures' }
$script:AdditionalFolders = @()
$script:AutoOrganize = $false
$script:RotateOriginalJpeg = $false
$script:CatalogWorker = $null
$script:CatalogWriter = $null
$script:CatalogGate = [object]::new()
$script:CatalogEdits = [System.Collections.Concurrent.ConcurrentDictionary[string, object]]::new([StringComparer]::OrdinalIgnoreCase)
$script:CatalogMoves = [System.Collections.Concurrent.ConcurrentDictionary[string, FotoArchivo.Photo]]::new([StringComparer]::OrdinalIgnoreCase)
$script:PhotoExtensions = @('.jpg','.jpeg','.png','.tif','.tiff','.bmp','.gif') + [FotoArchivo.PhotoMetadata]::WindowsImageExtensions
$script:MediaExtensions = $script:PhotoExtensions + [FotoArchivo.Video]::SupportedExtensions
$dataDirectory = if ($Portable) { Join-Path $PSScriptRoot 'Datos' }
    else { Join-Path $env:LOCALAPPDATA 'FotoArchivo' }
$script:LocationCachePath = Join-Path $dataDirectory 'locations.json'
$script:SettingsPath = Join-Path $dataDirectory 'settings.json'
$script:CatalogCachePath = Join-Path $dataDirectory 'catalog-v1.jsonl'
try {
    if (Test-Path -LiteralPath $script:SettingsPath) {
        $settings = Get-Content -LiteralPath $script:SettingsPath -Raw -Encoding UTF8 | ConvertFrom-Json
        if ($settings.MainFolder -is [string] -and $settings.MainFolder) { $script:CurrentRoot = $settings.MainFolder }
        $script:AdditionalFolders = @($settings.AdditionalFolders | Where-Object { $_ -is [string] -and $_ } | Select-Object -Unique)
        $script:AutoOrganize = $settings.AutoOrganize -is [bool] -and $settings.AutoOrganize
        $script:RotateOriginalJpeg = $settings.RotateOriginalJpeg -is [bool] -and $settings.RotateOriginalJpeg
    }
} catch { }
try {
    if (Test-Path -LiteralPath $script:LocationCachePath) {
        $cacheData = Get-Content -LiteralPath $script:LocationCachePath -Raw -Encoding UTF8 | ConvertFrom-Json
        foreach ($property in $cacheData.PSObject.Properties) {
            $locality = [string]$property.Value.Locality
            if (-not $locality.Trim() -or $locality -eq 'Localidad pendiente') { continue }
            $key = $property.Name -replace '^(-?\d+)[.,](\d{3}),(-?\d+)[.,](\d{3})$', '$1.$2,$3.$4'
            $script:LocationCache[$key] = $property.Value
            $label = [FotoArchivo.Photo]::PlaceLabel($property.Value.Place, $locality)
            $script:PlaceNames[$key] = $label
        }
    }
} catch { $script:LocationCache = @{} }

function Convert-ExifText($Image, [int]$Id) {
    try {
        $item = $Image.GetPropertyItem($Id)
        return [System.Text.Encoding]::ASCII.GetString($item.Value).Trim([char]0, ' ')
    } catch { return '' }
}

function Read-PhotoMetadata([IO.FileInfo]$File) {
    if ([FotoArchivo.PhotoMetadata]::UsesWindowsDecoder($File.Extension)) {
        return [FotoArchivo.PhotoMetadata]::ApplyFileDate([FotoArchivo.PhotoMetadata]::ReadWindowsImage($File), $File)
    }
    $path = $File.FullName
    $dateTaken = [datetime]::MinValue; $camera = ''; $width = 0; $height = 0; $gps = ''
    $img = $null
    $isVideo = [FotoArchivo.Video]::IsVideo($File.Extension)
    if ($isVideo) {
        $gps = [FotoArchivo.Video]::ReadLocation($path)
        $dateTaken = [FotoArchivo.Video]::ReadDate($path)
        $dateTaken = [FotoArchivo.PhotoMetadata]::Earliest($dateTaken, [FotoArchivo.Video]::ReadWindowsMediaDate($path))
    } else { try {
        $img = [System.Drawing.Image]::FromFile($Path)
        $width = $img.Width; $height = $img.Height
        foreach ($tag in 0x9003, 0x9004, 0x0132, 0x001D) {
            $rawDate = Convert-ExifText $img $tag
            $parsed = [datetime]::MinValue
            if ($rawDate -and [datetime]::TryParseExact($rawDate, [string[]]@('yyyy:MM:dd HH:mm:ss', 'yyyy:MM:dd'), [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::None, [ref]$parsed)) {
                $dateTaken = [FotoArchivo.PhotoMetadata]::Earliest($dateTaken, $parsed)
            }
        }
        $make = Convert-ExifText $img 0x010F; $model = Convert-ExifText $img 0x0110
        $camera = (@($make, $model | Where-Object { $_ }) -join ' ').Trim()
        try {
            $latItem = $img.GetPropertyItem(0x0002); $latRef = Convert-ExifText $img 0x0001
            $lonItem = $img.GetPropertyItem(0x0004); $lonRef = Convert-ExifText $img 0x0003
            if ($latRef -notin 'N','S' -or $lonRef -notin 'E','W') { throw 'Falta el hemisferio GPS.' }
            function Read-Dms([byte[]]$bytes, [int]$limit) {
                if ($bytes.Length -ne 24) { throw 'Coordenada GPS incompleta.' }
                $parts = for ($offset = 0; $offset -lt 24; $offset += 8) {
                    $numerator = [BitConverter]::ToUInt32($bytes, $offset)
                    $denominator = [BitConverter]::ToUInt32($bytes, $offset + 4)
                    if ($denominator -eq 0) { throw 'Coordenada GPS no válida.' }
                    $numerator / $denominator
                }
                $degrees = $parts[0] + $parts[1] / 60 + $parts[2] / 3600
                if ($parts[1] -ge 60 -or $parts[2] -ge 60 -or $degrees -gt $limit) {
                    throw 'Coordenada GPS fuera de rango.'
                }
                $degrees
            }
            $lat = Read-Dms $latItem.Value 90
            $lon = Read-Dms $lonItem.Value 180
            if ($latRef -eq 'S') { $lat = -$lat }
            if ($lonRef -eq 'W') { $lon = -$lon }
            $gps = [string]::Format([Globalization.CultureInfo]::InvariantCulture, '{0:F5}, {1:F5}', $lat, $lon)
        } catch { }
    } catch { }
    finally { if ($img) { $img.Dispose() } }
        $windowsDate = [FotoArchivo.PhotoMetadata]::ReadWindowsImage($File).DateTaken
        $dateTaken = [FotoArchivo.PhotoMetadata]::Earliest($dateTaken, $windowsDate)
    }
    $photo = [FotoArchivo.Photo]@{
        Name = $file.Name; Path = $file.FullName; DateTaken = $dateTaken
        Location = $gps; VideoLocationRead = $isVideo; Camera = $camera; Width = $width; Height = $height
        Size = $file.Length; Extension = $file.Extension.ToUpperInvariant(); ModifiedTicks = $file.LastWriteTimeUtc.Ticks
        RootFolder = ''
    }
    [FotoArchivo.PhotoMetadata]::ApplyFileDate($photo, $File)
}

function Open-CatalogWriter([string]$Path, $Queue) {
    $cache = @{ Writer = $null; Queue = $Queue; Failed = $false }
    try {
        [void][IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($Path))
        $stream = [IO.File]::Open($Path, 'Append', 'Write', 'Read')
        $cache.Writer = [IO.StreamWriter]::new($stream, [Text.UTF8Encoding]::new($false))
        $cache.Writer.AutoFlush = $true
        if ($stream.Position -gt 0) { $cache.Writer.WriteLine() }
    } catch {
        if ($cache.Writer) { try { $cache.Writer.Dispose() } catch { } }
        $cache.Writer = $null
        $cache.Failed = $true
        if ($null -ne $Queue) { $Queue.Enqueue('No se pudo abrir el archivo para guardar las fotos del catálogo.') }
    }
    $cache
}

function Write-CatalogRecord($Cache, [hashtable]$Entry) {
    if (-not $Cache.Writer) { return }
    try {
        $Cache.Writer.WriteLine((ConvertTo-Json -InputObject $Entry -Compress))
    } catch {
        if ($null -ne $Cache.Queue) { $Cache.Queue.Enqueue('No se pudo seguir guardando el catálogo.') }
        try { $Cache.Writer.Dispose() } catch { }
        $Cache.Writer = $null
        $Cache.Failed = $true
    }
}

function Write-CatalogEntry($Cache, $Photo, [string]$Path, [string]$PreviousPath) {
    $entry = @{
        Path = $Path; Size = $Photo.Size; Modified = $Photo.ModifiedTicks
        Date = $Photo.DateTaken.ToBinary(); DateSource = $Photo.DateSource
        Created = $Photo.CreatedTicks; MetadataDate = $Photo.MetadataDate.ToBinary()
        OldestDateRead = [int]$Photo.OldestDateRead
        Location = $Photo.Location; Camera = $Photo.Camera; Width = $Photo.Width; Height = $Photo.Height
        Rotation = $Photo.Rotation; VideoLocationRead = [int]$Photo.VideoLocationRead
    }
    if ($PreviousPath) { $entry.PreviousPath = $PreviousPath }
    Write-CatalogRecord $Cache $entry
}

function Get-CatalogPhoto([IO.FileInfo]$File, [FotoArchivo.Photo]$Entry) {
    $sameFile = $Entry -and $Entry.Size -eq $File.Length -and $Entry.ModifiedTicks -eq $File.LastWriteTimeUtc.Ticks -and
        $Entry.Path -ceq $File.FullName
    if ($sameFile) {
        if (-not $Entry.OldestDateRead) {
            $photo = Read-PhotoMetadata $File
            $photo.Rotation = $Entry.Rotation
            return $photo
        }
        $needsVideoLocation = $Entry.IsVideo -and -not $Entry.VideoLocationRead
        if (-not $needsVideoLocation -and $Entry.CreatedTicks -eq $File.CreationTimeUtc.Ticks) { return $Entry }
        $photo = [FotoArchivo.PhotoMetadata]::RefreshCachedDate($Entry, $File)
        if ($needsVideoLocation) {
            if (-not $photo.LocationKey) { $photo.Location = [FotoArchivo.Video]::ReadLocation($File.FullName) }
            $photo.VideoLocationRead = $true
        }
        return $photo
    }
    Read-PhotoMetadata $File
}

function Sync-CatalogEdit($Edits, [FotoArchivo.Photo]$Photo) {
    $edit = $null
    if ($Edits.TryGetValue($Photo.Path, [ref]$edit)) {
        if ($edit -is [bool]) { return $false }
        if ($edit.ModifiedTicks -eq $Photo.ModifiedTicks -and $edit.Size -eq $Photo.Size) {
            $Photo.Rotation = $edit.Rotation
        }
    }
    $true
}

function Resolve-CatalogPath([FotoArchivo.Photo]$Photo) {
    $moved = $null
    if ($Photo -and $script:CatalogMoves.TryGetValue($Photo.Path, [ref]$moved)) { return $moved }
    $Photo
}

function Close-CatalogWriter {
    if ($script:CatalogWriter -and $script:CatalogWriter.Writer) { $script:CatalogWriter.Writer.Dispose() }
    $script:CatalogWriter = $null
}

$galleryMarkup = [IO.File]::ReadAllText((Join-Path $PSScriptRoot 'Gallery.xaml'))
[xml]$xaml = $galleryMarkup.Replace('GALLERY_ASSEMBLY', [FotoArchivo.Photo].Assembly.GetName().Name)
$reader = New-Object System.Xml.XmlNodeReader $xaml
$window = [Windows.Markup.XamlReader]::Load($reader)
$window.Foreground = '#F7EFE3'

function Set-FotoWindowTheme([Windows.Window]$Dialog) {
    $Dialog.Background = '#14120F'
    $Dialog.Foreground = '#F7EFE3'
    $Dialog.Resources.MergedDictionaries.Add($window.Resources)
}
$choose = $window.FindName('ChooseFolder'); $timelineList = $window.FindName('PhotoTimeline')
$search = $window.FindName('SearchBox'); $jumpMonth = $window.FindName('JumpMonth')
$jumpYear = $window.FindName('JumpYear')
$filterPlace = $window.FindName('FilterPlace')
$mediaChoice = $window.FindName('MediaChoice')
$clear = $window.FindName('ClearSearch')
$viewDetails = $window.FindName('ViewDetails'); $viewIcons = $window.FindName('ViewIcons')
$detailColumns = $window.FindName('DetailColumns'); $detailHeaderViewport = $window.FindName('DetailHeaderViewport')
$detailWidthKeys = @('DetailNameWidth', 'DetailDateWidth', 'DetailFormatWidth', 'DetailSizeWidth', 'DetailLocationWidth')
$emptySearch = $window.FindName('EmptySearch')
$markedToolbar = $window.FindName('MarkedToolbar'); $markedCount = $window.FindName('MarkedCount')
$recycleMarked = $window.FindName('RecycleMarked'); $rotateMarked = $window.FindName('RotateMarked'); $clearMarks = $window.FindName('ClearMarks')
$status = $window.FindName('Status'); $preview = $window.FindName('Preview')
$updateProgressPanel = $window.FindName('UpdateProgressPanel')
$updateProgress = $window.FindName('UpdateProgress'); $updatePercent = $window.FindName('UpdatePercent')
$updateStage = $window.FindName('UpdateStage')
$videoPreview = $window.FindName('VideoPreview'); $playVideo = $window.FindName('PlayVideo')
$videoStatus = $window.FindName('VideoStatus')
$selectedActions = $window.FindName('SelectedActions')
$openLarge = $window.FindName('OpenLarge')
$revealFile = $window.FindName('RevealFile'); $deleteFile = $window.FindName('DeleteFile'); $rotatePhoto = $window.FindName('RotatePhoto')
$findPlace = $window.FindName('FindPlace'); $placeStatus = $window.FindName('PlaceStatus')
$placeAttribution = $window.FindName('PlaceAttribution')
$detailLocation = $window.FindName('DetailLocation')
$openPlaceMap = $window.FindName('OpenPlaceMap')
$detailName = $window.FindName('DetailName'); $detailText = $window.FindName('DetailText')
$rootLabel = $window.FindName('RootPath'); $logo = $window.FindName('AppLogo')
$welcomePanel = $window.FindName('WelcomePanel'); $welcomeLogo = $window.FindName('WelcomeLogo')
$logoPath = Join-Path $PSScriptRoot 'assets\Ikona.png'
if (Test-Path -LiteralPath $logoPath) {
    $logoBitmap = New-Object System.Windows.Media.Imaging.BitmapImage
    $logoBitmap.BeginInit(); $logoBitmap.CacheOption = 'OnLoad'; $logoBitmap.UriSource = [uri]$logoPath; $logoBitmap.EndInit()
    $logo.Source = $logoBitmap; $welcomeLogo.Source = $logoBitmap; $window.Icon = $logoBitmap
}
$script:Timeline = $null
$script:TimelineScroll = $null
$script:TimelineColumns = 0
$script:MonthFilter = 0
$script:PlaceFilter = ''
$script:TimelineSort = 'DateTaken'
$script:TimelineDescending = $true
$script:TimelineDirty = $false
$script:TimelineClock = [Diagnostics.Stopwatch]::StartNew()
$script:SyncingTimeline = $false
$script:JumpTarget = $null
$script:VideoPlaying = $false
$script:MarkedFiles = [System.Collections.Generic.Dictionary[string, FotoArchivo.Photo]]::new([StringComparer]::OrdinalIgnoreCase)

function Update-MarkedToolbar {
    $number = $script:MarkedFiles.Count
    $markedToolbar.Visibility = if ($number) { 'Visible' } else { 'Collapsed' }
    if (-not $number) { return }
    $hidden = 0
    foreach ($path in $script:MarkedFiles.Keys) {
        if ($script:Timeline -and -not $script:Timeline.Contains($path)) { $hidden++ }
    }
    $markedCount.Text = if ($number -eq 1) { '1 archivo marcado' } else { "$number archivos marcados" }
    if ($hidden) { $markedCount.Text += " · $hidden fuera de la vista" }
}

function Clear-CatalogMarks {
    foreach ($photo in $script:MarkedFiles.Values) { $photo.IsMarked = $false }
    $script:MarkedFiles.Clear()
    Update-MarkedToolbar
}

function Update-SelectedActions {
    $selected = $preview.DataContext
    $selectedActions.Visibility = if ($selected) { 'Visible' } else { 'Collapsed' }
    $deleteFile.IsEnabled = [bool]$selected
    $rotatePhoto.IsEnabled = $deleteFile.IsEnabled
}

function Update-CatalogStatus {
    $welcomePanel.Visibility = if ($script:Photos.Count) { 'Collapsed' } else { 'Visible' }
    $visible = if ($script:Timeline) { $script:Timeline.PhotoCount } else { 0 }
    $emptySearch.Visibility = if ($script:Photos.Count -and -not $visible) { 'Visible' } else { 'Collapsed' }
    $kindCount = if ($script:Timeline) { $script:Timeline.KindCount } else { 0 }
    $mediaLabel = if ($mediaChoice.SelectedIndex -eq 1) { 'vídeos' } else { 'fotos' }
    $status.Text = '{0} {1} visibles de {2} en el catálogo.' -f $visible, $mediaLabel, $kindCount
    if ($script:CatalogWorker -and -not $script:CatalogReadingDisk) { $status.Text += " $script:CatalogActivity" }
    if ($script:CatalogWarnings.Count) { $status.Text += ' ' + ($script:CatalogWarnings -join ' ') }
    Update-SelectedActions
}

function Get-TimelineColumns {
    if ($viewIcons.IsChecked) { return [Math]::Max(1, [int][Math]::Floor(($timelineList.ActualWidth - 20) / 192)) }
    0
}

function Set-TimelineNavigation([int]$MonthIndex) {
    $yearIndex = if ($MonthIndex -ge 0) { $script:Timeline.Months[$MonthIndex].YearIndex } else { -1 }
    if ($jumpYear.SelectedIndex -ne $yearIndex) {
        $jumpYear.SelectedIndex = $yearIndex
        if ($jumpYear.SelectedItem) { $jumpYear.ScrollIntoView($jumpYear.SelectedItem) }
    }
}

function Update-Timeline([switch]$FromTop) {
    $anchor = $null
    $month = 0
    if (-not $FromTop -and $script:TimelineScroll -and $script:Timeline -and $script:Timeline.Rows.Count) {
        $index = [Math]::Min([int][Math]::Floor($script:TimelineScroll.VerticalOffset), $script:Timeline.Rows.Count - 1)
        if ($index -gt 0) {
            $row = $script:Timeline.Rows[$index]
            $anchor = if ($row.Photo) { $row.Photo } elseif ($row.Tiles) { $row.Tiles[0] }
            $month = $script:Timeline.Months[$row.MonthIndex].Key
        }
    }

    $script:TimelineColumns = Get-TimelineColumns
    $detailHeaderViewport.Visibility = if ($script:TimelineColumns) { 'Collapsed' } else { 'Visible' }
    $horizontalScroll = if ($script:TimelineColumns) { 'Disabled' } else { 'Auto' }
    [System.Windows.Controls.ScrollViewer]::SetHorizontalScrollBarVisibility($timelineList, $horizontalScroll)
    $script:Timeline = [FotoArchivo.Timeline]::Build($script:Photos, $search.Text.Trim(), $script:TimelineColumns,
        $script:TimelineSort, $script:TimelineDescending, ($mediaChoice.SelectedIndex -eq 1), $script:MonthFilter, $script:PlaceFilter)
    if ($script:Timeline.DetailWidths) {
        for ($i = 0; $i -lt $detailWidthKeys.Count; $i++) {
            $window.Resources[$detailWidthKeys[$i]] = [Windows.GridLength]::new($script:Timeline.DetailWidths[$i])
        }
    }
    $index = $script:Timeline.FindRow($anchor, $month)
    $script:SyncingTimeline = $true
    $script:JumpTarget = $null
    try {
        $timelineList.ItemsSource = $script:Timeline.Rows
        $jumpMonth.ItemsSource = $script:Timeline.AvailableMonths
        $jumpMonth.SelectedValue = $script:MonthFilter
        $jumpMonth.IsEnabled = $script:Timeline.AvailableMonths.Count -gt 1 -or $script:MonthFilter -ne 0
        $filterPlace.ItemsSource = [string[]](@('') + @($script:Timeline.AvailablePlaces))
        if ($script:PlaceFilter) { $filterPlace.SelectedItem = $script:PlaceFilter }
        else { $filterPlace.SelectedIndex = 0 }
        $filterPlace.IsEnabled = $filterPlace.Items.Count -gt 1
        $jumpYear.ItemsSource = $script:Timeline.Years
        $jumpYear.IsEnabled = $script:Timeline.Years.Count -gt 0
        Set-TimelineNavigation $(if ($script:Timeline.Rows.Count) { $script:Timeline.Rows[$index].MonthIndex } else { -1 })
        if ($script:TimelineScroll) { $script:TimelineScroll.ScrollToVerticalOffset($index) }
    } finally { $script:SyncingTimeline = $false }
    $script:TimelineDirty = $false
    $script:TimelineClock.Restart()
    Update-CatalogStatus
    Update-MarkedToolbar
}

$searchTimer = [System.Windows.Threading.DispatcherTimer]::new()
$searchTimer.Interval = [TimeSpan]::FromMilliseconds(160)
$searchTimer.Add_Tick({
    $searchTimer.Stop()
    Update-Timeline -FromTop
})
$layoutTimer = [System.Windows.Threading.DispatcherTimer]::new()
$layoutTimer.Interval = [TimeSpan]::FromMilliseconds(160)
$layoutTimer.Add_Tick({
    $layoutTimer.Stop()
    if ((Get-TimelineColumns) -ne $script:TimelineColumns) { Update-Timeline }
})

function Save-Settings([string]$MainFolder, [string[]]$AdditionalFolders, [bool]$AutoOrganize, [bool]$RotateOriginalJpeg) {
    [void][IO.Directory]::CreateDirectory((Split-Path -Parent $script:SettingsPath))
    $json = [pscustomobject]@{ MainFolder = $MainFolder; AdditionalFolders = $AdditionalFolders; AutoOrganize = $AutoOrganize; RotateOriginalJpeg = $RotateOriginalJpeg } | ConvertTo-Json
    $pendingSettings = $script:SettingsPath + '.' + [guid]::NewGuid().ToString('N') + '.tmp'
    try {
        [IO.File]::WriteAllText($pendingSettings, $json)
        if ([IO.File]::Exists($script:SettingsPath)) {
            [IO.File]::Replace($pendingSettings, $script:SettingsPath, [NullString]::Value)
        } else {
            [IO.File]::Move($pendingSettings, $script:SettingsPath)
        }
    } finally {
        [IO.File]::Delete($pendingSettings)
    }
}

$catalogTimer = [System.Windows.Threading.DispatcherTimer]::new([System.Windows.Threading.DispatcherPriority]::Background)
$catalogTimer.Interval = [TimeSpan]::FromMilliseconds(50)
$script:CatalogWarnings = @()
$script:RefreshRequested = $null

function Set-UpdateProgress([int]$Percent, [string]$Stage, [bool]$Counting = $false) {
    $updateProgressPanel.Visibility = 'Visible'
    $updateProgress.IsIndeterminate = $Counting
    $updateProgress.Value = $Percent
    $updatePercent.Text = "$Percent %"
    $updateStage.Text = $Stage
}

function Show-UpdateSummary($Report) {
    $title = 'Actualización de la biblioteca'
    $owner = $window.OwnedWindows | Where-Object IsActive | Select-Object -First 1
    if (-not $owner) { $owner = $window }
    if (-not $Report) {
        [void][System.Windows.MessageBox]::Show($owner, 'No se pudo completar la actualización. El avance guardado se reutilizará al volver a intentarlo.', $title)
        return
    }

    $message = @(
        "Fotos en el catálogo: $($Report.Photos.Total)"
        "Nuevas: $($Report.Photos.New) · Modificadas: $($Report.Photos.Changed) · Retiradas del catálogo: $($Report.Photos.Removed)"
        ''
        "Vídeos en el catálogo: $($Report.Videos.Total)"
        "Nuevos: $($Report.Videos.New) · Modificados: $($Report.Videos.Changed) · Retirados del catálogo: $($Report.Videos.Removed)"
        ''
        "Archivos sin cambios: $($Report.Unchanged)"
        "Archivos que no se pudieron leer: $($Report.ReadErrors)"
        "Carpetas sin comprobar por completo: $($Report.IncompleteFolders)"
    )
    if ($Report.Automatic) {
        $message += "AAE junto al original: $($Report.SidecarsMoved) · AAE archivados para revisión: $($Report.SidecarsArchived)."
        $message += "Organización automática: $($Report.Moved) movidos · $($Report.MoveErrors) errores."
        $message += "Metadatos de macOS archivados: $($Report.MacMetadataMoved) · Carpetas vacías eliminadas: $($Report.EmptyFoldersRemoved)."
    }
    if ($Report.SaveFailed) { $message += 'Parte del catálogo no se pudo guardar.' }
    [void][System.Windows.MessageBox]::Show($owner, ($message -join [Environment]::NewLine), $title)
}

$catalogTimer.Add_Tick({
    $result = $null
    $showUpdateSummary = $false
    $budget = [Diagnostics.Stopwatch]::StartNew()
    for ($i = 0; $i -lt 500 -and $budget.ElapsedMilliseconds -lt 25 -and $script:CatalogQueue.TryDequeue([ref]$result); $i++) {
        if ($result -is [string]) { $script:CatalogWarnings += $result }
        elseif ($result.UpdateProgress) {
            $progress = $result.UpdateProgress
            Set-UpdateProgress $progress.Percent $progress.Stage $progress.Counting
        }
        elseif ($null -ne $result.CatalogSnapshot) {
            foreach ($path in $script:CatalogEdits.Keys) {
                $editedPhoto = $null
                if ($result.ByPath.TryGetValue($path, [ref]$editedPhoto) -and -not (Sync-CatalogEdit $script:CatalogEdits $editedPhoto)) {
                    [void]$result.ByPath.Remove($path)
                    [void]$result.CatalogSnapshot.Remove($editedPhoto)
                    if ($result.UpdateReport) {
                        $counts = if ($editedPhoto.IsVideo) { $result.UpdateReport.Videos } else { $result.UpdateReport.Photos }
                        $counts.Total--
                    }
                }
            }
            if ($script:MarkedFiles.Count) {
                $marked = @($script:MarkedFiles.Values)
                $script:MarkedFiles.Clear()
                foreach ($old in $marked) {
                    $old.IsMarked = $false
                    $resolved = Resolve-CatalogPath $old
                    $current = $null
                    if ($result.ByPath.TryGetValue($resolved.Path, [ref]$current) -and
                        $current.ModifiedTicks -eq $old.ModifiedTicks -and $current.Size -eq $old.Size) {
                        $current.IsMarked = $true
                        $script:MarkedFiles[$current.Path] = $current
                    }
                }
            }
            $script:Photos = $result.CatalogSnapshot
            [FotoArchivo.Photo]::ApplyPlaces($script:Photos, $script:PlaceNames)
            $script:UpdateReport = $result.UpdateReport
            if ($preview.DataContext) {
                $previous = Resolve-CatalogPath $preview.DataContext
                $selected = $null
                if ($result.ByPath.TryGetValue($previous.Path, [ref]$selected)) {
                    if ($selected.Path -cne $preview.DataContext.Path -or
                        $selected.ModifiedTicks -ne $preview.DataContext.ModifiedTicks -or $selected.Size -ne $preview.DataContext.Size) {
                        Show-PhotoDetails $selected
                    } else {
                        $preview.DataContext = $selected
                        Update-PhotoLocationDetails $selected
                    }
                } else { Show-PhotoDetails $null }
            }
            $script:TimelineDirty = $true
        }
        elseif ($result.VideoLocationUpdate) {
            $entry = $result.CatalogVideo
            $photo = $result.VideoLocationUpdate
            $current = Resolve-CatalogPath $entry
            if ($current.ModifiedTicks -ne $photo.ModifiedTicks -or $current.Size -ne $photo.Size -or
                -not (Sync-CatalogEdit $script:CatalogEdits $current)) { continue }
            $current.Location = $photo.Location
            $current.VideoLocationRead = $true
            $label = $null
            if ($script:PlaceNames.TryGetValue($current.LocationKey, [ref]$label)) {
                $current.PlaceName = $label
                $current.PlaceIsApproximate = $false
            } else {
                $current.PlaceName = $photo.PlaceName
                $current.PlaceIsApproximate = $photo.PlaceIsApproximate
            }
            if ([object]::ReferenceEquals($preview.DataContext, $current)) { Update-PhotoLocationDetails $current }
            $script:TimelineDirty = $true
        }
        elseif (Sync-CatalogEdit $script:CatalogEdits $result) {
            $placeLabel = $null
            if ($result.LocationKey -and $script:PlaceNames.TryGetValue($result.LocationKey, [ref]$placeLabel)) {
                $result.PlaceName = $placeLabel
                $result.PlaceIsApproximate = $false
            }
            $script:Photos.Add($result)
            $script:TimelineDirty = $true
        }
    }
    if ($script:CatalogTask.IsCompleted -and $script:CatalogQueue.IsEmpty) {
        $catalogTimer.Stop()
        try {
            [void]$script:CatalogWorker.EndInvoke($script:CatalogTask)
            if ($script:CatalogWorker.HadErrors) { $script:CatalogWarnings += 'Algunos archivos no se pudieron leer.' }
        } catch {
            $script:CatalogWarnings += 'No se pudo completar la lectura de la biblioteca.'
        } finally {
            $script:CatalogWorker.Dispose()
            $script:CatalogWorker = $null
            Close-CatalogWriter
        }
        if ($script:CatalogReadingDisk) {
            $showUpdateSummary = $true
            if ($script:UpdateReport) { Set-UpdateProgress 100 'Actualización completada' }
            else { Set-UpdateProgress ([int]$updateProgress.Value) 'Actualización interrumpida' }
        }
        if ($script:RefreshRequested) {
            $fromSettings = $script:RefreshRequested -eq 'FoldersChanged'
            $script:RefreshRequested = $null
            if ($script:TimelineDirty) { Update-Timeline }
            Update-Catalog -FromDisk -SkipOrganization:$fromSettings
            return
        }
    }
    if ($script:TimelineDirty -and (-not $script:CatalogWorker -or -not $script:Timeline.Rows.Count -or $script:TimelineClock.ElapsedMilliseconds -ge 800)) {
        Update-Timeline
    } else { Update-CatalogStatus }
    if ($showUpdateSummary) { Show-UpdateSummary $script:UpdateReport }
})

function Update-Catalog([switch]$FromDisk, [switch]$SkipOrganization) {
    if ($script:CatalogWorker) { return }
    $rootLabel.Text = 'Biblioteca: {0} · Carpetas adicionales: {1}' -f $script:CurrentRoot, $script:AdditionalFolders.Count
    if (-not $FromDisk) {
        Clear-CatalogMarks
        $script:Photos = [System.Collections.Generic.List[FotoArchivo.Photo]]::new()
        Show-PhotoDetails $null
    }
    $script:CatalogWarnings = @()
    $script:UpdateReport = $null
    $script:CatalogActivity = if ($FromDisk) { 'Preparando actualización…' } else { 'Abriendo catálogo guardado…' }
    $script:CatalogReadingDisk = [bool]$FromDisk
    if ($FromDisk) { Set-UpdateProgress 0 'Preparando actualización…' $true }
    else { $updateProgressPanel.Visibility = 'Collapsed' }
    $script:CatalogQueue = [System.Collections.Concurrent.ConcurrentQueue[object]]::new()
    $script:CatalogEdits.Clear()
    $script:CatalogMoves.Clear()
    if ($FromDisk) { $script:CatalogWriter = Open-CatalogWriter $script:CatalogCachePath $script:CatalogQueue }
    $scan = {
        param($Folders, $Queue, $Extensions, $FromDisk, $Automatic, $PublishProgress, $LocationCache, $PlaceNames, $CachePath,
            $Cache, $Gate, $Edits, $Moves, $OfflinePlacesPath)
        $offlinePlaces = $null
        try { $offlinePlaces = [FotoArchivo.OfflineLocalities]::new($OfflinePlacesPath) }
        catch { $Queue.Enqueue('No se pudo cargar el índice local de localidades.') }
        $journal = [FotoArchivo.CatalogJournal]::new($Folders)
        try { $journal.Read($CachePath) }
        catch { $Queue.Enqueue('No se pudo leer el catálogo guardado.') }
        [FotoArchivo.Photo]::ApplyPlaces($journal.Photos.Values, $PlaceNames)
        if ($offlinePlaces) {
            $offlinePlaces.ApplyToCatalog($journal.Photos.Values)
        }
        if (-not $FromDisk) {
            $Queue.Enqueue([pscustomobject]@{
                CatalogSnapshot = [System.Collections.Generic.List[FotoArchivo.Photo]]::new($journal.Photos.Values)
                ByPath = $journal.Photos
            })

            $writer = $null
            try {
                foreach ($entry in $journal.Photos.Values) {
                    if ($entry.VideoLocationRead -or -not $entry.IsVideo -or
                        -not [FotoArchivo.Video]::SupportsLocation($entry.Path)) { continue }
                    $file = [IO.FileInfo]::new($entry.Path)
                    if (-not $file.Exists -or $entry.Size -ne $file.Length -or
                        $entry.ModifiedTicks -ne $file.LastWriteTimeUtc.Ticks) { continue }

                    $photo = Get-CatalogPhoto $file $entry
                    [Threading.Monitor]::Enter($Gate)
                    try {
                        if ($Moves.ContainsKey($entry.Path) -or -not (Sync-CatalogEdit $Edits $photo)) { continue }
                        if (-not $writer) { $writer = Open-CatalogWriter $CachePath $Queue }
                        Write-CatalogEntry $writer $photo $photo.Path $null
                    } finally { [Threading.Monitor]::Exit($Gate) }

                    if (-not $photo.LocationKey) { continue }
                    if ($PlaceNames.ContainsKey($photo.LocationKey)) {
                        $photo.PlaceName = $PlaceNames[$photo.LocationKey]
                    } elseif ($offlinePlaces) { $offlinePlaces.Apply($photo) }
                    $Queue.Enqueue([pscustomobject]@{ CatalogVideo = $entry; VideoLocationUpdate = $photo })
                }
            } finally { if ($writer -and $writer.Writer) { $writer.Writer.Dispose() } }
            return
        }
        $script:LocationCache = $LocationCache
        $paths = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
        $completedRoots = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
        $current = [System.Collections.Generic.Dictionary[string, FotoArchivo.Photo]]::new([StringComparer]::OrdinalIgnoreCase)
        $files = [System.Collections.Generic.List[IO.FileInfo]]::new()
        $sidecars = [System.Collections.Generic.List[IO.FileInfo]]::new()
        $macMoves = [System.Collections.Generic.List[object]]::new()
        $report = [pscustomobject]@{
            Photos = @{ Total = 0; New = 0; Changed = 0; Removed = 0 }
            Videos = @{ Total = 0; New = 0; Changed = 0; Removed = 0 }
            Unchanged = 0; ReadErrors = 0; IncompleteFolders = 0
            Automatic = $Automatic; Moved = 0; SidecarsMoved = 0; SidecarsArchived = 0; MacMetadataMoved = 0; MoveErrors = 0; EmptyFoldersRemoved = 0; SaveFailed = $false
        }
        $progressClock = [Diagnostics.Stopwatch]::StartNew()
        function Publish-UpdateProgress([int]$Percent, [string]$Stage, [switch]$Counting) {
            $Queue.Enqueue([pscustomobject]@{
                UpdateProgress = @{ Percent = $Percent; Stage = $Stage; Counting = [bool]$Counting }
            })
            $progressClock.Restart()
        }
        try {
            Publish-UpdateProgress 0 'Buscando archivos en las carpetas…' -Counting
            foreach ($folder in ($Folders | Sort-Object -Property Length -Descending)) {
                if (-not (Test-Path -LiteralPath $folder -PathType Container)) {
                    $Queue.Enqueue("Carpeta no disponible: $folder.")
                    $report.IncompleteFolders++
                    continue
                }
                $scanErrors = [Collections.Generic.List[string]]::new()
                [FotoArchivo.LibraryFolders]::Scan($folder, $Folders, $scanErrors) | ForEach-Object {
                    if ([FotoArchivo.LibraryFolders]::IsMacMetadata($_)) {
                        if ($Automatic) {
                            $metadata = Get-MacMetadataMove $_ $folder
                            if ($metadata) { $macMoves.Add($metadata) }
                        }
                    }
                    elseif ($Automatic -and $_.Extension -eq '.aae' -and $journal.FindRoot($_.FullName) -eq $folder) { $sidecars.Add($_) }
                    elseif ($_.Extension -in $Extensions -and $paths.Add($_.FullName)) {
                        $files.Add($_)
                    }
                    if ($progressClock.ElapsedMilliseconds -ge 180) {
                        Publish-UpdateProgress 0 "Buscando archivos… $($files.Count) localizados" -Counting
                    }
                }
                if ($scanErrors.Count) {
                    $report.IncompleteFolders++
                    $Queue.Enqueue("Se conservaron los registros guardados de las rutas que no se pudieron comprobar en $folder.")
                }
                else { [void]$completedRoots.Add($folder) }
            }
            $totalFiles = $files.Count
            $readingEnd = if ($Automatic) { 80 } else { 98 }
            $checked = 0
            Publish-UpdateProgress 0 "Comprobando 0 de $totalFiles archivos…"
            foreach ($file in $files) {
                $cached = $null
                [void]$journal.Photos.TryGetValue($file.FullName, [ref]$cached)
                $edit = $null
                try {
                    if (-not ($Edits.TryGetValue($file.FullName, [ref]$edit) -and $edit -is [bool])) {
                        $photo = Get-CatalogPhoto $file $cached
                        [Threading.Monitor]::Enter($Gate)
                        try {
                            if (Sync-CatalogEdit $Edits $photo) {
                                $photo.RootFolder = $journal.FindRoot($file.FullName)
                                if ($photo.LocationKey -and $PlaceNames.ContainsKey($photo.LocationKey)) {
                                    $photo.PlaceName = $PlaceNames[$photo.LocationKey]
                                    $photo.PlaceIsApproximate = $false
                                } elseif ($offlinePlaces) { $offlinePlaces.Apply($photo) }
                                $current[$photo.Path] = $photo
                                if (-not [object]::ReferenceEquals($photo, $cached)) {
                                    Write-CatalogEntry $Cache $photo $photo.Path $null
                                }
                                if ($PublishProgress) { $Queue.Enqueue($photo) }
                                $counts = if ($photo.IsVideo) { $report.Videos } else { $report.Photos }
                                if (-not $cached) { $counts.New++ }
                                elseif ([object]::ReferenceEquals($photo, $cached)) { $report.Unchanged++ }
                                else { $counts.Changed++ }
                            }
                        } finally { [Threading.Monitor]::Exit($Gate) }
                    }
                } catch {
                    if (-not ($Edits.TryGetValue($file.FullName, [ref]$edit) -and $edit -is [bool])) {
                        if ($cached) { $current[$cached.Path] = $cached }
                        $report.ReadErrors++
                        Write-Error -ErrorRecord $_
                    }
                }
                $checked++
                if ($progressClock.ElapsedMilliseconds -ge 180 -or $checked -eq $totalFiles) {
                    Publish-UpdateProgress ([Math]::Floor($readingEnd * $checked / $totalFiles)) "Comprobando $checked de $totalFiles archivos…"
                }
            }
            $files.Clear()
            foreach ($savedPhoto in $journal.Photos.Values) {
                if ($paths.Contains($savedPhoto.Path)) { continue }
                if ($completedRoots.Contains($savedPhoto.RootFolder)) {
                    [Threading.Monitor]::Enter($Gate)
                    try { Write-CatalogRecord $Cache @{ Path = $savedPhoto.Path; Removed = $true } }
                    finally { [Threading.Monitor]::Exit($Gate) }
                    $counts = if ($savedPhoto.IsVideo) { $report.Videos } else { $report.Photos }
                    $counts.Removed++
                } else {
                    $current[$savedPhoto.Path] = $savedPhoto
                }
            }
            if ($Automatic) {
                $organizable = @($current.Values | Where-Object { $paths.Contains($_.Path) })
                Publish-UpdateProgress 80 "Organizando 0 de $($organizable.Count) archivos…"
                $reserved = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
                $mediaMoves = @{}
                $plannedMoves = @{}
                foreach ($photo in $organizable) {
                    try {
                        $move = Get-PhotoMove $photo $reserved -Automatic
                        if ($move) {
                            $mediaMoves[$move.Source] = $move.Target
                            $plannedMoves[$move.Source] = $move
                        }
                    } catch { $report.MoveErrors++ }
                }
                $sidecarMoves = @(Get-AaeMovePlan $sidecars $organizable $mediaMoves $journal ($report.IncompleteFolders -eq 0 -and $report.ReadErrors -eq 0))
                $organized = 0
                foreach ($photo in $organizable) {
                    [Threading.Monitor]::Enter($Gate)
                    try {
                        if (Sync-CatalogEdit $Edits $photo) {
                            $move = $plannedMoves[$photo.Path]
                            if ($move) {
                                Assert-CatalogFileCurrent $photo
                                Move-OrganizedPhoto $move
                                Write-CatalogEntry $Cache $photo $move.Target $move.Source
                                [void]$current.Remove($move.Source)
                                $photo.Path = $move.Target
                                $photo.Name = [IO.Path]::GetFileName($move.Target)
                                $photo.RootFolder = $journal.FindRoot($move.Target)
                                $current[$photo.Path] = $photo
                                $Moves[$move.Source] = $photo
                                $report.Moved++
                            }
                        }
                    } catch { $report.MoveErrors++ }
                    finally { [Threading.Monitor]::Exit($Gate) }
                    $organized++
                    if ($progressClock.ElapsedMilliseconds -ge 180 -or $organized -eq $organizable.Count) {
                        Publish-UpdateProgress (80 + [Math]::Floor(18 * $organized / $organizable.Count)) "Organizando $organized de $($organizable.Count) archivos…"
                    }
                }
                Publish-UpdateProgress 97 'Organizando ediciones AAE…'
                foreach ($move in $sidecarMoves) {
                    [Threading.Monitor]::Enter($Gate)
                    try {
                        Move-AaeFile $move
                        if ($move.Original) { $report.SidecarsMoved++ } else { $report.SidecarsArchived++ }
                    } catch { $report.MoveErrors++ }
                    finally { [Threading.Monitor]::Exit($Gate) }
                }
                foreach ($move in $macMoves) {
                    try {
                        Assert-CatalogFileCurrent $move.Photo
                        Move-OrganizedPhoto $move
                        $report.MacMetadataMoved++
                    } catch { $report.MoveErrors++ }
                }
                $Queue.Enqueue("Organización automática: $($report.Moved) archivos movidos y $($report.MoveErrors) errores.")
                Publish-UpdateProgress 98 'Quitando carpetas vacías…'
                $report.EmptyFoldersRemoved = [FotoArchivo.LibraryFolders]::RemoveEmpty($Folders, $Folders, [Threading.CancellationToken]::None)
            }
            Publish-UpdateProgress 99 'Cerrando la actualización…'
            foreach ($photo in $current.Values) {
                if ($photo.IsVideo) { $report.Videos.Total++ } else { $report.Photos.Total++ }
            }
            $report.SaveFailed = $Cache.Failed
            $Queue.Enqueue([pscustomobject]@{
                CatalogSnapshot = [System.Collections.Generic.List[FotoArchivo.Photo]]::new($current.Values)
                ByPath = $current
                UpdateReport = $report
            })
        } finally { $files.Clear() }
    }
    $script:CatalogWorker = [PowerShell]::Create()
    [void]$script:CatalogWorker.AddScript("function Convert-ExifText { ${function:Convert-ExifText} }")
    [void]$script:CatalogWorker.AddScript("function Read-PhotoMetadata { ${function:Read-PhotoMetadata} }")
    [void]$script:CatalogWorker.AddScript("function Open-CatalogWriter { ${function:Open-CatalogWriter} }")
    [void]$script:CatalogWorker.AddScript("function Write-CatalogRecord { ${function:Write-CatalogRecord} }")
    [void]$script:CatalogWorker.AddScript("function Write-CatalogEntry { ${function:Write-CatalogEntry} }")
    [void]$script:CatalogWorker.AddScript("function Get-CatalogPhoto { ${function:Get-CatalogPhoto} }")
    [void]$script:CatalogWorker.AddScript("function Sync-CatalogEdit { ${function:Sync-CatalogEdit} }")
    [void]$script:CatalogWorker.AddScript("function Get-PhotoMove { ${function:Get-PhotoMove} }")
    [void]$script:CatalogWorker.AddScript("function Move-OrganizedPhoto { ${function:Move-OrganizedPhoto} }")
    foreach ($name in @('Assert-CatalogFileCurrent', 'Get-MacMetadataMove', 'Get-AaeMovePlan', 'Move-AaeFile')) {
        $definition = (Get-Command $name -CommandType Function).Definition
        [void]$script:CatalogWorker.AddScript("function $name { $definition }")
    }
    $automatic = $FromDisk -and $script:AutoOrganize -and -not $SkipOrganization
    if ($automatic) { Show-PhotoDetails $null }
    [void]$script:CatalogWorker.AddScript($scan.ToString()).AddArgument([string[]](@($script:CurrentRoot) + $script:AdditionalFolders)).
        AddArgument($script:CatalogQueue).AddArgument($script:MediaExtensions).AddArgument([bool]$FromDisk).
        AddArgument($automatic).AddArgument(($FromDisk -and -not $automatic -and -not $script:Photos.Count)).
        AddArgument($script:LocationCache.Clone()).AddArgument([System.Collections.Generic.Dictionary[string, string]]::new($script:PlaceNames)).
        AddArgument($script:CatalogCachePath).
        AddArgument($script:CatalogWriter).AddArgument($script:CatalogGate).AddArgument($script:CatalogEdits).AddArgument($script:CatalogMoves).
        AddArgument((Join-Path $PSScriptRoot 'assets/geonames-localities.tsv.gz'))
    $script:CatalogTask = $script:CatalogWorker.BeginInvoke()
    if ($FromDisk) { Update-CatalogStatus } else { Update-Timeline -FromTop }
    $catalogTimer.Start()
}

function Select-PhotoFolder([string]$InitialFolder) {
    $dialog = New-Object System.Windows.Forms.FolderBrowserDialog
    try {
        $dialog.Description = 'Selecciona una carpeta de fotos'
        if ($InitialFolder) { $dialog.SelectedPath = $InitialFolder }
        if ($dialog.ShowDialog() -eq [System.Windows.Forms.DialogResult]::OK) { $dialog.SelectedPath }
    } finally {
        $dialog.Dispose()
    }
}

$choose.Add_Click({
    [xml]$settingsXaml = @'
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation" Title="Configuración de Ikóna"
        Width="690" MinWidth="590" SizeToContent="Height" WindowStartupLocation="CenterOwner" FontFamily="Segoe UI">
  <DockPanel Margin="20">
    <StackPanel DockPanel.Dock="Bottom" Orientation="Horizontal" HorizontalAlignment="Right" Margin="0,14,0,0">
      <Button Name="CancelSettings" Content="Cancelar" IsCancel="True" Padding="16,6" Margin="0,0,8,0"/>
      <Button Name="SaveSettings" Content="Guardar" IsDefault="True" Padding="16,6"/>
    </StackPanel>
    <ScrollViewer VerticalScrollBarVisibility="Auto" HorizontalScrollBarVisibility="Disabled">
      <StackPanel>
        <TextBlock Text="Carpeta principal" FontSize="16" FontWeight="SemiBold"/>
        <DockPanel Margin="0,8,0,20">
          <Button Name="ChangeMain" DockPanel.Dock="Right" Content="Cambiar…" Padding="12,5" Margin="8,0,0,0"/>
          <TextBox Name="MainPath" IsReadOnly="True" VerticalContentAlignment="Center" Padding="6,0"/>
        </DockPanel>
        <TextBlock Text="Carpetas adicionales" FontSize="16" FontWeight="SemiBold"/>
        <StackPanel Orientation="Horizontal" Margin="0,8,0,8">
          <Button Name="AddFolder" Content="Añadir carpeta…" Padding="12,5" Margin="0,0,8,0"/>
          <Button Name="RemoveFolder" Content="Quitar seleccionada" IsEnabled="False" Padding="12,5"/>
        </StackPanel>
        <ListBox Name="ExtraPaths" VerticalAlignment="Top" MinHeight="26" MaxHeight="160" ScrollViewer.VerticalScrollBarVisibility="Auto" ScrollViewer.HorizontalScrollBarVisibility="Auto"/>         <StackPanel Margin="0,16,0,0">
          <Separator Margin="0,0,0,12"/>
          <Button Name="RefreshFolder" Content="Actualizar fotos y vídeos" HorizontalAlignment="Left" Padding="12,5" Margin="0,0,0,10"/>
          <CheckBox Name="RotateOriginalJpeg" Content="Guardar los giros manuales en los JPEG originales" ToolTip="Se aplica al pulsar Girar 90°. Ikóna usa la orientación EXIF automáticamente al mostrar las fotos." Margin="0,0,0,10"/>
          <TextBlock Text="Organizar carpetas" FontSize="16" FontWeight="SemiBold"/>
          <CheckBox Name="AutoOrganize" Content="Organizar automáticamente al actualizar la biblioteca" Margin="0,9,0,6"/>
          <TextBlock Text="Mueve los originales a carpetas Fotos y Videos dentro del año y mes que corresponden. Las fotos y los vídeos se agrupan por día y lugar." TextWrapping="Wrap" Foreground="#C4CAD3"/>
          <WrapPanel Margin="0,8,0,0">
            <Button Name="PreviewMainOrganization" Content="Revisar carpeta principal" Background="#2457D6" Foreground="White" Padding="12,5" Margin="0,0,8,4"/>
            <Button Name="PreviewOrganization" Content="Revisar toda la biblioteca…" Padding="12,5" Margin="0,0,0,4"/>
          </WrapPanel>
        </StackPanel>
      </StackPanel>
    </ScrollViewer>
  </DockPanel>
</Window>
'@
    $settingsWindow = [Windows.Markup.XamlReader]::Load([System.Xml.XmlNodeReader]::new($settingsXaml))
    Set-FotoWindowTheme $settingsWindow
    $settingsWindow.MaxHeight = [Windows.SystemParameters]::WorkArea.Height
    $settingsWindow.Owner = $window
    $mainPath = $settingsWindow.FindName('MainPath')
    $extraPaths = $settingsWindow.FindName('ExtraPaths')
    $removeFolder = $settingsWindow.FindName('RemoveFolder')
    $autoOrganize = $settingsWindow.FindName('AutoOrganize')
    $autoOrganize.IsChecked = $script:AutoOrganize
    $rotateOriginal = $settingsWindow.FindName('RotateOriginalJpeg')
    $rotateOriginal.IsChecked = $script:RotateOriginalJpeg
    $mainPath.Text = $script:CurrentRoot
    foreach ($folder in $script:AdditionalFolders) {
        if ($folder -ne $mainPath.Text) { [void]$extraPaths.Items.Add($folder) }
    }
    $settingsWindow.FindName('ChangeMain').Add_Click({
        $folder = Select-PhotoFolder $mainPath.Text
        if ($folder) {
            $mainPath.Text = $folder
            foreach ($extra in @($extraPaths.Items)) {
                if ($extra -eq $folder) { $extraPaths.Items.Remove($extra) }
            }
        }
    })
    $settingsWindow.FindName('AddFolder').Add_Click({
        $folder = Select-PhotoFolder $mainPath.Text
        if ($folder -and $folder -ne $mainPath.Text -and $folder -notin $extraPaths.Items) {
            $extraPaths.SelectedIndex = $extraPaths.Items.Add($folder)
        }
    })
    $extraPaths.Add_SelectionChanged({ $removeFolder.IsEnabled = $extraPaths.SelectedIndex -ge 0 })
    $removeFolder.Add_Click({
        if ($extraPaths.SelectedIndex -ge 0) { $extraPaths.Items.RemoveAt($extraPaths.SelectedIndex) }
    })
    $settingsWindow.FindName('RefreshFolder').Add_Click({
        if ($script:CatalogWorker -and $script:CatalogReadingDisk) {
            [void][System.Windows.MessageBox]::Show($settingsWindow, 'La biblioteca ya se está actualizando.')
            return
        }
        if ($mainPath.Text -ne $script:CurrentRoot -or
            (@($extraPaths.Items) -join "`n") -ne ($script:AdditionalFolders -join "`n") -or
            $autoOrganize.IsChecked -ne $script:AutoOrganize) {
            [void][System.Windows.MessageBox]::Show($settingsWindow, 'Guarda primero los cambios de configuración que quieres usar para actualizar.')
            return
        }
        $settingsWindow.Tag = 'Refresh'
        $settingsWindow.DialogResult = $true
    })
    $reviewOrganization = {
        param($sender, $eventArgs)
        if ($mainPath.Text -ne $script:CurrentRoot -or
            (@($extraPaths.Items) -join "`n") -ne ($script:AdditionalFolders -join "`n")) {
            [void][System.Windows.MessageBox]::Show($settingsWindow, 'Guarda primero los cambios de las carpetas.')
            return
        }
        Show-OrganizationPreview $settingsWindow -MainOnly:($sender.Name -eq 'PreviewMainOrganization')
    }
    $settingsWindow.FindName('PreviewMainOrganization').Add_Click($reviewOrganization)
    $settingsWindow.FindName('PreviewOrganization').Add_Click($reviewOrganization)
    $settingsWindow.FindName('SaveSettings').Add_Click({
        $foldersChanged = $mainPath.Text -ne $script:CurrentRoot -or
            (@($extraPaths.Items) -join "`n") -ne ($script:AdditionalFolders -join "`n")
        try {
            Save-Settings $mainPath.Text @($extraPaths.Items) ($autoOrganize.IsChecked -eq $true) ($rotateOriginal.IsChecked -eq $true)
        } catch {
            [void][System.Windows.MessageBox]::Show($settingsWindow, $_.Exception.Message, 'No se pudo guardar la configuración')
            return
        }
        $script:CurrentRoot = $mainPath.Text
        $script:AdditionalFolders = @($extraPaths.Items)
        $script:AutoOrganize = $autoOrganize.IsChecked -eq $true
        $script:RotateOriginalJpeg = $rotateOriginal.IsChecked -eq $true
        if ($foldersChanged) { $settingsWindow.Tag = 'FoldersChanged' }
        $settingsWindow.DialogResult = $true
    })
    if ($settingsWindow.ShowDialog() -eq $true) {
        if ($settingsWindow.Tag -eq 'Refresh') { Request-CatalogRefresh }
        elseif ($settingsWindow.Tag -eq 'FoldersChanged') { Request-CatalogRefresh -FoldersChanged }
    }
})
function Request-CatalogRefresh([switch]$FoldersChanged) {
    if ($script:CatalogWorker) {
        if ($FoldersChanged) { $script:RefreshRequested = 'FoldersChanged' }
        elseif (-not $script:CatalogReadingDisk -and -not $script:RefreshRequested) { $script:RefreshRequested = 'Refresh' }
        if (-not $script:CatalogReadingDisk) { Set-UpdateProgress 0 'Preparando actualización…' $true }
    } else { Update-Catalog -FromDisk -SkipOrganization:$FoldersChanged }
}

$window.FindName('RefreshLibrary').Add_Click({ Request-CatalogRefresh })
$window.FindName('OpenDuplicates').Add_Click({ Show-Duplicates $window })
$inspector = $window.FindName('InspectorPanel')
$inspectorColumn = $window.FindName('InspectorColumn')
$inspectorSplitter = $window.FindName('GallerySplitter')
$script:InspectorWidth = $inspectorColumn.Width
$window.FindName('ToggleDetails').Add_Click({
    param($button, $eventArgs)
    if ($inspector.Visibility -eq 'Visible') {
        $script:InspectorWidth = $inspectorColumn.Width
        $inspector.Visibility = 'Collapsed'
        $inspectorSplitter.Visibility = 'Collapsed'
        $inspectorColumn.MinWidth = 0
        $inspectorColumn.Width = [Windows.GridLength]::new(0)
        $button.Content = 'Mostrar detalles'
    } else {
        $inspectorColumn.MinWidth = 225
        $inspectorColumn.Width = $script:InspectorWidth
        $inspector.Visibility = 'Visible'
        $inspectorSplitter.Visibility = 'Visible'
        $button.Content = 'Ocultar detalles'
    }
})

$search.Add_TextChanged({ $searchTimer.Stop(); $searchTimer.Start() })
$clear.Add_Click({
    $search.Clear()
    [void]$search.Focus()
    $searchTimer.Stop()
    Update-Timeline -FromTop
})
$mediaChoice.Add_SelectionChanged({
    if ($mediaChoice.SelectedIndex -lt 0) { return }
    $script:MonthFilter = 0
    $script:PlaceFilter = ''
    Clear-CatalogMarks
    Show-PhotoDetails $null
    Update-Timeline
})
$viewDetails.Add_Checked({ Update-Timeline })
$viewIcons.Add_Checked({ Update-Timeline })
$timelineList.Add_SizeChanged({
    if ($viewIcons.IsChecked) { $layoutTimer.Stop(); $layoutTimer.Start() }
})
$detailColumns.AddHandler([System.Windows.Controls.Primitives.ButtonBase]::ClickEvent, [System.Windows.RoutedEventHandler]{
    param($sender, $eventArgs)
    $column = $eventArgs.OriginalSource.Tag
    if ($column -eq $script:TimelineSort) { $script:TimelineDescending = -not $script:TimelineDescending }
    else {
        $script:TimelineSort = $column
        $script:TimelineDescending = $column -eq 'DateTaken'
    }
    Update-Timeline
})

$jumpYear.Add_SelectionChanged({
    if ($script:SyncingTimeline -or -not $script:TimelineScroll -or -not $jumpYear.SelectedItem) { return }
    $script:JumpTarget = $script:Timeline.Months[$jumpYear.SelectedItem.MonthIndex]
    $script:TimelineScroll.ScrollToVerticalOffset($script:JumpTarget.RowIndex)
})
$jumpMonth.Add_SelectionChanged({
    if ($script:SyncingTimeline -or $null -eq $jumpMonth.SelectedValue) { return }
    $script:MonthFilter = [int]$jumpMonth.SelectedValue
    Update-Timeline -FromTop
})
$filterPlace.Add_SelectionChanged({
    if ($script:SyncingTimeline -or $null -eq $filterPlace.SelectedItem) { return }
    $script:PlaceFilter = [string]$filterPlace.SelectedItem
    Update-Timeline -FromTop
})
$timelineList.Add_PreviewMouseWheel({
    param($sender, $eventArgs)
    $script:JumpTarget = $null
    if ($viewIcons.IsChecked -and $script:TimelineScroll) {
        $step = if ($eventArgs.Delta -lt 0) { 1 } else { -1 }
        $script:TimelineScroll.ScrollToVerticalOffset([Math]::Max(0, $script:TimelineScroll.VerticalOffset + $step))
        $eventArgs.Handled = $true
    }
})
$timelineList.AddHandler([System.Windows.Controls.ScrollViewer]::ScrollChangedEvent, [System.Windows.Controls.ScrollChangedEventHandler]{
    param($sender, $eventArgs)
    if ($eventArgs.HorizontalChange) { $detailColumns.RenderTransform.X = -$eventArgs.HorizontalOffset }
    if ($script:SyncingTimeline -or -not $script:Timeline.Rows.Count -or -not $eventArgs.VerticalChange) { return }
    if ($script:JumpTarget -and $eventArgs.VerticalOffset -eq [Math]::Min($script:JumpTarget.RowIndex, $script:TimelineScroll.ScrollableHeight)) { return }
    $script:JumpTarget = $null
    $index = [Math]::Min([int][Math]::Floor($eventArgs.VerticalOffset), $script:Timeline.Rows.Count - 1)
    $script:SyncingTimeline = $true
    try { Set-TimelineNavigation $script:Timeline.Rows[$index].MonthIndex }
    finally { $script:SyncingTimeline = $false }
})

function Set-VideoPlaybackAction([bool]$Playing, [string]$Label) {
    $script:VideoPlaying = $Playing
    $playVideo.Content = if ($Playing) { [string][char]0xE769 } else { [string][char]0xE768 }
    $playVideo.Tag = if ($Playing) { 'Playing' } else { $null }
    $playVideo.ToolTip = $Label
    [System.Windows.Automation.AutomationProperties]::SetName($playVideo, $Label)
}

function Update-PhotoLocationDetails([FotoArchivo.Photo]$Photo) {
    $placeAttribution.Visibility = if ($Photo -and $Photo.PlaceName) { 'Visible' } else { 'Collapsed' }
    $placeAttribution.Text = if ($Photo -and $Photo.PlaceIsApproximate) { 'Datos de GeoNames · CC BY 4.0' } else { '© OpenStreetMap contributors' }
    $findPlace.Visibility = if ($Photo -and $Photo.LocationKey -and (-not $Photo.PlaceName -or $Photo.PlaceIsApproximate)) { 'Visible' } else { 'Collapsed' }
    $findPlace.IsEnabled = -not $script:PlaceWorker
    $openPlaceMap.Visibility = if ($Photo -and $Photo.LocationKey) { 'Visible' } else { 'Collapsed' }
    $detailLocation.Text = if ($Photo -and $Photo.PlaceIsApproximate) { "Localidad aproximada: $($Photo.PlaceName)" }
        elseif ($Photo -and $Photo.PlaceName) { "Ubicación: $($Photo.PlaceName)" }
        elseif ($Photo -and $Photo.LocationKey) { "Coordenadas GPS: $($Photo.Location)" } else { '' }
    $detailLocation.Visibility = if ($detailLocation.Text) { 'Visible' } else { 'Collapsed' }
}

function Show-PhotoDetails([FotoArchivo.Photo]$p) {
    $p = Resolve-CatalogPath $p
    if ($videoPreview.Source) { $videoPreview.Close(); $videoPreview.Source = $null }
    $videoPreview.LayoutTransform.Children[0].Angle = 0
    $videoPreview.Visibility = 'Collapsed'
    $videoStatus.Visibility = 'Collapsed'
    $playVideo.Visibility = 'Collapsed'
    $script:VideoPlaying = $false
    $preview.DataContext = $p
    Update-SelectedActions
    $placeStatus.Visibility = 'Collapsed'
    Update-PhotoLocationDetails $p
    Request-SelectedLocality $p
    if (-not $p) {
        $detailName.Text = 'Selecciona un archivo para ver sus datos'
        $detailText.Text = ''
        return
    }
    $detailName.Text = $p.Name
    $dateSource = if ($p.DateTaken) { $p.DateTaken.ToString('dd/MM/yyyy HH:mm:ss') } else { 'Sin dato' }
    $cameraText = if ($p.Camera) { $p.Camera } else { 'No indicada' }
    $metadataDate = if ($p.MetadataDate -ne [datetime]::MinValue -and $p.MetadataDate -ne $p.DateTaken) { "`nFecha en metadatos: $($p.MetadataDate.ToString('dd/MM/yyyy HH:mm:ss'))" }
    $dateLabel = if ($p.DateSource -like 'Creación*') { 'Fecha de creación' } elseif ($p.DateSource -eq 'Captura (metadatos)') { 'Fecha de captura' } else { 'Fecha disponible' }
    $summary = "$($dateLabel): $dateSource ($($p.DateSource))$metadataDate`nFormato: $($p.DetailFormat)`nTamaño: $($p.DetailSize)`nRuta: $($p.Path)"
    $dimensions = if ($p.Width -and $p.Height) { "$($p.Width) × $($p.Height)" } else { 'No indicadas' }
    $detailText.Text = "$summary`nDimensiones: $dimensions`nCámara: $cameraText"
    if ($p.IsVideo) {
        Set-VideoPlaybackAction $false 'Reproducir vídeo'
        $playVideo.IsEnabled = $true
        $playVideo.Visibility = 'Visible'
    }
}

function Assert-CatalogFileCurrent([FotoArchivo.Photo]$Photo) {
    $file = [IO.FileInfo]::new($Photo.Path)
    if (-not $file.Exists) { throw 'El archivo no está disponible en esa ruta. Pulsa Actualizar fotos y vídeos para revisar el catálogo.' }
    if ($file.Length -ne $Photo.Size -or $file.LastWriteTimeUtc.Ticks -ne $Photo.ModifiedTicks -or
        ($Photo.CreatedTicks -and $file.CreationTimeUtc.Ticks -ne $Photo.CreatedTicks)) {
        throw 'El archivo cambió desde la última actualización. Pulsa Actualizar fotos y vídeos antes de continuar.'
    }
}

function Remove-CatalogFiles([object[]]$Files) {
    $removed = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    $cache = $script:CatalogWriter
    $ownsWriter = -not $cache
    if ($ownsWriter) { $cache = Open-CatalogWriter $script:CatalogCachePath $null }
    try {
        foreach ($file in $Files) {
            [void]$removed.Add($file.Path)
            [void]$removed.Add($file.PreviousPath)
            Write-CatalogRecord $cache @{ Path = $file.Path; Removed = $true }
        }
    }
    finally { if ($ownsWriter -and $cache.Writer) { $cache.Writer.Dispose() } }
    foreach ($path in $removed) {
        $script:CatalogEdits[$path] = $false
        $marked = $null
        if ($script:MarkedFiles.TryGetValue($path, [ref]$marked)) {
            $marked.IsMarked = $false
            [void]$script:MarkedFiles.Remove($path)
        }
    }
    $match = { param($candidate) $removed.Contains($candidate.Path) }.GetNewClosure()
    [void]$script:Photos.RemoveAll([Predicate[FotoArchivo.Photo]]$match)
    $cache.Failed
}

$revealFile.Add_Click({
    $selected = Resolve-CatalogPath $preview.DataContext
    if (-not $selected) { return }
    try {
        if (-not [IO.File]::Exists($selected.Path)) { throw 'El archivo no está disponible en esa ruta.' }
        [FotoArchivo.FileActions]::Reveal($selected.Path)
    } catch {
        [void][System.Windows.MessageBox]::Show($window, $_.Exception.Message, 'No se pudo abrir la carpeta')
    }
})
function Send-CatalogFilesToRecycle([FotoArchivo.Photo[]]$Files, [switch]$Marked, [Windows.Window]$Owner = $window, [switch]$PassThru,
    [Collections.Generic.List[FotoArchivo.Photo[]]]$PreserveGroups, [switch]$UnconfirmedCandidates) {
    if (-not $Files.Count) { return }
    $title = if ($Marked) { 'Eliminar archivos marcados' } else { 'Eliminar archivo' }
    $question = if ($Marked -and $Files.Count -gt 1) { "¿Enviar los $($Files.Count) archivos marcados a la Papelera de reciclaje?" }
    else { "¿Enviar «$($Files[0].Name)» a la Papelera de reciclaje?" }
    if ($Marked -and -not $PassThru) {
        $hidden = @($Files | Where-Object { -not $script:Timeline.Contains($_.Path) }).Count
        if ($hidden) { $question += "`nLa selección incluye $hidden fuera de la vista actual." }
    }
    if ($null -ne $PreserveGroups) { $question += "`nSe comprobará que quede al menos un archivo disponible en cada grupo afectado." }
    elseif ($UnconfirmedCandidates) { $question += "`nEstos archivos comparten tamaño y pueden tener contenido distinto." }
    elseif ($PassThru) { $question += "`nLa selección puede incluir todas las copias de un grupo." }
    $answer = [System.Windows.MessageBox]::Show($Owner, $question, $title,
        [System.Windows.MessageBoxButton]::YesNo, [System.Windows.MessageBoxImage]::Warning, [System.Windows.MessageBoxResult]::No)
    if ($answer -ne [System.Windows.MessageBoxResult]::Yes) { return }

    $valid = [System.Collections.Generic.Dictionary[string, object]]::new([StringComparer]::OrdinalIgnoreCase)
    $recycled = [System.Collections.Generic.List[object]]::new()
    $failures = [System.Collections.Generic.List[string]]::new()
    $saveFailed = $false
    $cancelled = $false
    $protectedGroups = 0
    $firstProtected = $null
    [Threading.Monitor]::Enter($script:CatalogGate)
    try {
        foreach ($file in $Files) {
            $current = Resolve-CatalogPath $file
            try {
                if ($current.ModifiedTicks -ne $file.ModifiedTicks -or $current.Size -ne $file.Size) {
                    throw 'El archivo cambió desde que se marcó.'
                }
                Assert-CatalogFileCurrent $current
                $valid[$current.Path] = [pscustomobject]@{ Path = $current.Path; PreviousPath = $file.Path }
            } catch { $failures.Add("$($file.Name) — $($_.Exception.Message)") }
        }
        if ($valid.Count) {
            if ($null -ne $PreserveGroups) {
                foreach ($group in $PreserveGroups) {
                    $targets = [Collections.Generic.List[string]]::new()
                    foreach ($copy in $group) {
                        $current = Resolve-CatalogPath $copy
                        if ($valid.ContainsKey($current.Path)) { $targets.Add($current.Path) }
                    }
                    if (-not $targets.Count) { continue }

                    $hasSurvivor = $false
                    foreach ($copy in $group) {
                        $current = Resolve-CatalogPath $copy
                        if ($valid.ContainsKey($current.Path)) { continue }
                        try {
                            Assert-CatalogFileCurrent $copy
                            $hasSurvivor = $true
                            break
                        } catch { }
                    }
                    if (-not $hasSurvivor) {
                        foreach ($target in $targets) { [void]$valid.Remove($target) }
                        $protectedGroups++
                        if (-not $firstProtected) { $firstProtected = $group[0].Name }
                    }
                }
            }
        }
        if ($valid.Count) {
            $selected = Resolve-CatalogPath $preview.DataContext
            $closePreview = $selected -and $valid.ContainsKey($selected.Path)
            if ($closePreview) { Show-PhotoDetails $null }
            $ownerHandle = [System.Windows.Interop.WindowInteropHelper]::new($Owner).Handle
            try { $cancelled = -not [FotoArchivo.FileActions]::Recycle([string[]]@($valid.Keys), $ownerHandle) }
            catch { $failures.Add($_.Exception.Message) }

            foreach ($item in $valid.Values) {
                if (-not [IO.File]::Exists($item.Path)) { $recycled.Add($item) }
            }
            if ($recycled.Count) { $saveFailed = Remove-CatalogFiles @($recycled.ToArray()) }
            if ($closePreview -and [IO.File]::Exists($selected.Path)) { Show-PhotoDetails $selected }
        }
    } catch {
        $failures.Add($_.Exception.Message)
    } finally { [Threading.Monitor]::Exit($script:CatalogGate) }

    if ($recycled.Count) { Update-Timeline }
    $message = if ($recycled.Count -eq 1) { '1 archivo enviado a la Papelera.' }
    else { "$($recycled.Count) archivos enviados a la Papelera." }
    $remaining = $Files.Count - $recycled.Count
    if ($remaining) {
        if ($cancelled) { $message += " Se canceló el envío de $remaining." }
        else { $message += " $remaining quedaron en sus carpetas." }
    }
    if ($protectedGroups) {
        $message += " Grupos omitidos al no poder verificar una copia para conservar: $protectedGroups. Primer grupo: «$firstProtected»."
    }
    if ($saveFailed) { $message += ' Pulsa Actualizar fotos y vídeos para actualizar el catálogo guardado.' }
    $status.Text = $message
    if ($failures.Count -or $protectedGroups -or ($remaining -and -not $cancelled)) {
        if ($failures.Count) { $message += "`n`n$($failures[0])" }
        [void][System.Windows.MessageBox]::Show($Owner, $message, $title)
    }
    if ($PassThru) { foreach ($item in $recycled) { $item.PreviousPath } }
}

$deleteFile.Add_Click({
    if ($preview.DataContext) { Send-CatalogFilesToRecycle @($preview.DataContext) }
})
$recycleMarked.Add_Click({ Send-CatalogFilesToRecycle @($script:MarkedFiles.Values) -Marked })
$clearMarks.Add_Click({ Clear-CatalogMarks })
function Rotate-CatalogFiles([FotoArchivo.Photo[]]$Files) {
    $changed = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    $failed = 0
    $firstError = ''
    [Threading.Monitor]::Enter($script:CatalogGate)
    try {
        $cache = $script:CatalogWriter
        $ownsWriter = -not $cache
        if ($ownsWriter) { $cache = Open-CatalogWriter $script:CatalogCachePath $null }
        try {
            foreach ($photo in $Files) {
                if (-not $photo) { continue }
                try {
                    $current = Resolve-CatalogPath $photo
                    if ($changed.Contains($current.Path)) { continue }
                    $edit = $null
                    if (($script:CatalogEdits.TryGetValue($current.Path, [ref]$edit) -and $edit -is [bool]) -or
                        $current.Size -ne $photo.Size -or $current.ModifiedTicks -ne $photo.ModifiedTicks) {
                        throw 'El archivo cambió desde que se seleccionó.'
                    }
                    Assert-CatalogFileCurrent $current
                    if ($script:RotateOriginalJpeg) {
                        [FotoArchivo.JpegOrientation]::Rotate($current.Path, ($current.Rotation + 90), $current.Size, $current.ModifiedTicks)
                        $updatedFile = [IO.FileInfo]::new($current.Path)
                        $current.Size = $updatedFile.Length
                        $current.ModifiedTicks = $updatedFile.LastWriteTimeUtc.Ticks
                        $current.Rotation = 0
                    } else {
                        $current.Rotation = ($current.Rotation + 90) % 360
                    }
                    $photo.Rotation = $current.Rotation
                    $script:CatalogEdits[$current.Path] = $current
                    Write-CatalogEntry $cache $current $current.Path $null
                    [void]$changed.Add($current.Path)
                } catch {
                    $failed++
                    if (-not $firstError) { $firstError = "$($photo.Name) — $($_.Exception.Message)" }
                }
            }
        } finally { if ($ownsWriter -and $cache.Writer) { $cache.Writer.Dispose() } }
    } finally { [Threading.Monitor]::Exit($script:CatalogGate) }

    [pscustomobject]@{ Count = $changed.Count; Failed = $failed; FirstError = $firstError; CacheFailed = $cache.Failed }
}

function Invoke-CatalogRotation([FotoArchivo.Photo[]]$Files) {
    if (-not $Files.Count) { return }
    if ($script:RotateOriginalJpeg -and $script:CatalogWorker) {
        $status.Text = 'Espera a que termine la actualización para girar los originales.'
        return
    }
    $selection = $preview.DataContext
    $result = Rotate-CatalogFiles $Files
    if ($script:RotateOriginalJpeg -and $result.Count) {
        Update-Timeline
        if ($selection) {
            $preview.DataContext = $null
            Show-PhotoDetails $selection
        }
    }
    if ($videoPreview.Source -and $videoPreview.NaturalVideoWidth) { Update-VideoDetails }
    Update-CatalogStatus
    $status.Text += if ($result.Count -eq 1) { ' Se giró 1 archivo 90°.' } else { " Se giraron $($result.Count) archivos 90°." }
    if ($result.CacheFailed) { $status.Text += ' No se pudo actualizar el catálogo guardado. Actualiza la biblioteca para sincronizarlo.' }
    if ($result.Failed) {
        $status.Text += " Fallos: $($result.Failed)."
        [void][System.Windows.MessageBox]::Show($window, $result.FirstError, 'No se pudieron girar todos los archivos')
    }
}

$rotatePhoto.Add_Click({ Invoke-CatalogRotation @($preview.DataContext) })
$rotateMarked.Add_Click({ Invoke-CatalogRotation @($script:MarkedFiles.Values) })

$playVideo.Add_Click({
    $media = $preview.DataContext
    if (-not $media -or -not $media.IsVideo) { return }
    if ($script:VideoPlaying) {
        $videoPreview.Pause()
        Set-VideoPlaybackAction $false 'Continuar reproducción'
        return
    }
    if (-not $videoPreview.Source) { $videoPreview.Source = [uri]$media.Path }
    $videoPreview.Visibility = 'Visible'
    $videoPreview.Play()
    Set-VideoPlaybackAction $true 'Pausar vídeo'
})
function Update-VideoDetails {
    $duration = if ($videoPreview.NaturalDuration.HasTimeSpan) { $videoPreview.NaturalDuration.TimeSpan.ToString('c') } else { 'No indicada' }
    $width = $videoPreview.NaturalVideoWidth
    $height = $videoPreview.NaturalVideoHeight
    $rotation = $videoPreview.LayoutTransform.Children[0].Angle + $preview.DataContext.Rotation
    if ($rotation % 180) { $width, $height = $height, $width }
    $videoStatus.Text = "Duración: $duration · $width × $height"
    $videoStatus.Visibility = 'Visible'
}

$videoPreview.Add_MediaOpened({
    $media = $preview.DataContext
    if (-not $media -or -not $media.IsVideo) { return }
    $videoPreview.LayoutTransform.Children[0].Angle = [FotoArchivo.Video]::PlaybackRotation(
        $media.Path, $videoPreview.NaturalVideoWidth, $videoPreview.NaturalVideoHeight)
    Update-VideoDetails
})
$videoPreview.Add_MediaEnded({
    $videoPreview.Stop()
    Set-VideoPlaybackAction $false 'Reproducir vídeo'
})
$videoPreview.Add_MediaFailed({
    $videoPreview.Close()
    $videoPreview.Source = $null
    $videoPreview.Visibility = 'Collapsed'
    Set-VideoPlaybackAction $false 'Reproducir vídeo'
    $playVideo.IsEnabled = $false
    $videoStatus.Text = 'Windows no pudo reproducir este archivo. Comprueba que esté disponible y que Windows admita su códec.'
    $videoStatus.Visibility = 'Visible'
})

$timelineList.AddHandler([System.Windows.Controls.Primitives.ButtonBase]::ClickEvent, [System.Windows.RoutedEventHandler]{
    param($sender, $eventArgs)
    $source = $eventArgs.OriginalSource
    if ($source.Tag -isnot [FotoArchivo.Photo]) { return }
    $photo = $source.Tag
    if ($source -is [System.Windows.Controls.CheckBox]) {
        $photo.IsMarked = $source.IsChecked -eq $true
        if ($photo.IsMarked) { $script:MarkedFiles[$photo.Path] = $photo }
        else { [void]$script:MarkedFiles.Remove($photo.Path) }
        Update-MarkedToolbar
    } else { Show-PhotoDetails $photo }
})
$timelineList.Add_SelectionChanged({
    $row = $timelineList.SelectedItem
    if ($row -and $row.Photo) { Show-PhotoDetails $row.Photo }
})

function Show-LargeMedia([Windows.Window]$Owner, [FotoArchivo.Photo]$Photo) {
    $Photo = Resolve-CatalogPath $Photo
    if (-not $Photo) { return }
    if (-not [IO.File]::Exists($Photo.Path)) {
        [void][System.Windows.MessageBox]::Show($Owner, 'El archivo no está disponible en esa ruta.', 'Ikóna')
        return
    }

    $markup = @"
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation"
        xmlns:gallery="clr-namespace:FotoArchivo;assembly=$([FotoArchivo.Photo].Assembly.GetName().Name)"
        Width="1050" Height="740" WindowStartupLocation="CenterOwner" FontFamily="Segoe UI" Background="#14120F">
  <DockPanel Margin="12">
    <DockPanel DockPanel.Dock="Bottom" Margin="0,10,0,0" LastChildFill="True">
      <Button DockPanel.Dock="Right" Content="Cerrar" IsCancel="True" Padding="12,5" Margin="8,0,0,0"/>
      <Button Name="TogglePlayback" DockPanel.Dock="Right" Content="Pausar" Padding="12,5" Visibility="Collapsed"/>
      <TextBlock Name="MediaMessage" Foreground="White" VerticalAlignment="Center" TextTrimming="CharacterEllipsis"/>
    </DockPanel>
    <Grid Name="VideoProgress" DockPanel.Dock="Bottom" Visibility="Collapsed" Margin="0,10,0,0">
      <Grid.ColumnDefinitions><ColumnDefinition Width="*"/><ColumnDefinition Width="Auto"/></Grid.ColumnDefinitions>
      <Slider Name="PlaybackPosition" Minimum="0" Maximum="1" SmallChange="5" LargeChange="15"
              IsMoveToPointEnabled="True" IsEnabled="False" VerticalAlignment="Center"
              AutomationProperties.Name="Posición del vídeo" ToolTip="Haz clic o arrastra para adelantar o retroceder"/>
      <TextBlock Name="PlaybackTime" Grid.Column="1" Foreground="#F7EFE3" Margin="12,0,0,0" VerticalAlignment="Center"/>
    </Grid>
    <Grid Name="MediaViewport" Background="Transparent" ClipToBounds="True">
      <Grid Name="MediaContent">
        <Grid.RenderTransform>
          <TransformGroup>
            <ScaleTransform/>
            <TranslateTransform/>
          </TransformGroup>
        </Grid.RenderTransform>
        <Image Name="LargePhoto" Stretch="Uniform" StretchDirection="DownOnly" Visibility="Collapsed" gallery:Thumbnail.Photo="{Binding}">
          <Image.LayoutTransform><RotateTransform Angle="{Binding Rotation, FallbackValue=0}"/></Image.LayoutTransform>
        </Image>
        <MediaElement Name="LargeVideo" LoadedBehavior="Manual" UnloadedBehavior="Close" ScrubbingEnabled="True" Stretch="Uniform" Visibility="Collapsed">
          <MediaElement.LayoutTransform><RotateTransform/></MediaElement.LayoutTransform>
        </MediaElement>
      </Grid>
    </Grid>
  </DockPanel>
</Window>
"@
    $viewer = [Windows.Markup.XamlReader]::Load([Xml.XmlNodeReader]::new([xml]$markup))
    Set-FotoWindowTheme $viewer
    $viewer.Owner = $Owner
    $viewer.Title = $Photo.Name
    $largePhoto = $viewer.FindName('LargePhoto')
    $largeVideo = $viewer.FindName('LargeVideo')
    $toggle = $viewer.FindName('TogglePlayback')
    $message = $viewer.FindName('MediaMessage')
    $message.ToolTip = $Photo.Path
    $message.Text = $Photo.Path

    $viewport = $viewer.FindName('MediaViewport')
    $transforms = $viewer.FindName('MediaContent').RenderTransform.Children
    $scale = $transforms[0]
    $offset = $transforms[1]
    $drag = @{ Position = $null }

    function Set-MediaOffset([double]$X, [double]$Y) {
        $offset.X = [Math]::Min(0.0, [Math]::Max($viewport.ActualWidth * (1 - $scale.ScaleX), $X))
        $offset.Y = [Math]::Min(0.0, [Math]::Max($viewport.ActualHeight * (1 - $scale.ScaleY), $Y))
    }

    $viewport.Add_PreviewMouseLeftButtonDown({
        param($sender, $eventArgs)
        if ($scale.ScaleX -le 1 -or -not $viewport.CaptureMouse()) { return }
        $drag.Position = $eventArgs.GetPosition($viewport)
        $viewport.Cursor = [Windows.Input.Cursors]::SizeAll
        $eventArgs.Handled = $true
    })
    $viewport.Add_PreviewMouseMove({
        param($sender, $eventArgs)
        if ($null -eq $drag.Position -or -not $viewport.IsMouseCaptured) { return }
        if ($eventArgs.LeftButton -ne 'Pressed') {
            $viewport.ReleaseMouseCapture()
            return
        }

        $pointer = $eventArgs.GetPosition($viewport)
        Set-MediaOffset ($offset.X + $pointer.X - $drag.Position.X) ($offset.Y + $pointer.Y - $drag.Position.Y)
        $drag.Position = $pointer
        $eventArgs.Handled = $true
    })
    $viewport.Add_PreviewMouseLeftButtonUp({
        param($sender, $eventArgs)
        if (-not $viewport.IsMouseCaptured) { return }
        $viewport.ReleaseMouseCapture()
        $eventArgs.Handled = $true
    })
    $viewport.Add_LostMouseCapture({
        $drag.Position = $null
        if ($scale.ScaleX -gt 1) { $viewport.Cursor = [Windows.Input.Cursors]::Hand }
        else { $viewport.ClearValue([Windows.FrameworkElement]::CursorProperty) }
    })
    $viewport.Add_PreviewMouseWheel({
        param($sender, $eventArgs)
        if ($eventArgs.Delta -eq 0) { return }

        $previousZoom = $scale.ScaleX
        $zoom = [Math]::Max(1.0, [Math]::Min(4.0, $previousZoom * [Math]::Pow(2, $eventArgs.Delta / 480.0)))
        if ($zoom -ne $previousZoom) {
            $pointer = $eventArgs.GetPosition($viewport)
            $ratio = $zoom / $previousZoom
            $scale.ScaleX = $zoom
            $scale.ScaleY = $zoom
            Set-MediaOffset ($pointer.X - ($pointer.X - $offset.X) * $ratio) ($pointer.Y - ($pointer.Y - $offset.Y) * $ratio)
            if ($zoom -eq 1) {
                if ($viewport.IsMouseCaptured) { $viewport.ReleaseMouseCapture() }
                $viewport.ClearValue([Windows.FrameworkElement]::CursorProperty)
            } elseif (-not $viewport.IsMouseCaptured) {
                $viewport.Cursor = [Windows.Input.Cursors]::Hand
            }
        }
        $eventArgs.Handled = $true
    })
    $viewport.Add_SizeChanged({
        Set-MediaOffset $offset.X $offset.Y
    })

    if ($Photo.IsVideo) {
        if ($script:VideoPlaying) {
            $videoPreview.Pause()
            $script:VideoPlaying = $false
            Set-VideoPlaybackAction $false 'Reproducir vídeo'
        }
        $largeVideo.Visibility = 'Visible'
        $toggle.Visibility = 'Visible'
        $toggle.IsEnabled = $false

        $progress = $viewer.FindName('VideoProgress')
        $position = $viewer.FindName('PlaybackPosition')
        $time = $viewer.FindName('PlaybackTime')
        $playback = @{ Updating = $false; Dragging = $false; Ended = $false }
        $progressTimer = [Windows.Threading.DispatcherTimer]::new()
        $progressTimer.Interval = [timespan]::FromMilliseconds(200)

        function Update-PlaybackPosition([double]$Seconds) {
            $playback.Updating = $true
            try { $position.Value = $Seconds }
            finally { $playback.Updating = $false }
        }

        function Seek-Playback {
            if (-not $position.IsEnabled) { return }
            try {
                $largeVideo.Position = [timespan]::FromSeconds($position.Value)
                $playback.Ended = $position.Value -ge $position.Maximum
            } catch {
                $progressTimer.Stop()
                $position.IsEnabled = $false
                $message.Text = 'Windows no permite cambiar la posición de este vídeo.'
            }
        }

        function Update-PlaybackTime {
            $format = if ($position.Maximum -ge 86400) { 'd\.hh\:mm\:ss' }
                elseif ($position.Maximum -ge 3600) { 'h\:mm\:ss' } else { 'mm\:ss' }
            $elapsed = [timespan]::FromSeconds($position.Value)
            $duration = [timespan]::FromSeconds($position.Maximum)
            $time.Text = $elapsed.ToString($format) + ' / ' + $duration.ToString($format)
        }

        $position.Add_ValueChanged({
            Update-PlaybackTime
            if (-not $playback.Updating -and -not $playback.Dragging) { Seek-Playback }
        })
        $position.AddHandler([Windows.Controls.Primitives.Thumb]::DragStartedEvent, [Windows.Controls.Primitives.DragStartedEventHandler]{
            $playback.Dragging = $true
        })
        $position.AddHandler([Windows.Controls.Primitives.Thumb]::DragCompletedEvent, [Windows.Controls.Primitives.DragCompletedEventHandler]{
            param($sender, $eventArgs)
            $playback.Dragging = $false
            if ($eventArgs.Canceled) { Update-PlaybackPosition $largeVideo.Position.TotalSeconds }
            else { Seek-Playback }
        })
        $progressTimer.Add_Tick({
            if (-not $playback.Dragging) { Update-PlaybackPosition $largeVideo.Position.TotalSeconds }
        })
        $viewer.Add_Closed({ $progressTimer.Stop() })

        $largeVideo.Add_MediaOpened({
            $largeVideo.LayoutTransform.Angle = $Photo.Rotation + [FotoArchivo.Video]::PlaybackRotation(
                $Photo.Path, $largeVideo.NaturalVideoWidth, $largeVideo.NaturalVideoHeight)
            $toggle.IsEnabled = $true
            if ($largeVideo.NaturalDuration.HasTimeSpan -and $largeVideo.NaturalDuration.TimeSpan.TotalSeconds -gt 0) {
                $position.Maximum = $largeVideo.NaturalDuration.TimeSpan.TotalSeconds
                $progress.Visibility = 'Visible'
                $position.IsEnabled = $true
                Update-PlaybackTime
                $progressTimer.Start()
            }
        })
        $largeVideo.Add_MediaEnded({
            $progressTimer.Stop()
            $largeVideo.Pause()
            $playback.Ended = $true
            $toggle.Content = 'Reproducir'
            if ($position.IsEnabled -and -not $playback.Dragging) { Update-PlaybackPosition $position.Maximum }
        })
        $largeVideo.Add_MediaFailed({
            $progressTimer.Stop()
            $progress.Visibility = 'Collapsed'
            $position.IsEnabled = $false
            $toggle.IsEnabled = $false
            $message.Text = 'Windows no pudo reproducir este vídeo. Comprueba el archivo y su códec.'
        })
        $toggle.Add_Click({
            if ($toggle.Content -eq 'Pausar') {
                $largeVideo.Pause()
                $progressTimer.Stop()
                if ($position.IsEnabled) { Update-PlaybackPosition $largeVideo.Position.TotalSeconds }
                $toggle.Content = 'Reproducir'
            } else {
                if ($playback.Ended) {
                    $largeVideo.Stop()
                    $playback.Ended = $false
                    if ($position.IsEnabled) { Update-PlaybackPosition 0 }
                }
                $largeVideo.Play()
                if ($position.IsEnabled) { $progressTimer.Start() }
                $toggle.Content = 'Pausar'
            }
        })
        $viewer.Add_Loaded({ $largeVideo.Source = [uri]$Photo.Path; $largeVideo.Play() })
    } else {
        $largePhoto.Visibility = 'Visible'
        $largePhoto.DataContext = $Photo
        $message.Text = 'Cargando foto…'
        $monitor = [System.Windows.Threading.DispatcherTimer]::new()
        $monitor.Interval = [timespan]::FromMilliseconds(150)
        $monitor.Add_Tick({
            if ([FotoArchivo.Thumbnail]::IsLoading($largePhoto)) { return }
            $monitor.Stop()
            $message.Text = if ($largePhoto.Source) { $Photo.Path } else { 'Windows no pudo mostrar esta foto.' }
        })
        $viewer.Add_Loaded({ $monitor.Start() })
        $viewer.Add_Closed({ $monitor.Stop() })
    }
    [void]$viewer.ShowDialog()
}

function Show-Duplicates([Windows.Window]$Owner) {
    if ($script:CatalogWorker) {
        [void][System.Windows.MessageBox]::Show($Owner, 'Espera a que termine la actualización del catálogo antes de buscar duplicados.')
        return
    }
    [xml]$markup = @"
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation" Title="Duplicados"
        Width="650" Height="660" MinWidth="420" MinHeight="300" WindowStartupLocation="CenterOwner" FontFamily="Segoe UI">
  <DockPanel Margin="16">
    <StackPanel DockPanel.Dock="Top">
      <TextBlock Name="ScanStatus" Text="Preparando la comparación de fotos y vídeos…" TextWrapping="Wrap" Margin="0,0,0,8"/>
      <DockPanel Margin="0,0,0,8">
        <TextBlock Name="ScanPercent" DockPanel.Dock="Right" Text="0 %" FontWeight="SemiBold" Foreground="#91B6FF" MinWidth="48" Margin="8,0,0,0"/>
        <ProgressBar Name="ScanProgress" Height="8" Maximum="100" VerticalAlignment="Center"/>
      </DockPanel>
      <TextBlock Name="ScanCounts" Foreground="#C4CAD3" TextWrapping="Wrap" Margin="0,0,0,10"/>
      <CheckBox Name="ShowCandidates" Content="Ver candidatos sin coincidencia confirmada" Visibility="Collapsed" Margin="0,0,0,10"/>
      <TextBlock Name="SelectionMode" Foreground="#91B6FF" TextWrapping="Wrap" Visibility="Collapsed" Margin="0,0,0,10"/>
    </StackPanel>
    <WrapPanel DockPanel.Dock="Bottom" Margin="0,12,0,0" HorizontalAlignment="Right">
      <Button Name="KeepOne" Content="Marcar copias y conservar una" IsEnabled="False" Padding="10,5" Margin="0,0,6,0"
              ToolTip="Deja sin marcar el archivo con la fecha de creación más antigua de cada grupo."/>
      <Button Name="SelectAll" Content="Seleccionar todas" ToolTip="Marca todos los archivos de cada grupo, incluida la última copia." IsEnabled="False" Padding="10,5" Margin="0,0,6,0"/>
      <Button Name="ClearSelection" Content="Quitar selección" IsEnabled="False" Padding="10,5" Margin="0,0,6,0"/>
      <Button Name="RecycleSelection" Content="Eliminar seleccionadas" IsEnabled="False" Padding="10,5" Margin="0,0,6,0"/>
      <Button Name="CloseScan" Content="Cancelar búsqueda" IsCancel="True" Padding="10,5"/>
    </WrapPanel>
    <ListBox Name="DuplicateResults" ScrollViewer.CanContentScroll="True"
             ScrollViewer.HorizontalScrollBarVisibility="Auto" ScrollViewer.VerticalScrollBarVisibility="Auto"
             VirtualizingPanel.IsVirtualizing="True" VirtualizingPanel.VirtualizationMode="Recycling">
      <ListBox.ItemContainerStyle>
        <Style TargetType="ListBoxItem">
          <Setter Property="Padding" Value="0"/>
          <Setter Property="HorizontalContentAlignment" Value="Stretch"/>
          <Setter Property="Template">
            <Setter.Value><ControlTemplate TargetType="ListBoxItem"><ContentPresenter/></ControlTemplate></Setter.Value>
          </Setter>
        </Style>
      </ListBox.ItemContainerStyle>
    </ListBox>
  </DockPanel>
</Window>
"@
    $dialog = [Windows.Markup.XamlReader]::Load([Xml.XmlNodeReader]::new($markup))
    $dialog.Owner = $Owner
    Set-FotoWindowTheme $dialog
    $results = $dialog.FindName('DuplicateResults')
    $results.ItemTemplateSelector = $window.Resources['TimelineTemplates']
    $scanStatus = $dialog.FindName('ScanStatus')
    $progress = $dialog.FindName('ScanProgress')
    $scanPercent = $dialog.FindName('ScanPercent')
    $scanCounts = $dialog.FindName('ScanCounts')
    $selectAll = $dialog.FindName('SelectAll')
    $keepOne = $dialog.FindName('KeepOne')
    $showCandidates = $dialog.FindName('ShowCandidates')
    $selectionMode = $dialog.FindName('SelectionMode')
    $clearSelection = $dialog.FindName('ClearSelection')
    $recycleSelection = $dialog.FindName('RecycleSelection')
    $closeScan = $dialog.FindName('CloseScan')
    $exactSelection = [Collections.Generic.Dictionary[string, FotoArchivo.Photo]]::new([StringComparer]::OrdinalIgnoreCase)
    $candidateSelection = [Collections.Generic.Dictionary[string, FotoArchivo.Photo]]::new([StringComparer]::OrdinalIgnoreCase)
    $scan = [FotoArchivo.DuplicateScan]::new($script:Photos)
    $state = @{ Groups = $null; KeepOne = $false; Selection = $exactSelection }

    function Update-DuplicateSelection {
        $showExact = $showCandidates.IsChecked -ne $true
        $selectionMode.Visibility = if ($state.KeepOne -and $showExact) { 'Visible' } else { 'Collapsed' }
        $selectionMode.Text = 'Conservar una copia por grupo. Revisa las marcas antes de eliminar.'
        $clearSelection.IsEnabled = $state.Selection.Count -gt 0
        $recycleSelection.IsEnabled = $state.Selection.Count -gt 0
        $recycleSelection.Content = if ($state.Selection.Count) { "Eliminar seleccionadas ($($state.Selection.Count))" } else { 'Eliminar seleccionadas' }
    }

    function Update-DuplicateResults {
        $candidateView = $showCandidates.IsChecked -eq $true
        $state.Selection = $exactSelection
        $groups = $state.Groups
        if ($candidateView) {
            $state.Selection = $candidateSelection
            $groups = $scan.UnconfirmedGroups
        }
        $results.ItemsSource = [FotoArchivo.DuplicateScan]::BuildRows($groups, 3, $candidateView)
        $selectAll.IsEnabled = -not $candidateView -and $state.Groups.Count -gt 0
        $keepOne.IsEnabled = $selectAll.IsEnabled
        $scanStatus.Text = if ($candidateView) {
            if ($groups.Count) { 'Marca los candidatos que quieras eliminar o pulsa su miniatura para abrirlos.' }
            else { 'No quedan candidatos para revisar.' }
        } elseif ($state.Groups.Count) {
            "$($state.Groups.Count) grupos de archivos idénticos. Pulsa una miniatura para verla en grande."
        } else { 'No hay grupos de duplicados exactos.' }
        if ($scan.SkippedFiles) { $scanStatus.Text += " Archivos cambiados o inaccesibles: $($scan.SkippedFiles)." }
        Update-DuplicateSelection
    }

    $results.AddHandler([Windows.Controls.Primitives.ButtonBase]::ClickEvent, [Windows.RoutedEventHandler]{
        param($sender, $eventArgs)
        $source = $eventArgs.OriginalSource
        $photo = $source.Tag
        if ($photo -isnot [FotoArchivo.Photo]) { return }
        if ($source -is [Windows.Controls.CheckBox]) {
            $photo.IsMarked = $source.IsChecked -eq $true
            if ($photo.IsMarked) { $state.Selection[$photo.Path] = $photo }
            else { [void]$state.Selection.Remove($photo.Path) }
            Update-DuplicateSelection
        } else { Show-LargeMedia $dialog $photo }
    })
    $showCandidates.Add_Click({ Update-DuplicateResults })
    $keepOne.Add_Click({
        $state.Selection.Clear()
        foreach ($group in $state.Groups) {
            for ($i = 0; $i -lt $group.Length; $i++) {
                $photo = $group[$i]
                $photo.IsMarked = $i -gt 0
                if ($photo.IsMarked) { $state.Selection[$photo.Path] = $photo }
            }
        }
        $state.KeepOne = $true
        Update-DuplicateSelection
    })
    $selectAll.Add_Click({
        $state.KeepOne = $false
        foreach ($group in $state.Groups) {
            foreach ($photo in $group) {
                $photo.IsMarked = $true
                $state.Selection[$photo.Path] = $photo
            }
        }
        Update-DuplicateSelection
    })
    $clearSelection.Add_Click({
        if ($showCandidates.IsChecked -ne $true) { $state.KeepOne = $false }
        foreach ($photo in $state.Selection.Values) { $photo.IsMarked = $false }
        $state.Selection.Clear()
        Update-DuplicateSelection
    })
    $recycleSelection.Add_Click({
        $options = @{ Marked = $true; Owner = $dialog; PassThru = $true }
        $candidateView = $showCandidates.IsChecked -eq $true
        $groups = $state.Groups
        if ($candidateView) {
            $groups = $scan.UnconfirmedGroups
            $options.UnconfirmedCandidates = $true
        } elseif ($state.KeepOne) { $options.PreserveGroups = $state.Groups }
        $recycled = @(Send-CatalogFilesToRecycle @($state.Selection.Values) @options)
        if (-not $recycled.Count) { return }
        foreach ($path in $recycled) {
            $state.Selection[$path].IsMarked = $false
            [void]$state.Selection.Remove($path)
        }
        [FotoArchivo.DuplicateScan]::RemoveRecycled($groups, [string[]]$recycled, $candidateView)
        $visiblePaths = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
        foreach ($group in $groups) {
            foreach ($photo in $group) { [void]$visiblePaths.Add($photo.Path) }
        }
        foreach ($path in @($state.Selection.Keys)) {
            if ($visiblePaths.Contains($path)) { continue }
            $state.Selection[$path].IsMarked = $false
            [void]$state.Selection.Remove($path)
        }
        if (-not $candidateView) { $state.KeepOne = $state.KeepOne -and ($state.Selection.Count -gt 0) }
        $summary = $status.Text
        Update-DuplicateResults
        $scanStatus.Text = "$summary $($scanStatus.Text)"
    })

    $timer = [System.Windows.Threading.DispatcherTimer]::new()
    $timer.Interval = [timespan]::FromMilliseconds(150)
    $timer.Add_Tick({
        if (-not $scan.Work.IsCompleted) {
            if ($scan.CandidateCount -and -not $scanCounts.Text) {
                $scanStatus.Text = 'Comparando el contenido de los archivos candidatos…'
                $scanCounts.Text = '{0:N0} archivos en el catálogo · {1:N0} candidatos con tamaño repetido' -f $scan.TotalFiles, $scan.CandidateCount
            }
            $percent = $scan.Percent
            $progress.Value = $percent
            $scanPercent.Text = "$percent %"
            return
        }
        $timer.Stop()
        $scanCounts.Text = '{0:N0} archivos en el catálogo · {1:N0} candidatos con tamaño repetido' -f $scan.TotalFiles, $scan.CandidateCount
        $closeScan.Content = 'Cerrar'
        try {
            $state.Groups = $scan.Work.GetAwaiter().GetResult()
            $progress.Value = 100
            $scanPercent.Text = '100 %'
            if ($scan.UnconfirmedGroups.Count) {
                $showCandidates.Visibility = 'Visible'
                $showCandidates.IsChecked = $state.Groups.Count -eq 0
            }
            Update-DuplicateResults
        } catch { $scanStatus.Text = "No se pudo completar la búsqueda. $($_.Exception.GetBaseException().Message)" }
    })
    $dialog.Add_Closed({ $timer.Stop(); if (-not $scan.Work.IsCompleted) { $scan.Cancel() } })
    $timer.Start()
    [void]$dialog.ShowDialog()
}

$openLarge.Add_Click({ Show-LargeMedia $window $preview.DataContext })
$timelineList.Add_PreviewMouseLeftButtonDown({
    param($sender, $eventArgs)
    if ($eventArgs.ClickCount -ne 2) { return }
    $element = $eventArgs.OriginalSource
    while ($element -is [Windows.Media.Visual] -and $element -ne $timelineList) {
        if ($element -is [Windows.Controls.Button] -and $element.Tag -is [FotoArchivo.Photo]) {
            $eventArgs.Handled = $true
            Show-LargeMedia $window $element.Tag
            return
        }
        $element = [Windows.Media.VisualTreeHelper]::GetParent($element)
    }
})
function Save-LocationCache {
    $path = $script:LocationCachePath
    [void][IO.Directory]::CreateDirectory((Split-Path -Parent $path))
    $temporary = $path + '.' + [guid]::NewGuid().ToString('N') + '.tmp'
    try {
        $json = $script:LocationCache | ConvertTo-Json -Depth 5
        [IO.File]::WriteAllText($temporary, $json, [Text.UTF8Encoding]::new($false))
        if ([IO.File]::Exists($path)) { [IO.File]::Replace($temporary, $path, [NullString]::Value) }
        else { [IO.File]::Move($temporary, $path) }
    } finally {
        if ([IO.File]::Exists($temporary)) { [IO.File]::Delete($temporary) }
    }
}

function Request-PhotoLocation([string]$Coordinates, [uri]$Endpoint) {
    $culture = [Globalization.CultureInfo]::InvariantCulture
    $lat, $lon = $Coordinates.Split(',')
    $lat = [double]::Parse($lat, $culture).ToString('F3', $culture)
    $lon = [double]::Parse($lon, $culture).ToString('F3', $culture)
    $request = [UriBuilder]::new($Endpoint)
    $request.Query = "lat=$lat&lon=$lon&format=jsonv2&addressdetails=1&zoom=18&accept-language=es"
    $gate = [Threading.Mutex]::new($false, 'Local\FotoArchivo.PlaceLookup')
    try {
        try { $entered = $gate.WaitOne(12000) }
        catch [Threading.AbandonedMutexException] { $entered = $true }
        if (-not $entered) { throw 'Hay otra consulta de lugar en curso.' }
        $elapsed = [Diagnostics.Stopwatch]::StartNew()
        try {
            $response = Invoke-RestMethod -Uri $request.Uri -UserAgent 'FotoFinish/0.1 (Windows desktop photo organizer)' -TimeoutSec 10 -ErrorAction Stop
        } finally {
            try {
                $remaining = 1100 - $elapsed.ElapsedMilliseconds
                if ($remaining -gt 0) { Start-Sleep -Milliseconds $remaining }
            } finally { $gate.ReleaseMutex() }
        }
    } finally { $gate.Dispose() }
    $address = $response.address
    $locality = @($address.city, $address.town, $address.village, $address.hamlet, $address.municipality,
        $address.locality, $address.isolated_dwelling, $address.suburb, $address.city_district, $address.district, $address.county, $address.state_district, $address.state) |
        Where-Object { $_ } | Select-Object -First 1
    $place = @($response.name, $address.neighbourhood, $address.road, $address.suburb) |
        Where-Object { $_ } | Select-Object -First 1
    if (-not $place -or $place -eq $locality) { $place = 'Lugar GPS' }
    if (-not $locality) { return }
    [pscustomobject]@{ Place = [string]$place; Locality = [string]$locality }
}

function Request-SelectedLocality([FotoArchivo.Photo]$Photo, [switch]$Retry) {
    if (-not $Photo -or -not $Photo.LocationKey -or ($Photo.PlaceName -and (-not $Retry -or -not $Photo.PlaceIsApproximate))) {
        $script:PlacePending = $null
        return
    }
    if ($Retry) { [void]$script:PlaceUnavailable.Remove($Photo.LocationKey) }
    if ($script:PlaceUnavailable.Contains($Photo.LocationKey)) { $script:PlacePending = $null; return }
    $script:PlacePending = $Photo.LocationKey
    $placeStatus.Text = 'Consultando localidad…'
    $placeStatus.Visibility = 'Visible'
    if ($script:PlaceWorker) { return }
    $placeDelay.Stop()
    $placeDelay.Start()
}

$placeDelay = [System.Windows.Threading.DispatcherTimer]::new()
$placeDelay.Interval = [TimeSpan]::FromMilliseconds(350)
$placeDelay.Add_Tick({
    $placeDelay.Stop()
    $selected = $preview.DataContext
    if (-not $selected -or $selected.LocationKey -ne $script:PlacePending -or ($selected.PlaceName -and -not $selected.PlaceIsApproximate) -or $script:PlaceWorker) { return }
    $script:PlaceRequestKey = $selected.LocationKey
    $script:PlacePending = $null
    $script:PlaceWorker = [PowerShell]::Create()
    [void]$script:PlaceWorker.AddScript((Get-Command Request-PhotoLocation -CommandType Function).Definition).
        AddArgument($selected.Location).AddArgument($script:GeocoderUrl)
    $script:PlaceTask = $script:PlaceWorker.BeginInvoke()
    $findPlace.IsEnabled = $false
    $placeTimer.Start()
})

$placeTimer = [System.Windows.Threading.DispatcherTimer]::new()
$placeTimer.Interval = [TimeSpan]::FromMilliseconds(100)
$placeTimer.Add_Tick({
    if (-not $script:PlaceTask.IsCompleted) { return }
    $placeTimer.Stop()
    $label = $null
    $message = 'No se encontró una localidad. Puedes abrir el punto en Google Maps.'
    $cacheWarning = $false
    try {
        $result = $script:PlaceWorker.EndInvoke($script:PlaceTask) | Select-Object -First 1
        if ($script:PlaceWorker.Streams.Error.Count) { throw $script:PlaceWorker.Streams.Error[0] }
        if ($result.Locality) { $label = [FotoArchivo.Photo]::PlaceLabel($result.Place, $result.Locality) }
        if ($label) {
            $script:LocationCache[$script:PlaceRequestKey] = $result
            $script:PlaceNames[$script:PlaceRequestKey] = $label
            try { Save-LocationCache } catch { $cacheWarning = $true; $message = 'Se encontró la ubicación, pero no se pudo guardar en el equipo.' }
            [FotoArchivo.Photo]::ApplyPlaces($script:Photos, $script:PlaceNames)
            Update-Timeline
        }
    } catch {
        $message = 'No se pudo consultar el lugar. Puedes reintentar o abrir el punto en Google Maps.'
    } finally {
        $script:PlaceWorker.Dispose()
        $script:PlaceWorker = $null
        $findPlace.IsEnabled = $true
    }
    if (-not $label) { [void]$script:PlaceUnavailable.Add($script:PlaceRequestKey) }
    $selected = $preview.DataContext
    if ($selected -and $selected.LocationKey -eq $script:PlaceRequestKey) {
        $script:PlacePending = $null
        if ($label) {
            $selected.PlaceName = $label
            $selected.PlaceIsApproximate = $false
            $placeStatus.Visibility = 'Collapsed'
            Update-PhotoLocationDetails $selected
        }
        if (-not $label -or $cacheWarning) { $placeStatus.Text = $message; $placeStatus.Visibility = 'Visible' }
    }
    if ($script:PlacePending) { $placeDelay.Start() }
})
$findPlace.Add_Click({ Request-SelectedLocality $preview.DataContext -Retry })
$openPlaceMap.Add_Click({
    $selected = $preview.DataContext
    if (-not $selected -or -not $selected.LocationKey) { return }
    $query = [uri]::EscapeDataString(($selected.Location -replace '\s', ''))
    try { Start-Process -FilePath "https://www.google.com/maps/search/?api=1&query=$query" -ErrorAction Stop }
    catch {
        $placeStatus.Text = 'No se pudo abrir Google Maps. Comprueba el navegador predeterminado.'
        $placeStatus.Visibility = 'Visible'
    }
})

function Get-PhotoMove($Photo, [System.Collections.Generic.HashSet[string]]$Reserved, [switch]$Automatic) {
    $datePart = $Photo.DateTaken.ToString('yyyy-MM-dd')
    $yearFolder = $Photo.DateTaken.ToString('yyyy')
    $monthFolder = $Photo.DateTaken.ToString('MM - MMMM', [Globalization.CultureInfo]::GetCultureInfo('es-ES'))
    $category = if ($Photo.IsVideo) { 'Videos' } else { 'Fotos' }
    $categoryPath = [IO.Path]::Combine($Photo.RootFolder, $yearFolder, $monthFolder, $category)
    $knownPlace = $Photo.LocationKey -and $script:LocationCache.ContainsKey($Photo.LocationKey)
    $approximatePlace = $Photo.PlaceIsApproximate -and $Photo.PlaceName
    if ($Automatic -and -not $knownPlace -and -not $approximatePlace) {
        $sourceFolder = [IO.Path]::GetDirectoryName($Photo.Path)
        if ([IO.Path]::GetDirectoryName($sourceFolder) -eq $categoryPath -and
            [IO.Path]::GetFileName($sourceFolder).StartsWith("$datePart - ", [StringComparison]::Ordinal)) { return }
    }
    $placeInfo = if ($knownPlace) { $script:LocationCache[$Photo.LocationKey] }
        elseif ($approximatePlace) { @{ Place = 'Ubicación GPS'; Locality = $Photo.PlaceName } }
        elseif ($Photo.LocationKey) { @{ Place = 'Ubicación GPS'; Locality = 'Localidad pendiente' } }
        else { @{ Place = 'Sin ubicación'; Locality = 'Sin localidad' } }
    $finalFolder = [regex]::Replace("$datePart - $($placeInfo.Place) - $($placeInfo.Locality)", '[<>:"/\\|?*\x00-\x1f]', '-').Trim().TrimEnd('.')
    $relativeFolder = [IO.Path]::Combine($yearFolder, $monthFolder, $category, $finalFolder)
    $destinationFolder = [IO.Path]::Combine($categoryPath, $finalFolder)
    $target = [IO.Path]::Combine($destinationFolder, $Photo.Name)
    if ($target -eq $Photo.Path) { return }
    $baseName = [IO.Path]::GetFileNameWithoutExtension($Photo.Name)
    $extension = [IO.Path]::GetExtension($Photo.Name)
    $suffix = 2
    while ([IO.File]::Exists($target) -or [IO.Directory]::Exists($target) -or $Reserved.Contains($target)) {
        $target = [IO.Path]::Combine($destinationFolder, "$baseName ($suffix)$extension")
        $suffix++
    }
    [void]$Reserved.Add($target)
    [pscustomobject]@{ Photo = $Photo; Folder = $relativeFolder; Source = $Photo.Path; Target = $target }
}

function Move-OrganizedPhoto($Move) {
    [void][IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($Move.Target))
    [IO.File]::Move($Move.Source, $Move.Target)
}

. (Join-Path $PSScriptRoot 'Organization.ps1')

function Stop-Catalog {
    $catalogTimer.Stop()
    $script:RefreshRequested = $null
    if ($script:CatalogWorker) {
        $script:CatalogWorker.Stop()
        $script:CatalogWorker.Dispose()
        $script:CatalogWorker = $null
    }
    Close-CatalogWriter
}

function Get-RenameAaeChanges([object[]]$Plan) {
    $extensions = @('.jpg','.jpeg','.png','.tif','.tiff','.bmp','.gif') +
        [FotoArchivo.PhotoMetadata]::WindowsImageExtensions + [FotoArchivo.Video]::SupportedExtensions
    foreach ($item in $Plan) {
        if ($item.Source -ceq $item.Target) { continue }
        $sidecar = [IO.Path]::ChangeExtension($item.Source, '.AAE')
        if (-not [IO.File]::Exists($sidecar)) { continue }
        $stem = [IO.Path]::GetFileNameWithoutExtension($item.Source)
        $folder = [IO.Path]::GetDirectoryName($item.Source)
        $originals = @(Get-ChildItem -LiteralPath $folder -File -Force -ErrorAction Stop |
            Where-Object { $_.BaseName -eq $stem -and $_.Extension -in $extensions })
        if ($originals.Count -eq 1) {
            [pscustomobject]@{ Source = $sidecar; Target = [IO.Path]::ChangeExtension($item.Target, '.AAE') }
        }
    }
}

function Invoke-PhotoRename([object[]]$Plan, $Queue, [IO.StreamWriter]$RecoveryWriter) {
    $mediaCount = @($Plan | Where-Object { $_.Source -cne $_.Target }).Count
    $sidecars = @(Get-RenameAaeChanges $Plan)
    $changes = @(foreach ($item in ($Plan + $sidecars)) {
        if ($item.Source -ceq $item.Target) { continue }
        [pscustomobject]@{
            Source = $item.Source
            Target = $item.Target
            Temporary = [IO.Path]::Combine([IO.Path]::GetDirectoryName($item.Source), [guid]::NewGuid().ToString('N') + '.fotoarchivo-tmp')
            Staged = $false
            Applied = $false
        }
    })
    $total = $changes.Count
    if ($RecoveryWriter -and $total) {
        $serializer = [System.Web.Script.Serialization.JavaScriptSerializer]::new()
        $serializer.MaxJsonLength = [int]::MaxValue
        $records = @(foreach ($change in $changes) {
            @{ Source = $change.Source; Target = $change.Target; Temporary = $change.Temporary }
        })
        $RecoveryWriter.WriteLine($serializer.Serialize($records))
        $RecoveryWriter.Flush()
    }
    $completed = 0
    $clock = [Diagnostics.Stopwatch]::StartNew()
    try {
        foreach ($change in $changes) {
            [IO.File]::Move($change.Source, $change.Temporary)
            $change.Staged = $true
            $completed++
            if ($null -ne $Queue -and ($clock.ElapsedMilliseconds -ge 180 -or $completed -eq $total)) {
                Publish-OrganizationProgress $Queue (10 + [Math]::Floor(30 * $completed / $total)) "Preparando $completed de $total archivos…"
                $clock.Restart()
            }
        }
        $completed = 0
        foreach ($change in $changes) {
            [IO.File]::Move($change.Temporary, $change.Target)
            $change.Applied = $true
            $completed++
            if ($null -ne $Queue -and ($clock.ElapsedMilliseconds -ge 180 -or $completed -eq $total)) {
                Publish-OrganizationProgress $Queue (40 + [Math]::Floor(50 * $completed / $total)) "Renombrando $completed de $total archivos…"
                $clock.Restart()
            }
        }
    } catch {
        $cause = $_.Exception.Message
        $unrestored = [System.Collections.Generic.List[string]]::new()
        foreach ($change in $changes) {
            if ($change.Applied) {
                try {
                    [IO.File]::Move($change.Target, $change.Temporary)
                    $change.Applied = $false
                } catch { $unrestored.Add($change.Target) }
            }
        }
        foreach ($change in $changes) {
            if ($change.Staged -and -not $change.Applied) {
                try { [IO.File]::Move($change.Temporary, $change.Source) }
                catch { $unrestored.Add($change.Temporary) }
            }
        }
        if ($unrestored.Count) {
            $paths = $unrestored -join [Environment]::NewLine
            throw "No se pudo completar el renombrado. Revisa estos archivos que no se pudieron devolver a su nombre anterior:`n$paths`n$cause"
        }
        throw "Se restauraron los nombres originales. $cause"
    }
    $mediaCount
}

$window.Add_ContentRendered({
    $script:TimelineScroll = [FotoArchivo.Timeline]::FindScrollViewer($timelineList)
    Update-Catalog
})
$window.Add_Closed({
    $searchTimer.Stop()
    $layoutTimer.Stop()
    $placeTimer.Stop()
    $placeDelay.Stop()
    if ($script:PlaceWorker) {
        $script:PlaceWorker.Stop()
        $script:PlaceWorker.Dispose()
    }
    Stop-Catalog
})

[void]$window.ShowDialog()
