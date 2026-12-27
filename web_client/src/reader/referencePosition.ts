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
  const key = libraryStorageKey(
    'epub-reference:' + JSON.stringify([book.bookKey, book.filePath, book.fileSha256]),
  );
  const valid = (cfi?: string | null) => cfi?.startsWith('epubcfi(') && cfi.endsWith(')');
  return {
    key,
    read(fallback: string) {
      try {
        const cfi = localStorage.getItem(key);
        if (cfi && valid(cfi)) return cfi;
      } catch {
        // The reference can still be opened when site storage is disabled.
      }
      return valid(fallback) ? fallback : '';
    },
    save(cfi: string) {
      if (!valid(cfi)) return;
      try {
        localStorage.setItem(key, cfi);
      } catch {
        // Never fall back to writing the normal progress queue.
      }
    },
  };
}
