import { libraryStorageKey } from '../api/client';
import type { CloudBook } from '../api/types';
import type { OcrPage } from './PdfOcr';

// A replacement PDF must never inherit either a page image's text or a crop
// selected in another edition. Keep this database separate from corrections.
type Edition = Pick<CloudBook, 'bookKey' | 'fileMd5' | 'fileSha256'>;
export const cacheScope = (book: Edition) =>
  libraryStorageKey('pdf-ocr2:' + JSON.stringify([book.bookKey, book.fileSha256]));
const range = (scope: string) => IDBKeyRange.bound([scope, 1], [scope, Number.MAX_SAFE_INTEGER]);
let connection: Promise<IDBDatabase> | undefined;
function open() {
  return (connection ??= new Promise<IDBDatabase>((resolve, reject) => {
    const req = indexedDB.open('anx-pdf-ocr', 1);
    req.onupgradeneeded = () => req.result.createObjectStore('pages');
    req.onerror = () => reject(req.error);
    req.onsuccess = () => resolve(req.result);
  }).catch((error) => {
    connection = undefined;
    throw error;
  }));
}

type Cached = OcrPage & { title?: string };
async function access<T>(write: boolean, action: (store: IDBObjectStore) => () => T) {
  const db = await open();
  return new Promise<T>((resolve, reject) => {
    const tx = db.transaction('pages', write ? 'readwrite' : 'readonly');
    const result = action(tx.objectStore('pages'));
    tx.oncomplete = () => resolve(result());
    tx.onabort = () => reject(tx.error);
  });
}

export function readCache(scope: string, page: number) {
  return access(false, (store) => {
    const request = store.get([scope, page]);
    return () => request.result as Cached | undefined;
  });
}
export function writeCache(scope: string, page: number, value: Cached) {
  return access(true, (store) => {
    store.put(value, [scope, page]);
    return () => undefined;
  });
}

// Pre-2.1.1 keys lacked SHA-256. Only adopt entries whose content address
// still names this exact file. Unverifiable old entries remain clearable.
export async function adoptCache(book: Edition & { title: string }) {
  if (!book.fileSha256 || !book.fileMd5 || book.bookKey !== 'md5:' + book.fileMd5) return;
  const scope = cacheScope(book);
  return access(true, (store) => {
    const request = store.openCursor(range(libraryStorageKey('pdf-ocr:' + book.bookKey)));
    request.onsuccess = () => {
      const cursor = request.result;
      if (!cursor) return;
      const key = [scope, (cursor.key as [string, number])[1]];
      const existing = store.getKey(key);
      existing.onsuccess = () => {
        if (!existing.result) store.put({ ...cursor.value, title: book.title }, key);
        cursor.delete();
        cursor.continue();
      };
    };
    return () => undefined;
  });
}

export const clearedKey = () => libraryStorageKey('ocr-cache-cleared');
export async function clearCache(scope: string, page?: number) {
  await access(true, (store) => {
    store.delete(page ? [scope, page] : range(scope));
    return () => undefined;
  });
  // Other tabs may have prefetched the affected pages.
  try {
    localStorage.setItem(clearedKey(), JSON.stringify([scope, page, Date.now()]));
  } catch {
    /* Optional. */
  }
}

export function completePages(scope: string) {
  return access(false, (store) => {
    const pages = new Set<number>();
    const request = store.openCursor(range(scope));
    request.onsuccess = () => {
      const cursor = request.result;
      if (!cursor) return;
      // An explicitly recognized blank page is complete, just like native OCR.
      if (!cursor.value.partial && Array.isArray(cursor.value.lines))
        pages.add((cursor.key as [string, number])[1]);
      cursor.continue();
    };
    return () => pages;
  });
}

export function cacheInventory() {
  return access(false, (store) => {
    const books = new Map<string, { title: string; pages: number; bytes: number }>();
    const request = store.openCursor();
    request.onsuccess = () => {
      const cursor = request.result;
      if (!cursor) return;
      const [scope] = cursor.key as [string, number];
      const [key] = JSON.parse(scope) as [string];
      if ((key.startsWith('pdf-ocr:') || key.startsWith('pdf-ocr2:')) && libraryStorageKey(key) === scope) {
        const name = key.startsWith('pdf-ocr:') ? '早期缓存 · ' + key.slice(8) : cursor.value.title;
        const entry = books.get(scope) ?? { title: name || '未命名 PDF', pages: 0, bytes: 0 };
        entry.pages++;
        entry.bytes += new TextEncoder().encode(JSON.stringify(cursor.value)).length;
        books.set(scope, entry);
      }
      cursor.continue();
    };
    return () => [...books].map(([scope, summary]) => ({ scope, ...summary }));
  });
}
