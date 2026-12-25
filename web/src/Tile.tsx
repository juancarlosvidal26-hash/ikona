import type { Item } from './library'
import { useObjectUrl } from './useObjectUrl'

export function Tile({ item, onOpen }: { item: Item; onOpen: () => void }) {
  const url = useObjectUrl(item.thumb)
  return (
    <button className="tile" onClick={onOpen} aria-label={`Abrir ${item.name}`}>
      {url ? <img src={url} alt="" loading="lazy" /> : <span className="tile-name">{item.name}</span>}
      {item.kind === 'video' && <span className="badge play" aria-hidden="true">▶</span>}
      {item.favorite && <span className="badge star" aria-hidden="true">★</span>}
    </button>
  )
}
