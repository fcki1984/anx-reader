import { act, type ReactNode } from 'react';
import { createRoot, type Root } from 'react-dom/client';
import { MemoryRouter, Route, Routes, useLocation } from 'react-router-dom';
import { QueryClient, QueryClientProvider, useQuery } from '@tanstack/react-query';
import { afterEach, beforeEach, expect, it, vi } from 'vitest';
import { api } from '../api/client';
import { resetCloudState } from '../api/cloudState';
import type { AiSession, AiTurn, CloudNote, CloudServicesConfig } from '../api/types';
import { AppShell } from '../components/AppShell';
import { useChatTurns, useSessionTurns } from '../components/BackgroundReply';
import { ChatSessionList } from '../components/ChatSessionList';
import { Notifications } from '../components/Notifications';
import { ThoughtThreadPanel } from '../reader/ThoughtThreadPanel';

vi.mock('../theme/ThemeContext', () => ({ useAnxTheme: () => ({ prefs: { showAiTab: true }, reduceMotion: false }) }));
vi.mock('../theme/sharedPreferences', () => ({
  useSharedPreferences: () => ({ checked: true, ready: true, values: {}, conflicts: [] }),
}));

const session: AiSession = {
  id: 'one', title: '旧话题', revision: 3, bookKey: 'book', activeTip: 2, leaves: [1, 2],
  messages: [
    { id: 'q', role: 'user', content: '原问题' },
    { id: 'old', role: 'assistant', content: '原来的回答' },
    { id: 'again', role: 'assistant', content: '重新回答的版本', parent: 0 },
  ],
};
const running: AiTurn = {
  submissionId: 'generating', requestId: 'request', status: 'running', sessionId: 'one',
  bookKey: 'book', questionId: 'q', retryMessageId: 'old', seq: 2, unread: false, canStop: true, updatedAtMs: 1,
};
const earlier: AiTurn = {
  ...running, status: 'done', submissionId: 'earlier', messageId: 'old', seq: 3, unread: true, canStop: false,
};
const complete: AiTurn = { ...earlier, submissionId: running.submissionId, messageId: 'again', updatedAtMs: 10 };
const thought: AiTurn = {
  ...earlier, sessionId: undefined, questionId: undefined, retryMessageId: undefined,
  submissionId: 'thought', thoughtId: 'floor', messageId: 'answer', cfi: 'anchor',
};
const parent = {
  bookKey: 'book', noteKey: 'parent', cfi: 'anchor', chapter: '合成章节', content: '选段', readerNote: '第一楼',
  thoughtId: 'root', type: 'thought:v1:me:root', isThought: true, isAiThought: false, serverSeq: 1, updateTimeIso: '2026-01-01',
} as CloudNote;
const question: CloudNote = { ...parent, noteKey: 'question', thoughtId: 'floor', readerNote: '我在这里问', replyTo: 'root', serverSeq: 2 };
const answer: CloudNote = { ...question, noteKey: 'answer', thoughtId: 'answer', readerNote: '这一层的回答',
  isAiThought: true, replyTo: 'floor', serverSeq: 3 };

let host: HTMLElement;
let root: Root;
let client: QueryClient;
let turns: AiTurn[];
let links: string[];
const onLink = (event: Event) => links.push((event as CustomEvent<string>).detail);
const render = (node: ReactNode) => act(async () => root.render(
  <QueryClientProvider client={client}>{node}</QueryClientProvider>));
const click = (node: HTMLElement) => act(async () => { node.click(); });
const buttons = (el: HTMLElement = host) => [...el.querySelectorAll('button')];
async function until(check: () => boolean) {
  for (let i = 0; i < 80 && !check(); i++) await act(async () => { await new Promise(resolve => setTimeout(resolve, 10)); });
  expect(check()).toBe(true);
}
beforeEach(() => {
  vi.stubGlobal('IS_REACT_ACT_ENVIRONMENT', true);
  vi.stubGlobal('fetch', vi.fn(async () => { throw new Error('unexpected network request'); }));
  vi.stubGlobal('matchMedia', () => ({ matches: false, addEventListener: vi.fn(), removeEventListener: vi.fn() }));
  host = document.createElement('main');
  document.body.append(host);
  root = createRoot(host);
  client = new QueryClient({ defaultOptions: { queries: { retry: false, staleTime: Infinity } } });
  turns = [running];
  links = [];
  window.addEventListener('anx:view-turn', onLink);
  vi.spyOn(api, 'listAiSessions').mockResolvedValue({ sessions: [session] });
  vi.spyOn(api, 'listAiTurns').mockImplementation(async filter => ({
    turns: filter?.submissionId ? turns.filter(t => t.submissionId === filter.submissionId) : turns,
  }));
  vi.spyOn(api, 'readAiTurn').mockResolvedValue({ ok: true });
  vi.spyOn(api, 'getServicesConfig').mockResolvedValue({ ai: { providers: [] } } as unknown as CloudServicesConfig);
});
afterEach(async () => {
  await act(async () => root.unmount());
  window.removeEventListener('anx:view-turn', onLink);
  host.remove();
  client.clear();
  resetCloudState();
  vi.unstubAllGlobals();
  vi.restoreAllMocks();
});

