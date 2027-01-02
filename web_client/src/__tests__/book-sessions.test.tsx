import { mockChatSubmission } from './mockChatSubmission';
import { resetCloudState } from '../api/cloudState';
import { act } from 'react';
import { createRoot } from 'react-dom/client';
import { QueryClient, QueryClientProvider } from '@tanstack/react-query';
import { afterEach, expect, it, vi } from 'vitest';
import { api, ApiError } from '../api/client';
import { forgetChatParts } from '../api/chatDraftParts';
import type { AiSession } from '../api/types';
import { InBookAiPanel } from '../reader/InBookAiPanel';

const first: AiSession = {
  id: 'one',
  bookKey: 'book',
  title: '旧题目',
  revision: 12,
  leaves: [1, 2],
  messages: [
    { id: 'q', role: 'user', content: '海边是什么地方' },
    { id: 'a', role: 'assistant', content: '第一份回答' },
    { id: 'b', role: 'assistant', content: '另一份回答', parent: 0 },
  ],
};
const other: AiSession = {
  id: 'two',
  bookKey: 'book',
  title: '另一个话题',
  revision: 9,
  messages: [
    { id: 'question', role: 'user', content: '新的问题' },
    { id: 'secret', role: 'assistant', content: '内部工具内容', internal: true },
    { id: 'answer', role: 'assistant', content: '新答案' },
  ],
};
const dialog = HTMLDialogElement.prototype;
const originals = {
  showModal: dialog.showModal,
  close: dialog.close,
  scroll: Element.prototype.scrollIntoView,
};

afterEach(() => {
  forgetChatParts();
  resetCloudState();
  document.body.replaceChildren();
  vi.unstubAllGlobals();
  vi.restoreAllMocks();
  dialog.showModal = originals.showModal;
  dialog.close = originals.close;
  Element.prototype.scrollIntoView = originals.scroll;
  Reflect.deleteProperty(navigator, 'clipboard');
});

async function view(initialSession?: string) {
  vi.stubGlobal('IS_REACT_ACT_ENVIRONMENT', true);
  dialog.showModal = dialog.close = Element.prototype.scrollIntoView = vi.fn();
  const copy = vi.fn(async (_text: string) => {});
  Object.defineProperty(navigator, 'clipboard', { value: { writeText: copy }, configurable: true });
  let rows: AiSession[] = [
    first,
    other,
    { ...first, id: 'outside', bookKey: 'different', title: '同名书里的会话' },
    { ...first, id: 'archived', title: '已归档', archived: true },
  ];
  // Return a deliberately overbroad response. The reader must still filter
  // both the quick picker and all management actions to this exact book.
  const list = vi.spyOn(api, 'listAiSessions').mockImplementation(async () => ({ sessions: rows }));
  vi.spyOn(api, 'listReadingData').mockResolvedValue({ kind: 'roles', items: [] });
  vi.spyOn(api, 'getServicesConfig').mockResolvedValue({
    ai: {
      activeProviderId: 'site',
      providers: [{id: 'site', name: '合成服务', model: 'test', protocol: 'openai', baseUrl: 'https://unused.invalid'}],
    },
    translate: {
      provider: 'ai',
      sourceLang: 'auto',
      targetLang: 'zh',
      baseUrl: '',
      defaultMode: 'off',
      stackedMobile: false,
    },
    tts: { engine: 'browser', voice: '', baseUrl: '', model: '', speed: 1 },
  });
  const save = vi.spyOn(api, 'upsertAiSession').mockImplementation(async (id, value) => {
    const session = { ...rows.find((s) => s.id === id)!, ...value, revision: value.revision! + 1 };
    rows = rows.map((s) => (s.id === id ? session : s));
    return { ok: true, seq: session.revision, session };
  });
  const stream = mockChatSubmission();
  const target = document.createElement('main');
  document.body.append(target);
  const root = createRoot(target);
  const client = new QueryClient({ defaultOptions: { queries: { retry: false, staleTime: Infinity } } });
  await act(async () =>
    root.render(
      <QueryClientProvider client={client}>
        <InBookAiPanel
          initialSession={initialSession ?? first.id}
          bookKey="book"
          bookTitle="合成书"
          currentCfi="cfi"
          chapterTitle="目录"
          getChapterText={async () => ''}
          onClose={vi.fn()}
          onJumpToLocator={vi.fn()}
        />
      </QueryClientProvider>,
    ),
  );
  const picker = target.querySelector<HTMLSelectElement>('select[aria-label="本书对话"]')!;
  const input = target.querySelector('textarea')!;
  async function until(ready: () => boolean) {
    for (let i = 0; i < 40 && !ready(); i++)
      await act(async () => {
        await new Promise((resolve) => setTimeout(resolve, 10));
      });
    expect(ready()).toBe(true);
  }
  await until(() => !input.disabled && picker.value === (initialSession === undefined
    ? first.id : initialSession === other.id ? other.id : ''));
  const select = (el: HTMLSelectElement, value: string) =>
    act(async () => {
      el.value = value;
      el.dispatchEvent(new Event('change', { bubbles: true }));
    });
  const write = (el: HTMLTextAreaElement | HTMLInputElement, value: string) =>
    act(async () => {
      Object.getOwnPropertyDescriptor(Object.getPrototypeOf(el), 'value')!.set!.call(el, value);
      el.dispatchEvent(new Event('input', { bubbles: true }));
    });
  const click = (button: HTMLElement) => act(async () => button.click());
  const label = (name: string) => target.querySelector<HTMLButtonElement>('[aria-label="' + name + '"]')!;
  const row = () => target.querySelector<HTMLElement>('[data-chat-session="one"]')!;
  const action = (name: string) =>
    [...row().querySelectorAll('button')].find((button) => button.textContent === name)!;
  const manage = async () => {
    await click(label('管理本书会话'));
    await click(label('管理会话 旧题目'));
  };
  return {
    list,
    save,
    stream,
    client,
    target,
    input,
    picker,
    row,
    action,
    label,
    until,
    select,
    write,
    click,
    manage,
    copy,
    close: async () => {
      await act(async () => root.unmount());
      client.clear();
    },
  };
}

