import React, { act } from 'react';
import { QueryClient, QueryClientProvider, onlineManager } from '@tanstack/react-query';
import { MemoryRouter } from 'react-router-dom';
import { NotesPage } from '../pages/NotesPage';
import { createRoot } from 'react-dom/client';
import { afterEach, expect, it, vi } from 'vitest';
import { outboxEvent, readingOutbox } from '../api/readingOutbox';
import { api, outbox } from '../api/client';
import { useReadingClock } from '../reader/useReadingClock';
import { useReadingDraft } from '../api/useReadingDraft';

afterEach(() => {
  vi.useRealTimers();
  vi.restoreAllMocks();
  vi.unstubAllGlobals();
  localStorage.clear();
});
const thought = { kind: 'notes', key: 'id/a', body: { readerNote: '草稿', type: 'thought' } } as const;
it('survives reopening, scopes writes to library and restore, and retries with the original id', async () => {
  let library: string | undefined = 'old/1';
  const unavailable = vi.fn(async () => {
    throw new Error('dropped');
  });
  const a = readingOutbox(() => library, unavailable);
  await a.save(thought);
  await a.save({ kind: 'reading-time', key: 'id/a', body: { date: '2020-01-01', deltaSeconds: 8 } });
  for (const n of [1, 2])
    await a.save({ kind: 'progress', key: 'id/a', body: { lastReadPosition: String(n) } });
  await a.flush();
  expect(
    a
      .pending()
      .map((r) => r.kind)
      .sort(),
  ).toEqual(['notes', 'progress', 'reading-time']);
  const ids = a.pending().map((r) => r.id);
  const sent: string[] = [];
  const b = readingOutbox(
    () => library,
    async (url, init) => {
      sent.push(new Headers(init.headers).get('X-Anx-Operation')!);
      expect(url.startsWith('/api/books/id%2Fa/')).toBe(true);
      if (url.endsWith('reading-time'))
        expect(JSON.parse(String(init.body)).idempotencyKey).toBe('web-time-' + sent.at(-1));
      if (url.endsWith('progress')) {
        expect(JSON.parse(String(init.body)).lastReadPosition).toBe('2');
        return { lastReadPosition: '2', readingPercentage: 0.4, progressHlc: 'v1' };
      }
    },
  );
  for (library of ['new/1', 'old/2', undefined]) {
    expect(b.pending()).toHaveLength(0);
    await b.flush();
  }
  expect(sent).toHaveLength(0);
  library = 'old/1';
  await b.flush();
  expect(sent).toEqual(ids);
  expect(a.pending()).toHaveLength(0);
});
it('does not acknowledge in-flight writes after a library switch or block other books on a conflict', async () => {
  let scope = 'old';
  const send = vi.fn(async () => {
    scope = 'other';
  });
  const a = readingOutbox(() => scope, send);
  await a.save(thought);
  await a.flush();
  scope = 'old';
  expect(a.pending()).toHaveLength(1);
  const b = readingOutbox(
    () => scope,
    async (url) => {
      if (url.endsWith('notes')) throw { status: 409, code: 'note_changed' };
    },
  );
  await b.save({ kind: 'delete', key: 'other-note', base: 12 });
  await b.flush();
  expect(b.pending()).toHaveLength(1);
  expect(b.rejected.has(b.pending()[0].id)).toBe(true);
  b.discard(b.pending()[0].id);
  expect(b.pending()).toHaveLength(0);
});
it('retries rejected writes only on request, preserving the original base version', async () => {
  const send = vi
    .fn(async (_url: string, init: RequestInit) => {
      expect(new Headers(init.headers).get('X-Anx-Base-Seq')).toBe('7');
    })
    .mockRejectedValueOnce({ status: 409 });
  const queue = readingOutbox(() => 'retry', send);
  await queue.save({ kind: 'edit', key: 'note', base: 7, body: { readerNote: '修改' } });
  await queue.flush();
  expect(send).toHaveBeenCalledTimes(1);
  await queue.retry();
  expect(send).toHaveBeenCalledTimes(2);
  expect(queue.pending()).toHaveLength(0);
});

