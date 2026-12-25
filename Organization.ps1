function Publish-OrganizationProgress($Queue, [int]$Percent, [string]$Text, [switch]$Counting) {
    $Queue.Enqueue([pscustomobject]@{ Percent = $Percent; Text = $Text; Counting = [bool]$Counting })
}

function Get-MacMetadataMove([IO.FileInfo]$File, [string]$Root) {
    $archive = [IO.Path]::Combine($Root, [FotoArchivo.LibraryFolders]::MacMetadataFolder)
    $prefix = $archive + [IO.Path]::DirectorySeparatorChar
    if ($File.FullName.StartsWith($prefix, [StringComparison]::OrdinalIgnoreCase)) { return }
    $relative = $File.FullName.Substring($Root.Length).TrimStart([IO.Path]::DirectorySeparatorChar)
    $target = [IO.Path]::Combine($archive, $relative)
    $suffix = 2
    while ([IO.File]::Exists($target) -or [IO.Directory]::Exists($target)) {
        $target = [IO.Path]::Combine($archive, "$relative ($suffix)")
        $suffix++
    }
    $entry = [FotoArchivo.Photo]@{
        Name = $File.Name; Path = $File.FullName; Extension = $File.Extension; Size = $File.Length
        ModifiedTicks = $File.LastWriteTimeUtc.Ticks; DateTaken = $File.LastWriteTime
    }
    [pscustomobject]@{ Source = $File.FullName; Target = $target; Photo = $entry; MacMetadata = $true }
}

function Get-AaeMovePlan($Sidecars, $Photos, $MediaMoves, $Journal, [bool]$CompleteScan) {
    $sidecarsByName = @{}
    foreach ($file in $Sidecars) {
        $root = $Journal.FindRoot($file.FullName)
        if (-not $root) { continue }
        $key = [IO.Path]::Combine($root, [IO.Path]::GetFileNameWithoutExtension($file.Name))
        if (-not $sidecarsByName.ContainsKey($key)) { $sidecarsByName[$key] = [Collections.Generic.List[IO.FileInfo]]::new() }
        $sidecarsByName[$key].Add($file)
    }

    $photosByName = @{}
    foreach ($photo in $Photos) {
        $key = [IO.Path]::Combine($photo.RootFolder, [IO.Path]::GetFileNameWithoutExtension($photo.Name))
        if (-not $sidecarsByName.ContainsKey($key)) { continue }
        if (-not $photosByName.ContainsKey($key)) { $photosByName[$key] = [Collections.Generic.List[FotoArchivo.Photo]]::new() }
        $photosByName[$key].Add($photo)
    }

    foreach ($group in $sidecarsByName.GetEnumerator()) {
        $candidates = $photosByName[$group.Key]
        foreach ($file in $group.Value) {
            $root = $Journal.FindRoot($file.FullName)
            $archive = [IO.Path]::Combine($root, 'Ediciones AAE pendientes')
            $archivePrefix = $archive + [IO.Path]::DirectorySeparatorChar
            $archived = $file.FullName.StartsWith($archivePrefix, [StringComparison]::OrdinalIgnoreCase)
            $originalPath = if ($archived) { [IO.Path]::Combine($root, $file.FullName.Substring($archivePrefix.Length)) }
            else { $file.FullName }
            $originalFolder = [IO.Path]::GetDirectoryName($originalPath)
            $local = @($candidates | Where-Object { $_ -and [IO.Path]::GetDirectoryName($_.Path) -eq $originalFolder })
            $original = $null
            if ($local.Count -eq 1) { $original = $local[0] }
            elseif ($CompleteScan -and $local.Count -eq 0 -and $candidates.Count -eq 1 -and $group.Value.Count -eq 1) {
                $original = $candidates[0]
                $folderName = [IO.Path]::GetFileName($originalFolder)
                if ($folderName -match '^((?:19|20)[0-9]{2}(?:0[1-9]|1[0-2]))(?:\D|$)' -and
                    $original.DateTaken.ToString('yyyyMM') -ne $Matches[1] -and $original.MetadataDate.ToString('yyyyMM') -ne $Matches[1]) { $original = $null }
            }

            $expected = $null
            if ($original) {
                $expected = $MediaMoves[$original.Path]
                if (-not $expected) { $expected = $original.Path }
                $target = [IO.Path]::ChangeExtension($expected, $file.Extension)
            } else {
                if ($archived -or -not $CompleteScan) { continue }
                $relative = $file.FullName.Substring($root.Length).TrimStart([IO.Path]::DirectorySeparatorChar)
                $target = [IO.Path]::Combine($archive, $relative)
            }
            if ($target -eq $file.FullName) { continue }
            $entry = [FotoArchivo.Photo]@{
                Name = $file.Name; Path = $file.FullName; Extension = '.AAE'; Size = $file.Length
                ModifiedTicks = $file.LastWriteTimeUtc.Ticks; DateTaken = [FotoArchivo.PhotoMetadata]::ReadAaeDate($file)
            }
            [pscustomobject]@{
                Source = $file.FullName; Target = $target; Photo = $entry
                Sidecar = $true; Original = $original; ExpectedOriginal = $expected
            }
        }
    }
}

