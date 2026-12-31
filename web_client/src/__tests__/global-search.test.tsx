import { act } from 'react';
import { createRoot } from 'react-dom/client';
import { QueryClient, QueryClientProvider } from '@tanstack/react-query';
import { MemoryRouter } from 'react-router-dom';
import { afterEach, expect, it, vi } from 'vitest';
import { GlobalSearchModal, searchDestination } from '../components/GlobalSearchModal';
import type { SearchHit } from '../api/types';
import { api } from '../api/client';

const hit: SearchHit = {
  entityType: 'passage',
  entityKey: 'x#0',
  bookKey: 'md5:x',
  title: '江海',
  chapter: '第一章',
  locator: 'OEBPS/雪 山.xhtml',
  snippet: { pre: '', match: '渡口', post: '明月' },
  sectionIndex: 0,
  sectionTotal: 2,
  rank: 0,
  format: 'epub',
  fileSha256: 'hash',
  preview: '渡口明月',
};

it('uses the exact version, distinguishes page anchors from chapters and refuses unsafe locations', () => {
  const dest = (patch: Partial<SearchHit>) => searchDestination({ ...hit, ...patch });
  const uri = (patch: Partial<SearchHit>) => new URL(dest(patch)!, 'http://localhost');
  expect(uri({}).searchParams.get('sha')).toBe('hash');
  expect(uri({}).searchParams.get('cfi')).toBe(hit.locator);
  expect(uri({ entityType: 'book' }).searchParams.has('cfi')).toBe(false);
  expect(dest({ entityType: 'ai_session', entityKey: 's&x' })).toBe('/ai?session=s%26x');
  for (const format of ['mobi', 'azw3', 'fb2']) {
    expect(uri({ format, entityType: 'book' }).searchParams.has('cfi')).toBe(false);
    expect(dest({ format, entityType: 'book', fileSha256: null })).toBeUndefined();
    const cfi = 'epubcfi(/6/4!/4/2/1:22)';
    expect(uri({ format, entityType: 'note', locator: cfi }).searchParams.get('cfi')).toBe(cfi);
    expect(dest({ format, entityType: 'note', locator: 'epubcfi(/bad)' })).toBeUndefined();
    expect(dest({ format, entityType: 'passage', locator: cfi })).toBeUndefined();
  }
  expect(dest({ format: 'txt', locator: 'txt:section:1' })).toBeUndefined();
  expect(dest({ locator: 'https://example.test/' })).toBeUndefined();
  expect(dest({ fileSha256: null })).toBeUndefined();
  expect(dest({ format: 'pdf' })).toBeUndefined();
  expect(uri({ format: 'pdf', locator: 'epubcfi(/6/4)' }).searchParams.get('quote')).toBe('渡口');
  const sel = 'pdf-sel:v1:p=3&s=21&e=34';
  expect(uri({ format: 'pdf', entityType: 'note', locator: sel }).searchParams.get('cfi')).toBe(sel);
});

afterEach(() => {
  vi.useRealTimers();
  vi.restoreAllMocks();
  vi.unstubAllGlobals();
});

it('hides stale hits during debounce, cancels slow requests, and distinguishes errors from empty results', async () => {
  vi.stubGlobal('IS_REACT_ACT_ENVIRONMENT', true);
  vi.useFakeTimers();
  Object.assign(HTMLDialogElement.prototype, { showModal() {}, close() {} });
  const status = { totalBooks: 2, indexedBooks: 1, totalPassages: 1, lastIndexedAtMs: 5 };
  vi.spyOn(api, 'getSearchStatus').mockResolvedValue(status);
  let slow: AbortSignal | undefined;
  const fn = vi.spyOn(api, 'searchLibrary').mockImplementation(async (params, signal) => {
    if (params.q === 'slow') {
      slow = signal;
      return new Promise(() => {});
    }
    if (params.q === 'broken') throw Error('offline');
    return { hits: params.q === 'none' ? [] : [hit], query: params.q, scope: 'all', count: 1, status };
  });
  const el = document.createElement('div');
  const root = createRoot(el);
  const client = new QueryClient();
  const advance = async (ms = 10) =>
    act(async () => {
      await vi.advanceTimersByTimeAsync(ms);
    });
  try {
    await act(async () =>
      root.render(
        <MemoryRouter>
          <QueryClientProvider client={client}>
            <GlobalSearchModal open onClose={() => {}} />
          </QueryClientProvider>
        </MemoryRouter>,
      ),
    );
    const input = el.querySelector('input')!;
    const type = async (value: string) =>
      act(async () => {
        Object.getOwnPropertyDescriptor(HTMLInputElement.prototype, 'value')!.set!.call(input, value);
        input.dispatchEvent(new Event('input', { bubbles: true }));
      });
    await type('渡口');
    await advance(210);
    await advance();
    expect(el.textContent).toContain('明月');
    await type('slow');
    expect(el.textContent).not.toContain('明月');
    await advance(210);
    await advance();
    expect(fn).toHaveBeenCalledTimes(2);
    await type('broken');
    await advance(210);
    await advance();
    expect(slow?.aborted).toBe(true);
    expect(el.textContent).toContain('暂时无法搜索');
    await type('none');
    await advance(210);
    await advance();
    expect(el.textContent).toContain('已索引内容中暂无匹配');
  } finally {
    await act(async () => root.unmount());
    client.clear();
  }
});

