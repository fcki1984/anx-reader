import { cloudState, resetCloudState } from '../api/cloudState';
import { act } from 'react';
import { createRoot } from 'react-dom/client';
import { QueryClient, QueryClientProvider } from '@tanstack/react-query';
import { afterEach, expect, it, vi } from 'vitest';
import { api, libraryStorageKey, outbox } from '../api/client';
import { conversationTools } from '../api/conversationTools';
import { rememberChat } from '../api/sessionChoice';
import type { CloudServicesConfig } from '../api/types';
import { useToolPermissions, type ToolPermissions } from '../components/ToolPermissions';
import { InBookAiPanel } from '../reader/InBookAiPanel';
import { ThoughtThreadPanel } from '../reader/ThoughtThreadPanel';

const question = [{ role: 'user', content: 'Synthetic question' }];
const defaults = () => libraryStorageKey('tool-defaults-v1');
const conversation = (id: string) => libraryStorageKey('chat-tools-v1.' + id);

function authorized(state: ToolPermissions) {
  const tools = conversationTools(state.options, {
    ai: { providers: [] },
    search: { baseUrl: 'https://search.invalid' },
  } as unknown as CloudServicesConfig);
  if (typeof tools === 'string') throw Error(tools);
  return tools;
}

function fixture() {
  vi.stubGlobal('IS_REACT_ACT_ENVIRONMENT', true);
  const target = document.createElement('main');
  const root = createRoot(target);
  const calls: Record<string, unknown>[] = [];
  vi.stubGlobal('fetch', async (_: string, init: RequestInit) => {
    calls.push(JSON.parse(init.body as string));
    return new Response('event: done\ndata: {"text":"saved"}\n\n');
  });
  return { root, target, calls };
}

afterEach(() => {
  resetCloudState();
  vi.restoreAllMocks();
  vi.unstubAllGlobals();
});

it('checks grants at dispatch without waiting for a storage event and never serializes the check', async () => {
  const { root, calls } = fixture();
  let state!: ToolPermissions;
  function Reader({ id }: { id: string }) {
    state = useToolPermissions(id, { book: true });
    return state.controls;
  }
  try {
    act(() => root.render(<Reader id="chat" />));
    act(() => state.change({ ...state.options, grants: ['bookshelf_lookup', 'calculator'] }));
    const saved = { ...authorized(state), messages: question, sessionId: 'chat' };
    await api.streamAiChat(saved, {});
    expect(calls[0].grants).toEqual(['calculator', 'bookshelf_lookup']);
    expect(calls[0]).not.toHaveProperty('verifyTools');
    cloudState.setItem(conversation('other'), '{"allOff":true}');
    cloudState.setItem(defaults(), '{"search_web":false}');
    await api.streamAiChat(saved, {});
    cloudState.setItem(conversation('chat'), '{"bookshelf_lookup":false,"calculator":true}');
    await expect(api.streamAiChat(saved, {})).rejects.toThrow('权限已变化');
    await expect(api.streamAiChat({ ...saved, sessionId: 'other' }, {})).rejects.toThrow('权限已变化');
    expect(calls).toHaveLength(2);
    act(() => {
      window.dispatchEvent(new CustomEvent('anx:cloud-state', { detail: cloudState.keys() }));
    });
    expect(state.options.grants).toEqual(['calculator']);
    act(() => root.render(<Reader id="other" />));
    expect(state.options.grants).toEqual([]);
    act(() => root.render(<Reader id="chat" />));
    expect(state.options.grants).toEqual(['calculator']);
    await expect(api.streamAiChat({ messages: question, useSkills: true }, {})).rejects.toThrow('权限已变化');
    expect(calls).toHaveLength(2);
  } finally {
    act(() => root.unmount());
  }
});

it('invalidates an in-flight turn when the same conversation turns web off and back on', async () => {
  const { root, calls } = fixture();
  let state!: ToolPermissions;
  function Reader() {
    state = useToolPermissions('current', {});
    return null;
  }
  try {
    act(() => root.render(<Reader />));
    const webSearch = 'https://search.invalid';
    act(() => state.change({ ...state.options, webSearch }));
    const saved = { ...authorized(state), sessionId: 'current', messages: question };
    act(() => state.change({ ...state.options, webSearch: undefined }));
    act(() => state.change({ ...state.options, webSearch }));
    await expect(api.streamAiChat(saved, {})).rejects.toThrow('权限已变化');
    expect(calls).toHaveLength(0);
    expect(state.options.webSearch).toBe(webSearch);
    expect(state.options.verifyTools?.('current')).toBe(true);
  } finally {
    act(() => root.unmount());
  }
});

