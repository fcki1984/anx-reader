import { act } from 'react';
import { createRoot } from 'react-dom/client';
import { afterEach, expect, it, vi } from 'vitest';
import { api, bookCoverUrl, bookFileUrl, libraryStorageKey } from '../api/client';
import type { CloudBook } from '../api/types';
import { BrowserFileCache } from '../components/BrowserFileCache';
import { openPdfFile } from '../reader/pdfBlocks';
import { readPdfText, waitForPdf } from '../reader/pdfData';
import { cloudFontUrl, fetchFont } from '../theme/fonts';
import { DEFAULT_READER_STYLE, toFoliateStylePayload } from '../reader/readerStyle';

const documentStub = vi.hoisted(() => ({
  start: vi.fn(),
  stop: vi.fn(),
  terminate: vi.fn(),
  receive: vi.fn(),
}));

vi.mock('pdfjs-dist/legacy/build/pdf.mjs', () => ({
  getDocument: documentStub.start,
  PDFWorker: class {
    destroy = documentStub.terminate;
  },
  PDFDataRangeTransport: class {
    onDataRange = documentStub.receive;
    constructor(
      public length: number,
      public initialData: Uint8Array | null,
    ) {}
  },
}));

const size = 65536;
const edition = {
  bookKey: 'key/1',
  filePath: 'file/two.pdf',
  fileSha256: 'edition',
  fileSizeBytes: size * 2 + 11,
  coverSha256: 'art',
} as CloudBook;
const asUrl = (path: string) => new URL(path, location.origin);

afterEach(async () => {
  vi.stubGlobal('fetch', async () => Response.json({ ok: true }));
  await api.logout();
  vi.unstubAllGlobals();
  vi.clearAllMocks();
  localStorage.clear();
});

it('shares a shelf thumbnail across search results and pins each edition and day/night paper', async () => {
  vi.stubGlobal('fetch', async () => Response.json({ deviceId: 'web', libraryId: 'lib', generation: 'g' }));
  await api.me();
  const cover = bookCoverUrl(edition);
  expect(bookCoverUrl({ bookKey: edition.bookKey, coverSha256: edition.coverSha256 })).toBe(cover);
  expect(asUrl(cover).searchParams.get('variant')).toBe('thumb');
  expect(bookCoverUrl({ ...edition, coverSha256: 'other' })).not.toBe(cover);
  const papers = [false, true].map((isDark) =>
    String(
      toFoliateStylePayload(
        {
          ...DEFAULT_READER_STYLE,
          autoAdjustReadingTheme: true,
          bgimg: 'paper.jpg',
          nightImage: 'night.jpg',
          bgimgVersion: 'day',
          nightImageVersion: 'night',
        },
        { isDark, ink: '#000', paper: '#fff', reduceMotion: false },
      ).backgroundImage,
    ),
  );
  const media = [cover, bookFileUrl(edition), ...papers].map(asUrl);
  expect(media.map((u) => u.searchParams.get('v'))).toEqual(['art', 'edition', 'day', 'night']);
  expect(media[1].pathname).toBe('/api/books/key%2F1/file/two.pdf');
  for (const url of media) {
    expect(url.searchParams.get('libraryId')).toBe('lib');
    expect(url.searchParams.get('generation')).toBe('g');
  }
});

it('revalidates private fonts without bypassing browser caching or fetching a cancelled selection', async () => {
  const request = vi.fn(async (_url: string, _init: RequestInit) => new Response('font'));
  vi.stubGlobal('fetch', request);
  const local = '/excerpt-card/bundled.otf';
  const remote = cloudFontUrl('custom face.otf', 'sha');
  const controller = new AbortController();
  const { signal } = controller;
  await fetchFont(remote, signal);
  await fetchFont(local, signal);
  expect(request.mock.calls[0]).toEqual([remote, { credentials: 'same-origin', cache: 'no-cache', signal }]);
  expect(request.mock.calls[1]).toEqual([local, { credentials: 'same-origin', cache: 'default', signal }]);
  const cancelled = fetchFont(remote, signal);
  controller.abort();
  await expect(cancelled).rejects.toMatchObject({ name: 'AbortError' });
  expect(request).toHaveBeenCalledTimes(2);
});

