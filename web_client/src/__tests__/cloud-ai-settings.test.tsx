import { act } from 'react';
import { createRoot } from 'react-dom/client';
import type { UseQueryResult } from '@tanstack/react-query';
import { afterEach, beforeEach, expect, it, vi } from 'vitest';
import { api, libraryStorageKey } from '../api/client';
import { bindCloudState, cloudState, resetCloudState, snapshotReceiver } from '../api/cloudState';
import {
  cancelCompression,
  compressionDefaults,
  compressionOptions,
  compressionPaused,
  compressionTurn,
  preparedSummary,
  recalledTurns,
  resetSessionCompression,
  saveCompression,
} from '../api/compaction';
import { useChatModel } from '../api/chatModel';
import { conversationTools } from '../api/conversationTools';
import {
  finishMerge,
  forgetMemories,
  lastUsed,
  localMemory,
  memoryReport,
  memorySettings,
  mergeReceipt,
  pendingMerges,
  recordLastUse,
  reportMemory,
  saveLocalMemory,
  saveMemorySettings,
  usedEdition,
} from '../api/personalMemory';
import { sceneEnabled, sceneLabels, setSceneEnabled } from '../api/scenePermissions';
import { aiTabChoice, forgetSessionSettings, rememberAiTab } from '../api/sessionChoice';
import { enableSkill, enabledSkills, previousDraft, savePrevious } from '../api/skillSelection';
import type { AiScene, AiSession, CloudServicesConfig } from '../api/types';
import { useChatDisplay } from '../components/ChatDisplay';
import { MessageInputSetting } from '../components/MessageInput';
import { ThoughtDefaults, ThoughtTools, ToolDefaults, useToolPermissions, type ToolPermissions } from '../components/ToolPermissions';
import { assistanceOptions } from '../components/TurnAssistance';
import { useAiSettings } from '../components/useAiSettings';
import { useChatScroll } from '../components/useChatScroll';

const session: AiSession = {
  id: 's',
  bookKey: 'book',
  revision: 3,
  title: '上一问',
  scope: 'whole_book',
  messages: [
    { id: 'q', role: 'user', content: 'original question' },
    { id: 'a', role: 'assistant', content: 'original answer' },
  ],
};
const config = {
  ai: {
    activeProviderId: 'site',
    providers: [
      {
        id: 'site',
        name: '合成',
        model: 'main',
        models: ['second', 'agent'],
        baseUrl: 'https://test.invalid',
        protocol: 'openai',
        apiKey: 'never-copy-me',
      },
    ],
  },
  search: { baseUrl: 'https://search.invalid' },
} as CloudServicesConfig;
const route = '["site","agent","https://test.invalid","openai"]';
const book = { bookKey: 'extra', fileSha256: 'f'.repeat(64) };
const skillRevision = 'a'.repeat(64);
const cloud: Record<string, string> = {};
const requests: Record<string, unknown>[] = [];
let device = '';
let host: HTMLElement;
let root: ReturnType<typeof createRoot>;

async function open(id: string) {
  if (device) {
    act(() => root.unmount());
    await cloudState.flush();
    cancelCompression();
    resetCloudState();
    localStorage.clear();
    sessionStorage.clear();
  }
  device = id;
  bindCloudState(await api.me(), cloud, async (edits) => {
    for (const { key, value } of edits) {
      if (value === null) delete cloud[key];
      else cloud[key] = value;
    }
    return Object.fromEntries(edits.map(({ key, value }) => [key, value]));
  });
  host = document.createElement('main');
  root = createRoot(host);
}

beforeEach(async () => {
  vi.stubGlobal('IS_REACT_ACT_ENVIRONMENT', true);
  vi.stubGlobal('fetch', async (path: string, init?: RequestInit) => {
    if (path === '/api/auth/me')
      return Response.json({ deviceId: device, libraryId: 'library', generation: 'generation' });
    if (path !== '/api/ai/chat/stream') throw Error('unexpected request ' + path);
    requests.push(JSON.parse(String(init?.body)));
    const n = requests.length;
    return new Response(
      'event: done\ndata: ' +
        JSON.stringify({
          messageId: 'answer-' + n,
          revision: 3 + n,
          text: 'synthetic',
        }) +
        '\n\n',
    );
  });
  await open('A');
});
afterEach(() => {
  act(() => root.unmount());
  device = '';
  resetCloudState();
  cancelCompression();
  for (const key of Object.keys(cloud)) delete cloud[key];
  requests.length = 0;
  localStorage.clear();
  sessionStorage.clear();
  vi.useRealTimers();
  vi.restoreAllMocks();
  vi.unstubAllGlobals();
});

