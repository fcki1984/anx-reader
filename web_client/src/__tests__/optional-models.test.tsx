import { cloudState, resetCloudState } from '../api/cloudState';
import { act, useState } from 'react';
import { createRoot } from 'react-dom/client';
import { QueryClient, QueryClientProvider } from '@tanstack/react-query';
import { afterEach, expect, it, vi } from 'vitest';
import { compressionOptions, compressionTurn, requestCompression, saveCompression } from '../api/compaction';
import { defaultLabel, modelTargets, optionalChoices, taskDefault, supportsTaskEffort } from '../api/optionalModels';
import { memoryRequest, memorySettings, saveMemorySettings } from '../api/personalMemory';
import type { AiProviderConfig, CloudServicesConfig, OptionalModels } from '../api/types';
import { dependentUses, ModelRoutes, remainingModels } from '../components/ModelRoutes';
import { AgentModelSelect } from '../components/AgentModelSelect';
import { CompanionSettings } from '../components/CompanionSettings';
import { CompressionSettings } from '../components/CompressionSettings';
import { AutomaticMemory } from '../components/PersonalMemory';
import { conversationTools } from '../components/ReadingTools';
import { assistanceOptions, useTurnAssistance } from '../components/TurnAssistance';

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
  expect(conversationTools({ searchBook: true }, legacy)).toContain('未配置');
  expect(supportsTaskEffort('responses', 'gpt-4o-mini')).toBe(false);
  expect(supportsTaskEffort('anthropic', 'analysis')).toBe(false);
  expect(supportsTaskEffort('responses', 'analysis')).toBe(true);
  const inactive = { bookAgent: full, bookTrail: 'one', webAgent: full, webTrail: 'two' };
  expect(conversationTools(inactive, config)).toMatchObject({ bookAgent: undefined });
  expect(conversationTools(inactive, config)).not.toHaveProperty('webAgent');
  for (const change of [
    { baseUrl: 'https://changed.invalid' },
    { modelProtocols: { analysis: 'gemini' } } as const,
  ]) {
    const changed = { ...config, ai: { ...config.ai, providers: [{ ...agent, ...change }] } };
    expect(optionalChoices(changed, 'webAgent')[0].label).not.toContain('上次选择');
    expect(conversationTools({ ...inactive, searchBook: true }, changed)).toContain('请重新选择');
  }
});

it('uses provider names only for ambiguous aliases and distinguishes unavailable and disabled defaults', () => {
  const alternate = { ...agent, id: 'alternate', models: ['chat'] };
  const labels = modelTargets([agent, alternate]).map((option) => option.label);
  expect(labels).toEqual(['可选服务 (aux) · chat', 'analysis', '可选服务 (alternate) · chat']);
  const describe = (taskDefaults: OptionalModels) =>
    defaultLabel({ ...config, ai: { ...config.ai, taskDefaults } }, 'bookAgent');
  expect(describe({})).toBe('未配置');
  expect(describe({ bookAgent: null })).toBe('已停用');
  expect(describe({ bookAgent: { ...route, id: 'retired' } })).toBe('模型不可用');
  expect(describe({ bookAgent: route })).toBe('可选服务 · analysis');
});

