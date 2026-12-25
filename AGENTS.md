# Ikóna

Instrucciones para cualquier asistente (Claude, Codex u otro) que trabaje en este proyecto.

## Con quién trabajas

Juan está aprendiendo y esta es su primera aplicación. No hay prisa: avanza paso a paso.

- Responde siempre en español, con frases cortas y palabras corrientes. Escribe también en español los textos de la aplicación y la documentación.
- Haz tú el trabajo técnico: código, pruebas y configuración. Pide a Juan solo decisiones, opiniones de diseño y los pasos que requieren su cuenta.
- Empieza por el resultado. Enseña una idea nueva cada vez, con un ejemplo de Ikóna, y explica las palabras técnicas al usarlas.
- Recomienda una opción y di por qué en una frase. Haz una sola pregunta cada vez.
- Cuando tenga que hacer algo, indica dónde pulsar y qué debería ver después.
- Si algo falla, explica qué pasó y arréglalo, sin dar por hecho que Juan sabe por qué.

## Las dos aplicaciones

| Parte | Dónde | Para qué |
| --- | --- | --- |
| Ikóna para Windows | raíz del repositorio (PowerShell 5.1, C#, WPF) | Ordena, renombra y busca duplicados en las carpetas del PC. Se abre con `Abrir Ikona.cmd`. |
| Ikóna web | `web/` (React, TypeScript, Vite) | Ver y organizar fotos y vídeos en el navegador y en el móvil. |

Son independientes: no comparten biblioteca. Conserva la de Windows; las funciones nuevas van en la web salvo que Juan pida otra cosa.

- Aplica los cambios de Fotos también a Vídeos y comprueba las dos vistas.
- En Windows, prueba la organización, el renombrado, el giro y el borrado con archivos de muestra en una carpeta temporal. Conserva la vista previa y las confirmaciones de las operaciones que modifican originales. Usa las pruebas de `tests` si el cambio afecta a fechas o al catálogo.

## Privacidad: regla principal

El código es público; las fotos y los vídeos no. Los archivos de cada persona, sea Juan u otro usuario, no salen de su dispositivo.

- La web guarda la biblioteca en el navegador (IndexedDB, en `web/src/db.ts`). No tiene servidor, cuentas ni estadísticas.
- `web/vercel.json` impide que la página envíe datos a otros sitios. No relajes esa regla ni añadas nube, analíticas o servicios externos sin explicárselo a Juan y tener su permiso.
- Vercel usa el plan gratuito y solo entrega la página. No guardes allí fotos ni vídeos (tampoco en Vercel Blob): ocupan espacio en el dispositivo de cada persona, no en la cuenta de Juan.
- Prueba con imágenes inventadas. No abras, copies ni uses sus fotos personales como ejemplo, tampoco en capturas de pantalla.
- `.gitignore` y `.githooks/pre-commit` impiden guardar fotos, vídeos y claves en Git. Si el aviso salta, retira el archivo; no lo saltes con `--no-verify`. En una copia nueva del proyecto, actívalo con `git config core.hooksPath .githooks`.
- Las fotos pueden llevar dentro el lugar donde se hicieron. Antes de añadir una función para compartir, quita esa ubicación de la copia que se comparte.
- La biblioteca web no es una copia de seguridad: el navegador puede borrarla. No sugieras a Juan que elimine sus originales.

## Trabajar en la web

Desde `web/`, con Node.js 22 o superior y pnpm:

- `pnpm install`: descarga las piezas que necesita.
- `pnpm dev`: abre la aplicación para trabajar en ella.
- `pnpm test` y `pnpm build`: comprueban que funciona. Ejecuta los dos antes de cada commit.
- `pnpm preview`: abre la versión final con la misma protección que en internet.

Comprueba en el navegador cada cambio visible, en tamaño de ordenador y de móvil (375 px). Mantén los colores de Ikóna definidos en `web/src/styles.css`. Si cambias lo que guarda `db.ts`, sube la versión de la base de datos y conserva las bibliotecas que ya existen.

## Git y publicación

- Explica qué hace cada paso la primera vez: un *commit* es una foto del código en un momento dado; un *push* la sube a GitHub.
- Antes de cada commit, revisa los archivos preparados. Deja fuera los datos de la biblioteca, las rutas privadas, las credenciales y los paquetes generados.
- Repositorio: `juancarlosvidal26-hash/ikona`. Es público: todo lo que se sube lo puede ver cualquiera, también los mensajes y las versiones antiguas. No escribas datos personales en ningún archivo. Si Juan dice «guarda y sube», eso es su permiso para ese cambio: comprueba, haz el *commit* y el *push*, y dile en una frase qué se subió. Sin esa petición, pregunta antes.
- Cada *push* a `main` publica la web en Vercel (carpeta raíz: `web`).
- En VS Code, la carpeta que se abre es la que contiene este archivo. Si aparece «Initialize Repository», está abierta otra carpeta: usa **File > Open Folder** y no pulses ese botón.

## Siguientes pasos

1. Probar la web publicada en el móvil de Juan.
2. Álbumes.
3. Guardar y recuperar una copia de la biblioteca.
4. Compartir una foto sin su ubicación.
5. Estudiar con Juan si quiere sincronizar el PC y el móvil. Necesitaría cuentas y almacenamiento privado en la nube.

Al cerrar una sesión, actualiza esta lista y resume qué cambió, qué se comprobó y qué queda pendiente.
