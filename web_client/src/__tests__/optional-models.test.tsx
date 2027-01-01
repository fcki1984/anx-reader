import { cloudState, resetCloudState } from '../api/cloudState';
import { libraryStorageKey } from '../api/client';
import { act, useState } from 'react';
import { createRoot } from 'react-dom/client';
import { QueryClient, QueryClientProvider } from '@tanstack/react-query';
import { afterEach, expect, it, vi } from 'vitest';
import { compressionOptions, compressionTurn, requestCompression, saveCompression } from '../api/compaction';
import {
  defaultLabel,
  modelTargets,
  optionalChoices,
  taskDefault,
  supportsTaskEffort,
} from '../api/optionalModels';
import { memoryRequest, memorySettings, saveMemorySettings } from '../api/personalMemory';
import type { AiProviderConfig, CloudServicesConfig, OptionalModels } from '../api/types';
import { dependentUses, ModelRoutes, remainingModels } from '../components/ModelRoutes';
import { CompanionSettings } from '../components/CompanionSettings';
import { CompressionSettings } from '../components/CompressionSettings';
import { AutomaticMemory } from '../components/PersonalMemory';
import { conversationTools } from '../components/ReadingTools';
import { assistanceOptions, titleSelection, useTurnAssistance } from '../components/TurnAssistance';

const agent: AiProviderConfig = {
  id: 'aux',
  name: '可选服务',
  protocol: 'openai',
  model: 'chat',
  models: ['chat', 'analysis'],
  modelProtocols: { analysis: 'responses' },
  modelContextLimits: { analysis: 88888 },
  baseUrl: 'https://agent.invalid/v1',
  apiKey: 'fixture-only',
};
const route = { id: 'aux', model: 'analysis' };
const pair = '["aux","analysis"]';
const address = '["https://agent.invalid/v1","responses"]';
const full = '["aux","analysis","https://agent.invalid/v1","responses"]';
const config: CloudServicesConfig = {
  ai: {
    activeProviderId: 'other',
    providers: [{ ...agent, id: 'other', name: '同名模型', baseUrl: 'https://other.invalid' }, agent],
    taskDefaults: {
      followUp: { ...route, effort: 'low' },
      memory: { ...route, effort: 'medium' },
      compression: { ...route, effort: 'high' },
      webAgent: { ...route, effort: 'high' },
    },
  },
  translate: {
    provider: 'ai',
    baseUrl: '',
    sourceLang: 'auto',
    targetLang: 'zh',
    defaultMode: 'off',
    stackedMobile: false,
  },
  tts: { engine: 'browser', baseUrl: '', model: '', voice: '', speed: 1 },
};

afterEach(() => {
  resetCloudState();
  document.body.replaceChildren();
  vi.restoreAllMocks();
  vi.unstubAllGlobals();
});

