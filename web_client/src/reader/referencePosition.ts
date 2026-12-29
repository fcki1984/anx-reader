import { cloudState } from '../api/cloudState';
import { libraryStorageKey } from '../api/client';
import type { CloudBook } from '../api/types';

export function availableEpub(book: CloudBook) {
  return book.format.toLowerCase() === 'epub' && book.hasFile && !book.isDeleted;
}

export function sameEdition(original: CloudBook, current: CloudBook) {
  return (
    availableEpub(current) &&
    current.bookKey === original.bookKey &&
    current.filePath === original.filePath &&
    current.fileSha256 === original.fileSha256
  );
}

// Bind to the library at mount so a late frame message cannot move a different library's cursor.
export function referencePosition(book: CloudBook) {
  const name = 'epub-reference:' + JSON.stringify([book.bookKey, book.filePath, book.fileSha256]);
  const key = libraryStorageKey(name);
  const valid = (cfi?: string | null) => cfi?.startsWith('epubcfi(') && cfi.endsWith(')');
  return {
    key,
    read(fallback: string) {
      try {
        const cfi = book.fileSha256 && cloudState.getItem(key);
        if (cfi && valid(cfi)) return cfi;
      } catch {
        // The formal position is only a starting point for the reference pane.
      }
      return valid(fallback) ? fallback : '';
    },
    save(cfi: string) {
      if (!book.fileSha256 || !valid(cfi) || libraryStorageKey(name) !== key) return;
      try {
        cloudState.setItem(key, cfi);
      } catch {
        // A failed reference update must never change formal reading progress.
      }
    },
  };
}
