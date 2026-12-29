import React, { act } from 'react';
import { createRoot } from 'react-dom/client';
import { QueryClient, QueryClientProvider } from '@tanstack/react-query';
import { afterEach, expect, it, vi } from 'vitest';
import { api, libraryChangeEvent, readingCache } from '../api/client';
import { readingOutbox, readingTab, type Pending } from '../api/readingOutbox';
import { readingState } from '../api/readingState';
import type { CloudBook } from '../api/types';
import { useSyncEvents } from '../api/useSyncEvents';
import { ReadingTimeEditor } from '../components/ReadingTimeEditor';
import { ReadingSyncStatus } from '../components/ReadingSyncStatus';
import { useReadingClock } from '../reader/useReadingClock';

const book = {
  bookKey: 'one',
  progressHlc: 'v1',
  serverSeq: 1,
  lastReadPosition: 'chapter-1',
  readingPercentage: 0.1,
  progressUpdateTimeIso: '2026-03-01T14:00:00',
  totalReadingSeconds: 17,
} as CloudBook;
const recent = '2026-03-01T06:01:00Z';
const next = { lastReadPosition: 'chapter-2', readingPercentage: 0.2 };

afterEach(() => {
  vi.restoreAllMocks();
  vi.unstubAllGlobals();
  localStorage.clear();
});

it('records a visit only after a primary reader is ready, once across reflow and a frame retry', async () => {
  vi.stubGlobal('IS_REACT_ACT_ENVIRONMENT', true);
  const open = vi.spyOn(api, 'recordReadingOpen').mockResolvedValue(undefined);
  const move = vi.spyOn(api, 'updateProgress').mockResolvedValue(undefined);
  const root = createRoot(document.createElement('div'));
  function Clock({ id, ready }: { id: string; ready: boolean }) {
    useReadingClock(id, ready, () => {});
    return null;
  }
  const render = (id: string, ready: boolean) =>
    act(async () => root.render(<Clock id={id} ready={ready} />));
  try {
    await render('failed', false);
    await render('one', false);
    expect(open).not.toHaveBeenCalled();
    await render('one', true);
    await render('one', false);
    await render('one', true);
    await render('two', true);
    expect(open.mock.calls).toEqual([['one'], ['two']]);
    expect(move).not.toHaveBeenCalled();
  } finally {
    await act(async () => root.unmount());
  }
});

it('never loses a position when an older server cannot acknowledge an independent visit', async () => {
  const network = vi.spyOn(navigator, 'onLine', 'get').mockReturnValue(false);
  let live = false;
  const send = vi.fn(async (url: string, init: RequestInit) => {
    if (url.endsWith('opened')) {
      expect(JSON.parse(String(init.body))).toEqual({ readAt: recent });
      return live ? { lastReadAtIso: recent } : {};
    }
    return { ...next, progressHlc: 'v2', serverSeq: 2 };
  });
  const queue = readingOutbox(() => 'reading', send);
  await queue.save({ kind: 'opened', key: 'one', body: { readAt: '2026-01-01T00:00:00Z' } });
  await queue.save({ kind: 'opened', key: 'one', body: { readAt: recent } });
  await queue.save({ kind: 'progress', key: 'one', body: { ...next, baseProgressHlc: 'v1' } });
  await queue.flush();
  expect(queue.pending()).toHaveLength(2);
  expect(send).not.toHaveBeenCalled();
  network.mockReturnValue(true);
  await queue.flush();
  expect(queue.pending().map((row) => row.kind)).toEqual(['opened']);
  live = true;
  await queue.flush();
  expect(queue.pending()).toEqual([]);
  expect(send.mock.calls.filter(([url]) => url.endsWith('progress'))).toHaveLength(1);
});

it('overlays offline edits and late receipts without rebasing a position or mixing libraries', () => {
  let scope = 'library-1';
  const pending: Pending[] = [
    {
      kind: 'progress',
      key: 'one',
      id: 'later',
      created: 1,
      body: { ...next, readAt: recent, baseProgressHlc: 'v1' },
    },
  ];
  const cache = readingState(
    () => scope,
    () => pending,
  );
  expect(cache.view()(book)).toMatchObject({ ...next, progressHlc: 'v1', lastReadAtIso: recent });
  pending.length = 0;
  cache.confirm('one', { ...next, serverSeq: 2, progressHlc: 'v2', lastReadAtIso: recent });
  cache.confirm('one', { ...book, lastReadAtIso: '2026-03-01T00:00:00Z' });
  cache.confirm('one', { seq: 3, totalReadingSeconds: 31 });
  expect(cache.view()(book)).toMatchObject({ ...next, lastReadAtIso: recent, totalReadingSeconds: 31 });
  const newer = { ...book, serverSeq: 4, totalReadingSeconds: 0, lastReadAtIso: '2026-03-01T10:00:00Z' };
  expect(cache.view()(newer, 'one', 5)).toEqual(newer);
  expect(cache.view()({ ...newer, latestSeq: 5 }).totalReadingSeconds).toBe(0);
  const old = { ...book, progressUpdateTimeIso: '2026-03-01T06:02:00Z' };
  expect(cache.view()(old).lastReadAtIso).toBe(old.progressUpdateTimeIso);
  scope = 'library-2';
  expect(cache.view()(book)).toBe(book);
});