it('cannot carry a saved or temporary grant into a new generation of the same library', async () => {
  const { root } = fixture();
  let generation = 'first';
  const requests: string[] = [];
  vi.stubGlobal('fetch', async (path: string) => {
    requests.push(path);
    if (path === '/api/auth/logout') return Response.json({ ok: true });
    return Response.json({ deviceId: 'web', libraryId: 'reader', generation });
  });
  let state!: ToolPermissions;
  function Reader() {
    state = useToolPermissions('chat', {});
    return null;
  }
  try {
    await api.me();
    cloudState.setItem(conversation('chat'), '{"calculator":true}');
    act(() => root.render(<Reader />));
    act(() =>
      state.change({
        ...state.options,
        useSkills: true,
        searchBook: true,
        otherBooks: [{ bookKey: 'selected', fileSha256: 'test', title: '另选书' }],
      }),
    );
    expect(state.options.otherBooks).toHaveLength(1);
    const saved = { ...authorized(state), sessionId: 'chat', messages: question };
    expect(saved.grants).toEqual(['calculator']);
    expect(saved.useSkills).toBe(true);
    await api.logout();
    generation = 'replacement';
    await api.me();
    await expect(api.streamAiChat(saved, {})).rejects.toThrow('权限已变化');
    expect(requests).not.toContain('/api/ai/chat/stream');
    act(() => root.render(<Reader />));
    expect(state.options.grants).toEqual([]);
    expect(state.options.useSkills).toBe(false);
    expect(state.options.otherBooks).toBeUndefined();
  } finally {
    act(() => root.unmount());
    await api.logout();
  }
});

it('saves draft grants with the first question and restores them only for that session', () => {
  const { root } = fixture();
  let state!: ToolPermissions;
  function Reader({ id }: { id: string }) {
    state = useToolPermissions(id, {});
    return null;
  }
  try {
    act(() => root.render(<Reader id="" />));
    act(() => state.change({ ...state.options, useSkills: true, grants: ['calculator'] }));
    const first = state.options;
    const initial = state.initialSettings;
    act(() => {
      expect(state.remember('created')).toBe(true);
      expect(cloudState.getItem(conversation('created'))).toBe(initial);
      expect(state.remember('created')).toBe(true);
    });
    expect(first.verifyTools?.('created')).toBe(true);
    expect(first.verifyTools?.('other')).toBe(false);
    expect(JSON.parse(cloudState.getItem(conversation('created'))!)).toMatchObject({
      calculator: true,
      load_reading_skill: true,
    });
    act(() => root.render(<Reader id="created" />));
    expect(state.options.useSkills).toBe(true);
    expect(state.options.grants).toEqual(['calculator']);
    act(() => root.render(<Reader id="other" />));
    expect(state.options.useSkills).toBe(false);
    expect(state.options.grants).toEqual([]);
    act(() => root.render(<Reader id="created" />));
    expect(state.options.useSkills).toBe(true);
    expect(state.options.grants).toEqual(['calculator']);
  } finally {
    act(() => root.unmount());
  }
});

it('recomputes permissions for the same selected book after a library revocation', () => {
  const { root } = fixture();
  let state!: ToolPermissions;
  function Reader() {
    state = useToolPermissions('current', {});
    return null;
  }
  const book = { bookKey: 'b', fileSha256: 'f', title: '合成书' };
  try {
    act(() => root.render(<Reader />));
    act(() => state.change({ ...state.options, searchBook: true, searchNotes: true, otherBooks: [book] }));
    expect(authorized(state)).toMatchObject({
      searchBook: true,
      searchNotes: true,
      otherBooks: [{ bookKey: 'b', fileSha256: 'f' }],
    });
    cloudState.setItem(defaults(), '{"search_book":false}');
    act(() => root.render(<Reader />));
    expect(authorized(state)).toMatchObject({
      searchBook: false,
      searchNotes: true,
      otherBooks: [{ bookKey: 'b', fileSha256: 'f' }],
    });
    cloudState.setItem(defaults(), '{"search_book":false,"search_notes":false}');
    act(() => root.render(<Reader />));
    expect(authorized(state).otherBooks).toBeUndefined();
    expect(state.options.otherBooks).toBeUndefined();
    cloudState.setItem(defaults(), '{}');
    act(() => root.render(<Reader />));
    expect(state.options.otherBooks).toBeUndefined();
  } finally {
    act(() => root.unmount());
  }
});

it.each(['passages', 'annotations'] as const)(
  'also guards other-book %s without a primary book',
  async (field) => {
    const { root, calls } = fixture();
    let state!: ToolPermissions;
    function Reader() {
      state = useToolPermissions('', {});
      return null;
    }
    try {
      act(() => root.render(<Reader />));
      act(() =>
        state.change({
          ...state.options,
          searchNotes: field === 'annotations',
          searchBook: field === 'passages',
          otherBooks: [{ bookKey: 'b', fileSha256: 'f', title: '合成书' }],
        }),
      );
      const payload = { ...authorized(state), messages: question, sessionId: 'new' };
      act(() => {
        expect(state.remember('new')).toBe(true);
      });
      await api.streamAiChat(payload, {});
      cloudState.setItem(
        defaults(),
        JSON.stringify({ [field === 'annotations' ? 'search_notes' : 'search_book']: false }),
      );
      await expect(api.streamAiChat(payload, {})).rejects.toThrow('权限已变化');
      expect(calls).toHaveLength(1);
    } finally {
      act(() => root.unmount());
    }
  },
);

