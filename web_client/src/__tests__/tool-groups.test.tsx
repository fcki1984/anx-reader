import { QueryClient, QueryClientProvider } from '@tanstack/react-query';
import { act } from 'react';
import { createRoot } from 'react-dom/client';
import { afterEach, beforeEach, expect, it, vi } from 'vitest';
import { libraryStorageKey } from '../api/client';
import { cloudState, resetCloudState } from '../api/cloudState';
import { ReadingTools } from '../components/ReadingTools';
import { OtherBookTools } from '../components/OtherBookTools';
import { conversationTools } from '../api/conversationTools';
import type { CloudBook } from '../api/types';
import {
  ToolDefaults,
  ThoughtTools,
  lookupTools,
  otherTools,
  proposalTools,
  useToolPermissions,
  type ToolPermissions,
} from '../components/ToolPermissions';

let el: HTMLElement;
let root: ReturnType<typeof createRoot>;
let client: QueryClient;
let state: ToolPermissions;

beforeEach(() => {
  vi.stubGlobal('IS_REACT_ACT_ENVIRONMENT', true);
  vi.stubGlobal(
    'fetch',
    vi.fn(async () => new Response('{}')),
  );
  el = document.createElement('main');
  root = createRoot(el);
  client = new QueryClient({ defaultOptions: { queries: { retry: false, staleTime: Infinity } } });
  client.setQueryData(['servicesConfig'], {
    ai: { providers: [] },
    search: { baseUrl: 'https://mock.invalid' },
  });
});
afterEach(() => {
  act(() => root.unmount());
  client.clear();
  resetCloudState();
  vi.unstubAllGlobals();
});

function Chat({ format, location, thought }: { format?: string; location?: boolean; thought?: boolean }) {
  state = useToolPermissions(thought ? '' : 'sample', { book: !!format, format, location, thought });
  return (
    <QueryClientProvider client={client}>
      {thought ? <ThoughtTools permissions={state} disabled={false} /> : <ReadingTools
        permissions={state}
        hasBook={!!format}
        bookKey={format ? 'book' : undefined}
        format={format}
        hasLocation={location}
        options={state.options}
        change={state.change}
        disabled={false}
      />}
    </QueryClientProvider>
  );
}

const input = (name: string) => el.querySelector<HTMLInputElement>('input[aria-label="' + name + '"]')!;
const select = (name: string) =>
  el.querySelector<HTMLSelectElement>('select[aria-label="' + name + '默认权限"]')!;
const labeled = (text: string) =>
  [...el.querySelectorAll('label')]
    .find((label) => label.textContent?.includes(text))
    ?.querySelector('input');
const count = () => Number(el.querySelector('.anx-tools-count')!.textContent);
const pairs = [
  ['读取章节或页', '当前位置的章节或页', '读取指定章节或页'],
  ['查询与调整标签', '标签列表', '书籍的标签', '调整标签'],
  ['书架与阅读历史', '查看书架', '整理书架'],
  ['分章规则', '分章规则名称', '编辑分章规则'],
  ['替换规则', '本书替换规则', '编辑本书替换规则'],
  ['对话管理', '对话标题和标签', '对话正文', '整理对话'],
  ['时间与计算器', '当前时间', '计算器'],
  ['角色、技能与记忆', '编辑自定义角色或技能', '管理个人记忆'],
];

it('groups every default exactly once, keeps web opt-in and stores paired choices separately', () => {
  act(() => root.render(<ToolDefaults />));
  const names = [...lookupTools, ...proposalTools, ...otherTools].filter(
    ([id]) => id !== 'load_reading_skill',
  );
  expect(el.querySelectorAll('select')).toHaveLength(names.length);
  for (const [id, name] of names) {
    expect(select(name).value).toBe('ask');
    expect([...select(name).options].map((o) => o.value)).toEqual(['ask', 'on', 'off']);
    if (id === 'search_web' || id === 'search_chat_messages')
      expect([...select(name).options].map((o) => o.textContent)).toEqual(['默认关闭', '默认开启', '禁用']);
  }
  for (const [title, ...fields] of pairs) {
    const group = select(fields[0]).closest('section,details')!;
    expect(group.firstElementChild?.textContent).toBe(title);
    for (const name of fields) expect(group.contains(select(name))).toBe(true);
  }
  expect(select('计算器').closest('details')?.open).toBe(false);
  expect(select('搜索笔记').closest('section')?.contains(select('写笔记'))).toBe(true);
  for (const [name, value] of [
    ['当前位置的章节或页', 'on'],
    ['读取指定章节或页', 'off'],
    ['标签列表', 'off'],
    ['书籍的标签', 'on'],
  ]) {
    act(() => {
      select(name).value = value;
      select(name).dispatchEvent(new Event('change', { bubbles: true }));
    });
  }
  expect(JSON.parse(cloudState.getItem(libraryStorageKey('tool-defaults-v1'))!)).toMatchObject({
    current_chapter_content: true,
    chapter_content_by_href: false,
    tags_list: false,
    books_tags_list: true,
  });
  act(() => root.render(<Chat format="epub" location />));
  expect(state.options.grants).toEqual(['books_tags_list', 'current_chapter_content']);
  expect(input('读取指定章节或页').disabled).toBe(true);
  expect(input('标签列表').disabled).toBe(true);
  expect(input('调整标签').checked).toBe(false);
});

