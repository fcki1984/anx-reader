import { act } from 'react';
import { createRoot } from 'react-dom/client';
import { MemoryRouter } from 'react-router-dom';
import { QueryClient, QueryClientProvider, type UseQueryResult } from '@tanstack/react-query';
import { afterEach, beforeEach, expect, it, vi } from 'vitest';
import { useChatModel, type ChatModel } from '../api/chatModel';
import { resetCloudState } from '../api/cloudState';
import { compressionDefaults, saveCompression } from '../api/compaction';
import { generationIssue, modelParameters } from '../api/modelParameters';
import type { AiProviderConfig, CloudServicesConfig } from '../api/types';
import { ChatModelPicker } from '../components/ChatModelPicker';
import { SettingsPage } from '../pages/SettingsPage';
import { ThemeProvider } from '../theme/ThemeContext';

const provider: AiProviderConfig = {
  id: 'p',
  name: '合成服务',
  prefix: 'gpt-5',
  protocol: 'responses',
  model: 'alias',
  models: ['alias', 'small', 'wide', 'gpt-4o-mini', 'o3-mini'],
  baseUrl: 'https://test.invalid/v1',
  modelProtocols: { small: 'anthropic', wide: 'gemini', 'gpt-4o-mini': 'openai' },
  modelContextLimits: { small: 8192, wide: 16000000 },
};
function services(patch: Partial<AiProviderConfig> = {}): CloudServicesConfig {
  return {
    revision: 7,
    ai: {
      activeProviderId: 'p',
      providers: [{ ...provider, ...patch }],
      efforts: { chat: 'high' },
      taskDefaults: { memory: { id: 'p', model: 'small' }, compression: { id: 'p', model: 'alias' } },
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
}

let host: HTMLElement;
let root: ReturnType<typeof createRoot>;
let client: QueryClient;

beforeEach(() => {
  vi.stubGlobal('IS_REACT_ACT_ENVIRONMENT', true);
  host = document.createElement('main');
  document.body.appendChild(host);
  root = createRoot(host);
  client = new QueryClient({ defaultOptions: { queries: { retry: false } } });
});
afterEach(() => {
  act(() => root.unmount());
  client.clear();
  host.remove();
  resetCloudState();
  vi.unstubAllGlobals();
});

const input = (label: string) => host.querySelector<HTMLInputElement>('input[aria-label="' + label + '"]')!;
const select = (label: string) =>
  host.querySelector<HTMLSelectElement>('select[aria-label="' + label + '"]')!;
const save = () => host.querySelector<HTMLButtonElement>('[data-testid="settings-save-ai-btn"]')!;
function change(label: string, value: string) {
  const field = input(label) ?? select(label);
  act(() => {
    Object.getOwnPropertyDescriptor(Object.getPrototypeOf(field), 'value')!.set!.call(field, value);
    field.dispatchEvent(
      new Event(field instanceof HTMLSelectElement ? 'change' : 'input', { bubbles: true }),
    );
  });
}
async function settle() {
  await act(async () => {
    await new Promise((resolve) => setTimeout(resolve, 5));
  });
}

async function settings(section: 'models' | 'providers', patch: Partial<AiProviderConfig> = {}) {
  const puts: CloudServicesConfig[] = [];
  let config = services(patch);
  vi.stubGlobal('fetch', async (path: string, init?: RequestInit) => {
    if (path === '/api/services/config') {
      if (init?.method !== 'PUT') return Response.json(config);
      const body = JSON.parse(String(init.body)) as CloudServicesConfig;
      puts.push(body);
      config = { ...config, ai: { ...config.ai, ...body.ai }, revision: config.revision! + 1 };
      return Response.json({ ok: true, config });
    }
    if (path.startsWith('/api/preferences/values/')) return Response.json({ values: {}, conflicts: [] });
    if (path === '/api/sync/preferences/web_appearance') return Response.json({ payload: {} });
    if (path === '/api/legacy-reading?summary=1') return Response.json({ hasItems: false });
    throw new Error('Unexpected request ' + path);
  });
  await act(async () =>
    root.render(
      <QueryClientProvider client={client}>
        <MemoryRouter initialEntries={['/settings?section=ai&item=' + section]}>
          <ThemeProvider>
            <SettingsPage onLoggedOut={vi.fn()} />
          </ThemeProvider>
        </MemoryRouter>
      </QueryClientProvider>,
    ),
  );
  for (let n = 0; n < 20 && save()?.disabled; n++) await settle();
  expect(save().disabled).toBe(false);
  return async () => {
    expect(save().disabled).toBe(false);
    const count = puts.length;
    await act(async () => save().click());
    await settle();
    expect(puts).toHaveLength(count + 1);
    expect(puts[count].revision).toBe(7 + count);
    return puts[count].ai;
  };
}

it('uses the actual protocol and raw model ID to describe sampling, effort and automatic output', () => {
  const values = (model: string, patch: Partial<AiProviderConfig> = {}) =>
    modelParameters({ ...provider, ...patch }, model);
  expect(values('alias')).toMatchObject({
    protocol: 'Responses',
    effort: true,
    temperature: '请求温度 0.8',
    window: 256000,
    output: '输出由服务商决定',
  });
  for (const protocol of ['openai', 'responses'] as const) {
    for (const name of ['o1-preview', 'o3-mini', 'openai/o4-mini', 'GPT-5.3', 'gpt-5-chat-latest'])
      expect(values(name, { protocol, temperature: 0 }).temperature).toBe('不发送温度');
    expect(values('opaque-alias', { protocol, temperature: 0 })).toMatchObject({
      effort: true,
      temperature: '请求温度 0',
      output: '输出由服务商决定',
    });
  }
  expect(values('gpt-4o-mini')).toMatchObject({ protocol: 'Chat Completions', effort: false });
  expect(values('small', { temperature: 2 })).toMatchObject({
    protocol: 'Anthropic',
    temperature: '请求温度 1',
    effort: false,
    output: '输出按可用窗口设置',
    window: 8192,
  });
  expect(values('wide', { temperature: 2 })).toMatchObject({
    protocol: 'Gemini',
    temperature: '请求温度 2',
    effort: false,
    output: '输出由服务商决定',
    window: 16000000,
  });
  expect(values('o3-mini', { protocol: 'gemini', temperature: 0 }).temperature).toBe('请求温度 0');
  expect(values('small', { maxTokens: 8191 })).toMatchObject({ conflict: false, output: '输出上限 8191' });
  expect(values('small', { maxTokens: 8192 }).conflict).toBe(true);
  expect(values('small', { maxTokens: 8193 }).conflict).toBe(true);
  expect(values('wide', { maxTokens: 8193 }).conflict).toBe(false);
});

it('preserves automatic output, explicit 2048, zero temperature and large limits through the settings PUT', async () => {
  // The service omits legacy unmarked 2048 from a migrated configuration.
  const submit = await settings('providers');
  expect(input('温度').value).toBe('0.8');
  expect(input('输出上限（tokens）').value).toBe('');
  expect(input('供应商上下文上限').value).toBe('256000');
  expect((await submit()).providers[0]).toMatchObject({ temperature: 0.8, maxTokens: null });
  change('温度', '0');
  change('输出上限（tokens）', '2048');
  expect((await submit()).providers[0]).toMatchObject({ temperature: 0, maxTokens: 2048 });
  expect(input('温度').value).toBe('0');
  expect(input('输出上限（tokens）').value).toBe('2048');
  for (const label of ['供应商上下文上限', 'wide 的上下文上限', '输出上限（tokens）'])
    expect(input(label).hasAttribute('max')).toBe(false);
  change('供应商上下文上限', '13000000');
  change('wide 的上下文上限', '19000000');
  change('输出上限（tokens）', '8000000');
  const alert = host.querySelector('[role="alert"]');
  expect(alert?.textContent).toContain('gpt-5-small（窗口 8192）');
  expect(alert?.textContent).not.toContain('gpt-5-wide');
  expect((await submit()).providers[0]).toMatchObject({
    contextLimit: 13000000,
    maxTokens: 8000000,
    modelContextLimits: { small: 8192, wide: 19000000 },
  });
  change('温度', '');
  change('输出上限（tokens）', '');
  change('供应商上下文上限', '');
  change('small 的上下文上限', '');
  change('wide 的协议', 'responses');
  expect(host.querySelector('[role="alert"]')).toBeNull();
  const saved = (await submit()).providers[0];
  expect(saved).toMatchObject({
    temperature: 0.8,
    maxTokens: null,
    contextLimit: 256000,
    modelProtocols: { small: 'anthropic', wide: 'responses' },
  });
  expect(saved.modelContextLimits).toEqual({ wide: 19000000 });
});

it('keeps an explicit 2048 on unrelated edits and rejects invalid generation numbers without clipping', async () => {
  const submit = await settings('providers', { maxTokens: 2048, temperature: 0 });
  for (const [label, invalid, valid] of [
    ['温度', '-1', '0'],
    ['温度', '2.1', '1.35'],
    ['供应商上下文上限', '0', '4096'],
    ['wide 的上下文上限', '1.2', '512'],
    ['输出上限（tokens）', '0', '2048'],
    ['输出上限（tokens）', '1.2', '2048'],
  ]) {
    change(label, invalid);
    expect(save().disabled).toBe(true);
    expect(host.querySelector('[role="alert"]')).toBeTruthy();
    change(label, valid);
    expect(save().disabled).toBe(false);
  }
  change('供应商名称', '更新备注');
  expect((await submit()).providers[0]).toMatchObject({
    name: '更新备注',
    maxTokens: 2048,
    temperature: 1.35,
  });
  expect(generationIssue({ ...provider, maxTokens: Number.MAX_SAFE_INTEGER + 1 })).toContain('过大');
  expect(generationIssue({ ...provider, temperature: Number.NaN })).toBeTruthy();
});

it('updates the scene summary and effort selector with the effective protocol, without changing unrelated routes', async () => {
  const submit = await settings('models', { maxTokens: 8192, temperature: 1.3 });
  const scene = (label: string) => select(label).closest('label')!.parentElement!;
  const chat = () => scene('新会话默认模型');
  expect(chat().textContent).toContain('Responses · 窗口 256000 · 请求温度 1.3 · 输出上限 8192');
  expect(select('对话推理强度').value).toBe('high');
  expect(scene('翻译模型').textContent).toContain('翻译请求温度 0.1 · 解释请求温度 1.3');
  expect(scene('自动记忆默认模型').textContent).toContain('Anthropic · 窗口 8192 · 请求温度 1');
  change('新会话默认模型', '1');
  expect(select('对话推理强度')).toBeNull();
  expect(chat().textContent).toContain('此模型不支持设置推理强度');
  expect(chat().querySelector('[role="alert"]')?.textContent).toContain('输出上限须小于模型窗口');
  change('新会话默认模型', '2');
  expect(chat().textContent).toContain('Gemini · 窗口 16000000 · 请求温度 1.3');
  expect(chat().querySelector('[role="alert"]')).toBeNull();
  change('新会话默认模型', '3');
  expect(chat().textContent).toContain('Chat Completions');
  expect(select('对话推理强度')).toBeNull();
  change('新会话默认模型', '4');
  expect(chat().textContent).toContain('不发送温度');
  expect(select('对话推理强度').value).toBe('high');
  change('对话推理强度', 'medium');
  expect(await submit()).toMatchObject({
    routes: { chat: { id: 'p', model: 'o3-mini' } },
    efforts: { chat: 'medium' },
    taskDefaults: { memory: { id: 'p', model: 'small' } },
  });
});

it('flags only incompatible choices in chat, leaves the model selectable and preserves its real address', async () => {
  const data = services({ maxTokens: 8192 });
  const config = {
    data,
    refetch: async () => ({ data, isSuccess: true }),
  } as UseQueryResult<CloudServicesConfig>;
  let model!: ChatModel;
  function Chat() {
    model = useChatModel(null, config, () => {});
    return <ChatModelPicker model={model} disabled={false} />;
  }
  act(() => root.render(<Chat />));
  const options = [...select('本次对话模型').options];
  expect(options.filter((o) => o.textContent?.includes('窗口不足')).map((o) => o.value)).toEqual([
    '["p","small"]',
  ]);
  expect(host.querySelector('[role="alert"]')).toBeNull();
  change('本次对话模型', '["p","small"]');
  expect(host.querySelector('[role="alert"]')?.textContent).toContain('输出上限 8192 须小于窗口 8192');
  expect(model.issue).toBe('');
  expect(model.request.chatTarget).toBe('["p","small","https://test.invalid/v1","anthropic"]');
  expect(await model.verify()).toBe(true);
  change('本次对话模型', '["p","wide"]');
  expect(host.querySelector('[role="alert"]')).toBeNull();
});

it('follows a saved compression override without changing the default chat limit or model', async () => {
  await settings('models', { maxTokens: 8192 });
  const field = select('会话压缩默认模型');
  const summary = field.closest('label')!.parentElement!;
  const chat = select('新会话默认模型').closest('label')!.parentElement!;
  expect(summary.textContent).toContain('输出上限 8192');
  expect(field.options[2].textContent).toContain('窗口不足');
  act(() => saveCompression({ ...compressionDefaults, output: 4096 }));
  expect(summary.textContent).toContain('摘要输出上限 4096');
  expect(field.options[2].textContent).not.toContain('窗口不足');
  act(() => saveCompression({ ...compressionDefaults, output: 256000 }));
  expect(summary.querySelector('[role="alert"]')?.textContent).toContain('调整摘要输出上限');
  expect(chat.querySelector('[role="alert"]')).toBeNull();
  expect(chat.textContent).toContain('输出上限 8192');
  expect(field.value).toBe('0');
  act(() => saveCompression(compressionDefaults));
  expect(summary.querySelector('[role="alert"]')).toBeNull();
  expect(summary.textContent).toContain('输出上限 8192');
});

it('distinguishes browser number-input errors from a cleared field on every numeric model control', async () => {
  await settings('providers');
  for (const label of ['温度', '输出上限（tokens）', '供应商上下文上限', 'small 的上下文上限']) {
    const field = input(label);
    // jsdom does not keep a partially typed exponent like a real browser does.
    const bad = vi.spyOn(field, 'validity', 'get').mockReturnValue({ badInput: true } as ValidityState);
    change(label, '');
    expect(save().disabled).toBe(true);
    expect(host.textContent).not.toContain('NaN');
    bad.mockRestore();
    change(label, '');
    expect(save().disabled).toBe(false);
  }
});
