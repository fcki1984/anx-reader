import { act } from 'react';
import { MemoryRouter } from 'react-router-dom';
import { indexApi, type IndexBook, type Catalog } from '../api/indexCatalog';
import { createRoot } from 'react-dom/client';
import { QueryClient, QueryClientProvider } from '@tanstack/react-query';
import { afterEach, expect, it, vi } from 'vitest';
import { IndexManagement } from '../components/IndexManagement';
import { api, ApiError } from '../api/client';
import type { IndexSchedule, SemanticStatus } from '../api/types';

const manual: IndexSchedule = {
  revision: 0,
  enabled: false,
  mode: 'keywords',
  time: '03:00',
  utcOffsetMinutes: 0,
};
const update: IndexBook = {
  bookKey: 'key',
  fileSha256: 'sha',
  title: '山下',
  author: '李云',
  keywords: 'stale',
  format: 'epub',
  passages: 0,
};
const library: Catalog = {
  selected: 'off',
  tasks: [],
  books: [
    update,
    { ...update, bookKey: 'new', fileSha256: 'new', title: '山上', keywords: 'missing' },
    { ...update, bookKey: 'lost', fileSha256: null, title: '远山', keywords: 'unavailable' },
    { ...update, bookKey: 'done', title: '归来', keywords: 'current' },
  ],
};
const status = {
  totalBooks: 4,
  indexedBooks: 1,
  totalPassages: 10,
  lastIndexedAtMs: 10,
  pendingBooks: 2,
  staleBooks: 1,
  unindexedBooks: 1,
  unavailableBooks: 1,
};
afterEach(() => {
  vi.restoreAllMocks();
  vi.unstubAllGlobals();
  vi.useRealTimers();
});
async function fixture(initial = manual, data = library) {
  vi.stubGlobal('IS_REACT_ACT_ENVIRONMENT', true);
  vi.useFakeTimers();
  const client = new QueryClient({ defaultOptions: { queries: { retry: false } } });
  const el = document.createElement('main');
  const root = createRoot(el);
  document.body.append(el);
  const model: SemanticStatus = {
    selected: data.selected,
    books: data.books.length,
    runtime: true,
    running: false,
    paused: false,
    failed: 1,
    models: ['e5', 'bge'].map((key) => ({
      key,
      id: key,
      title: key.toUpperCase(),
      dimensions: 384,
      modelBytes: 128,
      tokenizerBytes: 100,
      stored: 0,
      source: 'mounted',
      imported: false,
      available: true,
      readyBooks: 1,
      total: 5,
      done: 2,
    })),
  };
  vi.spyOn(api, 'semanticStatus').mockResolvedValue(model);
  const semantic = vi.spyOn(api, 'changeSemantic').mockResolvedValue(model);
  const catalog = vi.spyOn(indexApi, 'catalog').mockResolvedValue(data);
  const keyword = vi.spyOn(indexApi, 'updateKeywords').mockResolvedValue(status);
  const read = vi.spyOn(api, 'getIndexSchedule').mockResolvedValue(initial);
  vi.spyOn(api, 'getSearchStatus').mockResolvedValue(status);
  const start = vi.spyOn(api, 'startKeywordIndex').mockResolvedValue(status);
  const save = vi
    .spyOn(api, 'saveIndexSchedule')
    .mockImplementation(async (plan) => ({ ...plan, revision: plan.revision + 1 }));
  const advance = () =>
    act(async () => {
      await vi.advanceTimersByTimeAsync(30);
    });
  const click = async (button: HTMLElement) => {
    await act(async () => button.click());
    await advance();
  };
  const button = (name: string) =>
    Array.from(el.querySelectorAll('button')).find((b) => b.textContent === name)!;
  await act(async () =>
    root.render(
      <QueryClientProvider client={client}>
        <MemoryRouter>
          <IndexManagement />
        </MemoryRouter>
      </QueryClientProvider>,
    ),
  );
  await advance();
  const close = () => {
    act(() => root.unmount());
    el.remove();
    client.clear();
  };
  return { el, read, save, start, click, button, advance, close, keyword, semantic, catalog, client };
}

