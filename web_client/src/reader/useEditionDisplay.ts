import { useCallback, useEffect, useReducer } from 'react';
import { libraryStorageKey } from '../api/client';
import { cloudState } from '../api/cloudState';
import { onReaderStateChange } from './readerState';
import { cloudAvailable, connectionEpoch } from '../api/cloudConnection';
import type { CloudBook } from '../api/types';

type Display = { fit?: string; zoom?: number; light?: boolean };

// Only the fields absent from native book preferences live here. An edition
// change must never revive the previous original's fit, zoom or background.
export function useEditionDisplay(kind: 'comic' | 'pdf', book: CloudBook) {
  const epoch = connectionEpoch();
  const key = book.fileSha256
    ? libraryStorageKey(kind + '-display.' + book.bookKey + '.' + book.fileSha256)
    : '';
  const [, redraw] = useReducer((n) => n + 1, 0);
  useEffect(() => onReaderStateChange((keys) => {
    if (keys.includes(key)) redraw();
  }), [key]);
  const read = useCallback((): Display => {
    const raw = key && cloudState.getItem(key);
    if (!raw) return {};
    try {
      const value = JSON.parse(raw);
      if (!value || typeof value !== 'object' || Array.isArray(value)) return {};
      const { fit, zoom, light } = value;
      return kind === 'comic'
        ? {
            ...(['contain', 'width', 'height'].includes(fit) && { fit }),
            ...(typeof light === 'boolean' && { light }),
          }
        : {
            ...(['fit-width', 'fit-page', 'manual'].includes(fit) && { fit }),
            ...(typeof zoom === 'number' && zoom >= 0.5 && zoom <= 3 && { zoom }),
          };
    } catch {
      return {};
    }
  }, [key, kind]);
  const save = useCallback((patch: Display | null) => {
    if (!key || !cloudAvailable() || epoch !== connectionEpoch()) return;
    if (patch) cloudState.setItem(key, JSON.stringify({ ...read(), ...patch }));
    else cloudState.removeItem(key);
    redraw();
  }, [key, read, epoch]);
  return [read(), save] as const;
}
