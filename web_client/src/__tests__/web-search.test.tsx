import { cloudState, resetCloudState } from '../api/cloudState';
import { act } from 'react';
import { createRoot } from 'react-dom/client';
import { MemoryRouter } from 'react-router-dom';
import { QueryClient, QueryClientProvider } from '@tanstack/react-query';
import { afterEach, expect, it, vi } from 'vitest';
import { api } from '../api/client';
import { rememberChat } from '../api/sessionChoice';
import type { AiSession, CloudBook, CloudServicesConfig } from '../api/types';
import { AiPage } from '../pages/AiPage';
import { InBookAiPanel } from '../reader/InBookAiPanel';

const config = {
  search: { baseUrl: 'https://search.invalid/query' },
  ai: {
    activeProviderId: 'main',
    providers: [
      { id: 'main', name: '主模型', model: 'chat', baseUrl: 'https://main.invalid', protocol: 'openai' },
      {
        id: 'child',
        name: '子代理',
        model: 'default',
        models: ['review'],
        modelProtocols: { review: 'responses' },
        baseUrl: 'https://agent.invalid',
        protocol: 'openai',
      },
    ],
  },
} as CloudServicesConfig;
const saved: AiSession = {
  id: 'previous',
  bookKey: 'book',
  title: '旧对话',
  updatedAtMs: 1,
  revision: 12,
  scope: 'whole_book',
  messages: [
    { id: 'q', role: 'user', content: '上一轮' },
    { id: 'a', role: 'assistant', content: '旧答复' },
  ],
};

afterEach(() => {
  resetCloudState();
  document.body.replaceChildren();
  vi.unstubAllGlobals();
  vi.restoreAllMocks();
  Reflect.deleteProperty(Element.prototype, 'scrollIntoView');
});

async function chat(where: 'library' | 'reader', services = config, original = saved) {
  vi.stubGlobal('IS_REACT_ACT_ENVIRONMENT', true);
  Object.defineProperty(Element.prototype, 'scrollIntoView', { value: vi.fn(), configurable: true });
  rememberChat('book', saved.id);
  vi.spyOn(api, 'listAiSessions').mockResolvedValue({ sessions: [original] });
  vi.spyOn(api, 'listBooks').mockResolvedValue({
    latestSeq: 1,
    books: [{ bookKey: 'book', title: '合成书', format: 'epub' } as CloudBook],
  });
  vi.spyOn(api, 'getServicesConfig').mockResolvedValue(services);
  vi.spyOn(api, 'listReadingData').mockResolvedValue({ kind: 'roles', items: [] });
  const save = vi.spyOn(api, 'upsertAiSession').mockResolvedValue({ ok: true, seq: 13, session: original });
  const stream = vi.spyOn(api, 'streamAiChat').mockResolvedValue(undefined);
  const target = document.createElement('main');
  document.body.append(target);
  const root = createRoot(target);
  const client = new QueryClient({ defaultOptions: { queries: { retry: false, staleTime: Infinity } } });
  client.setQueryData(['servicesConfig'], services);
  await act(async () =>
    root.render(
      <QueryClientProvider client={client}>
        <MemoryRouter initialEntries={['/ai?session=previous']}>
          {where === 'library' ? (
            <AiPage />
          ) : (
            <InBookAiPanel
              bookKey="book"
              bookTitle="合成书"
              chapterTitle="第一章"
              currentCfi="cfi"
              getChapterText={async () => ''}
              onJumpToLocator={vi.fn()}
              onClose={vi.fn()}
            />
          )}
        </MemoryRouter>
      </QueryClientProvider>,
    ),
  );
  const input = target.querySelector('textarea')!;
  for (let i = 0; i < 40 && (!target.textContent?.includes('旧答复') || input.disabled); i++)
    await act(async () => {
      await new Promise((resolve) => setTimeout(resolve, 10));
    });
  expect(target.textContent).toContain('旧答复');
  const label = (name: string) =>
    [...target.querySelectorAll('label')].find((l) => l.textContent?.includes(name))!;
  const web = label('允许联网搜索').querySelector('input')!;
  const select = () => label('联网搜索子代理').querySelector('select')!;
  const submit = async () =>
    act(async () => {
      input.form!.dispatchEvent(new Event('submit', { bubbles: true, cancelable: true }));
    });
  const toggle = async () => act(async () => web.click());
  const choose = async () =>
    act(async () => {
      const pick = select();
      pick.value = [...pick.options].find((o) => o.textContent === 'review')!.value;
      pick.dispatchEvent(new Event('change', { bubbles: true }));
    });
  await act(async () => {
    Object.getOwnPropertyDescriptor(HTMLTextAreaElement.prototype, 'value')!.set!.call(input, '我的问题');
    input.dispatchEvent(new Event('input', { bubbles: true }));
  });
  return {
    target,
    input,
    web,
    select,
    toggle,
    choose,
    save,
    stream,
    submit,
    client,
    close: async () => {
      await act(async () => root.unmount());
      client.clear();
    },
  };
}

