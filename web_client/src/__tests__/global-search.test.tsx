import { act } from 'react';
import { createRoot } from 'react-dom/client';
import { QueryClient, QueryClientProvider } from '@tanstack/react-query';
import { MemoryRouter, useLocation } from 'react-router-dom';
import { afterEach, expect, it, vi } from 'vitest';
import { GlobalSearchModal, searchDestination } from '../components/GlobalSearchModal';
import type { SearchHit } from '../api/types';
import { api, ApiError } from '../api/client';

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
  expect(uri({ format: 'pdf', locator: 'epubcfi(/6/4)' }).searchParams.has('quote')).toBe(false);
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
  vi.spyOn(api, 'semanticStatus').mockResolvedValue({
    runtime: false, selected: 'off', books: 0, failed: 0, paused: false, running: false, models: [],
  });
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

it('links to settings only for affected results, and never opens PDF lists or rebuilds in search', async () => {
  vi.stubGlobal('IS_REACT_ACT_ENVIRONMENT', true);
  vi.useFakeTimers();
  Object.assign(HTMLDialogElement.prototype, { showModal() {}, close() {} });
  const status = {
    totalBooks: 3, indexedBooks: 1, totalPassages: 1, lastIndexedAtMs: 5,
    staleBooks: 1, extractionFailedBooks: 1, pdfGapBooks: 1, pdfGapPages: 12,
  };
  vi.spyOn(api, 'semanticStatus').mockResolvedValue({
    runtime: false, selected: 'off', books: 2, failed: 1, paused: false, running: false, models: [],
  });
  const details = vi.spyOn(api, 'getPdfTextGaps');
  const rebuild = vi.spyOn(api, 'startKeywordIndex');
  const search = vi.spyOn(api, 'searchLibrary').mockImplementation(async ({ q, scope }) => ({
    hits: [], query: q, scope: scope!, count: 0, status,
  }));
  const close = vi.fn();
  const client = new QueryClient();
  const el = document.createElement('div');
  const root = createRoot(el);
  const settle = () => act(async () => { await vi.advanceTimersByTimeAsync(50); });
  const click = async (label: string) => {
    const target = [...el.querySelectorAll('button')].find((item) => item.textContent === label);
    expect(target, label).toBeTruthy();
    await act(async () => target!.click());
    await settle();
  };
  try {
    await act(async () => root.render(
      <MemoryRouter><QueryClientProvider client={client}>
        <GlobalSearchModal open initialQuery="渡口" onClose={close} />
      </QueryClientProvider></MemoryRouter>,
    ));
    await settle();
    expect(search).toHaveBeenCalledTimes(1);
    expect(el.querySelector('input')?.value).toBe('渡口');
    expect(el.textContent).toContain('1 本关键词索引已过期');
    expect(el.textContent).toContain('1 本正文提取失败');
    expect(el.textContent).toContain('12 页 PDF 文字缺失或较少');
    expect(el.querySelector('a')?.getAttribute('href')).toBe('/settings?section=index');
    expect(el.textContent).not.toMatch(/更新关键词索引|管理语义索引|查看书名和页码|语义检索未启用/);
    expect(el.querySelector('[data-testid="global-search-pdf-gaps"]')).toBeNull();
    for (const scope of ['书目', '笔记与想法', 'AI 对话']) {
      await click(scope);
      expect(el.querySelector('a')).toBeNull();
      expect(el.textContent).not.toMatch(/索引|PDF|语义/);
    }
    await click('正文');
    expect(search.mock.calls.at(-1)?.[0]).toMatchObject({ scope: 'passages', exact: true });
    expect(el.textContent).not.toContain('语义检索未启用');
    await click('语义');
    expect(el.textContent).toContain('语义检索未启用');
    expect(search.mock.calls.every(([request]) => !request.semanticModel)).toBe(true);
    expect(el.querySelectorAll('a')).toHaveLength(1);
    await act(async () => el.querySelector('a')!.click());
    expect(close).toHaveBeenCalledOnce();
    expect(details).not.toHaveBeenCalled();
    expect(rebuild).not.toHaveBeenCalled();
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
  let fail = false, failLiteral = false, changed = false;
  const search = vi.spyOn(api, 'searchLibrary').mockImplementation(async (params) => {
    if (params.semanticModel && changed) throw new ApiError(409, 'semantic_changed', 'changed');
    if (params.semanticModel && fail) throw Error('encoder unavailable');
    if (!params.semanticModel && failLiteral) throw Error('index unavailable');
    const hits = params.semanticModel ? [
      { ...hit, entityKey: 'semantic:repeat', locator: cfi },
      { ...hit, entityKey: 'semantic:another', locator: cfi, preview: '水边有一艘小船',
        snippet: { pre: '', match: '', post: '水边有一艘小船' } },
      { ...pdfPage, entityKey: 'semantic:page1' },
      { ...pdfPage, entityKey: 'semantic:page2', chapter: '第 2 页', locator: 'epubcfi(/6/4)', sectionIndex: 1 },
    ] : [hit, { ...hit, entityKey: 'old#1', preview: '渡船抵达港口' }, pdfPage,
      { ...hit, entityKey: 'more', preview: '渡口还有一棵树', snippet: { pre: '', match: '渡口', post: '还有一棵树' } }];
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
    expect(el.querySelector('a')).toBeNull();
    await click('正文');
    expect(el.querySelector('a')).toBeNull();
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
    expect(el.textContent).toContain('1 本未建语义索引');
    expect(el.textContent).toContain('相关段落');
    const rows = [...el.querySelectorAll('[data-testid^="global-search-hit-"]')];
    expect(rows.filter((r) => r.textContent?.includes('第 1 页'))).toHaveLength(1);
    expect(rows.filter((r) => r.textContent?.includes('第 2 页'))).toHaveLength(1);
    expect(rows).toHaveLength(4);
    expect(el.textContent).not.toContain('还有一棵树');
    await click('查看本页全部 3 处原句');
    expect(el.textContent).toContain('还有一棵树');
    await click('收起原句');
    expect(el.textContent).not.toContain('还有一棵树');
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
    changed = true;
    const checks = vi.mocked(api.semanticStatus).mock.calls.length;
    await act(async () => { await client.invalidateQueries({ queryKey: ['globalSearch', 'related'] }); });
    await settle();
    expect(api.semanticStatus).toHaveBeenCalledTimes(checks + 1);
    expect(el.textContent).toContain('语义索引已变化');
    expect(el.textContent).toContain('渡口明月');
    changed = false;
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

it('opens the exact message and span, keeping metadata-only matches scoped to the session', () => {
  const match = { ...hit, entityType: 'ai_session' as const, entityKey: 's&1', start: 0, end: 5 };
  expect(searchDestination(match)).toBe('/ai?session=s%261');
  expect(searchDestination({ ...match, messageId: 'm&', answerId: 'a#' }))
    .toBe('/ai?session=s%261&message=m%26&answer=a%23&hitStart=0&hitEnd=5');
});

it('posts unabridged long queries and keeps anchors and continuation offsets in the request body', async () => {
  const fetch = vi.fn().mockImplementation(async () => new Response('{}'));
  vi.stubGlobal('fetch', fetch);
  const q = '原句😀'.repeat(1000);
  await api.searchLibrary({ q, exact: true, offset: 1220, scope: 'passages' });
  await api.previewSearchEpub({ ...hit, anchor: 'second' }, q, undefined, { beforeOffset: 6 });
  const [[url, options], [source, preview]] = fetch.mock.calls;
  expect(url).toBe('/api/search');
  expect(options.method).toBe('POST');
  expect(JSON.parse(options.body)).toEqual({ q, exact: true, offset: 1220, scope: 'passages' });
  expect(source).toBe('/api/search/epub');
  expect(JSON.parse(preview.body)).toMatchObject({ anchor: 'second', query: q, beforeOffset: 6, match: '渡口' });
});

it('keeps repeated hits distinct, continues both rankings, retries just the failed page and reads more context', async () => {
  vi.stubGlobal('IS_REACT_ACT_ENVIRONMENT', true);
  vi.useFakeTimers();
  Object.assign(HTMLDialogElement.prototype, { showModal() {}, close() {} });
  const q = '渡口'.repeat(150);
  const status = { totalBooks: 8, indexedBooks: 6, totalPassages: 500, lastIndexedAtMs: 12,
    unavailableBooks: 1, staleBooks: 1, boundaryGapBooks: 1, unsupportedBooks: 3 };
  vi.spyOn(api, 'semanticStatus').mockResolvedValue({
    runtime: true, selected: 'bge', books: 8, failed: 0, paused: false, running: false,
    models: [{ key: 'bge', id: 'bge', title: 'BGE', dimensions: 512, modelBytes: 24010842,
      tokenizerBytes: 439125, source: 'mounted', imported: false, available: true, readyBooks: 2,
      staleBooks: 1, partialBooks: 1, emptyBooks: 1, limitedBooks: 1, failedBooks: 1, unavailableBooks: 1,
      total: 4, done: 4, stored: 4 }],
  });
  const rows = [0, 2].map((at) => ({ ...hit, preview: '渡口渡口', matchOffset: at, anchor: 'a' + at }));
  const cfi = 'epubcfi(/6/2!/4/2/1:22)';
  const context = vi.spyOn(api, 'previewSearchEpub').mockImplementation(async (_hit, _q, _s, o) => ({
    cfi, before: o?.beforeOffset ? '更早' : '前文', after: o?.afterOffset ? '更晚' : '后文',
    hasEarlier: !o?.beforeOffset, hasLater: !o?.afterOffset,
    nextBeforeOffset: o?.beforeOffset ? null : 3, nextAfterOffset: o?.afterOffset ? null : 3,
  }));
  let retry = false;
  const search = vi.spyOn(api, 'searchLibrary').mockImplementation(async ({ offset = 0, semanticModel, scope, q }) => {
    if (semanticModel && offset && !retry) { retry = true; throw Error('offline'); }
    const hits = semanticModel ? [{ ...hit, anchor: 'm' + offset, chapter: '相关' + offset, locator: cfi }]
      : offset ? [{ ...hit, anchor: 'a3', chapter: '精确末页' }] : rows;
    return { hits, count: hits.length, query: q, total: semanticModel ? 2 : 3, matchedBooks: 2, scope: scope!,
      hasMore: !offset, nextOffset: offset ? null : hits.length, status };
  });
  const client = new QueryClient(), el = document.createElement('div'), root = createRoot(el);
  const settle = () => act(async () => { await vi.advanceTimersByTimeAsync(30); });
  const click = async (label: string) => {
    const button = [...el.querySelectorAll('button')].find((item) => item.textContent?.trim() === label);
    expect(button, label).toBeTruthy();
    await act(async () => button!.click()); await settle();
  };
  try {
    await act(async () => root.render(<MemoryRouter><QueryClientProvider client={client}>
      <GlobalSearchModal initialQuery={q} open onClose={() => {}} />
    </QueryClientProvider></MemoryRouter>));
    await settle(); await click('正文'); await click('语义');
    expect(el.querySelector('input')?.hasAttribute('maxlength')).toBe(false);
    expect(search.mock.calls.every(([p]) => p.q === q)).toBe(true);
    expect(el.textContent).toContain('1 本旧版索引可能漏掉长文或跨段内容');
    expect(el.textContent).toContain('另有 3 本格式不支持正文索引');
    expect(el.textContent).toContain('语义可查 2 / 8 本');
    expect(el.textContent).toContain('1 本语义索引失败');
    expect(el.textContent).not.toContain('未建语义索引');
    await act(async () => el.querySelector<HTMLButtonElement>('[data-testid="global-search-hit-1"]')!.click());
    await settle();
    expect(context.mock.calls[0][0].anchor).toBe('a2');
    expect(el.querySelector('blockquote mark')?.previousSibling?.textContent).toBe('渡口');
    await click('继续向前读'); await click('继续向后读');
    expect(el.textContent).toContain('更早\n前文');
    expect(el.textContent).toContain('后文\n更晚');
    await click('返回结果'); await click('加载更多相关段落');
    expect(el.textContent).toContain('已保留前面的段落');
    expect(el.textContent).toContain('相关0');
    await click('重试加载相关段落');
    expect(el.textContent).toContain('相关1');
    await click('下一页');
    expect(el.textContent).toContain('精确末页');
    expect(el.textContent).toContain('相关1');
    expect(search.mock.calls.filter(([p]) => p.semanticModel).map(([p]) => p.offset ?? 0)).toEqual([0, 1, 1]);
    expect(search.mock.calls.at(-1)?.[0].offset).toBe(2);
    await click('上一页');
    expect(el.textContent).not.toContain('精确末页');
  } finally { await act(async () => root.unmount()); client.clear(); }
});

it('resolves an indexed AI citation against its own edition and never follows a stale chapter href', async () => {
  const { CitationPreview } = await import('../components/CitationPreview');
  vi.stubGlobal('IS_REACT_ACT_ENVIRONMENT', true);
  vi.useFakeTimers();
  Object.assign(HTMLDialogElement.prototype, { showModal() {}, close() {} });
  const cfi = 'epubcfi(/6/4!/4/2/1:18)';
  const citation = { ...hit, index: 1, bookTitle: hit.title, fileSha256: 'hash', excerpt: '渡口明月',
    anchor: 'first', match: '渡口', matchOffset: 0, format: 'epub' };
  const lookup = vi.spyOn(api, 'previewSearchEpub').mockResolvedValueOnce({
    cfi, before: '', after: '', hasEarlier: false, hasLater: false,
  }).mockRejectedValue(new ApiError(409, 'source_changed', 'changed'));
  const client = new QueryClient(), el = document.createElement('div'), root = createRoot(el);
  const move = vi.fn();
  const render = async (sha: string, anchor: string) => {
    await act(async () => root.render(<MemoryRouter><QueryClientProvider client={client}>
      <CitationPreview citation={{ ...citation, anchor }} currentBook={citation.bookKey}
        currentSha={sha} onClose={() => {}} onContinue={move} />
    </QueryClientProvider></MemoryRouter>));
    await act(async () => { await vi.advanceTimersByTimeAsync(30); });
  };
  const read = () => [...el.querySelectorAll('button')].find((item) => item.textContent === '从这里继续读');
  try {
    await render('updated', 'first');
    expect(lookup).not.toHaveBeenCalled();
    expect(read()).toBeUndefined();
    await render('hash', 'first');
    expect(el.querySelector('blockquote mark')?.textContent).toBe('渡口');
    expect(lookup.mock.calls[0][0]).toMatchObject({ anchor: 'first', entityKey: hit.entityKey });
    await act(async () => read()!.click());
    expect(move.mock.calls[0][0].locator).toBe(cfi);
    await render('hash', 'stale');
    expect(read()).toBeUndefined();
    expect(el.textContent).toContain(citation.excerpt);
    expect(el.textContent).toContain('未能确认原文位置');
    expect(move).toHaveBeenCalledTimes(1);
  } finally { await act(async () => root.unmount()); client.clear(); }
});

it('carries the second match on a PDF page through navigation without putting the quote into the URL', async () => {
  vi.stubGlobal('IS_REACT_ACT_ENVIRONMENT', true);
  Object.assign(HTMLDialogElement.prototype, { showModal() {}, close() {} });
  vi.spyOn(api, 'semanticStatus').mockResolvedValue({
    runtime: false, selected: 'off', books: 0, failed: 0, paused: false, running: false, models: [],
  });
  const hits = [0, 5].map(matchOffset => ({
    ...hit, anchor: 'same-' + matchOffset, matchOffset, format: 'pdf', locator: 'epubcfi(/6/2)', preview: 'same same',
    snippet: { pre: matchOffset ? 'same ' : '', match: 'same', post: matchOffset ? '' : ' same' },
  }));
  vi.spyOn(api, 'searchLibrary').mockResolvedValue({
    hits, query: 'same', scope: 'passages', count: 2,
    status: { totalBooks: 1, indexedBooks: 1, totalPassages: 1, lastIndexedAtMs: 1 },
  });
  const client = new QueryClient(), el = document.createElement('div'), root = createRoot(el);
  let route!: ReturnType<typeof useLocation>;
  function View() {
    route = useLocation();
    return <GlobalSearchModal initialQuery="same" open onClose={() => {}} />;
  }
  const action = (id: string) => el.querySelector<HTMLButtonElement>(`[data-testid="${id}"]`);
  try {
    await act(async () => root.render(<MemoryRouter><QueryClientProvider client={client}>
      <View />
    </QueryClientProvider></MemoryRouter>));
    for (let i = 0; i < 30 && !action('global-search-hit-1'); i++)
      await act(async () => { await new Promise(resolve => setTimeout(resolve, 10)); });
    await act(async () => action('global-search-hit-1')!.click());
    await act(async () => action('global-search-continue')!.click());
    expect(route.search).not.toContain('same');
    expect(route.state.pdfSearchQuote).toEqual({ text: 'same', before: 'same ', after: '' });
  } finally { await act(async () => root.unmount()); client.clear(); }
});

it('stops only outstanding server work when typing again or closing the dialog', async () => {
  vi.stubGlobal('IS_REACT_ACT_ENVIRONMENT', true);
  vi.useFakeTimers();
  Object.assign(HTMLDialogElement.prototype, { showModal() {}, close() {} });
  vi.spyOn(api, 'semanticStatus').mockResolvedValue({
    runtime: false, selected: 'off', books: 0, failed: 0, paused: false, running: false, models: [],
  });
  const starts: string[] = [];
  const stops: string[] = [];
  vi.stubGlobal('fetch', vi.fn(async (url: string, init: RequestInit) => {
    const id = new Headers(init.headers).get('X-Anx-Search-Id')!;
    if (url === '/api/search/cancel') {
      stops.push(id);
      expect(init.body).toBeUndefined();
      expect(init.signal?.aborted).not.toBe(true);
      return new Response('{"ok":true}');
    }
    expect(url).toBe('/api/search');
    starts.push(id);
    return new Promise<Response>((_, reject) => {
      init.signal!.addEventListener('abort', () => reject(init.signal!.reason), { once: true });
    });
  }));
  const el = document.createElement('div');
  const root = createRoot(el);
  const client = new QueryClient();
  const render = (open: boolean) => act(async () => root.render(
    <MemoryRouter><QueryClientProvider client={client}>
      <GlobalSearchModal open={open} initialQuery="第一处" onClose={() => {}} />
    </QueryClientProvider></MemoryRouter>,
  ));
  try {
    await render(true);
    expect(starts).toHaveLength(1);
    expect(starts[0]).toMatch(/^[a-f0-9]{32}$/);
    const input = el.querySelector('input')!;
    await act(async () => {
      Object.getOwnPropertyDescriptor(HTMLInputElement.prototype, 'value')!.set!.call(input, '第二处');
      input.dispatchEvent(new Event('input', { bubbles: true }));
    });
    expect(stops).toEqual(starts);
    await act(async () => { await vi.advanceTimersByTimeAsync(210); });
    expect(new Set(starts).size).toBe(2);
    expect(stops).toEqual(starts.slice(0, 1));
    await render(false);
    expect(stops).toEqual(starts);
  } finally {
    await act(async () => root.unmount());
    client.clear();
  }
});

it('cancels the semantic and literal requests independently and retires a completed page', async () => {
  const events: [string, string][] = [];
  vi.stubGlobal('fetch', vi.fn(async (url: string, init: RequestInit) => {
    events.push([url, new Headers(init.headers).get('X-Anx-Search-Id')!]);
    if (url === '/api/search' && JSON.parse(String(init.body)).semanticModel) {
      return new Promise<Response>((_, reject) => init.signal!.addEventListener(
        'abort', () => reject(init.signal!.reason), { once: true },
      ));
    }
    return new Response('{}');
  }));
  const direct = new AbortController();
  const meaning = new AbortController();
  const semantic = api.searchLibrary({ q: '木船', semanticModel: 'bge', scope: 'passages' }, meaning.signal);
  await api.searchLibrary({ q: '木船', exact: true, scope: 'passages' }, direct.signal);
  direct.abort();
  expect(events).toHaveLength(2);
  expect(events[0][1]).not.toBe(events[1][1]);
  meaning.abort();
  await expect(semantic).rejects.toMatchObject({ name: 'AbortError' });
  expect(events.slice(2)).toEqual([['/api/search/cancel', events[0][1]]]);
});
