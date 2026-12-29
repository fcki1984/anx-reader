import { Blob as NodeBlob } from 'node:buffer';
import { afterEach, expect, it, vi } from 'vitest';
import { bookHistory } from '../components/BookReadingHistory';
import { coverWidth } from '../components/ShelfAppearance';
import { api, libraryStorageKey } from '../api/client';
import type { CloudBook } from '../api/types';
import { embeddedCover } from '../utils/bookCover';
import { pageLabel } from '../utils/shelf';

const book = {
  bookKey: 'b',
  createTimeIso: '2025-03-01',
  format: 'fb2',
  filePath: 'file/book.fb2',
  fileSha256: 'v1',
} as CloudBook;
afterEach(() => {
  vi.unstubAllGlobals();
  localStorage.clear();
});
it('ranks by first valid positive day, ties by creation and key, independent of filters or shelf sort', () => {
  const books = [book, { ...book, bookKey: 'a' }, { ...book, bookKey: 'c', createTimeIso: '2025-02-01' }];
  const entries = [
    { bookKey: 'b', date: '2025-02-30', seconds: 16 },
    { bookKey: 'b', date: '2025-02-28', seconds: 0 },
    { bookKey: 'b', date: '2025-04-04T22:17:23-08:00', seconds: 2 },
    { bookKey: 'b', date: '2025-04-04', seconds: 61 },
    { bookKey: 'c', date: '2025-04-04', seconds: 17 },
    { bookKey: 'a', date: '2025-04-04', seconds: 23 },
    { bookKey: 'b', date: '2025-04-09', seconds: 42 },
    { bookKey: 'deleted', date: '2025-04-01', seconds: 10 },
  ];
  expect(bookHistory('b', entries, books)).toEqual({
    ordinal: 4,
    rows: [
      ['2025-04-09', 42],
      ['2025-04-04', 63],
    ],
  });
  expect(bookHistory('c', entries.reverse(), books.reverse()).ordinal).toBe(2);
  expect(bookHistory('none', entries, books)).toEqual({ ordinal: 0, rows: [] });
});
it('keeps target cover width local to the authenticated library and generation', async () => {
  localStorage.setItem(JSON.stringify(['bookCoverWidth', 'A', 'old']), '260');
  vi.stubGlobal(
    'fetch',
    vi.fn(async () => Response.json({ deviceId: 'web', libraryId: 'A', generation: 'now' })),
  );
  await api.me();
  expect(coverWidth()).toBe(120);
  for (const n of [80, 120, 260, 70, 133, 270]) {
    localStorage.setItem(libraryStorageKey('bookCoverWidth'), String(n));
    expect(coverWidth()).toBe([80, 120, 260].includes(n) ? n : 120);
  }
});
it('never follows external FB2 artwork and refuses changed originals', async () => {
  vi.stubGlobal('Blob', NodeBlob); // jsdom's Blob omits text() and arrayBuffer().
  const fetcher = vi.fn(
    async () =>
      new Response('<coverpage><image href="https://invalid.invalid/cover.png" /></coverpage>', {
        headers: { etag: '"v1"' },
      }),
  );
  vi.stubGlobal('fetch', fetcher);
  expect(await embeddedCover(book)).toBeNull();
  expect(fetcher).toHaveBeenCalledTimes(1);
  await expect(embeddedCover({ ...book, fileSha256: 'v2' })).rejects.toMatchObject({ status: 409 });
});
it('resume and detail show the actual page for comics and PDF', () => {
  expect(pageLabel({ ...book, format: 'cbz', lastReadPosition: 'cbz:1:3:7:0' })).toContain('3 / 7');
  expect(pageLabel({ ...book, format: 'pdf', lastReadPosition: 'pdf-page:8' })).toContain('8');
  expect(pageLabel({ ...book, format: 'cbz', lastReadPosition: '' })).toBe('');
});
it('displays the local chapter only for the exact saved position and edition', async () => {
  const saved = {
    ...book,
    lastReadPosition: 'epubcfi(/6/2)',
    readingPercentage: 0.1,
    chapterTitle: '第一章',
  };
  vi.stubGlobal(
    'fetch',
    vi.fn(async () =>
      Response.json({ ...saved, deviceId: 'web', progressHlc: '123', serverSeq: 1, libraryId: 'A', generation: 'now' }),
    ),
  );
  await api.me();
  await api.getBook(book.bookKey);
  await api.updateProgress(book.bookKey, {
    lastReadPosition: saved.lastReadPosition,
    readingPercentage: 0.1,
    chapterTitle: saved.chapterTitle,
  });
  expect(pageLabel(saved)).toContain('第一章');
  expect(pageLabel({ ...saved, fileSha256: 'v2' })).toBe('');
  expect(pageLabel({ ...saved, lastReadPosition: 'epubcfi(/6/4)' })).toBe('');
});