function Move-AaeFile($Move) {
    Assert-CatalogFileCurrent $Move.Photo
    if ($Move.Original) {
        if ($Move.Original.Path -ne $Move.ExpectedOriginal) { throw 'El original aún no se ha movido a su destino.' }
        Assert-CatalogFileCurrent $Move.Original
    }
    Move-OrganizedPhoto $Move
}

function Get-OrganizationReview($Scope, $Roots, [bool]$MainOnly, $Extensions, $Locations, $Places, $CachePath, $Queue, $Cancellation, $OfflinePlacesPath) {
    $script:LocationCache = $Locations
    $offlinePlaces = $null
    try { $offlinePlaces = [FotoArchivo.OfflineLocalities]::new($OfflinePlacesPath) }
    catch { $Queue.Enqueue('No se pudo cargar el índice local de localidades.') }
    $journal = [FotoArchivo.CatalogJournal]::new($Roots)
    $cache = Open-CatalogWriter $CachePath $Queue
    try {
        try { $journal.Read($CachePath) } catch { $cache.Failed = $true }
        $files = [System.Collections.Generic.List[IO.FileInfo]]::new()
        $sidecars = [System.Collections.Generic.List[IO.FileInfo]]::new()
        $macMoves = [System.Collections.Generic.List[object]]::new()
        $review = @{
            Photos = [System.Collections.Generic.List[FotoArchivo.Photo]]::new()
            Moves = [System.Collections.Generic.List[object]]::new()
            Already = 0; ReadErrors = 0; PlanErrors = 0; Blocked = 0; IncompleteFolders = 0
            AvailableFolders = 0; OtherFiles = 0; CacheFailed = $false; Scope = $Scope; Roots = $Roots
        }
        $clock = [Diagnostics.Stopwatch]::StartNew()
        Publish-OrganizationProgress $Queue 0 'Buscando archivos…' -Counting
        foreach ($folder in $Scope) {
            if (-not (Test-Path -LiteralPath $folder -PathType Container)) {
                $review.IncompleteFolders++
                continue
            }
            $review.AvailableFolders++
            $scanErrors = [Collections.Generic.List[string]]::new()
            [FotoArchivo.LibraryFolders]::Scan($folder, $Roots, $scanErrors) | ForEach-Object {
                if ($Cancellation.IsCancellationRequested) { throw [OperationCanceledException]::new() }
                if ($journal.FindRoot($_.FullName) -eq $folder) {
                    if ([FotoArchivo.LibraryFolders]::IsMacMetadata($_)) {
                        $metadata = Get-MacMetadataMove $_ $folder
                        if ($metadata) { $macMoves.Add($metadata) }
                    }
                    elseif ($_.Extension -eq '.aae') { $sidecars.Add($_) }
                    elseif ($_.Extension -in $Extensions) { $files.Add($_) }
                    else { $review.OtherFiles++ }
                }
                if ($clock.ElapsedMilliseconds -ge 180) {
                    Publish-OrganizationProgress $Queue 0 "Buscando archivos… $($files.Count) encontrados" -Counting
                    $clock.Restart()
                }
            }
            if ($scanErrors.Count) { $review.IncompleteFolders++ }
        }

        $reserved = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
        $checked = 0
        $total = $files.Count
        Publish-OrganizationProgress $Queue 0 "Analizando 0 de $total archivos…"
        foreach ($file in $files) {
            if ($Cancellation.IsCancellationRequested) { return }
            $checked++
            $cached = $null
            [void]$journal.Photos.TryGetValue($file.FullName, [ref]$cached)
            try {
                $photo = Get-CatalogPhoto $file $cached
                $photo.RootFolder = $journal.FindRoot($file.FullName)
                if ($photo.LocationKey -and $Places.ContainsKey($photo.LocationKey)) { $photo.PlaceName = $Places[$photo.LocationKey] }
                elseif ($offlinePlaces) { $offlinePlaces.Apply($photo) }
                if (-not [object]::ReferenceEquals($photo, $cached)) {
                    Write-CatalogEntry $cache $photo $photo.Path $null
                }
                $review.Photos.Add($photo)
                try {
                    $move = Get-PhotoMove $photo $reserved
                    if (-not $move) { $review.Already++ }
                    elseif ($MainOnly -and $journal.FindRoot($move.Target) -ne $photo.RootFolder) { $review.Blocked++ }
                    else { $review.Moves.Add($move) }
                } catch { $review.PlanErrors++ }
            } catch { $review.ReadErrors++ }
            if ($clock.ElapsedMilliseconds -ge 180 -or $checked -eq $total) {
                Publish-OrganizationProgress $Queue ([Math]::Floor(99 * $checked / $total)) "Analizando $checked de $total archivos…"
                $clock.Restart()
            }
        }
        if (-not $Cancellation.IsCancellationRequested) {
            $mediaMoves = @{}
            foreach ($move in $review.Moves) { $mediaMoves[$move.Source] = $move.Target }
            foreach ($move in (Get-AaeMovePlan $sidecars $review.Photos $mediaMoves $journal ($review.IncompleteFolders -eq 0 -and $review.ReadErrors -eq 0))) {
                $review.Moves.Add($move)
            }
        }
        $review.Moves.AddRange($macMoves)
        $review.CacheFailed = $cache.Failed
        [pscustomobject]$review
    } finally {
        if ($cache.Writer) { $cache.Writer.Dispose() }
    }
}

