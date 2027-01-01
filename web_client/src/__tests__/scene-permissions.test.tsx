import { cloudState, resetCloudState } from '../api/cloudState';
import { act } from 'react';
import { createRoot } from 'react-dom/client';
import { QueryClient, QueryClientProvider } from '@tanstack/react-query';
import { afterEach, beforeEach, expect, it, vi } from 'vitest';
import { api, libraryStorageKey } from '../api/client';
import { compressionDefaults, saveCompression } from '../api/compaction';
import { sceneEnabled, setSceneEnabled } from '../api/scenePermissions';
import { ScenePermissions } from '../components/ScenePermissions';
import { SessionDetails } from '../components/ConversationDetails';
import type { CloudServicesConfig } from '../api/types';
import { useTurnAssistance } from '../components/TurnAssistance';
import { requestOcr } from '../reader/pdfOcrEngines';
import { translateSelection } from '../reader/translationPreferences';
import { saveSelectionPreferences } from '../reader/selectionPreferences';

const calls: { url: string; data?: Record<string, unknown> }[] = [];
const messages = [{ role: 'user', content: 'Synthetic question' }];
const provider = { providerId: 'p', model: 'alternative' };
const destination = 'a'.repeat(64);
let generation = 'first';
beforeEach(() => {
  vi.stubGlobal('IS_REACT_ACT_ENVIRONMENT', true);
  vi.stubGlobal('fetch', async (url: string, init?: RequestInit) => {
    calls.push({ url, data: init?.body ? JSON.parse(String(init.body)) : undefined });
    if (url === '/api/auth/me') return Response.json({ deviceId: 'web', libraryId: 'a', generation });
    if (url === '/api/ai/chat/stream') return new Response('event: done\ndata: {"text":"saved"}\n\n');
    if (url.startsWith('/api/translate/profile')) {
      return Response.json({ provider: 'ai', scope: 'v1', available: true, destination });
    }
    return Response.json({ revision: 3, values: {}, conflicts: [], ok: true, translation: 'OK' });
  });
});
afterEach(() => {
  calls.length = 0;
  resetCloudState();
  vi.restoreAllMocks();
  vi.unstubAllGlobals();
});

it('keeps switches independent, in sync across clients and scoped to the library generation', async () => {
  await api.me();
  const host = document.createElement('main');
  const root = createRoot(host);
  try {
    act(() => root.render(<ScenePermissions />));
    const switches = [...host.querySelectorAll('input')];
    expect(switches).toHaveLength(5);
    expect(switches.every((input) => input.checked)).toBe(true);
    act(() => switches[0].click());
    expect(sceneEnabled('chat')).toBe(false);
    cloudState.setItem(libraryStorageKey('ai-scene-off-v1.ocr'), '1');
    act(() => {
      window.dispatchEvent(new CustomEvent('anx:cloud-state', { detail: cloudState.keys() }));
    });
    expect(switches.map((input) => input.checked)).toEqual([false, true, true, false, true]);
    act(() => switches[3].click());
    expect(sceneEnabled('ocr')).toBe(true);
    expect(sceneEnabled('chat')).toBe(false);
    expect(calls.map((call) => call.url)).toEqual(['/api/auth/me']);
  } finally {
    act(() => root.unmount());
    await api.logout();
  }
  try {
    generation = 'second';
    await api.me();
    expect(sceneEnabled('chat')).toBe(true);
    await api.logout();
    generation = 'first';
    await api.me();
    expect(sceneEnabled('chat')).toBe(false);
  } finally {
    await api.logout();
  }
});

it('guards overrides, retries, tools, skill trials and thought requests independently at dispatch', async () => {
  const tools = { grants: ['calculator'], webSearch: 'model', useSkills: true, verifyTools: () => true };
  const chat = { messages, ...provider, ...tools, retryMessageId: 'retry' };
  const thought = { messages, ...tools, thought: { operationId: 'id', cfi: 'anchor' } };
  setSceneEnabled('chat', false);
  await expect(api.streamAiChat(chat, {})).rejects.toThrow('已关闭对话');
  await expect(api.trySkill('instruction', 'sample', 'model')).rejects.toThrow('已关闭对话');
  expect(calls).toEqual([]);
  await api.streamAiChat(thought, {});
  setSceneEnabled('inline', false);
  setSceneEnabled('chat', true);
  await expect(api.streamAiChat(thought, {})).rejects.toThrow('@AI');
  await api.streamAiChat(chat, {});
  await api.trySkill('instruction', 'sample', 'model');
  expect(calls.map((c) => c.url)).toEqual([
    '/api/ai/chat/stream',
    '/api/ai/chat/stream',
    '/api/ai/skill-trial',
  ]);
  expect(calls[1].data).toMatchObject(provider);
  vi.spyOn(cloudState, 'getItem').mockImplementation(() => {
    throw Error('unreadable');
  });
  await expect(api.streamAiChat(chat, {})).rejects.toThrow('已关闭对话');
  expect(calls).toHaveLength(3);
});

