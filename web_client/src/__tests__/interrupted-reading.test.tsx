import { act } from 'react';
import { createRoot } from 'react-dom/client';
import { QueryClient, QueryClientProvider } from '@tanstack/react-query';
import { afterEach, expect, it, vi } from 'vitest';
import { api } from '../api/client';
import { endCloudVisit, reportConnectionLoss, resumeCloud } from '../api/cloudConnection';
import { captureInterruptedReading, readingOutbox } from '../api/readingOutbox';
import type { CloudBook } from '../api/types';
import { ReadingTimeEditor, exactDuration } from '../components/ReadingTimeEditor';

const initial = {
  bookKey: 'book', fileSha256: 'edition', title: 'The Book', progressHlc: 'v1',
  lastReadPosition: 'page-1', readingPercentage: 0.1, serverSeq: 1,
};
const turn = { lastReadPosition: 'page-2', readingPercentage: 0.2, fileSha256: initial.fileSha256 };
const interval = { kind: 'reading-time', key: 'book',
  body: { date: '2026-03-01', deltaSeconds: 4, fileSha256: initial.fileSha256 } } as const;

afterEach(() => {
  resumeCloud();
  endCloudVisit();
  vi.unstubAllGlobals();
  vi.restoreAllMocks();
});

it('checks the edition first, keeps the operation ID across two lost receipts, and never duplicates time', async () => {
  const calls: string[] = [];
  const ids = new Set<string>();
  let total = 0, failures = 2;
  const writer = readingOutbox(() => 'original', async (url, init) => {
    calls.push(init.method + ' ' + url);
    if (init.method === 'GET') return initial;
    const body = JSON.parse(String(init.body));
    const operation = new Headers(init.headers).get('X-Anx-Operation');
    expect(body.idempotencyKey).toBe('web-time-' + operation);
    if (!ids.has(body.idempotencyKey)) total += body.deltaSeconds;
    ids.add(body.idempotencyKey);
    if (failures-- > 0) throw TypeError('lost');
    return { ok: true, seq: 2, totalReadingSeconds: total };
  });
  await expect(writer.save(interval)).rejects.toThrow('lost');
  expect(writer.hasInterrupted()).toBe(true);
  await expect(writer.save(interval)).rejects.toThrow('未提交');
  resumeCloud();
  await expect(writer.recover()).rejects.toThrow('云库连接已变化');
  expect(writer.hasInterrupted()).toBe(true);
  resumeCloud();
  await writer.recover();
  await writer.recover();
  expect(writer.hasInterrupted()).toBe(false);
  expect(total).toBe(4);
  expect(calls).toEqual([
    'POST /api/books/book/reading-time', 'GET /api/books/book', 'POST /api/books/book/reading-time',
    'GET /api/books/book', 'POST /api/books/book/reading-time',
  ]);
  expect(writer.consumeRecoveryNotice()).toBe('saved');
  expect(localStorage.length + sessionStorage.length).toBe(0);
});

it.each(['account', 'edition', 'deleted'] as const)('never charges a changed %s after reconnect', async (change) => {
  let scope = 'original';
  const send = vi.fn(async (_url: string, _init: RequestInit) => ({
    ...initial, ...(change === 'edition' ? { fileSha256: 'new' } : { isDeleted: true }),
  }));
  const writer = readingOutbox(() => scope, send);
  writer.trackReading('book', initial);
  captureInterruptedReading(() => {
    void writer.updateProgress('book', turn);
    void writer.save(interval);
  });
  reportConnectionLoss();
  expect(writer.hasInterrupted()).toBe(true);
  if (change === 'account') scope = 'another-login';
  resumeCloud();
  await writer.recover();
  if (change === 'account') expect(send).not.toHaveBeenCalled();
  else for (const [, init] of send.mock.calls)
    expect(init.method).toBe('GET');
  expect(writer.consumeRecoveryNotice()).toBe(change === 'account' ? 'changed' : 'failed');
  expect(writer.pending()).toEqual([]);
  expect(writer.hasInterrupted()).toBe(false);
});

