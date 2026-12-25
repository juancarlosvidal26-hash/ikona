import exifr from 'exifr'
import type { Item, Kind } from './library'

const PHOTO = /\.(jpe?g|jfif|png|gif|bmp|tiff?|webp|avif|jxl|heic|heif|dng)$/i
const VIDEO = /\.(mp4|mov|m4v|webm|mkv|avi|wmv|3gp|3g2|mpe?g|mts|m2ts)$/i
const THUMB_SIZE = 480
const MB = 1024 * 1024
const OLDEST = Date.UTC(1980, 0, 2)

export function kindOf(file: File): Kind | undefined {
  if (file.type.startsWith('image/') || PHOTO.test(file.name)) return 'foto'
  if (file.type.startsWith('video/') || VIDEO.test(file.name)) return 'video'
}

/** Igual que en Windows: la fecha válida más antigua, para fotos y para vídeos. */
export function oldestValidDate(dates: (number | undefined)[], now = Date.now()): number {
  const valid = dates.filter((d): d is number => d !== undefined && d >= OLDEST && d <= now + 864e5)
  return valid.length ? Math.min(...valid) : now
}

/** Huella para reconocer un archivo que ya está en la biblioteca. */
export async function fingerprint(file: File): Promise<string> {
  // Los vídeos muy grandes no caben en la memoria de un móvil: se leen tres partes.
  const content =
    file.size <= 64 * MB
      ? file
      : new Blob([
          `${file.name}|${file.size}|${file.lastModified}|`,
          file.slice(0, MB),
          file.slice(file.size / 2, file.size / 2 + MB),
          file.slice(-MB),
        ])
  const digest = await crypto.subtle.digest('SHA-256', await content.arrayBuffer())
  return Array.from(new Uint8Array(digest), (b) => b.toString(16).padStart(2, '0')).join('')
}

/** Busca la fecha de grabación guardada dentro de un MP4 o MOV. */
export async function videoDate(file: Blob): Promise<number | undefined> {
  let start = 0
  let end = file.size
  for (let steps = 0; steps < 1000 && start + 8 <= end; steps++) {
    const head = new DataView(await file.slice(start, start + 32).arrayBuffer())
    if (head.byteLength < 8) return
    const name = String.fromCharCode(...[4, 5, 6, 7].map((i) => head.getUint8(i)))
    let size = head.getUint32(0)
    let header = 8
    if (size === 1 && head.byteLength >= 16) {
      size = Number(head.getBigUint64(8))
      header = 16
    } else if (size === 0) size = end - start
    if (size < header) return
    if (name === 'mvhd') {
      const at = header + 4
      const long = head.getUint8(header) === 1
      if (head.byteLength < at + (long ? 8 : 4)) return
      const seconds = long ? Number(head.getBigUint64(at)) : head.getUint32(at)
      return seconds ? seconds * 1000 + Date.UTC(1904, 0, 1) : undefined
    }
    if (name === 'moov') {
      end = Math.min(end, start + size)
      start += header
    } else start += size
  }
}

function toThumb(source: CanvasImageSource, width: number, height: number): Promise<Blob | undefined> {
  const scale = Math.min(1, THUMB_SIZE / Math.min(width, height))
  const canvas = document.createElement('canvas')
  canvas.width = Math.max(1, Math.round(width * scale))
  canvas.height = Math.max(1, Math.round(height * scale))
  const context = canvas.getContext('2d')!
  context.fillStyle = '#211d17'
  context.fillRect(0, 0, canvas.width, canvas.height)
  context.drawImage(source, 0, 0, canvas.width, canvas.height)
  return new Promise((resolve) =>
    canvas.toBlob((blob) => resolve(blob ?? undefined), 'image/jpeg', 0.82),
  )
}

async function photoThumb(file: File) {
  const bitmap = await createImageBitmap(file)
  try {
    return await toThumb(bitmap, bitmap.width, bitmap.height)
  } finally {
    bitmap.close()
  }
}

async function videoThumb(file: File) {
  const url = URL.createObjectURL(file)
  const video = document.createElement('video')
  try {
    video.muted = true
    video.playsInline = true
    video.preload = 'auto'
    await new Promise<void>((resolve, reject) => {
      const timer = setTimeout(() => reject(new Error('Sin vista previa')), 8000)
      video.onerror = () => {
        clearTimeout(timer)
        reject(new Error('Formato no compatible'))
      }
      video.onloadeddata = () => {
        video.currentTime = Math.min(1, (video.duration || 0) / 2)
      }
      video.onseeked = () => {
        clearTimeout(timer)
        resolve()
      }
      video.src = url
      video.load()
    })
    return await toThumb(video, video.videoWidth, video.videoHeight)
  } finally {
    video.removeAttribute('src')
    video.load()
    URL.revokeObjectURL(url)
  }
}

async function photoDetails(file: File) {
  const data = await exifr.parse(file, ['DateTimeOriginal', 'CreateDate', 'Make', 'Model'])
  const taken: unknown = data?.DateTimeOriginal ?? data?.CreateDate
  const make = String(data?.Make ?? '').trim()
  const model = String(data?.Model ?? '').trim()
  return {
    date: taken instanceof Date && !isNaN(+taken) ? +taken : undefined,
    camera: (model.startsWith(make) ? model : `${make} ${model}`).trim() || undefined,
  }
}

/** Lee un archivo sin modificarlo. Si falta la vista previa o la fecha, se añade igualmente. */
export async function readItem(file: File, kind: Kind, id: string): Promise<Item> {
  const optional = <T,>(work: Promise<T>) => work.catch(() => undefined)
  const thumb = await optional(kind === 'foto' ? photoThumb(file) : videoThumb(file))
  const details = await optional(
    kind === 'foto' ? photoDetails(file) : videoDate(file).then((date) => ({ date, camera: undefined })),
  )
  return {
    id,
    kind,
    name: file.name,
    size: file.size,
    date: oldestValidDate([details?.date, file.lastModified]),
    camera: details?.camera,
    favorite: false,
    thumb,
  }
}
