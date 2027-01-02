import type { StripFocus } from './useComicGestures';

// The topmost page is the saved reading position, but it can be a sliver.
// Exclude the toolbar and bottom controls when choosing the initial target.
export function stripSelection(viewport: HTMLElement, previous?: number, inRotation = false, header = 48) {
  const top = viewport.scrollTop + header;
  const bottom = viewport.scrollTop + viewport.clientHeight - (inRotation ? 0 : 48);
  const middle = (top + bottom) / 2;
  const visible: number[] = [];
  let chosen: number | undefined,
    best = 0,
    distance = Infinity;
  for (const tile of viewport.querySelectorAll<HTMLElement>('[data-comic-page]')) {
    if (!tile.querySelector<HTMLImageElement>('img')?.naturalWidth) continue;
    const start = Math.max(top, tile.offsetTop);
    const end = Math.min(bottom, tile.offsetTop + tile.offsetHeight);
    if (end <= start) continue;
    const n = Number(tile.dataset.comicPage);
    visible.push(n);
    const gap = Math.abs((start + end) / 2 - middle);
    if (end - start > best || (end - start === best && gap < distance)) {
      chosen = n;
      best = end - start;
      distance = gap;
    }
  }
  return { visible, chosen: previous && visible.includes(previous) ? previous : chosen };
}

// Keep the visible part of the selected scan in place, even if several
// preceding images also change height when applying an angle to the book.
export function stripRotationFocus(viewport: HTMLElement, page: number, header = 48): StripFocus | undefined {
  const tile = viewport.querySelector<HTMLElement>(`[data-comic-page="${page}"]`);
  if (tile && !tile.offsetHeight) return;
  const center = (viewport.clientHeight + header) / 2;
  if (!tile) return { page, fraction: 0.5, y: center };
  const top = tile.offsetTop - viewport.scrollTop;
  const start = Math.max(top, header);
  const end = Math.min(top + tile.offsetHeight, viewport.clientHeight);
  if (end <= start) return { page, fraction: 0.5, y: center };
  const y = (start + end) / 2;
  return { page, fraction: (y - top) / tile.offsetHeight, y };
}