it('allows more than eight additional books and still excludes the current, deleted and unavailable editions', () => {
  const books = Array.from({ length: 15 }, (_, i) => ({
    bookKey: String(i), fileSha256: 'edition-' + i, title: '书 ' + i,
    isDeleted: i === 1, hasFile: i !== 2,
  } as CloudBook));
  client.setQueryData(['books', 'lookup'], { books });
  const change = vi.fn();
  Object.assign(HTMLDialogElement.prototype, { showModal: vi.fn(), close: vi.fn() });
  try {
    act(() => root.render(
      <QueryClientProvider client={client}>
        <OtherBookTools current="0" library={false} selected={[]} change={change} close={() => {}} />
      </QueryClientProvider>
    ));
    const choices = [...el.querySelectorAll<HTMLInputElement>('input[type=checkbox]')];
    expect(choices).toHaveLength(13);
    expect(choices[0].disabled).toBe(true);
    for (const choice of choices.slice(1)) {
      expect(choice.disabled).toBe(false);
      act(() => choice.click());
    }
    expect(el.textContent).not.toContain('最多另选');
    act(() => [...el.querySelectorAll('button')].find(b => b.textContent === '确认 · 12')!.click());
    const result = conversationTools({ otherBooks: change.mock.calls[0][0], searchNotes: true }, undefined, { bookKey: '0' });
    expect(result).toMatchObject({
      searchNotes: true, searchBook: false,
      otherBooks: books.slice(3).map(({ bookKey, fileSha256 }) => ({ bookKey, fileSha256 })),
    });
  } finally {
    act(() => root.render(null));
    Reflect.deleteProperty(HTMLDialogElement.prototype, 'showModal');
    Reflect.deleteProperty(HTMLDialogElement.prototype, 'close');
  }
});

it('preserves independent access to every read and proposal in the conversation menu', () => {
  act(() => root.render(<Chat format="epub" location />));
  const permissions = [
    ...lookupTools,
    ...proposalTools,
    ...otherTools.filter(([id]) => id === 'render_visualization'),
  ];
  expect(el.querySelectorAll('.anx-tools-picker input[aria-label]')).toHaveLength(permissions.length + 2);
  expect(el.querySelectorAll('.anx-tools-picker input[type=checkbox]')).toHaveLength(permissions.length + 3);
  for (const [title, ...fields] of pairs) {
    const group = input(fields[0]).closest('details')!;
    expect(group.open).toBe(false);
    expect(group.querySelector('summary')?.textContent).toBe(title);
    act(() => group.querySelector('summary')!.click());
    expect(group.open).toBe(true);
    for (const name of fields) expect(group.contains(input(name))).toBe(true);
  }
  for (const [id, name] of permissions) {
    expect(input(name).closest('label')!.textContent?.includes('需确认')).toBe(
      proposalTools.some(([key]) => key === id),
    );
    act(() => input(name).click());
    expect(state.options.grants).toEqual([id]);
    expect(count()).toBe(id === 'personal_memory' ? 0 : 1);
    act(() => input(name).click());
    expect(state.options.grants).toEqual([]);
  }
  for (const name of ['当前位置的章节或页', '读取指定章节或页', '标签列表', '书籍的标签'])
    act(() => input(name).click());
  expect(count()).toBe(4);
  expect(input('标签列表').closest('details')?.querySelector('summary')?.textContent).toContain('已选 2 项');
  act(() => labeled('本对话使用工具与技能')!.click());
  expect(count()).toBe(0);
  expect(input('标签列表').closest('details')?.querySelector('summary')?.textContent).not.toContain('已选');
  expect(input('计算器').disabled).toBe(true);
  act(() => labeled('本对话使用工具与技能')!.click());
  expect(count()).toBe(4);
});

