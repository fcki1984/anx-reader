import { act, useLayoutEffect } from 'react';
import { createRoot, type Root } from 'react-dom/client';
import { BrowserRouter, MemoryRouter, Route, useLocation, useNavigate, type NavigateFunction } from 'react-router-dom';
import { QueryClient, QueryClientProvider } from '@tanstack/react-query';
import { afterEach, beforeEach, expect, it, vi } from 'vitest';
import { api, libraryStorageKey } from '../api/client';
import { cloudState, resetCloudState } from '../api/cloudState';
import { forgetChatParts, useChatParts } from '../api/chatDraftParts';
import type { AiSession, CloudBook, CloudServicesConfig } from '../api/types';
import { AiPage } from '../pages/AiPage';
import { GlobalSearchModal } from '../components/GlobalSearchModal';
import { selectionPayload } from '../api/selectionSource';
import { ReaderRoutes } from '../reader/ReaderRoutes';
import { useReaderExit } from '../reader/readerReturn';
import * as theme from '../theme/ThemeContext';
import { mockChatSubmission } from './mockChatSubmission';

const book = { bookKey: 'book', fileSha256: 'edition', title: '合成书', format: 'epub', hasFile: true } as CloudBook;
const config = {
  ai: { activeProviderId: 'site', providers: [
    { id: 'site', name: '合成服务', model: 'chat', protocol: 'openai', baseUrl: 'https://unused.invalid' },
  ] },
} as CloudServicesConfig;
const { showModal, close } = HTMLDialogElement.prototype;
function session(id: string, scope: string, bookKey?: string): AiSession {
  return {
    id, scope, bookKey, revision: 1, title: '会话 ' + id, activeTip: 1,
    messages: [
      { role: 'user', id: id + '-q', content: '问题 ' + id },
      { role: 'assistant', id: id + '-a', content: '回答 ' + id },
    ],
  };
}
const free = session('free', 'general');
const library = session('library', 'library');
const linked = session('linked', 'whole_book', book.bookKey);
const legacyTabId = () => cloudState.getItem(libraryStorageKey('chat.last.""'));
function seedLegacyTab(id: string) {
  cloudState.setItem(libraryStorageKey('chat.active-tab'), JSON.stringify({ id, bookKey: '' }));
  cloudState.setItem(libraryStorageKey('chat.last.""'), id);
}
function legacyBookTab() {
  cloudState.setItem(libraryStorageKey('chat.active-tab'), JSON.stringify({ id: linked.id, bookKey: book.bookKey }));
}
const alternate = (source: AiSession): AiSession => ({
  ...source, leaves: [1, 2], activeTip: 2,
  messages: [...source.messages, { role: 'assistant', id: 'alternate', content: '另一版', parent: 0 }],
});
const draftKey = (id: string, key = '') => libraryStorageKey('draft.' + JSON.stringify(['ai', id, id ? '' : key]));
let root: Root;
let host: HTMLElement;
let client: QueryClient;
let navigate: NavigateFunction;
let current: ReturnType<typeof useLocation>;
let pendingRoute: { from: string; ready: Promise<void> } | undefined;
let history: AiSession[];
let stream: ReturnType<typeof mockChatSubmission>;
function Page() {
  navigate = useNavigate();
  const location = useLocation();
  // Hold a router transition while the visible composer receives the
  // next keystroke, as can happen on a slow render.
  if (pendingRoute && location.key !== pendingRoute.from) throw pendingRoute.ready;
  current = location;
  if (current.pathname === '/search') return <GlobalSearchModal open initialQuery="海" onClose={() => {}} />;
  return current.pathname === '/ai' ? <AiPage /> : <Reader />;
}
function Reader() {
  const { chat } = useReaderExit();
  return <span data-reader-chat={chat?.sessionId} data-reader-answer={chat?.answerId}
    data-reader-scope={chat?.draftScope}>{chat?.bookKey}</span>;
}
const get = <T extends HTMLElement = HTMLElement>(selector: string) => host.querySelector<T>(selector)!;
const input = () => get<HTMLTextAreaElement>('[data-testid="ai-chat-input"]');
const send = () => get<HTMLButtonElement>('[data-testid="ai-chat-send-btn"]');
const association = () => get<HTMLSelectElement>('[data-testid="ai-book-select"]');
const scope = () => get<HTMLSelectElement>('[data-testid="ai-scope-select"]');
const row = (id: string) => get('[data-chat-row="' + id + '"]');
const click = async (target: HTMLElement) => { await act(async () => target.click()); };
const choose = async (id: string) => click(get('[data-chat-session="' + id + '"] button'));
const fresh = () => click(get('[data-testid="ai-new-session-btn"]'));
const go = async (url: string) => { await act(async () => { await navigate(url); }); };
const move = async (delta: number) => { await act(async () => { await navigate(delta); }); };
async function browserMove(delta: number) {
  const popped = new Promise<void>(resolve => window.addEventListener('popstate', () => resolve(), { once: true }));
  await act(async () => {
    window.history.go(delta);
    await popped;
  });
}
function holdNavigation(from = current.key) {
  let release!: () => void;
  pendingRoute = { from, ready: new Promise<void>(resolve => { release = resolve; }) };
  return () => { pendingRoute = undefined; release(); };
}
async function change(select: HTMLSelectElement, value: string) {
  await act(async () => {
    select.value = value;
    select.dispatchEvent(new Event('change', { bubbles: true }));
  });
}
async function type(text: string, editor = input()) {
  await act(async () => {
    Object.getOwnPropertyDescriptor(HTMLTextAreaElement.prototype, 'value')!.set!.call(editor, text);
    editor.dispatchEvent(new Event('input', { bubbles: true }));
  });
}
async function until(check: () => boolean) {
  for (let i = 0; i < 80 && !check(); i++)
    await act(async () => { await new Promise(resolve => setTimeout(resolve, 10)); });
  expect(check()).toBe(true);
}
const initialUrl = window.location.href;
const initialHistoryState = window.history.state;
async function open(url = '/ai', browser = false) {
  if (browser) window.history.replaceState({ key: 'origin', idx: 0, usr: null }, '', url);
  await act(async () => root.render(
    <QueryClientProvider client={client}>
      {browser ? <BrowserRouter><Page /></BrowserRouter> : <MemoryRouter initialEntries={[url]}><Page /></MemoryRouter>}
    </QueryClientProvider>,
  ));
  await until(() => !!association()?.options.length && association().options.length > 1 &&
    !!input() && !input().disabled && !client.isFetching());
}
beforeEach(() => {
  vi.stubGlobal('IS_REACT_ACT_ENVIRONMENT', true);
  vi.stubGlobal('fetch', vi.fn(async (url: string) => {
    if (url === '/api/preferences/values/ai') return Response.json({ values: {}, conflicts: [] });
    throw new Error('unexpected network request ' + url);
  }));
  Object.defineProperty(Element.prototype, 'scrollIntoView', { value: vi.fn(), configurable: true });
  HTMLDialogElement.prototype.showModal = HTMLDialogElement.prototype.close = vi.fn();
  history = [linked, free, library];
  vi.spyOn(api, 'listAiSessions').mockImplementation(async () => ({ sessions: history }));
  vi.spyOn(api, 'listBooks').mockResolvedValue({ books: [book], latestSeq: 1 });
  vi.spyOn(api, 'getServicesConfig').mockResolvedValue(config);
  vi.spyOn(api, 'listReadingData').mockResolvedValue({ kind: 'roles', items: [] });
  vi.spyOn(api, 'upsertAiSession').mockImplementation(async (id, value) => {
    const saved = { ...value, id, revision: (value.revision ?? 0) + 1 } as AiSession;
    history = [saved, ...history.filter(item => item.id !== id)];
    return { ok: true, session: saved, seq: saved.revision! };
  });
  stream = mockChatSubmission();
  host = document.createElement('main');
  document.body.append(host);
  root = createRoot(host);
  client = new QueryClient({ defaultOptions: { queries: { retry: false, staleTime: Infinity } } });
});
afterEach(async () => {
  pendingRoute = undefined;
  await act(async () => root.unmount());
  if (window.location.href !== initialUrl) window.history.replaceState(initialHistoryState, '', initialUrl);
  client.clear();
  host.remove();
  forgetChatParts();
  resetCloudState();
  vi.restoreAllMocks();
  vi.unstubAllGlobals();
  Reflect.deleteProperty(Element.prototype, 'scrollIntoView');
  Object.assign(HTMLDialogElement.prototype, { showModal, close });
});