it.each([
  ['chapter', 'tools'], ['thought', 'tools'], ['chapter', 'chat'], ['thought', 'inline'],
])(
  'stops a revoked turn after waiting for the %s (%s), keeping the question',
  async (phase, permission) => {
    const { root, target, calls } = fixture();
    const thought = phase === 'thought';
    const client = new QueryClient({ defaultOptions: { queries: { retry: false } } });
    Object.defineProperty(Element.prototype, 'scrollIntoView', { value: vi.fn(), configurable: true });
    const session = { id: 'existing', bookKey: 'book', revision: 1, messages: [] };
    rememberChat('book', session.id);
    vi.spyOn(api, 'listAiSessions').mockResolvedValue({ sessions: [session] });
    vi.spyOn(api, 'getServicesConfig').mockResolvedValue({
      ai: {
        activeProviderId: 'p',
        providers: [{ id: 'p', model: 'm', protocol: 'openai', baseUrl: 'http://127.0.0.1:1' }],
      },
    } as CloudServicesConfig);
    vi.spyOn(api, 'listReadingData').mockResolvedValue({ kind: 'roles', items: [] });
    const save = vi.spyOn(api, 'upsertAiSession').mockResolvedValue({ ok: true, seq: 2, session });
    let release!: () => void;
    const wait = new Promise<void>((resolve) => {
      release = resolve;
    });
    const post = vi.spyOn(outbox, 'saveWithId');
    vi.spyOn(api, 'listAiTurns').mockResolvedValue({ turns: [] });
    const chapter = vi.fn(async () => {
      await wait;
      return 'Synthetic chapter';
    });
    const done = async () => {};
    try {
      await act(async () =>
        root.render(
          <QueryClientProvider client={client}>
            {thought ? (
              <ThoughtThreadPanel
                bookKey="book"
                version="v1"
                anchorCfi="anchor"
                anchorQuote="quote"
                chapterTitle="chapter"
                notes={[]}
                onClose={vi.fn()}
                onJumpToCfi={vi.fn()}
                onUpdateThought={done}
                onDeleteThought={done}
                onResolveConflict={done}
              />
            ) : (
              <InBookAiPanel
                bookKey="book"
                bookTitle="Book"
                currentCfi="cfi"
                chapterTitle="chapter"
                getChapterText={chapter}
                onClose={vi.fn()}
                onJumpToLocator={vi.fn()}
              />
            )}
          </QueryClientProvider>,
        ),
      );
      const input = target.querySelector('textarea')!;
      await vi.waitFor(async () => {
        await act(async () => {
          await new Promise((resolve) => setTimeout(resolve, 5));
        });
        expect(input.disabled).toBe(false);
      });
      const text = thought ? '@AI discuss' : 'Read this chapter';
      await act(async () => {
        Object.getOwnPropertyDescriptor(HTMLTextAreaElement.prototype, 'value')!.set!.call(input, text);
        input.dispatchEvent(new Event('input', { bubbles: true }));
      });
      const toggle = [...target.querySelectorAll('label')]
        .find((el) => el.textContent?.includes('搜索笔记'))!
        .querySelector('input')!;
      await act(async () => toggle.click());
      expect(toggle.checked).toBe(true);
      const flush = vi.spyOn(cloudState, 'flush').mockImplementation(async () => { await wait; });
      await act(async () => {
        input.form!.dispatchEvent(new Event('submit', { bubbles: true, cancelable: true }));
      });
      expect(thought ? flush : chapter).toHaveBeenCalledOnce();
      // Cloud state can change before delivery of the UI event.
      if (permission === 'tools') cloudState.setItem(defaults(), '{"search_notes":false}');
      else cloudState.setItem(libraryStorageKey('ai-scene-off-v1.' + permission), '1');
      await act(async () => {
        release();
        await wait;
      });
      expect(target.textContent).toContain(permission === 'tools' ? '权限已变化，本次未请求模型' : '当前云库已关闭');
      expect(calls).toEqual([]);
      expect(post).not.toHaveBeenCalled();
      expect(save).not.toHaveBeenCalled();
      expect(input.value).toBe(text);
    } finally {
      release();
      await act(async () => root.unmount());
      Reflect.deleteProperty(Element.prototype, 'scrollIntoView');
      client.clear();
    }
  },
);
