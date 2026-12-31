import React, { act } from 'react';
import { createRoot } from 'react-dom/client';
import { QueryClient, QueryClientProvider } from '@tanstack/react-query';
import { afterEach, expect, it, vi } from 'vitest';
import { outbox } from '../api/client';
import { readingOutbox, readingTab, resolvedProgressEvent } from '../api/readingOutbox';
import { useSyncEvents } from '../api/useSyncEvents';
import { useResolvedProgress } from '../reader/useResolvedProgress';

afterEach(() => {
  vi.restoreAllMocks();
  vi.unstubAllGlobals();
  localStorage.clear();
});
const progress = {
  kind: 'progress' as const,
  key: 'id/a',
  body: { lastReadPosition: 'local', readingPercentage: 0.4, readAt: '2026-03-01T10:00:00Z' },
};
const cloud = { lastReadPosition: 'remote', readingPercentage: 0.7, progressHlc: 'v1' };

it('holds a losing progress receipt only for the live connection and protects another device’s newer choice', async () => {
  const send = vi.fn(async (_url: string, _init: RequestInit): Promise<unknown> => cloud);
  const open = () => readingOutbox(() => 'session', send);
  const queue = open();
  await queue.save(progress);
  const saved = queue.pending()[0];
  expect(saved).toMatchObject({ ...progress, conflict: cloud });
  expect(new Headers(send.mock.calls[0][1].headers).get('X-Anx-Tab')).toBe(readingTab);
  expect(open().pending()).toEqual([]);
  send.mockResolvedValueOnce({ ok: true, seq: 2, totalReadingSeconds: 8 });
  await queue.save({ kind: 'reading-time', key: 'id/a', body: { deltaSeconds: 8 } });
  expect(queue.pending()).toEqual([saved]);
  const next = { ...cloud, progressHlc: 'v2', lastReadPosition: 'newer' };
  send.mockResolvedValueOnce(next);
  await expect(queue.resolveProgress(saved, 'local')).rejects.toThrow('重新选择');
  expect(JSON.parse(String(send.mock.calls[2][1].body))).toEqual({
    ...progress.body,
    resolveProgressHlc: 'v1',
  });
  expect(queue.pending()[0].conflict).toMatchObject(next);
  await queue.resolveProgress(saved, 'local');
  expect(send).toHaveBeenCalledTimes(3);
  send.mockResolvedValueOnce({ ...cloud, ...progress.body, progressHlc: 'v3' });
  await queue.resolveProgress(queue.pending()[0], 'local');
  expect(queue.pending()).toEqual([]);
  expect(JSON.parse(String(send.mock.calls[3][1].body)).resolveProgressHlc).toBe('v2');
});

it('accepting cloud uses the latest server location without sending another PATCH', async () => {
  const send = vi.fn(async (_url: string, _init: RequestInit) => cloud);
  const queue = readingOutbox(() => 'session', send);
  await queue.save(progress);
  const jump = vi.fn();
  window.addEventListener(resolvedProgressEvent, jump);
  try {
    send.mockResolvedValueOnce({ ...cloud, lastReadPosition: 'latest' });
    await queue.resolveProgress(queue.pending()[0], 'cloud');
    expect(send.mock.calls[1]).toMatchObject(['/api/books/id%2Fa', { method: 'GET' }]);
    expect(queue.pending()).toEqual([]);
    expect(jump.mock.calls[0][0].detail).toEqual({
      bookKey: 'id/a',
      lastReadPosition: 'latest',
      readingPercentage: 0.7,
    });
  } finally {
    window.removeEventListener(resolvedProgressEvent, jump);
  }
});

it('does not blindly rebase another page turn when the earlier one lost to a remote writer', async () => {
  let reply!: (result: typeof cloud) => void;
  const send = vi.fn(
    () =>
      new Promise<typeof cloud>((resolve) => {
        reply = resolve;
      }),
  );
  const queue = readingOutbox(() => 'session', send);
  const first = queue.save(progress);
  const second = queue.save({ ...progress, body: { ...progress.body, lastReadPosition: 'new' } });
  reply(cloud);
  await Promise.all([first, second]);
  expect(send).toHaveBeenCalledTimes(1);
  expect(queue.pending()[0]).toMatchObject({ body: { lastReadPosition: 'new' }, conflict: cloud });
});