function Complete-Organization($Review, [bool]$Apply, $CachePath, $Queue, $Cancellation) {
    $result = @{
        PhotosMoved = 0; VideosMoved = 0; SidecarsMoved = 0; SidecarsArchived = 0; MacMetadataMoved = 0; MoveErrors = 0; Checked = 0; EmptyFoldersRemoved = 0; Executed = $Apply
        FirstError = ''; CacheFailed = $Review.CacheFailed; Cancelled = $false; Suggestions = $null
    }
    if ($Apply) {
        $cache = Open-CatalogWriter $CachePath $Queue
        try {
            $total = $Review.Moves.Count
            $clock = [Diagnostics.Stopwatch]::StartNew()
            Publish-OrganizationProgress $Queue 0 "Organizando 0 de $total archivos…"
            foreach ($move in $Review.Moves) {
                if ($Cancellation.IsCancellationRequested) { $result.Cancelled = $true; break }
                $result.Checked++
                try {
                    if ($move.MacMetadata) {
                        Assert-CatalogFileCurrent $move.Photo
                        Move-OrganizedPhoto $move
                        $result.MacMetadataMoved++
                    } elseif ($move.Sidecar) {
                        Move-AaeFile $move
                        if ($move.Original) { $result.SidecarsMoved++ } else { $result.SidecarsArchived++ }
                    } else {
                        Assert-CatalogFileCurrent $move.Photo
                        Move-OrganizedPhoto $move
                        Write-CatalogEntry $cache $move.Photo $move.Target $move.Source
                        $move.Photo.Path = $move.Target
                        $move.Photo.Name = [IO.Path]::GetFileName($move.Target)
                        if ($move.Photo.IsVideo) { $result.VideosMoved++ } else { $result.PhotosMoved++ }
                    }
                } catch {
                    $result.MoveErrors++
                    if (-not $result.FirstError) { $result.FirstError = "$($move.Photo.Name) — $($_.Exception.Message)" }
                }
                if ($clock.ElapsedMilliseconds -ge 180 -or $result.Checked -eq $total) {
                    Publish-OrganizationProgress $Queue ([Math]::Floor(90 * $result.Checked / $total)) "Organizando $($result.Checked) de $total archivos…"
                    $clock.Restart()
                }
            }
            $result.CacheFailed = $result.CacheFailed -or $cache.Failed
        } finally {
            if ($cache.Writer) { $cache.Writer.Dispose() }
        }
        if (-not $Cancellation.IsCancellationRequested) {
            Publish-OrganizationProgress $Queue 92 'Quitando carpetas vacías…'
            $result.EmptyFoldersRemoved = [FotoArchivo.LibraryFolders]::RemoveEmpty($Review.Scope, $Review.Roots, $Cancellation)
        }
        $result.Cancelled = $Cancellation.IsCancellationRequested
    }
    Publish-OrganizationProgress $Queue 95 'Preparando sugerencias de nombres…'
    $result.Suggestions = [FotoArchivo.OrganizationNames]::Build($Review.Photos)
    [pscustomobject]$result
}