it.each(['free', 'library'])('starts fresh on each visit despite legacy %s history, preserving independent drafts', async id => {
  seedLegacyTab(id);
  cloudState.setItem(libraryStorageKey('chat.last.' + JSON.stringify(book.bookKey)), linked.id);
  cloudState.setItem(draftKey(id), '这条对话的下一问');
  cloudState.setItem(draftKey(''), '新对话另有一稿');
  await open();
  for (const next of [id, 'linked']) {
    expect(get('[data-chat-row]')).toBeNull();
    expect(input().value).toBe('新对话另有一稿');
    expect(association().value).toBe('');
    expect(scope().value).toBe('general');
    expect(current.search).toBe('');
    await choose(next);
    expect(row(next + '-a')).toBeTruthy();
    if (next === id) expect(input().value).toBe('这条对话的下一问');
    await go('/ai');
    await until(() => !get('[data-chat-row]') && !input().disabled);
  }
  expect(legacyTabId()).toBe(id);
  expect(stream).not.toHaveBeenCalled();
  expect(api.upsertAiSession).not.toHaveBeenCalled();
});

it.each(['legacy book', 'missing', 'archived', 'empty', 'wrong book key', 'none'])(
  'starts in an unlinked, general draft for %s instead of guessing a recent conversation', async why => {
    if (why === 'legacy book') legacyBookTab();
    if (why === 'missing') seedLegacyTab('deleted');
    if (why === 'archived' || why === 'empty') {
      seedLegacyTab(free.id);
      history = [linked, library, { ...free, archived: why === 'archived', messages: why === 'empty' ? [] : free.messages }];
    }
    if (why === 'wrong book key') seedLegacyTab(linked.id);
    await open();
    expect(association().value).toBe('');
    expect(scope().value).toBe('general');
    expect(association().disabled).toBe(false);
    expect(get('[data-chat-row]')).toBeNull();
    expect(api.upsertAiSession).not.toHaveBeenCalled();
    expect(stream).not.toHaveBeenCalled();
  },
);

it('keeps a bare URL bare across a remount and allows explicit history links', async () => {
  cloudState.setItem(libraryStorageKey('chat.last.""'), library.id);
  legacyBookTab();
  await open('/ai', true);
  expect(window.location.search).toBe('');
  expect(get('[data-chat-row]')).toBeNull();
  expect(scope().value).toBe('general');
  await choose('free');
  expect(row('free-a')).toBeTruthy();
  await go('/ai?session=library');
  expect(row('library-a')).toBeTruthy();
  await go('/ai');
  expect(get('[data-chat-row]')).toBeNull();
  expect(scope().value).toBe('general');
  expect(legacyTabId()).toBe(library.id);
  await go('/');
  await go('/ai');
  await until(() => !!input() && !input().disabled);
  expect(window.location.search).toBe('');
  expect(get('[data-chat-row]')).toBeNull();
});

it('ignores a new selection saved by another browser when returning to AI', async () => {
  history = [linked];
  await open('/ai?session=linked');
  history = [linked, free];
  seedLegacyTab(free.id);
  await go('/ai');
  expect(get('[data-chat-row]')).toBeNull();
  expect(scope().value).toBe('general');
  expect(legacyTabId()).toBe('free');
  expect(api.upsertAiSession).not.toHaveBeenCalled();
});

it('retains the return to the original passage after consuming the discussion link', async () => {
  history = [alternate(free)];
  await open('/ai?session=free');
  const original = '/read/book?sha=edition&cfi=epubcfi%28%2F6%2F2%29';
  await go(original);
  await act(async () => {
    await navigate('/ai?session=free&message=free-q&answer=free-a', { state: { fromPassage: true } });
  });
  await until(() => !!row('free-a') && !current.search.includes('message='));
  expect(row('alternate')).toBeNull();
  const back = [...host.querySelectorAll('button')].find(b => b.textContent === '返回原文');
  expect(back).toBeTruthy();
  await act(async () => back!.click());
  await until(() => current.pathname + current.search === original);
  expect(current.state?.fromPassage).toBeFalsy();
  expect(stream).not.toHaveBeenCalled();
});

it('reads a just-arrived notification branch before consuming the deep link on this page', async () => {
  seedLegacyTab(free.id);
  await open('/ai?session=linked');
  history = [alternate(linked), free];
  await go('/ai?session=linked&message=linked-q&answer=alternate');
  await until(() => !!row('alternate') && !current.search.includes('message='));
  expect(host.textContent).not.toContain('此会话中找不到原消息');
  expect(legacyTabId()).toBe('free');
  expect(stream).not.toHaveBeenCalled();
});

it.each(['linked', 'free', 'library'])('opens a notification on its exact %s sibling without replacing the main entry', async id => {
  const pinned = id === 'free' ? library : free;
  seedLegacyTab(pinned.id);
  history = history.map(s => s.id === id ? alternate(s) : s);
  await open();
  await go('/ai?session=' + id + '&message=' + id + '-q&answer=' + id + '-a');
  await until(() => !!row(id + '-a') && !current.search.includes('message='));
  expect(row('alternate')).toBeNull();
  expect(legacyTabId()).toBe(pinned.id);
  await go('/ai');
  await until(() => !get('[data-chat-row]') && !input().disabled);
  expect(api.upsertAiSession).not.toHaveBeenCalled();
  expect(stream).not.toHaveBeenCalled();
});

it('leaves a notification preview for a fresh conversation', async () => {
  history = [alternate(free)];
  seedLegacyTab(free.id);
  await open('/ai?session=free&message=free-q&answer=free-a');
  await until(() => !!row('free-a'));
  await go('/ai');
  await until(() => !get('[data-chat-row]') && !input().disabled);
  expect(row('free-a')).toBeNull();
  expect(api.upsertAiSession).not.toHaveBeenCalled();
});

it('honours an explicit same-session branch link after viewing another sibling', async () => {
  history = [alternate(free)];
  await open('/ai?session=free&answer=free-a');
  expect(row('free-a')).toBeTruthy();
  await go('/ai?session=free&answer=alternate');
  await until(() => !!row('alternate'));
  await go('/ai?session=free&answer=free-a');
  await until(() => !!row('free-a'));
  await go('/ai?session=free');
  await until(() => !!row('alternate'));
  expect(api.upsertAiSession).not.toHaveBeenCalled();
  expect(stream).not.toHaveBeenCalled();
});

it('rechecks a direct answer link when a just-saved sibling is absent from the cached session', async () => {
  history = [free];
  await open('/ai?session=free');
  history = [{ ...alternate(free), activeTip: 1, revision: 2 }];
  await go('/ai?session=free&answer=alternate');
  await until(() => !!row('alternate') && !client.isFetching());
  expect(row('free-a')).toBeNull();
  await type('回复刚到的版本');
  expect(send().disabled).toBe(false);
  await click(send());
  await until(() => stream.mock.calls.length === 1);
  expect(stream.mock.calls[0][0].sessionWrite?.continueFrom).toBe(2);
});

it('keeps a missing answer link from submitting against a different sibling', async () => {
  history = [alternate(free)];
  await open('/ai?session=free&answer=unavailable');
  await type('不要误发给其他版本');
  expect(send().disabled).toBe(true);
  expect(stream).not.toHaveBeenCalled();
  await click([...host.querySelectorAll('button')].find(item => item.textContent?.includes('找不到原回答'))!);
  await until(() => !send().disabled);
  expect(current.search).toBe('?session=free');
  expect(input().value).toBe('不要误发给其他版本');
  expect(stream).not.toHaveBeenCalled();
});