it('does not request unversioned cloud paper while resolving a locally remembered filename', () => {
  const options = { paper: '#fff', ink: '#000', reduceMotion: false };
  const draft = { ...DEFAULT_READER_STYLE, bgimg: 'paper.jpg', bgimgVersion: null };
  expect(toFoliateStylePayload(draft, options).backgroundImage).toBe('none');
  expect(toFoliateStylePayload({ ...draft, bgimg: 'assets:paper.jpg' }, options).backgroundImage).toContain(
    '/reader-paper/paper.jpg',
  );
});

it('does not start a PDF download for a view that immediately unmounts', async () => {
  const fetcher = vi.fn();
  vi.stubGlobal('fetch', fetcher);
  const task = openPdfFile(edition);
  const rejected = expect(task.promise).rejects.toMatchObject({ name: 'AbortError' });
  await task.destroy();
  await rejected;
  expect(fetcher).not.toHaveBeenCalled();
  expect(documentStub.start).not.toHaveBeenCalled();
});

it('sends only an authenticated HTTP-cache clear request and preserves unsent reading data', async () => {
  const request = vi.fn(async (_url: string, _init: RequestInit) =>
    Response.json({ deviceId: 'web', libraryId: 'lib', generation: 'g' }),
  );
  vi.stubGlobal('fetch', request);
  vi.stubGlobal('IS_REACT_ACT_ENVIRONMENT', true);
  vi.stubGlobal('isSecureContext', true);
  await api.me();
  const key = libraryStorageKey('reading.outbox.v1') + ':item';
  localStorage.setItem(key, 'unsent');
  const target = document.createElement('main');
  const root = createRoot(target);
  try {
    await act(async () => root.render(<BrowserFileCache />));
    await act(async () => target.querySelector('button')!.click());
    const [url, init] = request.mock.calls[1];
    expect(url).toBe('/api/browser/cache/clear');
    expect(init).toMatchObject({ method: 'POST', credentials: 'include' });
    const headers = new Headers(init.headers);
    expect(headers.get('X-Anx-Client')).toBe('web');
    expect(headers.get('X-Anx-Library')).toBe('lib');
    expect(headers.get('X-Anx-Generation')).toBe('g');
    expect(localStorage.getItem(key)).toBe('unsent');
    expect(target.textContent).toContain('已向浏览器发送清理请求');
  } finally {
    await act(async () => root.unmount());
  }
});

it('loads only PDF.js requested blocks, keeping the opening scope through a session change', async () => {
  let generation = 'first';
  const fetcher = vi.fn(async (path: string) => {
    if (path === '/api/auth/logout') return Response.json({ ok: true });
    if (path.startsWith('/api/auth/')) return Response.json({ deviceId: 'web', libraryId: 'lib', generation });
    const index = Number(asUrl(path).pathname.split('/').pop());
    const end = Math.min(edition.fileSizeBytes!, (index + 1) * size);
    const data = new Uint8Array(end - index * size).fill(index);
    return new Response(data, { headers: { etag: `"edition-${index * size}-${end}"` } });
  });
  vi.stubGlobal('fetch', fetcher);
  await api.me();
  documentStub.start.mockReturnValue({ promise: Promise.resolve({}), destroy: documentStub.stop });
  const task = openPdfFile(edition);
  await task.promise;
  try {
    const options = documentStub.start.mock.calls[0][0];
    expect(options).toMatchObject({ rangeChunkSize: size, disableAutoFetch: true, disableStream: true });
    expect(options.url).toBeUndefined();
    expect(options.range.initialData.byteLength).toBe(size);
    expect(fetcher.mock.calls.filter(([url]) => url.includes('/block/'))).toHaveLength(1);
    await api.logout();
    generation = 'second';
    await api.me();
    options.range.requestDataRange(size, edition.fileSizeBytes);
    await vi.waitFor(() => expect(documentStub.receive).toHaveBeenCalledOnce());
    const [begin, data] = documentStub.receive.mock.calls[0];
    expect([begin, data.length, data[0], data[size]]).toEqual([size, size + 11, 1, 2]);
    const requests = fetcher.mock.calls.filter(([url]) => url.includes('/block/')).map(([url]) => asUrl(url));
    expect(requests.map((url) => url.pathname)).toEqual([0, 1, 2].map((i) => '/api/pdf/key%2F1/block/' + i));
    for (const url of requests) {
      expect(url.searchParams.get('generation')).toBe('first');
      expect(url.searchParams.get('v')).toBe('edition');
    }
  } finally {
    await task.destroy();
  }
  expect(documentStub.stop).toHaveBeenCalledOnce();
});