function Start-OrganizationJob([string]$Command, [object[]]$Arguments) {
    $worker = [PowerShell]::Create()
    try {
        foreach ($name in @('Convert-ExifText', 'Read-PhotoMetadata', 'Get-CatalogPhoto', 'Open-CatalogWriter',
            'Write-CatalogRecord', 'Write-CatalogEntry', 'Get-PhotoMove', 'Move-OrganizedPhoto', 'Assert-CatalogFileCurrent',
            'Publish-OrganizationProgress', 'Get-MacMetadataMove', 'Get-AaeMovePlan', 'Move-AaeFile', 'Get-RenameAaeChanges', 'Invoke-PhotoRename')) {
            $definition = (Get-Command $name -CommandType Function).Definition
            [void]$worker.AddScript("function $name { $definition }")
        }
        [void]$worker.AddScript((Get-Command $Command -CommandType Function).Definition)
        foreach ($argument in $Arguments) { [void]$worker.AddArgument($argument) }
        @{ Worker = $worker; Task = $worker.BeginInvoke() }
    } catch {
        $worker.Dispose()
        throw
    }
}

function Apply-OrganizationNames($Changes, [string]$CachePath, $Queue, [IO.StreamWriter]$RecoveryWriter) {
    $count = 0
    $failed = 0
    $firstError = ''
    $clock = [Diagnostics.Stopwatch]::StartNew()
    $cache = Open-CatalogWriter $CachePath $Queue
    try {
        foreach ($change in $Changes) {
            try {
                Assert-CatalogFileCurrent $change.Photo
                if ([IO.Directory]::Exists($change.Target) -or [IO.File]::Exists($change.Target)) {
                    throw "El nombre «$($change.ProposedName)» está ocupado. Vuelve a generar la vista previa."
                }
                $null = Invoke-PhotoRename @($change) $null $RecoveryWriter
                Write-CatalogEntry $cache $change.Photo $change.Target $change.Source
                $change.Status = 'Renombrado'
                $count++
            } catch {
                $change.Status = $_.Exception.Message
                if (-not $firstError) { $firstError = "$($change.CurrentName) — $($change.Status)" }
                $failed++
            }
            $checked = $count + $failed
            if ($clock.ElapsedMilliseconds -ge 180 -or $checked -eq $Changes.Count) {
                Publish-OrganizationProgress $Queue ([Math]::Floor(99 * $checked / $Changes.Count)) "Comprobados $checked de $($Changes.Count) archivos…"
                $clock.Restart()
            }
        }
        [pscustomobject]@{ Count = $count; Failed = $failed; FirstError = $firstError; CacheFailed = $cache.Failed }
    } finally {
        if ($cache.Writer) { $cache.Writer.Dispose() }
    }
}

