import { mockChatSubmission } from './mockChatSubmission';
import { act } from 'react';
import { createRoot } from 'react-dom/client';
import { MemoryRouter } from 'react-router-dom';
import { QueryClient, QueryClientProvider } from '@tanstack/react-query';
import { afterEach, beforeEach, expect, it, vi } from 'vitest';
import { api, ApiError, currentDeviceId, libraryStorageKey } from '../api/client';
import { pdfOriginalIssue } from '../api/pdfOriginal';
import { forgetChatParts } from '../api/chatDraftParts';
import { bindCloudState, cloudState, resetCloudState, type WebIdentity } from '../api/cloudState';
import { cloudAvailable, endCloudVisit, reportConnectionLoss, resumeCloud } from '../api/cloudConnection';
import type { AiSession, AiTurn, CloudBook, CloudServicesConfig, ToolReceipt } from '../api/types';
import { turnLink } from '../api/aiTurns';
import { AiPage } from '../pages/AiPage';
import { InBookAiPanel } from '../reader/InBookAiPanel';
import { messageVersions } from '../components/ChatBranches';

const book = { bookKey: 'book', fileSha256: 'current', title: '合成书', format: 'epub' } as CloudBook;
const saved: AiSession = {
  id: 'one',
  bookKey: book.bookKey,
  title: '会话甲',
  updatedAtMs: 1,
  revision: 1,
  scope: 'whole_book',
  messages: [
    { id: 'q', role: 'user', content: '问题' },
    { id: 'a', role: 'assistant', content: '上一条答复' },
  ],
};
const config = (model: string) =>
  ({
    ai: {
      activeProviderId: 'site',
      providers: [
        { id: 'site', name: '合成服务', model, protocol: 'openai', baseUrl: 'https://unused.invalid' },
      ],
    },
  }) as CloudServicesConfig;
const data =
  'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNk+M/wHwAF/gL+X2NDWQAAAABJRU5ErkJggg==';

afterEach(async () => {
  forgetChatParts();
  resetCloudState();
  resumeCloud();
  if (currentDeviceId()) {
    vi.stubGlobal('fetch', vi.fn(async () => Response.json({ ok: true })));
    await api.logout();
  }
  document.body.replaceChildren();
  vi.unstubAllGlobals();
  vi.restoreAllMocks();
  Reflect.deleteProperty(Element.prototype, 'scrollIntoView');
});

let identity: WebIdentity;
let savedState: Record<string, string>;
let browserNumber = 0;
beforeEach(() => {
  identity = { libraryId: 'offline-fixture', generation: '1', deviceId: 'browser-' + ++browserNumber };
});
async function authenticate(entries: Record<string, string> = {}, owner: WebIdentity = identity) {
  vi.stubGlobal('fetch', vi.fn(async (url: string) => {
    if (url === '/api/auth/me') return Response.json(owner);
    if (url === '/api/auth/logout') return Response.json({ ok: true });
    throw new Error('unexpected network request ' + url);
  }));
  await api.me();
  const state = savedState = { ...entries };
  bindCloudState(owner, state, async edits => {
    for (const edit of edits) {
      if (edit.value === null) delete state[edit.key];
      else state[edit.key] = edit.value;
    }
    return Object.fromEntries(edits.map(edit => [edit.key, edit.value]));
  });
}

async function chat(session: AiSession = saved, services = config('vision'), source = book) {
  vi.stubGlobal('IS_REACT_ACT_ENVIRONMENT', true);
  Object.defineProperty(Element.prototype, 'scrollIntoView', { value: vi.fn(), configurable: true });
  vi.spyOn(api, 'listAiSessions').mockResolvedValue({ sessions: [session] });
  vi.spyOn(api, 'listBooks').mockResolvedValue({ latestSeq: 1, books: [source] });
  vi.spyOn(api, 'getServicesConfig').mockResolvedValue(services);
  vi.spyOn(api, 'listReadingData').mockResolvedValue({ kind: 'roles', items: [] });
  const save = vi.spyOn(api, 'upsertAiSession').mockImplementation(async (_id, data) => {
    const revision = (data.revision ?? 0) + 1;
    return { ok: true, seq: revision, session: { ...session, ...data, revision } };
  });
  const stream = mockChatSubmission();
  const target = document.createElement('main');
  document.body.append(target);
  const root = createRoot(target);
  const client = new QueryClient({ defaultOptions: { queries: { retry: false, staleTime: Infinity } } });
  client.setQueryData(['servicesConfig'], services);
  const picture = () => target.querySelector<HTMLImageElement>('img[alt="待发送的图片"]');
  const input = () => target.querySelector<HTMLTextAreaElement>('textarea')!;
  const visibleModel = () => picker().parentElement?.querySelector('[data-resolved-choice]')?.textContent;
  const send = () => target.querySelector<HTMLButtonElement>('button[data-testid$="-send-btn"]')!;
  async function until(ready: () => boolean) {
    for (let n = 0; n < 60 && !ready(); n++)
      await act(async () => {
        await new Promise((resolve) => setTimeout(resolve, 10));
      });
    expect(ready()).toBe(true);
  }
  async function open(where: 'library' | 'reader', quote?: string, focusTurn?: AiTurn, answer = '上一条答复') {
    await act(async () =>
      root.render(
        <QueryClientProvider client={client}>
          <MemoryRouter initialEntries={[focusTurn ? turnLink(focusTurn) : '/ai?session=one']}>
            {where === 'library' ? (
              <AiPage />
            ) : (
              <InBookAiPanel
                initialSession={saved.id}
                bookKey={book.bookKey}
                bookTitle={book.title}
                fileSha256={book.fileSha256}
                chapterTitle="第一章"
                format={source.format}
                capturePage={source.format === 'pdf' ? vi.fn() : undefined}
                currentCfi={source.format === 'pdf' ? 'epubcfi(/6/4)' : 'cfi'}
                focusTurn={focusTurn}
                initialQuote={quote}
                initialQuoteCfi="quote-cfi"
                getChapterText={async () => ''}
                onJumpToLocator={vi.fn()}
                onClose={vi.fn()}
              />
            )}
          </MemoryRouter>
        </QueryClientProvider>,
      ),
    );
    await until(() => !!target.textContent?.includes(answer) && !input().disabled);
  }
  async function startPick() {
    const file = target.querySelector<HTMLInputElement>('[aria-label="选择对话附图"]')!;
    const bytes = Uint8Array.from(atob(data), (c) => c.charCodeAt(0));
    Object.defineProperty(file, 'files', { value: [new File([bytes], 'image.png', { type: 'image/png' })] });
    await act(async () => file.dispatchEvent(new Event('change', { bubbles: true })));
  }
  async function pick() {
    await startPick();
    await until(() => !!picture());
    expect(picture()?.src).toBe('data:image/png;base64,' + data);
  }
  const type = (text: string) =>
    act(async () => {
      Object.getOwnPropertyDescriptor(HTMLTextAreaElement.prototype, 'value')!.set!.call(input(), text);
      input().dispatchEvent(new Event('input', { bubbles: true }));
    });
  const submit = async () => {
    expect(send().disabled).toBe(false);
    await act(async () => send().click());
    await until(() => !!send());
  };
  const picker = () => target.querySelector<HTMLSelectElement>('select[aria-label="本次对话模型"]')!;
  const choose = (value: string) =>
    act(async () => {
      picker().value = value;
      picker().dispatchEvent(new Event('change', { bubbles: true }));
    });
  return {
    picker,
    visibleModel,
    choose,
    until,
    target,
    input,
    picture,
    send,
    open,
    startPick,
    pick,
    type,
    submit,
    async attachOriginal() {
      const page = target.querySelector<HTMLInputElement>('[aria-label="PDF 实际页码"]')!;
      if (!page.value) await act(async () => {
        Object.getOwnPropertyDescriptor(HTMLInputElement.prototype, 'value')!.set!.call(page, '2');
        page.dispatchEvent(new Event('input', { bubbles: true }));
      });
      await act(async () => [...target.querySelectorAll('button')].find(b => b.textContent === '本轮附上原图')!.click());
      expect(target.querySelector('[data-pdf-original]')?.textContent).toContain('第 2 页');
    },
    save,
    stream,
    client,
    review: () =>
      [...target.querySelectorAll('button')].find((b) => b.textContent === '沿当前显示的分支继续'),
    refresh: async (...sessions: AiSession[]) => {
      vi.mocked(api.listAiSessions).mockResolvedValue({ sessions });
      await act(async () => {
        await client.invalidateQueries({ queryKey: ['aiSessions'] });
        await new Promise((resolve) => setTimeout(resolve, 10));
      });
    },
    branch: () => target.querySelector<HTMLSelectElement>('[aria-label="对话分支"]')!,
    async pause() {
      await act(async () => { reportConnectionLoss(); root.render(null); });
      client.clear();
      resetCloudState(true);
      resumeCloud();
      // The identity check can release the previous UI a second time.
      endCloudVisit();
      return { ...savedState };
    },
    close: async () => {
      await act(async () => root.unmount());
      client.clear();
    },
  };
}

it('requires a valid PDF page, matching grant, original file, copy access and an image model', () => {
  const base = {
    model: { label: 'vision', request: { chatTarget: 'route', providerId: 'site', model: 'vision' } },
    config: config('vision'), book: { ...book, format: 'pdf' },
    currentCfi: 'epubcfi(/6/4)', grants: ['current_chapter_content'],
  };
  for (const page of [0, -1, 2.5, Number.MAX_SAFE_INTEGER + 1, NaN, Infinity]) expect(pdfOriginalIssue(base, page)).toContain('实际页码');
  expect(pdfOriginalIssue({ ...base, grants: ['chapter_content_by_href'] }, 1_000_000)).toBeUndefined();
  const known = { ...base, pageCount: 1_000_000, grants: ['chapter_content_by_href'] };
  expect(pdfOriginalIssue(known, 1_000_000)).toBeUndefined();
  expect(pdfOriginalIssue(known, 1_000_001)).toContain('共 1000000 页');
  expect(pdfOriginalIssue(base, 3)).toContain('仅允许读取本页');
  expect(pdfOriginalIssue({ ...base, book }, 2)).toContain('原件不可用');
  expect(pdfOriginalIssue({ ...base, book: { ...base.book, fileSha256: '' } }, 2)).toContain('原件不可用');
  expect(pdfOriginalIssue({ ...base, grants: [] }, 2)).toContain('读取章节或页');
  expect(pdfOriginalIssue({
    ...base, config: config('o3-mini'), model: {
      ...base.model, request: { ...base.model.request, model: 'o3-mini' },
    },
  }, 2)).toContain('无法处理图片');
  expect(pdfOriginalIssue({ ...base, allowCopy: false }, 2)).toContain('不允许复制');
  expect(pdfOriginalIssue(base, 2)).toBeUndefined();
  expect(pdfOriginalIssue({ ...base, grants: ['chapter_content_by_href'] }, 35)).toBeUndefined();
});