it.each([1, 2])('restores branch %i on back and keeps sibling attachments separate on forward', async original => {
  history = [alternate(free)];
  cloudState.setItem(libraryStorageKey('chat-tools-v1.free'), JSON.stringify({ search_book: true, calculator: true }));
  const image = 'data:image/png;base64,YQ==';
  function SeedImage() {
    const parts = useChatParts(draftKey(free.id), 'alternate');
    useLayoutEffect(() => { parts.update({ image }); }, []);
    return null;
  }
  await act(async () => root.render(<SeedImage />));
  const notice = (tip: number) => '/ai?session=free&message=free-q&answer=' + (tip === 1 ? 'free-a' : 'alternate');
  const visible = (tip: number) => !!row(tip === 1 ? 'free-a' : 'alternate') && !current.search.includes('message=');
  const check = (tip: number) => {
    expect(row(tip === 1 ? 'alternate' : 'free-a')).toBeNull();
    expect(!!get('img[alt="待发送的图片"]')).toBe(tip === 2);
  };
  await open(original === 1 ? notice(1) : '/ai?session=free');
  await until(() => visible(original));
  check(original);
  await go(notice(3 - original));
  await until(() => visible(3 - original));
  check(3 - original);
  const button = (label: string) => [...host.querySelectorAll('button')].find(item => item.textContent?.trim() === label)!;
  await click(button('选书'));
  await until(() => !!get('dialog[aria-label="选书"] label input'));
  await click(get('dialog[aria-label="选书"] label input'));
  await click(button('确认 · 1'));
  expect(get('.anx-composer-references').textContent).toContain(book.title);
  await move(-1);
  await until(() => visible(original));
  check(original);
  expect(get('.anx-composer-references')?.textContent ?? '').not.toContain(book.title);
  await move(1);
  await until(() => visible(3 - original));
  check(3 - original);
  await move(-1);
  await until(() => visible(original));
  check(original);
  expect(api.upsertAiSession).not.toHaveBeenCalled();
  await type('回到原分支提问');
  await click(send());
  await until(() => stream.mock.calls.length === 1);
  const request = stream.mock.calls[0][0];
  expect(request.sessionWrite?.continueFrom).toBe(original);
  expect(request.sendImage).toBe(original === 2);
  expect(request.grants).toContain('calculator');
  expect(request.searchBook).toBe(false);
  expect(request.otherBooks).toBeUndefined();
});

it('preserves a viewed sibling when a reconnect unmounts the page, then leaves it on the next main entry', async () => {
  history = [alternate(free)];
  seedLegacyTab(free.id);
  await open('/ai?session=free&message=free-q&answer=free-a');
  await until(() => !!row('free-a') && !current.search.includes('message='));
  await type('旧回答的下一问');
  const url = current.pathname + current.search;
  await act(async () => root.render(null));
  client.clear();
  await open(url);
  expect(row('free-a')).toBeTruthy();
  expect(row('alternate')).toBeNull();
  expect(input().value).toBe('旧回答的下一问');
  await go('/ai');
  await until(() => !get('[data-chat-row]') && !input().disabled);
  expect(row('free-a')).toBeNull();
  expect(api.upsertAiSession).not.toHaveBeenCalled();
  expect(stream).not.toHaveBeenCalled();
});

it.each(['switch', 'send'])('ends the historical preview on a deliberate %s action', async mode => {
  history = [alternate(free)];
  await open('/ai?session=free&message=free-q&answer=free-a');
  await until(() => !!row('free-a') && !current.search.includes('message='));
  expect(new URLSearchParams(current.search).get('answer')).toBe('free-a');
  if (mode === 'switch') {
    await change(get<HTMLSelectElement>('[aria-label="对话分支"]'), '2');
    await until(() => !!row('alternate'));
    expect(api.upsertAiSession).toHaveBeenCalledOnce();
    expect(stream).not.toHaveBeenCalled();
  } else {
    await type('沿这一版追问');
    await click(send());
    await until(() => stream.mock.calls.length === 1);
    expect(stream.mock.calls[0][0].sessionWrite?.continueFrom).toBe(1);
  }
  await until(() => !current.search.includes('answer='));
});

it('retries the first image question without the next draft image and moves that draft image only to its new answer', async () => {
  const picture = { sessionId: free.id, revision: 1, position: 0, part: 0 };
  const original: AiSession = {
    ...free, activeTip: 3, leaves: [3], messages: [
      { ...free.messages[0], images: [picture] }, free.messages[1],
      { id: 'later-q', role: 'user', content: '第二问' },
      { id: 'later-a', role: 'assistant', content: '第二答' },
    ],
  };
  history = [original];
  const image = 'data:image/png;base64,Ymx1ZQ==';
  function SeedImage() {
    const parts = useChatParts(draftKey(free.id));
    useLayoutEffect(() => { parts.update({ image }); }, []);
    return null;
  }
  await act(async () => root.render(<SeedImage />));
  vi.spyOn(window, 'confirm').mockReturnValue(true);
  stream.mockImplementationOnce(async (_request, handlers) => {
    history = [{ ...original, revision: 2, activeTip: 4, leaves: [3, 4], messages: [
      ...original.messages, { id: 'new-a', role: 'assistant', content: '重答首问', parent: 0 },
    ] }];
    handlers.onDone?.({ messageId: 'new-a', text: '重答首问', revision: 2, citations: [] });
  });
  const attached = () => get<HTMLImageElement>('img[alt="待发送的图片"]')?.src;
  await open('/ai?session=free');
  await type('下一问另有一张图');
  expect(attached()).toBe(image);
  await click(get('[data-chat-row="free-a"] [title="保留原回答，再生成一份"]'));
  await until(() => !!row('new-a') && !send().disabled);
  const request = stream.mock.calls[0][0];
  expect(request.retryMessageId).toBe('free-a');
  expect(request.messages).toEqual([{ role: 'user', content: free.messages[0].content }]);
  expect(request.sessionWrite).toBeUndefined();
  expect(JSON.stringify(request)).not.toContain('Ymx1ZQ==');
  expect(request.sendImage).toBe(true);
  expect(input().value).toBe('下一问另有一张图');
  expect(attached()).toBe(image);
  await change(get<HTMLSelectElement>('[aria-label="对话分支"]'), '3');
  await until(() => !!row('later-a') && !send().disabled);
  expect(input().value).toBe('下一问另有一张图');
  expect(attached()).toBeUndefined();
  await change(get<HTMLSelectElement>('[aria-label="对话分支"]'), '4');
  await until(() => !!row('new-a') && !send().disabled);
  expect(attached()).toBe(image);
  await click(send());
  await until(() => stream.mock.calls.length === 2);
  const next = stream.mock.calls[1][0];
  expect(next.sessionWrite?.continueFrom).toBe(4);
  expect(next.sessionWrite?.messages?.at(-1)?.upload).toBe('Ymx1ZQ==');
});

it('keeps book metadata chat usable without sending a null file version', async () => {
  vi.mocked(api.listBooks).mockResolvedValue({
    latestSeq: 1, books: [{ ...book, fileSha256: null, hasFile: false }],
  });
  await open('/ai?session=linked');
  await type('这里只讨论已有资料');
  await click(send());
  await until(() => stream.mock.calls.length === 1);
  expect(stream.mock.calls[0][0].fileSha256).toBeUndefined();
  expect(stream.mock.calls[0][0].currentCfi).toBeUndefined();
});

it('reads follow-ups only for the visible answer and keeps the entry and draft across a background title update', async () => {
  history = [alternate(linked), free];
  seedLegacyTab(free.id);
  const receipt = {
    sessionId: linked.id, submissionId: 'original', requestId: 'one', status: 'done' as const,
    canStop: false, seq: 3, unread: false, updatedAtMs: 8, questionId: 'linked-q', messageId: 'linked-a',
    assistance: { suggestions: ['第一版的追问'] },
  };
  vi.mocked(api.listAiTurns).mockResolvedValue({ turns: [
    receipt,
    { ...receipt, submissionId: 'another', messageId: 'alternate', assistance: { suggestions: ['另一版的追问'] } },
  ] });
  await open('/ai?session=linked&message=linked-q&answer=linked-a');
  await until(() => !!row('linked-a'));
  await type('我已有独立草稿');
  history = [{ ...history[0], revision: 2, title: '后台生成的新标题' }, free];
  await act(async () => { await client.invalidateQueries({ queryKey: ['aiSessions'] }); });
  await until(() => !!host.textContent?.includes('后台生成的新标题'));
  const followUp = get('[aria-label="本轮追问"] button');
  expect(followUp.textContent).toBe('第一版的追问');
  expect(host.textContent).not.toContain('另一版的追问');
  expect(input().value).toBe('我已有独立草稿');
  await click(followUp);
  expect(input().value).toBe('我已有独立草稿\n第一版的追问');
  expect(legacyTabId()).toBe('free');
  await go('/ai');
  await until(() => !get('[data-chat-row]') && !input().disabled);
  expect(input().value).toBe('');
  expect(get('[aria-label="本轮追问"]')).toBeNull();
  expect(stream).not.toHaveBeenCalled();
  expect(vi.mocked(fetch).mock.calls.every(([url]) => url === '/api/preferences/values/ai')).toBe(true);
});

