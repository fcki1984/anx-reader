import { Blob as NodeBlob } from 'node:buffer';
import { afterEach, expect, it, vi } from 'vitest';
import { bookHistory } from '../components/BookReadingHistory';
import { coverWidth } from '../components/ShelfAppearance';
import { api, libraryStorageKey } from '../api/client';
import type { CloudBook } from '../api/types';
import { embeddedCover } from '../utils/bookCover';
import { importError, nativeBookName, originalDownload, pageLabel } from '../utils/shelf';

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
it('applies cloud cover width without importing even the current library’s old browser value', () => {
  localStorage.setItem(libraryStorageKey('bookCoverWidth'), '260');
  expect(coverWidth()).toBe(120);
  for (const n of [80, 120, 260, 70, 133, 270])
    expect(coverWidth(n)).toBe([80, 120, 260].includes(n) ? n : 120);
  expect(coverWidth('210')).toBe(120);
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

it('keeps archive suffixes and the original format when downloading for re-import', () => {
  const archive = originalDownload({ ...book, filePath: '目录/书.Fb2.ZIP' }, '旧书');
  expect(archive).toEqual({ fileName: '旧书.fb2.zip', mimeType: 'application/zip' });
  expect(importError(archive.fileName, 'book')).toBe('');
  const converted = originalDownload({ ...book, convertedFromTxt: true, filePath: 'book.epub' }, '原书');
  expect(converted).toEqual({ fileName: '原书.txt', mimeType: 'text/plain' });
  const md = originalDownload({ ...book, format: 'markdown', filePath: 'book.Markdown' }, '文章');
  expect(md.fileName).toBe('文章.markdown');
  expect(nativeBookName(md.fileName)).toBe('文章.md');
});

it('prepares only the exported copy name for the existing mobile and desktop save dialog', () => {
  expect(nativeBookName('卷一/卷二\\正文\n.epub')).toBe('卷一_卷二_正文_.epub');
  for (const title of ['长书名'.repeat(90), 'x'.repeat(300), '📘'.repeat(300)]) {
    const name = nativeBookName(title + '.fb2.zip');
    expect(name).toMatch(/\.fb2\.zip$/);
    expect(name.length).toBeLessThanOrEqual(240);
    expect(new TextEncoder().encode(name).length).toBeLessThanOrEqual(255);
    expect(new TextDecoder().decode(new TextEncoder().encode(name))).toBe(name);
  }
});