it('receives another tab’s progress with the same device id and ignores its own SSE echo', async () => {
  vi.stubGlobal('IS_REACT_ACT_ENVIRONMENT', true);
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
  const receive = vi.spyOn(outbox, 'observeProgress').mockImplementation(() => {});
  function Listener() {
    useSyncEvents({ enabled: true, currentDeviceId: 'web' });
    return null;
  }
  const client = new QueryClient();
  const root = createRoot(document.createElement('div'));
  try {
    await act(async () =>
      root.render(
        <QueryClientProvider client={client}>
          <Listener />
        </QueryClientProvider>,
      ),
    );
    for (const sourceTab of [readingTab, 'other']) {
      const data = JSON.stringify({
        seq: 12,
        sourceDevice: 'web',
        changes: [{ type: 'book.progress', bookKey: 'a', fileSha256: 'edition', sourceTab, ...cloud }],
      });
      stream.dispatchEvent(new MessageEvent('sync', { data }));
    }
    expect(receive).toHaveBeenCalledTimes(1);
    expect(receive).toHaveBeenCalledWith('a', expect.objectContaining({ ...cloud, fileSha256: 'edition', serverSeq: 12 }));
  } finally {
    await act(async () => root.unmount());
    client.clear();
  }
});

it('ignores a late GET when a more recent server version is known', async () => {
  const send = vi.fn(async (_url: string, _init: RequestInit) => ({
    ...cloud,
    ...progress.body,
    serverSeq: 4,
  }));
  const queue = readingOutbox(() => 'session', send);
  queue.observeProgress('id/a', { ...cloud, progressHlc: 'observed', serverSeq: 3 });
  queue.observeProgress('id/a', { ...cloud, progressHlc: 'stale', serverSeq: 1 });
  await queue.save(progress);
  expect(JSON.parse(String(send.mock.calls[0][1].body))).toMatchObject({ baseProgressHlc: 'observed' });
  expect(queue.pending()).toEqual([]);
});

it('advances the version on a rapid page turn only after the previous position was accepted', async () => {
  let reply!: (result: typeof cloud) => void;
  const send = vi
    .fn()
    .mockImplementationOnce(
      () =>
        new Promise((resolve) => {
          reply = resolve;
        }),
    )
    .mockResolvedValueOnce({ ...cloud, progressHlc: 'v3', lastReadPosition: 'next' });
  const queue = readingOutbox(() => 'session', send);
  queue.observeProgress('id/a', cloud);
  const first = queue.save(progress);
  const intermediate = queue.save({ ...progress, body: { ...progress.body, lastReadPosition: 'middle' } });
  const next = queue.save({ ...progress, body: { ...progress.body, lastReadPosition: 'next' } });
  reply({ ...cloud, progressHlc: 'v2', lastReadPosition: 'local' });
  await Promise.all([first, intermediate, next]);
  expect(send.mock.calls.map(([, request]) => JSON.parse(request.body).baseProgressHlc)).toEqual([
    'v1',
    'v2',
  ]);
  expect(queue.pending()).toEqual([]);
});

it('waits for the reader before applying a choice made while opening', async () => {
  vi.stubGlobal('IS_REACT_ACT_ENVIRONMENT', true);
  const root = createRoot(document.createElement('div'));
  const jump = vi.fn();
  function Reader({ ready }: { ready: boolean }) {
    useResolvedProgress('book', jump, ready);
    return null;
  }
  try {
    await act(async () => root.render(<Reader ready={false} />));
    await act(async () => {
      window.dispatchEvent(new CustomEvent(resolvedProgressEvent, { detail: { ...cloud, bookKey: 'book' } }));
    });
    expect(jump).not.toHaveBeenCalled();
    await act(async () => root.render(<Reader ready />));
    await act(async () => root.render(<Reader ready />));
    expect(jump.mock.calls).toEqual([['remote', 0.7]]);
  } finally {
    await act(async () => root.unmount());
  }
});

