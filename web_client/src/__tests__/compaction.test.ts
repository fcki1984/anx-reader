import { afterEach, expect, it, vi } from 'vitest';
import { api, authChangeKey, libraryChangeEvent } from '../api/client';
import {
  cancelCompression,
  compressionDefaults,
  compressionTurn,
  preparedSummary,
  recalledTurns,
  requestCompression,
  saveCompression,
} from '../api/compaction';
import type { AiSession } from '../api/types';

const session: AiSession = {
  id: 'chat',
  revision: 42,
  updatedAtMs: 1,
  title: 'fixture',
  messages: [
    { role: 'user', id: 'question', content: 'example' },
    { role: 'assistant', id: 'first', content: 'previous text' },
    { role: 'user', id: 'second', content: 'question' },
    { role: 'assistant', id: 'last', content: 'latest text' },
    { role: 'assistant', id: 'sibling', content: 'other branch', parent: 2 },
  ],
};
const settings = { ...compressionDefaults, enabled: true, recent: 1, recall: true };
const receipt = { revision: 42, messageId: 'last', configRevision: 9, recalled: [['question', 'first']] };
const result = { ok: true, throughId: 'first', summary: 'background summary' };
afterEach(() => {
  cancelCompression();
  vi.unstubAllGlobals();
  vi.restoreAllMocks();
  localStorage.clear();
});
it('main answer resolves while the compressor is pending, then the exact revision and branch may use it', async () => {
  saveCompression(settings);
  const calls: string[] = [];
  let finish!: (r: Response) => void;
  const waiting = new Promise<Response>((resolve) => {
    finish = resolve;
  });
  vi.stubGlobal('fetch', async (url: string, init: RequestInit) => {
    calls.push(url);
    const body = JSON.parse(String(init.body));
    if (url.endsWith('/stream')) {
      expect(body.recall).toEqual({ release: 37.5, material: 60000 });
      return new Response('event: done\ndata: ' + JSON.stringify(receipt) + '\n\n');
    }
    expect(body).toMatchObject({
      sessionId: 'chat',
      revision: 42,
      messageId: 'last',
      automatic: true,
      configRevision: 9,
    });
    expect(body.messages).toBeUndefined();
    return waiting;
  });
  const done = vi.fn();
  await api.streamAiChat(
    { sessionId: 'chat', revision: 41, messages: [{ role: 'user', content: 'question' }] },
    { onDone: done },
  );
  expect(done).toHaveBeenCalledOnce();
  expect(preparedSummary(session, 3)).toBeUndefined();
  expect(recalledTurns('chat', session.messages.slice(0, 4))).toHaveLength(1);
  expect(recalledTurns('chat', session.messages)).toHaveLength(0);
  finish(Response.json(result));
  await vi.waitFor(() =>
    expect(preparedSummary(session, 3)).toEqual({ text: result.summary, throughId: 'first' }),
  );
  expect(preparedSummary(session, 4)).toBeUndefined();
  expect(preparedSummary({ ...session, revision: 43 }, 3)).toBeUndefined();
  expect(preparedSummary({ ...session, id: 'different' }, 3)).toBeUndefined();
  expect(calls).toEqual(['/api/ai/chat/stream', '/api/ai/compress']);
  expect(JSON.stringify(localStorage)).not.toContain('background summary');
});
it('an unavailable model leaves the response and previous summary available, retry occurs only on a later reply', async () => {
  saveCompression(settings);
  const compressor = vi
    .spyOn(api, 'compressAiContext')
    .mockRejectedValueOnce(Error('temporary'))
    .mockResolvedValue(result);
  const first = compressionTurn('chat', {}, 2);
  first.done(receipt);
  await Promise.resolve();
  expect(preparedSummary(session, 3)).toBeUndefined();
  expect(compressor).toHaveBeenCalledTimes(1);
  const later = compressionTurn('chat', {}, 3);
  later.done({ ...receipt, revision: 44 });
  await vi.waitFor(() => expect(preparedSummary({ ...session, revision: 44 }, 3)).toBeDefined());
  later.done({ ...receipt, revision: 44 });
  expect(compressor).toHaveBeenCalledTimes(2);
});
it('requires local permission, a completed answer and enough older turns', async () => {
  const send = vi.spyOn(api, 'compressAiContext').mockResolvedValue(result);
  const before = compressionTurn('chat', {});
  expect(before.recall).toBeUndefined();
  before.done(receipt);
  saveCompression(settings);
  before.done(receipt);
  compressionTurn('chat', {}, 1).done(receipt);
  compressionTurn('chat', {}, 2).done({ ...receipt, interruption: 'interrupted' });
  compressionTurn('chat', {}, 2).done({ messageId: 'no-revision' });
  expect(send).not.toHaveBeenCalled();
});
it('enforces concurrency, no duplicate jobs and no queue for skipped sessions', async () => {
  saveCompression({ ...settings, concurrency: 2 });
  const ready: ((r: Response) => void)[] = [];
  const fetcher = vi.fn(async () => new Promise<Response>((resolve) => ready.push(resolve)));
  vi.stubGlobal('fetch', fetcher);
  const start = (id: string) => requestCompression(id, 42, -1, { messageId: 'last' });
  const a = start('a'),
    b = start('b');
  expect((await start('a')).skipped).toBe(true);
  expect((await start('c')).skipped).toBe(true);
  await expect(requestCompression('a', 42, 3)).rejects.toThrow('正在压缩');
  ready.forEach((done) => done(Response.json(result)));
  await Promise.all([a, b]);
  expect(fetcher).toHaveBeenCalledTimes(2);
});
for (const event of ['logout', 'generation', 'pagehide', 'settings', 'auth']) {
  it('discards delayed responses and requests upstream cancellation on ' + event, async () => {
    saveCompression(settings);
    const paths: string[] = [];
    let wait!: (r: Response) => void;
    let signal: AbortSignal | undefined;
    vi.stubGlobal('fetch', async (url: string, init: RequestInit) => {
      paths.push(url);
      if (url.endsWith('/compress')) {
        signal = init.signal!;
        return new Promise<Response>((resolve) => {
          wait = resolve;
        });
      }
      return Response.json({ ok: true });
    });
    const turn = compressionTurn('chat', {}, 2);
    turn.done(receipt);
    if (event === 'logout') await api.logout();
    else if (event === 'settings') saveCompression(compressionDefaults);
    else if (event === 'auth') window.dispatchEvent(new StorageEvent('storage', { key: authChangeKey }));
    else window.dispatchEvent(new Event(event === 'generation' ? libraryChangeEvent : 'pagehide'));
    expect(signal?.aborted).toBe(true);
    expect(paths).toContain('/api/ai/compress/stop');
    wait(Response.json(result));
    await new Promise((resolve) => setTimeout(resolve, 1));
    turn.done(receipt);
    expect(preparedSummary(session, 3)).toBeUndefined();
    expect(recalledTurns('chat', session.messages.slice(0, 4))).toEqual([]);
    expect(paths.filter((url) => url.endsWith('/compress'))).toHaveLength(1);
  });
}

it('cancels the previous revision when a new question is committed and ignores duplicate receipts', async () => {
  saveCompression(settings);
  const stopped: AbortSignal[] = [];
  vi.stubGlobal('fetch', async (url: string, init: RequestInit) => {
    if (url.endsWith('/stop')) return Response.json({ ok: true });
    stopped.push(init.signal!);
    return new Promise<Response>((_, reject) =>
      init.signal?.addEventListener('abort', () => reject(Error('aborted'))),
    );
  });
  const first = compressionTurn('chat', {}, 2);
  first.done(receipt);
  first.done(receipt);
  expect(stopped).toHaveLength(1);
  compressionTurn('chat', {}, 3).done({ ...receipt, revision: 44, messageId: 'new' });
  expect(stopped).toHaveLength(2);
  expect(stopped[0].aborted).toBe(true);
  expect(stopped[1].aborted).toBe(false);
});