for (const where of ['reader', 'library'] as const) {
  it(where + ' sends an explicitly attached original once, independent of the question wording', async () => {
    const view = await chat(saved, config('vision'), { ...book, format: 'pdf' });
    const grant = where === 'reader' ? 'current_chapter_content' : 'chapter_content_by_href';
    cloudState.setItem(libraryStorageKey('tool-defaults-v1'), JSON.stringify({ [grant]: true }));
    const ask = vi.spyOn(window, 'confirm');
    try {
      await view.open(where);
      const question = '这个数字对吗？';
      await view.type(question);
      const page = view.target.querySelector<HTMLInputElement>('[aria-label="PDF 实际页码"]')!;
      const attach = () => [...view.target.querySelectorAll('button')].find(b => b.textContent === '本轮附上原图')!;
      const chip = () => view.target.querySelector('[data-pdf-original]');
      if (where === 'reader') expect(page.value).toBe('2');
      else {
        expect(page.value).toBe('');
        expect(attach().disabled).toBe(true);
        await act(async () => {
          Object.getOwnPropertyDescriptor(HTMLInputElement.prototype, 'value')!.set!.call(page, '2');
          page.dispatchEvent(new Event('input', { bubbles: true }));
        });
      }
      expect(page.closest('fieldset')?.textContent).toMatch(/合成书.*第 2 页.*合成服务.*vision.*不存入对话/);
      await act(async () => attach().click());
      expect(chip()?.textContent).toMatch(/第 2 页.*vision/);
      expect(view.target.querySelector<HTMLInputElement>('[aria-label="选择对话附图"]')?.disabled).toBe(true);
      await act(async () => view.target.querySelector<HTMLButtonElement>('[aria-label="移除 PDF 原图"]')!.click());
      expect(chip()).toBeNull();
      expect(view.input().value).toBe(question);
      expect(view.stream).not.toHaveBeenCalled();
      expect(view.save).not.toHaveBeenCalled();
      await act(async () => attach().click());
      await view.submit();
      await view.until(() => !!view.stream.mock.calls.length);
      expect(ask).not.toHaveBeenCalled();
      expect(view.stream.mock.calls[0][0]).toMatchObject({
        pdfImagePage: 2, sendImage: false, bookKey: 'book', fileSha256: 'current',
        providerId: 'site', model: 'vision', grants: [grant],
      });
      expect(chip()).toBeNull();
      expect(view.save.mock.calls[0][1].messages?.at(-1)?.upload).toBeUndefined();
    } finally { await view.close(); }
  });

  it(where + ' never guesses permission or a page number from a PDF request', async () => {
    const view = await chat(saved, config('vision'), { ...book, format: 'pdf' });
    cloudState.setItem(libraryStorageKey('tool-defaults-v1'), JSON.stringify({ chapter_content_by_href: true }));
    const ask = vi.spyOn(window, 'confirm');
    try {
      await view.open(where);
      await view.type('核对第 2 页原图，再帮我看下一页原图。');
      await view.submit();
      expect(view.stream).toHaveBeenCalledOnce();
      expect(view.stream.mock.calls[0][0].pdfImagePage).toBeUndefined();
      expect(ask).not.toHaveBeenCalled();
    } finally { await view.close(); }
  });

  it.each(['manual', 'remote', 'clone'])(where + ' isolates a PDF selection on a %s branch change', async change => {
    const original: AiSession = {
      ...saved, activeTip: 1, leaves: [1, 2],
      messages: [...saved.messages, { role: 'assistant', id: 'alternate', parent: 0, content: '另一分支' }],
    };
    const view = await chat(original, config('vision'), { ...book, format: 'pdf' });
    cloudState.setItem(libraryStorageKey('tool-defaults-v1'), JSON.stringify({ chapter_content_by_href: true }));
    try {
      await view.open(where);
      await view.type('仍然留在原处的草稿');
      await view.attachOriginal();
      if (change === 'remote') {
        await view.refresh({ ...original, revision: 2, activeTip: 2 });
      } else if (change === 'clone') {
        vi.spyOn(api, 'cloneAiSession').mockResolvedValue({
          session: { ...original, id: 'clone', title: '独立副本', activeTip: 2, revision: 2 }, tip: 2,
        });
        await act(async () => [...view.target.querySelectorAll('button')].find(b => b.textContent === '复制对话')!.click());
      } else {
        await act(async () => {
          view.branch().value = '2';
          view.branch().dispatchEvent(new Event('change', { bubbles: true }));
        });
      }
      await view.until(() => !!view.target.querySelector('[data-chat-row="alternate"]'));
      expect(view.target.querySelector('[data-pdf-original]')).toBeNull();
      expect(view.stream).not.toHaveBeenCalled();
      if (change === 'clone') expect(view.input().value).toBe('');
      if (change === 'remote') expect(view.review()).toBeDefined();
    } finally { await view.close(); }
  });

  it.each(['before dispatch', 'after dispatch', 'accepted', 'removed'])(where +
    ' reconnects a normal question without duplicating an attachment, interruption %s', async mode => {
    await authenticate();
    const view = await chat(saved, config('vision'), { ...book, format: 'pdf' });
    const storage = vi.spyOn(Storage.prototype, 'setItem');
    cloudState.setItem(libraryStorageKey('tool-defaults-v1'), JSON.stringify({ chapter_content_by_href: true }));
    try {
      await view.open(where);
      await view.type('留下同样的文字，仍然不能复用已发附件');
      await view.attachOriginal();
      if (mode === 'removed') {
        await act(async () => view.target.querySelector<HTMLButtonElement>('[aria-label="移除 PDF 原图"]')!.click());
      } else {
        vi.mocked(api.streamAiChat).mockImplementationOnce(async (request, handlers) => {
          expect(request.pdfImagePage).toBe(2);
          if (mode !== 'before dispatch') handlers.onDispatch?.();
          if (mode === 'accepted') handlers.onAccepted?.({
            submissionId: request.submissionId!, requestId: 'original', revision: 2,
          });
          reportConnectionLoss();
          throw new TypeError('no SSE response');
        });
        await act(async () => view.send().click());
        expect(cloudAvailable()).toBe(false);
      }
      const state = await view.pause();
      expect(storage).not.toHaveBeenCalled();
      await authenticate(state);
      await view.open(where);
      const page = view.target.querySelector('[data-pdf-original]');
      if (mode === 'before dispatch') expect(page?.textContent).toContain('第 2 页');
      else expect(page).toBeNull();
      expect(api.streamAiChat).toHaveBeenCalledTimes(mode === 'removed' ? 0 : 1);
      expect(view.stream).not.toHaveBeenCalled();
      expect(view.save).not.toHaveBeenCalled();
    } finally { await view.close(); }
  });
}

it.each([
  'same visit', 'changed model', 'changed edition', 'changed text', 'changed device',
  'changed generation', 'changed library', 'logout', 'expired', 'other tab', 'submitted',
])('checks private image ownership on reconnect, %s', async mode => {
  await authenticate();
  const view = await chat();
  const storage = vi.spyOn(Storage.prototype, 'setItem');
  try {
    await view.open('library');
    await view.type('我的未发问题');
    await view.pick();
    if (mode === 'submitted') {
      vi.mocked(api.streamAiChat).mockImplementationOnce(async (request, handlers) => {
        expect(request.sendImage).toBe(true);
        handlers.onDispatch?.();
        reportConnectionLoss();
        throw new TypeError('lost before acceptance');
      });
      await act(async () => view.send().click());
      expect(cloudAvailable()).toBe(false);
    }
    const state = await view.pause();
    expect(storage).not.toHaveBeenCalled();
    expect(JSON.stringify(state)).not.toContain(data);
    if (mode === 'changed model') {
      delete state['chat-choice-v1.one'];
      vi.mocked(api.getServicesConfig).mockResolvedValue(config('different-vision-model'));
    }
    if (mode === 'changed edition')
      vi.mocked(api.listBooks).mockResolvedValue({ latestSeq: 2, books: [{ ...book, fileSha256: 'changed' }] });
    if (mode === 'changed text') state['draft.["ai","one",""]'] = '另一个浏览器写的草稿';
    if (mode === 'logout') await api.logout();
    if (mode === 'expired') new ApiError(401, 'unauthorized', '登录已失效');
    if (mode === 'other tab') window.dispatchEvent(new StorageEvent('storage', { key: 'anx:session-change' }));
    if (mode === 'changed generation' || mode === 'changed library') {
      const changed = mode === 'changed generation' ? { generation: '2' } : { libraryId: 'another' };
      await expect(authenticate(state, { ...identity, ...changed })).rejects.toMatchObject({ code: 'library_changed' });
    }
    await authenticate(state, mode === 'changed device' ? { ...identity, deviceId: 'other' } : identity);
    await view.open('library');
    if (mode === 'same visit') expect(view.picture()?.src).toContain(data);
    else expect(view.picture()).toBeNull();
    expect(view.input().value).toBe(mode === 'changed text' ? '另一个浏览器写的草稿' : '我的未发问题');
    expect(api.streamAiChat).toHaveBeenCalledTimes(mode === 'submitted' ? 1 : 0);
    expect(view.save).not.toHaveBeenCalled();
  } finally { await view.close(); }
});

it('does not reattach PDF originals across new sessions or books with identical files', async () => {
  const pdf = { ...book, format: 'pdf' };
  const view = await chat(saved, config('vision'), pdf);
  vi.mocked(api.listBooks).mockResolvedValue({
    latestSeq: 2, books: [pdf, { ...pdf, bookKey: 'copy', title: '同一文件的另一本书' }],
  });
  cloudState.setItem(libraryStorageKey('tool-defaults-v1'), JSON.stringify({ chapter_content_by_href: true }));
  try {
    await view.open('library');
    await view.attachOriginal();
    await act(async () => view.target.querySelector<HTMLButtonElement>('[data-testid="ai-new-session-btn"]')!.click());
    const picker = () => view.target.querySelector<HTMLSelectElement>('[data-testid="ai-book-select"]')!;
    await view.until(() => !!picker() && !picker().disabled);
    expect(view.target.querySelector('[data-pdf-original]')).toBeNull();
    expect(picker().value).toBe('');
    await act(async () => {
      picker().value = book.bookKey;
      picker().dispatchEvent(new Event('change', { bubbles: true }));
    });
    await view.attachOriginal();
    for (const key of ['copy', book.bookKey]) {
      await act(async () => {
        picker().value = key;
        picker().dispatchEvent(new Event('change', { bubbles: true }));
      });
      expect(view.target.querySelector('[data-pdf-original]')).toBeNull();
    }
    expect(view.stream).not.toHaveBeenCalled();
  } finally { await view.close(); }
});

it('blocks an attached PDF page after a model switch until it is explicitly reviewed or removed', async () => {
  const services = config('vision');
  services.ai.providers[0].models = ['vision', 'another'];
  const view = await chat({ ...saved, serviceId: 'site', model: 'vision' }, services, { ...book, format: 'pdf' });
  cloudState.setItem(libraryStorageKey('tool-defaults-v1'), JSON.stringify({ current_chapter_content: true }));
  try {
    await view.open('reader');
    await view.type('这个数字对吗？');
    await act(async () => [...view.target.querySelectorAll('button')].find(b => b.textContent === '本轮附上原图')!.click());
    await view.choose(JSON.stringify(['site', 'another']));
    expect(view.send().disabled).toBe(true);
    expect(view.target.textContent).toContain('接收原图的模型已变化');
    expect(view.stream).not.toHaveBeenCalled();
    await act(async () => [...view.target.querySelectorAll('button')].find(b => b.textContent === '更换本轮原图')!.click());
    await view.submit();
    expect(view.stream.mock.calls[0][0]).toMatchObject({ pdfImagePage: 2, model: 'another' });
  } finally { await view.close(); }
});

it('distinguishes PDF recipients with the same displayed service and model names', async () => {
  const services = config('vision');
  services.ai.providers.push({ ...services.ai.providers[0], id: 'other', baseUrl: 'https://other.invalid' });
  const view = await chat({ ...saved, serviceId: 'site', model: 'vision' }, services, { ...book, format: 'pdf' });
  cloudState.setItem(libraryStorageKey('tool-defaults-v1'), JSON.stringify({ current_chapter_content: true }));
  try {
    await view.open('reader');
    await view.type('核对原页');
    const attach = () => [...view.target.querySelectorAll('button')].find(b => b.textContent === '本轮附上原图')!;
    expect(attach().closest('fieldset')?.textContent).toContain('合成服务 (site) · vision');
    await act(async () => attach().click());
    await view.choose(JSON.stringify(['other', 'vision']));
    expect(view.send().disabled).toBe(true);
    expect(view.target.querySelector('[data-pdf-original]')?.textContent).toContain('接收原图的模型已变化');
    const page = view.target.querySelector('[aria-label="PDF 实际页码"]')!;
    expect(page.closest('fieldset')?.textContent).toContain('合成服务 (other) · vision');
    expect(view.stream).not.toHaveBeenCalled();
  } finally { await view.close(); }
});

it('drops an original-page selection when the file is replaced, even if the old edition returns', async () => {
  const pdfBook = { ...book, format: 'pdf' };
  const view = await chat(saved, config('vision'), pdfBook);
  cloudState.setItem(libraryStorageKey('tool-defaults-v1'), JSON.stringify({ chapter_content_by_href: true }));
  try {
    await view.open('library');
    await view.type('核对原图。');
    const page = view.target.querySelector<HTMLInputElement>('[aria-label="PDF 实际页码"]')!;
    await act(async () => {
      Object.getOwnPropertyDescriptor(HTMLInputElement.prototype, 'value')!.set!.call(page, '9');
      page.dispatchEvent(new Event('input', { bubbles: true }));
    });
    await act(async () => [...view.target.querySelectorAll('button')].find(b => b.textContent === '本轮附上原图')!.click());
    expect(view.target.querySelector('[data-pdf-original]')?.textContent).toContain('第 9 页');
    for (const fileSha256 of ['new-edition', book.fileSha256]) {
      vi.mocked(api.listBooks).mockResolvedValue({ latestSeq: 2, books: [{ ...pdfBook, fileSha256 }] });
      await act(async () => {
        await view.client.invalidateQueries({ queryKey: ['books'] });
        await new Promise(resolve => setTimeout(resolve, 10));
      });
      expect(view.target.querySelector('[data-pdf-original]')).toBeNull();
    }
    await view.submit();
    expect(view.stream.mock.calls[0][0].pdfImagePage).toBeUndefined();
  } finally { await view.close(); }
});

it('does not re-upload old tool history when sending another turn or editing session metadata', async () => {
  const text = '不会随提问发出的进度说明';
  const toolSteps: ToolReceipt[] = Array.from({ length: 270 }, () => ({
    name: 'assistant_progress', status: 'success', text,
  }));
  const message = { ...saved.messages[1], toolSteps };
  const next = { id: 'next', role: 'user' as const, content: '再来一次' };
  const sessionWrite = { ...saved, messages: [saved.messages[0], message, next] };
  const outgoing: string[] = [];
  vi.stubGlobal('fetch', vi.fn(async (_url: string, init: RequestInit) => {
    outgoing.push(String(init.body));
    return init.method === 'PUT' ? Response.json({ ok: true, seq: 2 }) : new Response('');
  }));
  await api.upsertAiSession(saved.id, sessionWrite);
  await api.streamAiChat({ sessionId: saved.id, sessionWrite, revision: 1, messages: [next] }, {});
  expect(outgoing).toHaveLength(2);
  for (const body of outgoing) {
    expect(body).not.toContain('toolSteps');
    expect(body).not.toContain(text);
    expect(body).toContain(message.content);
    expect(body).toContain(next.content);
  }
  expect(message.toolSteps).toHaveLength(270);
});

it('keeps unsent image, selection and text when moving between the open book and the AI page', async () => {
  const view = await chat();
  try {
    await view.open('reader', '选中的原句');
    await view.pick();
    await view.type('我的追问');
    await view.open('library');
    expect(view.input().value).toBe('我的追问');
    const stored = cloudState.keys().map((key) => cloudState.getItem(key));
    expect(stored).toContain('我的追问');
    expect(JSON.stringify(stored)).not.toContain(data);
    expect(JSON.stringify(stored)).not.toContain('选中的原句');
    expect(view.target.textContent).toContain('选中的原句');
    expect(view.picture()?.src).toContain(data);
    expect(view.save).not.toHaveBeenCalled();
    expect(view.stream).not.toHaveBeenCalled();
    await view.open('reader');
    expect(view.picture()?.src).toContain(data);
    expect(view.target.textContent).toContain('选中的原句');
    await view.open('library');
    await view.submit();
    expect(view.save.mock.calls[0][1].messages?.at(-1)).toMatchObject({
      upload: data,
      content: '「选中的原句」\n我的追问',
    });
    expect(view.stream.mock.calls[0][0]).toMatchObject({
      sendImage: true,
      selectedText: '选中的原句',
      selectedCfi: 'quote-cfi',
    });
    expect(view.picture()).toBeNull();
    await view.open('reader');
    expect(view.picture()).toBeNull();
    expect(view.target.textContent).not.toContain('选中的原句');
  } finally {
    await view.close();
  }
});

