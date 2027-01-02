import { act } from 'react';
import { createRoot } from 'react-dom/client';
import { MemoryRouter, Route, Routes, useLocation, useNavigate } from 'react-router-dom';
import { AppShell } from '../components/AppShell';
import { api } from '../api/client';
import { QueryClient, QueryClientProvider } from '@tanstack/react-query';
import { afterEach, expect, it, vi } from 'vitest';
import type { CloudBook, CloudGroup } from '../api/types';
import { BookshelfPage } from '../pages/BookshelfPage';
import { BookDetail, TaxonEditor, saveOrder } from '../components/ShelfDialogs';
import { folderKeys, lastReadTime, orderedBooks, root, shelfCells, shelfFolders } from '../utils/shelf';

vi.mock('../theme/ThemeContext', () => ({ useAnxTheme: () => ({ prefs: {}, reduceMotion: false }) }));
const shelfPrefs = vi.hoisted(() => ({ values: {} as Record<string, unknown> }));
vi.mock('../theme/sharedPreferences', () => ({
  useSharedPreferences: () => ({ checked: true, ready: true, values: shelfPrefs.values, conflicts: [] }),
}));
vi.mock('../components/ShelfImport', () => ({ useShelfImport: () => ({}) }));
vi.mock('../components/BookReadingHistory', () => ({ BookReadingHistory: () => null }));

function book(key: string, groupKey = root, format = 'epub', lastReadAtIso?: string): CloudBook {
  return {
    bookKey: key, title: key, author: key, groupKey, format, lastReadAtIso, lastReadPosition: '',
    createTimeIso: '2026-02-01T00:00:00Z', progressUpdateTimeIso: '2027-01-01T00:00:00Z',
    readingPercentage: 0, tagKeys: [], isDeleted: false, hasFile: true, rating: 0,
    filePath: key + '.' + format,
  } as unknown as CloudBook;
}
function folder(name: string, shelf?: CloudGroup['shelf']): CloudGroup {
  return { groupKey: name, name, shelf, hlc: 'version', isDeleted: false };
}
const folders = [
  folder(root), folder('BookOnly'), folder('ComicOnly'), folder('Both'), folder('OldEmpty'),
  folder('NewEmpty', 'book'), folder('NewSeries', 'comic'),
];
const books = [
  book('A', root, 'epub', '2026-01-10T00:00:00Z'),
  book('B', 'BookOnly', 'epub', '2026-01-09T00:00:00Z'),
  book('C', 'ComicOnly', 'cbz'), book('D', 'Both'), book('E', 'Both', 'cbz'),
];

it('places a folder at its first sorted member for every sort direction, independent of manual order', () => {
  const section = { ...folder('section'), manualOrder: '["C","A"]' };
  const rows = ['A', 'B', 'C'].map((key, index) => ({
    ...book(key, index === 1 ? root : 'section'),
    readingPercentage: index / 4,
    createTimeIso: '2026-01-0' + (index + 1),
    lastReadAtIso: '2026-01-0' + (index + 1),
  }));
  for (const field of ['title', 'author', 'progress', 'importTime', 'lastReadTime']) {
    for (const asc of [true, false]) {
      const sorted = orderedBooks([rows[1], rows[2], rows[0]], field, asc);
      expect(sorted.map(b => b.bookKey)).toEqual(asc ? ['A', 'B', 'C'] : ['C', 'B', 'A']);
      expect(shelfCells(sorted, [section])).toEqual([section, rows[1]]);
    }
  }
  expect(shelfCells(orderedBooks(books.slice(0, 2), 'lastReadTime', false), folders.slice(1)))
    .toEqual([books[0], folders[1]]);
  expect(lastReadTime(book('untouched'))).toBeNull();
  const legacy = { ...book('legacy'), readingPercentage: .001 };
  expect(lastReadTime(legacy)).toBe(Date.parse(legacy.progressUpdateTimeIso));
  expect(orderedBooks([book('untouched'), books[0], legacy], 'lastReadTime', false)
    .map(b => b.bookKey)).toEqual(['legacy', 'A', 'untouched']);
});

