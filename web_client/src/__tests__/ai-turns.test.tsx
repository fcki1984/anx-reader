import { act } from 'react';
import { createRoot } from 'react-dom/client';
import { QueryClient, QueryClientProvider } from '@tanstack/react-query';
import { afterEach, beforeEach, expect, it, vi } from 'vitest';
import { bindCloudState, resetCloudState } from '../api/cloudState';
import { api, libraryStorageKey } from '../api/client';
import { endCloudVisit, resumeCloud, cloudAvailable } from '../api/cloudConnection';
import { firstAlert, savedProgress, sendTurn, turnLink, useAiTurns, useMarkRead, viewTurn } from '../api/aiTurns';
import type { AiTurn } from '../api/types';

const live: AiTurn = {
  submissionId: 'original', requestId: 'generation', seq: 4, updatedAtMs: 1, unread: false,
  status: 'running', canStop: true, sessionId: 'thread', questionId: 'q',
  revision: 3, text: '已有的部分回答',
};
const data = { submissionId: live.submissionId, sessionId: 'thread', messages: [{ role: 'user', content: '问题' }] };
let client: QueryClient;
beforeEach(() => {
  vi.stubGlobal('IS_REACT_ACT_ENVIRONMENT', true);
  client = new QueryClient({ defaultOptions: { queries: { retry: false } } });
});
afterEach(() => {
  client.clear();
  resetCloudState();
  resumeCloud();
  vi.unstubAllGlobals();
  vi.restoreAllMocks();
  for (const cleanup of cleanups.splice(0)) cleanup();
});

it('does not replace a provisional answer with an earlier repeated announcement', () => {
  const phase = { name: 'assistant_progress', status: 'success' as const, text: '公开说明' };
  const seen = [phase, { name: 'calculator', status: 'success' as const }];
  expect(savedProgress('公开', seen, seen)).toBe(false);
  expect(savedProgress('公开', seen, [...seen, { ...phase, name: 'calculator' }])).toBe(false);
  expect(savedProgress('公开', seen, [...seen, { ...phase, status: 'failed' }])).toBe(false);
  expect(savedProgress('私下内容', seen, [...seen, phase])).toBe(false);
  expect(savedProgress('公开', seen, [...seen, phase])).toBe(true);
});

it('looks up the exact submission after an empty SSE response, without another generation or stop', async () => {
  const fetcher = vi.fn(async (url: string) => {
    if (url === '/api/ai/chat/stream') return new Response('');
    if (url === '/api/ai/turns?submissionId=original') return Response.json({ turns: [live] });
    throw new Error('unexpected URL ' + url);
  });
  vi.stubGlobal('fetch', fetcher);
  const onAccepted = vi.fn();
  await sendTurn(client, new AbortController().signal, data, { onAccepted });
  expect(onAccepted).toHaveBeenCalledWith(live);
  expect(fetcher.mock.calls.map(([url]) => url)).toEqual(['/api/ai/chat/stream', '/api/ai/turns?submissionId=original']);
});

it('checks an ambiguous network write by ID on reconnect and keeps it out of another library', async () => {
  const identity = { deviceId: 'synthetic', libraryId: 'demo', generation: '1' };
  const lookup = vi.spyOn(api, 'listAiTurns').mockResolvedValue({ turns: [live] });
  const network = vi.fn(async (url: string) => {
    if (url === '/api/auth/me') return Response.json(identity);
    if (url === '/api/auth/logout') return Response.json({ ok: true });
    throw new TypeError('connection lost');
  });
  vi.stubGlobal('fetch', network);
  await api.me();
  bindCloudState(identity);
  await expect(sendTurn(client, new AbortController().signal, data, {})).rejects.toThrow();
  expect(cloudAvailable()).toBe(false);
  expect(lookup).not.toHaveBeenCalled();
  resumeCloud();
  function Monitor() { useAiTurns(); return null; }
  const root = createRoot(document.createElement('main'));
  const mount = async () => {
    await api.me();
    bindCloudState(identity);
    await act(async () => root.render(<QueryClientProvider client={client}><Monitor key={identity.libraryId} /></QueryClientProvider>));
    await act(async () => { await new Promise(resolve => setTimeout(resolve, 15)); });
  };
  try {
    resetCloudState();
    await api.logout();
    identity.libraryId = 'different';
    await mount();
    expect(lookup).not.toHaveBeenCalledWith({ submissionId: 'original' });
    resetCloudState();
    await api.logout();
    identity.libraryId = 'demo';
    await mount();
    expect(lookup).toHaveBeenCalledWith({ submissionId: 'original' });
    expect(network.mock.calls.filter(([url]) => url === '/api/ai/chat/stream')).toHaveLength(1);
  } finally { await act(async () => root.unmount()); }
});

