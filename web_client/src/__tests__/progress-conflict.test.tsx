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

it('preserves a losing progress receipt across reloads, without blocking or replaying time', async () => {
  const send = vi.fn(async (_url: string, _init: RequestInit) => cloud);
  const open = () => readingOutbox(() => 'session', send);
  const queue = open();
  await queue.save(progress);
  await queue.flush();
  const saved = queue.pending()[0];
  expect(saved).toMatchObject({ ...progress, conflict: cloud });
  expect(new Headers(send.mock.calls[0][1].headers).get('X-Anx-Tab')).toBe(readingTab);
  const reopened = open();
  await reopened.retry();
  await reopened.save({ ...progress, body: { lastReadPosition: 'unexpected autosave' } });
  await reopened.save({ kind: 'reading-time', key: 'id/a', body: { deltaSeconds: 8 } });
  await reopened.flush();
  expect(reopened.pending()).toEqual([saved]);
  expect(send.mock.calls.map(([url]) => url)).toEqual([
    '/api/books/id%2Fa/progress',
    '/api/books/id%2Fa/reading-time',
  ]);
  const next = { ...cloud, progressHlc: 'v2', lastReadPosition: 'newer' };
  send.mockResolvedValueOnce(next);
  await expect(reopened.resolveProgress(saved, 'local')).rejects.toThrow('重新选择');
  expect(JSON.parse(String(send.mock.calls[2][1].body))).toEqual({
    ...progress.body,
    resolveProgressHlc: 'v1',
  });
  expect(queue.pending()[0].conflict).toEqual(next);
  await queue.resolveProgress(saved, 'local');
  expect(send).toHaveBeenCalledTimes(3);
  send.mockRejectedValueOnce(Error('lost reply'));
  const current = queue.pending()[0];
  await expect(queue.resolveProgress(current, 'local')).rejects.toThrow('lost reply');
  expect(queue.pending()).toEqual([current]);
  send.mockResolvedValueOnce({ ...cloud, ...progress.body, progressHlc: 'v3' });
  await queue.resolveProgress(current, 'local');
  expect(queue.pending()).toEqual([]);
  expect(JSON.parse(String(send.mock.calls[4][1].body)).resolveProgressHlc).toBe('v2');
  await queue.retry();
  expect(send).toHaveBeenCalledTimes(5);
});

it('accepting cloud uses the latest server location without sending another PATCH', async () => {
  const send = vi.fn(async (_url: string, _init: RequestInit) => cloud);
  const queue = readingOutbox(() => 'session', send);
  await queue.save(progress);
  await queue.flush();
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

it('a stale response cannot resurrect an already superseded pending position', async () => {
  let reply!: (result: typeof cloud) => void;
  const send = vi
    .fn()
    .mockImplementationOnce(
      () =>
        new Promise((resolve) => {
          reply = resolve;
        }),
    )
    .mockResolvedValueOnce({ ...cloud, lastReadPosition: 'new' });
  const queue = readingOutbox(() => 'session', send);
  await queue.save(progress);
  await queue.save({ ...progress, body: { lastReadPosition: 'new' } });
  reply(cloud);
  await queue.flush();
  expect(send).toHaveBeenCalledTimes(2);
  expect(queue.pending()).toEqual([]);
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
        changes: [{ type: 'book.progress', bookKey: 'a', sourceTab, ...cloud }],
      });
      stream.dispatchEvent(new MessageEvent('sync', { data }));
    }
    expect(receive).toHaveBeenCalledTimes(1);
    expect(receive).toHaveBeenCalledWith('a', expect.objectContaining({ ...cloud, serverSeq: 12 }));
  } finally {
    await act(async () => root.unmount());
    client.clear();
  }
});

it('inherits the last observed version across offline page turns and late GET responses', async () => {
  const send = vi.fn(async (_url: string, _init: RequestInit) => cloud);
  const queue = readingOutbox(() => 'session', send);
  const online = vi.spyOn(window.navigator, 'onLine', 'get').mockReturnValue(false);
  queue.observeProgress('id/a', { ...cloud, progressHlc: 'observed', serverSeq: 3 });
  queue.observeProgress('id/a', { ...cloud, progressHlc: 'stale', serverSeq: 1 });
  await queue.save(progress);
  await queue.save({ ...progress, body: { ...progress.body, lastReadPosition: 'next' } });
  online.mockReturnValue(true);
  await queue.flush();
  expect(send).toHaveBeenCalledTimes(1);
  expect(JSON.parse(String(send.mock.calls[0][1].body))).toMatchObject({
    baseProgressHlc: 'observed',
    lastReadPosition: 'next',
  });
  expect(queue.pending()[0].conflict).toEqual(cloud);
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
  await queue.save(progress);
  await queue.save({ ...progress, body: { ...progress.body, lastReadPosition: 'next' } });
  reply({ ...cloud, progressHlc: 'v2', lastReadPosition: 'local' });
  await queue.flush();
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
  'keeps 38% and 45% over a reload and uses only the chosen %s progress',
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
    const after = open();
    await after.flush();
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
  await queue.flush();
  expect(JSON.parse(String(send.mock.calls[0][1].body)).baseProgressHlc).toBe('v2');
  expect(queue.pending()).toHaveLength(0);
});

it('does not rebase a later write onto a conflict the browser failed to save', async () => {
  const send = vi.fn(async (_url: string, _init: RequestInit) => cloud);
  const queue = readingOutbox(() => 'session', send);
  queue.trackReading(progress.key, { ...progress.body, progressHlc: 'original' });
  const put = vi.spyOn(Storage.prototype, 'setItem').mockImplementationOnce(() => {
    throw Error('full');
  });
  queue.observeProgress(progress.key, cloud);
  put.mockRestore();
  await queue.save(progress);
  await queue.flush();
  expect(JSON.parse(String(send.mock.calls[0][1].body)).baseProgressHlc).toBe('original');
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
    await queue.flush();
    expect(queue.pending()).toHaveLength(1);
    expect(queue.pending()[0]).toMatchObject({
      body: { lastReadPosition: 'local', readingPercentage: 0.4 },
      conflict: { ...cloud, serverSeq: 4 },
    });
    expect(send).not.toHaveBeenCalled();
  },
);
