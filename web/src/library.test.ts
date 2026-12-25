import { describe, expect, it } from 'vitest'
import vercel from '../vercel.json'
import { filterItems, groupByMonth, type Item } from './library'
import { fingerprint, kindOf, oldestValidDate, videoDate } from './media'

const item = (id: string, kind: Item['kind'], date: Date, extra: Partial<Item> = {}): Item => ({
  id, kind, name: `${id}.x`, size: 1, date: +date, favorite: false, ...extra,
})
const items = [
  item('playa', 'foto', new Date(2026, 6, 1), { camera: 'Cámara Uno' }),
  item('cumple', 'foto', new Date(2026, 11, 24), { favorite: true }),
  item('nieve', 'video', new Date(2026, 11, 2), { favorite: true }),
]
const ids = (list: Item[]) => list.map((i) => i.id)

describe('biblioteca', () => {
  it('separa fotos y vídeos y mezcla ambos en favoritas, con lo nuevo primero', () => {
    expect(ids(filterItems(items, 'foto', ''))).toEqual(['cumple', 'playa'])
    expect(ids(filterItems(items, 'video', ''))).toEqual(['nieve'])
    expect(ids(filterItems(items, 'favoritas', ''))).toEqual(['cumple', 'nieve'])
  })
  it('busca sin acentos por cámara y mes, en fotos y vídeos', () => {
    expect(ids(filterItems(items, 'foto', 'camara JULIO'))).toEqual(['playa'])
    expect(ids(filterItems(items, 'video', 'diciembre 2026'))).toEqual(['nieve'])
    expect(filterItems(items, 'video', 'julio')).toEqual([])
  })
  it('agrupa por mes', () => {
    const months = groupByMonth(filterItems(items, 'foto', ''))
    expect(months.map((m) => [m.key, m.label])).toEqual([
      ['2026-12', 'Diciembre de 2026'],
      ['2026-07', 'Julio de 2026'],
    ])
  })
})

describe('lectura de archivos', () => {
  it('reconoce el tipo aunque Windows no lo indique', () => {
    expect(kindOf(new File([], 'IMG.HEIC'))).toBe('foto')
    expect(kindOf(new File([], 'clip.MOV'))).toBe('video')
    expect(kindOf(new File([], 'nota.txt', { type: 'text/plain' }))).toBeUndefined()
  })
  it('usa la fecha válida más antigua', () => {
    const now = Date.UTC(2026, 11, 25)
    expect(oldestValidDate([Date.UTC(1980, 0, 1), Date.UTC(2020, 0, 1), Date.UTC(2021, 0, 1)], now)).toBe(Date.UTC(2020, 0, 1))
    expect(oldestValidDate([undefined, 0], now)).toBe(now)
  })
  it.each([0, 1])('lee la fecha de grabación de un MP4 (versión %i)', async (version) => {
    const date = Date.UTC(2024, 4, 6, 7, 8, 9)
    const seconds = (date - Date.UTC(1904, 0, 1)) / 1000
    const data = new DataView(new ArrayBuffer(8 + 8 + 32))
    const box = (at: number, size: number, name: string) => {
      data.setUint32(at, size)
      ;[...name].forEach((c, i) => data.setUint8(at + 4 + i, c.charCodeAt(0)))
    }
    box(0, 8, 'free')
    box(8, 40, 'moov')
    box(16, 32, 'mvhd')
    data.setUint8(24, version)
    if (version) data.setBigUint64(28, BigInt(seconds))
    else data.setUint32(28, seconds)
    expect(await videoDate(new Blob([data]))).toBe(date)
  })
  it('no falla con un vídeo dañado', async () => {
    expect(await videoDate(new Blob(['esto no es un vídeo']))).toBeUndefined()
    expect(await videoDate(new Blob([]))).toBeUndefined()
  })
  it('reconoce el mismo contenido con otro nombre', async () => {
    const a = await fingerprint(new File(['hola'], 'a.jpg'))
    expect(await fingerprint(new File(['hola'], 'b.jpg'))).toBe(a)
    expect(await fingerprint(new File(['adiós'], 'a.jpg'))).not.toBe(a)
  })
})

it('la página publicada solo puede conectarse consigo misma', () => {
  const policy = vercel.headers[0].headers.find((h) => h.key === 'Content-Security-Policy')!.value
  expect(policy).toContain("default-src 'self';")
  expect(policy).toContain("connect-src 'self';")
  expect(policy).toContain("form-action 'none';")
  expect(policy).not.toMatch(/https?:/)
})