it('rejects a stale or truncated block before starting the PDF worker', async () => {
  for (const response of [
    new Response(null, { status: 409 }),
    new Response('wrong', { headers: { etag: '"other-0-65536"' } }),
    new Response('short', { headers: { etag: '"edition-0-65536"' } }),
  ]) {
    vi.stubGlobal('fetch', async () => response);
    const task = openPdfFile(edition);
    await expect(task.promise).rejects.toThrow('PDF');
    await task.destroy();
  }
  expect(documentStub.start).not.toHaveBeenCalled();
});

it('stops the waiting worker once if a later range is denied or cancelled', async () => {
  for (const cancel of [false, true]) {
    const fetcher = vi
      .fn()
      .mockResolvedValueOnce(new Response(new Uint8Array(size), { headers: { etag: '"edition-0-65536"' } }))
      .mockResolvedValueOnce(new Response(null, { status: 409 }));
    vi.stubGlobal('fetch', fetcher);
    documentStub.start.mockReturnValue({ promise: new Promise(() => {}), destroy: documentStub.stop });
    const task = openPdfFile(edition);
    await vi.waitFor(() => expect(documentStub.start).toHaveBeenCalledOnce());
    const pending = expect(task.promise).rejects;
    if (cancel) {
      const aborted = pending.toMatchObject({ name: 'AbortError' });
      await task.destroy();
      await aborted;
    } else {
      documentStub.start.mock.calls[0][0].range.requestDataRange(size, size * 2);
      await pending.toThrow('已更新');
    }
    await task.destroy();
    expect(documentStub.terminate).toHaveBeenCalledOnce();
    expect(documentStub.stop).not.toHaveBeenCalled();
    vi.clearAllMocks();
  }
});

it('rejects pending and subsequent reads if a later page changes after the PDF opened', async () => {
  const fetcher = vi
    .fn()
    .mockResolvedValueOnce(new Response(new Uint8Array(size), { headers: { etag: '"edition-0-65536"' } }))
    .mockResolvedValueOnce(new Response(null, { status: 409 }));
  vi.stubGlobal('fetch', fetcher);
  const doc = { getPage: () => Promise.resolve({ getTextContent: () => new Promise(() => {}) }) };
  documentStub.start.mockReturnValue({ promise: Promise.resolve(doc), destroy: documentStub.stop });
  const task = openPdfFile(edition);
  const pdf = await task.promise;
  const text = expect(readPdfText(pdf, 2)).rejects.toThrow('已更新');
  const render = expect(waitForPdf(pdf, new Promise(() => {}))).rejects.toThrow('已更新');
  documentStub.start.mock.calls[0][0].range.requestDataRange(size, size * 2);
  await Promise.all([text, render]);
  await expect(readPdfText(pdf, 2)).rejects.toThrow('已更新');
  await task.destroy();
  expect(documentStub.stop).toHaveBeenCalledOnce();
  expect(documentStub.terminate).toHaveBeenCalledOnce();
});