it('uses natural volume numbers for both titles and authors', () => {
  const rows = [10, 2, 1].map(n => ({
    ...book(String(n)), title: '游记第' + n + '卷', author: 'Writer ' + n,
  }));
  for (const field of ['title', 'author']) {
    expect(orderedBooks(rows, field, true).map(b => b.bookKey)).toEqual(['1', '2', '10']);
    expect(orderedBooks(rows, field, false).map(b => b.bookKey)).toEqual(['10', '2', '1']);
  }
});

it('keeps an explicit reset dynamic and never borrows the other shelf’s manual order', async () => {
  const raw = { ...folder('Both', 'mixed'), manualOrder: '["E","D"]' };
  const reset = { ...raw, shelfOrders: JSON.stringify({ book: { keys: [] } }) };
  expect(folderKeys(raw, 'book', [books[3]])).toEqual(['D']);
  expect(folderKeys(reset, 'book', [books[3]])).toEqual([]);
  expect(folderKeys(reset, 'comic', [books[4]])).toEqual(['E']);
  const fetcher = vi.fn(async () => Response.json({}));
  vi.stubGlobal('fetch', fetcher);
  await saveOrder(raw, 'book', []);
  expect(JSON.parse((fetcher.mock.calls[0] as unknown as [string, RequestInit])[1].body as string))
    .toEqual({ hlc: raw.hlc, manualOrder: '[]', orderShelf: 'book' });
});

it('infers both sides from unfiltered live books and excludes trash, unassigned folders and root', () => {
  for (const view of ['book', 'comic'] as const) {
    const result = shelfFolders(folders, [...books, { ...book('T', 'OldEmpty'), isDeleted: true }], view);
    expect(result.visible.map(g => g.name)).toEqual(view === 'book'
      ? ['BookOnly', 'Both', 'NewEmpty'] : ['ComicOnly', 'Both', 'NewSeries']);
    expect(result.visible[1].shelf).toBe('mixed');
    expect(result.unassigned.map(g => g.name)).toEqual(['OldEmpty']);
  }
});

const cleanups: (() => void)[] = [];
afterEach(async () => {
  await act(async () => { while (cleanups.length) cleanups.pop()!(); });
  vi.unstubAllGlobals();
  vi.restoreAllMocks();
});

async function render(element: React.ReactNode, items = books, groups = folders) {
  vi.stubGlobal('IS_REACT_ACT_ENVIRONMENT', true);
  Object.assign(HTMLDialogElement.prototype, {
    showModal(this: HTMLDialogElement) { this.open = true; },
    close(this: HTMLDialogElement) { this.open = false; },
  });
  const host = document.createElement('div');
  const app = createRoot(host);
  const client = new QueryClient({ defaultOptions: { queries: { staleTime: Infinity, retry: false } } });
  client.setQueryData(['books', { showTrash: false }], { books: items });
  client.setQueryData(['books', { showTrash: true }], { books: [{ ...book('已删除'), isDeleted: true }] });
  client.setQueryData(['groups'], { groups });
  client.setQueryData(['tags'], { tags: [] });
  cleanups.push(() => { app.unmount(); client.clear(); });
  await act(async () => app.render(
    <QueryClientProvider client={client}><MemoryRouter><>{element}</></MemoryRouter></QueryClientProvider>,
  ));
  const click = async (label: string) => {
    const button = [...host.querySelectorAll('button')].find((b) => b.textContent?.trim() === label);
    expect(button, label).toBeTruthy();
    await act(async () => button!.click());
  };
  return { host, click };
}