it('sends only actionable editions and requires explicit confirmation to rebuild', async () => {
  const { el, start, keyword, click, button, close } = await fixture();
  try {
    expect(start).not.toHaveBeenCalled();
    expect(keyword).not.toHaveBeenCalled();
    expect(api.changeSemantic).not.toHaveBeenCalled();
    expect(el.textContent).toContain('关键词 1 / 3 本');
    expect(el.textContent).toContain('另有 1 本缺原件');
    expect(el.textContent).not.toContain('更新语义');
    expect(el.querySelectorAll('article')).toHaveLength(3);
    await click(el.querySelector('[aria-label="更新《山下》关键词索引"]')!);
    expect(keyword).toHaveBeenLastCalledWith({ key: 'sha' });
    await click(button('更新关键词（2）'));
    expect(keyword).toHaveBeenLastCalledWith({ key: 'sha', new: 'new' });
    await click(button('未建'));
    expect(el.querySelectorAll('article')).toHaveLength(1);
    await click(button('更新关键词（1）'));
    expect(keyword).toHaveBeenLastCalledWith({ new: 'new' });
    const confirm = vi.spyOn(window, 'confirm').mockReturnValueOnce(false).mockReturnValueOnce(true);
    await click(button('重建全部关键词索引'));
    expect(start).not.toHaveBeenCalled();
    await click(button('重建全部关键词索引'));
    expect(confirm).toHaveBeenCalledTimes(2);
    expect(start).toHaveBeenCalledWith(true);
  } finally {
    close();
  }
});

it('keeps the active model separate and filters, selects and continues only missing work', async () => {
  const books: IndexBook[] = [
    { ...update, keywords: 'current', semantic: 'partial', done: 2, total: 5 },
    {
      ...update,
      bookKey: 'second',
      title: '河畔',
      fileSha256: 'new',
      keywords: 'stale',
      semantic: 'current',
    },
    { ...update, bookKey: 'both', title: '海边', fileSha256: 'both', keywords: 'stale', semantic: 'missing' },
    {
      ...update,
      bookKey: 'bad',
      title: '破损书',
      keywords: 'failed',
      semantic: 'failed',
      format: 'pdf',
      reason: '提取 PDF 页文字失败',
    },
    {
      ...update,
      bookKey: 'out',
      title: '图册',
      keywords: 'unsupported',
      semantic: 'unsupported',
      format: 'cbz',
    },
    { ...update, bookKey: 'empty', title: '空白页', keywords: 'empty', semantic: 'empty', format: 'pdf' },
    { ...update, bookKey: 'limit', title: '长书', keywords: 'limited', semantic: 'limited', format: 'pdf' },
  ];
  const { el, keyword, click, button, close, semantic, advance, client, catalog } = await fixture(manual, {
    selected: 'e5',
    books,
    tasks: [{ kind: 'e5', atMs: 42, failures: [{ bookKey: 'bad', reason: 'PDF 缺少完整的可用正文' }] }],
  });
  try {
    expect(el.textContent).toContain('语义 · E5');
    expect(el.textContent).not.toContain('语义 · BGE');
    expect(el.textContent).not.toContain('本未完成');
    expect(el.textContent).toContain('2 / 5 段');
    expect(el.textContent).toContain('《破损书》 · PDF 缺少完整的可用正文');
    expect(el.querySelector('article[aria-label="河畔 索引状态"]')?.textContent).not.toContain('失败');
    expect(el.querySelector('article[aria-label="空白页 索引状态"] button')).toBeNull();
    expect(el.querySelector('article[aria-label="长书 索引状态"] button')).toBeNull();
    expect(el.querySelector('article[aria-label="破损书 索引状态"]')?.textContent).toContain(
      '请先重试关键词提取',
    );
    await click(button('更新语义（2）'));
    expect(semantic).toHaveBeenLastCalledWith('build', 'e5', undefined, {
      selection: { key: 'sha', both: 'both' },
    });
    expect(keyword).not.toHaveBeenCalled();
    await click(button('待继续'));
    await click(el.querySelector('[aria-label="继续《山下》语义索引"]')!);
    expect(semantic).toHaveBeenLastCalledWith('build', 'e5', undefined, { selection: { key: 'sha' } });
    await click(button('已过期'));
    expect(button('更新语义（0）').disabled).toBe(true);
    await click(el.querySelector('[aria-label="选择《河畔》"]')!);
    await click(button('更新所选关键词（1）'));
    expect(keyword).toHaveBeenLastCalledWith({ second: 'new' });
    expect(button('更新所选关键词（1）')).toBeDefined();
    await click(button('全部'));
    expect(el.textContent).not.toMatch(/图册|CBZ|不适用/);
    await click(el.querySelector('[aria-label="选择《河畔》"]')!);
    catalog.mockResolvedValue({
      selected: 'e5',
      books: books.filter((b) => b.bookKey !== 'second'),
      tasks: [],
    });
    await act(async () => {
      await client.invalidateQueries({ queryKey: ['searchStatus', 'catalog'] });
    });
    await advance();
    expect(el.textContent).toContain('所选书籍或版本已变化');
    expect(button('更新所选关键词（0）').disabled).toBe(true);
    expect(keyword).toHaveBeenCalledTimes(1);
  } finally {
    close();
  }
});

