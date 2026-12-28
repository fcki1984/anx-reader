import { shelfChapter } from '../api/client';
import type { CloudBook } from '../api/types';
import { extractPdfPageNumber, parseComicProgress } from '../reader/locators';

export const root = 'group:root';
export const shelfViews = { book: '书籍', comic: '漫画' } as const;
export type ShelfView = keyof typeof shelfViews;

export function shelfHome(value: unknown): ShelfView {
  return value === 'comic' ? value : 'book';
}

export function inShelf(book: CloudBook, view: ShelfView) {
  return (book.format.toLowerCase() === 'cbz') === (view === 'comic');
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

export const shelfAccept = {
  book: '.epub,.pdf,.mobi,.azw3,.fb2,.fb2.zip,.txt',
  comic: '.cbz',
} as const;

export function repairAccept(book: CloudBook) {
  if (book.convertedFromTxt) return '.txt';
  if (book.format === 'fb2') return '.fb2,.fb2.zip';
  // A missing TXT conversion may not yet have a registered source.
  if (book.format === 'epub') return '.epub,.txt';
  return '.' + book.format.toLowerCase();
}

export function importError(name: string, view: ShelfView, repair?: CloudBook) {
  const lower = name.toLowerCase();
  const matches = (extensions: string) => extensions.split(',').some((ext) => lower.endsWith(ext));
  if (repair && !matches(repairAccept(repair))) return '请选择与原书相同格式和版本的原件。';
  if (matches(shelfAccept[view])) return '';
  const other = view === 'book' ? 'comic' : 'book';
  return matches(shelfAccept[other])
    ? '请切换到「' + shelfViews[other] + '」书架导入。'
    : '文件格式不受支持。';
}

// A filtered edit only replaces its own slots, including in mixed folders.
export function reorderSlots(all: CloudBook[], keys: string[]) {
  const chosen = new Set(keys);
  let i = 0;
  return all.map((b) => (chosen.has(b.bookKey) ? keys[i++] : b.bookKey));
}