it('reloads all default grants and scene switches, layout and keyboard from the same cloud library', async () => {
  let display!: ReturnType<typeof useChatDisplay>;
  function Panel() {
    display = useChatDisplay();
    return (
      <>
        <ToolDefaults />
        <ToolDefaults skills />
        <MessageInputSetting />
      </>
    );
  }
  const selects = () => [...host.querySelectorAll('select')];
  const enter = () => host.querySelector<HTMLInputElement>('[aria-label="回车发送"]')!;
  localStorage.setItem(libraryStorageKey('tool-defaults-v1'), '{"calculator":true}');
  localStorage.setItem(libraryStorageKey('localChatScene.enterSendsMessage'), 'true');
  act(() => root.render(<Panel />));
  expect(enter().checked).toBe(false);
  expect(selects()).toHaveLength(27);
  expect(selects().every((s) => s.value === 'ask')).toBe(true);
  for (const select of selects()) {
    act(() => {
      select.value = select.getAttribute('aria-label') === '联网搜索默认权限' ? 'off' : 'on';
      select.dispatchEvent(new Event('change', { bubbles: true }));
    });
  }
  const scenes = Object.keys(sceneLabels) as AiScene[];
  const layout = {
    font: 20,
    mode: 'split',
    edge: 'bottom',
    width: 540,
    height: 630,
    sessions: 'single',
  } as const;
  act(() => {
    for (const scene of scenes) setSceneEnabled(scene, false);
    enter().click();
    display.update(layout);
  });
  await open('B');
  act(() => root.render(<Panel />));
  expect(display.values).toEqual(layout);
  expect(enter().checked).toBe(true);
  expect(selects().filter((s) => s.value === 'on')).toHaveLength(26);
  expect(
    selects()
      .find((s) => s.value === 'off')
      ?.getAttribute('aria-label'),
  ).toBe('联网搜索默认权限');
  expect(scenes.map(sceneEnabled)).toEqual([false, false, false, false, false]);
  act(() => {
    expect(
      snapshotReceiver()({
        'localChatScene.enterSendsMessage': 'false',
        'chat.display': JSON.stringify({ ...layout, font: 13 }),
        'ai-scene-off-v1.chat': null,
      }),
    ).toBe(true);
  });
  expect(display.values.font).toBe(13);
  expect(enter().checked).toBe(false);
  expect(sceneEnabled('chat')).toBe(true);
  expect(sceneEnabled('inline')).toBe(false);
});

it('pins the first submission to its newly assigned session until the model request starts', async () => {
  let model!: ReturnType<typeof useChatModel>;
  function Chat() {
    model = useChatModel(null, { data: config } as UseQueryResult<CloudServicesConfig>, () => {});
    return null;
  }
  act(() => root.render(<Chat />));
  act(() => model.choose('["site","second"]'));
  const submitting = model;
  act(() => submitting.remember('created'));
  expect(submitting.current()).toBe(true);
  await cloudState.flush();
  act(() => {
    expect(snapshotReceiver()({ 'chat-choice-v1.created': JSON.stringify({ model: null }) })).toBe(true);
  });
  expect(submitting.current()).toBe(false);
});

