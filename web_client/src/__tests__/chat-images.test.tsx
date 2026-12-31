import { act } from 'react';
import { createRoot } from 'react-dom/client';
import { MemoryRouter } from 'react-router-dom';
import { QueryClient, QueryClientProvider } from '@tanstack/react-query';
import { afterEach, expect, it, vi } from 'vitest';
import { api, ApiError, libraryStorageKey } from '../api/client';
import { confirmPdfOriginal } from '../api/pdfOriginal';
import { forgetChatParts } from '../api/chatDraftParts';
import { cloudState, resetCloudState } from '../api/cloudState';
import { rememberChat } from '../api/sessionChoice';
import type { AiSession, CloudBook, CloudServicesConfig } from '../api/types';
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

afterEach(() => {
  forgetChatParts();
  resetCloudState();
  document.body.replaceChildren();
  vi.unstubAllGlobals();
  vi.restoreAllMocks();
  Reflect.deleteProperty(Element.prototype, 'scrollIntoView');
});

async function chat(session: AiSession = saved, services = config('vision'), source = book) {
  vi.stubGlobal('IS_REACT_ACT_ENVIRONMENT', true);
  Object.defineProperty(Element.prototype, 'scrollIntoView', { value: vi.fn(), configurable: true });
  rememberChat(book.bookKey, saved.id);
  vi.spyOn(api, 'listAiSessions').mockResolvedValue({ sessions: [session] });
  vi.spyOn(api, 'listBooks').mockResolvedValue({ latestSeq: 1, books: [source] });
  vi.spyOn(api, 'getServicesConfig').mockResolvedValue(services);
  vi.spyOn(api, 'listReadingData').mockResolvedValue({ kind: 'roles', items: [] });
  const save = vi.spyOn(api, 'upsertAiSession').mockImplementation(async (_id, data) => {
    const revision = (data.revision ?? 0) + 1;
    return { ok: true, seq: revision, session: { ...session, ...data, revision } };
  });
  const stream = vi.spyOn(api, 'streamAiChat').mockResolvedValue(undefined);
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
  async function open(where: 'library' | 'reader', quote?: string) {
    await act(async () =>
      root.render(
        <QueryClientProvider client={client}>
          <MemoryRouter initialEntries={['/ai?session=one']}>
            {where === 'library' ? (
              <AiPage />
            ) : (
              <InBookAiPanel
                bookKey={book.bookKey}
                bookTitle={book.title}
                fileSha256={book.fileSha256}
                chapterTitle="第一章"
                format={source.format}
                capturePage={source.format === 'pdf' ? vi.fn() : undefined}
                currentCfi={source.format === 'pdf' ? 'epubcfi(/6/4)' : 'cfi'}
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
    await until(() => !!target.textContent?.includes('上一条答复') && !input().disabled);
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
    close: async () => {
      await act(async () => root.unmount());
      client.clear();
    },
  };
}

it('does not request PDF pixels for other materials, quotes, refusals or ambiguous requests', () => {
  const prompt = vi.spyOn(window, 'confirm').mockReturnValue(true);
  const base = {
    model: { label: 'vision', request: { chatTarget: 'route' } },
    config: config('vision'), book: { ...book, format: 'pdf' },
    currentCfi: 'epubcfi(/6/4)', grants: ['current_chapter_content'],
    draft: '帮我核对第 2 页原图',
  };
  for (const draft of ['请解释原图和 OCR 文字有什么区别', '帮我讲讲原图的概念', '核对原文第2页', '「查看第2页原图」', '“核对第 2 页原图”', '> 核对原图',
      '不要看原图', '第2页原图', '请解释「核对第2页原图」']) {
    expect(confirmPdfOriginal({ ...base, draft })).toEqual({});
  }
  for (const draft of ['核对第3页原图', '帮我看第1页和第2页原图', '核对第1到2页原图',
      '核对下一页原图', '帮我看第十页原图', '帮我看第 0 页原图']) {
    expect(confirmPdfOriginal({ ...base, draft }).issue).toBeTruthy();
  }
  expect(confirmPdfOriginal({ ...base, book })).toEqual({});
  expect(confirmPdfOriginal({ ...base, grants: [] }).issue).toContain('读取章节或页');
  expect(confirmPdfOriginal({ ...base, config: config('o3-mini') }).issue).toContain('无法处理图片');
  expect(confirmPdfOriginal({ ...base, allowCopy: false }).issue).toContain('不允许复制');
  expect(prompt).not.toHaveBeenCalled();
  expect(confirmPdfOriginal(base)).toEqual({ page: 2 });
  expect(confirmPdfOriginal({ ...base, grants: ['chapter_content_by_href'],
    draft: '你刚才引用的第 35 页内容是不是识别错了？帮我看看原图。' })).toEqual({ page: 35 });
  expect(prompt).toHaveBeenCalledTimes(2);
});

for (const where of ['reader', 'library'] as const) {
  it(where + ' confirms one original page before committing and keeps a cancelled draft', async () => {
    const view = await chat(saved, config('vision'), { ...book, format: 'pdf' });
    const grant = where === 'reader' ? 'current_chapter_content' : 'chapter_content_by_href';
    cloudState.setItem(libraryStorageKey('tool-defaults-v1'), JSON.stringify({ [grant]: true }));
    const ask = vi.spyOn(window, 'confirm').mockReturnValueOnce(false).mockReturnValue(true);
    try {
      await view.open(where);
      const question = where === 'reader' ? '帮我看看本页原图' : '核对第2页原图';
      await view.type(question);
      await view.submit();
      expect(ask).toHaveBeenCalledTimes(1);
      expect(ask.mock.calls[0][0]).toMatch(/合成书.*第 2 页.*vision/);
      expect(view.input().value).toBe(question);
      expect(view.stream).not.toHaveBeenCalled();
      expect(view.save).not.toHaveBeenCalled();
      await view.submit();
      await view.until(() => !!view.stream.mock.calls.length);
      expect(view.stream.mock.calls[0][0]).toMatchObject({
        pdfImagePage: 2, sendImage: false, bookKey: 'book', fileSha256: 'current',
      });
      expect(view.save.mock.calls[0][1].messages?.at(-1)?.upload).toBeUndefined();
    } finally { await view.close(); }
  });
}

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
      expect(request.memory).toBeUndefined();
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
      await view.choose('');
      await view.submit();
      expect(view.stream).toHaveBeenCalledOnce();
      expect(view.stream.mock.calls[0][0].providerId).toBeUndefined();
      expect(view.stream.mock.calls[0][0].model).toBeUndefined();
      expect(view.stream.mock.calls[0][0].sendImage).toBe(true);
    } finally {
      await view.close();
    }
  });

  it(`${where} follows scene changes only for the follow setting and can deliberately switch back`, async () => {
    const services = config('provider-default');
    services.ai.providers[0].models = ['picked', 'current-scene'];
    services.ai.scenes = { chat: { id: 'site', model: 'current-scene' } };
    const view = await chat(
      { ...saved, serviceId: 'site', model: 'old-scene', modelSelection: 'scene' },
      services,
    );
    try {
      await view.open(where);
      expect(view.picker().value).toBe('');
      expect(view.visibleModel()).toBe('current-scene');
      expect([...view.picker().options].map((o) => o.textContent)).toEqual([
        '跟随默认', 'provider-default', 'picked', 'current-scene',
      ]);
      await view.choose('["site","picked"]');
      expect(view.visibleModel()).toBe('picked');
      await view.choose('');
      await view.type('跟随场景');
      await view.submit();
      const request = view.stream.mock.calls[0][0];
      expect(request.providerId).toBeUndefined();
      expect(request.model).toBeUndefined();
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
      await view.choose('');
      expect(view.picker().value).toBe('');
      expect(view.input().value).toBe('保留输入');
      expect(view.save).not.toHaveBeenCalled();
      expect(view.stream).not.toHaveBeenCalled();
    } finally {
      await view.close();
    }
  });

  it(`${where} treats an old exact scene match as following the scene after opening`, async () => {
    const services = config('provider-default');
    services.ai.providers[0].models = ['first', 'second'];
    services.ai.scenes = { chat: { id: 'site', model: 'first' } };
    const view = await chat({ ...saved, serviceId: 'site', model: 'first' }, services);
    try {
      await view.open(where);
      expect(view.picker().value).toBe('');
      const next = { ...services, ai: { ...services.ai, scenes: { chat: { id: 'site', model: 'second' } } } };
      vi.mocked(api.getServicesConfig).mockResolvedValue(next);
      await act(async () => {
        view.client.setQueryData(['servicesConfig'], next);
      });
      await view.until(() => !!view.visibleModel()?.includes('second'));
      await view.type('继续');
      await view.submit();
      expect(view.stream.mock.calls[0][0].providerId).toBeUndefined();
      expect(view.stream.mock.calls[0][0].chatTarget).toContain('"second"');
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

  it(`${where} requires confirmation on reopen if the saved endpoint or model protocol changed`, async () => {
    for (const endpoint of ['previous:openai', 'same:responses']) {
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
    const view = await chat();
    try {
      await view.open(where);
      expect(view.send().disabled).toBe(true);
      await view.pick();
      await act(async () => {
        view.client.setQueryData(['servicesConfig'], config('gpt-4'));
      });
      await view.until(() => !!view.visibleModel()?.includes('gpt-4'));
      await view.submit();
      expect(view.save).not.toHaveBeenCalled();
      expect(view.stream).not.toHaveBeenCalled();
      expect(view.picture()?.src).toContain(data);
      expect(view.target.textContent).toContain('当前模型无法处理图片');
      await act(async () => {
        view.client.setQueryData(['servicesConfig'], config('vision'));
      });
      await view.until(() => !!view.visibleModel()?.includes('vision'));
      expect(view.save).not.toHaveBeenCalled();
      await view.submit();
      expect(view.save).toHaveBeenCalledOnce();
      expect(view.stream).toHaveBeenCalledOnce();
      expect(view.save.mock.calls[0][1].messages?.at(-1)).toMatchObject({
        upload: data,
        content: '已附图片',
      });
      expect(view.stream.mock.calls[0][0]).toMatchObject({ sendImage: true, revision: 2 });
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
    } finally {
      await view.close();
    }
  });
}

// The same stream and history contract is shared by the reader and global chat.
for (const where of ['reader', 'library'] as const) {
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
      expect(button('核对最后一条问题的回复')).toBeTruthy();
      await act(async () => button('核对最后一条问题的回复')!.click());
      await view.until(() => !!button('重新发送'));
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
      vi.mocked(api.listAiSessions).mockResolvedValue({ sessions: [{ ...continued, revision: 5 }] });
      await act(async () => button('核对最后一条问题的回复')!.click());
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