it('keeps homonymous editions distinguishable and protects single-book removal', async () => {
  const books: IndexBook[] = ['abcdef012345', '0123456789ab'].map((sha) => ({
    ...update,
    bookKey: sha,
    fileSha256: sha,
    keywords: 'current',
    semantic: 'current',
  }));
  const { el, click, button, close } = await fixture(manual, { selected: 'e5', books, tasks: [] });
  const clear = vi.spyOn(indexApi, 'clearSemantic').mockResolvedValue({});
  const ask = vi.spyOn(window, 'confirm').mockReturnValueOnce(false).mockReturnValueOnce(true);
  try {
    await click(button('全部'));
    expect(el.textContent).toContain('山下 · abcdef01');
    expect(el.textContent).toContain('山下 · 01234567');
    const remove = button('清除本书语义索引');
    await click(remove);
    expect(clear).not.toHaveBeenCalled();
    await click(remove);
    expect(ask).toHaveBeenCalledTimes(2);
    expect(clear).toHaveBeenCalledWith('e5', books[0]);
  } finally {
    close();
  }
});

it('previews physical PDF pages, binds the manual review link and never starts a job', async () => {
  const { el, start, keyword, click, button, close, semantic } = await fixture(manual, {
    selected: 'off',
    tasks: [],
    books: [
      {
        ...update,
        format: 'pdf',
        keywords: 'current',
        gapPages: 3,
        ranges: [
          [2, 2, 'sparse'],
          [5, 5, 'sparse'],
          [8, 8, 'empty'],
        ],
      },
    ],
  });
  try {
    expect(el.textContent).toContain('PDF 待核对 3 页');
    expect(el.querySelector('img')).toBeNull();
    await click(button('PDF 核对'));
    expect(el.textContent).toContain('未提取到文字第 8 页');
    expect(el.textContent).toContain('文字较少第 2 页第 5 页');
    await click(button('第 5 页'));
    expect(el.querySelector('img')!.getAttribute('src')).toContain('/api/pdf/key/thumbnail/5?sha=sha');
    const link = new URL(el.querySelector('a')!.getAttribute('href')!, 'http://localhost');
    expect(link.pathname).toBe('/read/key');
    expect(Object.fromEntries(link.searchParams)).toEqual({ cfi: 'epubcfi(/6/10)', sha: 'sha', review: '1' });
    await click(button('第 8 页'));
    expect(el.querySelector('img')!.getAttribute('src')).toContain('/thumbnail/8?sha=sha');
    await click(button('收起预览'));
    expect(el.querySelector('img')).toBeNull();
    expect(start).not.toHaveBeenCalled();
    expect(keyword).not.toHaveBeenCalled();
    expect(semantic).not.toHaveBeenCalled();
  } finally {
    close();
  }
});

