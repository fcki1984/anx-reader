import { resetCloudState } from '../api/cloudState';
import { act } from 'react';
import { createRoot } from 'react-dom/client';
import { QueryClient, QueryClientProvider } from '@tanstack/react-query';
import { afterEach, expect, it, vi } from 'vitest';
import { api, libraryChangeEvent, sessionCheckEvent } from '../api/client';
import { BrowserFileCache } from '../components/BrowserFileCache';
import type { CloudBook } from '../api/types';
import { useSyncEvents } from '../api/useSyncEvents';
import { BookOpening, rememberOpenedBook } from '../reader/bookFile';
import { OpeningStatus } from '../reader/OpeningStatus';
import { clearReaderResources } from '../reader/readerResources';
import { enableRule } from '../reader/ruleSelection';
import { useReaderRules } from '../reader/useReaderRules';
import { acquireFont, discardRemovedFonts } from '../theme/fontResource';
import { cardFont } from '../components/ExcerptShareModalAssets';

const book = {
  bookKey: 'example',
  fileSha256: 'v1',
  filePath: 'file/book.epub',
  fileSizeBytes: 4,
  format: 'epub',
  isDeleted: false,
  hasFile: true,
} as CloudBook;
const body = (version = 'v1', bytes = 'abcd') => new Response(bytes, {
  headers: { etag: '"' + version + '"', 'content-length': String(bytes.length) },
});
const tick = () => new Promise((resolve) => setTimeout(resolve, 5));

afterEach(async () => {
  clearReaderResources();
  vi.useRealTimers();
  vi.restoreAllMocks();
  vi.stubGlobal('fetch', async () => Response.json({ ok: true }));
  await api.logout();
  vi.unstubAllGlobals();
  resetCloudState();
  localStorage.clear();
});

it('overlaps only the recent small edition with fresh metadata, transfers it once and keeps the CFI out of file requests', async () => {
  vi.stubGlobal('fetch', async (url: string) => Response.json(url === '/api/auth/logout' ? { ok: true } : { deviceId: 'web', libraryId: 'lib', generation: '1' }));
  await api.me();
  const response = body();
  const read = vi.spyOn(response, 'arrayBuffer');
  const blob = vi.spyOn(response, 'blob').mockRejectedValue(Error('simulated disk-backed Blob failure'));
  const fetcher = vi.fn(async (_url: string, _init: RequestInit) => response);
  vi.stubGlobal('fetch', fetcher);
  const first = new BookOpening(book.bookKey);
  const end = first.mount();
  await tick();
  expect(fetcher).not.toHaveBeenCalled();
  end();
  rememberOpenedBook(book);
  const next = new BookOpening(book.bookKey);
  const stop = next.mount();
  await tick();
  expect(fetcher).toHaveBeenCalledOnce();
  const [url, options] = fetcher.mock.calls[0];
  expect(url).toBe('/api/books/example/file/book.epub?v=v1&libraryId=lib&generation=1');
  expect(options).toMatchObject({ credentials: 'same-origin', cache: 'no-cache' });
  next.prepare({ ...book, lastReadPosition: 'epubcfi(/6/4)' });
  const result = await next.take(book, () => ({ fontName: 'book', fontPath: 'blob:ready' }));
  expect(result.file?.size).toBe(4);
  expect(result.file && result.font?.fontPath).toBe('blob:ready');
  expect(fetcher).toHaveBeenCalledOnce();
  expect(read).toHaveBeenCalledOnce();
  expect(blob).not.toHaveBeenCalled();
  stop();
});

it('drops an obsolete in-flight version, including a late body, without exposing it to the new edition', async () => {
  let reply!: (r: Response) => void;
  const old = new Promise<Response>((resolve) => { reply = resolve; });
  const fetcher = vi.fn((_url: string, _init: RequestInit) => old).mockReturnValueOnce(old)
    .mockResolvedValueOnce(body('v2', 'efgh'));
  vi.stubGlobal('fetch', fetcher);
  rememberOpenedBook(book);
  const opening = new BookOpening(book.bookKey);
  const stop = opening.mount();
  const reading = opening.take(book);
  await tick();
  const latest = await opening.take({ ...book, fileSha256: 'v2' });
  expect(fetcher.mock.calls[0][1].signal?.aborted).toBe(true);
  expect(fetcher.mock.calls[1][0]).toContain('?v=v2');
  expect(latest.file?.size).toBe(4);
  reply(body());
  expect((await reading).file).toBeUndefined();
  stop();
});