it('skips hidden tool envelopes and returns to the descendant of the selected question or answer', () => {
  const versions = messageVersions(
    [
      saved.messages[0],
      { id: 'hidden', role: 'assistant', content: '工具存档', internal: true },
      { id: 'first', role: 'assistant', content: '第一份回答' },
      { id: 'follow', role: 'user', content: '追问' },
      { id: 'second', role: 'assistant', content: '第二份回答', parent: 0 },
      { id: 'edit', role: 'user', content: '编辑后的问题', parent: -1 },
      { id: 'edited-reply', role: 'assistant', content: '编辑后的回答' },
    ],
    [3, 4, 6],
  );
  expect(versions.get('q')).toEqual({ position: 0, tips: [4, 6] });
  expect(versions.get('edit')).toEqual({ position: 1, tips: [4, 6] });
  expect(versions.get('second')).toEqual({ position: 1, tips: [3, 4] });
  expect(versions.get('first')).toEqual({ position: 0, tips: [3, 4] });
  expect(versions.has('hidden')).toBe(false);
  expect(versions.has('follow')).toBe(false);
});

const continued: AiSession = {
  ...saved,
  revision: 4,
  messages: [
    ...saved.messages,
    { id: 'phone-q', role: 'user', content: '手机问题' },
    { id: 'phone-a', role: 'assistant', content: '手机续答' },
  ],
};