it('pages 72 cells in the rendered grid and selects every result including unrendered books', async () => {
  const more = Array.from({ length: 76 }, (_, i) => folder('Folder' + i, 'book'));
  const all = [...books, ...more.map((g, i) => book('Z' + i, g.groupKey))];
  const { host, click } = await render(<BookshelfPage />, all, [...folders, ...more]);
  const cells = () => [...host.querySelectorAll<HTMLElement>('[data-folder],[data-book]')];
  expect(cells()).toHaveLength(72);
  expect(cells().slice(0, 3).map((el) => el.dataset.book ?? el.dataset.folder)).toEqual(['A', 'BookOnly', 'Both']);
  expect(host.querySelector('[data-recent-book]')).toBeNull(); // Visits alone have no saved position.
  await click('书架管理');
  expect(host.querySelector('details')?.textContent).not.toContain('ComicOnly');
  expect(host.querySelector('details')?.textContent).toContain('未归类空文件夹');
  expect(host.querySelector('details')?.textContent).toContain('Both · 本架 1 本');
  await click('批量整理');
  expect(host.querySelectorAll('[data-folder]')).toHaveLength(0);
  expect(host.querySelector('select[aria-label="批量整理"]')?.textContent).not.toContain('ComicOnly');
  expect(cells()).toHaveLength(72);
  await click('选中筛选结果 79 本');
  expect(host.textContent).toContain('已选 79 本');
  await click('取消');
  await click('显示更多（还有 7 项）');
  expect(cells()).toHaveLength(79);
  const input = host.querySelector('input[placeholder*="搜书名"]')!;
  await act(async () => {
    Object.getOwnPropertyDescriptor(HTMLInputElement.prototype, 'value')!.set!.call(input, 'Z7');
    input.dispatchEvent(new Event('input', { bubbles: true }));
  });
  expect(host.querySelectorAll('[data-folder]')).toHaveLength(0);
  expect(cells()).toHaveLength(7);
});

it('switching shelf changes management and all three book detail entry points share scoped choices', async () => {
  const { host, click } = await render(<BookshelfPage />);
  await click('漫画');
  await click('书架管理');
  expect(host.querySelector('details')?.textContent).toContain('NewSeries');
  expect(host.querySelector('details')?.textContent).not.toContain('BookOnly');
  for (const index of [0, 2]) {
    const view = await render(<BookDetail book={books[index]} books={books} groups={folders}
      tags={[]} open={() => {}} close={() => {}} done={() => {}} />);
    expect([...view.host.querySelectorAll('select:first-of-type')[0].querySelectorAll('option')]
      .map(o => o.value)).toEqual(index === 0
        ? [root, 'BookOnly', 'Both', 'NewEmpty'] : [root, 'ComicOnly', 'Both', 'NewSeries']);
  }
});

it('warns about both shelves only when renaming or dissolving a shared folder', async () => {
  const confirm = vi.fn((_message: string) => false);
  vi.stubGlobal('confirm', confirm);
  for (const owner of ['book', 'mixed'] as const) {
    const { host, click } = await render(<TaxonEditor view="book" close={() => {}} done={() => {}}
      target={{ kind: 'groups', item: folder('Atlas', owner) }} />);
    expect(!!host.querySelector('[role="note"]')).toBe(owner === 'mixed');
    await click('解散文件夹');
    expect(confirm.mock.calls.at(-1)![0].includes('书籍和漫画')).toBe(owner === 'mixed');
  }
});