it('restores per-session model and permissions, sending one-off material exactly once', async () => {
  let permissions!: ToolPermissions;
  let model!: ReturnType<typeof useChatModel>;
  function Chat({
    active = session,
    services = config,
  }: {
    active?: AiSession;
    services?: CloudServicesConfig;
  }) {
    permissions = useToolPermissions(active.id, { book: true });
    model = useChatModel(
      active,
      {
        data: services,
        refetch: async () => ({ data: services, isSuccess: true }),
      } as UseQueryResult<CloudServicesConfig>,
      () => {},
    );
    return permissions.controls;
  }
  const send = async () => {
    const tools = conversationTools(
      permissions.options,
      {
        ...config,
        ai: { ...config.ai, taskDefaults: { webAgent: { id: 'site', model: 'agent' } } },
      },
      { bookKey: 'book', scope: 'notes' },
    );
    if (typeof tools === 'string') throw Error(tools);
    await api.streamAiChat(
      {
        ...tools,
        ...model.request,
        sessionId: 's',
        revision: 3,
        messages: [{ role: 'user', content: 'request' }],
      },
      {},
    );
  };
  act(() => root.render(<Chat />));
  act(() => {
    enableSkill('wanted', skillRevision);
    enableSkill('other', skillRevision);
    model.choose('["site","second"]');
    model.chooseScope('notes');
    permissions.change({
      ...permissions.options,
      grants: ['calculator', 'personal_memory'],
      webSearch: config.search!.baseUrl,
      searchBook: true,
      searchNotes: true,
      useSkills: true,
      skillIds: ['wanted'],
      webTrail: 'one-search',
      otherBooks: [{ bookKey: book.bookKey, fileSha256: book.fileSha256, title: '另选书' }],
    });
  });
  await send();
  expect(requests[0]).toMatchObject({
    otherBooks: [book],
  });
  await open('B');
  act(() => root.render(<Chat />));
  expect(model.scope).toBe('notes');
  expect(await model.verify()).toBe(true);
  expect(permissions.options).not.toHaveProperty('memoryAgent');
  expect(requests[0]).not.toHaveProperty('memoryEnabled');
  expect(lastUsed('s', 'answer-1')).toEqual([]);
  expect(usedEdition('s', 'answer-1', 'extra')).toBe(book.fileSha256);
  expect(JSON.stringify(cloud)).not.toMatch(/attached once|one-search|never-copy-me|original answer/);
  await send();
  expect(requests[1]).toMatchObject({
    providerId: 'site',
    model: 'second',
    webSearch: 'https://search.invalid',
    webAgent: '["site","agent"]',
    webTarget: '["https://test.invalid","openai"]',
    searchNotes: true,
    searchBook: true,
    grants: ['calculator', 'personal_memory'],
    customSkills: { wanted: skillRevision },
  });
  for (const field of [
    'memory',
    'otherBooks',
    'otherBookAgent',
    'discussionGrant',
    'replyGrant',
    'semanticModel',
  ])
    expect(requests[1]).not.toHaveProperty(field);
  expect(requests[1].webTrail).toMatch(/^[a-f0-9]{32}$/);
  expect(requests[1].webTrail).not.toBe(requests[0].webTrail);
  expect(lastUsed('s', 'answer-2')).toEqual([]);
  expect(lastUsed('s', 'answer-1')).toEqual([]);
  await cloudState.flush();
  act(() => {
    expect(snapshotReceiver()({ 'tool-defaults-v1': '{"calculator":false,"search_web":false}' })).toBe(true);
  });
  expect(permissions.options.grants).toEqual(['personal_memory']);
  expect(permissions.options.webSearch).toBeUndefined();
  act(() => root.render(<Chat active={{ ...session, id: 'elsewhere' }} />));
  expect(permissions.options.grants).toEqual([]);
  expect(permissions.options.useSkills).toBe(false);
  expect(model.value).toBe('unavailable');
  expect(model.issue).toContain('无法确认原供应商和模型');
  expect(model.scope).toBeUndefined();
  act(() =>
    root.render(
      <Chat
        services={{
          ...config,
          ai: {
            ...config.ai,
            providers: [{ ...config.ai.providers[0], baseUrl: 'https://changed.invalid' }],
          },
        }}
      />,
    ),
  );
  expect(model.modelIssue).toContain('地址或协议已变化');
  expect(await model.verify()).toBe(false);
  act(() =>
    root.render(
      <Chat
        active={{
          ...session,
          modelSelection: 'scene',
          messages: [...session.messages, { role: 'assistant', id: 'latest', content: 'server' }],
        }}
      />,
    ),
  );
  expect(model.value).toBe('["site","second"]');
  expect(model.scope).toBeUndefined();
  saveLocalMemory('7');
  expect(lastUsed('s', 'answer-1')).toEqual([]);
  expect(usedEdition('s', 'answer-1', 'extra')).toBe(book.fileSha256);
});

it('merges edits to different fields and restores title, suggestions, extraction and compression settings', async () => {
  const assistanceKey = libraryStorageKey('turn-assistance-v1');
  let form!: ReturnType<typeof useAiSettings<ReturnType<typeof assistanceOptions>>>;
  function Panel() {
    form = useAiSettings(assistanceKey, assistanceOptions);
    return null;
  }
  act(() => root.render(<Panel />));
  act(() => form.set({ ...form.values, followUp: 'inline' }));
  const title = { title: '["site","agent"]', titleTarget: '["https://test.invalid","openai"]' };
  act(() => {
    expect(snapshotReceiver()({ 'turn-assistance-v1': JSON.stringify(title) })).toBe(true);
  });
  expect(form.values).toMatchObject({ ...title, followUp: 'inline' });
  cloudState.setItem(assistanceKey, JSON.stringify(form.merge(form.values)));
  const extraction = { enabled: true, route, rules: 'limit to stated preferences', effort: 'low' };
  saveMemorySettings(extraction);
  const policy = {
    ...compressionDefaults,
    enabled: true,
    route: title.title,
    target: title.titleTarget,
    effort: 'high',
    trigger: 80,
    release: 33,
    recent: 2,
    output: 1024,
    material: 4000,
    batch: 3,
    retries: 1,
    timeout: 60,
    concurrency: 2,
    recall: true,
    template: 'synthetic rule',
  };
  saveCompression(policy);
  resetSessionCompression('other', true);
  const compress = vi.spyOn(api, 'compressAiContext').mockResolvedValue({
    ok: true,
    throughId: 'a',
    summary: 'ready for this branch',
  });
  const active = {
    ...session,
    revision: 6,
    messages: [...session.messages, { role: 'assistant' as const, id: 'later', content: 'next answer' }],
  };
  compressionTurn('s', {}, 4).done({ revision: 6, messageId: 'later', recalled: [['q', 'a']] });
  await vi.waitFor(() => expect(preparedSummary(active)).toBeDefined());
  await open('B');
  expect(assistanceOptions()).toMatchObject({ ...title, followUp: 'inline' });
  expect(memorySettings()).toEqual({ attachAll: false, scope: '', ...extraction });
  expect(compressionOptions()).toEqual(policy);
  expect(compressionPaused('other')).toBe(true);
  expect(compressionPaused('s')).toBe(false);
  expect(compress).toHaveBeenCalledOnce();
  expect(preparedSummary(active)).toEqual({ throughId: 'a', text: 'ready for this branch' });
  expect(preparedSummary(active, 1)).toBeUndefined();
  expect(preparedSummary({ ...active, revision: 7 })).toBeUndefined();
  expect(preparedSummary({ ...active, id: 'other' })).toBeUndefined();
  expect(recalledTurns('s', active.messages)).toHaveLength(1);
  expect(recalledTurns('other', active.messages)).toHaveLength(0);
  expect(JSON.stringify(cloud)).not.toMatch(/original question|next answer/);
  resetSessionCompression('s', true);
  await open('C');
  expect(compressionPaused('s')).toBe(true);
  expect(preparedSummary(active)).toBeUndefined();
  expect(compress).toHaveBeenCalledOnce();
});

