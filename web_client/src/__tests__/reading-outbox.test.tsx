import React, { act } from 'react';
import { createRoot } from 'react-dom/client';
import { afterEach, expect, it, vi } from 'vitest';
import { noteReceiptEvent, readingOutbox, type ReadingWrite } from '../api/readingOutbox';
import { api, outbox, shelfChapter } from '../api/client';
import { resetCloudState } from '../api/cloudState';
import type { CloudBook, CloudNote } from '../api/types';
import { useReadingClock } from '../reader/useReadingClock';

import { endCloudVisit, resumeCloud } from '../api/cloudConnection';

afterEach(() => {
  vi.useRealTimers();
  vi.restoreAllMocks();
  vi.unstubAllGlobals();
  localStorage.clear();
  resetCloudState();
  resumeCloud();
  endCloudVisit();
});
const thought = { kind: 'notes', key: 'id/a', body: { readerNote: '草稿', type: 'thought' } } as const;
const progress = {
  kind: 'progress',
  key: 'id/a',
  body: { lastReadPosition: 'first', readingPercentage: 0.1 },
} as const;
const cases: ReadingWrite[] = [
  thought,
  { kind: 'notes', key: 'id/a', body: { type: 'bookmark' } },
  { kind: 'notes', key: 'id/a', body: { type: 'highlight' } },
  { kind: 'edit', key: 'note', base: 7, body: { readerNote: '新文字' } },
  { kind: 'delete', key: 'note', base: 7 },
  { kind: 'remove-mark', key: 'note', base: 7 },
  { kind: 'opened', key: 'id/a', body: { readAt: '2026-03-01T10:00:00Z' } },
  { kind: 'reading-time', key: 'id/a', body: { date: '2026-03-01', deltaSeconds: 8 } },
  progress,
];

it('does not read old browser writes, accept offline edits or replay them on reconnect', async () => {
  vi.useFakeTimers();
  localStorage.setItem('reading.outbox.v1:old', JSON.stringify(thought));
  const read = vi.spyOn(Storage.prototype, 'getItem');
  const write = vi.spyOn(Storage.prototype, 'setItem');
  const send = vi.fn();
  const writer = readingOutbox(() => 'reading.outbox.v1', send);
  const online = vi.spyOn(navigator, 'onLine', 'get').mockReturnValue(false);
  for (const action of cases) await expect(writer.save(action)).rejects.toThrow('未提交');
  online.mockReturnValue(true);
  window.dispatchEvent(new Event('online'));
  window.dispatchEvent(new Event('focus'));
  document.dispatchEvent(new Event('visibilitychange'));
  await vi.advanceTimersByTimeAsync(65000);
  expect(writer.pending()).toEqual([]);
  expect(send).not.toHaveBeenCalled();
  expect(read).not.toHaveBeenCalled();
  expect(write).not.toHaveBeenCalled();
});

it.each(cases)(
  'rejects a lost $kind receipt and never resends, including after re-opening',
  async (action) => {
    const send = vi.fn(async () => {
      throw TypeError('response lost');
    });
    const a = readingOutbox(() => 'cloud', send);
    await expect(a.save(action)).rejects.toThrow('response lost');
    expect(a.pending()).toEqual([]);
    resumeCloud();
    window.dispatchEvent(new Event('online'));
    expect(readingOutbox(() => 'cloud', send).pending()).toEqual([]);
    expect(send).toHaveBeenCalledTimes(1);
    expect(localStorage.length).toBe(0);
  },
);

it('cancels the undo window on disconnect; reconnecting before its deadline never commits', async () => {
  vi.useFakeTimers();
  const send = vi.fn();
  const writer = readingOutbox(() => 'connected', send);
  const result = expect(
    writer.save({ kind: 'edit', key: 'note', base: 7, original: { isThought: true } as CloudNote, body: { readerNote: 'edit' } }),
  ).rejects.toThrow('已取消');
  expect(writer.pending()).toHaveLength(1);
  await vi.advanceTimersByTimeAsync(9000);
  endCloudVisit();
  await result;
  window.dispatchEvent(new Event('online'));
  await vi.advanceTimersByTimeAsync(65000);
  expect(send).not.toHaveBeenCalled();
  expect(localStorage.length).toBe(0);
  expect(writer.pending()).toEqual([]);
});