it.each(['same', 'accepted', 'changed'] as const)('recovers only the latest unconfirmed turn with %s cloud progress', async (state) => {
  const answer = { ...initial, ...turn, progressHlc: 'v2', serverSeq: 2 };
  const remote = state === 'same' ? initial : state === 'accepted' ? answer :
    { ...answer, lastReadPosition: 'page-9', readingPercentage: 0.9 };
  const send = vi.fn(async (_url: string, init: RequestInit) => init.method === 'GET' ? remote : { ...answer, serverSeq: 4 });
  const writer = readingOutbox(() => 'original', send);
  writer.trackReading('book', initial);
  captureInterruptedReading(() => void writer.updateProgress('book', turn));
  reportConnectionLoss();
  expect(send).not.toHaveBeenCalled();
  resumeCloud();
  await writer.recover();
  expect(send.mock.calls[0][1].method).toBe('GET');
  if (state === 'same') {
    expect(send.mock.calls[1][1].method).toBe('PATCH');
    expect(JSON.parse(String(send.mock.calls[1][1].body))).toMatchObject({ ...turn, baseProgressHlc: 'v1' });
  } else expect(send).toHaveBeenCalledTimes(1);
  if (state === 'changed') {
    writer.trackReading('book', remote);
    writer.observeProgress('book', { ...remote, lastReadPosition: 'page-8', progressHlc: 'v3', serverSeq: 3 });
    const [choice] = writer.pending();
    expect(choice.interrupted).toBe(true);
    expect(choice.conflict?.lastReadPosition).toBe('page-8');
    expect(choice.body?.lastReadPosition).toBe('page-2');
    await writer.resolveProgress(choice, 'local');
    expect(JSON.parse(String(send.mock.calls[1][1].body))).toMatchObject({ ...turn, resolveProgressHlc: 'v3' });
  }
  expect(writer.pending()).toEqual([]);
});

it('retains the last of two in-flight turns without overwriting a newer position', async () => {
  let release!: () => void;
  const gate = new Promise<void>((done) => { release = done; });
  const send = vi.fn(async (_url: string, init: RequestInit) => {
    if (init.method === 'PATCH') await gate;
    return { ...initial, ...turn, progressHlc: 'v2', serverSeq: 2 };
  });
  const writer = readingOutbox(() => 'original', send);
  writer.trackReading('book', initial);
  const first = writer.updateProgress('book', turn);
  const next = writer.updateProgress('book', { ...turn, lastReadPosition: 'page-3' });
  reportConnectionLoss();
  release();
  await Promise.allSettled([first, next]);
  resumeCloud();
  await writer.recover();
  expect(send).toHaveBeenCalledTimes(2);
  expect(writer.pending()[0].body?.lastReadPosition).toBe('page-3');
  expect(writer.pending()[0].conflict?.lastReadPosition).toBe('page-2');
});

it('shows and edits durations larger than a day without a 32-bit conversion', async () => {
  vi.stubGlobal('IS_REACT_ACT_ENVIRONMENT', true);
  const prior = [HTMLDialogElement.prototype.showModal, HTMLDialogElement.prototype.close];
  HTMLDialogElement.prototype.showModal = vi.fn();
  HTMLDialogElement.prototype.close = vi.fn();
  const host = document.createElement('div');
  document.body.append(host);
  const root = createRoot(host);
  const qc = new QueryClient();
  const seconds = 4294967301;
  const entry = { bookKey: 'book', date: '2026-03-01', seconds };
  const save = vi.spyOn(api, 'setReadingTime').mockResolvedValue({
    ok: true, ...entry, seconds: seconds + 60, seq: 4, totalReadingSeconds: seconds + 60,
  });
  vi.spyOn(window, 'confirm').mockReturnValue(true);
  try {
    await act(async () => root.render(<QueryClientProvider client={qc}>
      <ReadingTimeEditor books={[initial as CloudBook]} entries={[entry]} initial={entry}
        observedSeq={3} today={entry.date} close={() => {}} />
    </QueryClientProvider>));
    expect(host.textContent).toContain(exactDuration(seconds));
    const minutes = host.querySelector<HTMLInputElement>('input[type=number]')!;
    expect(minutes.max).toBe('');
    await act(async () => {
      Object.getOwnPropertyDescriptor(HTMLInputElement.prototype, 'value')!.set!.call(minutes,
        String(Math.floor(Number.MAX_SAFE_INTEGER / 60) + 1));
      minutes.dispatchEvent(new Event('input', { bubbles: true }));
    });
    expect(host.querySelector('[role=alert]')?.textContent).toContain('超过可精确保存的范围');
    await act(async () => {
      Object.getOwnPropertyDescriptor(HTMLInputElement.prototype, 'value')!.set!.call(minutes,
        String(Math.floor(seconds / 60) + 1));
      minutes.dispatchEvent(new Event('input', { bubbles: true }));
    });
    const button = host.querySelector<HTMLButtonElement>('[data-testid=stats-save-time-btn]')!;
    expect(button.disabled).toBe(false);
    await act(async () => button.click());
    expect(save.mock.calls[0][0]).toEqual({ ...entry, seconds: seconds + 60, observedSeq: 3 });
  } finally {
    await act(async () => root.unmount());
    [HTMLDialogElement.prototype.showModal, HTMLDialogElement.prototype.close] = prior;
    host.remove();
    qc.clear();
  }
});
