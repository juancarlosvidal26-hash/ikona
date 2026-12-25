// La biblioteca vive en este navegador. Este archivo no debe enviar nada a internet.
import { openDB, type DBSchema } from 'idb'
import type { Item } from './library'

interface Schema extends DBSchema {
  items: { key: string; value: Item }
  files: { key: string; value: Blob }
}

const open = () =>
  openDB<Schema>('ikona', 1, {
    upgrade(db) {
      db.createObjectStore('items', { keyPath: 'id' })
      db.createObjectStore('files')
    },
  })

let connection: ReturnType<typeof open> | undefined
const database = () => (connection ??= open())

export const loadItems = async () => (await database()).getAll('items')
export const hasItem = async (id: string) => (await (await database()).getKey('items', id)) !== undefined
export const loadFile = async (id: string) => (await database()).get('files', id)
export const updateItem = async (item: Item) => void (await (await database()).put('items', item))

export async function addItem(item: Item, file: Blob) {
  const tx = (await database()).transaction(['items', 'files'], 'readwrite')
  await Promise.all([tx.objectStore('items').put(item), tx.objectStore('files').put(file, item.id), tx.done])
}

export async function removeItem(id: string) {
  const tx = (await database()).transaction(['items', 'files'], 'readwrite')
  await Promise.all([tx.objectStore('items').delete(id), tx.objectStore('files').delete(id), tx.done])
}