it('opens physical PDF gap pages in a read-only preview and invalidates a replaced edition', async () => {
  vi.stubGlobal('IS_REACT_ACT_ENVIRONMENT', true);
  vi.useFakeTimers();
  Object.assign(HTMLDialogElement.prototype, { showModal() {}, close() {} });
  const status = {
    totalBooks: 1,
    indexedBooks: 0,
    totalPassages: 0,
    lastIndexedAtMs: 5,
    pdfGapBooks: 1,
    pdfGapPages: 291,
  };
  const page = {
    bookKey: 'book:1',
    title: '翻过山丘',
    fileSha256: 'edition',
    totalPages: 291,
    gapPages: 291,
    ranges: [
      [1, 75, 'sparse'],
      [76, 291, 'empty'],
    ] as [number, number, 'sparse' | 'empty'][],
  };
  vi.spyOn(api, 'getSearchStatus').mockResolvedValue(status);
  const details = vi.spyOn(api, 'getPdfTextGaps').mockResolvedValue({ books: [page], hasMore: false });
  const close = vi.fn();
  const client = new QueryClient();
  const el = document.createElement('div');
  const root = createRoot(el);
  const settle = async () =>
    act(async () => {
      await vi.advanceTimersByTimeAsync(50);
    });
  const click = async (text: string) => {
    const target = [...el.querySelectorAll('button')].find((item) => item.textContent?.includes(text));
    expect(target, text).toBeTruthy();
    await act(async () => target!.click());
    await settle();
  };
  try {
    await act(async () =>
      root.render(
        <MemoryRouter>
          <QueryClientProvider client={client}>
            <GlobalSearchModal open onClose={close} />
          </QueryClientProvider>
        </MemoryRouter>,
      ),
    );
    await settle();
    expect(details).not.toHaveBeenCalled();
    await click('查看书名和页码');
    expect(el.textContent).toContain('翻过山丘');
    expect(el.textContent).toContain('第 1–75 页 · 文字较少');
    expect(el.textContent).toContain('保存校正');
    expect(el.textContent).toContain('手动更新索引');
    expect(el.textContent).toContain('已设置的定时任务');
    await click('第 76–291 页');
    expect(el.querySelector('img')?.src).toContain('/api/pdf/book%3A1/thumbnail/76?sha=edition');
    await click('下一页');
    expect(el.querySelector('img')?.src).toContain('/thumbnail/77?sha=edition');
    expect(close).not.toHaveBeenCalled();
    details.mockResolvedValue({ books: [{ ...page, fileSha256: 'replacement' }], hasMore: false });
    await act(async () => {
      await client.invalidateQueries({ queryKey: ['searchStatus'] });
    });
    await settle();
    expect(el.textContent).toContain('书籍或文字层已更新');
    expect(el.textContent).not.toContain('从这里继续读');
    expect(el.querySelector('img')).toBeNull();
    await click('返回页码');
    await click('第 1–75 页');
    await click('从这里继续读');
    expect(close).toHaveBeenCalledTimes(1);
  } finally {
    await act(async () => root.unmount());
    client.clear();
  }
});