it.each(['chat', 'inline'] as const)(
  'requests one stop for a running %s, including delayed request IDs',
  async (scene) => {
    let push!: ReadableStreamDefaultController<Uint8Array>;
    const body = new ReadableStream<Uint8Array>({
      start(controller) {
        push = controller;
      },
    });
    const writer = (event: string, value: unknown) =>
      push.enqueue(new TextEncoder().encode('event: ' + event + '\ndata: ' + JSON.stringify(value) + '\n\n'));
    const stop = vi.spyOn(api, 'stopReply').mockImplementation(async () => {
      writer('stopped', { interruption: 'stopped', text: '' });
      push.close();
      return { ok: true };
    });
    const request = vi.fn(async () => new Response(body));
    vi.stubGlobal('fetch', request);
    const onStarted = vi.fn();
    const onDone = vi.fn();
    const thought = scene === 'inline' ? { operationId: 'n', cfi: 'loc' } : undefined;
    const pending = api.streamAiChat({ messages, thought }, { onStarted, onDone });
    await vi.waitFor(() => expect(request).toHaveBeenCalledOnce());
    setSceneEnabled(scene === 'inline' ? 'chat' : 'inline', false);
    if (thought) setSceneEnabled('inline', false);
    writer('started', { requestId: 'active' });
    await vi.waitFor(() => expect(onStarted).toHaveBeenCalledOnce());
    if (!thought) {
      expect(stop).not.toHaveBeenCalled();
      setSceneEnabled('chat', false);
    }
    await pending;
    setSceneEnabled(scene, false);
    expect(stop).toHaveBeenCalledTimes(1);
    expect(stop).toHaveBeenCalledWith('active');
    expect(onDone).toHaveBeenCalledWith(expect.objectContaining({ interruption: 'stopped' }));
  },
);

it('prevents AI translation and explanation, including automatic selection during a stale-range check', async () => {
  const consent = { destination, label: 'AI' };
  saveSelectionPreferences({ translation: consent });
  await expect(
    translateSelection('sample', 'book', () => true, {
      automatic: consent,
      stillSelected: async () => {
        setSceneEnabled('translate', false);
        return true;
      },
    }),
  ).rejects.toThrow('已关闭 AI 翻译');
  for (const id of ['ai', ' AI ', undefined]) {
    await expect(api.translateTexts({ texts: ['sample'], provider: id })).rejects.toThrow('已关闭 AI 翻译');
  }
  await expect(api.explainSelection('sample', 'book')).rejects.toThrow('已关闭 AI 翻译');
  expect(calls.every((c) => !c.data)).toBe(true);
  calls.length = 0;
  await api.translateTexts({ texts: ['sample'], provider: 'ai', cachedOnly: true });
  await api.translateTexts({ texts: ['sample'], provider: 'deepl', scope: 'pinned' });
  expect(calls.map((c) => c.data)).toEqual([
    { texts: ['sample'], provider: 'ai', cachedOnly: true },
    { texts: ['sample'], provider: 'deepl', scope: 'pinned' },
  ]);
  setSceneEnabled('translate', true);
  expect(await translateSelection('sample', 'book', () => true)).toBe('OK');
  await api.explainSelection('sample', 'book');
  expect(calls[2].url).toContain('/api/preferences/');
  expect(calls[4].data).toMatchObject({ usage: 'selection', provider: 'ai', scope: 'v1' });
  expect(calls[5].url).toBe('/api/translate/explain');
});

it('blocks vision pages, formulas, text extraction and proofreading without disabling other engines', async () => {
  setSceneEnabled('ocr', false);
  for (const options of [{}, { extract: 'text' }, { extract: 'formula' }, { proofread: 'sample' }] as const) {
    await expect(requestOcr('book', 1, { engine: 'vision', scope: 'v1', ...options })).rejects.toThrow(
      '已关闭 AI 文字',
    );
  }
  expect(calls).toEqual([]);
  await expect(requestOcr('book', 1, { engine: 'local', scope: '' })).rejects.toThrow('请选择可用');
  for (const engine of ['rapid', 'mineru']) await requestOcr('book', 1, { engine, scope: 'v1' });
  setSceneEnabled('ocr', true);
  await requestOcr('book', 1, { engine: 'vision', scope: 'v1', extract: 'formula' });
  expect(calls.map((c) => c.data?.engine)).toEqual(['rapid', 'mineru', 'vision']);
});