it('matches both model and provider, excludes invalid routes, and never derives grants from shortcuts', () => {
  const hidden = [
    { enabled: false },
    { available: false },
    { id: '' },
    ...[
      '',
      'not-an-address',
      'https://key@fixture.invalid',
      'https://fixture.invalid?a=b',
      'https://fixture.invalid#discard',
      'file:///local',
      'https://fixture.invalid:0',
    ].map((baseUrl) => ({ baseUrl })),
  ];
  expect(modelTargets(hidden.map((patch) => ({ ...agent, ...patch })))).toEqual([]);
  const choices = optionalChoices(config, 'webAgent');
  expect(choices).toHaveLength(4);
  expect(choices.filter((m) => m.isDefault)).toEqual([
    expect.objectContaining({ id: pair, route: full, target: address, effort: 'high', limit: 88888 }),
  ]);
  expect(JSON.stringify(choices)).not.toContain('fixture-only');
  expect(taskDefault(config, 'bookAgent')).toBeUndefined();
  const legacy = {
    ...config,
    ai: { ...config.ai, taskDefaults: undefined, optionalModels: config.ai.taskDefaults },
  };
  expect(taskDefault(legacy, 'webAgent')).toBeUndefined();
  const direct = conversationTools({ searchBook: true }, legacy, { bookKey: 'main' });
  expect(direct).toMatchObject({ searchBook: true });
  expect(direct).not.toHaveProperty('bookAgent');
  expect(supportsTaskEffort('responses', 'gpt-4o-mini')).toBe(false);
  expect(supportsTaskEffort('anthropic', 'analysis')).toBe(false);
  expect(supportsTaskEffort('responses', 'analysis')).toBe(true);
  const inactive = { bookTrail: 'one', webTrail: 'two' };
  const withoutTools = conversationTools(inactive, config);
  for (const field of ['bookAgent', 'webAgent', 'webTrail', 'bookTrail', 'webSearch'])
    expect(withoutTools).not.toHaveProperty(field);
  for (const change of [{ enabled: false }, { available: false }, { models: [] }]) {
    const changed = {
      ...config,
      ai: { ...config.ai, taskDefaults: { bookAgent: route }, providers: [{ ...agent, ...change }] },
    };
    expect(conversationTools({ ...inactive, searchBook: true }, changed, { bookKey: 'main' })).toContain(
      '重新选择',
    );
    expect(conversationTools({ ...inactive, searchBook: true }, changed)).toMatchObject({
      searchBook: false,
    });
  }
});

it('uses provider groups for ambiguous aliases and distinguishes unavailable and disabled defaults', () => {
  const alternate = { ...agent, id: 'alternate', models: ['chat'] };
  const labels = modelTargets([agent, alternate]).map((option) => option.label);
  expect(labels).toEqual(['chat', 'analysis', 'chat']);
  expect(modelTargets([agent, alternate]).map((option) => option.group)).toEqual([
    '可选服务 (aux)', '可选服务 (aux)', '可选服务 (alternate)',
  ]);
  const describe = (taskDefaults: OptionalModels) =>
    defaultLabel({ ...config, ai: { ...config.ai, taskDefaults } }, 'bookAgent');
  expect(describe({})).toBe('未配置');
  expect(describe({ bookAgent: null })).toBe('已停用');
  expect(describe({ bookAgent: { ...route, id: 'retired' } })).toBe('模型不可用');
  expect(describe({ bookAgent: route })).toBe('analysis');
});

it('uses the same permissions and execution for each selected edition, without sending labels', () => {
  const otherBooks = [
    { bookKey: 'b', fileSha256: 'sha', title: '另选书' },
    { bookKey: 'c', fileSha256: 'sha2', title: '另选书二' },
  ];
  const services = { ...config, ai: { ...config.ai, taskDefaults: { bookAgent: route } } };
  for (const searchBook of [false, true]) {
    for (const searchNotes of [false, true]) {
      const sent = conversationTools({ otherBooks, searchBook, searchNotes }, services, { bookKey: 'main' });
      expect(sent).toMatchObject({ searchBook, searchNotes });
      if (searchBook || searchNotes) {
        expect(sent).toMatchObject({
          otherBooks: otherBooks.map(({ bookKey, fileSha256 }) => ({ bookKey, fileSha256 })),
        });
        expect(JSON.stringify(sent)).not.toMatch(
          /另选书|passages|annotations|otherBookAgent|otherBookTarget|otherBookDefault/,
        );
      } else expect(sent).not.toHaveProperty('otherBooks');
      if (searchBook) {
        expect(sent).toMatchObject({
          bookAgent: pair,
          bookTarget: address,
          bookDefault: true,
        });
      } else {
        for (const field of ['bookAgent', 'bookTarget', 'bookDefault', 'otherBookAgent', 'otherBookTarget'])
          expect(sent).not.toHaveProperty(field);
      }
    }
  }
  const whole = conversationTools({ otherBooks, searchBook: true, searchNotes: true }, services, {
    scope: 'library',
  });
  expect(whole).toMatchObject({ searchBook: true, searchNotes: true, bookAgent: pair });
  expect(whole).not.toHaveProperty('otherBooks');
  expect(whole).not.toHaveProperty('otherBookAgent');
});