it('limits both lists and searches to the book, and keeps the selected branch and draft across metadata writes', async () => {
  const app = await view();
  try {
    expect(app.list).toHaveBeenCalledWith({ bookKey: 'book' });
    expect([...app.picker.options].map((o) => o.value)).toEqual(['', 'one', 'two']);
    const branch = app.target.querySelector<HTMLSelectElement>('[aria-label="对话分支"]')!;
    await app.select(branch, '1');
    await app.write(app.input, '我的下一步');
    await app.manage();
    const modal = app.target.querySelector('dialog')!;
    expect(modal.querySelectorAll('[data-chat-session]')).toHaveLength(2);
    expect(modal.textContent).not.toContain('清理普通对话');
    expect(modal.textContent).not.toContain('同名书里的会话');
    const search = modal.querySelector<HTMLInputElement>('[aria-label="搜索本书对话"]')!;
    await app.write(search, '内部工具内容');
    expect(modal.querySelectorAll('[data-chat-session]')).toHaveLength(0);
    await app.write(search, '');
    await app.click(app.label('管理会话 旧题目'));
    await app.click(app.action('复制与导出'));
    await app.click(app.action('复制当前分支'));
    await app.click(app.label('返回更多'));
    expect(app.copy.mock.calls[0][0]).toContain('第一份回答');
    expect(app.copy.mock.calls[0][0]).not.toContain('另一份回答');
    expect(app.copy.mock.calls[0][0]).not.toContain('我的下一步');
    await app.click(app.action('置顶'));
    await app.until(() => !!app.action('取消置顶'));
    expect(app.save.mock.calls[0][0]).toBe(first.id);
    expect(app.save.mock.calls[0][1]).toMatchObject({ revision: 12, activeTip: 1 });
    expect(app.save.mock.calls[1][1]).toMatchObject({ revision: 13, pinned: true });
    await app.click(app.label('关闭管理本书对话'));
    expect(app.input.value).toBe('我的下一步');
    expect(branch.value).toBe('1');
    expect(app.stream).not.toHaveBeenCalled();
    await app.click(app.target.querySelector<HTMLButtonElement>('[data-testid="inbook-ai-send-btn"]')!);
    expect(app.save.mock.calls[2][1]).toMatchObject({ revision: 14, continueFrom: 1, pinned: true });
    expect(app.stream.mock.calls[0][0].messages.map((m) => m.content)).toEqual([
      '海边是什么地方',
      '第一份回答',
      '我的下一步',
    ]);
  } finally {
    await app.close();
  }
});

