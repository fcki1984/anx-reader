import { act, startTransition, useState } from 'react';
import { createRoot, type Root } from 'react-dom/client';
import { MemoryRouter, useLocation, useNavigate, type NavigateFunction } from 'react-router-dom';
import { QueryClient, QueryClientProvider } from '@tanstack/react-query';
import { afterEach, beforeEach, expect, it, vi } from 'vitest';
import { viewTurn } from '../api/aiTurns';
import { forgetChatParts, type DraftQuote } from '../api/chatDraftParts';
import { api, libraryStorageKey } from '../api/client';
import { cloudState, resetCloudState } from '../api/cloudState';
import type { AiSession, AiTurn, CloudServicesConfig } from '../api/types';
import { InBookAiPanel } from '../reader/InBookAiPanel';
import { ReadingVisitContext, useReadingSlot, useReadingVisit } from '../reader/readingVisit';
import { useReaderTurns } from '../reader/useReaderTurns';
import { mockChatSubmission } from './mockChatSubmission';

const me = { deviceId: 'device', libraryId: 'library', generation: 'gen', latestSeq: 1,
  deviceName: 'browser', platform: 'web' };
const selection = { bookKey: 'book', fileSha256: 'edition', locator: 'epubcfi(/6/2:5)',
  chapter: '原章节', text: '一段选文'.repeat(140) };
const origin = { bookKey: 'book', fileSha256: 'edition', scope: 'current_chapter',
  currentCfi: 'epubcfi(/6/2)', chapterHref: 'old.xhtml', chapterTitle: selection.chapter };
const a: AiSession = {
  id: 'one', title: '旧话题', bookKey: 'book', scope: 'current_chapter', revision: 1,
  activeTip: 2, leaves: [1, 2],
  messages: [
    { id: 'q', role: 'user', content: '「' + selection.text + '」\n解释', readingOrigin: origin, selection },
    { id: 'first', role: 'assistant', content: '第一份回答', selection },
    { id: 'second', role: 'assistant', content: '第二份回答', parent: 0, selection },
  ],
};
const b: AiSession = {
  id: 'two', title: '另一个话题', bookKey: 'book', revision: 2, activeTip: 1,
  messages: [{ id: 'other', role: 'user', content: '新问题' }, { id: 'answer', role: 'assistant', content: '新答案' }],
};
const turn: AiTurn = { sessionId: a.id, bookKey: 'book', submissionId: 'original', requestId: 'one',
  status: 'done', canStop: false, seq: 3, unread: false, updatedAtMs: 8, questionId: 'q', messageId: 'first' };
const { showModal, close } = HTMLDialogElement.prototype;
const { scrollIntoView } = Element.prototype;
let root: Root, client: QueryClient, navigate: NavigateFunction, rows: AiSession[];
let open: (panel: string) => void, pause: (value: boolean) => void, ask: (quote?: string) => void;
let collect: (passages?: DraftQuote[]) => void;
const jumpToLocator = vi.fn();
let anchor = selection;
let page = origin.currentCfi;
let href: string | undefined = origin.chapterHref;
const chapter = vi.fn(async () => '选中章节内容');
const saveThought = vi.fn(async () => {});
function Reader() {
  const [panel, setPanel] = useState('ai');
  const [quote, setQuote] = useState<string>();
  open = setPanel;
  ask = setQuote;
  const [collected, setCollected] = useState<DraftQuote[]>();
  collect = setCollected;
  const { focus, initialSession, readingVisit } = useReaderTurns(
    'book', panel, [], () => setPanel('ai'), () => {}, undefined, 'edition',
  );
  return panel === 'ai' ? <InBookAiPanel bookKey="book" bookTitle="合成书" fileSha256="edition"
    initialSession={initialSession} readingVisit={readingVisit} focusTurn={focus}
    currentCfi="epubcfi(/6/20)" chapterTitle="已翻页" chapterHref="new.xhtml"
    initialQuotes={collected} initialQuote={quote} initialQuoteCfi={anchor.locator} initialQuoteChapter={anchor.chapter}
    initialQuoteHref={href} initialQuotePosition={page} onQuoteReady={() => { setQuote(undefined); setCollected(undefined); }}
    getChapterText={chapter} onSaveAsThought={saveThought} onClose={() => open('')} onJumpToLocator={jumpToLocator} /> : null;
}
function Host() {
  const [paused, setPaused] = useState(false);
  pause = setPaused;
  navigate = useNavigate();
  const { pathname } = useLocation();
  const slot = useReadingSlot(paused ? undefined : me, false);
  return <ReadingVisitContext.Provider value={slot}>
    {!paused && pathname === '/read/book' && <Reader />}
  </ReadingVisitContext.Provider>;
}