it('pins only allowed title and follow-up choices to the original send, without issuing another request', () => {
  const key = libraryStorageKey('turn-assistance-v1');
  const pair = JSON.stringify(['fixture', 'naming']);
  const target = JSON.stringify(['https://fixture.invalid', 'openai']);
  const opted = { title: pair, titleTarget: target };
  const configure = (followUp: string) => cloudState.setItem(key, JSON.stringify({ ...opted, followUp }));
  const root = createRoot(document.createElement('main'));
  const client = new QueryClient();
  client.setQueryData(['servicesConfig'], {
    ai: {
      scenes: { title: { id: 'fixture', model: 'naming' } },
      providers: [{ id: 'fixture', model: 'naming', baseUrl: 'https://fixture.invalid', protocol: 'openai' }],
    },
  });
  let assist!: ReturnType<typeof useTurnAssistance>;
  function Panel() {
    assist = useTurnAssistance();
    return null;
  }
  try {
    act(() =>
      root.render(
        <QueryClientProvider client={client}>
          <Panel />
        </QueryClientProvider>,
      ),
    );
    configure('');
    expect(assist.startTurn().turnAssistance).toEqual({ expectedTitleModel: pair, titleTarget: target });
    setSceneEnabled('title', false);
    expect(assist.startTurn().turnAssistance).toEqual({});
    configure('independent');
    const chosen = assist.startTurn().turnAssistance;
    expect(chosen).toMatchObject({ followUp: 'independent' });
    expect(chosen).not.toHaveProperty('expectedTitleModel');
    setSceneEnabled('title', true);
    expect(assist.startTurn().turnAssistance).toMatchObject({ expectedTitleModel: pair, followUp: 'independent' });
    setSceneEnabled('chat', false);
    expect(assist.startTurn().turnAssistance).toEqual({});
    setSceneEnabled('chat', true);
    configure('inline');
    expect(assist.startTurn()).toEqual({
      sameTurnSuggestions: true,
      turnAssistance: { expectedTitleModel: pair, titleTarget: target },
    });
    expect(calls).toEqual([]);
  } finally {
    act(() => root.unmount());
    client.clear();
  }
});

it('rechecks manual title generation after confirmation, keeping manual edits available', async () => {
  const host = document.createElement('main');
  const root = createRoot(host);
  const client = new QueryClient();
  const original = {
    showModal: HTMLDialogElement.prototype.showModal,
    close: HTMLDialogElement.prototype.close,
  };
  HTMLDialogElement.prototype.showModal = HTMLDialogElement.prototype.close = vi.fn();
  const choice = { id: 'p', model: 'title' };
  const config = {
    revision: 1,
    ai: {
      activeProviderId: 'p',
      scenes: { title: choice },
      providers: [{ ...choice, name: 'fixture', baseUrl: 'http://127.0.0.1:1', protocol: 'openai' }],
    },
  } as CloudServicesConfig;
  const session = { id: 'chat', title: 'old', revision: 3, messages: [] };
  const generate = () =>
    [...host.querySelectorAll('button')].find((b) => b.textContent?.startsWith('重新生成'));
  try {
    act(() =>
      root.render(
        <QueryClientProvider client={client}>
          <SessionDetails
            session={session}
            config={config}
            onSave={vi.fn()}
            onRevision={vi.fn()}
            pinnedLabels={[]}
            disabled={false}
          />
        </QueryClientProvider>,
      ),
    );
    act(() => host.querySelector('button')!.click());
    vi.spyOn(window, 'confirm')
      .mockImplementationOnce(() => {
        setSceneEnabled('title', false);
        return true;
      })
      .mockReturnValue(true);
    await act(async () => generate()!.click());
    expect(calls).toEqual([]);
    expect(generate()).toBeUndefined();
    expect(host.querySelector<HTMLInputElement>('input[aria-label="对话标题"]')!.matches(':enabled')).toBe(
      true,
    );
    act(() => setSceneEnabled('title', true));
    expect(calls).toEqual([]);
    await act(async () => generate()!.click());
    expect(calls).toEqual([
      { url: '/api/ai/maintenance/title', data: expect.objectContaining({ action: 'generate', fullTurn: true }) },
    ]);
  } finally {
    act(() => root.unmount());
    Object.assign(HTMLDialogElement.prototype, original);
    client.clear();
  }
});

it('stops automatic and chat-routed compression without rewriting the separate manual choice', async () => {
  setSceneEnabled('chat', false);
  saveCompression({ ...compressionDefaults, enabled: true });
  await expect(api.compressAiContext('id', 1, 0, undefined, provider)).rejects.toThrow('已关闭对话');
  saveCompression({ ...compressionDefaults, route: '["p","independent"]', enabled: true });
  expect((await api.compressAiContext('id', 1, 0, { messageId: 'm' })).skipped).toBe(true);
  expect(calls).toEqual([]);
  await api.compressAiContext('id', 1, 0);
  expect(calls.map((c) => c.url)).toEqual(['/api/ai/compress']);
});
