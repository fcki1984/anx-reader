import { act } from 'react';
import { createRoot } from 'react-dom/client';
import { QueryClient, QueryClientProvider } from '@tanstack/react-query';
import { afterEach, beforeEach, expect, it, vi } from 'vitest';
import { bindCloudState, resetCloudState } from '../api/cloudState';
import { api } from '../api/client';
import { resumeCloud, cloudAvailable } from '../api/cloudConnection';
import { firstAlert, savedProgress, sendTurn, turnLink, useAiTurns } from '../api/aiTurns';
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