it('keeps exact sources and related passages distinct, including when the model fails', async () => {
  vi.stubGlobal('IS_REACT_ACT_ENVIRONMENT', true);
  vi.useFakeTimers();
  Object.assign(HTMLDialogElement.prototype, { showModal() {}, close() {} });
  const status = { totalBooks: 2, indexedBooks: 2, totalPassages: 4, lastIndexedAtMs: 5 };
  vi.spyOn(api, 'getSearchStatus').mockResolvedValue(status);
  vi.spyOn(api, 'semanticStatus').mockResolvedValue({
    runtime: true, selected: 'bge', books: 2, failed: 0, paused: false, running: false,
    models: [{ key: 'bge', id: 'bge', title: 'BGE', dimensions: 512, modelBytes: 24010842,
      tokenizerBytes: 439125, source: 'mounted', imported: false, available: true, readyBooks: 1,
      total: 4, done: 4, stored: 4 }],
  });
  const cfi = 'epubcfi(/6/2!/4/2/1:22)';
  const preview = vi.spyOn(api, 'previewSearchEpub').mockResolvedValue({
    cfi, before: '', after: '', hasEarlier: false, hasLater: false,
  });
  const pdfPage = {
    ...hit, format: 'pdf', bookKey: 'pdf', entityKey: 'pdf#0', chapter: '第 1 页', locator: 'epubcfi(/6/2)',
    preview: '渡口边的旧码头', snippet: { pre: '', match: '渡口', post: '边的旧码头' },
  };
  let fail = false, failLiteral = false;
  const search = vi.spyOn(api, 'searchLibrary').mockImplementation(async (params) => {
    if (params.semanticModel && fail) throw Error('encoder unavailable');
    if (!params.semanticModel && failLiteral) throw Error('index unavailable');
    const hits = params.semanticModel ? [
      { ...hit, entityKey: 'semantic:repeat', locator: cfi },
      { ...hit, entityKey: 'semantic:another', locator: cfi, preview: '水边有一艘小船',
        snippet: { pre: '', match: '', post: '水边有一艘小船' } },
      { ...pdfPage, entityKey: 'semantic:page1' },
      { ...pdfPage, entityKey: 'semantic:page2', chapter: '第 2 页', locator: 'epubcfi(/6/4)', sectionIndex: 1 },
    ] : [hit, { ...hit, entityKey: 'old#1', preview: '渡船抵达港口' }, pdfPage];
    return { hits, query: params.q, scope: 'passages', count: hits.length, status };
  });
  const client = new QueryClient();
  const el = document.createElement('div');
  const root = createRoot(el);
  const settle = () => act(async () => { await vi.advanceTimersByTimeAsync(30); });
  const click = async (label: string) => {
    const button = [...el.querySelectorAll('button')].find((item) => item.textContent?.includes(label));
    expect(button, label).toBeTruthy();
    await act(async () => button!.click());
    await settle();
  };
  try {
    await act(async () => root.render(
      <MemoryRouter><QueryClientProvider client={client}>
        <GlobalSearchModal open onClose={() => {}} />
      </QueryClientProvider></MemoryRouter>,
    ));
    await settle();
    await click('语义');
    const input = el.querySelector('input')!;
    await act(async () => {
      Object.getOwnPropertyDescriptor(HTMLInputElement.prototype, 'value')!.set!.call(input, '渡口');
      input.dispatchEvent(new Event('input', { bubbles: true }));
    });
    await settle();
    expect(search).not.toHaveBeenCalled();
    await click('搜索');
    expect(search.mock.calls.map(([p]) => [p.q, p.exact, p.semanticModel])).toEqual(
      expect.arrayContaining([['渡口', true, undefined], ['渡口', undefined, 'bge']]),
    );
    expect(el.textContent).toContain('精确匹配');
    expect(el.textContent).toContain('相关段落');
    const rows = [...el.querySelectorAll('[data-testid^="global-search-hit-"]')];
    expect(rows.filter((r) => r.textContent?.includes('第 1 页'))).toHaveLength(1);
    expect(rows.filter((r) => r.textContent?.includes('第 2 页'))).toHaveLength(1);
    expect(rows).toHaveLength(4);
    await click('渡口明月');
    expect(preview).toHaveBeenCalledTimes(1);
    expect(el.querySelector('[data-testid="global-search-continue"]')).toBeTruthy();
    await click('返回结果');
    await click('水边有一艘小船');
    expect(preview).toHaveBeenCalledTimes(1);
    expect(el.querySelector('[data-testid="global-search-continue"]')).toBeTruthy();
    await click('返回结果');
    fail = true;
    await act(async () => { await client.invalidateQueries({ queryKey: ['globalSearch', 'related'] }); });
    await settle();
    expect(el.textContent).toContain('无法查找相关段落');
    expect(el.textContent).toContain('渡口明月');
    expect(el.textContent).not.toContain('水边有一艘小船');
    fail = false;
    failLiteral = true;
    await act(async () => { await client.invalidateQueries({ queryKey: ['globalSearch'] }); });
    await settle();
    expect(el.textContent).toContain('无法查找精确匹配');
    expect(el.textContent).toContain('水边有一艘小船');
  } finally {
    await act(async () => root.unmount());
    client.clear();
  }
});