it.each([
  ['global', { id: 'chosen', bookKey: '' }, 'previous', 'chosen'],
  ['new global chat', { id: '', bookKey: '' }, 'previous', ''],
  ['book', { id: 'book-chat', bookKey: 'book' }, 'previous', 'previous'],
  ['book without global history', { id: 'book-chat', bookKey: 'book' }, undefined, ''],
  ['no active tab', undefined, 'previous', 'previous'],
] as const)('reads 2.1.12 cloud choices with %s without rewriting any saved keys', async (_, tab, global, expected) => {
  cloud['chat.last."book"'] = 'book-chat';
  if (tab) cloud['chat.active-tab'] = JSON.stringify(tab);
  if (global !== undefined) cloud['chat.last.""'] = global;
  const before = { ...cloud };
  await open('B');
  expect(aiTabChoice()).toEqual({ id: expected, bookKey: '' });
  await open('C');
  expect(aiTabChoice()).toEqual({ id: expected, bookKey: '' });
  expect(cloud).toEqual(before);
});

it('keeps merge recovery, skill revisions, memory usage and explicit session choices across browsers', async () => {
  const items = ['1', '2'].map((id) => ({
    id,
    revision: 'r' + id,
    data: { text: 'memory ' + id, tags: [] },
  }));
  const prior = { name: '旧版本'.repeat(40), body: '旧指令'.repeat(4000) + '末字' };
  savePrevious('skills', 's', 'revision', prior);
  savePrevious('roles', 'r', 'revision', prior);
  enableSkill('s', skillRevision);
  saveLocalMemory('1', { paused: true, source: 'source' });
  reportMemory('s', { ids: ['2'], usage: { inputTokens: 10, outputTokens: 4, cacheReadTokens: 1 } });
  const merge = mergeReceipt(items, { source: '手动合并' });
  rememberAiTab('global');
  cloudState.setItem(libraryStorageKey('chat.last."book"'), 's');
  await open('B');
  expect(aiTabChoice()).toEqual({ id: 'global', bookKey: '' });
  expect(cloud['chat.last.""']).toBe('global');
  expect(cloud['chat.last."book"']).toBe('s');
  expect(previousDraft('roles', 'r', 'revision')).toEqual(prior);
  expect(previousDraft('skills', 's', 'revision')).toEqual(prior);
  expect(previousDraft('skills', 's', 'different')).toBeUndefined();
  expect(enabledSkills()).toEqual({ s: skillRevision });
  expect(localMemory('1')).toEqual({ paused: true, source: 'source' });
  expect(localMemory('2')).toMatchObject({ automatic: true, session: 's' });
  expect(memoryReport()).toMatchObject({ calls: 1, inputTokens: 10, outputTokens: 4, cacheReadTokens: 1 });
  expect(pendingMerges()).toEqual([{ key: merge.key, originals: merge.receipt.originals }]);
  expect(Object.keys(cloud).filter((key) => key.startsWith('pending-personal-merge.'))).toHaveLength(1);
  expect(requests).toHaveLength(0);
  finishMerge('combined', merge, { '1': 'next1', '2': 'next2' });
  rememberAiTab('');
  enableSkill('s');
  savePrevious('roles', 'r');
  await open('C');
  expect(aiTabChoice()).toEqual({ id: '', bookKey: '' });
  expect(cloud['chat.last.""']).toBe('');
  expect(cloud['chat.last."book"']).toBe('s');
  expect(pendingMerges()).toEqual([]);
  expect(enabledSkills()).toEqual({});
  expect(previousDraft('roles', 'r', 'revision')).toBeUndefined();
  expect(localMemory('combined').originals?.[0]).toMatchObject({
    id: '1',
    revision: 'next1',
    local: { paused: true, source: 'source' },
  });
  expect(localMemory('1')).toEqual({});
  expect(memoryReport().calls).toBe(1);
  expect(requests).toHaveLength(0);
});