it('does not report a saved note or transmit it when browser storage is full', async () => {
  const send = vi.fn();
  const notify = vi.fn();
  window.addEventListener(outboxEvent, notify);
  try {
    vi.spyOn(Storage.prototype, 'setItem').mockImplementation(() => {
      throw Error('quota');
    });
    await expect(readingOutbox(() => 'lib', send).save(thought)).rejects.toThrow('quota');
    expect(send).not.toHaveBeenCalled();
    expect(notify.mock.calls[0][0].detail).toBe('storage');
  } finally {
    window.removeEventListener(outboxEvent, notify);
  }
});
it('keeps unsent drafts apart across books, conversations and reply parents without network activity', async () => {
  vi.stubGlobal('IS_REACT_ACT_ENVIRONMENT', true);
  const send = vi.fn();
  vi.stubGlobal('fetch', send);
  const el = document.createElement('div');
  const root = createRoot(el);
  function Draft({ parts }: { parts: string[] }) {
    const [value, setValue] = useReadingDraft(...parts);
    return <button onClick={() => setValue('unsent')}>{value}</button>;
  }
  const main = ['thought', 'book1', 'cfi', ''];
  try {
    await act(async () => root.render(<Draft parts={main} />));
    await act(async () => el.querySelector('button')!.click());
    for (const parts of [
      ['thought', 'book1', 'cfi', '1'],
      ['thought', 'book2', 'cfi', ''],
      ['ai', 'book1', 'cfi', ''],
    ]) {
      await act(async () => root.render(<Draft parts={parts} />));
      expect(el.textContent).toBe('');
    }
    await act(async () => root.render(<Draft key="reopen" parts={main} />));
    expect(el.textContent).toBe('unsent');
    expect(send).not.toHaveBeenCalled();
  } finally {
    await act(async () => root.unmount());
  }
});
it('counts active seconds by local day, qualifying before splitting, and closes once', async () => {
  vi.stubGlobal('IS_REACT_ACT_ENVIRONMENT', true);
  vi.useFakeTimers();
  vi.setSystemTime(new Date(2026, 1, 1, 23, 59, 53));
  vi.spyOn(document, 'hasFocus').mockReturnValue(true);
  const send = vi.spyOn(api, 'addReadingTime').mockResolvedValue();
  const root = createRoot(document.createElement('div'));
  function Clock() {
    useReadingClock('book', true, () => {});
    return null;
  }
  await act(async () => root.render(<Clock />));
  vi.advanceTimersByTime(4000);
  window.dispatchEvent(new Event('pagehide'));
  expect(send).not.toHaveBeenCalled();
  window.dispatchEvent(new Event('pageshow'));
  vi.advanceTimersByTime(6000);
  window.dispatchEvent(new Event('pagehide'));
  await act(async () => root.unmount());
  expect(send.mock.calls).toEqual([
    ['book', { date: '2026-02-01', deltaSeconds: 3 }],
    ['book', { date: '2026-02-02', deltaSeconds: 3 }],
  ]);
});

it('compares pending progress against cloud time when the browser clock is slow', async () => {
  vi.useFakeTimers();
  vi.setSystemTime(new Date('2026-01-01T10:00:00Z'));
  const serverTimeMs = Date.parse('2026-01-01T12:00:00Z');
  const fetch = vi
    .fn()
    .mockResolvedValueOnce(Response.json({ deviceId: 'web', libraryId: 'test', generation: '1', serverTimeMs }))
    .mockRejectedValueOnce(new Error('offline'))
    .mockResolvedValueOnce(
      Response.json({ progressUpdateTimeIso: '2026-01-01T11:59:00Z', lastReadPosition: 'first' }),
    )
    .mockResolvedValueOnce(
      Response.json({ progressUpdateTimeIso: '2026-01-01T12:01:00Z', lastReadPosition: 'third' }),
    );
  vi.stubGlobal('fetch', fetch);
  await api.me();
  await api.updateProgress('book', { lastReadPosition: 'second', readingPercentage: 0.4 });
  await vi.waitFor(() => expect(fetch).toHaveBeenCalledTimes(2));
  expect(outbox.pending()[0]?.body?.readAt).toEqual(new Date(serverTimeMs).toISOString());
  expect((await api.getBook('book')).lastReadPosition).toBe('second');
  expect((await api.getBook('book')).lastReadPosition).toBe('third');
});