for (const where of ['reader', 'library'] as const) {
  it(`${where} shows an actionable first-turn error outside the closed web menu`, async () => {
    const view = await chat(where);
    try {
      await act(async () => {
        if (where === 'library')
          view.target.querySelector<HTMLButtonElement>('[data-testid="ai-new-session-btn"]')!.click();
        else {
          const picker = view.target.querySelector<HTMLSelectElement>('[aria-label="本书对话"]')!;
          picker.value = '';
          picker.dispatchEvent(new Event('change', { bubbles: true }));
        }
      });
      const input = view.target.querySelector('textarea')!;
      await act(async () => {
        Object.getOwnPropertyDescriptor(HTMLTextAreaElement.prototype, 'value')!.set!.call(input, '我的草稿');
        input.dispatchEvent(new Event('input', { bubbles: true }));
      });
      const search = view.target.querySelector<HTMLInputElement>(
        'summary[aria-label="联网搜索"] + div input',
      )!;
      await act(async () => search.click());
      await act(async () => {
        input.form!.dispatchEvent(new Event('submit', { bubbles: true, cancelable: true }));
      });
      const link = view.target.querySelector<HTMLAnchorElement>('[role="alert"] a[href$="item=webAgent"]')!;
      expect(link.textContent).toBe('去设置');
      expect(link.closest('details')).toBeNull();
      const alert = link.closest('[role="alert"]')!;
      expect(alert.textContent).toContain('请先选择联网搜索子代理模型');
      expect(alert.textContent).toContain('关闭本会话联网');
      expect(view.target.querySelector('[data-chat-row]')).toBeNull();
      expect(view.save).not.toHaveBeenCalled();
      expect(view.stream).not.toHaveBeenCalled();
      await act(async () => alert.querySelector('button')!.click());
      expect(search.checked).toBe(false);
      expect(alert.isConnected).toBe(false);
      expect(input.value).toBe('我的草稿');
      expect(view.stream).not.toHaveBeenCalled();
    } finally {
      await view.close();
    }
  });

  it(`${where} requires an agent before saving a web turn and keeps the draft for offline chat`, async () => {
    const c = await chat(where);
    try {
      expect(c.web.checked).toBe(false);
      await c.toggle();
      expect(c.target.textContent).not.toContain('直接查网页');
      const book = [...c.target.querySelectorAll('label')].find((l) =>
        l.textContent?.includes('自行在这本书里查原文'),
      )!;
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
      expect(c.save).not.toHaveBeenCalled();
      expect(c.target.textContent).toContain('书内检索子代理未配置');
      await pick(controls(c.target).book(), '直接查原文');
      await c.submit();
      expect(c.stream).toHaveBeenCalledTimes(1);
      const turn = c.stream.mock.calls[0][0];
      expect(turn.webSearch).toBeUndefined();
      expect(turn.webAgent).toBeUndefined();
      expect(turn.searchBook).toBe(true);
      expect(turn.bookAgent).toBeUndefined();
    } finally {
      await c.close();
    }
  });

  it(`${where} sends only the explicitly authorized endpoint and agent, independently of book lookup`, async () => {
    const c = await chat(where);
    try {
      await c.choose();
      await c.toggle();
      await c.submit();
      expect(c.stream).toHaveBeenCalledTimes(1);
      expect(c.stream.mock.calls[0][0]).toMatchObject({
        sessionId: 'previous',
        revision: 13,
        webSearch: config.search!.baseUrl,
        webAgent: JSON.stringify(['child', 'review']),
        webTarget: JSON.stringify(['https://agent.invalid', 'responses']),
      });
    } finally {
      await c.close();
    }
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
      ...config,
      ai: { ...config.ai, providers: [main, { ...agent, ...patch }] },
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
  } finally {
    await c.close();
  }
});

