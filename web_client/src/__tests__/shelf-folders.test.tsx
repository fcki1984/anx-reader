import { act } from 'react';
import { createRoot } from 'react-dom/client';
import { MemoryRouter } from 'react-router-dom';
import { QueryClient, QueryClientProvider } from '@tanstack/react-query';
import { afterEach, expect, it, vi } from 'vitest';
import type { CloudBook, CloudGroup } from '../api/types';
import { BookshelfPage } from '../pages/BookshelfPage';
import { BookDetail, TaxonEditor, saveOrder } from '../components/ShelfDialogs';
import { folderKeys, lastReadTime, orderedBooks, root, shelfCells, shelfFolders } from '../utils/shelf';

vi.mock('../theme/ThemeContext', () => ({ useAnxTheme: () => ({ prefs: {}, reduceMotion: false }) }));
vi.mock('../theme/sharedPreferences', () => ({
  useSharedPreferences: () => ({ checked: true, ready: true, values: {}, conflicts: [] }),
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
  expect(host.querySelector('section h2')?.textContent).toBe('A');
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
