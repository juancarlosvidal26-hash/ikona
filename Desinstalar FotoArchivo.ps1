Add-Type -AssemblyName System.Windows.Forms
$installDirectory = Join-Path $env:LOCALAPPDATA 'Programs\FotoArchivo'
$startMenuDirectory = Join-Path $env:APPDATA 'Microsoft\Windows\Start Menu\Programs\Ikóna'
$desktopShortcut = Join-Path ([Environment]::GetFolderPath('Desktop')) 'Ikóna.lnk'
$uninstallKey = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Uninstall\FotoArchivo'

$answer = [System.Windows.Forms.MessageBox]::Show("Se quitará Ikóna y sus accesos directos. Se conservarán tus fotos y la configuración guardada. ¿Continuar?", 'Desinstalar Ikóna', 'YesNo', 'Warning')
if ($answer -ne [System.Windows.Forms.DialogResult]::Yes) { exit 0 }

try {
    $expectedRoot = [IO.Path]::GetFullPath((Join-Path $env:LOCALAPPDATA 'Programs')).TrimEnd('\')
    $programs = Get-Item -LiteralPath $expectedRoot -Force -ErrorAction SilentlyContinue
    $installed = Get-Item -LiteralPath $installDirectory -Force -ErrorAction SilentlyContinue
    if (($programs -and ($programs.Attributes -band [IO.FileAttributes]::ReparsePoint)) -or
        ($installed -and (-not $installed.PSIsContainer -or $installed.Parent.FullName -ne $expectedRoot -or
            ($installed.Attributes -band [IO.FileAttributes]::ReparsePoint)))) {
        throw 'La ruta de instalación no coincide con la carpeta local esperada.'
    }
    if ($installed) { Remove-Item -LiteralPath $installed.FullName -Recurse -Force -ErrorAction Stop }

    foreach ($shortcut in @($desktopShortcut, (Join-Path $startMenuDirectory 'Ikóna.lnk'))) {
        if (Test-Path -LiteralPath $shortcut -PathType Leaf) {
            Remove-Item -LiteralPath $shortcut -Force -ErrorAction Stop
        }
    }
    if ((Test-Path -LiteralPath $startMenuDirectory) -and -not (Get-ChildItem -LiteralPath $startMenuDirectory -Force | Select-Object -First 1)) {
        Remove-Item -LiteralPath $startMenuDirectory -Force -ErrorAction Stop
    }
    if (Test-Path -LiteralPath $uninstallKey) {
        Remove-Item -LiteralPath $uninstallKey -Force -ErrorAction Stop
    }
} catch {
    [System.Windows.Forms.MessageBox]::Show("No se pudo completar la desinstalación:`n$($_.Exception.Message)", 'Desinstalar Ikóna', 'OK', 'Error') | Out-Null
    exit 1
}
[System.Windows.Forms.MessageBox]::Show('Ikóna se ha desinstalado. Tus fotos y tu configuración siguen en su ubicación.', 'Desinstalación completada', 'OK', 'Information') | Out-Null