it('respects unbound, associated, PDF and EPUB contexts without erasing saved choices', () => {
  act(() => root.render(<Chat />));
  expect(input('搜索笔记').disabled).toBe(false);
  expect(input('书内搜索').disabled).toBe(false);
  expect(el.textContent).toContain('尚未选书');
  expect(input('当前位置的章节或页').closest('label')?.textContent).toContain('需先关联书籍');
  expect(input('读取指定章节或页').disabled).toBe(true);
  expect(input('查看书架').disabled).toBe(false);
  act(() => root.render(<Chat format="epub" />));
  expect(input('当前位置的章节或页').disabled).toBe(true);
  expect(input('读取指定章节或页').disabled).toBe(false);
  act(() => input('编辑分章规则').click());
  act(() => root.render(<Chat format="pdf" location />));
  expect(input('当前位置的章节或页').disabled).toBe(false);
  for (const name of ['分章规则名称', '编辑分章规则', '本书替换规则', '编辑本书替换规则'])
    expect(input(name).disabled).toBe(true);
  expect(count()).toBe(0);
  act(() => root.render(<Chat format="EPUB" location />));
  expect(input('编辑分章规则').checked).toBe(true);
  expect(input('分章规则名称').checked).toBe(false);
});

it('uses one grant per kind for all books and includes discussions without extra checkboxes', () => {
  act(() => root.render(<Chat format="epub" />));
  expect(input('搜索笔记').closest('section')?.contains(input('写笔记'))).toBe(true);
  expect(input('搜索笔记').closest('label')?.textContent).toContain('标注、书签、想法和楼内回复（含 AI）');
  expect(el.textContent).toContain('不包括独立 AI 会话和个人记忆');
  expect(el.textContent).not.toContain('提议修改');
  expect(el.textContent).toContain('先展示方案');
  act(() => input('搜索笔记').click());
  expect(labeled('本轮也允许')).toBeUndefined();
  expect(labeled('本轮同时允许')).toBeUndefined();
  expect(state.options).toMatchObject({ searchNotes: true, searchBook: false, grants: [] });
  expect(count()).toBe(1);
  act(() =>
    state.change({
      ...state.options,
      useSkills: true,
      webSearch: 'https://mock.invalid',
      otherBooks: [{ bookKey: 'extra', fileSha256: 'hash', title: '对照书' }],
    }),
  );
  expect(count()).toBe(1);
  act(() => input('书内搜索').click());
  expect(count()).toBe(2);
  act(() => input('搜索笔记').click());
  expect(state.options).toMatchObject({ searchNotes: false, searchBook: true });
  expect(count()).toBe(1);
  expect(cloudState.getItem(libraryStorageKey('chat-tools-v1.sample'))).not.toMatch(
    /discussionGrant|replyGrant|otherBooks|对照书/,
  );
  act(() => root.render(<Chat key="thought" format="epub" thought />));
  expect(input('写笔记')).toBeNull();
  expect(labeled('本对话使用工具与技能')).toBeUndefined();
  expect(labeled('阅读技能')).toBeTruthy();
  expect(labeled('书内搜索')).toBeTruthy();
  expect(labeled('搜索笔记')).toBeTruthy();
});

it('keeps message reads off for title-only grants and independent of the book conversation switch', () => {
  cloudState.setItem(libraryStorageKey('tool-defaults-v1'), JSON.stringify({ search_chat_metadata: true }));
  act(() => root.render(<Chat format="epub" location />));
  expect(input('对话标题和标签').checked).toBe(true);
  expect(input('对话正文').checked).toBe(false);
  expect(input('对话正文').closest('label')?.textContent).toContain('关联书籍时仅查本书');
  expect(input('对话正文').closest('label')?.textContent).toContain('给模型');
  expect(state.options.grants).toEqual(['search_chat_metadata']);
  act(() => input('对话正文').click());
  act(() => input('对话标题和标签').click());
  expect(state.options.grants).toEqual(['search_chat_messages']);
  expect(JSON.parse(cloudState.getItem(libraryStorageKey('chat-tools-v1.sample'))!))
    .toMatchObject({ search_chat_metadata: false, search_chat_messages: true });
  act(() => root.render(<Chat />));
  expect(state.options.grants).toEqual(['search_chat_messages']);
  act(() => root.render(<Chat thought />));
  expect(input('对话正文')).toBeNull();
});

it('respects the separate library ban on messages even with an older conversation grant', () => {
  cloudState.setItem(libraryStorageKey('tool-defaults-v1'), JSON.stringify({ search_chat_messages: false }));
  cloudState.setItem(libraryStorageKey('chat-tools-v1.sample'), JSON.stringify({
    search_chat_metadata: true, search_chat_messages: true,
  }));
  act(() => root.render(<Chat />));
  expect(input('对话正文').disabled).toBe(true);
  expect(input('对话正文').checked).toBe(false);
  expect(state.options.grants).toEqual(['search_chat_metadata']);
});
