# Ikóna

Aplicación de escritorio para Windows para catalogar, organizar y renombrar fotos y vídeos en carpetas locales.

La versión para navegador y móvil está en [`web/`](web/README.md). El resto de esta página trata de la aplicación de Windows.

## Apertura e identidad

En el primer inicio, Ikóna propone la carpeta **Imágenes** de tu cuenta de Windows. En **Configuración** puedes cambiarla y añadir o quitar carpetas adicionales. Al guardar un cambio de carpetas, Ikóna actualiza automáticamente la biblioteca de fotos y vídeos.

## Iniciar

Abre `Abrir FotoFinish.cmd` con doble clic. Pensado para Windows 10 y 11 de escritorio con Windows PowerShell 5.1 y .NET Framework 4.8. La vista previa y la reproducción dependen de los códecs de Windows. En las ediciones N puede ser necesario instalar el Media Feature Pack de Microsoft.

## Edición portátil

Extrae todo el contenido de `Ikona-Portable.zip` en una carpeta con permisos de escritura y abre `Abrir Ikona.cmd`. La carpeta `Datos` guarda la configuración, el catálogo y las localidades de esta copia. Para llevarla a otro equipo, copia la carpeta completa. Cada equipo debe tener acceso a las carpetas de fotos y vídeos configuradas.

## Instalación

Ejecuta `..\outputs\Ikona-Setup.exe` para instalarlo solo para tu usuario. Crea accesos directos en el escritorio y el menú Inicio sin permisos de administrador. También puedes ejecutar `Instalar FotoFinish.cmd` desde la carpeta del proyecto.

La instalación se puede quitar desde **Configuración > Aplicaciones** o con `Desinstalar FotoArchivo.ps1`. La desinstalación conserva tus fotos y la configuración personal.

Para volver a construir el instalador en Windows, ejecuta `Build-Setup.ps1`; usa IExpress, incluido en Windows.

## Funciones actuales