it('checks a lost gateway response before showing an error and skips lookup for rejected local grants', async () => {
  const fetcher = vi.fn(async (url: string) => {
    if (url === '/api/ai/chat/stream') return new Response('', { status: 502 });
    if (url === '/api/ai/turns?submissionId=original') return Response.json({ turns: [live] });
    throw new Error('unexpected URL ' + url);
  });
  vi.stubGlobal('fetch', fetcher);
  const onError = vi.fn();
  const onAccepted = vi.fn();
  await sendTurn(client, new AbortController().signal, data, { onError, onAccepted });
  expect(onAccepted).toHaveBeenCalledWith(live);
  expect(onError).not.toHaveBeenCalled();
  await expect(sendTurn(client, new AbortController().signal, {
    ...data, submissionId: 'not-sent', verifyTools: () => false,
  }, {})).rejects.toThrow('权限已变化');
  expect(fetcher).toHaveBeenCalledTimes(2);
});

it('routes unread replies to their question or floor, ahead of running tasks', () => {
  const reply = { ...live, unread: true, status: 'done' as const };
  expect(firstAlert([live, reply])).toBe(reply);
  expect(turnLink(reply)).toBe('/ai?session=thread&message=q');
  expect(turnLink({ ...reply, messageId: 'earlier' })).toBe('/ai?session=thread&message=q&answer=earlier');
  expect(turnLink({ ...reply, retryMessageId: 'previous', status: 'failed' }))
    .toBe('/ai?session=thread&message=previous&answer=previous');
  expect(turnLink({ ...live, retryMessageId: 'previous' })).toBe('/ai?session=thread&message=q&answer=previous');
  expect(turnLink({ ...reply, retryMessageId: 'previous', messageId: 'new' }))
    .toBe('/ai?session=thread&message=q&answer=new');
  expect(turnLink({ ...reply, retryMessageId: 'q' })).toBe('/ai?session=thread&message=q');
  expect(turnLink({ ...reply, sessionId: undefined, thoughtId: 'one&two', bookKey: 'book/id' }))
    .toBe('/notes?book=book%2Fid&thought=one%26two');
});

const cleanups: (() => void)[] = [];
function events<T>(event: string) {
  const values: T[] = [];
  const listener = (e: Event) => values.push((e as CustomEvent<T>).detail);
  window.addEventListener(event, listener);
  cleanups.push(() => window.removeEventListener(event, listener));
  return values;
}
type Alert = { message: string; label?: string; onClick?: () => void };
function pendingStream() {
  let release!: () => void;
  let callbacks!: Parameters<typeof api.streamAiChat>[1];
  const gate = new Promise<void>(resolve => { release = resolve; });
  const send = vi.spyOn(api, 'streamAiChat').mockImplementation(async (_, handlers) => {
    callbacks = handlers;
    handlers.onDispatch?.();
    handlers.onAccepted?.({ requestId: live.requestId, submissionId: live.submissionId });
    await gate;
  });
  const controller = new AbortController();
  const request = sendTurn(client, controller.signal, { ...data, retryMessageId: 'old-answer' }, {});
  const finish = async (status: 'done' | 'stopped' | 'interrupted' | 'failed') => {
    if (status === 'failed') callbacks.onError?.('合成的服务错误');
    else callbacks.onDone?.({ text: '合成回复', citations: [], interruption: status === 'done' ? undefined : status });
    release();
    await request;
  };
  return { send, leave: () => controller.abort(), finish };
}

it('looks up the latest answer branch even when an old running notice was clicked', async () => {
  const notices = events<Alert>('anx:notice');
  const links = events<string>('anx:view-turn');
  const latest = { ...live, retryMessageId: 'old-answer', status: 'done' as const, messageId: 'new-version', seq: 5 };
  const lookup = vi.spyOn(api, 'listAiTurns').mockResolvedValueOnce({
    turns: [{ ...live, retryMessageId: 'old-answer' }],
  }).mockResolvedValue({ turns: [latest] });
  const stream = pendingStream();
  stream.leave();
  await vi.waitFor(() => expect(notices).toHaveLength(1));
  expect(links).toEqual([]);
  expect(notices[0]).toMatchObject({ message: '正在后台回答', label: '查看' });
  await stream.finish('done');
  expect(notices.map(n => n.message)).toEqual(['正在后台回答', '后台回答已完成']);
  expect(links).toEqual([]);
  notices[0].onClick?.();
  await vi.waitFor(() => expect(links).toEqual(['/ai?session=thread&message=q&answer=new-version']));
  expect(lookup.mock.calls).toEqual([[{ submissionId: 'original' }], [{ submissionId: 'original' }]]);
  expect(stream.send).toHaveBeenCalledOnce();
});

