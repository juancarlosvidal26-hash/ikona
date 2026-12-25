export type Kind = 'foto' | 'video'
export type View = Kind | 'favoritas'

export interface Item {
  id: string
  kind: Kind
  name: string
  size: number
  /** Fecha usada en la cronología, en milisegundos. */
  date: number
  camera?: string
  favorite: boolean
  thumb?: Blob
}

export interface Month {
  key: string
  label: string
  items: Item[]
}

const monthFormat = new Intl.DateTimeFormat('es-ES', { month: 'long', year: 'numeric' })

export function monthLabel(date: number): string {
  const text = monthFormat.format(date)
  return text[0].toUpperCase() + text.slice(1)
}

const plain = (text: string) =>
  text.normalize('NFD').replace(/\p{Diacritic}/gu, '').toLowerCase()

/** La misma búsqueda sirve para fotos, vídeos y favoritas. */
export function filterItems(items: Item[], view: View, search: string): Item[] {
  const words = plain(search).split(/\s+/).filter(Boolean)
  return items
    .filter((item) => (view === 'favoritas' ? item.favorite : item.kind === view))
    .filter((item) => {
      const text = plain(`${item.name} ${item.camera ?? ''} ${monthLabel(item.date)}`)
      return words.every((word) => text.includes(word))
    })
    .sort((a, b) => b.date - a.date || a.name.localeCompare(b.name, 'es'))
}

/** Agrupa elementos ya ordenados por mes. */
export function groupByMonth(items: Item[]): Month[] {
  const months: Month[] = []
  for (const item of items) {
    const date = new Date(item.date)
    const key = `${date.getFullYear()}-${String(date.getMonth() + 1).padStart(2, '0')}`
    if (months.at(-1)?.key !== key) months.push({ key, label: monthLabel(item.date), items: [] })
    months.at(-1)!.items.push(item)
  }
  return months
}