const picker = () => document.querySelector<HTMLSelectElement>('select[aria-label="本书对话"]');
const input = () => document.querySelector<HTMLTextAreaElement>('[data-testid="inbook-ai-input"]')!;
const send = () => document.querySelector<HTMLButtonElement>('[data-testid="inbook-ai-send-btn"]')!;
const quote = () => document.querySelector('.anx-selection-text')?.textContent;
const button = (text: string) => [...document.querySelectorAll('button')].find(t => t.textContent?.includes(text))!;
const select = (value: string) => act(async () => {
  picker()!.value = value;
  picker()!.dispatchEvent(new Event('change', { bubbles: true }));
});
const write = (value: string) => act(async () => {
  Object.getOwnPropertyDescriptor(HTMLTextAreaElement.prototype, 'value')!.set!.call(input(), value);
  input().dispatchEvent(new Event('input', { bubbles: true }));
});
async function until(test: () => boolean) {
  for (let i = 0; i < 80 && !test(); i++) await act(async () => {
    await new Promise(resolve => setTimeout(resolve, 10));
  });
  expect(test()).toBe(true);
}
const ready = (id: string) => until(() => picker()?.value === id && !picker()!.disabled && !input().disabled);
function hold() {
  let release!: () => void;
  const wait = new Promise<void>(resolve => { release = resolve; });
  return { wait, release };
}

beforeEach(async () => {
  vi.stubGlobal('IS_REACT_ACT_ENVIRONMENT', true);
  vi.stubGlobal('confirm', vi.fn(() => true));
  HTMLDialogElement.prototype.showModal = HTMLDialogElement.prototype.close = Element.prototype.scrollIntoView = vi.fn();
  anchor = selection;
  page = origin.currentCfi;
  href = origin.chapterHref;
  rows = [a, b];
  vi.spyOn(api, 'listAiSessions').mockImplementation(async () => ({ sessions: rows }));
  vi.spyOn(api, 'listReadingData').mockResolvedValue({ kind: 'roles', items: [] });
  vi.spyOn(api, 'getServicesConfig').mockResolvedValue({
    ai: { activeProviderId: 'site', providers: [
      { id: 'site', name: '合成服务', model: 'chat', protocol: 'openai', baseUrl: 'https://unused.invalid' },
    ] },
  } as CloudServicesConfig);
  vi.spyOn(api, 'upsertAiSession').mockImplementation(async (id, value) => {
    const session = { messages: [], ...rows.find(s => s.id === id), ...value, id, revision: value.revision! + 1 };
    rows = [session, ...rows.filter(s => s.id !== id)];
    return { ok: true, seq: session.revision, session };
  });
  mockChatSubmission();
  cloudState.setItem(libraryStorageKey('chat.last.' + JSON.stringify('book')), a.id);
  root = createRoot(document.body.appendChild(document.createElement('main')));
  client = new QueryClient({ defaultOptions: { queries: { retry: false, staleTime: Infinity } } });
  await act(async () => root.render(<QueryClientProvider client={client}>
    <MemoryRouter initialEntries={['/read/book']}><Host /></MemoryRouter>
  </QueryClientProvider>));
  await ready('');
});
afterEach(async () => {
  await act(async () => root.unmount());
  client.clear();
  document.body.replaceChildren();
  resetCloudState();
  forgetChatParts();
  vi.unstubAllGlobals();
  vi.restoreAllMocks();
  vi.clearAllMocks();
  Object.assign(HTMLDialogElement.prototype, { showModal, close });
  Element.prototype.scrollIntoView = scrollIntoView;
});