it('restores a relative scroll anchor only on its branch and leaves newer positions intact on close', async () => {
  vi.useFakeTimers();
  vi.spyOn(HTMLElement.prototype, 'clientHeight', 'get').mockReturnValue(200);
  vi.spyOn(HTMLElement.prototype, 'clientWidth', 'get').mockReturnValue(400);
  vi.spyOn(HTMLElement.prototype, 'scrollHeight', 'get').mockReturnValue(1000);
  vi.spyOn(HTMLElement.prototype, 'getBoundingClientRect').mockImplementation(function (this: HTMLElement) {
    const top = this.dataset.chatRow ? 80 - this.parentElement!.parentElement!.scrollTop : 0;
    return { top, bottom: top + 120, height: 120 } as DOMRect;
  });
  function View({ tip }: { tip: number }) {
    const scroll = useChatScroll('s', tip, false);
    return (
      <div ref={scroll.viewport}>
        <div ref={scroll.content}>
          <div data-chat-row="answer">original answer</div>
        </div>
      </div>
    );
  }
  const viewport = () => host.firstElementChild as HTMLElement;
  act(() => root.render(<View tip={1} />));
  act(() => {
    viewport().scrollTop = 110;
    viewport().dispatchEvent(new Event('scroll'));
    vi.advanceTimersByTime(180);
  });
  await cloudState.flush();
  const key = 'chat.position.["s",1]';
  expect(JSON.parse(cloud[key])).toEqual({ id: 'answer', fraction: 0.25 });
  await open('B');
  act(() => root.render(<View tip={1} />));
  expect(viewport().scrollTop).toBe(110);
  act(() => root.render(<View tip={2} />));
  expect(viewport().scrollTop).toBe(1000);
  act(() => root.render(<View tip={1} />));
  expect(viewport().scrollTop).toBe(110);
  const newer = JSON.stringify({ id: 'answer', fraction: 0.5 });
  act(() => {
    viewport().scrollTop = 145;
    viewport().dispatchEvent(new Event('scroll'));
    expect(snapshotReceiver()({ [key]: newer })).toBe(true);
  });
  act(() => root.render(null));
  expect(cloudState.getItem(libraryStorageKey(key))).toEqual(newer);
});

it('drops deleted session settings, material receipts and pending scroll without touching another thread', async () => {
  const keys = (session: string) => [
    'chat-choice-v1.' + session,
    'chat-tools-v1.' + session,
    'localChatPins.' + session,
    'autoCompact-result-v1.' + session,
    'autoCompact-session-v1.' + session,
    'chat.position.' + JSON.stringify([session, 2]),
    'personal-memory-last.' + session,
    'chat-materials-v1.' + JSON.stringify([session, 'a']),
  ];
  for (const id of ['s', 's.2']) {
    for (const name of keys(id)) cloudState.setItem(libraryStorageKey(name), '{}');
    cloudState.setItem(libraryStorageKey('chat.last.' + JSON.stringify('book-' + id)), id);
  }
  cloudState.setItem(libraryStorageKey('chat.last.""'), 'global');
  cloudState.setItem(libraryStorageKey('chat.active-tab'), JSON.stringify({ id: 's', bookKey: 'book-s' }));
  saveLocalMemory('memory', { source: '个人记忆', session: 's' });
  await open('B');
  forgetSessionSettings(['s']);
  await open('C');
  for (const name of keys('s')) expect(cloud).not.toHaveProperty([name]);
  for (const name of keys('s.2')) expect(cloud[name]).toBe('{}');
  expect(aiTabChoice()).toEqual({ id: 'global', bookKey: '' });
  expect(cloud['chat.active-tab']).toBeUndefined();
  expect(cloud['chat.last."book-s"']).toBe('');
  expect(cloud['chat.last."book-s.2"']).toBe('s.2');
  expect(localMemory('memory').source).toBe('个人记忆');
});

