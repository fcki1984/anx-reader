import { useCallback, useEffect, useMemo, useState } from 'react';
import { libraryStorageKey } from '../api/client';
import { cloudState } from '../api/cloudState';
import type { CloudBook } from '../api/types';
import type { Outline } from './epubOutline';
import { onReaderStateChange } from './readerState';

export function outlineKey(book: Pick<CloudBook, 'bookKey' | 'fileSha256'>) {
  return libraryStorageKey('epub-outline:' + JSON.stringify([book.bookKey, book.fileSha256]));
}

function readOutline(key: string) {
  try {
    const saved = JSON.parse(cloudState.getItem(key) ?? 'null');
    if (typeof saved?.name === 'string' && Array.isArray(saved.rows) && saved.rows.length &&
        saved.rows.every((row: Outline['rows'][number]) =>
          typeof row?.label === 'string' && typeof row.href === 'string' &&
          Number.isFinite(row.rank) && Number.isFinite(row.fraction))) {
      return saved as Outline;
    }
  } catch {
    // When the saved outline is invalid, leave the original contents intact.
  }
}

// The main reader and a reference pane can open different editions at once.
// Neither opening a book nor receiving a change should write an outline.
export function useBookOutline(book: Pick<CloudBook, 'bookKey' | 'fileSha256'>) {
  const key = book.fileSha256 ? outlineKey(book) : '';
  const [revision, bump] = useState(0);
  useEffect(() => onReaderStateChange((keys) => {
    if (keys.includes(key)) bump((n) => n + 1);
  }), [key]);
  const outline = useMemo(() => key ? readOutline(key) : undefined, [key, revision]);
  const save = useCallback((next?: Outline) => {
    if (!key) throw Error('尚未核对原件版本，不能保存分章目录。');
    if (next) cloudState.setItem(key, JSON.stringify(next));
    else cloudState.removeItem(key);
    bump((n) => n + 1);
  }, [key]);
  return [outline, save] as const;
}