it('keeps the chosen chat through refresh, TOC and reconnection, and resets on leaving the book', async () => {
  await select(b.id);
  rows = [{ ...a, pinned: true }, b];
  await act(async () => { await client.invalidateQueries({ queryKey: ['aiSessions'] }); });
  await act(async () => open('toc'));
  await act(async () => open('ai'));
  await ready(b.id);
  await act(async () => pause(true));
  await act(async () => pause(false));
  await ready(b.id);
  await act(async () => { await navigate('/'); });
  await act(async () => { await navigate('/read/book'); });
  await ready('');
  expect(api.upsertAiSession).not.toHaveBeenCalled();
  expect(api.streamAiChat).not.toHaveBeenCalled();
});

it('carries the passage through several choices without deleting either private draft or changing its location', async () => {
  await select(b.id); await write('目标稿');
  await select(a.id); await write('原稿');
  await act(async () => ask(selection.text));
  await write('随选文提出的问题');
  for (const id of ['', a.id, b.id]) {
    await select(id);
    expect(quote()).toBe(selection.text);
    expect(input().value).toBe('随选文提出的问题');
  }
  expect(button('切换草稿 · 目标稿')).toBeTruthy();
  await act(async () => send().click());
  await until(() => !!vi.mocked(api.streamAiChat).mock.calls.length);
  const sent = vi.mocked(api.streamAiChat).mock.calls[0][0];
  expect(sent).toMatchObject({ sessionId: b.id, selectedText: selection.text, selectedCfi: selection.locator,
    selectedChapter: selection.chapter, currentCfi: origin.currentCfi, chapterHref: origin.chapterHref });
  expect(sent.messages.at(-1)?.content).toBe('「' + selection.text + '」\n随选文提出的问题');
  await select(a.id);
  expect(input().value).toBe('原稿');
  expect(quote()).toBeUndefined();
});

it.each([true, false])('keeps a late first receipt from overtaking a choice, panel closed=%s', async closed => {
  const pending = hold();
  const upsert = vi.mocked(api.upsertAiSession).getMockImplementation()!;
  vi.mocked(api.upsertAiSession).mockImplementationOnce(async (...args) => { await pending.wait; return upsert(...args); });
  await write('新会话首问');
  await act(async () => send().click());
  await until(() => !!vi.mocked(api.upsertAiSession).mock.calls.length);
  const id = vi.mocked(api.upsertAiSession).mock.calls[0][0];
  if (closed) {
    await write('首问后的新稿');
    await act(async () => open('toc'));
    await act(async () => open('ai'));
    expect(picker()?.disabled).toBe(true);
  } else await select(b.id);
  await act(async () => pending.release());
  await ready(closed ? id : b.id);
  if (closed) expect(input().value).toBe('首问后的新稿');
  expect(api.streamAiChat).toHaveBeenCalledTimes(1);
});

it.each(['toc', 'choice'])('ignores a delayed notification lookup after a reader action (%s)', async action => {
  const pending = hold();
  vi.mocked(api.listAiTurns).mockImplementation(async arg => {
    if (!arg?.submissionId) return { turns: [] };
    await pending.wait;
    return { turns: [turn] };
  });
  const result = viewTurn(client, turn.submissionId);
  if (action === 'choice') await select(b.id);
  else await act(async () => open('toc'));
  await act(async () => { pending.release(); await result; });
  if (action === 'choice') expect(picker()?.value).toBe(b.id);
  else expect(picker()).toBeNull();
});

it('opens an explicit background answer on its original branch and saves the whole selection', async () => {
  vi.mocked(api.listAiTurns).mockImplementation(async arg => ({ turns: arg?.submissionId ? [turn] : [] }));
  await act(async () => { await viewTurn(client, turn.submissionId); });
  await ready(a.id);
  await until(() => !!document.body.textContent?.includes('第一份回答'));
  await act(async () => open('toc'));
  await act(async () => open('ai'));
  await ready(a.id);
  expect(document.body.textContent).toContain('第一份回答');
  await act(async () => button('存为想法').click());
  expect(saveThought).toHaveBeenCalledWith({ cfi: selection.locator, chapter: selection.chapter,
    content: selection.text, readerNote: '第一份回答' });
  expect(api.upsertAiSession).not.toHaveBeenCalled();
});