it('keeps additional-book routing separate and requires an authorized text edition', () => {
  const book = { bookKey: 'b', fileSha256: 'sha', passages: true, annotations: false };
  const onlyNotes = { ...book, bookKey: 'notes', passages: false, annotations: true };
  for (const otherBooks of [[], [onlyNotes]]) {
    const sent = conversationTools({ otherBookAgent: full, otherBooks }, config);
    expect(sent).not.toHaveProperty('otherBookAgent');
    expect(sent).not.toHaveProperty('otherBookTarget');
  }
  const selection = { otherBooks: [{ ...book, semanticModel: 'e5' }, onlyNotes], otherBookAgent: full };
  expect(conversationTools(selection, config)).toMatchObject({
    otherBooks: selection.otherBooks,
    otherBookAgent: pair,
    otherBookTarget: address,
  });
  expect(conversationTools(selection, { ...config, ai: { ...config.ai, providers: [] } })).toContain(
    '请重新选择',
  );
  const currentOnly = conversationTools(
    { ...selection, searchBook: true, bookAgent: full, otherBookAgent: 'direct' },
    config,
  );
  expect(currentOnly).toMatchObject({ bookAgent: pair, bookTarget: address });
  expect(currentOnly).not.toHaveProperty('otherBookAgent');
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
      await assist.run('session', answer, false);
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
    expect(follow.value).toBe('');
    expect(select('压缩模型').value).toBe('default');
    expect(host.textContent).toContain('记忆模型 · 跟随默认 · 可选服务 · analysis');
    expect(label('开启自动记忆').querySelector('input')!.checked).toBe(false);
    expect(label('自动压缩长对话').querySelector('input')!.checked).toBe(false);
    await finish();
    expect(writes).toEqual([]);
    expect(memoryRequest(undefined, undefined, full).memoryAgent).toBeUndefined();
    await choose(follow, '单独生成 · 跟随默认');
    await act(async () => label('开启自动记忆').querySelector('input')!.click());
    await save('保存自动记忆设置');
    await save('保存压缩设置');
    expect(memorySettings()).toMatchObject({ route: 'default', enabled: true });
    expect(compressionOptions()).toMatchObject({ route: 'default', enabled: false });
    expect(memoryRequest(undefined, undefined, full)).toMatchObject({
      memoryAgent: pair,
      memoryTarget: address,
      memoryDefault: true,
    });
    expect(memoryRequest('off', undefined, full).memoryAgent).toBeUndefined();
    await finish();
    expect(writes).toEqual([
      { url: '/api/ai/memory/stop', data: undefined },
      {
        url: '/api/ai/turn-assistance',
        data: expect.objectContaining({
          followUp: pair,
          followUpTarget: address,
          followUpEffort: 'low',
          followUpDefault: true,
        }),
      },
    ]);
    const changed = { id: 'other', model: 'analysis', effort: 'high' };
    await update({
      ...config.ai,
      taskDefaults: { followUp: changed, memory: changed, compression: changed },
    });
    expect(host.textContent).toContain('记忆模型 · 跟随默认 · 同名模型 · analysis');
    expect(follow.value).toBe('default');
    await finish();
    expect(writes.at(-1)?.data).toMatchObject({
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
    expect(memoryRequest(undefined, undefined, null).memoryAgent).toBeUndefined();
    expect(follow.selectedOptions[0].disabled).toBe(true);
    expect(select('压缩模型').selectedOptions[0].disabled).toBe(true);
  } finally {
    await act(async () => root.unmount());
    client.clear();
  }
});

it('uses no recent choice as a grant and keeps direct lookup explicit', async () => {
  vi.stubGlobal('IS_REACT_ACT_ENVIRONMENT', true);
  const root = createRoot(document.body.appendChild(document.createElement('div')));
  function Panel() {
    const [active, set] = useState<string>();
    return <AgentModelSelect task="webAgent" config={config} value={active} change={set} />;
  }
  try {
    await act(async () => root.render(<Panel />));
    const input = document.querySelector('select')!;
    expect(input.selectedOptions[0].textContent).toBe('跟随默认');
    expect(input.parentElement?.querySelector('[data-resolved-choice]')?.textContent).toBe('可选服务 · analysis');
    expect([...input.options].filter((o) => o.textContent === '可选服务 · analysis')).toHaveLength(1);
    await choose(input, '同名模型 · chat');
    expect(input.value).toContain('https://other.invalid');
    await choose(input, '跟随默认');
    expect(input.value).toBe('');
    expect(localStorage.length).toBe(0);
    expect(cloudState.keys()).toEqual([]);
    expect(conversationTools({ searchBook: true }, config)).toContain('未配置');
    expect(conversationTools({ searchBook: true, bookAgent: 'direct' }, config)).toMatchObject({
      searchBook: true,
      bookAgent: undefined,
    });
  } finally {
    await act(async () => root.unmount());
  }
});

it('a saved default supersedes a legacy device choice, never an explicit override or opt-out', async () => {
  const prior = '["other","chat","https://other.invalid","openai"]';
  const previous = { 自动记忆: prior, 智能追问: '["other","chat"]', 会话压缩: '["other","chat"]' };
  expect(dependentUses('other', 'main', {}, previous, config.ai.taskDefaults)).toEqual([]);
  expect(dependentUses('other', 'main', {}, previous)).toEqual(['自动记忆', '智能追问', '会话压缩']);
  saveMemorySettings({ route: prior, enabled: true, rules: 'example', effort: 'low' });
  expect(memoryRequest(undefined, undefined, full)).toMatchObject({ memoryAgent: pair, memoryDefault: true });
  expect(memoryRequest(prior, 'low', full)).toMatchObject({
    memoryAgent: '["other","chat"]',
    memoryEffort: 'low',
  });
  expect(memoryRequest('off', undefined, full).memoryAgent).toBeUndefined();
  expect(memoryRequest(undefined, undefined, null).memoryAgent).toBeUndefined();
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
    for (const name of ['书内检索子代理', '联网搜索子代理', '智能追问', '自动记忆', '会话压缩']) {
      const field = (suffix: string) =>
        document.querySelector<HTMLSelectElement>('select[aria-label="' + name + suffix + '"]')!;
      expect(field('默认模型').selectedOptions[0].textContent).toBe('未配置');
      await choose(field('默认模型'), 'analysis');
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
  } finally {
    await act(async () => root.unmount());
  }
});
