import { act } from 'react';
import { createRoot } from 'react-dom/client';
import { afterEach, expect, it, vi } from 'vitest';
import { api, outbox, shelfChapter } from '../api/client';
import { endCloudVisit, resumeCloud } from '../api/cloudConnection';
import { resetCloudState } from '../api/cloudState';
import { readingOutbox, resolvedProgressEvent } from '../api/readingOutbox';
import type { CloudBook, CloudNote } from '../api/types';
import { readingState } from '../api/readingState';
import { useReadingClock } from '../reader/useReadingClock';

const first = '1'.repeat(64);
const replacement = '2'.repeat(64);
const start = { fileSha256: first, lastReadPosition: 'old', readingPercentage: 0.1, progressHlc: 'v1', serverSeq: 1 };
const remote = { lastReadPosition: 'remote', readingPercentage: 0.7, progressHlc: 'v2', serverSeq: 2 };
const turn = { lastReadPosition: 'local', readingPercentage: 0.4 };
const edition = { ...remote, fileSha256: replacement };
const mark = { type: 'highlight', content: '引用', color: 'EE0000', cfi: 'epubcfi(/6/4)', chapter: '章节' };
const note = { ...mark, bookKey: 'b', noteKey: 'n', serverSeq: 4 } as CloudNote;

afterEach(() => {
  vi.useRealTimers();
  vi.restoreAllMocks();
  vi.unstubAllGlobals();
  resetCloudState();
  resumeCloud();
  endCloudVisit();
  localStorage.clear();
});

it('sends the reader edition after a fresh metadata lookup, even for delayed and converted writes', async () => {
  const writes: [string, string, Record<string, unknown>][] = [];
  let latest = start;
  vi.stubGlobal('fetch', vi.fn(async (url: string, init: RequestInit) => {
    if (url.endsWith('/me')) return Response.json({ deviceId: 'web', libraryId: 'editions', generation: '1' });
    if (url === '/api/books/b') return Response.json({ ...latest, bookKey: 'b' });
    const body = JSON.parse(String(init.body));
    writes.push([url, init.method!, body]);
    if (url.endsWith('/progress')) return Response.json({ ...start, ...turn, progressHlc: 'mine', serverSeq: 3 });
    if (url.endsWith('/opened')) return Response.json({ lastReadAtIso: new Date().toISOString() });
    if (url.endsWith('/reading-time')) return Response.json({ ok: true, seq: 4, totalReadingSeconds: 6 });
    return Response.json(note);
  }));
  await api.me();
  const book = await api.getBook('b');
  const leave = outbox.trackReading('b', book);
  const fileSha256 = book.fileSha256!;
  latest = edition;
  const other = await api.getBook('b');
  expect(other.fileSha256).toBe(replacement);
  expect(outbox.pending()).toEqual([]);
  await api.recordReadingOpen('b', fileSha256);
  await api.addReadingTime('b', { fileSha256, date: '2026-03-01', deltaSeconds: 6 });
  await api.updateProgress('b', { ...turn, fileSha256, chapterTitle: '旧书章节' });
  await api.createNote('b', { ...mark, fileSha256, type: 'bookmark' });
  await api.createNote('b', { ...mark, fileSha256, color: '008800' }, [note]);
  await api.updateNote('n', { bookKey: 'b', fileSha256, readerNote: '手记' }, 4, [note]);
  await api.resolveNoteConflict('n', { fileSha256, readerNote: '合并', serverSeq: 4 });
  expect(writes.map(([url, method]) => [url, method])).toEqual([
    ['/api/books/b/opened', 'POST'], ['/api/books/b/reading-time', 'POST'], ['/api/books/b/progress', 'PATCH'],
    ['/api/books/b/notes', 'POST'], ['/api/notes/n', 'PUT'], ['/api/notes/n', 'PUT'],
    ['/api/notes/n/resolve-conflict', 'POST'],
  ]);
  for (const [, , body] of writes) expect(body.fileSha256).toBe(first);
  expect(shelfChapter({ ...other, ...turn })).toBe('');
  leave();
  writes.length = 0;
  await api.recordReadingOpen('b');
  await api.addReadingTime('b', { date: '2026-03-01', deltaSeconds: 6 });
  await api.updateProgress('b', turn);
  await api.createNote('b', mark);
  await api.createNote('b', { ...mark, color: 'EE1111' }, [note]);
  expect(writes).toHaveLength(5);
  for (const [, , body] of writes) expect(body).not.toHaveProperty('fileSha256');
});

it('pins each foreground clock including its closing checkpoint to the edition that was displayed', async () => {
  vi.stubGlobal('IS_REACT_ACT_ENVIRONMENT', true);
  vi.useFakeTimers();
  vi.spyOn(document, 'hasFocus').mockReturnValue(true);
  const open = vi.spyOn(api, 'recordReadingOpen').mockResolvedValue(undefined);
  const time = vi.spyOn(api, 'addReadingTime').mockResolvedValue(undefined);
  function Clock({ sha }: { sha: string }) {
    useReadingClock('same-key', true, () => {}, undefined, sha);
    return null;
  }
  const root = createRoot(document.createElement('main'));
  await act(async () => root.render(<Clock sha={first} />));
  await vi.advanceTimersByTimeAsync(6100);
  await act(async () => root.render(<Clock sha={replacement} />));
  await vi.advanceTimersByTimeAsync(7100);
  await act(async () => root.unmount());
  expect(open.mock.calls).toEqual([['same-key', first], ['same-key', replacement]]);
  expect(time.mock.calls.map(([, p]) => [p.deltaSeconds, p.fileSha256])).toEqual([[6, first], [7, replacement]]);
});