it('regenerates from the historical chapter after navigation without sending a pending new quote or draft', async () => {
  await select(a.id);
  await act(async () => ask('另一段话'));
  await write('下一问');
  const longChapter = '一段🌒'.repeat(5000) + '章末';
  chapter.mockResolvedValueOnce(longChapter);
  await act(async () => document.querySelector<HTMLButtonElement>('[title="保留原回答，再生成一份"]')!.click());
  await until(() => !!vi.mocked(api.streamAiChat).mock.calls.length);
  const sent = vi.mocked(api.streamAiChat).mock.calls[0][0];
  expect(sent).toMatchObject({ retryMessageId: 'second', currentCfi: origin.currentCfi,
    chapterTitle: selection.chapter, chapterHref: origin.chapterHref });
  expect(sent.selectedText).toBeUndefined();
  expect(sent.chapterText).toBe(longChapter);
  expect(JSON.stringify(sent.messages)).not.toContain('下一问');
  expect(input().value).toBe('下一问');
  expect(quote()).toBe('另一段话');
});

it('resets on a committed edition or account change but not on an abandoned navigation or a settings overlay', async () => {
  const wait = hold();
  type State = { generation: string; edition: string; waiting?: boolean };
  const initial = { generation: 'current', edition: 'first' };
  let update!: (s: State) => void, seen!: ReturnType<typeof useReadingVisit>, key!: string;
  function Book({ state }: { state: State }) {
    const visit = useReadingVisit('book', state.edition);
    if (state.waiting) throw wait.wait;
    seen = visit;
    return <p>{visit.sessionId ?? 'new'}</p>;
  }
  function Route() {
    navigate = useNavigate();
    key = useLocation().key;
    const [state, set] = useState(initial);
    update = set;
    const slot = useReadingSlot({ ...me, generation: state.generation }, false);
    return <ReadingVisitContext.Provider value={slot}><Book state={state} /></ReadingVisitContext.Provider>;
  }
  await act(async () => root.render(<MemoryRouter initialEntries={['/read/book']}><Route /></MemoryRouter>));
  const first = seen;
  first.sessionId = 'choice';
  await act(async () => { await navigate('/settings', { state: { chatReturn: key } }); });
  await act(async () => { await navigate(-1); });
  expect(seen).toBe(first);
  for (const change of [{ edition: 'pending' }, { generation: 'pending' }]) {
    await act(async () => startTransition(() => update({ ...initial, ...change, waiting: true })));
    await act(async () => update({ ...initial }));
    expect(seen).toBe(first);
    expect(document.body.textContent).toBe('choice');
  }
  await act(async () => update({ ...initial, edition: 'second' }));
  expect(seen.sessionId).toBeUndefined();
  seen.sessionId = 'other';
  await act(async () => update({ generation: 'next', edition: 'second' }));
  expect(seen.sessionId).toBeUndefined();
});

