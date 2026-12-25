import { useEffect, useRef, useState } from 'react'
import { loadFile } from './db'
import type { Item } from './library'
import { useObjectUrl } from './useObjectUrl'

const dateFormat = new Intl.DateTimeFormat('es-ES', { dateStyle: 'long', timeStyle: 'short' })
const sizeFormat = new Intl.NumberFormat('es-ES', { maximumFractionDigits: 1 })
const sizeLabel = (bytes: number) =>
  bytes < 1048576 ? `${Math.ceil(bytes / 1024)} KB` : `${sizeFormat.format(bytes / 1048576)} MB`

interface Props {
  item: Item
  onClose: () => void
  onMove?: { previous?: () => void; next?: () => void }
  onFavorite: () => void
  onRemove: () => void
}

export function Viewer({ item, onClose, onMove, onFavorite, onRemove }: Props) {
  const dialog = useRef<HTMLDialogElement>(null)
  const touch = useRef<{ x: number; y: number } | null>(null)
  const [file, setFile] = useState<Blob>()
  const [problem, setProblem] = useState<string>()
  const [confirming, setConfirming] = useState(false)
  const url = useObjectUrl(file)

  useEffect(() => {
    const element = dialog.current!
    element.showModal()
    return () => element.close()
  }, [])

  useEffect(() => {
    let current = true
    loadFile(item.id)
      .then((found) => {
        if (!current) return
        if (found) setFile(found)
        else setProblem('No se encuentra este archivo en la biblioteca.')
      })
      .catch(() => current && setProblem('No se ha podido abrir este archivo.'))
    return () => {
      current = false
    }
  }, [item.id])

  const unsupported = () =>
    setProblem('Este navegador no puede mostrar este formato. El archivo sigue guardado y puedes descargarlo.')

  return (
    <dialog
      ref={dialog}
      className="viewer"
      aria-label={item.name}
      onCancel={(event) => {
        event.preventDefault()
        onClose()
      }}
      onKeyDown={(event) => {
        if (event.target instanceof HTMLVideoElement) return
        if (event.key === 'ArrowLeft') onMove?.previous?.()
        if (event.key === 'ArrowRight') onMove?.next?.()
      }}
    >
      <header>
        <button onClick={onClose}>← Volver</button>
        <button onClick={onFavorite} aria-pressed={item.favorite}>
          {item.favorite ? '★ Favorita' : '☆ Favorita'}
        </button>
      </header>
      <div
        className="stage"
        onTouchStart={(event) => {
          const point = event.touches[0]
          // En los vídeos, deslizar sirve para mover la barra de tiempo.
          touch.current =
            item.kind === 'foto' && event.touches.length === 1 ? { x: point.clientX, y: point.clientY } : null
        }}
        onTouchEnd={(event) => {
          if (!touch.current) return
          const dx = event.changedTouches[0].clientX - touch.current.x
          const dy = event.changedTouches[0].clientY - touch.current.y
          touch.current = null
          if (Math.abs(dx) < 60 || Math.abs(dx) < Math.abs(dy) * 1.5) return
          if (dx > 0) onMove?.previous?.()
          else onMove?.next?.()
        }}
      >
        {problem ? (
          <p role="alert">{problem}</p>
        ) : !url ? (
          <p>Abriendo…</p>
        ) : item.kind === 'foto' ? (
          <img src={url} alt={item.name} onError={unsupported} />
        ) : (
          <video src={url} controls playsInline onError={unsupported} />
        )}
        {onMove?.previous && (
          <button className="arrow left" onClick={onMove.previous} aria-label="Anterior">‹</button>
        )}
        {onMove?.next && (
          <button className="arrow right" onClick={onMove.next} aria-label="Siguiente">›</button>
        )}
      </div>
      <footer>
        {confirming ? (
          <>
            <p>
              Se borrará la copia guardada en Ikóna. Ikóna no toca el archivo original de tu dispositivo.
            </p>
            <div className="actions">
              <button onClick={() => setConfirming(false)}>Cancelar</button>
              <button className="danger" onClick={onRemove}>Quitar</button>
            </div>
          </>
        ) : (
          <>
            <p>
              <strong>{item.name}</strong>
              <small>
                {[dateFormat.format(item.date), item.camera, sizeLabel(item.size)]
                  .filter(Boolean)
                  .join(' · ')}
              </small>
            </p>
            <div className="actions">
              {url && <a className="button" href={url} download={item.name}>Descargar</a>}
              <button onClick={() => setConfirming(true)}>Quitar</button>
            </div>
          </>
        )}
      </footer>
    </dialog>
  )
}