it('remains manual until saved, persists a location-independent time, and can disable daily builds', async () => {
  const { el, save, start, click, button, advance, close } = await fixture();
  try {
    const toggle = el.querySelector<HTMLInputElement>('[aria-label="定时索引"] input')!;
    expect(toggle.checked).toBe(false);
    await click(toggle);
    const mode = el.querySelector<HTMLSelectElement>('[aria-label="定时索引类型"]')!;
    await act(async () => {
      mode.value = 'both';
      mode.dispatchEvent(new Event('change', { bubbles: true }));
    });
    await advance();
    expect(el.textContent).toContain('语义索引将跳过');
    expect(save).not.toHaveBeenCalled();
    await click(button('保存计划'));
    expect(save.mock.calls[0][0]).toEqual({
      ...manual,
      enabled: true,
      mode: 'both',
      utcOffsetMinutes: -new Date().getTimezoneOffset(),
    });
    expect(start).not.toHaveBeenCalled();
    await click(toggle);
    await click(button('保存计划'));
    expect(save.mock.calls[1][0]).toMatchObject({ revision: 1, enabled: false, mode: 'both' });
    expect(el.textContent).toContain('仅手动更新');
  } finally {
    close();
  }
});

it('does not rebase a stale edit on another browser’s updated plan', async () => {
  const { el, read, save, click, button, close } = await fixture({
    ...manual,
    revision: 2,
    enabled: true,
    utcOffsetMinutes: 480,
  });
  try {
    expect(el.textContent).toContain('UTC+08:00');
    await click(el.querySelector('[aria-label="定时索引"] input')!);
    read.mockResolvedValue({ ...manual, time: '12:34', enabled: true, revision: 3 });
    save.mockRejectedValueOnce(new ApiError(409, 'schedule_changed', 'stale'));
    await click(button('保存计划'));
    expect(button('保存计划').disabled).toBe(true);
    expect(el.textContent).toContain('另一处已修改计划');
    await click(button('取消'));
    expect(el.querySelector<HTMLInputElement>('input[type=time]')!.value).toBe('12:34');
    expect(save).toHaveBeenCalledTimes(1);
  } finally {
    close();
  }
});

it('explains full but unequal coverage, hides comics and independent PDF checks from the library catalog', async () => {
  const ready: IndexBook = { ...update, keywords: 'current', semantic: 'current' };
  const comic: IndexBook = { ...ready, keywords: 'unsupported', semantic: 'unsupported', format: 'cbz' };
  const books: IndexBook[] = [
    ...Array.from({ length: 79 }, (_, i) => ({ ...ready, title: '合成书 ' + i, bookKey: 'epub-' + i })),
    { ...ready, bookKey: 'pdf', format: 'pdf', title: '合成页', gapPages: 45 },
    { ...ready, bookKey: 'mobi', format: 'mobi', title: '河边的树', semantic: 'unsupported' },
    ...Array.from({ length: 17 }, (_, i) => ({ ...comic, format: i ? 'cbz' : 'CBZ', title: '合成漫画 ' + i, bookKey: 'comic-' + i })),
  ];
  const { el, close, click, start, keyword, semantic } = await fixture(manual, {
    selected: 'e5',
    books,
    tasks: [{ kind: 'keywords', atMs: 42, failures: [{ bookKey: 'comic-0', reason: '漫画任务' }] }],
  });
  try {
    expect(el.textContent).toContain('关键词 81 / 81 本');
    expect(el.textContent).toContain('语义 80 / 80 本');
    expect(el.textContent).toContain('《河边的树》（MOBI）仅计入关键词，当前语义索引不支持此格式。');
    expect(el.textContent).toContain('PDF 待核对 45 页');
    expect(el.textContent).toContain('不代表整本书未建索引');
    expect(el.textContent).toContain('暂无待处理的索引');
    expect(el.textContent).not.toMatch(/CBZ|合成漫画|不支持正文索引，未计入统计|漫画任务/);
    const all = [...el.querySelectorAll('button')].find((item) => item.textContent === '全部')!;
    await click(all);
    expect(el.textContent).not.toMatch(/CBZ|合成漫画|漫画任务/);
    expect(el.textContent).toContain('待处理 0 本');
    const query = el.querySelector<HTMLInputElement>('input[type=search]')!;
    await act(async () => {
      Object.getOwnPropertyDescriptor(HTMLInputElement.prototype, 'value')!.set!.call(query, ' pDf ');
      query.dispatchEvent(new Event('input', { bubbles: true }));
    });
    expect(el.querySelectorAll('article')).toHaveLength(1);
    expect(el.querySelector('article')!.textContent).toContain('合成页');
    expect(start).not.toHaveBeenCalled();
    expect(keyword).not.toHaveBeenCalled();
    expect(semantic).not.toHaveBeenCalled();
  } finally {
    close();
  }
});