it('replaces only the acknowledged optimistic date when an offline clock ran fast', async () => {
  const network = vi.spyOn(navigator, 'onLine', 'get').mockReturnValue(false);
  const scope = () => 'fast-offline';
  const reply = { lastReadAtIso: recent };
  const queue = readingOutbox(
    scope,
    async () => reply,
    (key, receipt, submittedAt) => {
      if (receipt) cache.confirm(key, receipt, submittedAt);
    },
  );
  const cache = readingState(scope, () => queue.pending());
  const future = '2026-03-02T06:01:00Z';
  await queue.save({ kind: 'opened', key: book.bookKey, body: { readAt: future } });
  const optimistic = cache.view()(book);
  expect(optimistic.lastReadAtIso).toBe(future);
  network.mockReturnValue(true);
  await queue.flush();
  expect(queue.pending()).toEqual([]);
  expect(cache.view()(optimistic).lastReadAtIso).toBe(recent);
  const later = { ...book, lastReadAtIso: '2026-03-01T10:01:00Z' };
  expect(cache.view()(later)).toEqual(later);
});

it('applies complete book and time events in place, refreshing only statistics for a confirmed total', async () => {
  vi.stubGlobal('IS_REACT_ACT_ENVIRONMENT', true);
  const network = vi.fn(async (url: string) => Response.json(url === '/api/auth/logout' ? { ok: true } : { deviceId: 'web', libraryId: 'synthetic', generation: '1' }),
  );
  vi.stubGlobal('fetch', network);
  await api.me();
  const client = new QueryClient();
  const another = { ...book, bookKey: 'two' };
  const filter = ['books', { showTrash: false }];
  client.setQueryData(filter, { books: [book, another], latestSeq: 1 });
  client.setQueryData(['book', 'one'], book);
  client.setQueryData(['book', 'two'], another);
  const invalidate = vi.spyOn(client, 'invalidateQueries');
  let stream!: EventTarget;
  vi.stubGlobal(
    'EventSource',
    class extends EventTarget {
      constructor() {
        super();
        stream = this;
      }
      close() {}
    },
  );
  const root = createRoot(document.createElement('div'));
  function Subscriber() {
    useSyncEvents({ enabled: true, currentDeviceId: 'web' });
    return <ReadingSyncStatus />;
  }
  const push = (seq: number, change: object) =>
    act(async () => {
      stream.dispatchEvent(
        new MessageEvent('sync', {
          data: JSON.stringify({ seq, sourceDevice: 'web', changes: [{ bookKey: 'one', ...change }] }),
        }),
      );
    });
  const current = () => client.getQueryData<CloudBook>(['book', 'one']);
  try {
    await act(async () =>
      root.render(
        <QueryClientProvider client={client}>
          <Subscriber />
        </QueryClientProvider>,
      ),
    );
    await push(2, { type: 'book.opened', sourceTab: readingTab, lastReadAtIso: recent });
    expect(current()).toEqual(book);
    await push(2, { type: 'book.opened', sourceTab: 'other-tab', lastReadAtIso: recent });
    expect(current()).toMatchObject({ ...book, lastReadAtIso: recent });
    await push(3, { type: 'book.progress', ...next, progressHlc: 'v2', progressUpdateTimeIso: recent });
    expect(current()).toMatchObject({ ...next, progressHlc: 'v2' });
    expect(invalidate).not.toHaveBeenCalled();
    await push(4, { type: 'reading_time.updated', totalReadingSeconds: 42 });
    await readingCache.settleTime(client, 'one', { seq: 4, totalReadingSeconds: 42 });
    expect(current()?.totalReadingSeconds).toBe(42);
    expect(client.getQueryData<{ books: CloudBook[] }>(filter)?.books).toEqual([current(), another]);
    expect(client.getQueryData(['book', 'two'])).toEqual(another);
    expect(invalidate.mock.calls.map(([filters]) => filters?.queryKey)).toEqual([['statistics']]);
    invalidate.mockClear();
    vi.useFakeTimers();
    await push(5, { type: 'book.imported', bookKey: 'third' });
    await push(6, { type: 'book.imported', bookKey: 'fourth' });
    await act(async () => vi.advanceTimersByTimeAsync(500));
    expect(invalidate.mock.calls.map(([filters]) => filters?.queryKey)).toEqual([
      ['books'],
      ['statistics'],
      ['globalSearch'],
      ['searchStatus'],
      ['cloudStorage'],
      ['book', 'third'],
      ['book', 'fourth'],
    ]);
    expect(network).toHaveBeenCalledTimes(1); // only /auth/me
  } finally {
    vi.useRealTimers();
    await act(async () => root.unmount());
    client.clear();
    await api.logout();
  }
});