async function choose(select: HTMLSelectElement, text: string) {
  const choice = [...select.options].find((o) => o.textContent?.includes(text))!;
  expect(choice.disabled).toBe(false);
  await act(async () => {
    select.value = choice.value;
    select.dispatchEvent(new Event('change', { bubbles: true }));
  });
}

it('uses the single shared default only for separately authorized tasks and follows later cloud changes', async () => {
  vi.stubGlobal('IS_REACT_ACT_ENVIRONMENT', true);
  const writes: { url: string; data?: unknown }[] = [];
  vi.stubGlobal('fetch', async (url: string, init: RequestInit) => {
    if (init?.method === 'POST')
      writes.push({ url, data: init.body ? JSON.parse(String(init.body)) : undefined });
    return Response.json({ values: {}, conflicts: [], ok: true, revision: 7 });
  });
  const client = new QueryClient({ defaultOptions: { queries: { retry: false, staleTime: Infinity } } });
  client.setQueryData(['servicesConfig'], config);
  client.setQueryData(['readingData', 'roles'], { kind: 'roles', items: [] });
  let assist!: ReturnType<typeof useTurnAssistance>;
  function Panel() {
    assist = useTurnAssistance();
    return (
      <>
        <CompanionSettings item="followup" />
        <AutomaticMemory />
        <CompressionSettings />
      </>
    );
  }
  const host = document.createElement('main');
  document.body.append(host);
  const root = createRoot(host);
  const label = (name: string) =>
    [...host.querySelectorAll('label')].find((l) => l.textContent?.trim().startsWith(name))!;
  const select = (name: string) => label(name).querySelector('select')!;
  const save = async (name: string) =>
    act(async () => [...host.querySelectorAll('button')].find((b) => b.textContent === name)!.click());
  const update = async (ai: CloudServicesConfig['ai']) =>
    act(async () => {
      client.setQueryData(['servicesConfig'], { ...config, ai });
      await new Promise((resolve) => setTimeout(resolve, 5));
    });
  const finish = async () =>
    act(async () => {
      const answer = { messageId: 'answer', revision: 7 };
      expect(assist.startTurn().sameTurnSuggestions).toBe(false);
      compressionTurn('session', {}, 10).done(answer);
    });
  try {
    await act(async () =>
      root.render(
        <QueryClientProvider client={client}>
          <Panel />
        </QueryClientProvider>,
      ),
    );
    const follow = select('智能追问建议');
    expect(host.textContent).toContain('关掉对话后仍会在后台完成，重开不会重复请求');
    expect(host.textContent).toContain('点选只会填入输入框，由你决定是否发送');
    expect(follow.value).toBe('');
    expect(select('压缩模型').value).toBe('default');
    expect(host.textContent).toContain('提取模型 · analysis');
    expect(label('开启记忆').querySelector('input')!.checked).toBe(false);
    expect(label('自动压缩长对话').querySelector('input')!.checked).toBe(false);
    await finish();
    expect(writes).toEqual([]);
    expect(assist.startTurn().turnAssistance).toEqual({});
    expect(memoryRequest(full)).toEqual({});
    await choose(follow, '单独生成 · 跟随默认');
    await act(async () => label('开启记忆').querySelector('input')!.click());
    await save('保存记忆设置');
    await save('保存压缩设置');
    expect(memorySettings()).toMatchObject({ route: 'default', enabled: true, attachAll: true, scope: 'global' });
    expect(compressionOptions()).toMatchObject({ route: 'default', enabled: false });
    expect(memoryRequest(full)).toMatchObject({
      memoryAgent: pair,
      memoryTarget: address,
      memoryDefault: true,
    });
    await finish();
    expect(writes).toEqual([{ url: '/api/ai/memory/stop', data: undefined }]);
    expect(assist.startTurn().turnAssistance).toEqual({
      followUp: pair,
      followUpTarget: address,
      followUpEffort: 'low',
      followUpDefault: true,
      followUpFullTurn: true,
    });
    const changed = { id: 'other', model: 'analysis', effort: 'high' };
    await update({
      ...config.ai,
      taskDefaults: { followUp: changed, memory: changed, compression: changed },
    });
    expect(host.textContent).toContain('提取模型 · analysis');
    expect(follow.value).toBe('default');
    await finish();
    expect(assist.startTurn().turnAssistance).toMatchObject({
      followUp: '["other","analysis"]',
      followUpEffort: 'high',
      followUpTarget: '["https://other.invalid","responses"]',
      followUpDefault: true,
    });
    expect(assistanceOptions().followUp).toBe('default');
    await update({ ...config.ai, taskDefaults: { followUp: null, memory: null, compression: null } });
    const before = writes.length;
    await finish();
    expect(writes).toHaveLength(before);
    expect(assist.startTurn().turnAssistance).toEqual({});
    expect(memoryRequest(null)).not.toHaveProperty('memoryAgent');
    expect(follow.selectedOptions[0].disabled).toBe(true);
    expect(select('压缩模型').selectedOptions[0].disabled).toBe(true);
  } finally {
    await act(async () => root.unmount());
    client.clear();
  }
});