it('starts a new independent draft from book history, permits explicit association, then returns to free chat', async () => {
  seedLegacyTab(library.id);
  cloudState.setItem(draftKey(''), '无书草稿');
  cloudState.setItem(draftKey('', book.bookKey), '这本书的草稿');
  await open('/ai?session=linked');
  expect(association().value).toBe('book');
  await fresh();
  expect(association().value).toBe('');
  expect(scope().value).toBe('general');
  expect(input().value).toBe('无书草稿');
  await change(association(), 'book');
  expect(input().value).toBe('这本书的草稿');
  expect(scope().value).toBe('whole_book');
  expect(legacyTabId()).toBe(library.id);
  await fresh();
  expect(scope().value).toBe('general');
  expect(association().value).toBe('');
  expect(input().value).toBe('无书草稿');
  await go('/ai');
  await until(() => !get('[data-chat-row]') && !input().disabled);
  expect(api.upsertAiSession).not.toHaveBeenCalled();
  expect(stream).not.toHaveBeenCalled();
});

it.each(['book', ''])('restores the scope and actual request of a %s draft when going back and forward', async key => {
  await open('/ai?session=');
  if (key) await change(association(), key);
  await type('第一稿');
  await fresh();
  if (!key) await change(association(), 'book');
  await type('第二稿');
  await move(-1);
  expect(input().value).toBe('第一稿');
  expect(association().value).toBe(key);
  expect(scope().value).toBe(key ? 'whole_book' : 'general');
  await move(1);
  expect(input().value).toBe('第二稿');
  expect(association().value).toBe(key ? '' : 'book');
  expect(scope().value).toBe(key ? 'general' : 'whole_book');
  await move(-1);
  expect(api.upsertAiSession).not.toHaveBeenCalled();
  await click(send());
  await until(() => stream.mock.calls.length === 1);
  const request = stream.mock.calls[0][0];
  expect(request.bookKey).toBe(key || undefined);
  expect(request.scope).toBe(key ? 'whole_book' : 'general');
  expect(request.sessionWrite?.scope).toBe(request.scope);
  expect(request.messages.at(-1)?.content).toBe('第一稿');
});

it.each(['notes', 'library'])('keeps an explicit %s draft scope on history navigation without carrying it to a new draft',
  async selected => {
    await open('/ai?session=');
    if (selected === 'notes') await change(association(), 'book');
    await change(scope(), selected);
    await fresh();
    expect(association().value).toBe('');
    expect(scope().value).toBe('general');
    await move(-1);
    expect(scope().value).toBe(selected);
    await move(1);
    expect(scope().value).toBe('general');
    expect(stream).not.toHaveBeenCalled();
  });

it('keeps a notes-only draft and its send scope after reading the book and navigating back', async () => {
  await open('/ai?session=');
  await change(association(), 'book');
  await change(scope(), 'notes');
  await type('只看笔记');
  expect(current.search).not.toContain('notes');
  expect(JSON.stringify(current.state)).not.toContain('只看笔记');
  await click(get('[title="打开阅读《合成书》"]'));
  expect(get('[data-reader-chat=""]').dataset.readerAnswer).toBeUndefined();
  expect(get('[data-reader-chat=""]').dataset.readerScope).toBe('notes');
  await move(-1);
  await until(() => !!input() && !input().disabled && !client.isFetching());
  expect(input().value).toBe('只看笔记');
  expect(association().value).toBe('book');
  expect(scope().value).toBe('notes');
  await click(send());
  await until(() => stream.mock.calls.length === 1);
  expect(stream.mock.calls[0][0]).toMatchObject({
    scope: 'notes', bookKey: 'book', sessionWrite: { scope: 'notes', bookKey: 'book' },
  });
});

it.each(['implicit', 'whole_book', 'library', 'general'])('hands the reader only a deliberate %s draft scope',
  async selected => {
    // The full-library chip replaces the book link unless a passage from
    // this edition still needs to show its source.
    function SeedPassage() {
      const parts = useChatParts(draftKey('', book.bookKey), undefined, book.fileSha256);
      useLayoutEffect(() => { parts.update({ quote: pendingQuote }); }, []);
      return null;
    }
    if (selected === 'library') await act(async () => root.render(<SeedPassage />));
    await open('/ai?session=');
    await change(association(), 'book');
    expect(scope().value).toBe('whole_book');
    if (selected === 'whole_book') await change(scope(), 'notes');
    if (selected !== 'implicit') await change(scope(), selected);
    await click(get('[title="打开阅读《合成书》"]'));
    const reader = get('[data-reader-chat=""]');
    expect(reader.dataset.readerAnswer).toBeUndefined();
    expect(reader.dataset.readerScope).toBe(selected === 'implicit' ? undefined : selected);
    expect(api.upsertAiSession).not.toHaveBeenCalled();
  });

it.each(['saved', 'historical'])('keeps the explicit %s branch when returning to its book without adopting the book as the main entry', async mode => {
  history = [alternate(linked), library];
  seedLegacyTab(library.id);
  await open('/ai?session=linked' + (mode === 'historical' ? '&message=linked-q&answer=linked-a' : ''));
  await until(() => !!row(mode === 'historical' ? 'linked-a' : 'alternate') && !current.search.includes('message='));
  await click(get('[title="打开阅读《合成书》"]'));
  expect(current.pathname).toBe('/read/book');
  expect(current.search).toContain('sha=edition');
  expect(current.state.aiPage).toBeTruthy();
  expect(get('[data-reader-chat="linked"]').textContent).toBe('book');
  expect(get('[data-reader-chat="linked"]').dataset.readerAnswer).toBe(mode === 'historical' ? 'linked-a' : 'alternate');
  expect(get('[data-reader-chat="linked"]').dataset.readerScope).toBeUndefined();
  expect(JSON.stringify(current.state)).not.toContain('linked-a');
  expect(legacyTabId()).toBe(library.id);
  expect(stream).not.toHaveBeenCalled();
});

it.each(['answer', 'question', 'different book', 'different location', 'second citation'])(
  'pins the original edition when opening a historical selection from the %s', async mode => {
    const selection = {
      bookKey: 'book', fileSha256: 'former-edition', locator: 'old-cfi', chapter: '原章节', text: '历史选文'.repeat(250),
    };
    const index = mode === 'second citation' ? 2 : 1;
    const citation = {
      index, bookKey: mode === 'different book' ? 'other' : 'book',
      bookTitle: '合成书', chapter: '原章节', locator: mode === 'different location' ? 'other-cfi' : 'old-cfi', excerpt: '历史选文',
    };
    history = [{ ...linked, messages: [
      { ...linked.messages[0], selection: mode === 'question' ? selection : undefined },
      { ...linked.messages[1], selection: mode === 'question' ? undefined : selection, citations: [citation] },
    ] }, free];
    seedLegacyTab(free.id);
    await open('/ai?session=linked');
    await click(get('[data-testid="ai-citation-' + index + '"]'));
    const original = mode === 'answer' || mode === 'question';
    expect(get('dialog blockquote').textContent).toBe(original ? selection.text : citation.excerpt);
    await click([...host.querySelectorAll('dialog button')].find(item => item.textContent === '从这里继续读') as HTMLElement);
    expect(current.pathname).toBe('/read/' + citation.bookKey);
    const query = new URLSearchParams(current.search);
    expect(query.get('cfi')).toBe(citation.locator);
    expect(query.get('sha')).toBe(original ? 'former-edition' : null);
    expect(legacyTabId()).toBe('free');
  },
);