it.each([
  ['failed', '后台回答失败'], ['interrupted', '后台回答中断'], ['stopped', '后台回答已停止'],
] as const)('reports a detached %s once even when the stream wins the race against the lookup', async (status, label) => {
  const alerts = events<Alert>('anx:notice');
  const links = events<string>('anx:view-turn');
  const lookup = vi.spyOn(api, 'listAiTurns').mockResolvedValue({ turns: [live] });
  const stream = pendingStream();
  stream.leave();
  await stream.finish(status);
  expect(alerts).toMatchObject([{ message: label, label: '查看' }]);
  expect(links).toEqual([]);
  lookup.mockResolvedValue({ turns: [{ ...live, status, retryMessageId: 'old', unread: true, seq: 5 }] });
  alerts[0].onClick?.();
  await vi.waitFor(() => expect(links).toEqual(['/ai?session=thread&message=old&answer=old']));
  expect(stream.send).toHaveBeenCalledOnce();
});

it('does not announce a foreground answer or follow an expired notification into another visit', async () => {
  const alerts = events<Alert>('anx:notice');
  const links = events<string>('anx:view-turn');
  const lookup = vi.spyOn(api, 'listAiTurns').mockResolvedValue({ turns: [live] });
  const first = pendingStream();
  await first.finish('done');
  expect(alerts).toEqual([]);
  const second = pendingStream();
  second.leave();
  await vi.waitFor(() => expect(alerts).toHaveLength(1));
  endCloudVisit();
  alerts[0].onClick?.();
  await second.finish('done');
  expect(lookup).toHaveBeenCalledOnce();
  expect(links).toEqual([]);
  expect(alerts).toHaveLength(1);
});

it('ignores a stale click result, and never opens a missing or different submission', async () => {
  const links = events<string>('anx:view-turn');
  let release!: (result: { turns: AiTurn[] }) => void;
  const late = new Promise<{ turns: AiTurn[] }>(resolve => { release = resolve; });
  const thought = { ...live, sessionId: undefined, submissionId: 'floor', bookKey: 'book', thoughtId: 'parent' };
  const lookup = vi.spyOn(api, 'listAiTurns').mockReturnValueOnce(late).mockResolvedValue({ turns: [thought] });
  const slow = viewTurn(client, live.submissionId);
  await viewTurn(client, thought.submissionId);
  release({ turns: [live] });
  await slow;
  expect(links).toEqual(['/notes?book=book&thought=parent']);
  await viewTurn(client, 'different');
  lookup.mockResolvedValue({ turns: [] });
  await viewTurn(client, 'missing');
  expect(links).toHaveLength(1);
});

it('synchronizes a missed session and thought update once across duplicate observers without replaying old alerts', async () => {
  const notices = events<Alert>('anx:notice');
  const note = { ...live, submissionId: 'note', bookKey: 'book', cfi: 'anchor', thoughtId: 'floor', sessionId: undefined };
  const old = { ...live, submissionId: 'old', status: 'done' as const, unread: true };
  const lookup = vi.spyOn(api, 'listAiTurns').mockResolvedValue({ turns: [old] });
  const invalidate = vi.spyOn(client, 'invalidateQueries');
  const root = createRoot(document.createElement('main'));
  function Monitor() { useAiTurns(); return null; }
  async function refresh(turns: AiTurn[]) {
    lookup.mockResolvedValue({ turns });
    invalidate.mockClear();
    await act(async () => {
      await client.invalidateQueries({ queryKey: ['aiTurns'] });
      await new Promise(resolve => setTimeout(resolve, 10));
    });
    return invalidate.mock.calls.map(([arg]) => arg?.queryKey);
  }
  try {
    await act(async () => root.render(<QueryClientProvider client={client}><Monitor /><Monitor /></QueryClientProvider>));
    await act(async () => { await new Promise(resolve => setTimeout(resolve, 10)); });
    expect(notices).toEqual([]);
    const arrivals = await refresh([live, note, old]);
    expect(arrivals).toEqual([['aiTurns'], ['aiSessions'], ['bookNotes', 'book'], ['notes', 'all']]);
    const settled = { ...live, seq: 5, status: 'done' as const, messageId: 'answer', unread: true };
    const changes = await refresh([settled, note, old]);
    expect(changes).toEqual([['aiTurns'], ['aiSessions']]);
    expect(notices.map(n => n.message)).toEqual(['后台回答已完成']);
    expect(await refresh([settled, note, old])).toEqual([['aiTurns']]);
    expect(await refresh([note, old])).toEqual([['aiTurns']]);
    expect(notices).toHaveLength(1);
  } finally { await act(async () => root.unmount()); }
});