it('a late acknowledgement cannot erase newer typing here or in a second tab', async () => {
  vi.stubGlobal('IS_REACT_ACT_ENVIRONMENT', true);
  const el = document.createElement('div');
  const root = createRoot(el);
  let ack!: () => void;
  function Composer() {
    const [value, set, acknowledge] = useReadingDraft('ai', 'session', '');
    return (
      <button
        onClick={() => {
          ack = acknowledge;
          set(value + 'x');
        }}
      >
        {value}
      </button>
    );
  }
  try {
    await act(async () => root.render(<Composer />));
    await act(async () => el.querySelector('button')!.click());
    await act(async () => el.querySelector('button')!.click());
    await act(async () => ack());
    expect(el.textContent).toBe('xx');
    expect(localStorage.getItem(localStorage.key(0)!)).toBe('xx');
    await act(async () => el.querySelector('button')!.click());
    localStorage.setItem(localStorage.key(0)!, 'another tab');
    await act(async () => ack());
    expect(localStorage.getItem(localStorage.key(0)!)).toBe('another tab');
  } finally {
    await act(async () => root.unmount());
  }
});

it('saving and deleting from the notes page while offline reaches the durable queue before unmount', async () => {
  vi.stubGlobal('IS_REACT_ACT_ENVIRONMENT', true);
  vi.stubGlobal(
    'fetch',
    vi.fn().mockResolvedValueOnce(Response.json({ deviceId: 'web', libraryId: 'test', generation: '1' })),
  );
  await api.me();
  vi.spyOn(window.navigator, 'onLine', 'get').mockReturnValue(false);
  const client = new QueryClient({ defaultOptions: { queries: { retry: false, staleTime: Infinity } } });
  const el = document.createElement('div'),
    root = createRoot(el);
  client.setQueryData(['notes', 'all'], {
    notes: ['n', 'm'].map((noteKey) => ({
      noteKey,
      bookKey: 'b',
      content: '引用',
      type: 'thought',
      chapter: '第一章',
      color: 'cccccc',
      readerNote: '原想法',
      serverSeq: 7,
      cfi: 'cfi',
      updateTimeIso: '2025-01-01',
    })),
  });
  client.setQueryData(['books', 'lookup'], { books: [] });
  client.setQueryData(['tags'], { tags: [] });
  onlineManager.setOnline(false);
  try {
    const page = (key: string) => (
      <QueryClientProvider client={client}>
        <MemoryRouter>
          <NotesPage key={key} />
        </MemoryRouter>
      </QueryClientProvider>
    );
    const click = async (selector: string) =>
      act(async () => el.querySelector<HTMLButtonElement>(selector)!.click());
    await act(async () => root.render(page('initial')));
    await click('[data-testid="note-card-n"] [title="编辑想法与颜色"]');
    const input = el.querySelector('textarea')!;
    await act(async () => {
      Object.getOwnPropertyDescriptor(HTMLTextAreaElement.prototype, 'value')!.set!.call(input, '断线的修改');
      input.dispatchEvent(new Event('input', { bubbles: true }));
    });
    await act(async () => root.render(page('reopen')));
    await click('[data-testid="note-card-n"] [title="编辑想法与颜色"]');
    expect(el.querySelector('textarea')!.value).toBe('断线的修改');
    await act(async () =>
      Array.from(el.querySelectorAll('button'))
        .find((b) => b.textContent === '保存修改')!
        .click(),
    );
    await click('[data-testid="note-card-m"] [title="删除笔记"]');
    expect(outbox.pending()).toEqual(
      expect.arrayContaining([
        expect.objectContaining({
          kind: 'edit',
          key: 'n',
          base: 7,
          body: expect.objectContaining({ readerNote: '断线的修改' }),
        }),
        expect.objectContaining({ kind: 'delete', key: 'm', base: 7 }),
      ]),
    );
    expect(fetch).toHaveBeenCalledTimes(1);
  } finally {
    await act(async () => root.unmount());
    client.clear();
    onlineManager.setOnline(true);
  }
});