it('a rejected rename keeps its unsaved text and cannot overwrite a concurrent revision', async () => {
  const app = await view();
  try {
    await app.manage();
    await app.click(app.action('标题与标签'));
    const title = app.target.querySelector<HTMLInputElement>('[aria-label="对话标题"]')!;
    await app.write(title, '输入到一半');
    app.save.mockRejectedValueOnce(new ApiError(409, 'conversation_changed', '会话已更新'));
    await app.click(app.action('保存'));
    expect(app.row().textContent).toContain('输入已保留');
    expect(title.value).toBe('输入到一半');
    await act(async () => {
      app.client.setQueryData(['aiSessions', 'book', 'book'], {
        sessions: [{ ...first, revision: 13, customTitle: '别处的新名' }, other],
      });
      await new Promise((resolve) => setTimeout(resolve, 12));
    });
    expect(app.action('保存').disabled).toBe(true);
    expect(title.value).toBe('输入到一半');
    expect(app.save).toHaveBeenCalledOnce();
    expect(app.stream).not.toHaveBeenCalled();
  } finally {
    await app.close();
  }
});

it('a delayed pin cannot move the reader back after another chat was opened', async () => {
  const app = await view();
  try {
    await app.manage();
    let finish!: () => void;
    app.save.mockImplementationOnce(
      () =>
        new Promise((resolve) => {
          finish = () => resolve({ ok: true, seq: 13, session: { ...first, pinned: true, revision: 13 } });
        }),
    );
    await app.click(app.action('置顶'));
    await app.click(app.label('关闭管理本书对话'));
    await app.select(app.picker, other.id);
    await app.write(app.input, '留在另一个话题');
    await act(async () => finish());
    expect(app.picker.value).toBe(other.id);
    expect(app.input.value).toBe('留在另一个话题');
    expect(app.target.textContent).toContain('新答案');
    expect(app.stream).not.toHaveBeenCalled();
  } finally {
    await app.close();
  }
});

it('Escape in the nested title editor leaves the book list and composer open', async () => {
  const app = await view();
  try {
    await app.write(app.input, '保留草稿');
    await app.manage();
    await app.click(app.action('标题与标签'));
    const closeTop = async () => {
      await act(async () => {
        const dialogs = app.target.querySelectorAll('dialog');
        dialogs[dialogs.length - 1].dispatchEvent(new Event('cancel', { cancelable: true }));
      });
    };
    expect(app.target.querySelectorAll('dialog')).toHaveLength(3);
    await closeTop();
    expect(app.target.querySelectorAll('dialog')).toHaveLength(2);
    expect(app.target.querySelector('dialog[aria-label="更多操作"]')).not.toBeNull();
    await closeTop();
    expect(app.target.querySelectorAll('dialog')).toHaveLength(1);
    expect(app.target.querySelector('dialog')?.getAttribute('aria-label')).toBe('管理本书对话');
    await closeTop();
    expect(app.target.querySelectorAll('dialog')).toHaveLength(0);
    expect(app.input.value).toBe('保留草稿');
    expect(app.save).not.toHaveBeenCalled();
    expect(app.stream).not.toHaveBeenCalled();
  } finally {
    await app.close();
  }
});

it.each(['two', '', 'outside', 'archived', 'deleted'])('opens only the exact active chat requested from AI (%s)', async (id) => {
  const app = await view(id);
  try {
    expect(app.target.textContent).not.toContain('另一份回答');
    expect(app.target.textContent).not.toContain('同名书里的会话');
    if (id === 'two') expect(app.target.textContent).toContain('新答案');
    else if (id) expect(app.target.textContent).toContain('未找到本书中的对应会话');
    expect(app.target.querySelector('button.anx-composer-book')).toBeNull();
    expect(app.stream).not.toHaveBeenCalled();
  } finally {
    await app.close();
  }
});

it('opens a matching historical answer locally without publishing that branch or losing the draft', async () => {
  const app = await view();
  try {
    await app.write(app.input, '未发送草稿');
    await app.click(app.label('管理本书会话'));
    await app.write(app.target.querySelector<HTMLInputElement>('[aria-label="搜索本书对话"]')!, '第一份');
    const result = app.row().querySelector<HTMLButtonElement>('[data-chat-match="a"]')!;
    expect(result.textContent).toContain('第 1 轮 · 回答 v1');
    await app.click(result);
    await app.until(() => !!app.target.querySelector('[data-chat-row="a"]'));
    expect(app.target.querySelector('[data-chat-row="b"]')).toBeNull();
    expect(app.input.value).toBe('未发送草稿');
    expect(app.save).not.toHaveBeenCalled();
    expect(app.stream).not.toHaveBeenCalled();
  } finally {
    await app.close();
  }
});