function Show-OrganizationSummary($Owner, [string]$Scope, $Review, $Result) {
    [xml]$layout = @'
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation" Title="Resumen de organización"
        Width="920" Height="600" MinWidth="650" MinHeight="460" WindowStartupLocation="CenterOwner" FontFamily="Segoe UI">
  <DockPanel Margin="20">
    <StackPanel DockPanel.Dock="Bottom" Margin="0,10,0,0">
      <ProgressBar Name="RenameProgress" Maximum="100" Height="8" Foreground="#91B6FF" Visibility="Collapsed"/>
      <TextBlock Name="RenameResult" TextWrapping="Wrap" Foreground="#C4CAD3" Margin="0,4,0,0"/>
      <StackPanel Orientation="Horizontal" HorizontalAlignment="Right" Margin="0,8,0,0">
        <Button Name="CloseSummary" Content="Cerrar" IsCancel="True" IsDefault="True" Padding="16,6"/>
        <Button Name="ExecuteSuggestedNames" Content="Ejecutar renombrado" Background="#2457D6" Foreground="White" Padding="16,6" Margin="8,0,0,0"/>
      </StackPanel>
    </StackPanel>
    <StackPanel DockPanel.Dock="Top">
      <TextBlock Name="SummaryTitle" FontSize="21" FontWeight="SemiBold"/>
      <TextBlock Name="SummaryScope" Foreground="#C4CAD3" TextWrapping="Wrap" Margin="0,4,0,0"/>
      <TextBlock Name="SummaryCounts" TextWrapping="Wrap" Margin="0,8,0,0"/>
      <TextBlock Name="SummaryIssues" Foreground="#F5BA7F" TextWrapping="Wrap" Margin="0,6,0,0"/>
      <TextBlock Text="Nombres sugeridos para fotos y vídeos" FontSize="16" FontWeight="SemiBold" Margin="0,12,0,0"/>
      <TextBlock Name="SummaryNames" Foreground="#C4CAD3" TextWrapping="Wrap" Margin="0,4,0,10"/>
    </StackPanel>
    <DataGrid Name="Suggestions" AutoGenerateColumns="False" CanUserAddRows="False" IsReadOnly="True">
      <DataGrid.Columns>
        <DataGridTextColumn Header="Nombre actual" Binding="{Binding CurrentName}" Width="1.1*"/>
        <DataGridTextColumn Header="Sugerencia" Binding="{Binding ProposedName}" Width="1.5*"/>
        <DataGridTextColumn Header="Fecha de clasificación" Binding="{Binding Photo.DateTaken, StringFormat=dd/MM/yyyy}" Width="115"/>
        <DataGridTextColumn Header="Origen de fecha" Binding="{Binding Photo.DateSource}" Width="1.2*"/>
        <DataGridTextColumn Header="Carpeta" Binding="{Binding Folder}" Width="1.1*"/>
        <DataGridTextColumn Header="Estado" Binding="{Binding Status}" Width="1.3*"/>
      </DataGrid.Columns>
    </DataGrid>
  </DockPanel>
</Window>
'@
    $dialog = [Windows.Markup.XamlReader]::Load([System.Xml.XmlNodeReader]::new($layout))
    Set-FotoWindowTheme $dialog
    $dialog.Owner = $Owner
    $dialog.FindName('SummaryTitle').Text = if ($Result.Cancelled) { 'Organización detenida' }
    elseif ($Result.Executed) { 'Organización finalizada' } else { 'Análisis finalizado' }
    $dialog.FindName('SummaryScope').Text = $Scope
    $pending = $Review.Moves.Count - $Result.Checked + $Review.Blocked + $Review.PlanErrors
    $dialog.FindName('SummaryCounts').Text = "Analizados: $($Review.Photos.Count) archivos · Ya organizados: $($Review.Already)`nFotos movidas: $($Result.PhotosMoved) · Vídeos movidos: $($Result.VideosMoved) · AAE junto al original: $($Result.SidecarsMoved) · AAE archivados para revisión: $($Result.SidecarsArchived) · Pendientes: $pending · Fallos al mover: $($Result.MoveErrors)"
    if ($Result.Executed) { $dialog.FindName('SummaryCounts').Text += "`nMetadatos de macOS archivados: $($Result.MacMetadataMoved) · Carpetas vacías eliminadas: $($Result.EmptyFoldersRemoved)" }
    $issues = [System.Collections.Generic.List[string]]::new()
    if ($Review.IncompleteFolders) { $issues.Add("Carpetas sin comprobar por completo: $($Review.IncompleteFolders).") }
    if ($Review.ReadErrors) { $issues.Add("Archivos que no se pudieron leer: $($Review.ReadErrors).") }
    if ($Review.PlanErrors) { $issues.Add("Archivos cuyo destino no se pudo calcular: $($Review.PlanErrors).") }
    if ($Review.Blocked) { $issues.Add("$($Review.Blocked) archivos se quedaron donde estaban porque su destino pertenece a una carpeta adicional.") }
    if ($Review.OtherFiles) { $issues.Add("Otros archivos conservados en sus carpetas: $($Review.OtherFiles).") }
    if ($Result.FirstError) { $issues.Add("Primer fallo: $($Result.FirstError)") }
    if ($Result.CacheFailed) { $issues.Add('Parte del catálogo no se pudo guardar.') }
    $dialog.FindName('SummaryIssues').Text = $issues -join ' '
    $names = $Result.Suggestions
    $dialog.FindName('SummaryNames').Text = if ($names.Changes.Count) {
        "$($names.Changes.Count) archivos cambiarán de nombre. Los nombres usan la fecha verificada y un número correlativo por día y carpeta."
    } elseif ($names.Rows.Count) {
        'Todos los archivos analizados ya tienen el nombre propuesto.'
    } else {
        'No se encontraron fotos ni vídeos para renombrar.'
    }
    $suggestions = $dialog.FindName('Suggestions')
    $suggestions.ItemsSource = $names.Rows
    $closeSummary = $dialog.FindName('CloseSummary')
    $executeNames = $dialog.FindName('ExecuteSuggestedNames')
    $executeNames.IsEnabled = $names.Changes.Count -gt 0
    $renameProgress = $dialog.FindName('RenameProgress')
    $renameResult = $dialog.FindName('RenameResult')
    $queue = [System.Collections.Concurrent.ConcurrentQueue[object]]::new()
    $renameState = @{ Job = $null; Result = $null }
    $timer = [System.Windows.Threading.DispatcherTimer]::new()
    $timer.Interval = [TimeSpan]::FromMilliseconds(100)
    $timer.Add_Tick({
        $notice = $null
        while ($queue.TryDequeue([ref]$notice)) {
            if ($notice -is [string]) { continue }
            $renameProgress.Value = $notice.Percent
            $renameResult.Text = "$($notice.Percent) % · $($notice.Text)"
        }
        if (-not $renameState.Job.Task.IsCompleted) { return }
        $timer.Stop()
        try {
            $renameState.Result = $renameState.Job.Worker.EndInvoke($renameState.Job.Task) | Select-Object -First 1
            if (-not $renameState.Result) { throw 'El renombrado no devolvió un resultado.' }
            $renameProgress.Value = 100
            $renameResult.Text = "100 % · Archivos renombrados: $($renameState.Result.Count)."
            if ($renameState.Result.CacheFailed) { $renameResult.Text += ' Parte del catálogo no se pudo guardar.' }
            $suggestions.Items.Refresh()
            if ($renameState.Result.Failed) {
                $renameResult.Text += " Pendientes: $($renameState.Result.Failed). $($renameState.Result.FirstError)"
            }
        } catch {
            $renameResult.Text = $_.Exception.Message
            $executeNames.IsEnabled = $true
        } finally {
            $renameState.Job.Worker.Dispose()
            $renameState.Job = $null
            $closeSummary.IsEnabled = $true
        }
    })
    $executeNames.Add_Click({
        $answer = [System.Windows.MessageBox]::Show($dialog, "Se cambiarán los nombres de $($names.Changes.Count) fotos y vídeos según la vista previa. ¿Continuar?",
            'Confirmar renombrado', 'YesNo', 'Warning', 'No')
        if ($answer -ne 'Yes') { return }
        $executeNames.IsEnabled = $closeSummary.IsEnabled = $false
        $renameProgress.Value = 0
        $renameProgress.Visibility = 'Visible'
        $renameResult.Text = '0 % · Preparando renombrado…'
        try {
            Show-PhotoDetails $null
            $renameState.Job = Start-OrganizationJob 'Apply-OrganizationNames' @($names.Changes, $script:CatalogCachePath, $queue)
            $timer.Start()
        } catch {
            $renameResult.Text = $_.Exception.Message
            $executeNames.IsEnabled = $closeSummary.IsEnabled = $true
        }
    })
    $dialog.Add_Closing({ param($sender, $eventArgs) if ($renameState.Job) { $eventArgs.Cancel = $true } })
    $closeSummary.Add_Click({ $dialog.DialogResult = $true })
    [void]$dialog.ShowDialog()
    if (-not $Result.CacheFailed -and -not $renameState.Result.CacheFailed) { Update-Catalog }
}

