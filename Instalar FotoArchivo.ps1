$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName System.Windows.Forms

$sourceDirectory = $PSScriptRoot
$temporaryPayload = ''
$payloadArchive = Join-Path $PSScriptRoot 'FotoArchivo-Payload.zip'
$installDirectory = Join-Path $env:LOCALAPPDATA 'Programs\FotoArchivo'
$startMenu = Join-Path $env:APPDATA 'Microsoft\Windows\Start Menu\Programs'
$desktop = [Environment]::GetFolderPath('Desktop')
$startMenuDirectory = Join-Path $startMenu 'Ikóna'
$desktopShortcut = Join-Path $desktop 'Ikóna.lnk'
$startShortcut = Join-Path $startMenuDirectory 'Ikóna.lnk'
$entryPoint = Join-Path $installDirectory 'FotoArchivo.ps1'
$powershellExe = Join-Path $env:WINDIR 'System32\WindowsPowerShell\v1.0\powershell.exe'
$programFiles = @('FotoArchivo.ps1', 'Catalog.cs', 'FileActions.cs', 'Gallery.cs', 'Gallery.xaml', 'Organization.ps1', 'PhotoMetadata.cs',
    'Video.cs', 'OfflineLocalities.cs', 'README.md', 'Desinstalar FotoArchivo.ps1')
$assetFiles = @('assets\Ikona.ico', 'assets\Ikona.png', 'assets\geonames-localities.tsv.gz')

try {
    if ($PSVersionTable.PSVersion -lt [version]'5.1') { throw 'Ikóna requiere Windows PowerShell 5.1.' }
    $framework = Get-ItemProperty -LiteralPath 'HKLM:\SOFTWARE\Microsoft\NET Framework Setup\NDP\v4\Full' -ErrorAction SilentlyContinue
    if (-not $framework -or $framework.Release -lt 528040) { throw 'Instala .NET Framework 4.8 o posterior antes de instalar Ikóna.' }
    if (Test-Path -LiteralPath $payloadArchive -PathType Leaf) {
        $temporaryPayload = Join-Path $env:TEMP ('FotoArchivoInstaller-' + [guid]::NewGuid().ToString('N'))
        Expand-Archive -LiteralPath $payloadArchive -DestinationPath $temporaryPayload
        $sourceDirectory = $temporaryPayload
    }

    foreach ($relativePath in ($programFiles + $assetFiles)) {
        $file = Get-Item -LiteralPath (Join-Path $sourceDirectory $relativePath) -ErrorAction SilentlyContinue
        if (-not $file -or $file.PSIsContainer -or $file.Length -eq 0) {
            throw "Falta un archivo válido en el paquete: $relativePath."
        }
    }

    foreach ($directory in @((Split-Path -Parent $installDirectory), $installDirectory, (Join-Path $installDirectory 'assets'))) {
        $existing = Get-Item -LiteralPath $directory -Force -ErrorAction SilentlyContinue
        if ($existing -and (-not $existing.PSIsContainer -or ($existing.Attributes -band [IO.FileAttributes]::ReparsePoint))) {
            throw "La ruta de instalación no es una carpeta local válida: $directory."
        }
    }
    New-Item -ItemType Directory -Path (Join-Path $installDirectory 'assets') -Force | Out-Null
    New-Item -ItemType Directory -Path $startMenuDirectory -Force | Out-Null
    foreach ($relativePath in ($programFiles + $assetFiles)) {
        Copy-Item -LiteralPath (Join-Path $sourceDirectory $relativePath) -Destination (Join-Path $installDirectory $relativePath) -Force
    }

    $shell = New-Object -ComObject WScript.Shell
    foreach ($pair in @(
        @{ Old = Join-Path $desktop 'FotoFinish.lnk'; New = $desktopShortcut }
        @{ Old = Join-Path $startMenu 'FotoFinish\FotoFinish.lnk'; New = $startShortcut }
        @{ Old = Join-Path $desktop 'FotoArchivo.lnk'; New = $desktopShortcut }
        @{ Old = Join-Path $startMenu 'FotoArchivo\FotoArchivo.lnk'; New = $startShortcut }
    )) {
        if ((Test-Path -LiteralPath $pair.Old -PathType Leaf) -and -not (Test-Path -LiteralPath $pair.New)) {
            $legacy = $shell.CreateShortcut($pair.Old)
            if ($legacy.Arguments.IndexOf('"' + $entryPoint + '"', [StringComparison]::OrdinalIgnoreCase) -ge 0) {
                Move-Item -LiteralPath $pair.Old -Destination $pair.New
            }
        }
    }
    foreach ($shortcutPath in @($desktopShortcut, $startShortcut)) {
        $shortcut = $shell.CreateShortcut($shortcutPath)
        $shortcut.TargetPath = $powershellExe
        $shortcut.Arguments = '-NoProfile -STA -ExecutionPolicy Bypass -WindowStyle Hidden -File "' + $entryPoint + '"'
        $shortcut.WorkingDirectory = $installDirectory
        $shortcut.IconLocation = (Join-Path $installDirectory 'assets\Ikona.ico') + ',0'
        $shortcut.Description = 'Organiza y consulta tu biblioteca fotográfica'
        $shortcut.Save()
    }

    $uninstallKey = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Uninstall\FotoArchivo'
    New-Item -Path $uninstallKey -Force | Out-Null
    New-ItemProperty -Path $uninstallKey -Name DisplayName -Value 'Ikóna' -PropertyType String -Force | Out-Null
    New-ItemProperty -Path $uninstallKey -Name DisplayVersion -Value '0.1.1' -PropertyType String -Force | Out-Null
    New-ItemProperty -Path $uninstallKey -Name Publisher -Value 'Ikóna' -PropertyType String -Force | Out-Null
    New-ItemProperty -Path $uninstallKey -Name InstallLocation -Value $installDirectory -PropertyType String -Force | Out-Null
    New-ItemProperty -Path $uninstallKey -Name DisplayIcon -Value ((Join-Path $installDirectory 'assets\Ikona.ico') + ',0') -PropertyType String -Force | Out-Null
    $uninstallCommand = '"' + $powershellExe + '" -NoProfile -STA -ExecutionPolicy Bypass -File "' + (Join-Path $installDirectory 'Desinstalar FotoArchivo.ps1') + '"'
    New-ItemProperty -Path $uninstallKey -Name UninstallString -Value $uninstallCommand -PropertyType String -Force | Out-Null

    [System.Windows.Forms.MessageBox]::Show("Ikóna se instaló para este usuario.`n`nEncontrarás el acceso directo en el escritorio y en el menú Inicio.", 'Instalación completada', 'OK', 'Information') | Out-Null
} catch {
    [System.Windows.Forms.MessageBox]::Show("No se pudo completar la instalación:`n$($_.Exception.Message)", 'Instalador de Ikóna', 'OK', 'Error') | Out-Null
    exit 1
} finally {
    if ($temporaryPayload -and (Test-Path -LiteralPath $temporaryPayload -PathType Container)) {
        $item = Get-Item -LiteralPath $temporaryPayload -Force -ErrorAction SilentlyContinue
        $tempRoot = [IO.Path]::GetFullPath($env:TEMP).TrimEnd('\')
        if ($item -and $item.Parent.FullName.TrimEnd('\') -eq $tempRoot -and
            $item.Name -match '^FotoArchivoInstaller-[0-9a-f]{32}$' -and
            -not ($item.Attributes -band [IO.FileAttributes]::ReparsePoint)) {
            Remove-Item -LiteralPath $item.FullName -Recurse -Force -ErrorAction SilentlyContinue
        }
    }
}