it.each(['general', 'library', 'whole_book'])('adopts an accepted %s question only for an unlinked conversation', async selected => {
  seedLegacyTab(free.id);
  await open('/ai?session=linked');
  await fresh();
  if (selected === 'whole_book') await change(association(), 'book');
  else if (selected === 'library') await change(scope(), 'library');
  await type('这是另一条新问题');
  expect(legacyTabId()).toBe('free');
  expect(api.upsertAiSession).not.toHaveBeenCalled();
  await click(send());
  await until(() => stream.mock.calls.length === 1);
  const request = stream.mock.calls[0][0];
  expect(request.scope).toBe(selected);
  expect(request.bookKey).toBe(selected === 'whole_book' ? 'book' : undefined);
  expect(request.currentCfi).toBeUndefined();
  expect(request.chapterHref).toBeUndefined();
  expect(request.chapterText).toBeUndefined();
  expect(legacyTabId()).toBe('free');
  expect(api.upsertAiSession).toHaveBeenCalledOnce();
});

it('keeps a late acceptance out of the selected history and preserves the next draft', async () => {
  seedLegacyTab(free.id);
  let release!: () => void;
  const pending = new Promise<void>(resolve => { release = resolve; });
  vi.mocked(api.upsertAiSession).mockImplementationOnce(async (id, value) => {
    await pending;
    const saved = { ...value, id, revision: 1 } as AiSession;
    history = [saved, ...history];
    return { ok: true, session: saved, seq: 1 };
  });
  await open('/ai?session=');
  await type('先提交这条');
  await click(send());
  await until(() => vi.mocked(api.upsertAiSession).mock.calls.length === 1);
  await type('稍后再发送的新稿');
  await choose('library');
  expect(row('library-a')).toBeTruthy();
  await act(async () => { release(); await pending; });
  await until(() => stream.mock.calls.length === 1 && !client.isFetching());
  expect(legacyTabId()).toBe('free');
  expect(row('library-a')).toBeTruthy();
  expect(input().value).toBe('');
  await fresh();
  expect(input().value).toBe('稍后再发送的新稿');
  expect(stream.mock.calls[0][0].messages.at(-1)?.content).toBe('先提交这条');
});

it('places a pre-receipt follow-up in the newly accepted chat even when the page closed', async () => {
  let release!: () => void;
  const pending = new Promise<void>(resolve => { release = resolve; });
  const upsert = vi.mocked(api.upsertAiSession).getMockImplementation()!;
  vi.mocked(api.upsertAiSession).mockImplementationOnce(async (...args) => {
    await pending;
    return upsert(...args);
  });
  await open('/ai?session=');
  await type('首问');
  await click(send());
  await until(() => !!vi.mocked(api.upsertAiSession).mock.calls.length);
  const id = vi.mocked(api.upsertAiSession).mock.calls[0][0];
  await type('待发的新稿');
  await go('/read/book');
  await act(async () => { release(); await pending; });
  await until(() => stream.mock.calls.length === 1);
  await go('/ai?session=' + id);
  await until(() => !!input() && !input().disabled && !client.isFetching());
  expect(input().value).toBe('待发的新稿');
  await fresh();
  expect(input().value).toBe('');
  expect(stream).toHaveBeenCalledOnce();
});

it.each([
  ['link', '/ai?session=', '', '', '', 'book'],
  ['unlink', '/ai?session=&book=book', '', 'book', '', ''],
  ['history', '/ai?session=linked', 'linked', '', 'free', ''],
  ['new', '/ai?session=linked', 'linked', '', '', ''],
] as const)('switches the editor immediately on %s before the router has committed', async (action, url, id, key, next, nextKey) => {
  const first = draftKey(id, key);
  const second = draftKey(next, nextKey);
  cloudState.setItem(first, '原来的草稿');
  cloudState.setItem(second, '目标草稿');
  await open(url);
  const previous = current.key;
  expect(input().value).toBe('原来的草稿');
  const release = holdNavigation();
  try {
    if (action === 'history') await choose(next);
    else if (action === 'new') await fresh();
    else await change(association(), nextKey);
    expect(current.key).toBe(previous);
    expect(input().value).toBe('目标草稿');
    await type('立即补写');
    expect(cloudState.getItem(first)).toBe('原来的草稿');
    expect(cloudState.getItem(second)).toBe('立即补写');
  } finally {
    await act(async () => release());
  }
  await until(() => current.key !== previous);
  expect(input().value).toBe('立即补写');
  expect(association().value).toBe(nextKey);
  expect(scope().value).toBe(nextKey ? 'whole_book' : 'general');
  expect(stream).not.toHaveBeenCalled();
});

it.each(['choose', 'new', 'accepted'])(
  'keeps the session list reopened during %s until Back or an explicit link takes over', async action => {
    // The app renders Routes with an explicit location during reader
    // transitions. This also reports POP for ordinary in-page replacements.
    vi.spyOn(theme, 'useAnxTheme').mockReturnValue({
      prefs: {}, tokens: {}, reduceMotion: true,
    } as ReturnType<typeof theme.useAnxTheme>);
    seedLegacyTab('library');
    const url = action === 'accepted' ? '/ai?session=' : '/ai?session=linked';
    const list = () => get('aside');
    const show = () => click(get('[aria-label="会话列表"]'));
    const release = holdNavigation('origin');
    window.history.replaceState({ key: 'origin', idx: 0, usr: null }, '', url);
    try {
      await act(async () => root.render(
        <QueryClientProvider client={client}>
          <BrowserRouter><ReaderRoutes><Route path="/ai" element={<Page />} /></ReaderRoutes></BrowserRouter>
        </QueryClientProvider>,
      ));
      await until(() => !!get('[data-chat-session="free"] button') && !client.isFetching());
      if (action === 'choose' || action === 'new') {
        await show();
        if (action === 'choose') await choose('free');
        else await fresh();
        expect(list().classList.contains('hidden')).toBe(true);
      } else if (action === 'accepted') {
        await type('首问');
        await click(send());
        await until(() => stream.mock.calls.length === 1);
      }
      expect(current.key).toBe('origin');
      expect(window.location.search).toBe('?session=' + (action === 'choose' ? 'free' : action === 'new' ? '' : stream.mock.calls[0][0].sessionId));
      await show();
      expect(list().classList.contains('hidden')).toBe(false);
    } finally {
      await act(async () => release());
    }
    await until(() => current.key !== 'origin');
    expect(list().classList.contains('hidden')).toBe(false);
    await browserMove(-1);
    expect(current.key).toBe('origin');
    expect(list().classList.contains('hidden')).toBe(true);
  },
);

it('preserves three drafts through two immediate choices and two Back and Forward steps', async () => {
  for (const id of ['linked', 'free', 'library']) cloudState.setItem(draftKey(id), id + ' old');
  await open('/ai?session=linked');
  const release = holdNavigation();
  try {
    await choose('free');
    expect(input().value).toBe('free old');
    await type('free edited');
    await choose('library');
    expect(input().value).toBe('library old');
    await type('library edited');
  } finally {
    await act(async () => release());
  }
  await until(() => current.search === '?session=library');
  expect(input().value).toBe('library edited');
  for (const [direction, id, text] of [
    [-1, 'free', 'free edited'], [-1, 'linked', 'linked old'],
    [1, 'free', 'free edited'], [1, 'library', 'library edited'],
  ] as const) {
    await move(direction);
    expect(current.search).toBe('?session=' + id);
    expect(row(id + '-a')).toBeTruthy();
    expect(input().value).toBe(text);
  }
  expect(stream).not.toHaveBeenCalled();
});