it('routes direct search without an agent, checks service pins and ignores unrelated configuration', () => {
  const url = 'https://search.invalid';
  const direct = {
    ...config,
    search: { baseUrl: url },
    ai: { ...config.ai, taskDefaults: { webAgent: null } },
  };
  const enabled = { webSearch: url, searchBook: true, searchNotes: true, webTrail: 'abc', bookTrail: 'def' };
  const sent = conversationTools(enabled, direct, { scope: 'library' });
  expect(sent).toMatchObject({ webSearch: url, searchBook: true, searchNotes: true });
  for (const field of ['webAgent', 'bookAgent', 'webTrail', 'bookTrail', 'otherBooks', 'semanticModel'])
    expect(sent).not.toHaveProperty(field);
  expect(conversationTools(enabled, config)).toContain('尚未配置联网搜索服务');
  expect(conversationTools(enabled, { ...direct, search: { baseUrl: url + '/new' } })).toContain(
    '地址已变化',
  );
  expect(conversationTools(enabled, { ...direct, ai: { ...config.ai, providers: [] } })).toContain(
    '子代理不可用',
  );
  expect(conversationTools({}, { ...direct, ai: { ...config.ai, providers: [] } })).not.toHaveProperty(
    'webSearch',
  );
});

it('a saved default supersedes a legacy device choice, never an explicit override or opt-out', async () => {
  const prior = '["other","chat","https://other.invalid","openai"]';
  const previous = { 自动记忆: prior, 智能追问: '["other","chat"]', 会话压缩: '["other","chat"]' };
  expect(dependentUses('other', 'main', {}, previous, config.ai.taskDefaults)).toEqual([]);
  expect(dependentUses('other', 'main', {}, previous)).toEqual(['自动记忆', '智能追问', '会话压缩']);
  saveMemorySettings({ route: prior, enabled: true, rules: 'example', effort: 'low' });
  expect(memoryRequest(full)).toMatchObject({ memoryAgent: pair, memoryDefault: true });
  expect(memoryRequest()).toMatchObject({
    memoryAgent: '["other","chat"]',
    memoryEffort: 'low',
  });
  expect(memoryRequest(null)).not.toHaveProperty('memoryAgent');
  saveCompression({
    ...compressionOptions(),
    route: '["other","chat"]',
    target: '["https://other.invalid","openai"]',
  });
  const calls: unknown[] = [];
  vi.stubGlobal('fetch', async (_: string, init: RequestInit) => {
    calls.push(JSON.parse(String(init.body)));
    return Response.json({ ok: true });
  });
  await requestCompression('session', 1, 1, undefined, { followDefault: true, configRevision: 7 });
  expect(calls[0]).toMatchObject({ settings: { route: 'default', target: '' }, configRevision: 7 });
  const stopped = conversationTools(
    {},
    { ...config, ai: { ...config.ai, taskDefaults: { compression: null } } },
  );
  expect(stopped).toMatchObject({ compressionDefault: false });
  saveCompression({ ...compressionOptions(), enabled: true });
  compressionTurn('stopped', { followDefault: false }, 10).done({ revision: 3, messageId: 'message' });
  await Promise.resolve();
  expect(calls).toHaveLength(1);
  saveCompression({ ...compressionOptions(), route: '', target: '', useConversation: true });
  await requestCompression('session', 1, 1, undefined, { followDefault: true, configRevision: 7 });
  expect(calls[1]).toMatchObject({ settings: { route: '', useConversation: true } });
});

