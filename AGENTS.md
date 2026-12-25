# Ikóna

## Proyecto

Ikóna es un proyecto personal para catalogar y organizar fotos y vídeos locales en Windows. Trabaja sobre la aplicación existente en PowerShell 5.1, C# y WPF. Usa `Abrir Ikona.cmd` para el modo portátil.

- Explica en español qué cambia y, si interviene Git, qué hace cada paso con un ejemplo del proyecto.
- Aplica los cambios de Fotos también a Vídeos. Usa la misma regla en ambas vistas cuando corresponda y comprueba las dos.
- Prueba los cambios de organización, renombrado, giro o borrado con archivos de muestra en una carpeta temporal. Conserva la vista previa y las confirmaciones de las operaciones que modifican originales.
- Usa las pruebas existentes de `tests` cuando el cambio afecte a fechas o persistencia del catálogo.

## Git y continuidad

- Antes de cada commit, revisa los archivos preparados. El repositorio incluye código, recursos de la aplicación y pruebas. Mantén fuera los datos de la biblioteca, las fotos y vídeos personales, las rutas privadas, las credenciales y los paquetes generados.
- Acuerda con Juan el repositorio de destino y su visibilidad antes de la primera subida. Pide su permiso antes de publicar el código o una versión descargable.
- Al cerrar una sesión, resume qué cambió, qué se comprobó y qué queda pendiente. Si hay una tarea pendiente, anota el siguiente paso en el hilo del proyecto o en su incidencia si Juan ya usa GitHub para llevar el seguimiento.