it('a new conversation starts without the previous agent or web grant', async () => {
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
  } finally {
    await c.close();
  }
});

const defaults: CloudServicesConfig = {
  ...config,
  ai: {
    ...config.ai,
    taskDefaults: {
      webAgent: { id: 'child', model: 'review' },
      bookAgent: { id: 'child', model: 'default' },
      memory: { id: 'child', model: 'review', effort: 'medium' },
    },
  },
};

function controls(target: HTMLElement) {
  const agent = (name: string) =>
    target.querySelector<HTMLSelectElement>('select[aria-label="' + name + '"]')!;
  const label = (name: string) =>
    [...target.querySelectorAll('label')].find((item) => item.textContent?.includes(name))!;
  return {
    book: () => agent('书内检索'),
    web: () => agent('联网搜索子代理'),
    memory: () => label('跟随云库设置').querySelector('select')!,
    allowBook: () => label('自行在这本书里查原文').querySelector('input')!,
    allowWeb: () => label('允许联网搜索').querySelector('input')!,
  };
}

async function pick(select: HTMLSelectElement, text: string) {
  await act(async () => {
    const option = [...select.options].find((o) => o.textContent?.includes(text))!;
    expect(option.disabled).toBe(false);
    select.value = option.value;
    select.dispatchEvent(new Event('change', { bubbles: true }));
  });
}

