import { useEffect, useMemo, useRef, useState } from 'react'
import { addItem, hasItem, loadItems, removeItem, updateItem } from './db'
import { filterItems, groupByMonth, type Item, type View } from './library'
import { fingerprint, kindOf, readItem } from './media'
import { Tile } from './Tile'
import { Viewer } from './Viewer'

const VIEWS: { id: View; label: string; icon: string; empty: string }[] = [
  { id: 'foto', label: 'Fotos', icon: '▣', empty: 'Aquí aparecerán tus fotos.' },
  { id: 'video', label: 'Vídeos', icon: '▶', empty: 'Aquí aparecerán tus vídeos.' },
  { id: 'favoritas', label: 'Favoritas', icon: '★', empty: 'Abre una foto o un vídeo y pulsa la estrella.' },
]

const count = (n: number, one: string, many: string) => `${n} ${n === 1 ? one : many}`

export function App() {
  const [items, setItems] = useState<Item[]>()
  const [view, setView] = useState<View>('foto')
  const [search, setSearch] = useState('')
  const [openId, setOpenId] = useState<string>()
  const [progress, setProgress] = useState<{ done: number; total: number }>()
  const [message, setMessage] = useState<string>()
  const [dragging, setDragging] = useState(false)
  const picker = useRef<HTMLInputElement>(null)
  const busy = useRef(false)

  useEffect(() => {
    loadItems().then(setItems, () => {
      setItems([])
      setMessage('No se puede abrir la biblioteca. Comprueba que no estás en una ventana privada.')
    })
  }, [])

  const visible = useMemo(() => filterItems(items ?? [], view, search), [items, view, search])
  const months = useMemo(() => groupByMonth(visible), [visible])
  const openIndex = visible.findIndex((item) => item.id === openId)
  const open = visible[openIndex]

  async function importFiles(files: File[]) {
    if (!files.length || busy.current) return
    busy.current = true
    setMessage(undefined)
    let added = 0
    let repeated = 0
    let failed = 0
    let full = false
    try {
      // Pide al navegador que no borre la biblioteca cuando falte espacio.
      await navigator.storage?.persist?.().catch(() => false)
      for (const [index, file] of files.entries()) {
        setProgress({ done: index, total: files.length })
        try {
          const kind = kindOf(file)
          if (!kind) throw new Error('No es una foto ni un vídeo')
          const id = await fingerprint(file)
          if (await hasItem(id)) {
            repeated++
            continue
          }
          const item = await readItem(file, kind, id)
          await addItem(item, file)
          setItems((current) => [...(current ?? []), item])
          added++
        } catch (error) {
          failed++
          if (error instanceof DOMException && error.name === 'QuotaExceededError') {
            full = true
            break
          }
        }
      }
    } finally {
      busy.current = false
      setProgress(undefined)
    }
    setMessage(
      full
        ? `No queda espacio en este dispositivo. Se han añadido ${added} de ${files.length}.`
        : [
            count(added, 'archivo añadido', 'archivos añadidos'),
            repeated && count(repeated, 'ya estaba', 'ya estaban'),
            failed && `${failed} no se ${failed === 1 ? 'ha' : 'han'} podido añadir`,
          ]
            .filter(Boolean)
            .join(' · '),
    )
  }

  async function toggleFavorite(item: Item) {
    const next = { ...item, favorite: !item.favorite }
    try {
      await updateItem(next)
      setItems((current) => current?.map((other) => (other.id === next.id ? next : other)))
    } catch {
      setMessage('No se ha podido guardar el cambio.')
    }
  }

  async function remove(item: Item) {
    try {
      await removeItem(item.id)
      setItems((current) => current?.filter((other) => other.id !== item.id))
      setMessage('Se ha quitado de Ikóna.')
    } catch {
      setMessage('No se ha podido quitar.')
    }
    setOpenId(undefined)
  }

  const move = (step: number) => {
    const target = visible[openIndex + step]
    return target && (() => setOpenId(target.id))
  }

  return (
    <div
      className={dragging ? 'app dragging' : 'app'}
      onDragOver={(event) => {
        event.preventDefault()
        setDragging(true)
      }}
      onDragLeave={(event) => {
        if (!event.currentTarget.contains(event.relatedTarget as Node | null)) setDragging(false)
      }}
      onDrop={(event) => {
        event.preventDefault()
        setDragging(false)
        void importFiles([...event.dataTransfer.files])
      }}
    >
      <header className="top">
        <h1><img src="/icono-192.png" alt="" />Ikóna</h1>
        <input
          type="search"
          value={search}
          onChange={(event) => setSearch(event.target.value)}
          placeholder="Buscar nombre, mes o cámara"
          aria-label="Buscar"
        />
        <button className="primary" disabled={!!progress} onClick={() => picker.current?.click()}>
          + Añadir
        </button>
        <input
          ref={picker}
          type="file"
          accept="image/*,video/*,.heic,.heif,.dng,.mkv,.avi,.mts"
          multiple
          hidden
          data-testid="selector"
          onChange={(event) => {
            const files = [...(event.target.files ?? [])]
            event.target.value = ''
            void importFiles(files)
          }}
        />
      </header>

      <nav aria-label="Secciones">
        {VIEWS.map(({ id, label, icon }) => (
          <button key={id} aria-current={view === id ? 'page' : undefined} onClick={() => setView(id)}>
            <span aria-hidden="true">{icon}</span>{label}
          </button>
        ))}
      </nav>

      <main>
        <div className="status" role="status">
          {progress ? (
            <>
              Añadiendo {progress.done + 1} de {progress.total}…
              <progress value={progress.done} max={progress.total} />
            </>
          ) : (
            message
          )}
        </div>

        {months.length > 1 && (
          <select
            className="jump"
            aria-label="Ir a un mes"
            value=""
            onChange={(event) => document.getElementById(event.target.value)?.scrollIntoView()}
          >
            <option value="" disabled>Ir a un mes…</option>
            {months.map((month) => <option key={month.key} value={month.key}>{month.label}</option>)}
          </select>
        )}

        {items && !visible.length && (
          <div className="empty">
            <h2>{search ? 'No hay resultados' : VIEWS.find((v) => v.id === view)!.empty}</h2>
            {!search && view !== 'favoritas' && (
              <p>Pulsa «Añadir» para empezar. Se guardan en este dispositivo y no se suben a internet.</p>
            )}
          </div>
        )}

        {months.map((month) => (
          <section key={month.key} id={month.key}>
            <h2>{month.label} <small>{month.items.length}</small></h2>
            <div className="grid">
              {month.items.map((item) => (
                <Tile key={item.id} item={item} onOpen={() => setOpenId(item.id)} />
              ))}
            </div>
          </section>
        ))}

        {!!items?.length && (
          <p className="note">
            Tus archivos están solo en este dispositivo. Ikóna no es una copia de seguridad: conserva siempre los originales.
          </p>
        )}
      </main>

      {open && (
        <Viewer
          key={open.id}
          item={open}
          onClose={() => setOpenId(undefined)}
          onMove={{ previous: move(-1), next: move(1) }}
          onFavorite={() => void toggleFavorite(open)}
          onRemove={() => void remove(open)}
        />
      )}
    </div>
  )
}
