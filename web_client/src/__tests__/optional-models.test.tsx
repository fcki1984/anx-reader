import { act, useState } from 'react';
import { createRoot } from 'react-dom/client';
import { QueryClient, QueryClientProvider } from '@tanstack/react-query';
import { afterEach, expect, it, vi } from 'vitest';
import { api } from '../api/client';
import { compressionOptions, compressionTurn } from '../api/compaction';
import { modelTargets, optionalChoices } from '../api/optionalModels';
import { memoryRequest, memorySettings } from '../api/personalMemory';
import type { AiProviderConfig, CloudServicesConfig } from '../api/types';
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
    optionalModels: {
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
  localStorage.clear();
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
  expect(choices.filter((m) => m.label.includes('云端选择'))).toEqual([
    expect.objectContaining({ id: pair, route: full, target: address, effort: undefined, limit: 88888 }),
  ]);
  expect(JSON.stringify(choices)).not.toContain('fixture-only');
  expect(optionalChoices(config, 'bookAgent').some((m) => m.label.includes('云端选择'))).toBe(false);
  const inactive = { bookAgent: full, bookTrail: 'one', webAgent: full, webTrail: 'two' };
  expect(JSON.stringify(conversationTools(inactive, config))).toBe('{}');
  for (const change of [
    { baseUrl: 'https://changed.invalid' },
    { modelProtocols: { analysis: 'gemini' } } as const,
  ]) {
    const changed = { ...config, ai: { ...config.ai, providers: [{ ...agent, ...change }] } };
    expect(optionalChoices(changed, 'webAgent', full)[0].label).not.toContain('上次选择');
    expect(conversationTools({ ...inactive, searchBook: true }, changed)).toContain('请重新选择');
  }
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
    otherBooks: selection.otherBooks, otherBookAgent: pair, otherBookTarget: address,
  });
  expect(conversationTools(selection, { ...config, ai: { ...config.ai, providers: [] } })).toContain('请重新选择');
  const currentOnly = conversationTools({ ...selection, searchBook: true, bookAgent: full, otherBookAgent: undefined }, config);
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

it('keeps recommendations opt-in and pins the device choice and effort across changes to the cloud', async () => {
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
        <CompanionSettings />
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
    const tasks = ['智能追问建议', '记忆模型', '压缩模型'];
    for (const task of tasks) expect(select(task).value).toBe('');
    await finish();
    expect(writes).toEqual([]);
    expect(memoryRequest().memoryAgent).toBeUndefined();
    for (const task of tasks) await choose(select(task), '云端选择 · 可选服务 · analysis');
    expect(label('开启自动记忆').querySelector('input')!.checked).toBe(false);
    expect(label('自动压缩长对话').querySelector('input')!.checked).toBe(false);
    expect(memorySettings().route).toBe('');
    expect(compressionOptions().route).toBe('');
    await save('保存自动记忆设置');
    await save('保存压缩设置');
    expect(memorySettings()).toMatchObject({ route: full, enabled: false, effort: 'medium' });
    expect(compressionOptions()).toMatchObject({
      route: pair,
      target: address,
      enabled: false,
      effort: 'high',
    });
    expect(memoryRequest().memoryAgent).toBeUndefined();
    await finish();
    expect(writes).toEqual([
      { url: '/api/ai/memory/stop', data: undefined },
      {
        url: '/api/ai/turn-assistance',
        data: expect.objectContaining({ followUp: pair, followUpTarget: address, followUpEffort: 'low' }),
      },
    ]);
    await choose(select('追问推理强度'), '高');
    const changed = { id: 'other', model: 'analysis', effort: 'auto' };
    await update({
      ...config.ai,
      optionalModels: { followUp: changed, memory: changed, compression: changed },
    });
    expect(tasks.map((name) => select(name).value)).toEqual([pair, full, pair]);
    expect(['追问推理强度', '记忆推理强度', '推理强度'].map((name) => select(name).value)).toEqual([
      'high',
      'medium',
      'high',
    ]);
    await update({ ...config.ai, providers: [{ ...agent, baseUrl: 'https://new.invalid' }] });
    for (const task of tasks) {
      expect(select(task).selectedOptions[0].disabled).toBe(true);
      expect(select(task).selectedOptions[0].textContent).toContain('已变化');
    }
    expect(assistanceOptions()).toMatchObject({ followUpTarget: address, followUpEffort: 'high' });
    expect(memorySettings().route).toBe(full);
    expect(compressionOptions().target).toBe(address);
    expect(writes).toHaveLength(2);
  } finally {
    await act(async () => root.unmount());
    client.clear();
  }
});

it('retains the hint only in the same library generation and handles loss of browser storage', async () => {
  vi.stubGlobal('IS_REACT_ACT_ENVIRONMENT', true);
  let library = { libraryId: 'A', generation: '1' };
  vi.stubGlobal('fetch', async () => Response.json({ ...library, deviceId: 'device', ok: true }));
  const root = createRoot(document.body.appendChild(document.createElement('div')));
  function Panel({ services }: { services: CloudServicesConfig }) {
    const [active, set] = useState<string>();
    return <AgentModelSelect task="webAgent" config={services} value={active} change={set} />;
  }
  const open = async (libraryId: string, generation: string, services = config) => {
    await api.logout();
    library = { libraryId, generation };
    await api.me();
    await act(async () => root.render(<Panel key={JSON.stringify(library)} services={services} />));
    const input = document.querySelector('select')!;
    expect(input.value).toBe('');
    return input;
  };
  try {
    const first = await open('A', '1');
    await choose(first, '云端选择');
    expect(first.value).toBe(full);
    expect((await open('B', '1')).textContent).not.toContain('上次选择');
    expect((await open('A', '2')).textContent).not.toContain('上次选择');
    const again = await open('A', '1');
    expect(again.options[1].textContent).toContain('上次选择');
    await open('B', '1');
    const stale = await open('A', '1', {
      ...config,
      ai: { ...config.ai, providers: [{ ...agent, baseUrl: 'https://new.invalid' }] },
    });
    expect(stale.options[1].disabled).toBe(true);
    expect(stale.options[1].textContent).toContain('已变化');
    const fresh = await open('C', '3');
    const storage = vi.spyOn(Storage.prototype, 'setItem').mockImplementation(() => {
      throw new Error('full');
    });
    await choose(fresh, '云端选择');
    expect(fresh.value).toBe(full);
    await choose(fresh, '请选择子代理模型');
    expect(fresh.value).toBe('');
    storage.mockRestore();
    expect((await open('A', '1')).options[1].textContent).toContain('上次选择');
  } finally {
    await act(async () => root.unmount());
    await api.logout();
  }
});