it.each(['epub', 'pdf'])('combines passages from different locations in one %s question and jumps to each source', async format => {
  const sources = ['甲', '乙', '丙'].map((name, i) => ({
    ...selection,
    text: name + '「嵌套」\n' + '很长的原文'.repeat(140) + name + '末字',
    locator: format === 'pdf' ? `pdf-sel:v1:p=${i + 1}&s=3&e=777` : `epubcfi(/6/${2 * (i + 1)}!/4/4:3)`,
    chapter: format === 'pdf' ? `第 ${i + 1} 页` : `第${i + 1}章`,
  }));
  const materials = () => [...document.querySelectorAll('.anx-selection-text')].map(e => e.textContent);
  const action = (label: string) => act(async () =>
    document.querySelector<HTMLButtonElement>(`[aria-label="${label}"]`)!.click());
  await select(b.id);
  await write('原稿不要动');
  await select(a.id);
  for (const [i, source] of sources.entries()) {
    anchor = source;
    page = `epubcfi(/6/${2 * (i + 1)})`;
    href = format === 'epub' ? `chapter-${i}.xhtml` : '';
    await act(async () => { ask(source.text); open('ai'); });
    await ready(a.id);
    expect(materials()).toEqual(sources.slice(0, i + 1).map(s => s.text));
    if (!i) await write('两处有什么联系？');
    if (i < 2) await act(async () => button('继续选文').click());
  }
  await action('展开选文 2/3');
  expect(document.querySelector('dialog blockquote')?.textContent).toBe(sources[1].text);
  await action('关闭选文全文');
  await action('移除选文 1/3');
  expect(materials()).toEqual(sources.slice(1).map(s => s.text));
  for (const i of [1, 2]) {
    await action(`返回选文 ${i}/2原文`);
    expect(jumpToLocator).toHaveBeenLastCalledWith(sources[i].locator);
    await act(async () => open('ai'));
    await ready(a.id);
  }
  await select(b.id);
  expect(input().value).toBe('两处有什么联系？');
  expect(button('切换草稿 · 原稿不要动')).toBeTruthy();
  await act(async () => send().click());
  await until(() => !!vi.mocked(api.streamAiChat).mock.calls.length);
  const sent = vi.mocked(api.streamAiChat).mock.calls[0][0];
  expect(sent).toMatchObject({ sessionId: b.id, selections: sources.slice(1),
    currentCfi: 'epubcfi(/6/4)', chapterTitle: sources[1].chapter, scope: 'current_chapter' });
  expect(sent.chapterHref).toBe(format === 'epub' ? 'chapter-1.xhtml' : '');
  expect(sent.selectedText).toBeUndefined();
  expect(sent.messages.at(-1)?.content).toBe(`「${sources[1].text}」\n「${sources[2].text}」\n两处有什么联系？`);
  expect(sent.searchBook).toBeFalsy();
  expect(materials()).toEqual([]);
});

it('opens both original passages from an older answer version even with a newer pending selection', async () => {
  const sources = [selection, { ...selection, locator: 'epubcfi(/6/4:9)', chapter: '另一章', text: '另一页'.repeat(500) + '末字' }];
  const citations = sources.map(({ bookKey, chapter, locator }, i) => ({
    bookKey, bookTitle: '合成书', chapter, locator, excerpt: '短预览', index: i + 1,
  }));
  rows = [{ ...a, messages: a.messages.map(m => ({ ...m, selection: undefined, selections: sources,
    ...(m.role === 'user' ? { content: sources.map(s => '「' + s.text + '」').join('\n') + '\n问' } : { citations }) })) }, b];
  vi.mocked(api.listAiTurns).mockImplementation(async arg => ({ turns: arg?.submissionId ? [turn] : [] }));
  await act(async () => { await viewTurn(client, turn.submissionId); });
  await ready(a.id);
  await until(() => !!document.body.textContent?.includes('第一份回答'));
  await act(async () => ask('新选择'));
  for (const [i, source] of sources.entries()) {
    await act(async () => document.querySelector<HTMLButtonElement>(`[data-testid="inbook-ai-citation-${i + 1}"]`)!.click());
    expect(document.querySelector('dialog[aria-label="出处预览"] blockquote')?.textContent).toBe(source.text);
    await act(async () => document.querySelector<HTMLButtonElement>('dialog[aria-label="出处预览"] footer button')!.click());
  }
  await act(async () => button('存为想法').click());
  expect(saveThought).not.toHaveBeenCalled();
  await act(async () => button('选文 2 · 另一章').click());
  expect(saveThought).toHaveBeenCalledExactlyOnceWith({ cfi: sources[1].locator, chapter: sources[1].chapter,
    content: sources[1].text, readerNote: '第一份回答' });
  expect(quote()).toBe('新选择');
});