it('removes forgotten memory references from prior turns and unfinished recovery, retaining other materials', async () => {
  const originals = ['7', '8'].map((id) => ({
    id,
    revision: 'r' + id,
    data: { text: 'private text ' + id, tags: [] },
  }));
  mergeReceipt(originals, {});
  saveLocalMemory('7', { source: 'private source 7' });
  recordLastUse('s', ['7', '8'], 'first', 3, { otherBooks: [book] });
  recordLastUse('s', ['7'], 'second', 4);
  await open('B');
  forgetMemories(['7']);
  await open('C');
  expect(pendingMerges()[0].originals.map((o) => o.id)).toEqual(['8']);
  expect(lastUsed('s', 'first')).toEqual(['8']);
  expect(lastUsed('s', 'second')).toEqual([]);
  expect(usedEdition('s', 'first', 'extra')).toBe(book.fileSha256);
  expect(JSON.stringify(cloud)).not.toMatch(/private text 7|private source 7/);
  forgetMemories(['8']);
  expect(pendingMerges()).toHaveLength(0);
});

it('does not contact the model after an unconfirmed save or revocation before dispatch', async () => {
  let permissions!: ToolPermissions;
  function Chat() {
    permissions = useToolPermissions('s', {});
    return null;
  }
  act(() => root.render(<Chat />));
  act(() => permissions.change({ ...permissions.options, grants: ['calculator'] }));
  await cloudState.flush();
  const tools = conversationTools(permissions.options, config);
  if (typeof tools === 'string') throw Error(tools);
  const question = { ...tools, sessionId: 's', messages: [{ role: 'user', content: '2+2' }] };
  vi.spyOn(cloudState, 'flush').mockRejectedValueOnce(Error('unconfirmed'));
  await expect(api.streamAiChat(question, {})).rejects.toThrow('unconfirmed');
  const pending = api.streamAiChat(question, {});
  act(() => {
    expect(snapshotReceiver()({ 'tool-defaults-v1': '{"calculator":false}' })).toBe(true);
  });
  await expect(pending).rejects.toThrow('权限已变化');
  expect(requests).toEqual([]);
  expect(permissions.options.grants).toEqual([]);
});

it('restores web choices across browsers, respects a library ban and resets only web access', async () => {
  let permissions!: ToolPermissions;
  const webUrl = config.search!.baseUrl;
  function Chat({ id = 's' }: { id?: string }) {
    permissions = useToolPermissions(id, { webUrl });
    return permissions.controls;
  }
  const defaults = libraryStorageKey('tool-defaults-v1');
  const saved = libraryStorageKey('chat-tools-v1.s');
  cloudState.setItem(defaults, JSON.stringify({ search_web: true, search_notes: true }));
  act(() => root.render(<Chat />));
  expect(permissions.options.webSearch).toBe(webUrl);
  expect(permissions.web.inherited).toBe(true);
  act(() => permissions.change({ ...permissions.options, webSearch: undefined, grants: ['calculator'] }));
  await open('B');
  act(() => root.render(<Chat />));
  expect(permissions.options.webSearch).toBeUndefined();
  expect(permissions.web.inherited).toBe(false);
  act(() => root.render(<Chat id="other" />));
  expect(permissions.options.webSearch).toBe(webUrl);
  act(() => root.render(<Chat />));
  act(() => permissions.web.reset());
  expect(permissions.options).toMatchObject({ webSearch: webUrl, grants: ['calculator'], searchNotes: true });
  expect(permissions.web.inherited).toBe(true);
  await open('C');
  act(() => root.render(<Chat />));
  expect(permissions.options.webSearch).toBe(webUrl);
  expect(permissions.web.inherited).toBe(true);
  act(() => {
    cloudState.setItem(defaults, '{}');
    window.dispatchEvent(new CustomEvent('anx:cloud-state', { detail: [defaults] }));
  });
  expect(permissions.options.webSearch).toBeUndefined();
  act(() => permissions.change({ ...permissions.options, webSearch: webUrl }));
  await open('D');
  act(() => root.render(<Chat />));
  expect(permissions.options.webSearch).toBe(webUrl);
  expect(permissions.web.inherited).toBe(false);
  const before = cloudState.getItem(saved);
  act(() => {
    cloudState.setItem(defaults, '{"search_web":false}');
    window.dispatchEvent(new CustomEvent('anx:cloud-state', { detail: [defaults] }));
  });
  expect(permissions.options.webSearch).toBeUndefined();
  expect(permissions.blocked('search_web')).toBe(true);
  expect(cloudState.getItem(saved)).toBe(before);
  await open('E');
  act(() => root.render(<Chat />));
  expect(permissions.options.webSearch).toBeUndefined();
  act(() => {
    cloudState.setItem(defaults, '{}');
    window.dispatchEvent(new CustomEvent('anx:cloud-state', { detail: [defaults] }));
  });
  expect(permissions.options.webSearch).toBe(webUrl);
  expect(permissions.options.grants).toEqual(['calculator']);
});