function Editor() {
  const location = useLocation();
  return <><textarea defaultValue="没写完的草稿" /><output>{location.pathname + location.search}</output></>;
}
it('keeps the normal AI link and the focused draft when a background answer finishes', async () => {
  const confirm = vi.spyOn(window, 'confirm').mockReturnValue(false);
  await render(<MemoryRouter><Notifications /><Routes>
    <Route element={<AppShell />}>
      <Route path="/" element={<Editor />} />
      <Route path="/ai" element={<Editor />} />
    </Route>
  </Routes></MemoryRouter>);
  const nav = () => [...host.querySelectorAll('nav a')].find(a => a.textContent?.includes('AI 对话')) as HTMLAnchorElement;
  await until(() => !!nav()?.querySelector('[aria-label="正在回答"]'));
  expect(nav().getAttribute('href')).toBe('/ai');
  const field = host.querySelector('textarea')!;
  field.focus();
  field.setSelectionRange(2, 4);
  turns = [complete];
  await act(async () => { await client.invalidateQueries({ queryKey: ['aiTurns'] }); });
  await until(() => !!nav()?.querySelector('[aria-label="新回复"]'));
  expect(nav().getAttribute('href')).toBe('/ai');
  expect(host.querySelector('[role=status]')?.textContent).toContain('后台回答已完成');
  expect(host.querySelectorAll('[role=status]')).toHaveLength(1);
  expect(links).toEqual([]);
  expect(confirm).not.toHaveBeenCalled();
  expect(document.activeElement).toBe(field);
  expect([field.value, field.selectionStart, field.selectionEnd]).toEqual(['没写完的草稿', 2, 4]);
  await click(nav());
  expect(host.querySelector('output')?.textContent).toBe('/ai');
  expect(api.readAiTurn).not.toHaveBeenCalled();
  await click(buttons().find(b => b.textContent === '查看')!);
  expect(links).toEqual(['/ai?session=one&message=q&answer=again']);
});

const selected = vi.fn();
function List({ book }: { book?: string }) {
  const history = useQuery({ queryKey: ['aiSessions'], queryFn: () => api.listAiSessions({ archived: true }) });
  return <ChatSessionList history={history} activeSessionId="" scopedBookKey={book} busy={false}
    books={[{ bookKey: 'book', title: '合成书' }]} onSelect={selected} onRemoved={vi.fn()} />;
}
it('keeps versions, hidden conversations and thoughts discoverable without changing what the title opens', async () => {
  selected.mockClear();
  const outside: AiTurn = { ...running, sessionId: 'other', submissionId: 'other', bookKey: 'another' };
  turns = [complete, earlier, thought, outside];
  client.setQueryData(['bookNotes', 'book'], { notes: [parent, question, answer] });
  await render(<List />);
  const alerts = () => buttons().find(b => b.textContent?.includes('后台回复'))!;
  await until(() => !!alerts() && !!host.querySelector('[data-chat-session=one]'));
  const row = host.querySelector<HTMLElement>('[data-chat-session=one]')!;
  await click(buttons(row).find(b => b.textContent === '旧话题')!);
  expect(selected).toHaveBeenCalledWith(session);
  expect(links).toEqual([]);
  await click(buttons(row).find(b => b.textContent === '新回复')!);
  expect(links).toEqual(['/ai?session=one&message=q&answer=again']);
  expect(selected).toHaveBeenCalledOnce();
  expect(alerts().textContent).toContain('3 条未读 · 1 条进行中');
  await click(alerts());
  const entries = () => buttons(host.querySelector<HTMLElement>('[role=group][aria-label=后台回复]')!);
  expect(entries()).toHaveLength(4);
  await click(entries().find(b => b.textContent?.includes('原来的回答'))!);
  await click(entries().find(b => b.textContent?.includes('我在这里问'))!);
  expect(links.slice(1)).toEqual(['/ai?session=one&message=q&answer=old', '/notes?book=book&thought=floor']);
  await render(<List book="book" />);
  expect(entries()).toHaveLength(3);
  expect(alerts().textContent).not.toContain('进行中');
  expect(api.readAiTurn).not.toHaveBeenCalled();
});

it('marks only a visibly loaded branch, leaving a different answer to the same question unread', async () => {
  turns = [complete, earlier];
  function Chat({ fresh, visible }: { fresh: boolean; visible: boolean }) {
    const data = useSessionTurns(session);
    useChatTurns(data, [session.messages[0], session.messages[1]], false, visible, fresh);
    return <span>{data.query.isFetchedAfterMount && data.turns.length}</span>;
  }
  await render(<Chat fresh={false} visible />);
  await until(() => host.textContent === '2');
  await render(<Chat fresh visible={false} />);
  expect(api.readAiTurn).not.toHaveBeenCalled();
  await render(<Chat fresh visible />);
  expect(vi.mocked(api.readAiTurn).mock.calls).toEqual([[earlier.submissionId, earlier.seq]]);
});

it('waits for the saved thought reply and expands the original floor on explicit navigation', async () => {
  turns = [thought];
  const noop = async () => {};
  const thread = (notes: CloudNote[], focusThought?: string) =>
    <ThoughtThreadPanel bookKey="book" version="v1" fileSha256={'a'.repeat(64)}
      anchorCfi="anchor" anchorQuote="选段" chapterTitle="合成章节" notes={notes} focusThought={focusThought}
      onClose={noop} onJumpToCfi={noop} onDeleteThought={noop} onUpdateThought={noop} onResolveConflict={noop} />;
  await render(thread([parent, question]));
  await until(() => !client.isFetching() && !!host.querySelector('[data-thread-note=question]'));
  expect(api.readAiTurn).not.toHaveBeenCalled();
  await click(buttons().find(b => b.textContent?.includes('收起 1 条回复'))!);
  await render(thread([parent, question, answer]));
  expect(host.querySelector('[data-thread-note=answer]')).toBeNull();
  expect(api.readAiTurn).not.toHaveBeenCalled();
  await render(thread([parent, question, answer], 'floor'));
  await until(() => !!host.querySelector('[data-thread-note=answer]'));
  expect(document.activeElement).toBe(host.querySelector('[data-thread-note=question]'));
  expect(vi.mocked(api.readAiTurn).mock.calls).toEqual([[thought.submissionId, thought.seq]]);
});