it('all five saved routes share the same model editor and stop explicitly on removal', async () => {
  vi.stubGlobal('IS_REACT_ACT_ENVIRONMENT', true);
  const root = createRoot(document.body.appendChild(document.createElement('div')));
  let values: OptionalModels = {};
  function Panel() {
    const [current, set] = useState<OptionalModels>({});
    values = current;
    return (
      <ModelRoutes
        providers={[agent]}
        active={agent.id}
        initial={config.ai}
        routes={{}}
        efforts={{}}
        onRoutes={vi.fn()}
        onEfforts={vi.fn()}
        optional={current}
        onOptional={set}
      />
    );
  }
  try {
    await act(async () => root.render(<Panel />));
    for (const name of ['书内搜索', '联网搜索', '智能追问', '自动记忆', '会话压缩']) {
      const search = name.endsWith('搜索');
      const field = (suffix: string) =>
        document.querySelector<HTMLSelectElement>('select[aria-label="' + name + suffix + '"]')!;
      const select = field(search ? '执行方式' : '默认模型');
      expect(select.selectedOptions[0].textContent).toBe(search ? '主模型直接查' : '未配置');
      await choose(select, 'analysis');
      expect(select.selectedOptions[0].textContent).toBe('analysis');
      expect(select.selectedOptions[0].closest('optgroup')?.label).toBe(agent.name);
      await choose(field('推理强度'), '高');
    }
    expect(Object.values(values)).toHaveLength(5);
    for (const choice of Object.values(values)) expect(choice).toEqual({ ...route, effort: 'high' });
    expect(Object.values(remainingModels(values, []))).toEqual([null, null, null, null, null]);
    await choose(
      document.querySelector<HTMLSelectElement>('select[aria-label="自动记忆默认模型"]')!,
      '停用默认模型',
    );
    expect(values.memory).toBeNull();
    expect(values.bookAgent?.model).toBe('analysis');
    await choose(
      document.querySelector<HTMLSelectElement>('select[aria-label="书内搜索执行方式"]')!,
      '主模型直接查',
    );
    expect(values.bookAgent).toBeNull();
    expect(values.webAgent?.model).toBe('analysis');
  } finally {
    await act(async () => root.unmount());
  }
});