it.each(['local', 'cloud'] as const)(
  'keeps 38% and 45% in the current connection and uses only the chosen %s progress',
  async (choice) => {
    const local = { lastReadPosition: '38', readingPercentage: 0.38 };
    const remote = { lastReadPosition: '45', readingPercentage: 0.45, progressHlc: 'remote', serverSeq: 3 };
    const send = vi.fn(async (_url: string, _init: RequestInit) =>
      choice === 'local' ? { ...local, progressHlc: 'ack', serverSeq: 4 } : remote,
    );
    const open = () => readingOutbox(() => 'session', send);
    const queue = open();
    const exit = queue.trackReading('a', {
      title: '山海来信',
      lastReadPosition: '32',
      readingPercentage: 0.32,
      progressHlc: 'start',
      serverSeq: 2,
    });
    queue.observeProgress('other', remote);
    expect(queue.pending()).toHaveLength(0);
    queue.observeProgress('a', remote);
    expect(queue.pending()[0].body?.readingPercentage).toBe(0.32);
    queue.markPosition('a', local);
    await queue.save({ kind: 'progress', key: 'a', body: local });
    queue.observeProgress('a', { ...remote, progressHlc: 'late', serverSeq: 2 });
    exit();
    expect(open().pending()).toEqual([]);
    const after = queue;
    expect(after.pending()).toHaveLength(1);
    const [record] = after.pending();
    expect(record).toMatchObject({ body: local, conflict: { ...remote, title: '山海来信' } });
    expect(send).not.toHaveBeenCalled();
    await after.resolveProgress(record, choice);
    expect(send).toHaveBeenCalledOnce();
    const request = send.mock.calls[0][1];
    expect(request.method).toBe(choice === 'local' ? 'PATCH' : 'GET');
    if (choice === 'local')
      expect(JSON.parse(String(request.body))).toMatchObject({ ...local, resolveProgressHlc: 'remote' });
    expect(after.pending()).toHaveLength(0);
  },
);

it('ignores a page outside the open PDF and keeps the accepted server version for the next turn', async () => {
  const send = vi.fn(async (_url: string, _init: RequestInit) => ({
    lastReadPosition: 'page:2',
    readingPercentage: 0.5,
    progressHlc: 'v3',
    serverSeq: 3,
  }));
  const queue = readingOutbox(() => 'session', send);
  const start = { lastReadPosition: 'page:1', readingPercentage: 0.25, progressHlc: 'v1', serverSeq: 1 };
  queue.trackReading('a', start);
  queue.markPosition('a', start, { first: true, accepts: (cfi) => /^page:[1-4]$/.test(cfi) });
  queue.observeProgress('a', {
    lastReadPosition: 'page:8',
    readingPercentage: 0.9,
    progressHlc: 'v2',
    serverSeq: 2,
  });
  expect(queue.pending()).toHaveLength(0);
  await queue.save({
    kind: 'progress',
    key: 'a',
    body: { lastReadPosition: 'page:2', readingPercentage: 0.5 },
  });
  expect(JSON.parse(String(send.mock.calls[0][1].body)).baseProgressHlc).toBe('v2');
  expect(queue.pending()).toHaveLength(0);
});

it('keeps remote choices in memory even when browser storage is blocked', async () => {
  const send = vi.fn(async (_url: string, _init: RequestInit) => cloud);
  const queue = readingOutbox(() => 'session', send);
  queue.trackReading(progress.key, { ...progress.body, progressHlc: 'original' });
  const put = vi.spyOn(Storage.prototype, 'setItem').mockImplementationOnce(() => {
    throw Error('full');
  });
  queue.observeProgress(progress.key, cloud);
  expect(put).not.toHaveBeenCalled();
  put.mockRestore();
  await queue.save(progress);
  expect(send).not.toHaveBeenCalled();
  expect(queue.pending()[0].conflict).toMatchObject(cloud);
});

it.each(['first', 'write'] as const)(
  'keeps remote changes while a new book loads until its first %s position',
  async (when) => {
    const send = vi.fn(async () => cloud);
    const queue = readingOutbox(() => 'session', send);
    queue.trackReading(progress.key, {
      lastReadPosition: '',
      readingPercentage: 0,
      progressHlc: 'unread',
      serverSeq: 1,
    });
    queue.observeProgress(progress.key, { ...cloud, serverSeq: 4 });
    queue.observeProgress(progress.key, {
      ...cloud,
      serverSeq: 2,
      progressHlc: 'outdated',
      lastReadPosition: 'stale',
    });
    expect(queue.pending()).toHaveLength(0);
    if (when === 'first') queue.markPosition(progress.key, progress.body, { first: true });
    else await queue.save(progress);
    expect(queue.pending()).toHaveLength(1);
    expect(queue.pending()[0]).toMatchObject({
      body: { lastReadPosition: 'local', readingPercentage: 0.4 },
      conflict: { ...cloud, serverSeq: 4 },
    });
    expect(send).not.toHaveBeenCalled();
  },
);