for (const where of ['reader', 'library'] as const) {
  it(`${where} follows an idle remote continuation with its full transcript and revision`, async () => {
    const view = await chat();
    try {
      await view.open(where);
      await view.refresh(continued);
      expect(view.review()).toBeUndefined();
      await view.type('接着聊');
      await view.submit();
      expect(view.save.mock.calls[0][1]).toMatchObject({ revision: 4, continueFrom: 3 });
      expect(view.save.mock.calls[0][1].messages?.slice(0, -1)).toEqual(continued.messages);
      expect(view.stream.mock.calls[0][0].messages.at(-2)?.content).toBe('手机续答');
    } finally {
      await view.close();
    }
  });

  it(`${where} asks before continuing a remote turn with an unsent image and draft`, async () => {
    const view = await chat();
    try {
      await view.open(where);
      await view.pick();
      await view.type('写到一半');
      await view.refresh(continued);
      expect(view.target.textContent).toContain('手机续答');
      expect(view.input().value).toBe('写到一半');
      expect(view.picture()?.src).toContain(data);
      expect(view.send().disabled).toBe(true);
      await act(async () =>
        view.input().form!.dispatchEvent(new Event('submit', { bubbles: true, cancelable: true })),
      );
      expect(view.save).not.toHaveBeenCalled();
      expect(view.stream).not.toHaveBeenCalled();
      await view.refresh({ ...continued, revision: 5, customTitle: '手机改名' });
      await act(async () => view.review()!.click());
      await view.submit();
      expect(view.save.mock.calls[0][1]).toMatchObject({ revision: 5, continueFrom: 3 });
      expect(view.save.mock.calls[0][1].messages?.at(-1)).toMatchObject({
        content: '写到一半',
        upload: data,
      });
    } finally {
      await view.close();
    }
  });

  it(`${where} asks on a remote branch change even without text and keeps an explicit branch on rename`, async () => {
    const view = await chat();
    const sibling: AiSession = {
      ...saved,
      revision: 6,
      leaves: [1, 2],
      messages: [...saved.messages, { id: 'other', parent: 0, role: 'assistant', content: '另一条答复' }],
    };
    try {
      await view.open(where);
      await view.refresh(sibling);
      expect(view.review()).toBeDefined();
      await act(async () => {
        view.branch().value = '1';
        view.branch().dispatchEvent(new Event('change', { bubbles: true }));
      });
      await view.type('针对原分支提问');
      await view.pick();
      await view.refresh({ ...sibling, revision: 8, activeTip: 1, customTitle: '手机改名' });
      expect(view.review()).toBeUndefined();
      expect(view.branch().value).toBe('1');
      expect(view.picture()?.src).toContain(data);
      await view.submit();
      expect(view.save.mock.calls[0][1]).toMatchObject({ revision: 6, activeTip: 1 });
      expect(view.save.mock.calls[1][1]).toMatchObject({ revision: 8, continueFrom: 1 });
      expect(view.stream.mock.calls[0][0].messages.at(-2)?.content).toBe('上一条答复');
    } finally {
      await view.close();
    }
  });

  it(`${where} keeps a rejected in-flight draft for review without automatically retrying it`, async () => {
    const view = await chat();
    let reject!: (e: Error) => void;
    view.save.mockImplementationOnce(
      () =>
        new Promise((_, no) => {
          reject = no;
        }),
    );
    try {
      await view.open(where);
      await view.type('尚未保存的提问');
      await view.pick();
      await act(async () => view.send().click());
      await view.until(() => !!reject);
      await view.refresh(continued);
      await act(async () => reject(new ApiError(409, 'conversation_changed', '手机已续聊')));
      await view.until(() => !!view.send() && !!view.review());
      expect(view.send().disabled).toBe(true);
      expect(view.input().value).toBe('尚未保存的提问');
      expect(view.picture()?.src).toContain(data);
      expect(view.save).toHaveBeenCalledOnce();
      expect(view.save.mock.calls[0][1].revision).toBe(1);
      expect(view.stream).not.toHaveBeenCalled();
      await act(async () => view.review()!.click());
      await view.submit();
      expect(view.save.mock.calls[1][1]).toMatchObject({ revision: 4, continueFrom: 3 });
      expect(view.stream).toHaveBeenCalledOnce();
    } finally {
      await view.close();
    }
  });

  it(`${where} distinguishes its own saved turn from another device while typing the next question`, async () => {
    const view = await chat();
    let finish!: () => void;
    view.save.mockImplementationOnce(
      (_id, data) =>
        new Promise((resolve) => {
          finish = () => {
            const session = { ...saved, revision: 2, messages: data.messages! };
            vi.mocked(api.listAiSessions).mockResolvedValue({ sessions: [session] });
            resolve({ ok: true, seq: 2, session });
          };
        }),
    );
    try {
      await view.open(where);
      await view.type('刚刚点击发送');
      await act(async () => view.send().click());
      await view.until(() => !!finish);
      await view.type('下一条追问');
      await act(async () => finish());
      await view.until(() => !!view.send() && !!view.target.textContent?.includes('刚刚点击发送'));
      expect(view.review()).toBeUndefined();
      expect(view.input().value).toBe('下一条追问');
      expect(view.send().disabled).toBe(false);
      expect(view.save).toHaveBeenCalledOnce();
      expect(view.stream).toHaveBeenCalledOnce();
    } finally {
      await view.close();
    }
  });

  it(`${where} blocks a missing conversation without substituting a recently opened thread`, async () => {
    const view = await chat();
    try {
      await view.open(where);
      await view.type('属于当前会话的文字');
      await view.refresh({ ...saved, id: 'other', title: '另一个会话' });
      expect(view.send().disabled).toBe(true);
      expect(view.input().value).toBe('属于当前会话的文字');
      await view.refresh(continued);
      expect(view.input().value).toBe('属于当前会话的文字');
      expect(view.review()).toBeDefined();
      expect(view.send().disabled).toBe(true);
      expect(view.save).not.toHaveBeenCalled();
      expect(view.stream).not.toHaveBeenCalled();
    } finally {
      await view.close();
    }
  });

  it.each(['rename', 'new turn'] as const)(
    `${where} keeps an in-progress image read through remote %s`,
    async (change) => {
      const rename = change === 'rename';
      const original: AiSession = rename
        ? {
            ...saved,
            leaves: [1, 2],
            messages: [
              ...saved.messages,
              { id: 'alternate', parent: 0, role: 'assistant', content: '上一条答复的分支' },
            ],
          }
        : saved;
      const view = await chat(original);
      const read = FileReader.prototype.readAsDataURL;
      let finish!: () => void;
      vi.spyOn(FileReader.prototype, 'readAsDataURL').mockImplementationOnce(function (
        this: FileReader,
        blob,
      ) {
        finish = () => read.call(this, blob);
      });
      try {
        await view.open(where);
        if (rename)
          await act(async () => {
            view.branch().value = '1';
            view.branch().dispatchEvent(new Event('change', { bubbles: true }));
          });
        await view.startPick();
        if (rename) {
          await view.refresh({ ...original, revision: 3, activeTip: 1, customTitle: '只改标题' });
          expect(view.branch().value).toBe('1');
          expect(view.review()).toBeUndefined();
        } else {
          await view.refresh({ ...continued, revision: 3, messages: continued.messages.slice(0, -1) });
          expect(view.review()).toBeDefined();
          await view.refresh(continued);
          expect(view.review()).toBeDefined();
        }
        await act(async () => finish());
        await view.until(() => !!view.picture());
        expect(view.save).toHaveBeenCalledTimes(rename ? 1 : 0);
        if (rename) expect(view.save.mock.calls[0][1]).toMatchObject({ revision: 1, activeTip: 1 });
        expect(view.stream).not.toHaveBeenCalled();
      } finally {
        await view.close();
      }
    },
  );

  it(`${where} holds an open edit-and-resend draft for review when the phone continues the thread`, async () => {
    const view = await chat();
    const modal = HTMLDialogElement.prototype;
    const { showModal, close } = modal;
    modal.showModal = modal.close = vi.fn();
    const edit = () => view.target.querySelector<HTMLButtonElement>('[aria-label="编辑并重发"]')!;
    const editor = () => view.target.querySelector<HTMLTextAreaElement>('dialog textarea')!;
    const resend = () =>
      [...view.target.querySelectorAll('dialog button')].find(
        (button) => button.textContent === '发送到新分支',
      ) as HTMLButtonElement;
    try {
      await view.open(where);
      await act(async () => edit().click());
      await act(async () => {
        Object.getOwnPropertyDescriptor(HTMLTextAreaElement.prototype, 'value')!.set!.call(
          editor(),
          '修改原题',
        );
        editor().dispatchEvent(new Event('input', { bubbles: true }));
      });
      await view.refresh({ ...saved, revision: 2, pinned: true });
      expect(resend().disabled).toBe(false);
      await view.refresh(continued);
      expect(editor().value).toBe('修改原题');
      expect(resend().disabled).toBe(true);
      expect(view.target.querySelector('dialog')?.textContent).toContain('核对');
      expect(view.save).not.toHaveBeenCalled();
      await act(async () =>
        view.target.querySelector<HTMLButtonElement>('[aria-label="关闭编辑并重发"]')!.click(),
      );
      expect(view.target.textContent).toContain('手机续答');
      await act(async () => edit().click());
      expect(editor().value).toBe('修改原题');
      expect(resend().disabled).toBe(false);
      await act(async () => resend().click());
      await view.until(() => !!view.stream.mock.calls.length);
      expect(view.save.mock.calls[0][1]).toMatchObject({ revision: 4, continueFrom: 3, editMessageId: 'q' });
      expect(view.save.mock.calls[0][1].messages?.at(-1)?.content).toBe('修改原题');
      expect(view.stream.mock.calls[0][0].messages).toEqual([{ role: 'user', content: '修改原题' }]);
    } finally {
      await view.close();
      modal.showModal = showModal;
      modal.close = close;
    }
  });

  it(`${where} keeps a same-book draft's chosen provider across both chat surfaces`, async () => {
    const services = config('vision');
    services.ai.providers.push({ ...services.ai.providers[0], id: 'alternate', baseUrl: 'https://other.invalid' });
    const first = { ...saved, serviceId: 'site', model: 'vision' };
    let view = await chat(first, services);
    const fresh = async (target: 'library' | 'reader') => {
      await view.open(target);
      await act(async () => {
        if (target === 'library') {
          view.target.querySelector<HTMLButtonElement>('[data-testid="ai-new-session-btn"]')!.click();
        } else {
          const menu = view.target.querySelector<HTMLSelectElement>('[aria-label="本书对话"]')!;
          menu.value = '';
          menu.dispatchEvent(new Event('change', { bubbles: true }));
        }
      });
      await view.until(() => !view.target.textContent?.includes('上一条答复') && !view.input().disabled);
      if (target === 'library') {
        const picker = view.target.querySelector<HTMLSelectElement>('[data-testid="ai-book-select"]')!;
        expect(picker.value).toBe('');
        await act(async () => {
          picker.value = book.bookKey;
          picker.dispatchEvent(new Event('change', { bubbles: true }));
        });
      }
    };
    try {
      await fresh(where);
      expect(view.picker().value).toBe('["site","vision"]');
      await view.choose('["alternate","vision"]');
      if (where === 'library') await view.pick();
      else await view.type('  只发给手选供应商\n继续  ');
      await view.close();
      vi.restoreAllMocks();
      view = await chat(first, services);
      await fresh(where === 'library' ? 'reader' : 'library');
      expect(view.picker().value).toBe('["alternate","vision"]');
      if (where === 'library') {
        expect(view.picture()).toBeTruthy();
        await view.type('核对原图');
      } else {
        expect(view.input().value).toBe('  只发给手选供应商\n继续  ');
      }
      const previous = view.input().value;
      await view.submit();
      expect(view.stream.mock.calls[0][0]).toMatchObject({
        providerId: 'alternate', model: 'vision',
        submittedDraft: { key: 'draft.["ai","","book"]', previous },
      });
    } finally {
      await view.close();
    }
  });

  it(`${where} restores only the saved provider and model, and sends to that exact destination`, async () => {
    const services = config('vision');
    services.ai.providers.push({
      id: 'alternate',
      name: '手选服务',
      model: 'default',
      models: ['other'],
      protocol: 'openai',
      modelProtocols: { other: 'responses' },
      baseUrl: 'https://other.invalid',
    });
    const view = await chat({ ...saved, serviceId: 'alternate', model: 'other' }, services);
    try {
      await view.open(where);
      expect(view.picker().value).toBe('["alternate","other"]');
      await view.type('继续');
      await view.submit();
      const request = view.stream.mock.calls[0][0];
      expect(request).toMatchObject({
        providerId: 'alternate',
        model: 'other',
        sendImage: false,
        grants: [],
        chatTarget: '["alternate","other","https://other.invalid","responses"]',
      });
      expect(request.webSearch).toBeUndefined();
      expect(request.bookAgent).toBeUndefined();
      expect(request).not.toHaveProperty("memory");
      expect(request).not.toHaveProperty('memoryEnabled');
      expect(request).not.toHaveProperty('memoryAgent');
    } finally {
      await view.close();
    }
  });

  it(`${where} requires reselecting a missing local model without losing text and image, even with one cloud option`, async () => {
    const view = await chat({ ...saved, serviceId: 'only-on-device', model: 'vision' });
    try {
      await view.open(where);
      await view.type('原稿');
      await view.pick();
      await act(async () =>
        view.input().form!.dispatchEvent(new Event('submit', { bubbles: true, cancelable: true })),
      );
      expect(view.save).not.toHaveBeenCalled();
      expect(view.stream).not.toHaveBeenCalled();
      expect(view.send().disabled).toBe(true);
      expect(view.target.textContent).toContain('请重新选择对话模型');
      expect(view.input().value).toBe('原稿');
      expect(view.picture()?.src).toContain(data);
      expect(view.picker().value).not.toBe('');
      await view.choose('["site","vision"]');
      await view.submit();
      expect(view.stream).toHaveBeenCalledOnce();
      expect(view.stream.mock.calls[0][0].providerId).toBe('site');
      expect(view.stream.mock.calls[0][0].model).toBe('vision');
      expect(view.stream.mock.calls[0][0].sendImage).toBe(true);
    } finally {
      await view.close();
    }
  });

  it(`${where} restores a legacy scene receipt and can explicitly pick the current default`, async () => {
    const services = config('provider-default');
    services.ai.providers[0].models = ['picked', 'current-scene', 'old-scene'];
    services.ai.scenes = { chat: { id: 'site', model: 'current-scene' } };
    const view = await chat(
      { ...saved, serviceId: 'site', model: 'old-scene', modelSelection: 'scene' },
      services,
    );
    try {
      await view.open(where);
      expect(view.picker().value).toBe('["site","old-scene"]');
      expect(view.visibleModel()).toBe('old-scene');
      expect([...view.picker().options].map((o) => o.textContent)).toEqual([
        'provider-default', 'picked', 'current-scene', 'old-scene',
      ]);
      await view.choose('["site","picked"]');
      expect(view.visibleModel()).toBe('picked');
      await view.choose('["site","current-scene"]');
      await view.type('手动指定');
      await view.submit();
      const request = view.stream.mock.calls[0][0];
      expect(request.providerId).toBe('site');
      expect(request.model).toBe('current-scene');
      expect(request.chatTarget).toBe('["site","current-scene","https://unused.invalid","openai"]');
    } finally {
      await view.close();
    }
  });

  it(`${where} stops before saving if a provider is redirected after opening, even with an identical model alias`, async () => {
    const services = config('vision');
    const view = await chat(
      { ...saved, serviceId: 'site', model: 'vision', modelSelection: 'explicit' },
      services,
    );
    try {
      await view.open(where);
      expect(view.picker().value).toBe('["site","vision"]');
      await view.pick();
      await view.type('待发送');
      const changed = config('vision');
      changed.ai.providers[0].baseUrl = 'https://changed.invalid';
      vi.mocked(api.getServicesConfig).mockResolvedValue(changed);
      await view.submit();
      await view.until(() => view.picker().value === 'unavailable');
      expect(view.save).not.toHaveBeenCalled();
      expect(view.stream).not.toHaveBeenCalled();
      expect(view.input().value).toBe('待发送');
      expect(view.picture()?.src).toContain(data);
      await view.choose('["site","vision"]');
      await view.submit();
      expect(view.stream.mock.calls[0][0].chatTarget).toBe(
        '["site","vision","https://changed.invalid","openai"]',
      );
    } finally {
      await view.close();
    }
  });

  it(`${where} checks a recorded endpoint before inferring an old exact scene match`, async () => {
    const services = config('vision');
    services.ai.providers[0] = { ...services.ai.providers[0], endpointTag: 'new' };
    const view = await chat({ ...saved, serviceId: 'site', model: 'vision', modelEndpoint: 'old:openai' }, services);
    try {
      await view.open(where);
      expect(view.picker().value).toBe('unavailable');
      await view.type('保留输入');
      expect(view.send().disabled).toBe(true);
      await view.choose('["site","vision"]');
      expect(view.picker().value).toBe('["site","vision"]');
      expect(view.input().value).toBe('保留输入');
      expect(view.save).not.toHaveBeenCalled();
      expect(view.stream).not.toHaveBeenCalled();
    } finally {
      await view.close();
    }
  });

  it(`${where} retains an old exact scene match after changing the default`, async () => {
    const services = config('provider-default');
    services.ai.providers[0].models = ['first', 'second'];
    services.ai.scenes = { chat: { id: 'site', model: 'first' } };
    const view = await chat({ ...saved, serviceId: 'site', model: 'first' }, services);
    try {
      await view.open(where);
      expect(view.picker().value).toBe('["site","first"]');
      const next = { ...services, ai: { ...services.ai, scenes: { chat: { id: 'site', model: 'second' } } } };
      vi.mocked(api.getServicesConfig).mockResolvedValue(next);
      await act(async () => {
        view.client.setQueryData(['servicesConfig'], next);
      });
      expect(view.visibleModel()).toBe('first');
      await view.type('继续');
      await view.submit();
      expect(view.stream.mock.calls[0][0].providerId).toBe('site');
      expect(view.stream.mock.calls[0][0].chatTarget).toContain('"first"');
    } finally {
      await view.close();
    }
  });

  it(`${where} refuses a partial historical route instead of guessing the provider by alias`, async () => {
    const view = await chat({ ...saved, model: 'vision' });
    try {
      await view.open(where);
      await view.type('请保留');
      expect(view.picker().value).toBe('unavailable');
      expect(view.send().disabled).toBe(true);
      await act(async () =>
        view.input().form!.dispatchEvent(new Event('submit', { bubbles: true, cancelable: true })),
      );
      expect(view.save).not.toHaveBeenCalled();
      expect(view.stream).not.toHaveBeenCalled();
      expect(view.input().value).toBe('请保留');
    } finally {
      await view.close();
    }
  });

  it(`${where} catches a redirect before the first post-upgrade visit and honors explicit reselection`, async () => {
    const services = config('vision');
    services.ai.providers[0] = {
      ...services.ai.providers[0],
      endpointTag: 'new',
      legacyEndpoints: { vision: 'old:openai' },
    };
    const view = await chat({ ...saved, serviceId: 'site', model: 'vision', modelSelection: 'scene' }, services);
    try {
      await view.open(where);
      expect(view.visibleModel()).toContain('服务地址或协议已变化');
      await view.choose('["site","vision"]');
      expect(view.visibleModel()).toBe('vision');
      await view.type('继续');
      await view.submit();
      expect(view.stream.mock.calls[0][0].providerId).toBe('site');
    } finally {
      await view.close();
    }
  });

  it(`${where} requires confirmation on reopen if the saved endpoint or model protocol changed`, async () => {
    for (const endpoint of ['previous:openai', 'same:responses']) {
      resetCloudState();
      const services = config('vision');
      services.ai.providers[0] = { ...services.ai.providers[0], endpointTag: 'same' };
      const view = await chat(
        {
          ...saved,
          serviceId: 'site',
          model: 'vision',
          modelSelection: 'explicit',
          modelEndpoint: endpoint,
        },
        services,
      );
      try {
        await view.open(where);
        await view.type('保留输入');
        expect(view.picker().value).toBe('unavailable');
        expect(view.visibleModel()).toContain('服务地址或协议已变化');
        expect(view.send().disabled).toBe(true);
        expect(view.save).not.toHaveBeenCalled();
        await view.choose('["site","vision"]');
        await view.submit();
        expect(view.stream.mock.calls[0][0].providerId).toBe('site');
        expect(view.stream.mock.calls[0][0].model).toBe('vision');
      } finally {
        await view.close();
      }
    }
  });

  it(`${where} can remove an unsupported first-turn attachment without losing the text`, async () => {
    const view = await chat(saved, config('gpt-4'));
    try {
      await view.open(where);
      await act(async () => {
        if (where === 'library') view.target.querySelector<HTMLButtonElement>('[data-testid="ai-new-session-btn"]')!.click();
        else {
          const picker = view.target.querySelector<HTMLSelectElement>('[aria-label="本书对话"]')!;
          picker.value = '';
          picker.dispatchEvent(new Event('change', { bubbles: true }));
        }
      });
      await view.type('首轮正文');
      await view.pick();
      await view.submit();
      const alert = view.target.querySelector('div[role="alert"]')!;
      expect(alert.closest('details')).toBeNull();
      expect(alert.textContent).toContain('当前模型无法处理图片');
      expect(alert.querySelector('a')?.getAttribute('href')).toBe('/settings?section=ai&item=models');
      expect(view.save).not.toHaveBeenCalled();
      expect(view.stream).not.toHaveBeenCalled();
      expect(view.target.querySelector('[data-chat-row]')).toBeNull();
      await act(async () => alert.querySelector('button')!.click());
      expect(view.picture()).toBeNull();
      expect(view.input().value).toBe('首轮正文');
      expect(alert.isConnected).toBe(false);
      expect(view.save).not.toHaveBeenCalled();
    } finally {
      await view.close();
    }
  });

  it(`${where} keeps a single image on a known unsupported model and sends only on explicit retry`, async () => {
    const services = config('vision');
    services.ai.providers[0].models = ['gpt-4'];
    const view = await chat(saved, services);
    try {
      await view.open(where);
      expect(view.send().disabled).toBe(true);
      await view.pick();
      await view.choose('["site","gpt-4"]');
      expect(view.visibleModel()).toBe('gpt-4');
      await view.submit();
      expect(view.save).not.toHaveBeenCalled();
      expect(view.stream).not.toHaveBeenCalled();
      expect(view.picture()?.src).toContain(data);
      expect(view.target.textContent).toContain('当前模型无法处理图片');
      await view.choose('["site","vision"]');
      expect(view.visibleModel()).toBe('vision');
      expect(view.save).not.toHaveBeenCalled();
      await view.submit();
      expect(view.save).toHaveBeenCalledOnce();
      expect(view.stream).toHaveBeenCalledOnce();
      expect(view.save.mock.calls[0][1].messages?.at(-1)).toMatchObject({
        upload: data,
        content: '已附图片',
      });
      expect(view.stream.mock.calls[0][0]).toMatchObject({ sendImage: true, revision: 1 });
      expect(view.picture()).toBeNull();
    } finally {
      await view.close();
    }
  });

  it(`${where} restores input and image if the provider refuses after the question is committed`, async () => {
    const view = await chat();
    try {
      await view.open(where);
      await view.pick();
      await view.type('是否有两块石头');
      view.stream.mockImplementationOnce(async (_, handlers) => {
        handlers.onError?.('服务不支持图片');
        throw new ApiError(400, 'image_unsupported', '服务不支持图片');
      });
      await view.submit();
      expect(view.save).toHaveBeenCalledOnce();
      expect(view.stream).toHaveBeenCalledOnce();
      expect(view.picture()?.src).toContain(data);
      expect(view.input().value).toBe('是否有两块石头');
      expect(view.target.textContent).toContain('已保留输入和附图');
      const request = view.stream.mock.calls[0][0];
      const messages = request.sessionWrite!.messages!;
      vi.mocked(api.listAiTurns).mockResolvedValue({ turns: [{
        submissionId: request.submissionId!, sessionId: saved.id, questionId: messages.at(-1)!.id,
        requestId: 'generation', status: 'failed', canStop: false, seq: 1, updatedAtMs: 1, unread: false,
        error: { code: 'image_unsupported', stage: 'model', message: '服务不支持图片' },
      }] });
      await view.refresh({ ...saved, revision: 2, messages });
      await act(async () => { await view.client.invalidateQueries({ queryKey: ['aiTurns'] }); });
      await view.until(() => !!view.target.textContent?.includes('回答失败 · 主模型 · 服务不支持图片'));
      expect(view.target.textContent?.match(/服务不支持图片/g)).toHaveLength(1);
      expect(view.target.textContent).toContain('已保留输入和附图');
    } finally {
      await view.close();
    }
  });
}

