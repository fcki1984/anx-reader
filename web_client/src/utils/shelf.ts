import { shelfChapter } from '../api/client';
import type { CloudBook } from '../api/types';
import { extractPdfPageNumber, parseComicProgress } from '../reader/locators';

export const root = 'group:root';
export const shelfViews = { book: '书籍', comic: '漫画', all: '全部' } as const;
export type ShelfView = keyof typeof shelfViews;

export function shelfHome(value: unknown): ShelfView {
  return value === 'comic' || value === 'all' ? value : 'book';
}

export function inShelf(book: CloudBook, view: ShelfView) {
  return view === 'all' || (book.format.toLowerCase() === 'cbz') === (view === 'comic');
}

export function readable(book: CloudBook) {
  return (
    book.hasFile &&
    !book.isDeleted &&
    ['epub', 'pdf', 'cbz', 'fb2', 'mobi', 'azw3'].includes(book.format.toLowerCase())
  );
}

// Keep the finish line identical to providers/book_list.dart, including the
// last page of a comic and a percentage that would round up to 98 too soon.
export function shelfStatus(book: CloudBook) {
  if (book.format === 'cbz') {
    const { page, total } = parseComicProgress(book.lastReadPosition);
    return !total ? '未读' : page === total ? '已读完' : '在读';
  }
  return book.readingPercentage >= 0.98 ? '已读完' : book.readingPercentage <= 0.02 ? '未读' : '在读';
}

export function shelfPercent(book: CloudBook) {
  const max = shelfStatus(book) === '已读完' ? 100 : book.format === 'cbz' ? 99 : 97;
  return Math.max(0, Math.min(max, Math.round(book.readingPercentage * 100)));
}

export function manualKeys(raw?: string | null): string[] {
  try {
    const value = JSON.parse(raw || '[]');
    if (Array.isArray(value) && value.every((k) => typeof k === 'string')) return [...new Set<string>(value)];
  } catch {
    /* Older invalid lists fall back to shelf order. */
  }
  return [];
}

export function orderedBooks(books: CloudBook[], field: string, asc: boolean, manual: string[] = []) {
  const rank = new Map(manual.map((k, i) => [k, i]));
  const collator = new Intl.Collator('zh-Hans', { numeric: true });
  return [...books].sort((a, b) => {
    if (rank.size)
      return (
        (rank.get(a.bookKey) ?? rank.size) - (rank.get(b.bookKey) ?? rank.size) ||
        Date.parse(a.createTimeIso) - Date.parse(b.createTimeIso) ||
        a.bookKey.localeCompare(b.bookKey)
      );
    const diff =
      field === 'progress'
        ? a.readingPercentage - b.readingPercentage
        : field === 'title' || field === 'author'
          ? collator.compare(a[field], b[field])
          : field === 'importTime'
            ? Date.parse(a.createTimeIso) - Date.parse(b.createTimeIso)
            : Date.parse(a.progressUpdateTimeIso) - Date.parse(b.progressUpdateTimeIso);
    return asc ? diff : -diff;
  });
}

export function hasTags(book: CloudBook, chosen: string[], live: Set<string>) {
  if (chosen.includes('none')) return !book.tagKeys.some((k) => live.has(k));
  return chosen.every((k) => book.tagKeys.includes(k));
}

export function toggleKey(keys: string[], key: string) {
  return keys.includes(key) ? keys.filter((k) => k !== key) : [...keys, key];
}

export function pageLabel(book: CloudBook) {
  if (book.format === 'cbz') {
    const { page, total } = parseComicProgress(book.lastReadPosition);
    if (total) return '第 ' + page + ' / ' + total + ' 页 · ';
  }
  if (book.format === 'pdf') {
    const page = extractPdfPageNumber(book.lastReadPosition);
    if (page) return '第 ' + page + ' 页 · ';
  }
  const chapter = shelfChapter(book);
  return chapter ? chapter + ' · ' : '';
}