it('rejects unauthorized, deleted, mismatched and truncated files with no second download', async () => {
  const cases: Array<[Response, string]> = [
    [new Response('<html>proxy</html>', { status: 401 }), '检查连接'],
    [new Response('<html>proxy</html>', { status: 403 }), '检查连接'],
    [Response.json({ error: 'source_changed' }, { status: 409 }), '变化'],
    [Response.json({ error: 'file_not_found' }, { status: 404 }), '找不到'],
    [body('wrong'), '变化'],
    [new Response('x', { headers: { 'content-length': '4' } }), '不完整'],
  ];
  for (const [response, reason] of cases) {
    const fetcher = vi.fn().mockResolvedValue(response);
    vi.stubGlobal('fetch', fetcher);
    const opening = new BookOpening(book.bookKey);
    const stop = opening.mount();
    expect((await opening.take(book)).error).toContain(reason);
    expect(fetcher).toHaveBeenCalledOnce();
    stop();
  }
  const fetcher = vi.fn();
  vi.stubGlobal('fetch', fetcher);
  for (const unavailable of [{ ...book, isDeleted: true }, { ...book, hasFile: false }]) {
    const opening = new BookOpening(book.bookKey);
    const stop = opening.mount();
    expect((await opening.take(unavailable)).file).toBeUndefined();
    stop();
  }
  expect(fetcher).not.toHaveBeenCalled();
});

it('checks identity only for application errors in the current request, never gateway pages or stale replies', async () => {
  const session = vi.fn(), library = vi.fn();
  window.addEventListener(sessionCheckEvent, session);
  window.addEventListener(libraryChangeEvent, library);
  const opening = new BookOpening(book.bookKey);
  const stop = opening.mount();
  const fetcher = vi.fn();
  vi.stubGlobal('fetch', fetcher);
  try {
    for (const status of [401, 403, 409]) {
      fetcher.mockResolvedValueOnce(new Response('<html>gateway</html>', { status }));
      expect((await opening.take(book)).error).toContain('检查连接');
    }
    expect(session).not.toHaveBeenCalled();
    expect(library).not.toHaveBeenCalled();
    fetcher.mockResolvedValueOnce(Response.json({ error: 'unauthorized' }, { status: 401 }));
    expect((await opening.take(book)).error).toContain('登录');
    expect(session).toHaveBeenCalledOnce();
    fetcher.mockResolvedValueOnce(Response.json({ error: 'device_changed' }, { status: 409 }));
    expect((await opening.take(book)).error).toContain('设备');
    expect(session).toHaveBeenCalledTimes(2);
    fetcher.mockResolvedValueOnce(Response.json({ error: 'library_changed' }, { status: 409 }));
    expect((await opening.take(book)).error).toContain('书库');
    expect(library).toHaveBeenCalledOnce();
    let reply!: (r: Response) => void;
    fetcher.mockReturnValueOnce(new Promise<Response>((resolve) => { reply = resolve; }));
    const old = opening.take(book);
    await tick();
    opening.drop();
    reply(Response.json({ error: 'unauthorized' }, { status: 401 }));
    await old;
    expect(session).toHaveBeenCalledTimes(2);
  } finally {
    stop();
    window.removeEventListener(sessionCheckEvent, session);
    window.removeEventListener(libraryChangeEvent, library);
  }
});