// The same stream and history contract is shared by the reader and global chat.
for (const where of ['reader', 'library'] as const) {
  it(where + ' moves provisional content into the timeline once and starts a clean final answer', async () => {
    const view = await chat();
    const intro = '先对照章节。';
    const next = '再核对一次。';
    const answer = '收到的最终正文。';
    const call: ToolReceipt = { name: 'calculator', status: 'success', expression: '8+4', result: 12 };
    const steps: ToolReceipt[] = [
      { name: 'assistant_progress', status: 'success', text: intro }, call,
      { name: 'assistant_progress', status: 'success', text: next }, call,
    ];
    let finish!: () => void;
    view.stream.mockImplementationOnce(async (request, handlers) => {
      await new Promise<void>(resolve => { finish = resolve; });
      vi.mocked(api.listAiSessions).mockResolvedValue({ sessions: [{
        ...saved, revision: 3, messages: [...request.sessionWrite!.messages!,
          { id: 'result', role: 'assistant', content: answer, toolSteps: steps }],
      }] });
      handlers.onDone?.({ revision: 3, messageId: 'result', text: answer, citations: [] });
    });
    const live = () => view.target.querySelector('[data-chat-row="streaming"]');
    const groups = () => [...view.target.querySelectorAll<HTMLDetailsElement>('details[aria-label="工具过程"]')];
    try {
      await view.open(where);
      await view.type('算一下');
      await act(async () => view.send().click());
      await view.until(() => !!view.stream.mock.calls.length);
      const handlers = view.stream.mock.calls[0][1];
      await act(async () => {
        handlers.onCitations?.([{ bookKey: 'book', bookTitle: '旧书', chapter: '暂存出处', locator: 'old', index: 1, excerpt: '旧文' }]);
        handlers.onDelta?.(intro);
      });
      expect(live()?.textContent).toContain(intro);
      expect(live()?.textContent).toContain('暂存出处');
      await act(async () => handlers.onToolSteps?.(steps.slice(0, 2), true));
      expect(live()?.textContent?.split(intro)).toHaveLength(2);
      expect(live()?.textContent).toContain('暂存出处');
      const first = groups()[0];
      expect(first.open).toBe(false);
      await act(async () => first.querySelector('summary')!.click());
      await act(async () => handlers.onDelta?.(next));
      expect(first.nextElementSibling?.textContent).toBe(next);
      await act(async () => {
        handlers.onToolSteps?.(steps, true);
        handlers.onDelta?.(answer);
        handlers.onToolSteps?.([...steps]);
      });
      expect(groups()).toHaveLength(2);
      expect(groups()[0]).toBe(first);
      expect(first.open).toBe(true);
      expect(groups()[1].open).toBe(false);
      expect(groups()[1].nextElementSibling?.textContent).toBe(answer);
      expect(live()?.textContent?.split(next)).toHaveLength(2);
      await act(async () => finish());
      await view.until(() => !!view.target.querySelector('[data-chat-row="result"]'));
      expect(groups()[0]).toBe(first);
      expect(first.open).toBe(true);
      expect(view.target.querySelector('[data-chat-row="result"] [data-chat-answer]')?.textContent).toBe(answer);
      expect(view.target.querySelectorAll('[data-assistant-progress]')).toHaveLength(2);
    } finally { finish?.(); await view.close(); }
  });

  it.each(['done', 'failed', 'stopped'] as const)(where + ' recovers a lost progress reset from the matching %s receipt', async status => {
    const view = await chat();
    const progress = '核对这本书时还需要查一条笔记。';
    const toolSteps: ToolReceipt[] = [
      { name: 'assistant_progress', status: 'success', text: progress },
      { name: 'search_notes', status: 'success', returned: 1 },
    ];
    const message = { id: 'result', role: 'assistant' as const, content: '根据笔记作出的回答。', toolSteps };
    view.stream.mockImplementationOnce(async (request, handlers) => {
      const messages = request.sessionWrite!.messages!;
      handlers.onDelta?.(progress.slice(0, 7));
      vi.mocked(api.listAiSessions).mockResolvedValue({ sessions: [
        { ...saved, revision: status === 'done' ? 3 : 2, messages: status === 'done' ? [...messages, message] : messages },
      ] });
      vi.mocked(api.listAiTurns).mockResolvedValue({ turns: [{
        submissionId: request.submissionId!, sessionId: saved.id, questionId: messages.at(-1)!.id,
        requestId: 'generation', status, canStop: false, seq: 2, updatedAtMs: 2, unread: false,
        ...(status === 'done' ? { messageId: message.id } : { toolSteps }),
      }] });
      throw new TypeError('disconnected before resetText');
    });
    try {
      await view.open(where);
      await view.type('再查一次');
      await view.submit();
      await view.until(() => !!view.target.querySelector('[data-assistant-progress]'));
      expect(view.target.textContent?.split(progress.slice(0, 7))).toHaveLength(2);
      expect(view.target.querySelector('[data-chat-row="streaming"]')).toBeNull();
      expect(view.target.textContent).not.toContain('返回已保存记录');
      expect(view.target.querySelectorAll('details[aria-label="工具过程"]')).toHaveLength(1);
      if (status === 'done') {
        expect(view.target.querySelector('[data-chat-row="result"] [data-chat-answer]')?.textContent).toBe(message.content);
      } else {
        await view.until(() => !!view.target.textContent?.includes('重新回答'));
        expect(view.target.textContent).toContain(status === 'failed' ? '回答失败' : '已停止');
      }
      expect(view.stream).toHaveBeenCalledOnce();
    } finally { await view.close(); }
  });

  it(where + ' treats a legacy done turn as interrupted when its matching reply is marked incomplete', async () => {
    const view = await chat({ ...saved, messages: [saved.messages[0], {
      ...saved.messages[1], interruption: 'interrupted', toolSteps: [
        { name: 'assistant_progress', status: 'success', text: '查询过程中断' },
        { name: 'current_time', status: 'success' },
      ],
    }] });
    vi.mocked(api.listAiTurns).mockResolvedValue({ turns: [{
      submissionId: 'old', sessionId: 'one', questionId: 'q', messageId: 'a', requestId: 'old-request',
      status: 'done', canStop: false, seq: 1, updatedAtMs: 1, unread: false,
    }] });
    try {
      await view.open(where);
      const row = () => view.target.querySelector('[data-chat-row="q"]');
      await view.until(() => !!row()?.textContent?.includes('重新回答'));
      expect(row()?.textContent).toContain('回答中断');
      expect(row()?.textContent).not.toContain('已回答');
      expect(view.target.querySelectorAll('[data-assistant-progress]')).toHaveLength(1);
      vi.spyOn(window, 'confirm').mockReturnValue(true);
      await act(async () => [...row()!.querySelectorAll('button')].find(b => b.textContent === '重新回答')!.click());
      expect(view.stream.mock.calls[0][0]).toMatchObject({ retryMessageId: 'a', sessionWrite: undefined });
    } finally { await view.close(); }
  });

  it(`${where} keeps local errors until this submission has a visible failure receipt`, async () => {
    const view = await chat();
    const error = { code: 'tool_denied', stage: 'tool', message: '该工具未获得授权。', traceId: 'trace-1' };
    const toolSteps = [{ name: 'search_book', status: 'failed' as const, code: error.code }];
    const local = () => view.target.querySelector('[role="alert"] p')?.textContent;
    const steps = () => view.target.querySelectorAll('details[aria-label="工具过程"]');
    const show = async (turn: AiTurn) => {
      vi.mocked(api.listAiTurns).mockResolvedValue({ turns: [turn] });
      await act(async () => { await view.client.invalidateQueries({ queryKey: ['aiTurns'] }); });
    };
    view.stream.mockImplementationOnce(async (request, handlers) => {
      vi.mocked(api.listAiSessions).mockResolvedValue({
        sessions: [{ ...saved, revision: 2, messages: request.sessionWrite!.messages! }],
      });
      handlers.onToolSteps?.(toolSteps);
      handlers.onError?.(error.message);
    });
    try {
      await view.open(where);
      await view.type('合成的追问');
      await view.submit();
      const request = view.stream.mock.calls[0][0];
      const messages = request.sessionWrite!.messages!;
      const turn: AiTurn = {
        submissionId: request.submissionId!, sessionId: saved.id, questionId: messages.at(-1)!.id,
        requestId: 'generation', status: 'failed', canStop: false, seq: 1, updatedAtMs: 1, unread: false,
        error, toolSteps,
      };
      await view.until(() => local() === error.message && steps().length === 1);
      await show({ ...turn, submissionId: 'earlier-attempt' });
      await view.until(() => !!view.target.textContent?.includes('排查编号 trace-1'));
      expect(local()).toBe(error.message);
      await show(turn);
      await view.until(() => !local());
      const row = view.target.querySelector(`[data-chat-row="${turn.questionId}"]`)!;
      expect(row.textContent).toContain(error.message);
      await view.until(() => !!row.textContent?.includes('重新回答'));
      expect(steps()).toHaveLength(1);
      expect(row.contains(steps()[0])).toBe(true);
      await show({ ...turn, error: { ...error, message: '另一个错误' } });
      await view.until(() => local() === error.message);
      expect(row.textContent).toContain('另一个错误');
    } finally { await view.close(); }
  });

  it(`${where} keeps the reply row on a delayed, failed or stale history refresh`, async () => {
    const view = await chat();
    let finish!: () => void;
    let pending!: AiSession;
    const retry = () => [...view.target.querySelectorAll('button')].find((b) => b.textContent === '重新发送');
    const check = () => [...view.target.querySelectorAll('button')].find((b) => b.textContent === '重新核对');
    const rows = () =>
      [...view.target.querySelectorAll('[data-chat-row]')].filter((row) =>
        row.textContent?.includes('这份回答只出现一次'),
      );
    view.save.mockImplementationOnce(async (_id, data) => {
      pending = { ...saved, revision: 2, messages: data.messages! };
      vi.mocked(api.listAiSessions).mockResolvedValue({ sessions: [pending] });
      return { ok: true, seq: 2, session: pending };
    });
    view.stream.mockImplementationOnce(async (_request, handlers) => {
      handlers.onDelta?.('这份回答只出现一次');
      await new Promise<void>((resolve) => {
        finish = resolve;
      });
      vi.mocked(api.listAiSessions).mockRejectedValue(new Error('offline'));
      handlers.onDone?.({ revision: 3, messageId: 'done', text: '这份回答只出现一次', citations: [] });
    });
    try {
      await view.open(where);
      await view.type('合成的追问');
      await act(async () => view.send().click());
      await view.until(() => !!finish && rows().length === 1);
      const live = rows()[0];
      expect(retry()).toBeUndefined();
      expect(view.target.textContent).not.toContain('正在检索书库');
      await act(async () => finish());
      await view.until(() => !!check() && !check()!.disabled);
      expect(rows()).toEqual([live]);
      expect(view.send().disabled).toBe(true);
      expect(retry()).toBeUndefined();
      vi.mocked(api.listAiSessions).mockResolvedValue({ sessions: [pending] });
      await act(async () => check()!.click());
      expect(rows()).toEqual([live]);
      expect(retry()).toBeUndefined();
      const completed: AiSession = {
        ...pending,
        revision: 3,
        messages: [...pending.messages, { role: 'assistant', id: 'done', content: '这份回答只出现一次' }],
      };
      vi.mocked(api.listAiSessions).mockResolvedValue({ sessions: [completed] });
      await act(async () => check()!.click());
      await view.until(() => rows()[0]?.getAttribute('data-chat-row') === 'done');
      expect(rows()).toHaveLength(1);
      expect(rows()[0]).toBe(live);
      expect(check()).toBeUndefined();
      expect(view.stream).toHaveBeenCalledOnce();
    } finally {
      await view.close();
    }
  });

  it(`${where} preserves unconfirmed streamed text when a fresh read finds only the question`, async () => {
    const view = await chat();
    const writeText = vi.fn().mockResolvedValue(undefined);
    vi.stubGlobal('navigator', { ...navigator, clipboard: { writeText } });
    let pending!: AiSession;
    const button = (text: string) =>
      [...view.target.querySelectorAll('button')].find((b) => b.textContent === text);
    view.save.mockImplementationOnce(async (_id, data) => {
      pending = { ...saved, revision: 2, messages: data.messages! };
      vi.mocked(api.listAiSessions).mockResolvedValue({ sessions: [pending] });
      return { ok: true, seq: 2, session: pending };
    });
    view.stream.mockImplementationOnce(async (_request, handlers) => {
      handlers.onDelta?.('还没有写回的片段');
      vi.mocked(api.listAiSessions).mockResolvedValue({
        sessions: [{ ...pending, title: '手机改名', revision: 3 }],
      });
      handlers.onError?.('会话有变动');
    });
    try {
      await view.open(where);
      await view.type('保住我的回复');
      await view.submit();
      await view.until(() => !!view.target.textContent?.includes('会话有变动'));
      expect(view.target.textContent).toContain('还没有写回的片段');
      expect(button('重新发送')).toBeUndefined();
      await view.until(() => !!button('返回已保存记录'));
      await act(async () => button('复制片段')!.click());
      expect(writeText).toHaveBeenCalledWith('还没有写回的片段');
      await act(async () => button('重新核对')!.click());
      expect(view.target.textContent).toContain('还没有写回的片段');
      expect(view.send().disabled).toBe(true);
      await act(async () => button('返回已保存记录')!.click());
      await view.until(() => !!button('重新发送'));
      expect(view.target.textContent).not.toContain('还没有写回的片段');
      expect(view.stream).toHaveBeenCalledOnce();
    } finally {
      await view.close();
    }
  });

  it(`${where} matches a lost final event only to a new answer on the same question`, async () => {
    const view = await chat();
    const button = (text: string) =>
      [...view.target.querySelectorAll('button')].find((b) => b.textContent === text);
    view.stream.mockImplementationOnce(async (_request, handlers) => {
      vi.mocked(api.listAiSessions).mockResolvedValue({
        sessions: [{ ...saved, revision: 2, pinned: true }],
      });
      // Regenerate the same words. A revision bump and the original answer
      // must not be mistaken for the new response after disconnection.
      handlers.onDelta?.('上一条答复');
      throw new Error('dropped');
    });
    try {
      await view.open(where);
      await act(async () => button('重新生成')!.click());
      await view.until(() => !!button('返回已保存记录'));
      expect(view.send().disabled).toBe(true);
      expect(view.target.querySelector('[data-chat-row="a"]')).toBeNull();
      const completed: AiSession = {
        ...saved,
        revision: 3,
        activeTip: 2,
        leaves: [1, 2],
        messages: [...saved.messages, { role: 'assistant', id: 'new', parent: 0, content: '上一条答复的新版' }],
      };
      vi.mocked(api.listAiSessions).mockResolvedValue({ sessions: [completed] });
      await act(async () => button('重新核对')!.click());
      await view.until(() => !!view.target.querySelector('[data-chat-row="new"]'));
      expect(button('返回已保存记录')).toBeUndefined();
      expect(button('重新发送')).toBeUndefined();
      expect(view.target.querySelectorAll('[data-chat-row]')).toHaveLength(2);
      expect(view.stream).toHaveBeenCalledOnce();
    } finally {
      await view.close();
    }
  });

  it(`${where} can verify a later unanswered phone question after a completed local turn`, async () => {
    const view = await chat();
    let done!: AiSession;
    const button = (text: string) =>
      [...view.target.querySelectorAll('button')].find((b) => b.textContent === text);
    view.stream.mockImplementationOnce(async (_request, handlers) => {
      done = {
        ...saved,
        revision: 3,
        messages: [...view.save.mock.calls[0][1].messages!, { id: 'done', role: 'assistant', content: '已回答' }],
      };
      vi.mocked(api.listAiSessions).mockResolvedValue({ sessions: [done] });
      handlers.onDone?.({ revision: 3, messageId: 'done', text: '已回答', citations: [] });
    });
    try {
      await view.open(where);
      await view.type('第一题');
      await view.submit();
      await view.until(() => !!view.target.querySelector('[data-chat-row="done"]'));
      await view.refresh({
        ...done,
        revision: 4,
        messages: [...done.messages, { id: 'phone', role: 'user', content: '另一端的问题' }],
      });
      await view.until(() => !!view.target.querySelector('[data-chat-row="phone"]'));
      expect(button('重新发送')).toBeUndefined();
      await view.until(() => !!button('重新回答'));
      expect(view.target.textContent).toContain('未找到已保存的回复');
      expect(view.stream).toHaveBeenCalledOnce();
    } finally {
      await view.close();
    }
  });

  it(`${where} requires confirmation after a dropped stream and offers a retry only for a saved unanswered question`, async () => {
    const view = await chat();
    let pending!: AiSession;
    const button = (text: string) =>
      [...view.target.querySelectorAll('button')].find((b) => b.textContent === text);
    view.save.mockImplementationOnce(async (_id, data) => {
      pending = { ...saved, revision: 2, messages: data.messages! };
      vi.mocked(api.listAiSessions).mockResolvedValue({ sessions: [pending] });
      return { ok: true, seq: 2, session: pending };
    });
    view.stream.mockImplementationOnce(async () => {
      vi.mocked(api.listAiSessions).mockRejectedValue(new Error('offline'));
      throw new Error('connection lost');
    });
    try {
      await view.open(where);
      await view.type('断线前的问题');
      await view.submit();
      await view.until(() => !!button('重新核对') && !button('重新核对')!.disabled);
      expect(button('重新发送')).toBeUndefined();
      vi.mocked(api.listAiSessions).mockResolvedValue({ sessions: [{ ...pending, replying: true }] });
      await act(async () => button('重新核对')!.click());
      expect(button('重新发送')).toBeUndefined();
      expect(view.stream).toHaveBeenCalledOnce();
      vi.mocked(api.listAiSessions).mockResolvedValue({ sessions: [pending] });
      await act(async () => button('重新核对')!.click());
      await view.until(() => !!button('重新发送'));
      await act(async () => button('重新发送')!.click());
      await view.until(() => view.stream.mock.calls.length === 2);
      expect(view.stream.mock.calls[1][0].retryMessageId).toBe(pending.messages.at(-1)?.id);
      expect(view.save).toHaveBeenCalledOnce();
    } finally {
      await view.close();
    }
  });

  it(`${where} checks a reopened unanswered question without issuing a second generation`, async () => {
    const openQuestion = { ...continued, messages: continued.messages.slice(0, -1) };
    const view = await chat(openQuestion);
    const button = (text: string) =>
      [...view.target.querySelectorAll('button')].find((b) => b.textContent === text);
    try {
      await view.open(where);
      expect(button('重新发送')).toBeUndefined();
      await view.until(() => !!button('重新回答'));
      await view.refresh({ ...continued, revision: 5 });
      await view.until(() => !!view.target.querySelector('[data-chat-row="phone-a"]'));
      expect(button('重新发送')).toBeUndefined();
      expect(view.stream).not.toHaveBeenCalled();
      expect(view.save).not.toHaveBeenCalled();
    } finally {
      await view.close();
    }
  });

  it(`${where} copies a non-latest branch to a separate conversation without sending the draft or invoking a model`, async () => {
    const original: AiSession = {
      ...continued,
      activeTip: 3,
      leaves: [3, 4],
      messages: [...continued.messages, { id: 'alt', role: 'assistant', content: '另一支', parent: 0 }],
    };
    const view = await chat(original);
    const copy = { ...original, id: 'copy', title: '独立副本', revision: 5 };
    const clone = vi.spyOn(api, 'cloneAiSession').mockResolvedValue({ session: copy, tip: 3 });
    try {
      await view.open(where);
      await view.type('不复制未提交的草稿');
      const cloneButton = [...view.target.querySelectorAll('button')].find(
        (b) => b.textContent === '复制对话',
      );
      await act(async () => cloneButton!.click());
      await view.until(() => view.target.textContent!.includes('独立副本') && !view.input().value);
      expect(clone).toHaveBeenCalledWith('one', 4, 3);
      expect(view.branch().value).toBe('3');
      expect(view.target.querySelector('[data-chat-scroll]')?.textContent).toContain('手机续答');
      expect(view.target.querySelector('[data-chat-scroll]')?.textContent).not.toContain('另一支');
      expect(view.stream).not.toHaveBeenCalled();
      expect(view.save).not.toHaveBeenCalled();
    } finally {
      await view.close();
    }
  });

  it(`${where} regenerates an earlier reply from its own question and navigates to its saved continuation`, async () => {
    const view = await chat(continued);
    const result: AiSession = {
      ...continued,
      revision: 5,
      activeTip: 4,
      leaves: [3, 4],
      messages: [
        ...continued.messages,
        { role: 'assistant', id: 'other', parent: 0, content: '原题的第二份答复' },
      ],
    };
    view.stream.mockImplementationOnce(async (_, handlers) => {
      vi.mocked(api.listAiSessions).mockResolvedValue({ sessions: [result] });
      handlers.onDone?.({ text: '原题的第二份答复', messageId: 'other', revision: 5, citations: [] });
    });
    try {
      await view.open(where);
      const retry = [...view.target.querySelectorAll('button')].find((b) => b.textContent === '重新生成')!;
      await act(async () => retry.click());
      await view.until(() => !!view.target.querySelector('[data-chat-row="other"]'));
      expect(view.stream.mock.calls[0][0]).toMatchObject({
        retryMessageId: 'a',
        messages: [{ role: 'user', content: '问题' }],
      });
      const back = view.target.querySelector<HTMLButtonElement>('[aria-label="上一版本"]')!;
      expect(back).toBeTruthy();
      expect(view.target.querySelector('[data-chat-scroll]')?.textContent).not.toContain('手机续答');
      await act(async () => back.click());
      await view.until(
        () => !!view.target.querySelector('[data-chat-scroll]')?.textContent?.includes('手机续答'),
      );
      expect(view.save.mock.calls[0][1]).toMatchObject({ activeTip: 3, revision: 5 });
      expect(view.stream).toHaveBeenCalledOnce();
    } finally {
      await view.close();
    }
  });
}