it('preserves old cloud values but takes search execution only from the cloud task settings', async () => {
  const prior = {
    webSearch: config.search!.baseUrl,
    webAgent: route,
    bookAgent: route,
    semanticModel: 'e5',
    search_book: true,
    search_notes: true,
  };
  const key = libraryStorageKey('chat-tools-v1.s');
  cloudState.setItem(key, JSON.stringify(prior));
  let permissions!: ToolPermissions;
  function Chat() {
    permissions = useToolPermissions('s', { book: true, webUrl: config.search!.baseUrl });
    return permissions.controls;
  }
  act(() => root.render(<Chat />));
  expect(permissions.web.inherited).toBe(false);
  const received = conversationTools(permissions.options, config, { bookKey: 'book' });
  expect(received).toMatchObject({ webSearch: prior.webSearch, searchBook: true, searchNotes: true });
  for (const name of ['bookAgent', 'webAgent', 'semanticModel', 'webTrail', 'bookTrail'])
    expect(received).not.toHaveProperty(name);
  act(() => permissions.change({ ...permissions.options, grants: ['calculator'] }));
  await open('B');
  expect(JSON.parse(cloudState.getItem(key)!)).toMatchObject({ ...prior, calculator: true });
  act(() => root.render(<Chat />));
  expect(permissions.options.webSearch).toBe(prior.webSearch);
  act(() => permissions.web.reset());
  expect(permissions.options.webSearch).toBeUndefined();
  expect(permissions.options).toMatchObject({ searchBook: true, searchNotes: true });
});

it('restores @AI favorites across browsers, clears one-turn adjustments and honors revocations', async () => {
  let permissions!: ToolPermissions;
  function Thought() {
    permissions = useToolPermissions('', { thought: true, book: true });
    return <ThoughtTools permissions={permissions} disabled={false} />;
  }
  act(() => root.render(<ThoughtDefaults />));
  const fields = host.querySelectorAll('input');
  expect(fields).toHaveLength(3);
  act(() => fields[0].click());
  act(() => fields[2].click());
  saveMemorySettings({ enabled: true, attachAll: true, rules: '', route: 'default', effort: 'auto' });
  await open('B');
  act(() => root.render(<Thought />));
  expect(permissions.options).toMatchObject({
    searchBook: true, searchNotes: false, useSkills: true, grants: [],
  });
  const click = (name: string) => act(() => host.querySelector<HTMLInputElement>('[aria-label="' + name + '"]')!.click());
  click('搜索笔记');
  click('书内搜索');
  expect(permissions.options).toMatchObject({ searchBook: false, searchNotes: true, useSkills: true });
  const tools = conversationTools(permissions.options, config, { bookKey: 'book', scope: 'thought' });
  if (typeof tools === 'string') throw Error(tools);
  await api.streamAiChat({ ...tools, messages: [], thought: { operationId: 'id', cfi: 'anchor' } }, {});
  expect(requests[0]).toMatchObject({ searchBook: false, searchNotes: true, memoryEnabled: true });
  expect(requests[0]).not.toHaveProperty('memoryAgent');
  act(() => permissions.setOptions({}));
  expect(permissions.options).toMatchObject({ searchBook: true, searchNotes: false, useSkills: true });
  const prior = permissions.options;
  act(() => {
    const saved = JSON.parse(cloud['tool-defaults-v1']);
    expect(snapshotReceiver()({ 'tool-defaults-v1': JSON.stringify({ ...saved, search_book: false }) })).toBe(true);
  });
  expect(prior.verifyTools?.()).toBe(false);
  expect(permissions.options.searchBook).toBe(false);
  expect(host.querySelector<HTMLInputElement>('[aria-label="书内搜索"]')!.disabled).toBe(true);
  expect(JSON.stringify(localStorage)).not.toContain('thought_');
});

