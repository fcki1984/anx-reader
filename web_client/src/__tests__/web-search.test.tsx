import { act } from 'react';
import { createRoot } from 'react-dom/client';
import { MemoryRouter } from 'react-router-dom';
import { QueryClient, QueryClientProvider } from '@tanstack/react-query';
import { afterEach, expect, it, vi } from 'vitest';
import { api } from '../api/client';
import { rememberChat } from '../api/sessionChoice';
import type { AiSession, CloudServicesConfig } from '../api/types';
import { AiPage } from '../pages/AiPage';
import { InBookAiPanel } from '../reader/InBookAiPanel';

const config = {
  search: { baseUrl: 'https://search.invalid/query' },
  ai: {
    activeProviderId: 'main',
    providers: [
      { id: 'main', name: '主模型', model: 'chat', baseUrl: 'https://main.invalid', protocol: 'openai' },
      { id: 'child', name: '子代理', model: 'default', models: ['review'], modelProtocols: { review: 'responses' },
        baseUrl: 'https://agent.invalid', protocol: 'openai' },
    ],
  },
} as CloudServicesConfig;
const saved: AiSession = {
  id: 'previous', bookKey: 'book', title: '旧对话', updatedAtMs: 1, revision: 12, scope: 'whole_book',
  messages: [
    { id: 'q', role: 'user', content: '上一轮' },
    { id: 'a', role: 'assistant', content: '旧答复' },
  ],
};

afterEach(() => {
  localStorage.clear();
  document.body.replaceChildren();
  vi.unstubAllGlobals();
  vi.restoreAllMocks();
  Reflect.deleteProperty(Element.prototype, 'scrollIntoView');
});

async function chat(where: 'library' | 'reader') {
  vi.stubGlobal('IS_REACT_ACT_ENVIRONMENT', true);
  Object.defineProperty(Element.prototype, 'scrollIntoView', { value: vi.fn(), configurable: true });
  rememberChat('book', saved.id);
  vi.spyOn(api, 'listAiSessions').mockResolvedValue({ sessions: [saved] });
  vi.spyOn(api, 'listBooks').mockResolvedValue({ latestSeq: 1, books: [] });
  vi.spyOn(api, 'getServicesConfig').mockResolvedValue(config);
  vi.spyOn(api, 'listReadingData').mockResolvedValue({ kind: 'roles', items: [] });
  const save = vi.spyOn(api, 'upsertAiSession').mockResolvedValue({ ok: true, seq: 13, session: saved });
  const stream = vi.spyOn(api, 'streamAiChat').mockResolvedValue(undefined);
  const target = document.createElement('main');
  document.body.append(target);
  const root = createRoot(target);
  const client = new QueryClient({ defaultOptions: { queries: { retry: false, staleTime: Infinity } } });
  client.setQueryData(['servicesConfig'], config);
  await act(async () => root.render(
    <QueryClientProvider client={client}>
      <MemoryRouter initialEntries={['/ai?session=previous']}>
        {where === 'library' ? <AiPage /> : (
          <InBookAiPanel bookKey="book" bookTitle="合成书" chapterTitle="第一章" currentCfi="cfi"
            getChapterText={async () => ''} onJumpToLocator={vi.fn()} onClose={vi.fn()} />
        )}
      </MemoryRouter>
    </QueryClientProvider>
  ));
  const input = target.querySelector('textarea')!;
  for (let i = 0; i < 40 && (!target.textContent?.includes('旧答复') || input.disabled); i++)
    await act(async () => { await new Promise((resolve) => setTimeout(resolve, 10)); });
  expect(target.textContent).toContain('旧答复');
  const label = (name: string) => [...target.querySelectorAll('label')].find((l) => l.textContent?.includes(name))!;
  const web = label('允许联网搜索').querySelector('input')!;
  const select = () => label('联网搜索子代理').querySelector('select')!;
  const submit = async () => act(async () => {
    input.form!.dispatchEvent(new Event('submit', { bubbles: true, cancelable: true }));
  });
  const toggle = async () => act(async () => web.click());
  const choose = async () => act(async () => {
    const pick = select();
    pick.value = [...pick.options].find((o) => o.textContent === '子代理 · review')!.value;
    pick.dispatchEvent(new Event('change', { bubbles: true }));
  });
  await act(async () => {
    Object.getOwnPropertyDescriptor(HTMLTextAreaElement.prototype, 'value')!.set!.call(input, '我的问题');
    input.dispatchEvent(new Event('input', { bubbles: true }));
  });
  return { target, input, web, select, toggle, choose, save, stream, submit, client,
    close: async () => { await act(async () => root.unmount()); client.clear(); } };
}