for (const where of ['reader', 'library'] as const) {
  it(where + ' dispatches one atomic request after closing during preflight, without a stop', async () => {
    const view = await chat();
    vi.mocked(api.streamAiChat).mockRestore();
    const stop = vi.spyOn(api, 'stopReply').mockResolvedValue({ ok: true });
    const calls: Record<string, unknown>[] = [];
    let release!: () => void;
    const pending = new Promise<void>(resolve => { release = resolve; });
    const notice = vi.fn();
    window.addEventListener('anx:notice', notice);
    let response!: ReadableStreamDefaultController<Uint8Array>;
    vi.stubGlobal('fetch', vi.fn(async (url: string, init: RequestInit) => {
      expect(url).toBe('/api/ai/chat/stream');
      const body = JSON.parse(String(init.body));
      calls.push(body);
      return new Response(new ReadableStream({ start(c) { response = c; } }));
    }));
    try {
      await view.open(where);
      await view.type('收起前的最后一个问题');
      vi.spyOn(cloudState, 'flush').mockImplementationOnce(() => pending);
      await act(async () => view.send().click());
      expect(view.target.textContent).toContain('正在发送');
      await view.close();
      expect(calls).toHaveLength(0);
      release();
      await vi.waitFor(() => expect(calls).toHaveLength(1));
      expect(calls[0]).toMatchObject({
        submissionId: expect.stringMatching(/^[a-f0-9]{32}$/), sessionId: 'one',
        sessionWrite: { revision: 1, continueFrom: 1, messages: [...saved.messages,
          expect.objectContaining({ role: 'user', content: '收起前的最后一个问题' })] },
        messages: [{ role: 'user', content: '收起前的最后一个问题' }],
      });
      expect(vi.mocked(api.upsertAiSession)).not.toHaveBeenCalled();
      expect(notice).not.toHaveBeenCalled();
      response.enqueue(new TextEncoder().encode('event: started\ndata: ' + JSON.stringify({
        requestId: 'server', submissionId: calls[0].submissionId, revision: 2,
      }) + '\n\n'));
      await vi.waitFor(() => expect(notice).toHaveBeenCalledOnce());
      expect(notice.mock.calls[0][0].detail).toMatchObject({ message: '正在后台回答', label: '查看' });
      response.enqueue(new TextEncoder().encode('event: done\ndata: {"text":"完成"}\n\n'));
      response.close();
      expect(stop).not.toHaveBeenCalled();
    } finally {
      window.removeEventListener('anx:notice', notice);
      release();
    }
  });

  it(where + ' restores a running snapshot, stops only on request, and surfaces a saved failure on the question', async () => {
    const pending = { ...continued, replying: true, messages: continued.messages.slice(0, -1) };
    const view = await chat(pending);
    const live = {
      submissionId: 'submission', requestId: 'request', status: 'running' as const, canStop: true,
      sessionId: 'one', questionId: 'phone-q', updatedAtMs: 1, seq: 4, unread: false,
      text: '另一设备已收到的片段', toolSteps: [
        { status: 'success' as const, name: 'assistant_progress', text: '正在查找补充证据。' },
        { status: 'pending' as const, name: 'search_web' },
      ],
    };
    vi.mocked(api.listAiTurns).mockResolvedValue({ turns: [live] });
    const stop = vi.spyOn(api, 'stopReply').mockResolvedValue({ ok: true });
    const read = vi.spyOn(api, 'readAiTurn').mockResolvedValue({ ok: true });
    try {
      await view.open(where);
      await view.until(() => !!view.target.textContent?.includes(live.text));
      expect(view.target.textContent).toContain('正在查网页');
      expect(view.target.querySelector('[data-assistant-progress]')?.textContent).toBe('正在查找补充证据。');
      expect(stop).not.toHaveBeenCalled();
      expect(read).not.toHaveBeenCalled();
      await act(async () => view.target.querySelector<HTMLButtonElement>('[title="停止生成"]')!.click());
      expect(stop).toHaveBeenCalledWith('request');
      const failure = { ...live, status: 'failed' as const, text: '', seq: 5, canStop: false, unread: true,
        error: { stage: 'search', code: 'search_429', message: '搜索服务暂时限流', traceId: 'trace-1' },
        toolSteps: [live.toolSteps[0], { status: 'failed' as const, name: 'search_web', code: 'search_429', message: '暂时限流' }],
        canRetryReadOnly: true };
      vi.mocked(api.listAiTurns).mockResolvedValue({ turns: [failure] });
      await view.refresh({ ...pending, replying: false });
      await act(async () => { await view.client.invalidateQueries({ queryKey: ['aiTurns'] }); });
      const question = () => view.target.querySelector('[data-chat-row="phone-q"]');
      await view.until(() => !!question()?.textContent?.includes('重新搜索'));
      expect(question()?.textContent).toContain('排查编号 trace-1');
      expect(question()?.querySelector('[data-assistant-progress]')?.textContent).toBe('正在查找补充证据。');
      expect(view.target.querySelectorAll('[data-assistant-progress]')).toHaveLength(1);
      expect(question()?.textContent).toContain('重新回答');
      expect(read).toHaveBeenCalledWith('submission', 5);
      expect(view.stream).not.toHaveBeenCalled();
      vi.spyOn(window, 'confirm').mockReturnValue(true);
      await act(async () => [...question()!.querySelectorAll('button')].find(b => b.textContent === '重新搜索')!.click());
      expect(view.stream).toHaveBeenCalledOnce();
      expect(view.stream.mock.calls[0][0]).toMatchObject({
        retryReadOnlyOf: 'submission', retryMessageId: 'phone-q', sessionWrite: undefined,
      });
      expect(view.save).not.toHaveBeenCalled();
    } finally { await view.close(); }
  });

  it(where + ' opens the unread answer branch when the active branch shares the same question', async () => {
    const view = await chat({ ...continued, leaves: [3, 4], activeTip: 4, messages: [
      ...continued.messages, { role: 'assistant', id: 'alternate', content: '另一份回答', parent: 2 },
    ] });
    const target: AiTurn = {
      submissionId: 'original-branch', requestId: 'received', status: 'done', canStop: false,
      sessionId: 'one', questionId: 'phone-q', messageId: 'phone-a', updatedAtMs: 1, seq: 5, unread: true,
    };
    vi.mocked(api.listAiTurns).mockResolvedValue({ turns: [target] });
    const read = vi.spyOn(api, 'readAiTurn').mockResolvedValue({ ok: true });
    try {
      await view.open(where, undefined, target);
      await view.until(() => !!view.target.querySelector('[data-chat-row="phone-a"]'));
      expect(view.target.querySelector('[data-chat-row="alternate"]')).toBeNull();
      // The row may render from the session cache before the independent
      // unread-turn query finishes. Only the refreshed branch can be marked.
      await view.until(() => read.mock.calls.length > 0);
      expect(read).toHaveBeenCalledWith('original-branch', 5);
      expect(read).toHaveBeenCalledTimes(1);
      expect(view.save).not.toHaveBeenCalled();
      expect(view.stream).not.toHaveBeenCalled();
    } finally { await view.close(); }
  });

  const sibling: AiSession = { ...continued, leaves: [3, 4], activeTip: 4, messages: [
    ...continued.messages, { role: 'assistant', id: 'alternate', content: '另一份回答', parent: 2 },
  ] };
  const failedRetry: AiTurn = {
    submissionId: 'failed-retry', requestId: 'retry', status: 'failed', canStop: false,
    sessionId: 'one', questionId: 'phone-q', retryMessageId: 'phone-a', updatedAtMs: 2, seq: 5, unread: true,
    error: { code: 'agent_401', stage: 'agent', message: '重答失败' }, canRetryReadOnly: true,
    toolSteps: [{ status: 'failed', name: 'search_book', code: 'agent_401' }],
  };
  const oldBook = { bookKey: 'earlier', title: '旧问题的书', fileSha256: 'earlier-edition' };
  const originalSearch: AiTurn = {
    ...failedRetry, questionId: 'q', retryMessageId: 'a', unread: false,
    retryToolNames: ['search_book'], retryScope: { library: false, otherBooks: [oldBook] },
  };
  function finishResend(view: Awaited<ReturnType<typeof chat>>, original = saved, loseFinal: boolean | 'offline' = false) {
    view.stream.mockImplementationOnce(async (request, handlers) => {
      const edit = request.sessionWrite?.editMessageId;
      const selected = request.sessionWrite?.messages?.at(-1);
      const messages = edit && selected ? [...original.messages, { ...selected, parent: -1 }] : original.messages;
      const result: AiSession = {
        ...original, revision: edit ? 3 : 2, activeTip: messages.length, leaves: [1, messages.length],
        messages: [...messages, {
          role: 'assistant', id: 'resent', parent: edit ? 2 : 0, content: '重查后的答复',
        }],
      };
      vi.mocked(api.listAiSessions).mockResolvedValue({ sessions: [result] });
      vi.mocked(api.listAiTurns).mockResolvedValue({ turns: [{
        submissionId: request.submissionId!, status: 'done', sessionId: saved.id, questionId: edit ? selected!.id : 'q',
        messageId: 'resent', requestId: 'resend', updatedAtMs: 8, seq: 2, canStop: false, unread: false,
      }] });
      if (loseFinal === 'offline') reportConnectionLoss();
      if (loseFinal) throw new TypeError('connection closed after saving the answer');
      handlers.onDone?.({ text: '重查后的答复', messageId: 'resent', revision: result.revision, citations: [] });
    });
  }
  async function waitForResend(view: Awaited<ReturnType<typeof chat>>) {
    await view.until(() => !!view.target.querySelector('[data-chat-row="resent"]') && !!view.send());
    await act(async () => {
      await view.client.invalidateQueries({ queryKey: ['aiSessions'] });
      await new Promise(resolve => setTimeout(resolve, 20));
    });
  }

  it.each(['unrelated', 'still running', 'revoked'])(where +
    ' checks the exact retry receipt and current permission before reconnect recovery, %s', async mode => {
    await authenticate();
    const view = await chat({ ...saved, activeTip: 1 }, config('vision'), { ...book, format: 'pdf' });
    cloudState.setItem(libraryStorageKey('tool-defaults-v1'), JSON.stringify({
      search_book: true, chapter_content_by_href: true,
    }));
    vi.mocked(api.listAiTurns).mockResolvedValue({ turns: [originalSearch] });
    vi.spyOn(window, 'confirm').mockReturnValue(true);
    try {
      await view.open(where);
      await view.type('留在原来的问题和版本');
      await view.attachOriginal();
      finishResend(view, saved, 'offline');
      const retry = () => [...view.target.querySelectorAll('button')].find(button => button.textContent === '重查失败项');
      await view.until(() => !!retry());
      await act(async () => retry()!.click());
      expect(cloudAvailable()).toBe(false);
      const state = await view.pause();
      const { turns: [receipt] } = await api.listAiTurns({ sessionId: 'one' });
      const { sessions: [completed] } = await api.listAiSessions({});
      if (mode === 'revoked') state['tool-defaults-v1'] = JSON.stringify({ search_book: true });
      if (mode === 'unrelated') vi.mocked(api.listAiTurns).mockResolvedValue({
        turns: [{ ...receipt, submissionId: 'another-device-request' }],
      });
      if (mode === 'still running') {
        vi.mocked(api.listAiTurns).mockResolvedValue({ turns: [{
          ...receipt, status: 'running', messageId: undefined, retryMessageId: 'a', text: '重查还在继续',
        }] });
        vi.mocked(api.listAiSessions).mockResolvedValue({ sessions: [{ ...saved, activeTip: 1, replying: true }] });
      }
      await authenticate(state);
      await view.open(where, undefined, undefined, mode === 'still running' ? '重查还在继续' : '重查后的答复');
      expect(view.target.querySelector('[data-pdf-original]')).toBeNull();
      if (mode === 'still running') {
        vi.mocked(api.listAiTurns).mockResolvedValue({ turns: [receipt] });
        vi.mocked(api.listAiSessions).mockResolvedValue({ sessions: [completed] });
        await act(async () => { await view.client.invalidateQueries({ queryKey: ['aiTurns'] }); });
        await waitForResend(view);
        expect(view.target.querySelector('[data-pdf-original]')?.textContent).toContain('第 2 页');
        expect(view.review()).toBeUndefined();
      }
      expect(view.input().value).toBe('留在原来的问题和版本');
      expect(view.stream).toHaveBeenCalledOnce();
    } finally { await view.close(); }
  });

  it.each([false, true, 'offline'] as const)(where + ' keeps the selected PDF page through a completed web-only retry and a fresh history read, dropped done=%s', async loseFinal => {
    if (loseFinal === 'offline') await authenticate();
    const toolSteps: ToolReceipt[] = [
      { status: 'failed', name: 'search_web', code: 'search_429' },
      { status: 'success', name: 'calculator', expression: '6*7', result: 42 },
    ];
    const original = {
      ...saved, scope: where === 'reader' ? 'current_chapter' : 'whole_book', activeTip: 1,
      messages: [saved.messages[0], { ...saved.messages[1], toolSteps }],
    };
    const services = { ...config('vision'), search: { baseUrl: 'https://search.invalid' } };
    const view = await chat(original, services, { ...book, format: 'pdf' });
    cloudState.setItem(libraryStorageKey('tool-defaults-v1'), JSON.stringify({
      search_web: true, calculator: true, chapter_content_by_href: true,
    }));
    vi.mocked(api.listAiTurns).mockResolvedValue({ turns: [{
      ...originalSearch, status: 'done', messageId: 'a', retryMessageId: undefined, error: undefined,
      retryScope: undefined, retryToolNames: ['search_web'], toolSteps: [toolSteps[0]],
    }] });
    vi.spyOn(window, 'confirm').mockReturnValue(true);
    const button = (text: string) => [...view.target.querySelectorAll('button')].find(b => b.textContent === text);
    const page = () => view.target.querySelector('[data-pdf-original]');
    try {
      await view.open(where);
      await view.type('保留给下一问的文字');
      await view.attachOriginal();
      finishResend(view, original, loseFinal);
      await view.until(() => !!button('重新搜索'));
      await act(async () => button('重新搜索')!.click());
      if (loseFinal === 'offline') {
        expect(cloudAvailable()).toBe(false);
        const state = await view.pause();
        await authenticate(state);
        await view.open(where, undefined, undefined, '重查后的答复');
      }
      await waitForResend(view);
      expect(view.stream).toHaveBeenCalledOnce();
      const retry = view.stream.mock.calls[0][0];
      expect(retry).toMatchObject({
        retryReadOnlyOf: originalSearch.submissionId, retryMessageId: 'a', webSearch: services.search.baseUrl,
        messages: [{ role: 'user', content: '问题' }], sendImage: false, searchBook: false, searchNotes: false,
      });
      expect(retry.pdfImagePage).toBeUndefined();
      expect(retry.submittedDraft).toBeUndefined();
      expect(view.branch()?.value).toBe('2');
      expect(view.input().value).toBe('保留给下一问的文字');
      expect(page()?.textContent).toContain('第 2 页');
      expect(view.review()).toBeUndefined();
      await view.submit();
      expect(view.stream.mock.calls[1][0].pdfImagePage).toBe(2);
      expect(page()).toBeNull();
    } finally { await view.close(); }
  });
  it.each([
    ['重查失败项', 'online'], ['重新回答', 'online'], ['编辑并重发', 'online'],
    ['重查失败项', 'offline'], ['重新回答', 'offline'], ['编辑并重发', 'offline'],
  ])(where + ' keeps the next draft, books and PDF separate from %s while %s', async (label, mode) => {
    if (mode === 'offline') await authenticate();
    const pdf = { ...book, format: 'pdf' };
    const view = await chat(saved, config('vision'), pdf);
    const newBook = { ...book, bookKey: 'next', title: '下一问的书', fileSha256: 'next-edition' };
    vi.mocked(api.listBooks).mockResolvedValue({ latestSeq: 1, books: [pdf, newBook] });
    vi.mocked(api.listAiTurns).mockResolvedValue({ turns: [originalSearch] });
    cloudState.setItem(libraryStorageKey('tool-defaults-v1'), JSON.stringify({
      search_book: true, search_notes: true, chapter_content_by_href: true,
    }));
    const modal = HTMLDialogElement.prototype;
    const { showModal, close } = modal;
    modal.showModal = modal.close = vi.fn();
    const confirm = vi.spyOn(window, 'confirm').mockReturnValue(true);
    const button = (text: string) => [...view.target.querySelectorAll('button')].find(b => b.textContent === text);
    const click = async (text: string) => {
      await view.until(() => !!button(text) && !button(text)?.disabled);
      await act(async () => button(text)!.click());
    };
    try {
      await view.open(where);
      await view.type('下一条未发的新问题');
      await click('选书');
      const box = () => view.target.querySelector<HTMLInputElement>('dialog[aria-label="选书"] input[type="checkbox"]');
      await view.until(() => !!box());
      await act(async () => box()!.click());
      await click('确认 · 1');
      await view.attachOriginal();
      const retained = () => {
        expect(view.target.querySelector('[aria-label="移除《下一问的书》"]')).not.toBeNull();
        expect(view.target.querySelector('[data-pdf-original]')?.textContent).toContain('第 2 页');
        expect(view.input().value).toBe('下一条未发的新问题');
      };
      retained();
      const targeted = label === '重查失败项';
      finishResend(view, saved, mode === 'offline' ? 'offline' : false);
      if (mode === 'offline') {
        // The entire response can go missing, even the acceptance packet.
        vi.mocked(api.streamAiChat).mockImplementationOnce(async (request, handlers) => {
          handlers.onDispatch?.();
          return view.stream(request, handlers);
        });
      }
      if (targeted) {
        confirm.mockReturnValueOnce(false);
        await click(label);
        expect(view.stream).not.toHaveBeenCalled();
        retained();
        confirm.mockClear();
      }
      await click(label);
      if (label === '编辑并重发') await click('发送到新分支');
      expect(view.stream).toHaveBeenCalledOnce();
      const request = view.stream.mock.calls[0][0];
      expect(request.pdfImagePage).toBeUndefined();
      expect(request.submittedDraft).toBeUndefined();
      expect(request.messages.at(-1)?.content).toBe('问题');
      expect(request.retryReadOnlyOf).toBe(targeted ? originalSearch.submissionId : undefined);
      if (targeted) {
        expect(confirm).toHaveBeenCalledOnce();
        expect(confirm.mock.calls[0][0]).toContain('原查询重查《合成书》、《旧问题的书》');
        expect(confirm.mock.calls[0][0]).not.toContain('下一问的书');
        expect(request).toMatchObject({
          scope: 'whole_book', searchBook: true, searchNotes: false,
          otherBooks: [{ bookKey: oldBook.bookKey, fileSha256: oldBook.fileSha256 }],
        });
        expect(request.otherBooks?.[0]).not.toHaveProperty('title');
      } else {
        expect(request.otherBooks).toBeUndefined();
      }
      if (mode === 'offline') {
        expect(cloudAvailable()).toBe(false);
        await authenticate(await view.pause());
        await view.open(where, undefined, undefined, '重查后的答复');
      }
      await waitForResend(view);
      retained();
      expect(view.review()).toBeUndefined();
      await view.submit();
      expect(view.stream.mock.calls[1][0]).toMatchObject({
        pdfImagePage: 2, otherBooks: [{ bookKey: 'next', fileSha256: 'next-edition' }],
      });
      expect(view.target.querySelector('[data-pdf-original]')).toBeNull();
      expect(view.target.querySelector('[aria-label="移除《下一问的书》"]')).toBeNull();
    } finally {
      await view.close();
      Object.assign(modal, { showModal, close });
    }
  });

  it.each([
    ['重新搜索', 'online'], ['重新生成', 'online'], ['重新搜索', 'offline'], ['重新生成', 'offline'],
  ])(where + ' carries only the active draft’s image, quote and references after a completed %s while %s', async (label, mode) => {
    if (mode === 'offline') await authenticate();
    const services = { ...config('vision'), search: { baseUrl: 'https://search.invalid' } };
    const view = await chat(saved, services);
    cloudState.setItem(libraryStorageKey('tool-defaults-v1'), JSON.stringify({ search_web: true }));
    vi.mocked(api.listAiTurns).mockResolvedValue({ turns: [{
      ...originalSearch, retryScope: undefined, retryToolNames: ['search_web'],
      toolSteps: [{ status: 'failed', name: 'search_web' }, { status: 'success', name: 'calculator', result: 42 }],
    }] });
    vi.spyOn(window, 'confirm').mockReturnValue(true);
    const button = (text: string) => [...view.target.querySelectorAll('button')].find(b => b.textContent === text);
    try {
      await view.open('reader', '新草稿的选文');
      if (where === 'library') await view.open(where);
      await view.type('另一条问题');
      await view.pick();
      await act(async () => {
        const range = document.createRange();
        const answer = view.target.querySelector('[data-chat-answer]')!;
        range.selectNodeContents(document.createTreeWalker(answer, NodeFilter.SHOW_TEXT).nextNode()!);
        document.getSelection()!.removeAllRanges();
        document.getSelection()!.addRange(range);
        document.dispatchEvent(new Event('selectionchange'));
      });
      await act(async () => button('引用选中文字')!.click());
      const retained = () => {
        expect(view.input().value).toBe('另一条问题');
        expect(view.picture()?.src).toContain(data);
        expect(view.target.querySelector('[aria-label="移除引用"]')).not.toBeNull();
        expect(view.target.textContent).toContain('新草稿的选文');
      };
      retained();
      finishResend(view, saved, mode === 'offline' ? 'offline' : false);
      await view.until(() => !!button(label));
      await act(async () => button(label)!.click());
      if (mode === 'offline') {
        const state = await view.pause();
        expect(JSON.stringify(state)).not.toContain(data);
        expect(JSON.stringify(state)).not.toContain('新草稿的选文');
        await authenticate(state);
        await view.open(where, undefined, undefined, '重查后的答复');
      }
      await waitForResend(view);
      const request = view.stream.mock.calls[0][0];
      expect(request.sendImage).toBe(false);
      expect(request.selectedText).toBeUndefined();
      expect(request.messages).toEqual([{ role: 'user', content: '问题' }]);
      retained();
      await view.submit();
      expect(view.stream.mock.calls[1][0]).toMatchObject({ sendImage: true, selectedText: '新草稿的选文' });
      expect(view.stream.mock.calls[1][0].messages.at(-1)?.content).toContain('上一条答复');
      expect(view.picture()).toBeNull();
      expect(view.target.querySelector('[aria-label="移除引用"]')).toBeNull();
    } finally { await view.close(); }
  });

  it(where + ' keeps the original failed query after a blocked retry on this answer only', async () => {
    const view = await chat();
    const blocked: AiTurn = {
      ...originalSearch, submissionId: 'blocked', updatedAtMs: 3, canRetryReadOnly: false,
      retryScope: undefined, retryToolNames: undefined, toolSteps: undefined,
      error: { code: 'permission_changed', stage: 'settings', message: '授权已变动。' },
    };
    vi.mocked(api.listAiTurns).mockResolvedValue({ turns: [
      blocked, { ...originalSearch, submissionId: 'other', retryMessageId: 'other-answer' },
      { ...originalSearch, retryScope: { library: true, otherBooks: [] } },
    ] });
    cloudState.setItem(libraryStorageKey('tool-defaults-v1'), JSON.stringify({ search_book: true }));
    const confirm = vi.spyOn(window, 'confirm').mockReturnValue(true);
    try {
      await view.open(where);
      const answer = () => view.target.querySelector('[data-chat-row="a"]');
      await view.until(() => !!answer()?.textContent?.includes('授权已变动。'));
      const retry = [...answer()!.querySelectorAll('button')].find(b => b.textContent === '重查失败项');
      expect(retry).toBeDefined();
      await act(async () => retry!.click());
      expect(confirm.mock.calls[0][0]).toContain('原查询重查整个书库');
      expect(view.stream).toHaveBeenCalledOnce();
      expect(view.stream.mock.calls[0][0]).toMatchObject({
        retryReadOnlyOf: originalSearch.submissionId, retryMessageId: 'a',
        scope: 'library', searchBook: true, searchNotes: false,
      });
    } finally { await view.close(); }
  });

  it(where + ' restores a failed library query without broadening the next question', async () => {
    const view = await chat();
    vi.mocked(api.listAiTurns).mockResolvedValue({ turns: [{
      ...originalSearch, retryScope: { library: true, otherBooks: [] },
    }] });
    cloudState.setItem(libraryStorageKey('tool-defaults-v1'), JSON.stringify({ search_book: true }));
    const confirm = vi.spyOn(window, 'confirm').mockReturnValue(true);
    try {
      await view.open(where);
      const retry = () => [...view.target.querySelectorAll('button')].find(b => b.textContent === '重查失败项');
      await view.until(() => !!retry());
      await act(async () => retry()!.click());
      expect(confirm.mock.calls[0][0]).toContain('原查询重查整个书库');
      expect(view.stream.mock.calls[0][0]).toMatchObject({ scope: 'library', searchBook: true });
      expect(view.stream.mock.calls[0][0].otherBooks).toBeUndefined();
      expect(view.save).not.toHaveBeenCalled();
      await view.type('只查本书');
      await view.until(() => !view.send()?.disabled);
      await view.submit();
      expect(view.stream.mock.calls.at(-1)?.[0].scope).toBe('whole_book');
    } finally { await view.close(); }
  });

  it(where + ' allows only the saved search when the other screen used a different scope', async () => {
    const view = await chat({ ...saved, scope: where === 'reader' ? 'library' : 'current_chapter' });
    const library = where === 'reader';
    const retryScope = library ? { library, otherBooks: [] } : originalSearch.retryScope;
    vi.mocked(api.listAiTurns).mockResolvedValue({ turns: [{ ...originalSearch, retryScope }] });
    cloudState.setItem(libraryStorageKey('tool-defaults-v1'), JSON.stringify({ search_book: true }));
    vi.spyOn(window, 'confirm').mockReturnValue(true);
    try {
      await view.open(where);
      const retry = () => [...view.target.querySelectorAll('button')].find(b => b.textContent === '重查失败项');
      await view.until(() => !!retry());
      await view.type('另一条尚未发送的消息');
      expect(view.send().disabled).toBe(true);
      expect(view.target.textContent).not.toContain('重新回答');
      await act(async () => retry()!.click());
      expect(view.stream.mock.calls[0][0]).toMatchObject({
        scope: library ? 'library' : 'whole_book', searchBook: true, retryReadOnlyOf: originalSearch.submissionId,
      });
      expect(view.input().value).toBe('另一条尚未发送的消息');
      expect(view.send().disabled).toBe(true);
    } finally { await view.close(); }
  });

  it(where + ' blocks a saved search after the tool is turned off', async () => {
    const view = await chat();
    vi.mocked(api.listAiTurns).mockResolvedValue({ turns: [originalSearch] });
    cloudState.setItem(libraryStorageKey('tool-defaults-v1'), JSON.stringify({ search_book: false }));
    vi.spyOn(window, 'confirm').mockReturnValue(true);
    try {
      await view.open(where);
      const retry = () => [...view.target.querySelectorAll('button')].find(b => b.textContent === '重查失败项');
      await view.until(() => !!retry());
      await act(async () => retry()!.click());
      expect(view.target.textContent).toContain('原查询所需的工具已关闭');
      expect(view.stream).not.toHaveBeenCalled();
    } finally { await view.close(); }
  });

  it.each(['unknown', 'unavailable'] as const)(where + ' explains a missing original scope on an answered turn (%s)', async issue => {
    const view = await chat();
    vi.mocked(api.listAiTurns).mockResolvedValue({ turns: [{
      ...originalSearch, status: 'done', messageId: 'a', error: undefined,
      canRetryReadOnly: false, retryScope: undefined, retryScopeIssue: issue,
    }] });
    try {
      await view.open(where);
      const reason = issue === 'unknown' ? '无法核对原查询的书籍范围' : '已删除、换版或缺少原件';
      await view.until(() => !!view.target.textContent?.includes(reason));
      expect(view.target.textContent).not.toContain('重查失败项');
      expect(view.target.textContent).toContain('重新生成');
      expect(view.stream).not.toHaveBeenCalled();
    } finally { await view.close(); }
  });

  it(where + ' never presents, stops or marks read the retry of another answer branch', async () => {
    const view = await chat(sibling);
    const read = vi.spyOn(api, 'readAiTurn').mockResolvedValue({ ok: true });
    vi.mocked(api.listAiTurns).mockResolvedValue({ turns: [failedRetry] });
    try {
      await view.open(where);
      expect(view.target.querySelector('[data-chat-row="alternate"]')).not.toBeNull();
      expect(view.target.textContent).not.toContain('重答失败');
      expect(view.target.textContent).not.toContain('重查失败项');
      expect(read).not.toHaveBeenCalled();
      vi.mocked(api.listAiTurns).mockResolvedValue({ turns: [{ ...failedRetry, status: 'running',
        unread: false, canStop: true, text: '另一分支进行中的重试' }] });
      await act(async () => { await view.client.invalidateQueries({ queryKey: ['aiTurns'] }); });
      await view.type('另一分支不能并发提交');
      await view.until(() => !!view.send()?.disabled);
      expect(view.target.textContent).not.toContain('另一分支进行中的重试');
      expect(view.target.querySelector('[data-chat-row="alternate"]')).not.toBeNull();
      expect(view.target.querySelector('[title="停止生成"]')).toBeNull();
      expect(read).not.toHaveBeenCalled();
    } finally { await view.close(); }
  });

  it.each(['重新回答', '重查失败项'])(where + ' retries directly from the original answer after a revision-neutral failure with %s', async label => {
    const view = await chat(sibling);
    vi.mocked(api.listAiTurns).mockResolvedValue({ turns: [failedRetry, {
      ...failedRetry, submissionId: 'sibling', messageId: 'alternate', status: 'done',
      updatedAtMs: 3, error: undefined, canRetryReadOnly: false,
    }] });
    const read = vi.spyOn(api, 'readAiTurn').mockResolvedValue({ ok: true });
    try {
      await view.open(where, undefined, failedRetry);
      const answer = () => view.target.querySelector('[data-chat-row="phone-a"]');
      const action = () => [...answer()?.querySelectorAll('button') ?? []].find(b => b.textContent === label);
      await view.until(() => !!action());
      expect(view.target.querySelector('[data-chat-row="alternate"]')).toBeNull();
      expect(view.target.querySelector('[data-chat-row="phone-q"]')?.textContent).not.toContain('重答失败');
      expect(answer()?.textContent).toContain('重答失败');
      expect(answer()?.querySelector('[data-chat-answer]')?.textContent).toBe('手机续答');
      expect(read).toHaveBeenCalledWith('failed-retry', 5);
      expect(read).toHaveBeenCalledTimes(1);
      expect(view.save).not.toHaveBeenCalled();
      vi.spyOn(window, 'confirm').mockReturnValue(true);
      await act(async () => action()!.click());
      expect(view.stream).toHaveBeenCalledOnce();
      const payload = view.stream.mock.calls[0][0];
      expect(payload.retryMessageId).toBe('phone-a');
      expect(payload.retryReadOnlyOf).toBe(label === '重查失败项' ? 'failed-retry' : undefined);
      expect(payload.messages.at(-1)).toMatchObject({ role: 'user', content: '手机问题' });
      expect(payload.sessionWrite).toBeUndefined();
      expect(view.save).not.toHaveBeenCalled();
    } finally { await view.close(); }
  });

  it(where + ' refetches an apparently fresh question-only cache and never auto-retries a legacy question', async () => {
    const pending = { ...continued, messages: continued.messages.slice(0, -1) };
    const view = await chat(pending);
    try {
      view.client.setQueryData(where === 'reader' ? ['aiSessions', 'book', 'book'] : ['aiSessions'], { sessions: [pending] });
      await view.open(where);
      await view.until(() => !!view.target.textContent?.includes('未找到已保存的回复'));
      expect(api.listAiSessions).toHaveBeenCalled();
      expect(view.target.textContent).toContain('重新回答');
      expect(view.stream).not.toHaveBeenCalled();
      await view.refresh({ ...continued, revision: 5 });
      expect(view.target.textContent).toContain('手机续答');
      expect(view.target.textContent).not.toContain('未找到已保存的回复');
      expect(view.stream).not.toHaveBeenCalled();
    } finally { await view.close(); }
  });
}