- Mostrar el catálogo guardado al abrirse. **Actualizar biblioteca**, en la barra superior, revisa las carpetas configuradas y sus subcarpetas. La biblioteca guardada sigue disponible durante la revisión. El indicador va del 0 al 100 % y al terminar se abre un resumen de fotos, vídeos y errores.
- Guardar los metadatos de cada archivo conforme se lee, incluso si se cierra la aplicación antes de terminar. La primera actualización llena el catálogo. Las siguientes reutilizan los metadatos de los archivos que siguen iguales.
- Catalogar fotos JPEG, PNG, TIFF, BMP, GIF, HEIC, HEIF, DNG, WebP, AVIF, JPEG XL y formatos RAW como CR2, CR3, NEF y ARW. También reconoce vídeos MP4, MOV, M4V, AVI, WMV, MKV, WebM, 3GP, MPG, MPEG, MTS, M2TS, 3G2, VOB, MXF y FLV, entre otros. La vista previa y la reproducción dependen del códec disponible en Windows.
- En el visor ampliado, usa la rueda para acercar y arrastra el contenido ampliado para explorar el encuadre. En los vídeos, la barra muestra el tiempo transcurrido y la duración total. Haz clic o arrastra para cambiar la posición.
- Cronología por mes y año, con las fotos más recientes al principio. Desplázate con la rueda o selecciona **Mes y año** para saltar a otra fecha. La rueda sobre el selector recorre los meses con fotos.
- Iconos **Fotos** y **Vídeos** y vistas **Detalle** y **Galería** para ambos. Selecciona un vídeo y pulsa **Reproducir** para verlo. FotoArchivo lee la orientación registrada en MP4, MOV, M4V y 3GP. La miniatura y la reproducción dependen de los códecs de Windows.
- Arrastra el separador entre la cronología y los detalles para ajustar el ancho de los dos paneles. Usa **Ocultar detalles** para ampliar la galería y **Mostrar detalles** para recuperar el panel.
- Al seleccionar un archivo, **Abrir carpeta** lo marca en el Explorador de Windows y **Eliminar** lo envía a la Papelera tras confirmar. **Girar 90°** guarda el giro en Ikóna. Si activas **Guardar los giros manuales en los JPEG originales** en Configuración, la acción escribe la orientación en el JPEG sin recomprimirlo. Los visores compatibles con EXIF muestran ese giro. Ikóna respeta automáticamente la orientación EXIF de JPEG al mostrarlos. Algunos JPEG con EXIF sin campo de orientación editable, otros formatos y los vídeos quedan fuera del giro en el original.
- Marca varias casillas en **Detalle** o **Iconos grandes**. Usa **Girar marcadas 90°** para girar todas las fotos o todos los vídeos marcados en Ikóna o **Eliminar marcados** para enviar los archivos a la Papelera. Las marcas se conservan al cambiar de vista o al buscar dentro del mismo tipo de archivo. El contador indica si hay archivos marcados fuera de la vista actual.
- La vista **Detalle** ajusta las columnas **Nombre**, **Fecha**, **Formato** y **Tamaño** al contenido. Fotos y vídeos muestran también **Ubicación**. La cámara y el lugar están en el panel de detalles. Si una fila supera el ancho de la galería, puedes desplazarte horizontalmente.
- Búsqueda por nombre, ruta, cámara o lugar guardado. Las miniaturas se cargan en segundo plano a medida que quedan visibles y se reutilizan desde una memoria de tamaño limitado.
- Los vídeos MP4 y MOV pueden incluir coordenadas GPS en los metadatos. Ikóna completa estos datos en segundo plano al abrir un catálogo creado antes de la lectura de GPS en vídeos. **Actualizar fotos y vídeos** también vuelve a revisar los archivos que han cambiado.
- Al abrir o actualizar la biblioteca, Ikóna muestra la localidad aproximada más cercana para los archivos con GPS, hasta 15 km. Usa un índice local de nombres de [GeoNames](https://www.geonames.org/) ([CC BY 4.0](https://creativecommons.org/licenses/by/4.0/)), derivado de `cities500.zip`. Las consultas guardadas prevalecen sobre la estimación. Usa **Consultar localidad** para buscar un lugar más preciso. Los archivos sin una ubicación guardada muestran la columna en blanco. El desplegable **Ubicación** filtra Fotos y Vídeos por localidad. La consulta envía únicamente las coordenadas redondeadas. Si falla, pulsa **Consultar localidad** para reintentar o **Abrir en Google Maps** para ver el punto exacto en el navegador. El servicio público admite consultas puntuales y un máximo de una por segundo. Puedes cambiar el servicio de búsqueda inversa compatible con Nominatim mediante `FOTOARCHIVO_GEOCODER_URL`. [Política de uso de Nominatim](https://operations.osmfoundation.org/policies/nominatim/).
- **Buscar duplicados**, en la barra superior, compara fotos y vídeos en segundo plano. La búsqueda muestra el porcentaje y el número de candidatos del catálogo. Solo compara archivos con un tamaño repetido. En los archivos candidatos de 1 MiB o más, compara primero el inicio y el final. Las coincidencias se confirman con una huella SHA-256 de todo el contenido. Pulsa una miniatura para verla en grande. Puedes marcar copias por separado, usar **Marcar copias y conservar una** para dejar sin marcar la más antigua de cada grupo según su fecha de creación, o usar **Seleccionar todas** para marcar también la última copia. El envío a la Papelera requiere confirmación.
- Vista previa de la organización y organización automática opcional desde el engranaje de **Configuración**.
- Usa **Ver en grande** o haz doble clic en una fila o miniatura para abrir el visor de fotos y vídeos.

## Organizar carpetas

- En **Configuración**, **Revisar carpeta principal** analiza esa carpeta y muestra las rutas antes de mover los originales. Las carpetas adicionales quedan fuera de esa prueba, aunque estén dentro de la principal. Usa **Revisar toda la biblioteca** para incluirlas.
- La vista previa muestra el progreso del análisis. Pulsa **Ejecutar organización** y confirma para mover los archivos. **Solo ver nombres sugeridos** abre el resumen sin moverlos. Desde ese resumen, **Ejecutar renombrado** aplica los nombres de la tabla tras confirmar.
- La estructura es `Año\MM - mes\Fotos\AAAA-MM-DD - Lugar - Localidad` para fotos y `Año\MM - mes\Videos\AAAA-MM-DD - Lugar - Localidad` para vídeos. En ambos casos se usa la fecha válida más antigua entre los metadatos que se pueden leer y las fechas de creación y modificación de Windows. La fecha de creación ficticia del 01/01/1980 se descarta. Cada archivo se queda dentro de su carpeta de origen configurada. Si dos carpetas se solapan, se usa la más específica.
- Si dos archivos coinciden en nombre y destino, FotoArchivo añade un sufijo como `(2)`. Conserva la extensión.
- **Organizar automáticamente al actualizar la biblioteca** está desactivado inicialmente. Al guardar la opción, **Actualizar fotos y vídeos** también organiza los archivos en segundo plano. Al terminar, el estado indica cuántos se movieron y cuántos errores hubo.
- La organización usa los lugares guardados o, si no hay una consulta previa, la localidad aproximada del índice local. Si hay coordenadas y no se encuentra una localidad, usa **Ubicación GPS - Localidad pendiente**. Si faltan coordenadas, usa **Sin ubicación - Sin localidad**.
- Ikóna usa los códecs de Windows para leer la fecha de captura, el GPS y la imagen cuando el formato lo permite. Si falla la vista previa de la foto, intenta obtener la miniatura del Explorador.
- Los archivos AAE guardan ajustes de Apple. Ikóna conserva su contenido y los mueve o renombra junto al original cuando encuentra una coincidencia. Para recuperar un AAE separado, comprueba los nombres en su raíz de biblioteca y el mes de captura cuando la carpeta anterior lo indica. Los AAE sin una coincidencia fiable se conservan en `Ediciones AAE pendientes` dentro de esa raíz, con su estructura de carpetas anterior.
- Al ejecutar la organización, Ikóna quita las carpetas que queden vacías dentro del ámbito elegido. Conserva las carpetas raíz de Configuración y las carpetas con contenido. La revisión también incluye los archivos ocultos. Los metadatos de macOS identificados por su cabecera se archivan en `Metadatos de macOS`, conservando su ruta anterior dentro de esa carpeta. El resumen muestra cuántas carpetas se retiraron.
- El resumen distingue los archivos movidos, los que ya estaban organizados y los pendientes. Los nombres sugeridos para fotos y vídeos se generan solo a partir de la fecha y de un número correlativo por día y carpeta. Por ejemplo, `2025-01-21 001.jpg` o `2025-01-21 001.mp4`. La tabla permite revisar los nombres antes de aplicarlos.

## Límites de este prototipo

- Al actualizar, FotoArchivo reutiliza los metadatos guardados si la ruta, el tamaño y las fechas de creación y modificación coinciden. Lee los archivos nuevos, modificados o pendientes y retira del catálogo los que ya no están en las carpetas comprobadas. Los metadatos y los nombres de lugares guardados permanecen en el equipo.
- La cronología usa la misma fecha que la organización.
- La comparación detecta duplicados exactos, no imágenes parecidas con distinta compresión o resolución.
- DNG es el formato RAW que admite esta versión.
- Las localidades consultadas se almacenan localmente por coordenadas agrupadas aproximadamente cada 100 m. La respuesta puede ser aproximada.

La atribución cartográfica es © [OpenStreetMap contributors](https://www.openstreetmap.org/copyright). El servicio público Nominatim tiene límites de uso; FotoArchivo limita sus consultas a menos de una por segundo y reutiliza su caché. Consulta también su [política de uso](https://operations.osmfoundation.org/policies/nominatim/).

## Siguientes mejoras

Persistir el catálogo en SQLite, agregar miniaturas y carga progresiva, e incluir más campos EXIF.
