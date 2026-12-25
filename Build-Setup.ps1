$ErrorActionPreference = 'Stop'

$sourceDirectory = $PSScriptRoot
$buildDirectory = Join-Path $sourceDirectory 'dist\setup'
$payloadDirectory = Join-Path $buildDirectory 'payload'
$outputDirectory = Join-Path (Split-Path -Parent $sourceDirectory) 'outputs'
$stagedInstaller = Join-Path $buildDirectory 'Ikona-Setup.exe'
$outputPath = Join-Path $outputDirectory 'Ikona-Setup.exe'
$payloadZip = Join-Path $buildDirectory 'FotoArchivo-Payload.zip'
$sedPath = Join-Path $buildDirectory 'FotoArchivo-Setup.sed'
$iexpressPath = Join-Path $env:WINDIR 'SysWOW64\iexpress.exe'
if (-not (Test-Path -LiteralPath $iexpressPath -PathType Leaf)) {
    $iexpressPath = Join-Path $env:WINDIR 'System32\iexpress.exe'
}

if (-not (Test-Path -LiteralPath $iexpressPath)) { throw 'No se encontró IExpress, necesario para crear el paquete de instalación.' }
if (Test-Path -LiteralPath $payloadDirectory) {
    $resolvedPayload = [System.IO.Path]::GetFullPath($payloadDirectory).TrimEnd('\')
    $allowedBuildDirectory = [System.IO.Path]::GetFullPath($buildDirectory).TrimEnd('\') + '\'
    if (-not $resolvedPayload.StartsWith($allowedBuildDirectory, [StringComparison]::OrdinalIgnoreCase)) { throw 'Se canceló porque la carpeta de carga no está dentro de la carpeta de compilación.' }
    Remove-Item -LiteralPath $resolvedPayload -Recurse -Force
}
New-Item -ItemType Directory -Path $payloadDirectory -Force | Out-Null
New-Item -ItemType Directory -Path $buildDirectory -Force | Out-Null
New-Item -ItemType Directory -Path $outputDirectory -Force | Out-Null
if (Test-Path -LiteralPath $stagedInstaller) {
    $resolvedStagedInstaller = [System.IO.Path]::GetFullPath($stagedInstaller)
    $resolvedBuildRoot = [System.IO.Path]::GetFullPath($buildDirectory).TrimEnd('\') + '\'
    if (-not $resolvedStagedInstaller.StartsWith($resolvedBuildRoot, [StringComparison]::OrdinalIgnoreCase)) { throw 'Se canceló porque el instalador temporal no está dentro de la carpeta de compilación.' }
    Remove-Item -LiteralPath $resolvedStagedInstaller -Force
}

foreach ($file in @('FotoArchivo.ps1', 'Catalog.cs', 'FileActions.cs', 'Gallery.cs', 'Gallery.xaml', 'Organization.ps1', 'PhotoMetadata.cs', 'Video.cs', 'OfflineLocalities.cs', 'README.md', 'Desinstalar FotoArchivo.ps1')) {
    Copy-Item -LiteralPath (Join-Path $sourceDirectory $file) -Destination $payloadDirectory -Force
}
$payloadAssets = Join-Path $payloadDirectory 'assets'
New-Item -ItemType Directory -Path $payloadAssets -Force | Out-Null
foreach ($file in @('Ikona.png', 'Ikona.ico', 'geonames-localities.tsv.gz')) {
    Copy-Item -LiteralPath (Join-Path $sourceDirectory "assets\$file") -Destination $payloadAssets -Force
}
Compress-Archive -Path (Join-Path $payloadDirectory '*') -DestinationPath $payloadZip -Force
Copy-Item -LiteralPath (Join-Path $sourceDirectory 'Instalar FotoArchivo.ps1') -Destination $buildDirectory -Force

$sed = @"
[Version]
Class=IEXPRESS
SEDVersion=3
[Options]
PackagePurpose=InstallApp
ShowInstallProgramWindow=1
HideExtractAnimation=1
UseLongFileName=1
InsideCompressed=1
CAB_FixedSize=0
CAB_ResvCodeSigning=0
RebootMode=N
InstallPrompt=
DisplayLicense=
FinishMessage=
TargetName=Ikona-Setup.exe
FriendlyName=Ikona
AppLaunched=powershell.exe -NoProfile -STA -ExecutionPolicy Bypass -File "Instalar FotoArchivo.ps1"
PostInstallCmd=<None>
AdminQuietInstCmd=
UserQuietInstCmd=
SourceFiles=SourceFiles
[Strings]
FILE0="Instalar FotoArchivo.ps1"
FILE1="FotoArchivo-Payload.zip"
[SourceFiles]
SourceFiles0=.\
[SourceFiles0]
%FILE0%=
%FILE1%=
"@
Set-Content -LiteralPath $sedPath -Value $sed -Encoding ASCII

# IExpress no admite espacios en la ruta del SED cuando se ejecuta en modo desatendido.
$iexpress = Start-Process -FilePath $iexpressPath -WorkingDirectory $buildDirectory -ArgumentList '/N /Q FotoArchivo-Setup.sed' -WindowStyle Hidden -PassThru
if (-not $iexpress.WaitForExit(30000)) { throw 'IExpress no terminó de empaquetar el instalador en 30 segundos.' }
if ($iexpress.ExitCode -ne 0 -or -not (Test-Path -LiteralPath $stagedInstaller)) { throw 'IExpress terminó sin crear el instalador.' }
$extractor = Join-Path $env:WINDIR 'System32\wextract.exe'
if ((Test-Path -LiteralPath $extractor) -and (Get-Item -LiteralPath $stagedInstaller).Length -le (Get-Item -LiteralPath $extractor).Length) { throw 'El instalador generado está incompleto.' }
$resolvedOutputPath = [System.IO.Path]::GetFullPath($outputPath)
$allowedOutputDirectory = [System.IO.Path]::GetFullPath($outputDirectory).TrimEnd('\') + '\'
if (-not $resolvedOutputPath.StartsWith($allowedOutputDirectory, [StringComparison]::OrdinalIgnoreCase)) { throw 'Se canceló porque la ruta final del instalador no está dentro de outputs.' }
Move-Item -LiteralPath $stagedInstaller -Destination $resolvedOutputPath -Force
Write-Output "Instalador creado: $outputPath"