it.each([
  ['memory', 'history'], ['browser', 'history'], ['memory', 'new'], ['browser', 'new'],
])('Back cancels an uncommitted %s %s switch before sending', async (router, action) => {
  const browser = router === 'browser';
  const step = browser ? browserMove : move;
  const next = action === 'history' ? 'free' : '';
  cloudState.setItem(draftKey('linked'), 'A');
  cloudState.setItem(draftKey(next), 'B');
  await open('/ai?session=linked', browser);
  const previous = current.key;
  const release = holdNavigation();
  try {
    if (next) await choose(next);
    else await fresh();
    expect(input().value).toBe('B');
    await type('B2');
    if (browser) expect(window.location.search).toBe('?session=' + next);
    await click(get('[aria-label="会话列表"]'));
    expect(get('aside').classList.contains('hidden')).toBe(false);
    await step(-1);
  } finally {
    await act(async () => release());
  }
  if (browser) expect(window.location.search).toBe('?session=linked');
  expect(current.key).toBe(previous);
  expect(current.search).toBe('?session=linked');
  expect(get('aside').classList.contains('hidden')).toBe(true);
  expect(row('linked-a')).toBeTruthy();
  expect(row('free-a')).toBeNull();
  expect(input().value).toBe('A');
  await type('A2');
  expect(cloudState.getItem(draftKey('linked'))).toBe('A2');
  expect(cloudState.getItem(draftKey(next))).toBe('B2');
  // Send immediately after native Back. Also exercise revisiting the
  // canceled target and returning again in the memory router.
  if (!browser) {
    await step(1);
    expect(input().value).toBe('B2');
    await step(-1);
    expect(input().value).toBe('A2');
  }
  await click(send());
  await until(() => stream.mock.calls.length === 1);
  expect(stream.mock.calls[0][0]).toMatchObject({ sessionId: 'linked', bookKey: book.bookKey, scope: 'whole_book' });
  expect(stream.mock.calls[0][0].messages.at(-1)?.content).toBe('A2');
  expect(cloudState.getItem(draftKey(next))).toBe('B2');
});

it.each(['memory', 'browser'])('Back cancels an uncommitted %s first acceptance without moving the next draft', async router => {
  const browser = router === 'browser';
  const step = browser ? browserMove : move;
  await open('/ai?session=&book=book', browser);
  let finish!: () => void;
  const generating = new Promise<void>(resolve => { finish = resolve; });
  stream.mockImplementationOnce(async () => { await generating; });
  const release = holdNavigation();
  try {
    await type('已提交的第一问');
    await click(send());
    await until(() => stream.mock.calls.length === 1 && input().value === '');
    const id = stream.mock.calls[0][0].sessionId!;
    if (browser) expect(window.location.search).toBe('?session=' + id);
    await type('这句属于新建的会话');
    await click(get('[aria-label="会话列表"]'));
    expect(get('aside').classList.contains('hidden')).toBe(false);
    await step(-1);
    await act(async () => release());
    expect(current.search).toBe('?session=&book=book');
    expect(get('aside').classList.contains('hidden')).toBe(true);
    expect(input().value).toBe('');
    expect(send().disabled).toBe(true);
    await type('这句属于另一个新稿');
    expect(send().disabled).toBe(false);
    expect(cloudState.getItem(draftKey('', book.bookKey))).toBe('这句属于另一个新稿');
    expect(cloudState.getItem(draftKey(id))).toBe('这句属于新建的会话');
    await step(1);
    await until(() => current.search === '?session=' + id && !client.isFetching());
    expect(input().value).toBe('这句属于新建的会话');
    expect(stream).toHaveBeenCalledOnce();
  } finally {
    await act(async () => { release(); finish(); await generating; });
  }
});

it.each(['', 'book'])('writes the next %s question to the accepted conversation before its route commits', async key => {
  await open('/ai?session=' + (key ? '&book=book' : ''));
  let finish!: () => void;
  const generating = new Promise<void>(resolve => { finish = resolve; });
  stream.mockImplementationOnce(async () => { await generating; });
  const releaseRoute = holdNavigation();
  try {
    await type('已提交的第一问');
    await click(send());
    await until(() => stream.mock.calls.length === 1 && input().value === '');
    const id = stream.mock.calls[0][0].sessionId!;
    expect(current.search).not.toContain(id);
    await type('回答中马上写下的第二问');
    expect(input().value).toBe('回答中马上写下的第二问');
    await act(async () => releaseRoute());
    await until(() => current.search.includes(id));
    expect(input().value).toBe('回答中马上写下的第二问');
    expect(cloudState.getItem(draftKey(id))).toBe('回答中马上写下的第二问');
    expect(cloudState.getItem(draftKey('', key))).toBeNull();
    expect(stream).toHaveBeenCalledOnce();
  } finally {
    await act(async () => { releaseRoute(); finish(); await generating; });
  }
});

it.each(['', 'book'])('consumes only the submitted image and keeps the in-flight follow-up for a new %s chat', async key => {
  seedLegacyTab(library.id);
  const image = 'data:image/png;base64,YQ==';
  function SeedImage() {
    const parts = useChatParts(draftKey('', key), undefined, key ? book.fileSha256 : undefined);
    useLayoutEffect(() => { parts.update({ image }); }, []);
    return null;
  }
  await act(async () => root.render(<SeedImage />));
  await open('/ai?session=' + (key ? '&book=book' : ''));
  expect(get('img[alt="待发送的图片"]')).toBeTruthy();
  let release!: () => void;
  const waiting = new Promise<void>(resolve => { release = resolve; });
  vi.mocked(api.upsertAiSession).mockImplementationOnce(async (id, value) => {
    await waiting;
    const saved = { ...value, id, revision: 1 } as AiSession;
    history = [saved, ...history];
    return { ok: true, session: saved, seq: 1 };
  });
  await type('这次提交附图');
  await click(send());
  await until(() => vi.mocked(api.upsertAiSession).mock.calls.length === 1);
  await type('下一问没有附图');
  await act(async () => { release(); await waiting; });
  await until(() => stream.mock.calls.length === 1 && !!send() && !client.isFetching());
  const request = stream.mock.calls[0][0];
  expect(request.sendImage).toBe(true);
  expect(request.messages.at(-1)?.content).toBe('这次提交附图');
  expect(input().value).toBe('下一问没有附图');
  expect(get('img[alt="待发送的图片"]')).toBeNull();
  expect(legacyTabId()).toBe(library.id);
  expect(new URLSearchParams(current.search).get('session')).toBe(request.sessionId);
});

it('does not let a stale history response take the user out of a deliberate new draft', async () => {
  seedLegacyTab(free.id);
  let release!: (value: {sessions: AiSession[]}) => void;
  vi.mocked(api.listAiSessions).mockImplementationOnce(() => new Promise(resolve => { release = resolve; }));
  await act(async () => root.render(
    <QueryClientProvider client={client}><MemoryRouter initialEntries={['/ai']}><Page /></MemoryRouter></QueryClientProvider>,
  ));
  expect(input().disabled).toBe(false);
  await type('我决定先问别的');
  await act(async () => release({ sessions: history }));
  await until(() => !client.isFetching());
  expect(input().value).toBe('我决定先问别的');
  expect(association().disabled).toBe(false);
  expect(row('free-a')).toBeNull();
  expect(legacyTabId()).toBe('free');
  expect(stream).not.toHaveBeenCalled();
});

const pendingQuote = {
  text: '下一问的原文', cfi: 'next-cfi', chapter: '第九章', href: 'chapter-9.xhtml', currentCfi: 'page-nine',
};
function SeedSelection() {
  const parts = useChatParts(draftKey(linked.id), undefined, book.fileSha256);
  useLayoutEffect(() => { parts.update({ quote: pendingQuote }); }, []);
  return null;
}