it('waits for visibility and a fresh path, deduplicates reads and keeps a newer receipt unread', async () => {
  const receipt = { ...live, unread: true, status: 'done' as const, messageId: 'old' };
  const newer = { ...receipt, seq: 6, messageId: 'new' };
  const prefix = ['aiTurns', libraryStorageKey('aiTurns')];
  const summary = [...prefix, undefined], detail = [...prefix, { sessionId: live.sessionId }];
  client.setQueryData(summary, { turns: [receipt] });
  client.setQueryData(detail, { turns: [receipt] });
  let release!: () => void;
  const pending = new Promise<void>(resolve => { release = resolve; });
  const read = vi.spyOn(api, 'readAiTurn').mockImplementation(async () => { await pending; return { ok: true }; });
  const visibility = vi.spyOn(document, 'visibilityState', 'get').mockReturnValue('hidden');
  const root = createRoot(document.createElement('main'));
  function Monitor({ ready }: { ready: boolean }) { useMarkRead([receipt], () => true, ready); return null; }
  const render = (ready: boolean) => act(async () => root.render(
    <QueryClientProvider client={client}><Monitor ready={ready} /><Monitor ready={ready} /></QueryClientProvider>,
  ));
  try {
    await render(true);
    expect(read).not.toHaveBeenCalled();
    visibility.mockReturnValue('visible');
    await render(false);
    expect(read).not.toHaveBeenCalled();
    await render(true);
    expect(read.mock.calls).toEqual([['original', 4]]);
    client.setQueryData(summary, { turns: [newer] });
    await act(async () => { release(); await pending; });
    expect(client.getQueryData(summary)).toEqual({ turns: [newer] });
    expect(client.getQueryData(detail)).toEqual({ turns: [{ ...receipt, unread: false }] });
  } finally { await act(async () => root.unmount()); }
});

it('opens an archived book session outside the book panel that only lists active sessions', async () => {
  const links = events<string>('anx:view-turn');
  const intercept = (event: Event) => event.preventDefault();
  window.addEventListener('anx:reader-turn', intercept);
  cleanups.push(() => window.removeEventListener('anx:reader-turn', intercept));
  const session = { id: 'thread', bookKey: 'book', archived: true, messages: [] };
  vi.spyOn(api, 'listAiTurns').mockResolvedValue({
    turns: [{ ...live, bookKey: 'book', status: 'done', messageId: 'old', session }],
  });
  await viewTurn(client, live.submissionId);
  expect(links).toEqual(['/ai?session=thread&message=q&answer=old']);
});

it('does not clear unread state until the server confirms the exact receipt', async () => {
  const receipt = { ...live, unread: true, status: 'done' as const, messageId: 'old' };
  const key = ['aiTurns', libraryStorageKey('aiTurns'), undefined];
  client.setQueryData(key, { turns: [receipt] });
  const read = vi.spyOn(api, 'readAiTurn').mockResolvedValueOnce({ ok: false }).mockResolvedValue({ ok: true });
  const root = createRoot(document.createElement('main'));
  function Monitor() { useMarkRead([receipt], () => true); return null; }
  try {
    await act(async () => root.render(<QueryClientProvider client={client}><Monitor /></QueryClientProvider>));
    expect(client.getQueryData(key)).toEqual({ turns: [receipt] });
    await act(async () => { document.dispatchEvent(new Event('visibilitychange')); });
    expect(read).toHaveBeenCalledTimes(2);
    expect(client.getQueryData(key)).toEqual({ turns: [] });
  } finally { await act(async () => root.unmount()); }
});

it('reports a new background result between polls without replaying it on remount', async () => {
  const notices = events<Alert>('anx:notice');
  const lookup = vi.spyOn(api, 'listAiTurns').mockResolvedValue({ turns: [] });
  const root = createRoot(document.createElement('main'));
  function Monitor() { useAiTurns(); return null; }
  const mount = (key: number) => act(async () => root.render(
    <QueryClientProvider client={client}><Monitor key={key} /></QueryClientProvider>,
  ));
  try {
    await mount(1);
    await act(async () => { await new Promise(resolve => setTimeout(resolve, 10)); });
    lookup.mockResolvedValue({ turns: [{ ...live, status: 'failed', unread: true, seq: 5 }] });
    await act(async () => {
      await client.invalidateQueries({ queryKey: ['aiTurns'] });
      await new Promise(resolve => setTimeout(resolve, 10));
    });
    expect(notices.map(n => n.message)).toEqual(['后台回答失败']);
    await mount(2);
    await act(async () => { await new Promise(resolve => setTimeout(resolve, 10)); });
    expect(notices).toHaveLength(1);
  } finally { await act(async () => root.unmount()); }
});