it('groups identical names in all ten scenes while storing only the original pair', async () => {
  vi.stubGlobal('IS_REACT_ACT_ENVIRONMENT', true);
  const host = document.body.appendChild(document.createElement('main'));
  const root = createRoot(host);
  const onRoutes = vi.fn(), onOptional = vi.fn();
  const render = (prefix: string) => act(() => root.render(
    <ModelRoutes providers={[config.ai.providers[0], { ...agent, prefix }]}
      active="other" initial={config.ai} routes={{ chat: route }} efforts={{}}
      onRoutes={onRoutes} onEfforts={vi.fn()} optional={{ memory: route }} onOptional={onOptional} />
  ));
  try {
    render('');
    const selectors = [...host.querySelectorAll<HTMLSelectElement>('select:has(optgroup)')];
    expect(selectors).toHaveLength(10);
    for (const select of selectors) {
      expect([...select.querySelectorAll('optgroup')].map((o) => o.label)).toEqual(['同名模型', '可选服务']);
      expect([...select.options].filter((o) => o.textContent === 'analysis')).toHaveLength(2);
      expect(select.textContent).not.toContain('跟随默认');
    }
    const chat = host.querySelector<HTMLSelectElement>('[aria-label="新会话默认模型"]')!;
    const memory = host.querySelector<HTMLSelectElement>('[aria-label="自动记忆默认模型"]')!;
    for (const select of [chat, memory]) {
      expect(select.parentElement!.querySelector('[data-resolved-choice]')?.textContent).toBe('analysis');
    }
    render('task');
    for (const select of [chat, memory]) {
      expect(select.parentElement!.querySelector('[data-resolved-choice]')?.textContent).toBe('task-analysis');
      await choose(select, 'task-chat');
    }
    expect(onRoutes).toHaveBeenCalledWith({ chat: { id: 'aux', model: 'chat' } });
    expect(onOptional).toHaveBeenCalledWith({ memory: { id: 'aux', model: 'chat' } });
    expect(modelTargets([{ ...agent, prefix: 'task' }])[1].route).toBe(full);
  } finally {
    act(() => root.unmount());
  }
});

it('carries forward an enabled title only for the unique exact scene, target and actual model protocol', () => {
  const prior = { title: '["retired","analysis"]', titleTarget: address };
  const existing = { ...agent, id: 'retired', model: 'chat', models: ['chat'] };
  const services = (all: AiProviderConfig[], title = route) => ({
    ...config, ai: { ...config.ai, providers: all, scenes: { title } },
  });
  const selected = services([existing, agent]);
  expect(titleSelection(prior, selected).enabled).toBe(true);
  expect(titleSelection(prior, services([agent])).enabled).toBe(true);
  for (const change of [
    { ...agent, enabled: false }, { ...agent, available: false },
    { ...agent, baseUrl: 'https://other.invalid/v1' }, { ...agent, modelProtocols: {} },
  ]) expect(titleSelection(prior, services([change])).enabled).toBe(false);
  for (const duplicate of [
    { ...agent, id: 'retired' }, { ...agent, id: 'another' },
    { ...agent, id: 'another', enabled: false }, { ...agent, id: 'retired', available: false },
  ]) expect(titleSelection(prior, services([duplicate, agent])).enabled).toBe(false);
  for (const title of ['', 'not-json', '["retired","chat"]', '[null,"analysis"]', '["","analysis"]'])
    expect(titleSelection({ ...prior, title }, selected).enabled).toBe(false);
  expect(titleSelection({ ...prior, titleTarget: '' }, selected).enabled).toBe(false);
  expect(titleSelection(prior, services([agent], { ...route, model: 'chat' })).enabled).toBe(false);
  expect(titleSelection(prior, config).enabled).toBe(false);
  expect(titleSelection({ ...prior, title: pair }, services([{ ...agent, id: 'retired' }, agent])).enabled).toBe(true);
});