it.each(['send', 'retry', 'edit', 'remove quote', 'different edition'])(
  'uses the matching selection and locator for %s without borrowing the next question', async mode => {
    const selection = { text: '历史中的原文', locator: 'old-cfi', chapter: '第三章',
      bookKey: 'book', fileSha256: mode === 'different edition' ? 'former-edition' : 'edition' };
    const readingOrigin = {
      bookKey: selection.bookKey, fileSha256: selection.fileSha256, scope: 'whole_book',
      currentCfi: 'page-three', chapterTitle: '第三章', chapterHref: 'chapter-3.xhtml',
    };
    history = [{ ...linked, messages: [
      { ...linked.messages[0], content: '「历史中的原文」\n原问题', selection, readingOrigin }, linked.messages[1],
    ] }, free];
    cloudState.setItem(libraryStorageKey('tool-defaults-v1'), JSON.stringify({ current_chapter_content: true }));
    seedLegacyTab(free.id);
    await act(async () => root.render(<SeedSelection />));
    await open('/ai?session=linked');
    await type('下一问的内容');
    expect(get('[aria-label="本轮选文"]').textContent).toContain(pendingQuote.chapter);
    if (mode === 'send') await click(send());
    else if (mode === 'retry') {
      vi.spyOn(window, 'confirm').mockReturnValue(true);
      await click(get('[title="保留原回答，再生成一份"]'));
    } else {
      await click(get('[aria-label="编辑并重发"]'));
      const editor = get<HTMLTextAreaElement>('dialog textarea');
      await type(mode === 'remove quote' ? '独立的新问题' : '「历史中的原文」\n换一种问法', editor);
      await click([...host.querySelectorAll('dialog button')].find(item => item.textContent === '发送到新分支') as HTMLElement);
    }
    await until(() => stream.mock.calls.length === 1);
    const request = stream.mock.calls[0][0];
    if (mode === 'send') {
      expect(request).toMatchObject({
        selectedText: pendingQuote.text, selectedCfi: pendingQuote.cfi, selectedChapter: pendingQuote.chapter,
        currentCfi: pendingQuote.currentCfi, chapterHref: pendingQuote.href, chapterTitle: pendingQuote.chapter,
      });
      expect(get('[aria-label="本轮选文"]')).toBeNull();
    } else {
      expect(input().value).toBe('下一问的内容');
      expect(get('[aria-label="本轮选文"]').textContent).toContain(pendingQuote.text);
      expect(request.selectedText).toBe(mode === 'edit' ? selection.text : undefined);
      expect(request.selectedCfi).toBe(mode === 'edit' ? selection.locator : undefined);
      expect(request.selectedChapter).toBe(mode === 'edit' ? selection.chapter : undefined);
      expect(request.currentCfi).toBe(mode === 'different edition' ? undefined : readingOrigin.currentCfi);
      expect(request.chapterHref).toBe(mode === 'different edition' ? undefined : readingOrigin.chapterHref);
      expect(request.chapterTitle).toBe(mode === 'different edition' ? undefined : readingOrigin.chapterTitle);
      expect(request.messages.at(-1)?.content).not.toContain(pendingQuote.text);
    }
    expect(request.chapterText).toBeUndefined();
    expect(request.pdfImagePage).toBeUndefined();
    expect(request.grants).not.toContain('current_chapter_content');
    expect(legacyTabId()).toBe('free');
  },
);

it.each(['legacy', 'wrong book', 'replaced edition', 'PDF on another page'])(
  'never fills an old question from another chapter or a previous PDF attachment, %s', async mode => {
    const readingOrigin = mode === 'legacy' ? undefined : {
      bookKey: mode === 'wrong book' ? 'different' : book.bookKey,
      fileSha256: mode === 'replaced edition' ? 'previous' : 'edition', scope: 'whole_book',
      currentCfi: 'epubcfi(/6/4)', chapterTitle: '第 2 页', pdfImagePage: 8,
    };
    history = [{ ...linked, messages: [{ ...linked.messages[0], readingOrigin }, linked.messages[1]] }];
    vi.mocked(api.listBooks).mockResolvedValue({ books: [{ ...book, format: 'pdf' }], latestSeq: 1 });
    await act(async () => root.render(<SeedSelection />));
    await open('/ai?session=linked');
    await type('留给下一问');
    const confirm = vi.spyOn(window, 'confirm').mockReturnValue(true);
    await click(get('[title="保留原回答，再生成一份"]'));
    if (readingOrigin) expect(confirm).toHaveBeenCalledWith(expect.stringContaining('第 8 页原图不会再次发送'));
    else expect(confirm).not.toHaveBeenCalled();
    await until(() => stream.mock.calls.length === 1);
    const request = stream.mock.calls[0][0];
    expect(request.currentCfi).toBe(mode === 'PDF on another page' ? readingOrigin!.currentCfi : undefined);
    expect(request.chapterText).toBeUndefined();
    expect(request.pdfImagePage).toBeUndefined();
    expect(request.selectedCfi).toBeUndefined();
    expect(request.sendImage).toBe(false);
    expect(input().value).toBe('留给下一问');
    expect(get('[aria-label="本轮选文"]').textContent).toContain(pendingQuote.chapter);
  },
);

it('opens a matching answer from the current session list and keeps only the historical branch in the URL', async () => {
  history = [alternate(free)];
  await open('/ai?session=free');
  expect(row('alternate')).toBeTruthy();
  const search = get<HTMLInputElement>('[aria-label="搜索对话记录"]');
  await act(async () => {
    Object.getOwnPropertyDescriptor(HTMLInputElement.prototype, 'value')!.set!.call(search, '回答 free');
    search.dispatchEvent(new Event('input', { bubbles: true }));
  });
  await click(get('[data-chat-match="free-a"]'));
  await until(() => !!row('free-a') && current.search === '?session=free&answer=free-a');
  expect(row('alternate')).toBeNull();
  expect(api.upsertAiSession).not.toHaveBeenCalled();
  expect(stream).not.toHaveBeenCalled();
});

it.each(['send', 'retry', 'edit', 'change quote'])('keeps multi-passage provenance on the correct global chat branch for %s', async mode => {
  const selections = ['旧选文甲', '旧选文乙'].map((text, i) => ({
    bookKey: 'book', fileSha256: 'edition', text, locator: 'old-' + i, chapter: '第' + i + '章',
  }));
  const prefix = '> 【固定引用】\n> 参考资料\n\n「旧选文甲」\n「旧选文乙」\n';
  const drafts = [pendingQuote, { ...pendingQuote, text: '新选文第二段', cfi: 'next-2' }];
  function SeedGroup() {
    const parts = useChatParts(draftKey(linked.id), undefined, book.fileSha256);
    useLayoutEffect(() => { parts.update({ quote: drafts }); }, []);
    return null;
  }
  history = [{ ...linked, messages: [
    { ...linked.messages[0], content: prefix + '原问题', selections },
    { ...linked.messages[1], selections },
  ] }, free];
  await act(async () => root.render(<SeedGroup />));
  await open('/ai?session=linked');
  await type('下一问的内容');
  if (mode === 'send') await click(send());
  else if (mode === 'retry') {
    vi.spyOn(window, 'confirm').mockReturnValue(true);
    await click(get('[title="保留原回答，再生成一份"]'));
  } else {
    await click(get('[aria-label="编辑并重发"]'));
    await type((mode === 'change quote' ? prefix.replace('旧选文乙', '修改选文') : prefix) + '换问法',
      get<HTMLTextAreaElement>('dialog textarea'));
    await click([...host.querySelectorAll('dialog button')].find(item => item.textContent === '发送到新分支') as HTMLElement);
  }
  await until(() => stream.mock.calls.length === 1);
  const request = stream.mock.calls[0][0];
  expect(request.selectedText).toBeUndefined();
  if (mode === 'send') {
    expect(request.selections?.map(q => q.locator)).toEqual(drafts.map(q => q.cfi));
    expect(request.messages.at(-1)?.content).toBe('「下一问的原文」\n「新选文第二段」\n下一问的内容');
  } else {
    expect(request.selections).toEqual(mode === 'edit' ? selections : undefined);
    expect(request.messages.at(-1)?.content).not.toContain('下一问');
    expect(input().value).toBe('下一问的内容');
    expect([...host.querySelectorAll('.anx-selection-text')].map(e => e.textContent)).toEqual(drafts.map(q => q.text));
  }
});