it('does not prefetch old, unversioned, differently pinned, large or non-EPUB files and never buffers unbounded bodies', async () => {
  const fetcher = vi.fn();
  vi.stubGlobal('fetch', fetcher);
  for (const patch of [
    { format: 'pdf' }, { format: 'cbz' }, { fileSha256: '' }, { fileSizeBytes: null }, { fileSizeBytes: 17 * 1024 ** 2 },
  ]) {
    rememberOpenedBook({ ...book, ...patch });
    const opening = new BookOpening(book.bookKey);
    const stop = opening.mount();
    await Promise.resolve();
    stop();
  }
  rememberOpenedBook(book);
  const pinned = new BookOpening(book.bookKey, 'v2');
  const end = pinned.mount();
  await Promise.resolve();
  end();
  const clock = vi.spyOn(Date, 'now').mockReturnValue(Date.now() + 6 * 60_000);
  const opening = new BookOpening(book.bookKey);
  const stop = opening.mount();
  await Promise.resolve();
  clock.mockRestore();
  expect(fetcher).not.toHaveBeenCalled();
  for (const fileSizeBytes of [null, 4, 17 * 1024 ** 2]) {
    const response = new Response('abcd');
    const blob = vi.spyOn(response, 'blob');
    const bytes = vi.spyOn(response, 'arrayBuffer');
    fetcher.mockResolvedValueOnce(response);
    await opening.take({ ...book, fileSizeBytes });
    expect(blob).toHaveBeenCalledOnce();
    expect(bytes).not.toHaveBeenCalled();
  }
  stop();
});

it('does not buffer or prevalidate an 11 MiB EPUB on a 2 GB device', async () => {
  vi.stubGlobal('navigator', { deviceMemory: 2 });
  const expected = 11 * 1024 ** 2;
  const response = new Response('mock', { headers: { 'content-length': String(expected) } });
  const blob = vi.spyOn(response, 'blob').mockResolvedValue({ size: expected } as Blob);
  const bytes = vi.spyOn(response, 'arrayBuffer');
  const fetcher = vi.fn().mockResolvedValue(response);
  vi.stubGlobal('fetch', fetcher);
  const large = { ...book, fileSizeBytes: expected };
  rememberOpenedBook(large);
  const opening = new BookOpening(book.bookKey);
  const stop = opening.mount();
  await Promise.resolve();
  expect(fetcher).not.toHaveBeenCalled();
  expect((await opening.take(large)).file?.size).toBe(expected);
  expect(blob).toHaveBeenCalledOnce();
  expect(bytes).not.toHaveBeenCalled();
  stop();
});

it('cancels a discarded navigation before fetch, sharing one live read across a rapid frame remount', async () => {
  const fetcher = vi.fn(async () => body());
  vi.stubGlobal('fetch', fetcher);
  rememberOpenedBook(book);
  const abandoned = new BookOpening(book.bookKey);
  const close = abandoned.mount();
  close();
  await tick();
  expect(fetcher).not.toHaveBeenCalled();
  const live = new BookOpening(book.bookKey);
  const leave = live.mount();
  const [first, next] = await Promise.all([live.take(book), live.take(book)]);
  expect(first.file?.size).toBe(4);
  expect(next.file).toBe(first.file);
  expect(fetcher).toHaveBeenCalledOnce();
  leave();
});

it('cancels the request on close, clear and library changes, including in-flight validation', async () => {
  let generation = 'first';
  vi.stubGlobal('fetch', async (url: string) => Response.json(url === '/api/auth/logout' ? { ok: true } : { deviceId: 'web', libraryId: 'lib', generation }));
  await api.me();
  rememberOpenedBook(book);
  const request = new BookOpening(book.bookKey);
  generation = 'second';
  await api.logout();
  await api.me();
  const fetcher = vi.fn(async (_url: string, _init: RequestInit) => body());
  vi.stubGlobal('fetch', fetcher);
  const other = new BookOpening(book.bookKey);
  const end = other.mount();
  await Promise.resolve();
  expect(fetcher).not.toHaveBeenCalled();
  end();
  const old = request.mount();
  expect((await request.take(book)).file).toBeUndefined();
  old();
  rememberOpenedBook(book);
  for (const clear of [false, true]) {
    const opening = new BookOpening(book.bookKey);
    const stop = opening.mount();
    await tick();
    const signal = fetcher.mock.calls.at(-1)![1].signal!;
    if (clear) clearReaderResources();
    else stop();
    await Promise.resolve();
    expect(signal.aborted).toBe(true);
    expect((await opening.take(book)).file).toBeUndefined();
    stop();
  }
});