it('keeps the active digest when an SSE move arrives before any local PATCH', async () => {
  const send = vi.fn(async (_url: string, _init: RequestInit) =>
    ({ ...turn, fileSha256: first, progressHlc: 'v3', serverSeq: 3 }));
  const queue = readingOutbox(() => 'session', send);
  queue.trackReading('b', start);
  queue.markPosition('b', turn);
  queue.observeProgress('b', remote);
  expect(queue.pending()[0].body).toMatchObject({ ...turn, fileSha256: first });
  await queue.resolveProgress(queue.pending()[0], 'local');
  expect(JSON.parse(String(send.mock.calls[0][1].body))).toMatchObject({
    ...turn, fileSha256: first, resolveProgressHlc: 'v2',
  });
  expect(queue.pending()).toEqual([]);
});

it('never applies a different edition returned while choosing a cloud position', async () => {
  const send = vi.fn(async () => edition);
  const queue = readingOutbox(() => 'session', send);
  const resolved = vi.fn();
  window.addEventListener(resolvedProgressEvent, resolved);
  try {
    queue.trackReading('b', start);
    queue.observeProgress('b', remote);
    await expect(queue.resolveProgress(queue.pending()[0], 'cloud')).rejects.toThrow('原件版本');
    expect(resolved).not.toHaveBeenCalled();
    expect(queue.pending()).toEqual([]);
  } finally {
    window.removeEventListener(resolvedProgressEvent, resolved);
  }
});

it('does not coalesce an old in-flight PATCH with a new reader or carry the old choice forward', async () => {
  let release!: () => void;
  const gate = new Promise<void>(resolve => { release = resolve; });
  const receive = vi.fn();
  const send = vi.fn(async (_url: string, init: RequestInit) => {
    const body = JSON.parse(String(init.body));
    if (body.fileSha256 === first) {
      await gate;
      return { ...start, progressHlc: 'late', serverSeq: 9 };
    }
    return { ...edition, ...body, progressHlc: 'next', serverSeq: 3 };
  });
  const queue = readingOutbox(() => 'session', send, receive);
  queue.trackReading('b', start);
  const old = queue.updateProgress('b', { ...turn, fileSha256: first });
  queue.observeProgress('b', remote);
  expect(queue.pending()).toHaveLength(1);
  queue.trackReading('b', edition);
  expect(queue.pending()).toEqual([]);
  const fresh = queue.updateProgress('b', { ...turn, fileSha256: replacement });
  expect(send).toHaveBeenCalledTimes(2);
  release();
  expect(await old).toBe(false);
  expect(await fresh).toBe(true);
  expect(receive).toHaveBeenCalledExactlyOnceWith('b', expect.objectContaining({ fileSha256: replacement }));
  await expect(queue.updateProgress('b', { ...turn, fileSha256: first })).rejects.toMatchObject({ name: 'AbortError' });
  expect(send).toHaveBeenCalledTimes(2);
  expect(queue.pending()).toEqual([]);
});

it('projects an SSE receipt only onto matching metadata, retaining legacy progress-only events', () => {
  const cache = readingState(() => 'session');
  const book = { ...start, bookKey: 'b' } as CloudBook;
  cache.confirm('b', edition);
  expect(cache.view()(book)).toMatchObject(start);
  expect(cache.view()({ ...book, fileSha256: replacement })).toMatchObject(edition);
  cache.confirm('b', { ...remote, serverSeq: 3 });
  expect(cache.view()(book)).toMatchObject({ ...remote, fileSha256: first, serverSeq: 3 });
});

it('does not retry, rebase or switch the book after a late progress write is rejected', async () => {
  const receive = vi.fn();
  const rejected = { status: 409, code: 'book_changed' };
  const send = vi.fn(async (_url: string, _init: RequestInit) => { throw rejected; });
  const queue = readingOutbox(() => 'session', send, receive);
  queue.trackReading('b', start);
  await expect(queue.updateProgress('b', { ...turn, fileSha256: first })).rejects.toBe(rejected);
  expect(send).toHaveBeenCalledTimes(1);
  expect(JSON.parse(String(send.mock.calls[0][1].body))).toMatchObject({ ...turn, fileSha256: first });
  expect(receive).not.toHaveBeenCalled();
  expect(queue.pending()).toEqual([]);
  expect(queue.connected()).toBe(true);
});

it('retires only the rejected local choice when the original has just changed', async () => {
  const rejected = { status: 409, code: 'book_changed' };
  const send = vi.fn(async () => { throw rejected; });
  const queue = readingOutbox(() => 'session', send);
  queue.trackReading('b', start);
  queue.observeProgress('b', remote);
  const stale = queue.pending()[0];
  await expect(queue.resolveProgress(stale, 'local')).rejects.toBe(rejected);
  expect(queue.pending()).toEqual([]);
  await queue.resolveProgress(stale, 'local');
  expect(send).toHaveBeenCalledTimes(1);
});

it('a late rejection cannot dismiss a new edition’s own progress choice', async () => {
  let reject!: (error: unknown) => void;
  const gate = new Promise<never>((_, fail) => { reject = fail; });
  const queue = readingOutbox(() => 'session', () => gate);
  queue.trackReading('b', start);
  queue.observeProgress('b', remote);
  const old = queue.resolveProgress(queue.pending()[0], 'local');
  queue.trackReading('b', edition);
  queue.observeProgress('b', { ...edition, ...turn, progressHlc: 'v3', serverSeq: 3 });
  const fresh = queue.pending()[0];
  expect(fresh.body?.fileSha256).toBe(replacement);
  reject({ status: 409, code: 'book_changed' });
  await expect(old).rejects.toMatchObject({ status: 409 });
  expect(queue.pending()).toEqual([fresh]);
});