it('keeps the final turn when a newer remote position beats a closing reader’s PATCH receipt', async () => {
  let reply!: (result: typeof cloud & { serverSeq: number }) => void;
  const send = vi.fn(
    () =>
      new Promise<typeof cloud & { serverSeq: number }>((resolve) => {
        reply = resolve;
      }),
  );
  const writer = readingOutbox(() => 'live', send);
  const close = writer.trackReading(progress.key, { ...cloud, progressHlc: 'initial', serverSeq: 1 });
  const first = writer.save(progress);
  const second = writer.save({ ...progress, body: { ...progress.body, lastReadPosition: 'last-local' } });
  close();
  writer.observeProgress(progress.key, { ...cloud, progressHlc: 'remote-3', serverSeq: 3 });
  reply({ ...cloud, lastReadPosition: 'local', progressHlc: 'mine-2', serverSeq: 2 });
  await Promise.all([first, second]);
  expect(send).toHaveBeenCalledOnce();
  expect(writer.pending()[0]).toMatchObject({
    body: { lastReadPosition: 'last-local' },
    conflict: { progressHlc: 'remote-3' },
  });
  writer.observeProgress(progress.key, { ...cloud, progressHlc: 'remote-4', serverSeq: 4 });
  expect(writer.pending()[0].conflict?.progressHlc).toBe('remote-4');
  writer.observeProgress(progress.key, {
    ...cloud,
    lastReadPosition: 'last-local',
    progressHlc: 'remote-5',
    serverSeq: 5,
  });
  expect(writer.pending()).toEqual([]);
});

it('refreshes turn alerts across tabs on changes and reads, then recovers missed events after reconnect', async () => {
  vi.stubGlobal('IS_REACT_ACT_ENVIRONMENT', true);
  let stream!: EventTarget;
  const close = vi.fn();
  vi.stubGlobal('EventSource', class extends EventTarget {
    constructor() { super(); stream = this; }
    close = close;
  });
  const client = new QueryClient();
  const keys = [
    ['aiTurns', 'library', undefined],
    ['aiTurns', 'library', { sessionId: 's' }],
    ['aiTurns', 'library', { bookKey: 'b', cfi: 'anchor' }],
    ['aiSessions', 'book', 'b'],
    ['auth', 'me'],
  ];
  const seed = () => keys.forEach(key => client.setQueryData(key, { revision: 3 }));
  const stale = () => keys.map(key => client.getQueryState(key)?.isInvalidated);
  function Listener({ enabled }: { enabled: boolean }) {
    useSyncEvents({ enabled, currentDeviceId: 'same-device' });
    return null;
  }
  const root = createRoot(document.createElement('div'));
  const render = (enabled: boolean) => act(async () => root.render(
    <QueryClientProvider client={client}><Listener enabled={enabled} /></QueryClientProvider>,
  ));
  try {
    seed();
    await render(true);
    // Retrying or failing can leave the chat revision unchanged. This
    // notification has neither a device filter nor a new sync sequence.
    stream.dispatchEvent(new MessageEvent('ai-turns', { data: 'changed' }));
    expect(stale()).toEqual([true, true, true, true, false]);
    seed();
    stream.dispatchEvent(new MessageEvent('ai-turns', { data: 'read' }));
    expect(stale()).toEqual([true, true, true, false, false]);
    seed();
    await act(async () => {
      stream.dispatchEvent(new Event('error'));
      stream.dispatchEvent(new MessageEvent('ready', { data: '{}' }));
    });
    expect(stale()).toEqual([true, true, true, true, false]);
    seed();
    await render(false);
    expect(close).toHaveBeenCalledOnce();
    stream.dispatchEvent(new MessageEvent('ai-turns', { data: 'changed' }));
    expect(stale()).toEqual([false, false, false, false, false]);
  } finally {
    await act(async () => root.unmount());
    client.clear();
  }
});