for (const where of ['reader', 'library'] as const) {
  it(`${where} requires an agent before saving a web turn and keeps the draft for offline chat`, async () => {
    const c = await chat(where);
    try {
      expect(c.web.checked).toBe(false);
      await c.toggle();
      expect(c.target.textContent).not.toContain('直接查网页');
      const book = [...c.target.querySelectorAll('label')].find((l) => l.textContent?.includes('自行在这本书里查原文'))!;
      await act(async () => book.querySelector('input')!.click());
      expect(c.target.textContent).toContain('直接查原文');
      await c.submit();
      expect(c.save).not.toHaveBeenCalled();
      expect(c.stream).not.toHaveBeenCalled();
      expect(c.input.value).toBe('我的问题');
      expect(c.target.textContent).toContain('请先选择联网搜索子代理模型');
      await c.toggle();
      await c.choose();
      expect(c.web.checked).toBe(false);
      expect(c.target.textContent).not.toContain('请先选择联网搜索子代理模型');
      expect(c.stream).not.toHaveBeenCalled();
      await c.submit();
      expect(c.stream).toHaveBeenCalledTimes(1);
      const turn = c.stream.mock.calls[0][0];
      expect(turn.webSearch).toBeUndefined();
      expect(turn.webAgent).toBeUndefined();
      expect(turn.searchBook).toBe(true);
      expect(turn.bookAgent).toBeUndefined();
    } finally { await c.close(); }
  });

  it(`${where} sends only the explicitly authorized endpoint and agent, independently of book lookup`, async () => {
    const c = await chat(where);
    try {
      await c.choose();
      await c.toggle();
      await c.submit();
      expect(c.stream).toHaveBeenCalledTimes(1);
      expect(c.stream.mock.calls[0][0]).toMatchObject({
        sessionId: 'previous', revision: 13, webSearch: config.search!.baseUrl,
        webAgent: JSON.stringify(['child', 'review']),
        webTarget: JSON.stringify(['https://agent.invalid', 'responses']),
      });
    } finally { await c.close(); }
  });
}

it('stale service, address, protocol, model or availability cannot silently change the agent', async () => {
  const c = await chat('reader');
  try {
    await c.choose();
    const chosen = c.select().value;
    await c.toggle();
    const [main, agent] = config.ai.providers;
    const providers = (patch: Partial<typeof agent>) => ({
      ...config, ai: { ...config.ai, providers: [main, { ...agent, ...patch }] },
    });
    for (const next of [
      { ...config, search: { baseUrl: 'https://other.invalid/query' } },
      providers({ baseUrl: 'https://other.invalid/v1' }),
      providers({ modelProtocols: { review: 'gemini' } }),
      providers({ models: [] }),
      providers({ enabled: false }),
      providers({ available: false }),
      { ...config, ai: { ...config.ai, providers: [main] } },
    ]) {
      await act(async () => {
        c.client.setQueryData(['servicesConfig'], next);
        await new Promise((resolve) => setTimeout(resolve, 5));
      });
      expect(c.select().value).toBe(chosen);
      await c.submit();
      expect(c.input.value).toBe('我的问题');
      expect(c.save).not.toHaveBeenCalled();
      expect(c.stream).not.toHaveBeenCalled();
    }
    await c.toggle();
    await c.submit();
    expect(c.stream).toHaveBeenCalledTimes(1);
    expect(c.stream.mock.calls[0][0].webSearch).toBeUndefined();
    expect(c.stream.mock.calls[0][0].webAgent).toBeUndefined();
  } finally { await c.close(); }
});

it('changing conversations clears both the choice and the web grant', async () => {
  const c = await chat('reader');
  try {
    await c.choose();
    await c.toggle();
    const switcher = c.target.querySelector<HTMLSelectElement>('select[aria-label="本书对话"]')!;
    await act(async () => {
      switcher.value = '';
      switcher.dispatchEvent(new Event('change', { bubbles: true }));
    });
    expect(c.web.checked).toBe(false);
    expect(c.select().value).toBe('');
    expect(c.stream).not.toHaveBeenCalled();
  } finally { await c.close(); }
});
