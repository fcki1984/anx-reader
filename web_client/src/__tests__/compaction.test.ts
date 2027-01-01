import { cloudState, resetCloudState } from '../api/cloudState';
import { afterEach, expect, it, vi } from 'vitest';
import { api, authChangeKey, libraryChangeEvent, libraryStorageKey } from '../api/client';
import {
  cancelCompression,
  compressionDefaults,
  compressionOptions,
  compressionPaused,
  compressionStatus,
  compressionTurn,
  consumePreparedSummary,
  preparedSummary,
  recalledTurns,
  requestCompression,
  resetSessionCompression,
  saveCompression,
} from '../api/compaction';
import type { AiSession, CloudServicesConfig } from '../api/types';
import { canCompress, compressionRoute, compressionSize, firstRequestInput } from '../api/compactionView';
import {
  branchSummary,
  clearBranchSummary,
  compressBranch,
  modelContext,
  visibleMessages,
} from '../api/context';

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
it('uses the first context window instead of summing every tool request', () => {
  const usage = {
    inputTokens: 11000,
    requestCount: 2,
    requests: [
      { request: 1, inputTokens: 4300 },
      { request: 2, inputTokens: 6700 },
    ],
  };
  expect(firstRequestInput(usage)).toBe(4300);
  expect(firstRequestInput({ ...usage, firstInputTokens: 4200 })).toBe(4200);
  expect(firstRequestInput({ ...usage, requests: usage.requests.slice(1) })).toBeUndefined();
  expect(firstRequestInput({ inputTokens: 4300, requestCount: 1 })).toBe(4300);
  expect(firstRequestInput({ inputTokens: 11000 })).toBeUndefined();
});
const receipt = { revision: 42, messageId: 'last', configRevision: 9, recalled: [['question', 'first']] };
const result = { ok: true, throughId: 'first', summary: 'background summary' };
afterEach(() => {
  cancelCompression();
  vi.unstubAllGlobals();
  vi.restoreAllMocks();
  resetCloudState();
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
      expect(body.recall).toEqual({ release: 37.5, material: 0 });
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
  consumePreparedSummary('chat', 41);
  expect(preparedSummary(session, 3)).toBeDefined();
  consumePreparedSummary('chat', 42);
  expect(preparedSummary(session, 3)).toBeUndefined();
  expect(cloudState.getItem(libraryStorageKey('autoCompact-result-v1.chat'))).toBeNull();
});
it('rejects a completed summary whose boundary belongs to a sibling branch', async () => {
  saveCompression(settings);
  vi.spyOn(api, 'compressAiContext').mockResolvedValue({ ...result, throughId: 'sibling' });
  compressionTurn('chat', {}, 3).done(receipt);
  await Promise.resolve();
  expect(cloudState.getItem(libraryStorageKey('autoCompact-result-v1.chat'))).toContain(result.summary);
  expect(preparedSummary(session, 3)).toBeUndefined();
  expect(preparedSummary(session, 4)).toBeUndefined();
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
it('requires permission, a completed answer and enough older turns', async () => {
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
    // The previous recall is a completed turn receipt. Losing the UI or
    // ending a request does not delete it from this cloud library.
    expect(recalledTurns('chat', session.messages.slice(0, 4))).toHaveLength(event === 'settings' ? 0 : 1);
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

it('pauses only this session, persists pause, and never starts a job for an obsolete answer', async () => {
  saveCompression(settings);
  const send = vi.spyOn(api, 'compressAiContext').mockResolvedValue(result);
  const first = compressionTurn('chat', {}, 3);
  resetSessionCompression('chat', true);
  expect(compressionPaused('chat')).toBe(true);
  expect(compressionPaused('other')).toBe(false);
  first.done(receipt);
  const paused = compressionTurn('chat', {}, 3);
  expect(paused.recall).toBeDefined();
  paused.done(receipt);
  expect(send).not.toHaveBeenCalled();
  expect((await requestCompression('chat', 42, -1, { messageId: 'last' })).skipped).toBe(true);
  compressionTurn('other', {}, 3).done(receipt);
  expect(send).toHaveBeenCalledOnce();
  resetSessionCompression('chat', false);
  expect(send).toHaveBeenCalledOnce();
  compressionTurn('chat', {}, 3).done(receipt);
  await vi.waitFor(() => expect(preparedSummary(session, 3)).toBeDefined());
  expect(send).toHaveBeenCalledTimes(2);
});

it('clear rejects pending, finished, and delayed results across tabs without copying a transcript', async () => {
  saveCompression(settings);
  const send = vi.spyOn(api, 'compressAiContext').mockResolvedValue(result);
  compressionTurn('chat', {}, 3).done(receipt);
  await vi.waitFor(() => expect(preparedSummary(session, 3)).toBeDefined());
  const key = libraryStorageKey('autoCompact-session-v1.chat');
  cloudState.setItem(key, 'active.otherTab');
  expect(preparedSummary(session, 3)).toBeUndefined(); // storage event hasn't run yet
  window.dispatchEvent(new CustomEvent('anx:cloud-state', { detail: [key] }));
  let finish!: (data: typeof result) => void;
  send.mockImplementationOnce(
    () =>
      new Promise((resolve) => {
        finish = resolve;
      }),
  );
  compressionTurn('chat', {}, 3).done(receipt);
  const write = vi.spyOn(api, 'upsertAiSession');
  await clearBranchSummary(session, 3);
  finish(result);
  await Promise.resolve();
  expect(preparedSummary(session, 3)).toBeUndefined();
  expect(write).not.toHaveBeenCalled();
  expect(JSON.stringify(localStorage)).not.toContain('background summary');
  expect(JSON.stringify(localStorage)).not.toContain('previous text');
});

it('peer invalidation cancels the exact active job and a delayed manual result cannot commit', async () => {
  saveCompression(settings);
  const calls: string[] = [];
  let pending!: (r: Response) => void;
  let signal!: AbortSignal;
  vi.stubGlobal('fetch', async (url: string, init: RequestInit) => {
    calls.push(url);
    if (url.endsWith('stop')) return Response.json({ ok: true });
    signal = init.signal!;
    return new Promise<Response>((resolve) => {
      pending = resolve;
    });
  });
  const write = vi.spyOn(api, 'upsertAiSession');
  const attempt = compressBranch(session, 3, { rebuild: true, configRevision: 9 });
  const key = libraryStorageKey('autoCompact-session-v1.chat');
  cloudState.setItem(key, 'active.any-new-token');
  window.dispatchEvent(new CustomEvent('anx:cloud-state', { detail: [key] }));
  expect(signal.aborted).toBe(true);
  expect(calls).toEqual(['/api/ai/compress', '/api/ai/compress/stop']);
  pending(Response.json(result));
  await expect(attempt).rejects.toThrow('已取消');
  expect(write).not.toHaveBeenCalled();
  expect(compressionStatus(session, 3).failed).toBe(false);
});

it('clear is conditional on a matching assistant boundary and leaves other branches untouched', async () => {
  const source = { ...session, contextSummary: { throughId: 'last', text: 'private' } };
  const write = vi.spyOn(api, 'upsertAiSession').mockRejectedValue(new Error('stale'));
  await clearBranchSummary(source, 4);
  expect(write).not.toHaveBeenCalled();
  const sibling = visibleMessages(source.messages, 4);
  expect(modelContext(sibling, source.contextSummary)).toEqual(modelContext(sibling));
  expect(modelContext(sibling, { throughId: 'second', text: 'invalid' })).toEqual(modelContext(sibling));
  await expect(clearBranchSummary(source, 3)).rejects.toThrow('stale');
  expect(write).toHaveBeenCalledWith('chat', { ...source, activeTip: 3, contextSummary: null });
  expect(source.contextSummary.text).toBe('private');
  expect(source.messages).toHaveLength(5);
  expect(canCompress(sibling)).toBe(true);
  expect(canCompress(sibling.slice(2))).toBe(true);
  expect(canCompress(sibling.slice(2, 3))).toBe(false);
  expect(canCompress([sibling[2], { ...sibling[3], interruption: 'stopped' }])).toBe(false);
  expect(canCompress([...sibling.slice(2), { ...sibling[3], id: 'later', interruption: 'stopped' }])).toBe(
    false,
  );
  expect(canCompress([...sibling, { ...sibling[3], id: 'later', interruption: 'stopped' }])).toBe(true);
  expect(compressionSize(sibling, { throughId: 'first', text: 'abc中🚂' })).toBe(27);
});

it('manual generation is explicit, pins the shown configuration and rejects an answer from a sibling', async () => {
  const calls: unknown[] = [];
  vi.stubGlobal('fetch', async (_path: string, init: RequestInit) => {
    calls.push(JSON.parse(String(init.body)));
    return Response.json({ ...result, throughId: 'sibling' });
  });
  const write = vi.spyOn(api, 'upsertAiSession');
  resetSessionCompression(session.id, true);
  expect(calls).toEqual([]);
  await expect(compressBranch(session, 3, { configRevision: 7, rebuild: true })).rejects.toThrow('此分支');
  expect(calls).toHaveLength(1);
  expect(calls[0]).toMatchObject({
    automatic: false,
    rebuild: true,
    configRevision: 7,
    revision: 42,
    tip: 3,
  });
  expect(write).not.toHaveBeenCalled();
});

it('clears only a saved summary when browser storage is full and still invalidates the cloud checkpoint', async () => {
  const source = { ...session, contextSummary: { throughId: 'first', text: 'summary' } };
  const write = vi.spyOn(api, 'upsertAiSession').mockResolvedValue({ ok: true, seq: 43, session });
  vi.spyOn(Storage.prototype, 'setItem').mockImplementation(() => {
    throw new DOMException('storage full', 'QuotaExceededError');
  });
  await clearBranchSummary(source, 3);
  expect(write).toHaveBeenCalledWith('chat', { ...source, activeTip: 3, contextSummary: null });
  await clearBranchSummary(session, 3);
  expect(write).toHaveBeenCalledOnce();
  expect(cloudState.getItem(libraryStorageKey('autoCompact-session-v1.chat'))).toMatch(/^active\.clear\./);
});

it('shows the scene or explicit compression model and the separate conversation budget without fallback', () => {
  const config: CloudServicesConfig = {
    translate: {
      provider: 'ai',
      sourceLang: 'auto',
      targetLang: 'zh',
      baseUrl: '',
      region: '',
      defaultMode: 'off',
      stackedMobile: false,
    },
    tts: { engine: 'browser', baseUrl: '', model: '', voice: '', speed: 1 },
    ai: {
      activeProviderId: 'p',
      scenes: { chat: { id: 'p', model: 'scene' } },
      providers: [
        {
          id: 'p',
          name: 'P',
          model: 'default',
          models: ['default', 'scene', 'manual'],
          enabled: true,
          baseUrl: 'http://127.0.0.1:8137',
          protocol: 'openai',
          contextLimit: 8000,
          modelContextLimits: { scene: 4096 },
          modelProtocols: { manual: 'responses' },
        },
      ],
    },
  };
  expect(compressionRoute(config, {}, settings)).toEqual({ model: 'scene', budget: 4096 });
  const select = { ...settings, route: '["p","manual"]', target: '["http://127.0.0.1:8137","responses"]' };
  expect(compressionRoute(config, {}, select)).toEqual({ model: 'manual', budget: 4096 });
  expect(compressionRoute(config, { providerId: 'p', model: 'default' }, select).budget).toBe(8000);
  expect(compressionRoute(config, { providerId: 'missing' }, select).model).toBeUndefined();
  expect(compressionRoute(config, {}, { ...select, target: '["other","openai"]' }).model).toBeUndefined();
});

it('keeps auto compression opt-in and explicit older budgets intact while new settings follow the model', () => {
  expect(compressionOptions()).toMatchObject({
    enabled: false,
    recall: false,
    release: 37.5,
    recent: 6,
    material: 0,
    batch: 0,
    output: 0,
  });
  const saved = {
    ...compressionDefaults,
    enabled: true,
    material: 60000,
    batch: 8,
    output: 8192,
    release: 16.25,
  };
  cloudState.setItem(libraryStorageKey('autoCompact-v1'), JSON.stringify(saved));
  expect(compressionOptions()).toEqual(saved);
});

it('omits an inherited handoff window and keeps explicit zero and independent overrides', () => {
  const key = libraryStorageKey('autoCompact-v1');
  for (const handoffTurns of [undefined, 0, 27, undefined]) {
    saveCompression({ ...settings, recent: 15, handoffTurns });
    const saved = JSON.parse(cloudState.getItem(key)!);
    expect(Object.hasOwn(saved, 'handoffTurns')).toBe(handoffTurns !== undefined);
    expect(compressionOptions().handoffTurns).toBe(handoffTurns);
    expect(compressionOptions().recent).toBe(15);
  }
});

it('selects the most recent valid summary on the actual path and clears only the viewed tip', async () => {
  const shared = { throughId: 'first', text: 'summary across forks' };
  const main = { throughId: 'last', text: 'main answer' };
  const other = { throughId: 'sibling', text: 'different answer' };
  const saved = {
    ...session,
    activeTip: 3,
    contextSummary: main,
    contextSummaries: [
      other,
      shared,
      { throughId: 'second', text: 'question' },
      { throughId: 'last', text: '' },
    ],
  };
  const left = visibleMessages(saved.messages, 3);
  const right = visibleMessages(saved.messages, 4);
  expect(branchSummary(saved, left)).toEqual(main);
  expect(branchSummary(saved, right)).toEqual(other);
  expect(branchSummary(saved, left.slice(0, -1))).toEqual(shared);
  expect(branchSummary(saved, right.slice(0, 1))).toBeUndefined();
  expect(
    branchSummary(saved, [...right.slice(0, -1), { ...right.at(-1)!, interruption: 'stopped' }]),
  ).toEqual(shared);
  expect(branchSummary(saved, [...right.slice(0, -1), { ...right.at(-1)!, content: '  ' }])).toEqual(shared);
  expect(branchSummary({ ...saved, contextSummaries: undefined }, right)).toBeUndefined();
  expect(modelContext(right, branchSummary(saved, right))).toEqual([
    { role: 'user', content: '上文摘要\ndifferent answer' },
  ]);
  const write = vi.spyOn(api, 'upsertAiSession').mockResolvedValue({ ok: true, seq: 43, session });
  await clearBranchSummary(saved, 4);
  expect(write).toHaveBeenCalledWith('chat', expect.objectContaining({ activeTip: 4, contextSummary: null }));
  expect(saved.contextSummary).toEqual(main);
});

it('does not drop a valid recalled pair after the third hit on a legacy completion', () => {
  saveCompression({ ...settings, enabled: false });
  const pairs = Array.from({ length: 11 }, (_, i) => ['q' + i, 'a' + i]);
  const messages = pairs.flatMap(([q, a]) => [
    { role: 'user' as const, id: q, content: 'question' },
    { role: 'assistant' as const, id: a, content: 'answer' },
  ]);
  compressionTurn('chat', {}).done({
    ...receipt,
    messageId: 'a10',
    recalled: [...pairs.slice(0, 10), ['q1', 'a2']],
  });
  expect(recalledTurns('chat', messages).map((pair) => pair.answer.id)).toEqual(
    pairs.slice(0, 10).map((p) => p[1]),
  );
});

it('leaves managed reports to the hub before and after the completion event, including reports without a checkpoint', async () => {
  saveCompression(settings);
  const compressor = vi.spyOn(api, 'compressAiContext').mockResolvedValue(result);
  const key = libraryStorageKey('autoCompact-result-v1.chat');
  const policyStamp = JSON.parse(cloudState.getItem(libraryStorageKey('autoCompact-v1'))!).stamp;
  const report = {
    ...receipt,
    managed: true,
    reason: 'after',
    applied: 'cold',
    partial: true,
    toolCompaction: { covered: 6, retained: 2 },
    sessionStamp: '',
    policyStamp,
  };
  const turn = compressionTurn('chat', {}, 3);
  cloudState.setItem(key, JSON.stringify(report));
  turn.done({ ...receipt, managedCompression: true });
  turn.done(receipt);
  await Promise.resolve();
  expect(compressor).not.toHaveBeenCalled();
  expect(compressionStatus(session, 3).report).toEqual(report);
  const checkpoint = { throughId: 'first', text: '云端已准备' };
  cloudState.setItem(key, JSON.stringify({ ...report, checkpoint }));
  consumePreparedSummary('chat', 42);
  expect(preparedSummary(session, 3)).toEqual(checkpoint);
  for (const throughId of ['first', 'last']) {
    const saved = { ...session, activeTip: 3, contextSummaries: [{ throughId, text: '已采纳' }] };
    expect(preparedSummary(saved)).toBeUndefined();
  }
  expect(compressionStatus(session, 4).report).toBeUndefined();
  expect(compressionStatus({ ...session, revision: 43 }, 3).report).toBeUndefined();
  const stampKey = libraryStorageKey('autoCompact-session-v1.chat');
  cloudState.setItem(stampKey, 'active.revised');
  expect(compressionStatus(session, 3).report).toBeUndefined();
  expect(preparedSummary(session, 3)).toBeUndefined();
  cloudState.removeItem(stampKey);
  expect(preparedSummary(session, 4)).toBeUndefined();
  expect(preparedSummary({ ...session, revision: 43 }, 3)).toBeUndefined();
  saveCompression({ ...settings, recent: 3 });
  expect(preparedSummary(session, 3)).toBeUndefined();
  expect(compressionStatus(session, 3).report).toBeUndefined();
});

it('does not resubmit a managed turn or write recall while waiting for the cloud notification', async () => {
  saveCompression(settings);
  const fetcher = vi.fn(
    async () =>
      new Response('event: done\ndata: ' + JSON.stringify({ ...receipt, managedCompression: true }) + '\n\n'),
  );
  vi.stubGlobal('fetch', fetcher);
  await api.streamAiChat(
    { sessionId: 'chat', revision: 41, messages: [{ role: 'user', content: 'question' }] },
    { onDone: vi.fn() },
  );
  expect(fetcher).toHaveBeenCalledTimes(1);
  expect(cloudState.getItem(libraryStorageKey('autoCompact-result-v1.chat'))).toBeNull();
});