it.each([1, 2])('opens an independent free draft with %i selected search passages, preserves prior copies and waits for send', async count => {
  const sources = ['甲', '乙', '丙'].map((name, i) => ({
    bookKey: 'book-' + name, fileSha256: 'sha-' + name, title: '海边' + name, entityKey: 'chunk-' + i,
    format: i === 1 ? 'pdf' : i === 2 ? 'mobi' : 'epub', entityType: 'passage' as const, chapter: '章节' + i,
    locator: i === 1 ? 'epubcfi(/6/6)' : i === 2 ? '' : 'chapter-' + i + '.xhtml', anchor: 'original-' + i,
    snippet: { pre: '', match: '海', post: '' }, matchOffset: 4, searchOffset: 0,
    searchText: '海' + name + '的原文'.repeat(140) + '末字', preview: '绝不发送海' + name + '原文所在整块',
    sectionIndex: i, sectionTotal: 7, rank: 0, pdfRevision: i === 1 ? 'ocr-v4' : undefined,
  }));
  vi.spyOn(api, 'semanticStatus').mockResolvedValue({
    runtime: false, selected: 'off', books: 0, failed: 0, paused: false, running: false, models: [],
  });
  vi.spyOn(api, 'searchLibrary').mockResolvedValue({ query: '海', scope: 'all', count: 4,
    hits: [...sources, { ...sources[0], entityType: 'note', entityKey: 'note' }],
    status: { totalBooks: 3, indexedBooks: 3, totalPassages: 3, lastIndexedAtMs: 1 } });
  vi.spyOn(api, 'previewSearchEpub').mockResolvedValue({
    cfi: 'epubcfi(/6/2!/4/2:5)', before: '', after: '', hasEarlier: false, hasLater: false,
  });
  await open('/ai?session=');
  await type('自由会话的旧稿');
  await go('/search');
  const boxes = () => [...host.querySelectorAll<HTMLInputElement>('input[type=checkbox]')];
  await until(() => boxes().length === 3);
  for (const box of boxes()) await click(box);
  const together = [...host.querySelectorAll('button')].find(b => b.textContent === '一起问 AI · 3')!;
  expect(host.querySelector('details blockquote')?.textContent).toBe(sources[0].searchText);
  await click(together);
  await until(() => !!input() && !input().disabled && !client.isFetching());
  expect(current.search).toBe('?session=');
  expect(JSON.stringify(current.state)).not.toContain('末字');
  expect(input().value).toBe('');
  expect(host.textContent).toContain('自由会话的旧稿');
  expect(host.textContent).toContain('《海边甲》');
  expect(scope().value).toBe('general');
  if (count === 2) {
    await change(scope(), 'library');
    expect(scope().value).toBe('library');
    expect(host.querySelectorAll('.anx-composer-selection')).toHaveLength(3);
    await change(scope(), 'general');
    expect(scope().value).toBe('general');
    expect(input().value).toBe('');
  }
  await click(get('[aria-label="返回选文 1/3原文"]'));
  expect(host.querySelector('dialog blockquote')?.textContent).toBe(sources[0].searchText);
  await click([...host.querySelectorAll<HTMLButtonElement>('dialog button')].find(b => b.textContent === '关闭')!);
  await click(get('[aria-label="移除选文 3/3"]'));
  if (count === 1) await click(get('[aria-label="移除选文 2/2"]'));
  expect(stream).not.toHaveBeenCalled();
  await type('对照分析');
  await click(send());
  await until(() => !!stream.mock.calls.length);
  const sent = stream.mock.calls[0][0];
  expect(sent.bookKey).toBeUndefined();
  expect(sent.fileSha256).toBeUndefined();
  expect(sent.scope).toBe('general');
  expect(sent.otherBooks).toBeUndefined();
  expect(sent.searchBook).toBeFalsy();
  expect(sent.searchNotes).toBeFalsy();
  expect(sent.chapterText).toBeUndefined();
  expect(sent.selectedText).toBeUndefined();
  expect(sent.selections).toHaveLength(count);
  const content = sources.slice(0, count).map(s => '「' + s.searchText + '」').join('\n') + '\n对照分析';
  expect(sent.messages.at(-1)?.content).toBe(content);
  expect(JSON.stringify(sent)).not.toContain('绝不发送');
  for (const [i, source] of sources.slice(0, count).entries()) expect(sent.selections?.[i]).toMatchObject({
    bookKey: source.bookKey, bookTitle: source.title, fileSha256: source.fileSha256,
    text: source.searchText, chapter: source.chapter, locator: source.locator,
    match: '海', matchOffset: 0, entityKey: source.entityKey, anchor: source.anchor,
    pdfRevision: source.pdfRevision,
  });
  const historical = { id: 'answered', role: 'user' as const, content, selections: sent.selections };
  expect(selectionPayload([], '', undefined, { source: historical, content: content + '？' }))
    .toEqual({ selections: sent.selections });
  expect(selectionPayload([], '', undefined, { source: historical, content: content.slice(1) })).toEqual({});
  expect(cloudState.getItem(draftKey(''))).toBe('自由会话的旧稿');
});

it.each(['return', 'cancel', 'deleted', 'changed URL'])(
  'inspects an archived tool match without disturbing the current branch or draft on %s', async mode => {
    vi.spyOn(theme, 'useAnxTheme').mockReturnValue({
      prefs: {}, tokens: {}, reduceMotion: true,
    } as ReturnType<typeof theme.useAnxTheme>);
    const hit = {
      kind: 'chat' as const, title: '旧书讨论', archived: true, sessionId: 'linked', bookKey: 'book', revision: 1,
      messageId: 'linked-a', answerId: 'linked-a', role: 'assistant' as const, turn: 1, version: 1,
      start: 5, end: 7,
    };
    const source: AiSession = { ...free, messages: [free.messages[0], {
      ...free.messages[1], toolSteps: [{ name: 'search_chat_messages', status: 'success', total: 1, returned: 1, details: [hit] }],
    }] };
    const archived = alternate({ ...linked, archived: true, revision: 3, messages: [
      linked.messages[0], { ...linked.messages[1], content: '原文、再看原文' },
    ] });
    history = mode === 'deleted' ? [source] : [source, archived];
    const restore = draftKey('linked');
    cloudState.setItem(restore, '目标对话的草稿');
    window.history.replaceState({ key: 'origin', idx: 0, usr: null }, '', '/ai?session=free');
    await act(async () => root.render(
      <QueryClientProvider client={client}>
        <BrowserRouter><ReaderRoutes><Route path="/ai" element={<Page />} /></ReaderRoutes></BrowserRouter>
      </QueryClientProvider>,
    ));
    const disclosure = () => get<HTMLDetailsElement>('details[aria-label="工具过程"]');
    await until(() => !!disclosure() && !!input() && !input().disabled && !client.isFetching());
    const original = input();
    await type('留在原对话');
    expect(disclosure().open).toBe(false);
    expect(disclosure().querySelector('details')).toBeNull();
    expect(disclosure().querySelector('summary')?.textContent).toContain('已查对话正文');
    expect(current.search).toBe('?session=free');
    await click(disclosure().querySelector('summary')!);
    const link = disclosure().querySelector('a')!;
    expect(link.textContent).toContain('旧书讨论 · 已归档 · 第 1 轮 · 回答 v1');
    expect(link.search).toBe('?session=linked&message=linked-a&answer=linked-a&hitStart=5&hitEnd=7');
    await click(link);
    const page = () => get<HTMLDialogElement>('dialog[aria-label="历史对话"]');
    await until(() => !!page() && !client.isFetching() && !page().textContent?.includes('正在核对'));
    expect(input()).toBe(original);
    expect(JSON.stringify(window.history.state)).not.toMatch(/旧书讨论|原文、再看|留在原对话/);
    if (mode === 'changed URL') {
      await act(async () => {
        window.history.replaceState(window.history.state, '', '/ai?session=linked&message=alternate');
        window.dispatchEvent(new PopStateEvent('popstate', { state: window.history.state }));
      });
    }
    if (mode === 'deleted' || mode === 'changed URL') {
      expect(page().textContent).toContain('未能核对这条消息的位置');
      expect(page().textContent).not.toContain('另一版');
      expect(page().querySelector('[data-chat-row]')).toBeNull();
    } else {
      expect(page().querySelector('[aria-current=true]')?.getAttribute('data-chat-row')).toBe('linked-a');
      expect(page().textContent).toContain('原文、再看原文');
      expect(page().textContent).not.toContain('另一版');
    }
    expect(page().querySelector('textarea')).toBeNull();
    if (mode === 'cancel') {
      await act(async () => { page().dispatchEvent(new Event('cancel', { cancelable: true })); });
    } else await click(page().querySelector('button')!);
    await until(() => !page() && window.location.search === '?session=free');
    expect(disclosure().open).toBe(true);
    expect(input()).toBe(original);
    expect(input().value).toBe('留在原对话');
    expect(cloudState.getItem(restore)).toBe('目标对话的草稿');
    expect(stream).not.toHaveBeenCalled();
    expect(api.upsertAiSession).not.toHaveBeenCalled();
  },
);