function Show-OrganizationPreview($Owner, [switch]$MainOnly) {
    if ($script:CatalogWorker) {
        [void][System.Windows.MessageBox]::Show($Owner, 'Espera a que termine la actualización del catálogo.')
        return
    }
    [xml]$layout = @'
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation" Title="Revisar organización"
        Width="940" Height="560" MinWidth="650" MinHeight="430" WindowStartupLocation="CenterOwner" FontFamily="Segoe UI">
  <DockPanel Margin="20">
    <StackPanel DockPanel.Dock="Bottom" Orientation="Horizontal" HorizontalAlignment="Right" Margin="0,12,0,0">
      <Button Name="Back" Content="Volver" Padding="12,6"/>
      <Button Name="NamesOnly" Content="Solo ver nombres sugeridos" Padding="12,6" Margin="8,0,0,0" IsEnabled="False"/>
      <Button Name="Apply" Content="Ejecutar organización" Padding="12,6" Margin="8,0,0,0" Background="#2457D6" Foreground="White" IsEnabled="False"/>
    </StackPanel>
    <StackPanel DockPanel.Dock="Top">
      <TextBlock Name="Scope" FontSize="20" FontWeight="SemiBold" TextWrapping="Wrap"/>
      <TextBlock Text="Revisa los destinos antes de mover los archivos. Al organizar, se quitan las carpetas que queden vacías. También puedes consultar solo los nombres sugeridos." Foreground="#C4CAD3" TextWrapping="Wrap" Margin="0,6,0,10"/>
      <ProgressBar Name="Progress" Height="8" Maximum="100" Foreground="#91B6FF" AutomationProperties.Name="Progreso de organización"/>
      <TextBlock Name="ProgressText" Foreground="#C4CAD3" Margin="0,4,0,10"/>
    </StackPanel>
    <DataGrid Name="Destinations" AutoGenerateColumns="False" CanUserAddRows="False" IsReadOnly="True">
      <DataGrid.Columns>
        <DataGridTextColumn Header="Archivo" Binding="{Binding Photo.Name}" Width="165"/>
        <DataGridTextColumn Header="Fecha de clasificación" Binding="{Binding Photo.DateTaken, StringFormat=dd/MM/yyyy}" Width="115"/>
        <DataGridTextColumn Header="Ruta actual" Binding="{Binding Source}" Width="*"/>
        <DataGridTextColumn Header="Ruta propuesta" Binding="{Binding Target}" Width="1.25*"/>
      </DataGrid.Columns>
    </DataGrid>
  </DockPanel>
</Window>
'@
    $dialog = [Windows.Markup.XamlReader]::Load([System.Xml.XmlNodeReader]::new($layout))
    Set-FotoWindowTheme $dialog
    $dialog.Owner = $Owner
    $folders = [string[]](@($script:CurrentRoot) + $script:AdditionalFolders | Select-Object -Unique)
    $scope = if ($MainOnly) { [string[]]@($script:CurrentRoot) } else { $folders }
    $scopeLabel = if ($MainOnly) { $script:CurrentRoot } else { 'Carpeta principal y carpetas adicionales' }
    $dialog.FindName('Scope').Text = $scopeLabel
    $progress = $dialog.FindName('Progress')
    $progressText = $dialog.FindName('ProgressText')
    $destinations = $dialog.FindName('Destinations')
    $apply = $dialog.FindName('Apply')
    $namesOnly = $dialog.FindName('NamesOnly')
    $back = $dialog.FindName('Back')
    $state = @{ Job = $null; Review = $null; Result = $null; Stage = 'Review'; CloseRequested = $false; Started = $false }
    $queue = [System.Collections.Concurrent.ConcurrentQueue[object]]::new()
    $timer = [System.Windows.Threading.DispatcherTimer]::new()
    $timer.Interval = [TimeSpan]::FromMilliseconds(100)

    $timer.Add_Tick({
        $notice = $null
        while ($queue.TryDequeue([ref]$notice)) {
            if ($notice -is [string]) { continue }
            $progress.IsIndeterminate = $notice.Counting
            $progress.Value = $notice.Percent
            $progressText.Text = "$($notice.Percent) % · $($notice.Text)"
        }
        if (-not $state.Job.Task.IsCompleted) { return }
        $timer.Stop()
        $output = $null
        $problem = $null
        try {
            $output = $state.Job.Worker.EndInvoke($state.Job.Task) | Select-Object -First 1
        } catch { $problem = $_.Exception.Message }
        finally {
            $state.Job.Worker.Dispose()
            $state.Job = $null
            $state.Cancellation.Dispose()
        }
        if ($state.CloseRequested) { $dialog.Close(); return }
        $progress.IsIndeterminate = $false
        if ($problem -or -not $output) {
            $progressText.Text = 'No se pudo completar la operación.'
            $back.Content = 'Cerrar'
            [void][System.Windows.MessageBox]::Show($dialog, $problem, 'Organización interrumpida')
            return
        }
        $progress.Value = 100
        if ($state.Stage -eq 'Review') {
            $state.Review = $output
            $destinations.ItemsSource = $output.Moves
            $apply.IsEnabled = $output.AvailableFolders -gt 0
            $namesOnly.IsEnabled = $output.Photos.Count -gt 0
            $progressText.Text = if (-not $output.AvailableFolders) {
                'No se pudo acceder a las carpetas seleccionadas. Comprueba sus rutas en Configuración.'
            } else {
                "100 % · $($output.Photos.Count) archivos analizados · $($output.Moves.Count) por mover"
            }
            $back.Content = 'Volver'
        } else {
            $state.Result = $output
            $dialog.DialogResult = $true
        }
    })

    $startResult = {
        param([bool]$MoveFiles)
        $state.Stage = 'Result'
        $state.Cancellation = [Threading.CancellationTokenSource]::new()
        $apply.IsEnabled = $namesOnly.IsEnabled = $false
        $back.Content = 'Detener'
        $progress.Value = 0
        $progressText.Text = '0 % · Preparando operación…'
        try {
            $state.Job = Start-OrganizationJob 'Complete-Organization' @($state.Review, $MoveFiles, $script:CatalogCachePath, $queue, $state.Cancellation.Token)
            $timer.Start()
        } catch {
            $state.Cancellation.Dispose()
            $state.Stage = 'Review'
            $back.Content = 'Volver'
            $apply.IsEnabled = $state.Review.AvailableFolders -gt 0
            $namesOnly.IsEnabled = $state.Review.Photos.Count -gt 0
            $progressText.Text = "No se pudo iniciar la operación. $($_.Exception.Message)"
        }
    }
    $apply.Add_Click({
        $question = if ($state.Review.Moves.Count) {
            "Se moverán $($state.Review.Moves.Count) archivos a las rutas de la vista previa y se quitarán las carpetas que queden vacías. Los metadatos de macOS aparecen con su destino de archivo en la lista. ¿Continuar?"
        } else { 'Se quitarán las carpetas vacías dentro del ámbito elegido. ¿Continuar?' }
        $answer = [System.Windows.MessageBox]::Show($dialog, $question,
            'Confirmar organización', 'YesNo', 'Warning', 'No')
        if ($answer -eq 'Yes') {
            Show-PhotoDetails $null
            & $startResult $true
        }
    })
    $namesOnly.Add_Click({ & $startResult $false })
    $back.Add_Click({ $dialog.Close() })
    $dialog.Add_Closing({
        param($sender, $eventArgs)
        if (-not $state.Job) { return }
        $eventArgs.Cancel = $true
        if ($state.Stage -eq 'Review') { $state.CloseRequested = $true }
        $state.Cancellation.Cancel()
        $back.IsEnabled = $false
    })
    $dialog.Add_ContentRendered({
        if ($state.Started) { return }
        $state.Started = $true
        $state.Cancellation = [Threading.CancellationTokenSource]::new()
        $back.Content = 'Cancelar análisis'
        $progressText.Text = '0 % · Preparando análisis…'
        try {
            $state.Job = Start-OrganizationJob 'Get-OrganizationReview' @($scope, $folders, [bool]$MainOnly, $script:MediaExtensions,
                $script:LocationCache.Clone(), [System.Collections.Generic.Dictionary[string, string]]::new($script:PlaceNames),
                $script:CatalogCachePath, $queue, $state.Cancellation.Token, (Join-Path $PSScriptRoot 'assets/geonames-localities.tsv.gz'))
            $timer.Start()
        } catch {
            $state.Cancellation.Dispose()
            $back.Content = 'Cerrar'
            $progressText.Text = "No se pudo iniciar el análisis. $($_.Exception.Message)"
        }
    })
    [void]$dialog.ShowDialog()
    if ($state.Result) {
        Show-OrganizationSummary $Owner $scopeLabel $state.Review $state.Result
    }
}