it('lists every keyword-only edition, omits unavailable files and keeps pending work selectable', async () => {
  const base: IndexBook = { ...update, format: 'mobi', semantic: 'unsupported', keywords: 'current' };
  const books: IndexBook[] = [
    { ...base, bookKey: 'first', fileSha256: 'aaaaaaaa1111' },
    { ...base, bookKey: 'second', fileSha256: 'bbbbbbbb2222', keywords: 'missing' },
    { ...base, bookKey: 'third', title: '海风', format: 'txt', keywords: 'failed' },
    { ...base, bookKey: 'lost', title: '无原件', keywords: 'unavailable', fileSha256: null },
    { ...update, bookKey: 'shared', title: '有待处理', keywords: 'current', semantic: 'missing' },
  ];
  const { el, close, click, button } = await fixture(manual, { selected: 'e5', books, tasks: [] });
  try {
    expect(el.textContent).toContain('关键词 2 / 4 本');
    expect(el.textContent).toContain('语义 0 / 1 本');
    expect(el.textContent).toContain('另有 1 本缺原件');
    const only = [...el.querySelectorAll('summary')].find((s) => s.textContent?.includes('仅计入关键词'))!;
    expect(only.textContent).toContain('2 本 MOBI、1 本 TXT');
    await click(only);
    const list = only.parentElement!;
    expect(list.querySelectorAll('li')).toHaveLength(3);
    expect(list.textContent).toContain('《山下 · aaaaaaaa》（MOBI）');
    expect(list.textContent).toContain('《山下 · bbbbbbbb》（MOBI）');
    expect(list.textContent).toContain('《海风》（TXT）');
    expect(list.textContent).not.toMatch(/无原件|有待处理/);
    expect(button('更新关键词（2）').disabled).toBe(false);
    expect(button('更新语义（1）').disabled).toBe(false);
    await click(button('未建'));
    expect(el.querySelectorAll('article')).toHaveLength(2);
    expect(only.parentElement!.querySelectorAll('li')).toHaveLength(3);
  } finally {
    close();
  }
});

it('offers a manual update for old boundaries and distinguishes source text from encoded segments', async () => {
  const { el, close, button, click, keyword, semantic } = await fixture(manual, {
    selected: 'e5',
    tasks: [],
    books: [
      { ...update, keywords: 'current', boundaryGaps: true, semantic: 'current' },
      { ...update, bookKey: 'legacy', keywords: 'limited', boundaryGaps: true, semantic: 'limited' },
      {
        ...update,
        bookKey: 'short',
        format: 'mobi',
        keywords: 'limited',
        semantic: 'limited',
        passages: 25,
        done: 3,
        total: 14,
        reason: '章节资源无法读取。',
      },
    ],
  });
  try {
    expect(el.textContent).toContain('关键词 0 / 3 本');
    expect(el.textContent).toContain('语义 1 / 3 本');
    expect(el.textContent).toContain('旧版索引可能漏掉长文或跨段内容');
    expect(el.textContent).toContain('已收录 25 段正文。章节资源无法读取');
    expect(el.textContent).toContain('已编码 3 段，未参加语义检索。章节资源无法读取');
    expect(keyword).not.toHaveBeenCalled();
    await click(button('更新关键词（2）'));
    expect(keyword).toHaveBeenCalledWith({ key: 'sha', legacy: 'sha' });
    expect(semantic).not.toHaveBeenCalled();
  } finally {
    close();
  }
});

it('displays the next recovery attempt without the browser starting a build', async () => {
  const { el, start, save, close } = await fixture({
    ...manual,
    enabled: true,
    revision: 1,
    last: { mode: 'keywords', state: 'busy', atMs: Date.now() },
    dueAtMs: Date.now() - 10000,
    nextRunMs: Date.now() + 10000,
  });
  try {
    expect(el.textContent).toContain('待补建 · 下次尝试');
    expect(el.textContent).toContain('等待补建');
    expect(start).not.toHaveBeenCalled();
    expect(save).not.toHaveBeenCalled();
  } finally {
    close();
  }
});