it('pins drafts, explicit choices and unanswered turns to the same target across clean logins', async () => {
  let model!: ReturnType<typeof useChatModel>;
  function Panel({ active, defaultId, prefix, disabled, address, book = '' }: {
    active?: AiSession;
    defaultId: string;
    prefix?: string;
    disabled?: boolean;
    address?: string;
    book?: string;
  }) {
    const providers = [
      { ...config.ai.providers[0], id: 'a', name: '甲', endpointTag: 'first' },
      { ...config.ai.providers[0], id: 'b', name: '乙', prefix, endpointTag: address ? 'changed' : 'second', enabled: !disabled, baseUrl: address ?? 'https://b.invalid' },
    ];
    const data = { ...config, ai: { ...config.ai, providers, scenes: { chat: { id: defaultId, model: 'main' } } } };
    model = useChatModel(
      active,
      { data, refetch: async () => ({ data, isSuccess: true }) } as UseQueryResult<CloudServicesConfig>,
      () => {},
      book,
    );
    return null;
  }
  const first = { ...session, id: 'first', serviceId: 'a', model: 'main', modelSelection: 'scene' as const };
  const failed = { ...session, id: 'second', messages: session.messages.slice(0, 1) };
  const a = '["a","main"]', b = '["b","main"]';
  act(() => root.render(<Panel defaultId="a" />));
  expect(model.value).toBe(a);
  act(() => root.render(<Panel defaultId="b" />));
  expect(model.value).toBe(a);
  act(() => model.remember('first'));
  act(() => root.render(<Panel active={first} defaultId="b" />));
  expect(model.value).toBe(a);
  act(() => model.startNew(''));
  act(() => root.render(<Panel defaultId="b" />));
  expect(model.value).toBe(b);
  act(() => model.choose(a));
  await open('B');
  act(() => root.render(<Panel defaultId="b" />));
  expect(model.value).toBe(a);
  act(() => root.render(<Panel defaultId="b" book="other" />));
  expect(model.value).toBe(b);
  act(() => root.render(<Panel defaultId="b" />));
  act(() => model.choose(b));
  const pendingRequest = model.request;
  act(() => model.remember('second'));
  act(() => root.render(<Panel active={first} defaultId="b" />));
  expect(model.value).toBe(a);
  act(() => model.choose(b));
  await open('C');
  for (const active of [first, failed]) {
    act(() => root.render(<Panel active={active} defaultId="a" prefix="task" />));
    expect(model.label).toBe('task-main');
    expect(model.request).toEqual(pendingRequest);
    expect(model.request).toEqual({ providerId: 'b', model: 'main', chatTarget: '["b","main","https://b.invalid","openai"]' });
    expect(await model.verify()).toBe(true);
    act(() => root.render(<Panel active={active} defaultId="a" disabled />));
    expect(model.issue).toContain('供应商已停用');
    expect(await model.verify()).toBe(false);
    act(() => root.render(<Panel active={active} defaultId="a" address="https://redirect.invalid" />));
    expect(model.issue).toContain('地址或协议已变化');
    expect(await model.verify()).toBe(false);
  }
  act(() => root.render(<Panel defaultId="a" />));
  expect(model.value).toBe(a);
  // A deliberately new, empty chat takes the latest default even if
  // this tab previously opened an empty composer for the same book.
  act(() => root.render(<Panel active={first} defaultId="b" />));
  act(() => model.startNew(''));
  act(() => root.render(<Panel defaultId="b" />));
  expect(model.value).toBe(b);
  expect(JSON.stringify(cloud)).not.toMatch(/never-copy-me|task-main|original answer|https:/);
  expect(requests).toEqual([]);
});

it('upgrades a matching 2.1.8 pending choice before considering the last actual model', async () => {
  const prior = { ...session, serviceId: 'site', model: 'main', modelSelection: 'scene' as const };
  const after = JSON.stringify(['a', 'site', 'main', 'scene', null]);
  const legacy = { after, model: { id: '["site","second"]', route: '["site","second","https://test.invalid","openai"]' } };
  cloudState.setItem(libraryStorageKey('chat-choice-v1.s'), JSON.stringify(legacy));
  let model!: ReturnType<typeof useChatModel>;
  function Panel({ active }: { active: AiSession }) {
    model = useChatModel(active, { data: config } as UseQueryResult<CloudServicesConfig>, () => {});
    return null;
  }
  act(() => root.render(<Panel active={prior} />));
  expect(model.request.model).toBe('second');
  await open('B');
  act(() => root.render(<Panel active={{ ...prior, messages: [...prior.messages, { id: 'later', role: 'assistant', content: 'next' }] }} />));
  expect(model.request.model).toBe('second');
  act(() => root.render(<Panel active={{ ...prior, id: 'elsewhere' }} />));
  expect(model.request.model).toBe('main');
});

it('requires a one-time choice for unknown history with multiple options and freezes a unique target', async () => {
  let model!: ReturnType<typeof useChatModel>;
  function Panel({ unique, id }: { unique?: boolean; id: string }) {
    const data = unique ? {
      ...config, ai: { ...config.ai, providers: [{ ...config.ai.providers[0], models: [] }] },
    } : config;
    model = useChatModel({ ...session, id }, { data } as UseQueryResult<CloudServicesConfig>, () => {});
    return null;
  }
  act(() => root.render(<Panel id="ambiguous" />));
  expect(model.issue).toContain('无法确认原供应商和模型');
  expect(model.request.chatTarget).toBeUndefined();
  act(() => model.choose('["site","agent"]'));
  expect(model.request.model).toBe('agent');
  act(() => root.render(<Panel id="only" unique />));
  expect(model.request.model).toBe('main');
  await open('B');
  act(() => root.render(<Panel id="only" />));
  expect(model.request.model).toBe('main');
  act(() => root.render(<Panel id="ambiguous" />));
  expect(model.request.model).toBe('agent');
});