it('continues a shelf filter into explicit library searches and restores it after closing or reading', async () => {
  const versions = books.map(b => ({ ...b, author: b.bookKey === 'B' ? '江岸' : '海边' }));
  const semantic = vi.spyOn(api, 'semanticStatus').mockResolvedValue({
    runtime: false, selected: 'off', models: [], books: 3, running: false, paused: false, failed: 0,
  });
  const library = vi.spyOn(api, 'searchLibrary').mockImplementation(async ({ q }) => ({
    query: q, scope: 'all', count: 1,
    hits: [{
      entityType: 'book', entityKey: 'D', bookKey: 'D', title: '另一架的书', fileSha256: 'v1',
      format: 'epub', chapter: '', locator: '', snippet: { pre: '', match: q, post: '' },
      sectionIndex: 0, sectionTotal: 1, rank: 0,
    }],
    status: { indexedBooks: 3, totalBooks: 3, totalPassages: 30, lastIndexedAtMs: 1, indexError: true },
  }));
  function Read() {
    const { state } = useLocation();
    const navigate = useNavigate();
    return <button onClick={() => navigate(-1)}>{state.shelfPage ? '从阅读返回' : '未保存书架'}</button>;
  }
  const { host, click } = await render(
    <Routes>
      <Route element={<AppShell />}>
        <Route path="/" element={<BookshelfPage />} />
        <Route path="/settings" element={<p>设置页</p>} />
      </Route>
      <Route path="/read/:key" element={<Read />} />
    </Routes>, versions,
  );
  document.body.append(host);
  cleanups.push(() => host.remove());
  const filter = () => host.querySelector<HTMLInputElement>('input[type=search]')!;
  const modal = () => host.querySelector<HTMLDialogElement>('dialog[open]')!;
  const type = (input: HTMLInputElement, text: string) => act(async () => {
    Object.getOwnPropertyDescriptor(HTMLInputElement.prototype, 'value')!.set!.call(input, text);
    input.dispatchEvent(new Event('input', { bubbles: true }));
  });
  const press = async (target: EventTarget, key: string, init?: KeyboardEventInit) => {
    await act(async () => {
      target.dispatchEvent(new KeyboardEvent('keydown', { bubbles: true, cancelable: true, key, ...init }));
    });
    await act(async () => { await new Promise(resolve => setTimeout(resolve, 10)); });
  };
  expect(host.querySelector('nav [data-testid="global-search-btn"]')).not.toBeNull();
  expect(host.querySelector('.anx-cloud-status')?.nextElementSibling).toBe(host.querySelector('.anx-search'));
  expect(host.querySelectorAll('[data-testid="global-search-btn"]')).toHaveLength(1);
  await act(async () => host.querySelector<HTMLElement>('[data-folder="BookOnly"]')!.click());
  await click('书架管理');
  await type(filter(), '江岸');
  expect(host.querySelectorAll('[data-book]')).toHaveLength(1);
  expect(host.querySelector('[data-book="B"]')).not.toBeNull();
  await press(filter(), 'Enter', { isComposing: true });
  expect(semantic).not.toHaveBeenCalled();
  expect(library).not.toHaveBeenCalled();
  const shelf = host.querySelector<HTMLElement>('main > .overflow-y-auto')!;
  shelf.scrollTop = 137;
  await press(filter(), 'Enter');
  expect(library).toHaveBeenCalledTimes(1);
  expect(library.mock.calls[0][0]).toMatchObject({ q: '江岸', scope: 'all' });
  expect(modal().querySelector('input')?.value).toBe('江岸');
  expect(host.querySelectorAll('input')).toHaveLength(1);
  expect(modal().querySelector('a')).toBeNull();
  await type(modal().querySelector('input')!, '仅全库使用');
  await act(async () => modal().dispatchEvent(new Event('cancel', { cancelable: true })));
  expect(filter().value).toBe('江岸');
  expect(shelf.scrollTop).toBe(137);
  expect(host.querySelector('select[aria-label="排序方式"]')).toBeTruthy();
  await press(window, 'k', { ctrlKey: true });
  expect(modal().querySelector('input')?.value).toBe('江岸');
  await act(async () => [...modal().querySelectorAll('button')]
    .find(button => button.textContent?.trim() === '返回书架')!.click());
  expect(filter().value).toBe('江岸');
  await act(async () => host.querySelector<HTMLButtonElement>('nav [aria-label="在全库查找"]')!.click());
  await act(async () => { await new Promise(resolve => setTimeout(resolve, 10)); });
  await act(async () => modal().querySelector<HTMLButtonElement>('[data-testid="global-search-hit-0"]')!.click());
  await click('打开书籍');
  await click('从阅读返回');
  expect(filter().value).toBe('江岸');
  expect(host.querySelector('select[aria-label="排序方式"]')).toBeTruthy();
  expect(host.querySelector<HTMLElement>('main > .overflow-y-auto')?.scrollTop).toBe(137);
  expect(host.querySelector('[data-book="B"]')).not.toBeNull();
  await click('回收站');
  const count = library.mock.calls.length;
  await type(filter(), '删除');
  await press(filter(), 'Enter');
  await press(window, 'k', { metaKey: true });
  expect(document.activeElement).toBe(filter());
  await act(async () => host.querySelector<HTMLButtonElement>('nav [aria-label="在全库查找"]')!.click());
  expect(document.activeElement).toBe(filter());
  expect(modal()).toBeNull();
  expect(library).toHaveBeenCalledTimes(count);
  expect(host.querySelector('[data-book="已删除"]')).not.toBeNull();
  await act(async () => host.querySelector<HTMLAnchorElement>('nav a[href="/settings"]')!.click());
  expect(host.querySelector('nav [data-testid="global-search-btn"]')).not.toBeNull();
  await press(window, 'k', { ctrlKey: true });
  expect(modal().querySelector('input')?.value).toBe('');
});