for (const where of ['reader', 'library'] as const) {
  it(where + ' uses a changed cloud default discovered just before saving the question', async () => {
    const view = await chat(where, defaults);
    const ui = controls(view.target);
    try {
      await act(async () => ui.allowBook().click());
      await view.toggle();
      vi.mocked(api.getServicesConfig).mockResolvedValue({
        ...defaults,
        ai: {
          ...defaults.ai,
          taskDefaults: {
            webAgent: { id: 'child', model: 'default' },
            bookAgent: { id: 'child', model: 'review' },
            memory: null,
            compression: null,
          },
        },
      });
      await view.submit();
      expect(view.stream).toHaveBeenCalledOnce();
      expect(view.stream.mock.calls[0][0]).toMatchObject({
        webDefault: true,
        webAgent: '["child","default"]',
        webTarget: '["https://agent.invalid","openai"]',
        bookDefault: true,
        bookAgent: '["child","review"]',
        bookTarget: '["https://agent.invalid","responses"]',
        memoryDefaultRoute: null,
        compressionDefault: false,
      });
    } finally {
      await view.close();
    }
  });

  it(where + ' does not carry over model overrides to a new chat', async () => {
    const view = await chat(where, defaults);
    const ui = controls(view.target);
    try {
      expect(ui.allowWeb().checked).toBe(false);
      expect(ui.allowBook().checked).toBe(false);
      expect(ui.web().value).toBe('');
      expect(ui.memory().value).toBe('');
      await act(async () => ui.allowBook().click());
      expect(ui.book().value).toBe('');
      await pick(ui.book(), 'review');
      await pick(ui.web(), 'default');
      await pick(ui.memory(), '本对话开启 · 跟随默认');
      expect(ui.allowWeb().checked).toBe(false);
      await view.toggle();
      expect(ui.allowWeb().checked).toBe(true);
      if (where === 'reader') {
        const switcher = view.target.querySelector<HTMLSelectElement>('select[aria-label="本书对话"]')!;
        await act(async () => {
          switcher.value = '';
          switcher.dispatchEvent(new Event('change', { bubbles: true }));
        });
      } else {
        const button = [...view.target.querySelectorAll('button')].find((b) => b.textContent === '新对话')!;
        await act(async () => button.click());
      }
      expect(ui.allowWeb().checked).toBe(false);
      expect(ui.web().value).toBe('');
      expect(ui.memory().value).toBe('');
      expect(ui.web().selectedOptions[0].textContent).toBe('跟随默认');
      expect(ui.web().parentElement?.querySelector('[data-resolved-choice]')?.textContent).toBe('review');
      expect(ui.web().textContent).not.toContain('上次选择');
      if (where === 'library') {
        const books = view.target.querySelector<HTMLSelectElement>('select[aria-label="关联书籍"]')!;
        expect(books.value).toBe('book');
        expect(ui.allowBook().checked).toBe(false);
        await pick(books, '全局自由对话');
        expect(ui.book()).toBeNull();
        await pick(view.target.querySelector<HTMLSelectElement>('select[aria-label="关联书籍"]')!, '合成书');
      }
      expect(ui.allowBook().checked).toBe(false);
      expect(ui.book()).toBeNull();
      await act(async () => ui.allowBook().click());
      expect(ui.book().value).toBe('');
      expect(ui.book().selectedOptions[0].textContent).toBe('跟随默认');
      expect(ui.book().parentElement?.querySelector('[data-resolved-choice]')?.textContent).toBe('default');
      await pick(ui.web(), 'default');
      expect(ui.allowWeb().checked).toBe(false);
      expect(ui.book().value).toBe('');
      expect(view.stream).not.toHaveBeenCalled();
      expect(view.save).not.toHaveBeenCalled();
      const entries = Object.entries(localStorage).filter(([k]) => k.includes('last-agent-model'));
      expect(entries).toHaveLength(0);
    } finally {
      await view.close();
    }
  });

  it(where + ' sends the explicitly adopted destinations and uses separate search trails', async () => {
    const view = await chat(where, defaults);
    const ui = controls(view.target);
    try {
      await act(async () => ui.allowBook().click());
      expect(ui.book().selectedOptions[0].textContent).toContain('跟随默认');
      expect(ui.web().selectedOptions[0].textContent).toContain('跟随默认');
      await pick(ui.memory(), '本对话开启 · 跟随默认');
      await view.toggle();
      await view.submit();
      expect(view.stream).toHaveBeenCalledTimes(1);
      const request = view.stream.mock.calls[0][0];
      expect(request).toMatchObject({
        bookAgent: '["child","default"]',
        bookTarget: '["https://agent.invalid","openai"]',
        webAgent: '["child","review"]',
        webTarget: '["https://agent.invalid","responses"]',
        webSearch: defaults.search!.baseUrl,
        memoryAgent: 'default',
        memoryDefaultRoute: '["child","review","https://agent.invalid","responses"]',
        webDefault: true,
        bookDefault: true,
      });
      expect(request.bookTrail).toMatch(/^[a-f0-9]{32}$/);
      expect(request.webTrail).toMatch(/^[a-f0-9]{32}$/);
      expect(request.webTrail).not.toBe(request.bookTrail);
      const cloudValues = cloudState.keys().map((key) => cloudState.getItem(key)).join('');
      expect(cloudValues).not.toContain(request.bookTrail);
      expect(cloudValues).not.toContain(request.webTrail);
      expect(JSON.stringify(localStorage)).not.toContain(request.bookTrail);
      expect(JSON.stringify(localStorage)).not.toContain(request.webTrail);
    } finally {
      await view.close();
    }
  });
}

it.each([
  ['library', 'current_chapter'],
  ['reader', 'general'],
  ['reader', 'library'],
] as const)('%s keeps %s until the reader chooses an available scope', async (where, scope) => {
  const view = await chat(where, config, { ...saved, scope });
  try {
    expect(view.target.textContent).toContain('重新选择检索范围');
    await view.submit();
    expect(view.save).not.toHaveBeenCalled();
    expect(view.stream).not.toHaveBeenCalled();
    expect(view.input.value).toBe('我的问题');
    act(() => {
      if (where === 'library') {
        const select = view.target.querySelector<HTMLSelectElement>('[data-testid="ai-scope-select"]')!;
        select.value = 'notes';
        select.dispatchEvent(new Event('change', { bubbles: true }));
      } else {
        view.target.querySelector<HTMLButtonElement>('[data-testid="inbook-ai-scope-notes"]')!.click();
      }
    });
    expect(view.target.textContent).not.toContain('重新选择检索范围');
    await view.submit();
    expect(view.save.mock.calls[0][1].scope).toBe('notes');
    expect(view.stream.mock.calls[0][0].scope).toBe('notes');
  } finally {
    await view.close();
  }
});
