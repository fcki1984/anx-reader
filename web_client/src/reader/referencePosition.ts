import { cloudState } from '../api/cloudState';
import { libraryStorageKey } from '../api/client';
import type { CloudBook } from '../api/types';
import { readable } from '../utils/shelf';
import { extractPdfPageNumber, parseComicProgress } from './locators';

export function availableReference(book: CloudBook) {
  return readable(book);
}

// Text readers all use Foliate CFIs, including raw text and Markdown.
export function availableEpub(book: CloudBook) {
  return availableReference(book) && !['pdf', 'cbz'].includes(book.format.toLowerCase());
}

type Edition = Pick<CloudBook, 'bookKey' | 'filePath' | 'fileSha256' | 'format'>;

export function sameEdition(original: Edition, current: CloudBook) {
  return (
    availableReference(current) &&
    current.format.toLowerCase() === original.format.toLowerCase() &&
    current.bookKey === original.bookKey &&
    current.filePath === original.filePath &&
    current.fileSha256 === original.fileSha256
  );
}

function editionKey(book: Edition) {
  return JSON.stringify([book.bookKey, book.filePath, book.fileSha256]);
}

// Keep the last deliberate pairing separate from the per-edition cursor.
// Opening a citation must not change which book "并排阅读" resumes.
export function referencePair(main: CloudBook) {
  const name = 'epub-reference:pair:' + editionKey(main);
  const key = libraryStorageKey(name);
  return {
    read(): Edition | undefined {
      if (!main.fileSha256 || key !== libraryStorageKey(name)) return;
      try {
        const saved = JSON.parse(cloudState.getItem(key) || 'null');
        if (saved && ['bookKey', 'filePath', 'fileSha256', 'format'].every(
          field => typeof saved[field] === 'string' && saved[field],
        )) return saved;
      } catch {
        // An unavailable or malformed pairing falls back to the picker.
      }
    },
    save({ bookKey, filePath, fileSha256, format }: CloudBook) {
      if (!main.fileSha256 || !fileSha256 || key !== libraryStorageKey(name)) return;
      try {
        cloudState.setItem(key, JSON.stringify({ bookKey, filePath, fileSha256, format }));
      } catch {
        // Browsing is still possible while the cloud reports a save failure.
      }
    },
  };
}

// Bind to the library at mount so a late frame message cannot move a different library's cursor.
export function referencePosition(book: CloudBook) {
  const name = 'epub-reference:' + editionKey(book);
  const key = libraryStorageKey(name);
  const valid = (cfi?: string | null) => {
    if (!cfi) return false;
    switch (book.format?.toLowerCase()) {
      case 'cbz':
        return /^cbz:1:\d+:\d+:\d+$/.test(cfi) && !!parseComicProgress(cfi).total;
      case 'pdf':
        return !!extractPdfPageNumber(cfi);
      default:
        return cfi.startsWith('epubcfi(') && cfi.endsWith(')');
    }
  };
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
