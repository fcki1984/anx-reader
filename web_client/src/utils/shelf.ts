import { shelfChapter } from '../api/client';
import type { CloudBook, CloudGroup } from '../api/types';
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
    ['epub', 'pdf', 'cbz', 'fb2', 'fb2.zip', 'mobi', 'azw3', 'txt', 'md', 'markdown'].includes(book.format.toLowerCase())
  );
}

// Keep the finish line identical to providers/book_list.dart, including the
// last page of a comic and a percentage that would round up to 98 too soon.
export function shelfStatus(book: CloudBook) {
  if (book.format === 'cbz') {
    const { page, total } = parseComicProgress(book.lastReadPosition);
    return !total ? '未读' : page === total && book.readingPercentage >= 1 ? '已读完' : '在读';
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

// Infer only from the complete live library. Filtering and pagination never
// change either the available destinations or a folder's ownership.
export function shelfFolders(groups: CloudGroup[], books: CloudBook[], view: ShelfView) {
  const owners = new Map<string, ShelfView | 'mixed'>();
  for (const book of books) {
    if (book.isDeleted || book.groupKey === root) continue;
    const shelf = inShelf(book, 'comic') ? 'comic' : 'book';
    const old = owners.get(book.groupKey);
    owners.set(book.groupKey, old && old !== shelf ? 'mixed' : shelf);
  }
  const visible: CloudGroup[] = [], unassigned: CloudGroup[] = [];
  for (const group of groups) {
    if (group.groupKey === root || group.isDeleted) continue;
    const shelf = group.shelf ?? owners.get(group.groupKey);
    if (!shelf) unassigned.push(group);
    else if (shelf === 'mixed' || shelf === view)
      visible.push(group.shelf === shelf ? group : { ...group, shelf });
  }
  return { visible, unassigned };
}

export function folderKeys(group: CloudGroup, view: ShelfView, books: CloudBook[]) {
  let keys = manualKeys(group.manualOrder);
  if (group.shelfOrders) {
    try {
      const scoped = JSON.parse(group.shelfOrders)?.[view]?.keys;
      if (Array.isArray(scoped) && scoped.every((k) => typeof k === 'string'))
        keys = [...new Set<string>(scoped)];
    } catch {
      // Invalid extensions fall back to the old list.
    }
  }
  const live = new Set(books.map((b) => b.bookKey));
  return keys.filter((key) => live.has(key));
}

// One cell at the first matching member. Manual order is applied only to the
// contents/preview, never to the position of a folder on the shelf.
export function shelfCells(books: CloudBook[], folders: CloudGroup[]) {
  const byKey = new Map(folders.map((g) => [g.groupKey, g]));
  const seen = new Set<string>();
  const cells: (CloudGroup | CloudBook)[] = [];
  for (const book of books) {
    const folder = byKey.get(book.groupKey);
    if (!folder) cells.push(book);
    else if (!seen.has(folder.groupKey)) {
      seen.add(folder.groupKey);
      cells.push(folder);
    }
  }
  return cells;
}

export function lastReadTime(book: CloudBook) {
  const stamp = book.lastReadAtIso ||
    (book.lastReadPosition || book.readingPercentage > 0 ? book.progressUpdateTimeIso : '');
  const value = Date.parse(stamp);
  return Number.isFinite(value) ? value : null;
}

function compareKey(a: CloudBook, b: CloudBook) {
  return a.bookKey < b.bookKey ? -1 : a.bookKey > b.bookKey ? 1 : 0;
}

const collator = new Intl.Collator('zh-Hans', { numeric: true });

export function orderedBooks(books: CloudBook[], field: string, asc: boolean, manual: string[] = []) {
  const rank = new Map(manual.map((k, i) => [k, i]));
  return [...books].sort((a, b) => {
    if (rank.size)
      return (
        (rank.get(a.bookKey) ?? rank.size) - (rank.get(b.bookKey) ?? rank.size) ||
        Date.parse(a.createTimeIso) - Date.parse(b.createTimeIso) ||
        compareKey(a, b)
      );
    const diff =
      field === 'progress'
        ? a.readingPercentage - b.readingPercentage
        : field === 'title' || field === 'author'
          ? collator.compare(a[field], b[field])
          : field === 'importTime'
            ? Date.parse(a.createTimeIso) - Date.parse(b.createTimeIso)
            : (lastReadTime(a) ?? -Infinity) - (lastReadTime(b) ?? -Infinity);
    return (asc ? diff : -diff) || compareKey(a, b);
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
  book: '.epub,.pdf,.mobi,.azw3,.fb2,.fb2.zip,.txt,.md,.markdown',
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