it('discards a late receipt after reconnecting to the same library and cancels unsent turns', async () => {
  let release!: () => void;
  const gate = new Promise<void>((done) => {
    release = done;
  });
  const send = vi.fn(async () => {
    await gate;
    return { ...progress.body, progressHlc: 'old', serverSeq: 5 };
  });
  const receive = vi.fn();
  const writer = readingOutbox(() => 'same', send, receive);
  const first = writer.save(progress);
  const second = writer.save({ ...progress, body: { ...progress.body, lastReadPosition: 'second' } });
  endCloudVisit();
  release();
  const results = await Promise.allSettled([first, second]);
  expect(results.map((r) => r.status)).toEqual(['rejected', 'rejected']);
  expect(receive).not.toHaveBeenCalled();
  expect(send).toHaveBeenCalledTimes(1);
  expect(writer.pending()).toEqual([]);
});

it('rejects wrong or absent acknowledgements without a fake note receipt', async () => {
  const receive = vi.fn();
  window.addEventListener(noteReceiptEvent, receive);
  const send = vi.fn(async () => ({}));
  const writer = readingOutbox(() => 'cloud', send, receive);
  try {
    for (const action of cases) await expect(writer.save(action)).rejects.toThrow('未确认');
    expect(receive).not.toHaveBeenCalled();
    expect(writer.pending()).toEqual([]);
  } finally {
    window.removeEventListener(noteReceiptEvent, receive);
  }
});

it('writes an exact chapter label only after an authoritative receipt and uses server-adjusted time', async () => {
  vi.useFakeTimers();
  vi.setSystemTime(new Date('2026-01-01T10:00:00Z'));
  const serverTimeMs = Date.parse('2026-01-01T12:00:00Z');
  const book = {
    bookKey: 'id/a',
    fileSha256: 'digest',
    lastReadPosition: 'first',
    progressHlc: 'v1',
    readingPercentage: 0.1,
    serverSeq: 1,
  } as CloudBook;
  let release!: () => void;
  const gate = new Promise<void>((done) => {
    release = done;
  });
  const network = vi.fn(async (url: string, init: RequestInit) => {
    if (url.endsWith('/me'))
      return Response.json({ deviceId: 'web', libraryId: 'test', generation: '1', serverTimeMs });
    if (url.endsWith('/progress')) {
      expect(JSON.parse(String(init.body)).readAt).toBe(new Date(serverTimeMs).toISOString());
      await gate;
      return Response.json({ ...book, progressHlc: 'v2', serverSeq: 2 });
    }
    return Response.json(book);
  });
  vi.stubGlobal('fetch', network);
  await api.me();
  await api.getBook(book.bookKey);
  const chapterTitle = '第一章'.repeat(160) + '末字';
  const change = api.updateProgress(book.bookKey, { ...progress.body, chapterTitle });
  expect(shelfChapter(book)).toBe('');
  release();
  await change;
  expect(shelfChapter(book)).toBe(chapterTitle);
  expect(shelfChapter({ ...book, lastReadPosition: 'other' })).toBe('');
  expect(shelfChapter({ ...book, fileSha256: 'replacement' })).toBe('');
  expect(localStorage.length).toBe(0);
  expect(outbox.pending()).toEqual([]);
});

it('counts short visits by local day and closes each interval once', async () => {
  vi.stubGlobal('IS_REACT_ACT_ENVIRONMENT', true);
  vi.useFakeTimers();
  vi.setSystemTime(new Date(2026, 1, 1, 23, 59, 53));
  vi.spyOn(document, 'hasFocus').mockReturnValue(true);
  vi.spyOn(api, 'recordReadingOpen').mockResolvedValue();
  const send = vi.spyOn(api, 'addReadingTime').mockResolvedValue();
  const root = createRoot(document.createElement('div'));
  function Clock() {
    useReadingClock('book', true, () => {});
    return null;
  }
  await act(async () => root.render(<Clock />));
  vi.advanceTimersByTime(4000);
  window.dispatchEvent(new Event('pagehide'));
  expect(send).toHaveBeenCalledTimes(1);
  window.dispatchEvent(new Event('pageshow'));
  vi.advanceTimersByTime(6000);
  window.dispatchEvent(new Event('pagehide'));
  await act(async () => root.unmount());
  expect(send.mock.calls).toEqual([
    ['book', { date: '2026-02-01', deltaSeconds: 4 }],
    ['book', { date: '2026-02-01', deltaSeconds: 3 }],
    ['book', { date: '2026-02-02', deltaSeconds: 3 }],
  ]);
});