it('expands only the newly enabled helper and respects old clients rewriting the settings', async () => {
  vi.stubGlobal('IS_REACT_ACT_ENVIRONMENT', true);
  vi.stubGlobal('fetch', async () => Response.json({ values: {}, conflicts: [], ok: true }));
  const key = libraryStorageKey('turn-assistance-v1');
  const old = JSON.stringify({ title: pair, titleTarget: address, followUp: 'default' });
  cloudState.setItem(key, old);
  const client = new QueryClient({ defaultOptions: { queries: { retry: false, staleTime: Infinity } } });
  client.setQueryData(['servicesConfig'], { ...config, ai: { ...config.ai, scenes: { title: route } } });
  const host = document.createElement('main');
  const root = createRoot(host);
  let assist!: ReturnType<typeof useTurnAssistance>;
  function Panel({ item }: {item: 'titles' | 'followup'}) {
    assist = useTurnAssistance();
    return <CompanionSettings item={item} />;
  }
  async function visit(item: 'titles' | 'followup') {
    await act(async () => root.render(<QueryClientProvider client={client}><Panel key={item} item={item} /></QueryClientProvider>));
  }
  try {
    await visit('titles');
    expect(host.textContent).toContain('最多 200 字');
    expect(assist.startTurn().turnAssistance.titleFullTurn).toBeUndefined();
    await act(async () => host.querySelector('input')!.click());
    expect(assist.startTurn().turnAssistance.expectedTitleModel).toBeUndefined();
    await act(async () => host.querySelector('input')!.click());
    expect(assist.startTurn().turnAssistance.titleFullTurn).toBe(true);
    await visit('followup');
    expect(host.textContent).toContain('最多 360 字');
    expect(assist.startTurn().turnAssistance.followUpFullTurn).toBeUndefined();
    const choose = (value: string) => act(async () => {
      const field = host.querySelector('select')!;
      field.value = value;
      field.dispatchEvent(new Event('change', {bubbles: true}));
    });
    await choose('');
    expect(assist.startTurn().turnAssistance.followUp).toBeUndefined();
    await choose('default');
    expect(assist.startTurn().turnAssistance).toMatchObject({ titleFullTurn: true, followUpFullTurn: true });
    cloudState.setItem(key, old);
    await visit('titles');
    expect(host.textContent).toContain('最多 200 字');
    expect(assist.startTurn().turnAssistance.titleFullTurn).toBeUndefined();
    expect(assist.startTurn().turnAssistance.followUpFullTurn).toBeUndefined();
  } finally {
    await act(async () => root.unmount());
    client.clear();
  }
});

it('shows the retained title switch and pins the current scene on new sends without replacing the saved grant', async () => {
  vi.stubGlobal('IS_REACT_ACT_ENVIRONMENT', true);
  vi.stubGlobal('fetch', async () => Response.json({ values: {}, conflicts: [], ok: true }));
  const prior = { title: '["retired","analysis"]', titleTarget: address };
  const key = libraryStorageKey('turn-assistance-v1');
  cloudState.setItem(key, JSON.stringify(prior));
  const client = new QueryClient({ defaultOptions: { queries: { retry: false, staleTime: Infinity } } });
  const current = { ...config, ai: { ...config.ai, scenes: { title: route } } };
  client.setQueryData(['servicesConfig'], current);
  const host = document.createElement('main');
  const root = createRoot(host);
  let assist!: ReturnType<typeof useTurnAssistance>;
  function Panel() {
    assist = useTurnAssistance();
    return <CompanionSettings item="titles" />;
  }
  try {
    await act(async () => root.render(<QueryClientProvider client={client}><Panel /></QueryClientProvider>));
    expect(host.querySelector('input')?.checked).toBe(true);
    expect(host.textContent).not.toContain('自动生成已暂停');
    const chosen = assist.startTurn().turnAssistance;
    expect(chosen).toEqual({ expectedTitleModel: pair, originalTitleModel: prior.title, titleTarget: address });
    expect(cloudState.getItem(key)).toBe(JSON.stringify(prior));
    await act(async () => {
      client.setQueryData(['servicesConfig'], {
        ...current, ai: { ...current.ai, providers: [agent, { ...agent, id: 'retired' }] },
      });
      await new Promise(resolve => setTimeout(resolve, 5));
    });
    expect(host.querySelector('input')?.checked).toBe(false);
    expect(host.textContent).toContain('自动生成已暂停');
    expect(assist.startTurn().turnAssistance).toEqual({});
    expect(chosen.expectedTitleModel).toBe(pair);
    expect(cloudState.getItem(key)).toBe(JSON.stringify(prior));
  } finally {
    await act(async () => root.unmount());
    client.clear();
  }
});