it('opens an overlapping discussion on its exact answer without sending the new selection or replacing the destination draft', async () => {
  const prior = { ...selection, locator: 'epubcfi(/6/2!/4/4,/1:9,/1:30)' };
  vi.stubGlobal('fetch', vi.fn(async () => Response.json({questions: [{
    sessionId: a.id, messageId:'q', turn:1, version:1, locators:[prior.locator], snippet:'解释',
    answers: [{answerId:'first',version:1,locators:[]},{answerId:'second',version:2,locators:[]}],
  }]})));
  rows = [{ ...a, messages: a.messages.map(m => ({ ...m, selection: undefined, selections: [prior] })) }, b];
  await select(a.id);
  await write('已有的草稿');
  await select(b.id);
  anchor = { ...selection, text: '只重选了其中一部分', locator: 'epubcfi(/6/2!/4/4,/1:13,/1:20)' };
  await act(async () => ask(anchor.text));
  await write('新的问题');
  await until(() => !!button('相关讨论 1'));
  await act(async () => button('相关讨论 1').click());
  await until(() => !!button('回答 v1'));
  await act(async () => button('回答 v1').click());
  await ready(a.id);
  expect(document.querySelector('[data-chat-row="first"]')).toBeTruthy();
  expect(document.querySelector('[data-chat-row="second"]')).toBeNull();
  expect(quote()).toBe(anchor.text);
  expect(input().value).toBe('新的问题');
  expect(button('切换草稿 · 已有的草稿')).toBeTruthy();
  expect(api.upsertAiSession).not.toHaveBeenCalled();
  expect(api.streamAiChat).not.toHaveBeenCalled();
});

it('accepts a group of search passages in the selected in-book conversation without adding a chapter', async () => {
  await select(a.id);
  await write('原有问题');
  const selections = ['甲段', '乙段'].map((text, i) => ({
    text, chapter: '章节' + i, cfi: 'epubcfi(/6/' + (i + 1) * 2 + '!/4/2:2)', fromSearch: true,
  }));
  await act(async () => collect(selections));
  expect(input().value).toBe('');
  expect(button('切换草稿 · 原有问题')).toBeTruthy();
  expect(document.querySelectorAll('.anx-selection-text')).toHaveLength(2);
  expect(api.streamAiChat).not.toHaveBeenCalled();
  await write('比较');
  await act(async () => send().click());
  await until(() => !!vi.mocked(api.streamAiChat).mock.calls.length);
  const sent = vi.mocked(api.streamAiChat).mock.calls[0][0];
  expect(sent.sessionId).toBe(a.id);
  expect(sent).toMatchObject({ fromSearch: true, currentCfi: 'epubcfi(/6/20)', chapterHref: 'new.xhtml' });
  expect(sent.scope).toBe('current_chapter');
  expect(sent.chapterText).toBeUndefined();
  expect(chapter).not.toHaveBeenCalled();
  expect(sent.selections).toEqual(selections.map(({ text, cfi, chapter }) => ({
    bookKey: 'book', fileSha256: 'edition', text, locator: cfi, chapter,
  })));
  expect(sent.messages.at(-1)?.content).toBe('「甲段」\n「乙段」\n比较');
});

it.each(['retry', 'edit'])('keeps a historical search question limited to its passages on %s from the reader', async method => {
  const historical = { ...a, id: 'search-question', messages: a.messages.map(m => m.role === 'user'
    ? { ...m, readingOrigin: { ...origin, fromSearch: true } } : m) };
  rows = [a, historical, b];
  await act(async () => { await client.invalidateQueries({ queryKey: ['aiSessions'] }); });
  await until(() => !!picker()?.querySelector('option[value="search-question"]'));
  await select(historical.id);
  await ready(historical.id);
  if (method === 'retry') {
    await act(async () => document.querySelector<HTMLButtonElement>('[title="保留原回答，再生成一份"]')!.click());
  } else {
    await act(async () => document.querySelector<HTMLButtonElement>('[title="编辑并重发"]')!.click());
    const edit = document.querySelector<HTMLTextAreaElement>('[placeholder="编辑问题"]')!;
    await act(async () => {
      Object.getOwnPropertyDescriptor(HTMLTextAreaElement.prototype, 'value')!.set!.call(edit, edit.value + '，请具体说明');
      edit.dispatchEvent(new Event('input', { bubbles: true }));
    });
    await act(async () => button('发送到新分支').click());
  }
  await until(() => !!vi.mocked(api.streamAiChat).mock.calls.length);
  const sent = vi.mocked(api.streamAiChat).mock.calls[0][0];
  expect(sent).toMatchObject({ currentCfi: origin.currentCfi, fromSearch: true });
  if (method === 'retry') expect(sent.retryMessageId).toBe('second');
  else expect(sent.selectedText).toBe(selection.text);
  expect(sent.chapterText).toBeUndefined();
  expect(chapter).not.toHaveBeenCalled();
});
