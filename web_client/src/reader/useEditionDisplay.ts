import { useCallback, useEffect, useMemo, useReducer } from 'react';
import { libraryStorageKey } from '../api/client';
import { cloudState } from '../api/cloudState';
import { onReaderStateChange } from './readerState';
import { cloudAvailable, connectionEpoch } from '../api/cloudConnection';
import type { CloudBook } from '../api/types';
import type { ComicPrefs } from './ComicSettings';
import type { ComicRotation } from './comicImage';

type Display = { fit?: string; zoom?: number; light?: boolean; rotation?: ComicRotation; comic?: Partial<ComicPrefs> };

// Only the fields absent from native book preferences live here. An edition
// change must never revive the previous original's fit, zoom or background.
export function useEditionDisplay(kind: 'comic' | 'pdf', book: CloudBook, reference = false) {
  const epoch = connectionEpoch();
  // A reference can be a second copy of this very comic. Its orientation,
  // layout and strip settings must never move the main view.
  const name = kind + '-display.' + book.bookKey + '.' + book.fileSha256;
  const key = book.fileSha256 ? libraryStorageKey((reference ? 'epub-reference:' : '') + name) : '';
  const fallback = reference && key ? cloudState.getItem(libraryStorageKey(name)) : null;
  const [, redraw] = useReducer((n) => n + 1, 0);
  useEffect(() => onReaderStateChange((keys) => {
    if (keys.includes(key)) redraw();
  }), [key]);
  const read = useCallback((raw: string | null): Display => {
    if (!raw) return {};
    try {
      const value = JSON.parse(raw);
      if (!value || typeof value !== 'object' || Array.isArray(value)) return {};
      const { fit, zoom, light, rotation } = value;
      return kind === 'comic'
        ? {
            ...(reference && value.comic && typeof value.comic === 'object' && { comic: value.comic }),
            ...(['contain', 'width', 'height'].includes(fit) && { fit }),
            ...(typeof light === 'boolean' && { light }),
            ...(rotation && [0, 1, 2, 3].includes(rotation.all) &&
              rotation.pages && typeof rotation.pages === 'object' && !Array.isArray(rotation.pages) && { rotation }),
          }
        : {
            ...(['fit-width', 'fit-page', 'manual'].includes(fit) && { fit }),
            ...(typeof zoom === 'number' && zoom >= 0.5 && zoom <= 3 && { zoom }),
          };
    } catch {
      return {};
    }
  }, [kind, reference]);
  const raw = key && (cloudState.getItem(key) ?? fallback);
  const display = useMemo(() => read(raw), [read, raw]);
  const save = useCallback((patch: Display | null) => {
    if (!key || !cloudAvailable() || epoch !== connectionEpoch()) return;
    const current = read(cloudState.getItem(key) ?? fallback);
    // Resetting reading preferences must not discard individual page repairs.
    if (patch) cloudState.setItem(key, JSON.stringify({ ...current, ...patch }));
    else if (current.rotation) cloudState.setItem(key, JSON.stringify({ rotation: current.rotation }));
    else cloudState.removeItem(key);
    redraw();
  }, [key, read, epoch, fallback]);
  return [display, save] as const;
}