it('stops on an explicit session change without carrying a tail into the next login', async () => {
  vi.stubGlobal('IS_REACT_ACT_ENVIRONMENT', true);
  vi.useFakeTimers();
  vi.spyOn(document, 'hasFocus').mockReturnValue(true);
  const opened = vi.spyOn(api, 'recordReadingOpen').mockResolvedValue();
  const time = vi.spyOn(api, 'addReadingTime').mockResolvedValue();
  const leave = vi.fn();
  const root = createRoot(document.createElement('div'));
  function Clock() {
    useReadingClock('book', true, leave);
    return null;
  }
  await act(async () => root.render(<Clock />));
  await vi.advanceTimersByTimeAsync(31000);
  expect(opened).toHaveBeenCalledTimes(1);
  expect(time).toHaveBeenCalledTimes(1);
  endCloudVisit();
  await vi.advanceTimersByTimeAsync(60000);
  await act(async () => root.unmount());
  expect(time).toHaveBeenCalledTimes(1);
  expect(leave).not.toHaveBeenCalled();
});

it.each(['edit', 'delete'] as const)(
  'submits one online %s after ten seconds and waits for its receipt',
  async (kind) => {
    vi.useFakeTimers();
    let confirm!: () => void;
    const gate = new Promise<void>((resolve) => {
      confirm = resolve;
    });
    const send = vi.fn(async (_url: string, _init: RequestInit) => {
      await gate;
      return kind === 'edit' ? { noteKey: 'same', serverSeq: 8 } : { ok: true, noteKey: 'same', seq: 8 };
    });
    const writer = readingOutbox(() => 'online', send);
    const action = {
      kind,
      key: 'same',
      base: 7,
      original: { isThought: true } as CloudNote,
      body: kind === 'edit' ? { readerNote: 'new' } : undefined,
    };
    const done = vi.fn();
    const result = writer.save(action).then(done);
    await vi.advanceTimersByTimeAsync(9999);
    expect(send).not.toHaveBeenCalled();
    await expect(writer.save(action)).rejects.toThrow('上次修改');
    expect(writer.pending()).toHaveLength(1);
    await vi.advanceTimersByTimeAsync(1);
    expect(send).toHaveBeenCalledOnce();
    expect(send.mock.calls[0][1].method).toBe(kind === 'edit' ? 'PUT' : 'DELETE');
    expect(new Headers(send.mock.calls[0][1].headers).get('X-Anx-Base-Seq')).toBe('7');
    expect(done).not.toHaveBeenCalled();
    confirm();
    await result;
    expect(done).toHaveBeenCalledOnce();
    expect(writer.pending()).toEqual([]);
    expect(localStorage.length).toBe(0);
  },
);

it('flushes only the invited passage, waiting for each receipt even if its undo window expired', async () => {
  vi.useFakeTimers();
  let release!: () => void;
  const gate = new Promise<void>(resolve => { release = resolve; });
  const send = vi.fn(async (url: string, init: RequestInit) => {
    await gate;
    expect(init.body).toBeUndefined();
    return { ok: true, noteKey: url.split('/').at(-1), seq: 10 };
  });
  const writer = readingOutbox(() => 'cloud', send);
  const remove = (key: string, bookKey: string, cfi: string) => writer.save({
    kind: 'delete', key, base: 1, original: { isThought: true, bookKey, cfi } as CloudNote,
  });
  const earlier = remove('earlier', 'book', 'here');
  await vi.advanceTimersByTimeAsync(10000);
  expect(send).toHaveBeenCalledOnce();
  const next = remove('next', 'book', 'here');
  const unrelated = expect(remove('other', 'book', 'away')).rejects.toThrow('已取消');
  const foreign = expect(remove('foreign', 'other', 'here')).rejects.toThrow('已取消');
  const done = vi.fn();
  const flush = writer.flushThoughts('book', 'here').then(done);
  await vi.advanceTimersByTimeAsync(1);
  expect(done).not.toHaveBeenCalled();
  expect(send.mock.calls.map(([url]) => url)).toEqual(['/api/notes/earlier', '/api/notes/next']);
  release();
  await Promise.all([earlier, next, flush]);
  expect(done).toHaveBeenCalledOnce();
  expect(writer.pending().map(w => w.key)).toEqual(['other', 'foreign']);
  for (const w of writer.pending()) writer.discard(w.id);
  await Promise.all([unrelated, foreign]);
});

it('rejects invitation preparation on an unconfirmed change instead of using stale text', async () => {
  const writer = readingOutbox(() => 'cloud', async () => { throw Error('stale'); });
  const save = writer.save({
    kind: 'edit', key: 'n', base: 1, body: { readerNote: 'modified' },
    original: { isThought: true, bookKey: 'book', cfi: 'anchor' } as CloudNote,
  });
  await Promise.all([
    expect(save).rejects.toThrow('stale'),
    expect(writer.flushThoughts('book', 'anchor')).rejects.toThrow('stale'),
  ]);
  expect(writer.pending()).toEqual([]);
});
