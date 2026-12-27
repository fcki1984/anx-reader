import React, { act } from 'react';
import { createRoot } from 'react-dom/client';
import { QueryClient, QueryClientProvider } from '@tanstack/react-query';
import { afterEach, expect, it, vi } from 'vitest';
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
  const receive = vi.fn();
  function Listener() {
    useSyncEvents({ enabled: true, currentDeviceId: 'web', onRemoteEvent: receive });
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
    expect(receive.mock.calls[0][0].changes[0].sourceTab).toBe('other');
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