it('reader follows the completion of a recovered branch without prompting to change branches', async () => {
  const view = await chat({ ...continued, messages: continued.messages.slice(0, -1), replying: true, activeTip: 2 });
  try {
    await view.open('reader');
    await view.refresh({ ...continued, revision: 5, activeTip: 3, replying: false });
    expect(view.target.textContent).toContain('手机续答');
    expect(view.review()).toBeUndefined();
    expect(view.stream).not.toHaveBeenCalled();
  } finally { await view.close(); }
});

it.each(['library', 'reader'] as const)('%s keeps a fast first-turn memory receipt through session refresh only', async (where) => {
  const view = await chat();
  const start = () => act(async () => {
    if (where === 'library') view.target.querySelector<HTMLButtonElement>('[data-testid="ai-new-session-btn"]')!.click();
    else {
      const picker = view.target.querySelector<HTMLSelectElement>('[aria-label="本书对话"]')!;
      picker.value = '';
      picker.dispatchEvent(new Event('change', { bubbles: true }));
    }
  });
  const result = '已保存 1 条个人记忆。';
  try {
    await view.open(where);
    await start();
    let created!: AiSession;
    view.stream.mockImplementationOnce(async (payload, handlers) => {
      // The entire response can land before React commits the new session URL.
      const answer = { id: 'fast', role: 'assistant' as const, content: '已回答首轮', memoryCount: 2 };
      created = {
        ...saved, ...payload.sessionWrite, id: payload.sessionId!, revision: 3,
        messages: [...payload.sessionWrite!.messages!, answer],
      };
      vi.mocked(api.listAiSessions).mockResolvedValue({ sessions: [saved, created] });
      handlers.onMemory?.(1);
      handlers.onDone?.({ text: answer.content, messageId: answer.id, memoryCount: 2, revision: 3, citations: [] });
    });
    await view.type('我喜欢简短的例子。');
    await view.submit();
    await view.until(() => !!view.target.textContent?.includes('已回答首轮'));
    await view.refresh(saved, created);
    expect(view.target.textContent).toContain('已附带 2 条记忆');
    expect(view.target.textContent).toContain(result);
    await start();
    expect(view.target.textContent).not.toContain(result);
  } finally {
    await view.close();
  }
});