it('clears idle reads in Settings while a mounted book can finish and reflow at the same edition', async () => {
  vi.stubGlobal('isSecureContext', true);
  vi.stubGlobal('IS_REACT_ACT_ENVIRONMENT', true);
  const files = vi.fn(async (_url: string, _init: RequestInit) => body());
  vi.stubGlobal('fetch', (url: string, init: RequestInit) => url === '/api/browser/cache/clear'
    ? Promise.resolve(Response.json({ ok: true })) : files(url, init));
  const target = document.createElement('main');
  const root = createRoot(target);
  rememberOpenedBook(book);
  const opening = new BookOpening(book.bookKey);
  const stop = opening.mount();
  try {
    await act(async () => root.render(<BrowserFileCache />));
    expect(files).toHaveBeenCalledOnce();
    await act(async () => target.querySelector('button')!.click());
    expect(files.mock.calls[0][1].signal?.aborted).toBe(true);
    const another = new BookOpening(book.bookKey);
    const end = another.mount();
    await tick();
    expect(files).toHaveBeenCalledOnce();
    end();
    const current = opening.take(book);
    clearReaderResources('cache');
    expect((await current).file?.size).toBe(4);
    await act(async () => target.querySelector('button')!.click());
    expect((await opening.take(book)).file?.size).toBe(4);
    expect(files).toHaveBeenCalledTimes(3);
    clearReaderResources('session');
    expect((await opening.take(book)).file).toBeUndefined();
    expect(files).toHaveBeenCalledTimes(3);
  } finally {
    stop();
    await act(async () => root.unmount());
  }
});

it('shares a decode and installed font across UI, reader and excerpt card, evicting on replacement, clear and expiry', async () => {
  const restore = Object.getOwnPropertyDescriptor(document, 'fonts');
  const installed = new Set<FontFace>();
  Object.defineProperty(document, 'fonts', { configurable: true, value: installed });
  const load = vi.fn();
  vi.stubGlobal('FontFace', class {
    constructor(readonly family: string) {}
    async load() { load(); return this; }
  });
  const revoke = vi.fn();
  vi.stubGlobal('URL', { createObjectURL: vi.fn(() => 'blob:decoded'), revokeObjectURL: revoke });
  const fetcher = vi.fn(async () => body());
  vi.stubGlobal('fetch', fetcher);
  const source = '/api/assets/font/test.otf?v=v1&libraryId=demo&generation=1';
  const modal = new AbortController();
  try {
    const ui = acquireFont(source);
    const reader = acquireFont(source);
    const [ready, text, card] = await Promise.all([ui.loaded, reader.loaded, cardFont(source, modal.signal)]);
    ui.install();
    expect(card).toBe(ready.face);
    expect(text.url).toBe('blob:decoded');
    expect(fetcher).toHaveBeenCalledOnce();
    expect(load).toHaveBeenCalledOnce();
    expect(installed.size).toBe(1);
    modal.abort();
    expect(installed.size).toBe(1);
    ui.release();
    expect(installed.size).toBe(0);
    reader.release(true);
    const reopened = acquireFont(source);
    expect(await reopened.loaded).toBe(ready);
    reopened.release(true);
    expect(revoke).not.toHaveBeenCalled();
    discardRemovedFonts([{ url: source.replace('v=v1', 'v=v2') }]);
    expect(revoke).toHaveBeenCalledOnce();
    const afterReplace = acquireFont(source);
    await afterReplace.loaded;
    afterReplace.release(true);
    clearReaderResources('cache');
    expect(revoke).toHaveBeenCalledTimes(2);
    const afterClear = acquireFont(source);
    await afterClear.loaded;
    vi.useFakeTimers();
    afterClear.release(true);
    await vi.advanceTimersByTimeAsync(60_001);
    expect(revoke).toHaveBeenCalledTimes(3);
    expect(fetcher).toHaveBeenCalledTimes(3);
    const active = acquireFont(source);
    const display = await active.loaded;
    active.install();
    clearReaderResources('cache');
    expect(installed.has(display.face)).toBe(true);
    expect(revoke).toHaveBeenCalledTimes(3);
    const sharing = acquireFont(source);
    expect(await sharing.loaded).toBe(display);
    active.release();
    sharing.release(true);
    expect(revoke).toHaveBeenCalledTimes(4);
    const login = acquireFont(source);
    await login.loaded;
    login.install();
    clearReaderResources('session');
    expect(installed.size).toBe(0);
    expect(revoke).toHaveBeenCalledTimes(5);
    login.release();
  } finally {
    modal.abort();
    if (restore) Object.defineProperty(document, 'fonts', restore);
    else Reflect.deleteProperty(document, 'fonts');
  }
});

