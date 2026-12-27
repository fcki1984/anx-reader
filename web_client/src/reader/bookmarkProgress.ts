import type { CloudBook, CloudNote } from '../api/types';
import { decodePdfPageCfi, encodePdfPageCfi } from './locators';

// Native BookmarkModel uses the text column named color for a fraction,
// including 0 and 1. Never interpret a six-digit legacy swatch as a number.
export function bookmarkFraction(value: unknown): number | undefined {
  if (typeof value === 'string') {
    if (!/^\d(?:\.\d+)?(?:e[+-]?\d+)?$/i.test(value)) return;
    value = Number(value);
  }
  return typeof value === 'number' && value >= 0 && value <= 1 ? value : undefined;
}

export function bookmarkLabel(value: string) {
  const fraction = bookmarkFraction(value);
  return fraction == null ? '—' : (fraction * 100).toFixed(2) + '%';
}

export function compareBookmarks(a: CloudNote, b: CloudNote) {
  return (bookmarkFraction(a.color) ?? 2) - (bookmarkFraction(b.color) ?? 2);
}

export function recoverPdfBookmark(book: CloudBook, note: CloudNote, pages: number) {
  if (
    !book.hasFile ||
    book.isDeleted ||
    book.format.toLowerCase() !== 'pdf' ||
    !book.fileSha256 ||
    !book.fileMd5 ||
    book.bookKey !== 'md5:' + book.fileMd5.toLowerCase() ||
    book.bookKey !== note.bookKey ||
    note.type !== 'bookmark' ||
    note.pendingId ||
    note.isDeleted ||
    note.color.toUpperCase() !== '66CCFF' ||
    !Number.isSafeInteger(pages) ||
    pages < 1
  )
    return;
  const page = decodePdfPageCfi(note.cfi);
  if (!page || page > pages || encodePdfPageCfi(page) !== note.cfi) return;
  return page / pages;
}