it.each(['epub', 'cbz'])('opens %s details directly and keeps cancellation and batch selection separate', async format => {
  const item = { ...book('海边来信', root, format), author: '', rating: 4.5, description: '两行简介' };
  const { host, click } = await render(<BookshelfPage />, [item], []);
  if (format === 'cbz') await click('漫画');
  const card = host.querySelector('article[data-book]')!;
  expect(card.textContent).toContain('★ 4.5');
  expect(card.textContent).not.toContain('两行简介');
  expect(card.textContent).not.toContain('移至回收站');
  await act(async () => card.querySelector<HTMLButtonElement>('[title="书籍详情"]')!.click());
  const detail = host.querySelector('dialog[aria-label="书籍详情"]')!;
  expect([...detail.querySelectorAll('footer > *')].map((el) => el.textContent?.trim())).toEqual([
    '移至回收站', '下载原件', ...(format === 'cbz' ? [] : ['另存新版']), '打开阅读', '保存修改',
  ]);
  expect(detail.querySelector('footer button:last-child')?.hasAttribute('disabled')).toBe(true);
  await click('移至回收站');
  expect(detail.querySelector('dialog li')?.textContent).toContain('海边来信');
  await click('取消');
  expect(detail.querySelector('dialog')).toBeNull();
  await act(async () => detail.querySelector<HTMLButtonElement>('[aria-label="关闭"]')!.click());
  await click('书架管理');
  await click('批量整理');
  expect(card.querySelector('[title="书籍详情"]')).toBeNull();
  expect(host.textContent).toContain('移至回收站');
});

it('separates recent books from comics, including books in folders but excluding finished and unavailable books', async () => {
  const started = (key: string, day: number, format = 'epub', group = root) => ({
    ...book(key, group, format, '2026-03-0' + day + 'T12:00:00Z'),
    readingPercentage: .001,
  });
  const { host, click } = await render(<BookshelfPage />, [
    started('earlier', 1), started('recent', 4, 'epub', 'BookOnly'), started('comic-1', 3, 'cbz'),
    started('comic-2', 5, 'cbz'), { ...started('finished', 9), readingPercentage: 1 },
    { ...started('missing', 8), hasFile: false }, { ...started('almost', 2), readingPercentage: .999 },
    { ...started('opened', 7), readingPercentage: 0 },
  ]);
  const keys = () => [...host.querySelectorAll<HTMLElement>('[data-recent-book]')].map((e) => e.dataset.recentBook);
  expect(keys()).toEqual(['recent', 'almost', 'earlier']);
  expect(host.querySelector('[data-recent-book="earlier"]')?.textContent).toContain('<1%');
  await click('漫画');
  expect(keys()).toEqual(['comic-2', 'comic-1']);
  await click('书籍');
  await act(async () => host.querySelector<HTMLElement>('[data-folder="BookOnly"]')!.click());
  expect(keys()).toEqual([]);
  await click('返回书架');
  expect(keys()).toEqual(['recent', 'almost', 'earlier']);
  await click('回收站');
  expect(keys()).toEqual([]);
});

it('keeps recent reading ordered by the last visit in list view and hides it while filtering', async () => {
  shelfPrefs.values = { bookshelfListView: true, sortField: 'title', sortOrder: 'ascending' };
  try {
    const { host, click } = await render(<BookshelfPage />, [
      { ...book('A', root, 'epub', '2026-01-01'), readingPercentage: .2 },
      { ...book('Z', root, 'epub', '2026-03-01'), readingPercentage: .98 },
    ], []);
    expect(host.querySelector('[data-book]')?.getAttribute('data-book')).toBe('A');
    expect(host.querySelector('[data-recent-book]')?.getAttribute('data-recent-book')).toBe('Z');
    await click('书架管理');
    await click('在读');
    expect(host.querySelector('[data-recent-book]')).toBeNull();
    expect(host.querySelectorAll('[data-book]')).toHaveLength(2);
  } finally {
    shelfPrefs.values = {};
  }
});