it('keeps waiting for a slow response while offering retry and return, without a false failure', async () => {
  vi.stubGlobal('IS_REACT_ACT_ENVIRONMENT', true);
  vi.useFakeTimers();
  const container = document.createElement('main');
  const root = createRoot(container);
  const retry = vi.fn();
  const leave = vi.fn();
  try {
    await act(async () => root.render(<OpeningStatus stage="正在读取书籍原件…" retry={retry} exit={{ label: '返回书架', leave }} />));
    expect(container.querySelector('button')).toBeNull();
    await act(async () => vi.advanceTimersByTimeAsync(40_000));
    expect(container.innerText || container.textContent).toContain('继续等待');
    expect(container.querySelector('[role=alert]')).toBeNull();
    for (const button of container.querySelectorAll('button')) button.click();
    expect(retry).toHaveBeenCalledOnce();
    expect(leave).toHaveBeenCalledOnce();
  } finally {
    await act(async () => root.unmount());
  }
});

it('skips empty chapter edits and keeps active rules through time writes, failed refreshes and reconnection', async () => {
  vi.stubGlobal('IS_REACT_ACT_ENVIRONMENT', true);
  let stream!: EventTarget;
  vi.stubGlobal('EventSource', class extends EventTarget {
    constructor() { super(); stream = this; }
    close() {}
  });
  vi.spyOn(api, 'me').mockResolvedValue({ libraryId: 'demo', generation: '1' } as Awaited<ReturnType<typeof api.me>>);
  const client = new QueryClient({ defaultOptions: { queries: { retry: false } } });
  const root = createRoot(document.createElement('main'));
  const definition = { id: 'one', data: { find: 'a', replacement: 'b', regex: false, book: null, translation: false } };
  const list = vi.spyOn(api, 'listReadingData').mockResolvedValue({ kind: 'replacements', items: [definition] });
  let result!: ReturnType<typeof useReaderRules>;
  function Listener() {
    useSyncEvents({ enabled: true });
    result = useReaderRules(book.bookKey);
    return null;
  }
  const sync = async (type: string, kind?: string) => {
    await act(async () => {
      stream.dispatchEvent(new MessageEvent('sync', { data: JSON.stringify({
        seq: 10, changes: [{ type, bookKey: book.bookKey, kind }],
      }) }));
      await tick();
    });
  };
  try {
    await act(async () => root.render(<QueryClientProvider client={client}><Listener /></QueryClientProvider>));
    expect(result.replaceText).toBe(false);
    expect(await result.edit(['raw text'])).toEqual([]);
    expect(list).not.toHaveBeenCalled();
    await act(async () => { enableRule('one', true); });
    await act(async () => { await tick(); });
    expect(result.replaceText).toBe(true);
    expect(list).toHaveBeenCalledOnce();
    const version = result.signature;
    const clock = vi.spyOn(Date, 'now').mockReturnValue(Date.now() + 61_000);
    await sync('reading_time.updated');
    await sync('note.updated');
    await sync('reading_data.updated', 'memories');
    expect(result.signature).toBe(version);
    expect(list).toHaveBeenCalledOnce();
    clock.mockRestore();
    list.mockRejectedValueOnce(Error('offline'));
    await sync('reading_data.updated', 'replacements');
    expect(result.signature).toBe(version);
    expect(result.warning).toContain('上次');
    expect(list).toHaveBeenCalledTimes(2);
    list.mockResolvedValue({ kind: 'replacements', items: [] });
    await act(async () => {
      stream.dispatchEvent(new Event('error'));
      stream.dispatchEvent(new Event('ready'));
      await tick();
    });
    expect(result.replaceText).toBe(false);
    expect(result.warning).toBe('');
    expect(list).toHaveBeenCalledTimes(3);
    await act(async () => { enableRule('one', false); });
    await sync('reading_data.updated', 'replacements');
    expect(list).toHaveBeenCalledTimes(3);
  } finally {
    await act(async () => root.unmount());
    client.clear();
  }
});