it.each([false, true])(
  'keeps delayed edits attached to their submitted book and library, switched=%s',
  async (switched) => {
    vi.stubGlobal('IS_REACT_ACT_ENVIRONMENT', true);
    let libraryId = 'time-editor';
    vi.stubGlobal(
      'fetch',
      vi.fn(async (url: string) => Response.json(url === '/api/auth/logout' ? { ok: true } : { deviceId: 'web', libraryId, generation: '1' })),
    );
    await api.me();
    const dialog = HTMLDialogElement.prototype;
    const previous = [dialog.showModal, dialog.close];
    dialog.showModal = dialog.close = vi.fn();
    const client = new QueryClient();
    const container = document.createElement('div');
    const root = createRoot(container);
    const left = { ...book, bookKey: 'submitted', title: 'A' };
    const right = { ...book, bookKey: 'other', title: 'B' };
    const date = '2026-03-01';
    const submitted = { bookKey: left.bookKey, date, seconds: 23 };
    let release!: () => void;
    const gate = new Promise<void>((resolve) => {
      release = resolve;
    });
    const save = vi.spyOn(api, 'setReadingTime').mockImplementation(async (entry) => {
      await gate;
      return { ...entry, ok: true, seq: 27, totalReadingSeconds: 40 };
    });
    const settle = vi.spyOn(readingCache, 'settleTime');
    const close = vi.fn();
    try {
      await act(async () =>
        root.render(
          <QueryClientProvider client={client}>
            <ReadingTimeEditor
              books={[left, right]}
              entries={[]}
              initial={submitted}
              today={date}
              observedSeq={26}
              close={close}
            />
          </QueryClientProvider>,
        ),
      );
      await act(async () => {
        container.querySelector('form')!.dispatchEvent(new Event('submit', { bubbles: true }));
        await new Promise((resolve) => setTimeout(resolve, 5));
      });
      expect(save.mock.calls[0][0]).toEqual({ ...submitted, observedSeq: 26 });
      const select = container.querySelector('select')!;
      expect(select.disabled).toBe(true);
      // Simulate a change queued by the browser before controls were disabled.
      await act(async () => {
        select.value = right.bookKey;
        select.dispatchEvent(new Event('change', { bubbles: true }));
      });
      if (switched) {
        await api.logout();
        libraryId = 'other-library';
        await api.me();
      }
      await act(async () => {
        release();
        await gate;
      });
      if (switched) {
        expect(settle).not.toHaveBeenCalled();
        expect(close).not.toHaveBeenCalled();
        return;
      }
      expect(settle).toHaveBeenCalledWith(
        client,
        left.bookKey,
        expect.objectContaining({ totalReadingSeconds: 40 }),
      );
      expect(close).toHaveBeenCalledTimes(1);
    } finally {
      release();
      await act(async () => root.unmount());
      [dialog.showModal, dialog.close] = previous;
      client.clear();
      await api.logout();
    }
  },
);

it('drops late book and shelf responses after logout without interrupting the new library', async () => {
  let release!: () => void;
  const gate = new Promise<void>((resolve) => {
    release = resolve;
  });
  let libraryId = 'synthetic';
  vi.stubGlobal(
    'fetch',
    vi.fn(async (url: string) => {
      if (url === '/api/auth/me') return Response.json({ deviceId: 'web', libraryId, generation: '1' });
      if (url === '/api/auth/logout') return Response.json({ ok: true });
      await gate;
      return Response.json(url === '/api/books' ? { books: [book], latestSeq: 1 } : book);
    }),
  );
  const interrupt = vi.fn();
  window.addEventListener(libraryChangeEvent, interrupt);
  try {
    await api.me();
    const single = api.getBook('one'),
      list = api.listBooks();
    await api.logout();
    libraryId = 'new-library';
    await api.me();
    release();
    const results = await Promise.allSettled([single, list]);
    for (const result of results)
      expect(result).toMatchObject({ status: 'rejected', reason: { name: 'AbortError' } });
    expect(interrupt).not.toHaveBeenCalled();
    expect((await api.getBook('one')).lastReadPosition).toBe(book.lastReadPosition);
    expect((await api.listBooks()).books).toEqual([book]);
  } finally {
    release();
    window.removeEventListener(libraryChangeEvent, interrupt);
    await api.logout();
  }
});
