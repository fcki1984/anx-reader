import { mockChatSubmission } from './mockChatSubmission';
import { cloudState, resetCloudState } from '../api/cloudState';
import { act } from 'react';
import { createRoot } from 'react-dom/client';
import { MemoryRouter } from 'react-router-dom';
import { QueryClient, QueryClientProvider } from '@tanstack/react-query';
import { afterEach, expect, it, vi } from 'vitest';
import { api, libraryStorageKey } from '../api/client';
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
  serviceId: 'main',
  model: 'chat',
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
  Reflect.deleteProperty(HTMLDialogElement.prototype, 'showModal');
  Reflect.deleteProperty(HTMLDialogElement.prototype, 'close');
});

async function chat(where: 'library' | 'reader', services = config, original = saved) {
  vi.stubGlobal('IS_REACT_ACT_ENVIRONMENT', true);
  Object.defineProperty(Element.prototype, 'scrollIntoView', { value: vi.fn(), configurable: true });
  Object.defineProperty(HTMLDialogElement.prototype, 'showModal', {
    value() {
      this.open = true;
    },
    configurable: true,
  });
  Object.defineProperty(HTMLDialogElement.prototype, 'close', {
    value() {
      this.open = false;
    },
    configurable: true,
  });
  rememberChat('book', saved.id);
  vi.spyOn(api, 'listAiSessions').mockResolvedValue({ sessions: [original] });
  vi.spyOn(api, 'listBooks').mockResolvedValue({
    latestSeq: 1,
    books: [
      { bookKey: 'book', title: '合成书', format: 'epub', fileSha256: 'a'.repeat(64) },
      { bookKey: 'extra', title: '渡口', author: '林岚', format: 'epub', fileSha256: 'b'.repeat(64) },
      { bookKey: 'another', title: '沿河行记', author: '林芷', format: 'pdf', fileSha256: 'c'.repeat(64) },
      { bookKey: 'missing', title: '缺书', format: 'pdf', fileSha256: 'd'.repeat(64), hasFile: false },
      { bookKey: 'deleted', title: '删书', format: 'epub', isDeleted: true },
    ].map((book: Partial<CloudBook>) => book as CloudBook),
  });
  vi.spyOn(api, 'getServicesConfig').mockResolvedValue(services);
  vi.spyOn(api, 'listReadingData').mockResolvedValue({ kind: 'roles', items: [] });
  const save = vi.spyOn(api, 'upsertAiSession').mockResolvedValue({ ok: true, seq: 13, session: original });
  const stream = mockChatSubmission();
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
  const submit = async () =>
    act(async () => {
      input.form!.dispatchEvent(new Event('submit', { bubbles: true, cancelable: true }));
    });
  const toggle = async () => act(async () => web.click());
  await act(async () => {
    Object.getOwnPropertyDescriptor(HTMLTextAreaElement.prototype, 'value')!.set!.call(input, '我的问题');
    input.dispatchEvent(new Event('input', { bubbles: true }));
  });
  return {
    target,
    input,
    web,
    toggle,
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

const unbound = { ...saved, bookKey: null, scope: 'general' };
const selected = { bookKey: 'extra', fileSha256: 'b'.repeat(64) };
const savedTools = () => libraryStorageKey('chat-tools-v1.previous');
const libraryTools = () => libraryStorageKey('tool-defaults-v1');

function button(target: Element, text: string) {
  return [...target.querySelectorAll('button')].find((item) => item.textContent?.trim() === text)!;
}

async function selectBook(target: HTMLElement, ...titles: string[]) {
  await act(async () => button(target, '选书').click());
  const dialog = target.querySelector<HTMLDialogElement>('dialog[aria-label="选书"]')!;
  expect(dialog).toBeTruthy();
  await vi.waitFor(async () => {
    await act(async () => {
      await new Promise((resolve) => setTimeout(resolve, 5));
    });
    expect(dialog.textContent).toContain('渡口');
  });
  const row = (name: string) =>
    [...dialog.querySelectorAll('label')].find((label) => label.textContent?.includes(name))!;
  expect(dialog.textContent).not.toContain('删书');
  expect(dialog.textContent).not.toContain('bbbbbbbb');
  expect(dialog.textContent).not.toContain('语义');
  expect(row('缺书').querySelector('input')!.disabled).toBe(true);
  for (const title of titles) {
    expect(row(title).querySelectorAll('input')).toHaveLength(1);
    await act(async () => row(title).querySelector('input')!.click());
  }
  await act(async () => button(dialog, '确认 · ' + titles.length).click());
  expect(dialog.isConnected).toBe(false);
}

for (const where of ['reader', 'library'] as const) {
  it(where + ' uses direct book and web lookup when the library did not select agents', async () => {
    const view = await chat(where);
    try {
      expect(view.web.checked).toBe(false);
      await view.toggle();
      await act(async () => controls(view.target).allowBook().click());
      expect(view.target.querySelector('.anx-web-picker select')).toBeNull();
      expect(view.target.querySelector('.anx-tools-picker select')).toBeNull();
      expect(view.target.textContent).not.toContain('语义模型');
      await view.submit();
      expect(view.stream).toHaveBeenCalledOnce();
      const request = view.stream.mock.calls[0][0];
      expect(request).toMatchObject({
        sessionId: 'previous',
        revision: 12,
        searchBook: true,
        searchNotes: false,
        webSearch: config.search!.baseUrl,
      });
      for (const field of ['webAgent', 'bookAgent', 'webTrail', 'bookTrail', 'semanticModel'])
        expect(request[field as keyof typeof request]).toBeUndefined();
    } finally {
      await view.close();
    }
  });

  it(
    where + ' shows an unavailable agent before saving, with a settings link and a way to turn off web',
    async () => {
      const broken = {
        ...config,
        ai: { ...config.ai, taskDefaults: { webAgent: { id: 'retired', model: 'old' } } },
      };
      const view = await chat(where, broken);
      try {
        await view.toggle();
        await view.submit();
        const link = view.target.querySelector<HTMLAnchorElement>('[role="alert"] a[href$="item=webAgent"]')!;
        expect(link.textContent).toBe('去设置');
        expect(link.closest('details')).toBeNull();
        const alert = link.closest('[role="alert"]')!;
        expect(alert.textContent).toContain('子代理不可用');
        expect(alert.textContent).toContain('改用主模型');
        expect(view.save).not.toHaveBeenCalled();
        expect(view.stream).not.toHaveBeenCalled();
        await act(async () => button(alert, '关闭本会话联网').click());
        expect(view.web.checked).toBe(false);
        expect(alert.isConnected).toBe(false);
        expect(view.input.value).toBe('我的问题');
        await view.submit();
        expect(view.stream).toHaveBeenCalledOnce();
        expect(view.stream.mock.calls[0][0].webSearch).toBeUndefined();
      } finally {
        await view.close();
      }
    },
  );

  it(where + ' shows selected book chips, removes one and sends the other for only this turn', async () => {
    const view = await chat(where, defaults);
    try {
      const ui = controls(view.target);
      expect(button(view.target, '选书').disabled).toBe(true);
      expect(view.target.textContent).toContain('选书前请先开启');
      await act(async () => ui.allowBook().click());
      await selectBook(view.target, '渡口', '沿河行记');
      expect(ui.allowBook().checked).toBe(true);
      expect(ui.allowNotes().checked).toBe(false);
      const strip = view.target.querySelector('.anx-composer-references')!;
      expect(strip.textContent).toContain('《合成书》');
      expect(strip.textContent).toContain('《沿河行记》');
      await act(async () =>
        strip.querySelector<HTMLButtonElement>('[aria-label="移除《沿河行记》"]')!.click(),
      );
      expect(strip.textContent).not.toContain('沿河行记');
      await act(async () => ui.allowNotes().click());
      expect(strip.textContent).not.toContain('搜索已关');
      await view.submit();
      expect(view.stream).toHaveBeenCalledOnce();
      const sent = view.stream.mock.calls[0][0];
      expect(sent).toMatchObject({
        bookKey: 'book',
        searchBook: true,
        searchNotes: true,
        bookAgent: '["child","default"]',
      });
      expect(sent.otherBooks).toEqual([selected]);
      for (const key of ['otherBookAgent', 'otherBookDefault', 'otherBookTarget'])
        expect(sent).not.toHaveProperty(key);
      expect(view.save.mock.calls[0][1].bookKey).toBe('book');
      expect(strip.textContent).not.toContain('渡口');
      expect(ui.allowBook().checked).toBe(true);
      expect(ui.allowNotes().checked).toBe(true);
      expect(cloudState.getItem(savedTools())).not.toMatch(/渡口|extra|otherBooks/);
    } finally {
      await view.close();
    }
  });

  it(where + ' lets the globe override or restore just the inherited web choice', async () => {
    cloudState.setItem(libraryTools(), '{"search_web":true,"search_book":true}');
    const view = await chat(where);
    try {
      expect(view.web.checked).toBe(true);
      expect(view.target.querySelector('.anx-web-picker summary')!.getAttribute('data-enabled')).toBe('true');
      await view.toggle();
      expect(view.web.checked).toBe(false);
      expect(JSON.parse(cloudState.getItem(savedTools())!)).toMatchObject({ search_web: false });
      await act(async () => button(view.target, '恢复云库默认').click());
      expect(view.web.checked).toBe(true);
      expect(controls(view.target).allowBook().checked).toBe(true);
      expect(JSON.parse(cloudState.getItem(savedTools())!)).not.toHaveProperty('search_web');
      await view.submit();
      expect(view.stream.mock.calls[0][0].webSearch).toBe(config.search!.baseUrl);
    } finally {
      await view.close();
    }
  });
}

it('keeps the web switch off and disabled when the library prohibits it', async () => {
  cloudState.setItem(libraryTools(), '{"search_web":false}');
  cloudState.setItem(savedTools(), JSON.stringify({ webSearch: config.search!.baseUrl }));
  const view = await chat('library');
  try {
    expect(view.web.checked).toBe(false);
    expect(view.web.disabled).toBe(true);
    await view.submit();
    expect(view.stream.mock.calls[0][0].webSearch).toBeUndefined();
  } finally {
    await view.close();
  }
});

it('guards the authorized service URL, including old endpoint-only grants', async () => {
  cloudState.setItem(savedTools(), JSON.stringify({ webSearch: 'https://previous.invalid/query' }));
  const view = await chat('reader');
  try {
    expect(view.web.checked).toBe(true);
    expect(view.target.textContent).toContain('地址已变化');
    await view.submit();
    expect(view.save).not.toHaveBeenCalled();
    await view.toggle();
    await view.toggle();
    await view.submit();
    expect(view.stream.mock.calls[0][0].webSearch).toBe(config.search!.baseUrl);
  } finally {
    await view.close();
  }
});

it('provides a direct configuration link when no search service exists', async () => {
  cloudState.setItem(libraryTools(), '{"search_web":true}');
  const view = await chat('reader', { ...config, search: undefined });
  try {
    expect(view.target.querySelector('[role="alert"] a[href$="item=search"]')).toBeTruthy();
    expect(view.target.textContent).toContain('尚未配置联网搜索服务');
    await view.submit();
    expect(view.save).not.toHaveBeenCalled();
    await view.toggle();
    await view.submit();
    expect(view.stream.mock.calls[0][0].webSearch).toBeUndefined();
  } finally {
    await view.close();
  }
});

it.each(['notes', 'whole_book', 'library'])(
  'does not request new material with all tools off in %s',
  async (scope) => {
    cloudState.setItem(libraryTools(), '{"search_web":true,"search_book":true,"search_notes":true}');
    cloudState.setItem(savedTools(), '{"allOff":true}');
    const view = await chat('library', defaults, { ...saved, scope });
    try {
      expect(view.web.checked).toBe(false);
      expect(view.web.disabled).toBe(true);
      expect(controls(view.target).allowBook().disabled).toBe(true);
      await view.submit();
      expect(view.stream).toHaveBeenCalledOnce();
      expect(view.stream.mock.calls[0][0]).toMatchObject({
        scope,
        searchBook: false,
        searchNotes: false,
        grants: [],
      });
      for (const field of [
        'bookAgent',
        'otherBooks',
        'webSearch',
        'webAgent',
        'discussionGrant',
        'replyGrant',
      ])
        expect(view.stream.mock.calls[0][0]).not.toHaveProperty(field);
    } finally {
      await view.close();
    }
  },
);

it('accepts a one-turn book without a linked book, using the same two independent grants', async () => {
  const view = await chat('library', defaults, unbound);
  try {
    await act(async () => controls(view.target).allowNotes().click());
    await selectBook(view.target, '渡口');
    await view.submit();
    const sent = view.stream.mock.calls[0][0];
    expect(sent.scope).toBe('general');
    expect(sent.bookKey).toBeUndefined();
    expect(sent).toMatchObject({ searchBook: false, searchNotes: true });
    expect(sent.otherBooks).toEqual([selected]);
    expect(sent).not.toHaveProperty('otherBookAgent');
    expect(view.save.mock.calls[0][1].bookKey).toBeNull();
    expect(view.target.querySelector('.anx-composer-references')!.textContent).not.toContain('渡口');
  } finally {
    await view.close();
  }
});

it('never treats an unbound conversation with enabled tools as a whole-library grant', async () => {
  cloudState.setItem(libraryTools(), '{"search_book":true,"search_notes":true}');
  const view = await chat('library', defaults, unbound);
  try {
    expect(controls(view.target).allowBook().checked).toBe(true);
    await view.submit();
    const sent = view.stream.mock.calls[0][0];
    expect(sent).toMatchObject({ scope: 'general', searchBook: false, searchNotes: false });
    expect(sent.bookAgent).toBeUndefined();
    expect(sent.otherBooks).toBeUndefined();
  } finally {
    await view.close();
  }
});

it('clears additional books when entering library scope, and leaves library when picking a book', async () => {
  cloudState.setItem(libraryTools(), '{"search_book":true,"search_notes":true}');
  const view = await chat('library', defaults, unbound);
  try {
    const scope = view.target.querySelector<HTMLSelectElement>('[aria-label="检索范围"]')!;
    const strip = view.target.querySelector('.anx-composer-references')!;
    await selectBook(view.target, '渡口');
    await pick(scope, '全库检索');
    expect(strip.textContent).toContain('全库');
    expect(strip.textContent).not.toContain('渡口');
    await selectBook(view.target, '沿河行记');
    expect(scope.value).toBe('general');
    expect(strip.textContent).not.toContain('全库');
    expect(strip.textContent).not.toContain('渡口');
    await view.submit();
    const sent = view.stream.mock.calls[0][0];
    expect(sent.bookKey).toBeUndefined();
    expect(sent.otherBooks).toEqual([{ bookKey: 'another', fileSha256: 'c'.repeat(64) }]);
    expect(sent.bookAgent).toBe('["child","default"]');
  } finally {
    await view.close();
  }
});

it('sends an explicit whole-library range and both search grants even without an associated book', async () => {
  cloudState.setItem(libraryTools(), '{"search_book":true,"search_notes":true}');
  const view = await chat('library', defaults, unbound);
  try {
    await pick(view.target.querySelector<HTMLSelectElement>('[aria-label="检索范围"]')!, '全库检索');
    await view.submit();
    const sent = view.stream.mock.calls[0][0];
    expect(sent).toMatchObject({
      scope: 'library',
      searchBook: true,
      searchNotes: true,
      bookDefault: true,
      bookAgent: '["child","default"]',
      bookTarget: '["https://agent.invalid","openai"]',
    });
    expect(sent.otherBooks).toBeUndefined();
    expect(sent.bookKey).toBeUndefined();
  } finally {
    await view.close();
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
  return {
    memory: () => target.querySelector<HTMLInputElement>('input[aria-label="记忆"]')!,
    allowBook: () => target.querySelector<HTMLInputElement>('input[aria-label="书内搜索"]')!,
    allowNotes: () => target.querySelector<HTMLInputElement>('input[aria-label="搜索笔记"]')!,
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

  it(where + ' starts a new conversation with library defaults and no prior choices', async () => {
    const view = await chat(where, defaults);
    const ui = controls(view.target);
    try {
      await act(async () => ui.allowBook().click());
      await selectBook(view.target, '渡口');
      await view.toggle();
      await act(async () => ui.memory().click());
      await act(async () => {
        if (where === 'library')
          view.target.querySelector<HTMLButtonElement>('[data-testid="ai-new-session-btn"]')!.click();
        else {
          const picker = view.target.querySelector<HTMLSelectElement>('[aria-label="本书对话"]')!;
          picker.value = '';
          picker.dispatchEvent(new Event('change', { bubbles: true }));
        }
      });
      expect(ui.allowBook().checked).toBe(false);
      expect(ui.memory().checked).toBe(false);
      expect(view.target.querySelector('.anx-composer-references')!.textContent).not.toContain('渡口');
      expect(view.target.querySelector<HTMLInputElement>('.anx-web-picker input')!.checked).toBe(false);
      expect(view.stream).not.toHaveBeenCalled();
    } finally {
      await view.close();
    }
  });

  it(where + ' sends the explicitly adopted destinations and uses separate search trails', async () => {
    const view = await chat(where, defaults);
    const ui = controls(view.target);
    try {
      await act(async () => ui.allowBook().click());
      await act(async () => ui.memory().click());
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
        memoryAgent: 'all',
        memoryEnabled: true,
        memoryDefaultRoute: '["child","review","https://agent.invalid","responses"]',
        webDefault: true,
        bookDefault: true,
      });
      expect(request.bookTrail).toMatch(/^[a-f0-9]{32}$/);
      expect(request.webTrail).toMatch(/^[a-f0-9]{32}$/);
      expect(request.webTrail).not.toBe(request.bookTrail);
      const cloudValues = cloudState
        .keys()
        .map((key) => cloudState.getItem(key))
        .join('');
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

it('keeps the selection while either grant is active and drops it when both are off', async () => {
  const view = await chat('library', defaults, unbound);
  try {
    const ui = controls(view.target);
    await act(async () => ui.allowBook().click());
    await act(async () => ui.allowNotes().click());
    await selectBook(view.target, '渡口');
    const strip = view.target.querySelector('.anx-composer-references')!;
    await act(async () => ui.allowBook().click());
    expect(strip.textContent).toContain('渡口');
    await act(async () => ui.allowNotes().click());
    expect(strip.textContent).not.toContain('渡口');
    expect(button(view.target, '选书').disabled).toBe(true);
    await act(async () => ui.allowBook().click());
    expect(strip.textContent).not.toContain('渡口');
    await view.submit();
    expect(view.stream.mock.calls[0][0]).toMatchObject({ searchBook: false, searchNotes: false });
    expect(view.stream.mock.calls[0][0]).not.toHaveProperty('otherBooks');
  } finally {
    await view.close();
  }
});

it.each(['library', 'reader'] as const)(
  'shows a service change discovered while %s was preparing the turn',
  async (where) => {
    cloudState.setItem(libraryTools(), '{"search_web":true}');
    const view = await chat(where);
    try {
      expect(view.web.checked).toBe(true);
      vi.mocked(api.getServicesConfig).mockResolvedValue({
        ...config,
        search: { baseUrl: 'https://updated.invalid' },
      });
      await view.submit();
      expect(view.target.textContent).toContain('地址已变化');
      expect(view.save).not.toHaveBeenCalled();
      expect(view.stream).not.toHaveBeenCalled();
      expect(view.input.value).toBe('我的问题');
      await view.toggle();
      await view.toggle();
      await view.submit();
      expect(view.stream.mock.calls[0][0].webSearch).toBe('https://updated.invalid');
    } finally {
      await view.close();
    }
  },
);

it('blocks only active book search when its assigned model becomes unavailable', async () => {
  const view = await chat('library', {
    ...defaults,
    ai: { ...defaults.ai, taskDefaults: { bookAgent: { id: 'missing', model: 'old' } } },
  });
  try {
    const ui = controls(view.target);
    await act(async () => ui.allowBook().click());
    await view.submit();
    expect(view.target.querySelector('[role="alert"] a[href$="item=bookAgent"]')).toBeTruthy();
    expect(view.save).not.toHaveBeenCalled();
    expect(view.stream).not.toHaveBeenCalled();
    await act(async () => ui.allowBook().click());
    await act(async () => ui.allowNotes().click());
    await view.submit();
    expect(view.stream.mock.calls[0][0]).toMatchObject({ searchBook: false, searchNotes: true });
    expect(view.stream.mock.calls[0][0]).not.toHaveProperty('bookAgent');
  } finally {
    await view.close();
  }
});
