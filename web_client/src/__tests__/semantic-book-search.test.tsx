import { act, useState } from 'react';
import { MemoryRouter } from 'react-router-dom';
import { createRoot } from 'react-dom/client';
import { QueryClient, QueryClientProvider } from '@tanstack/react-query';
import { afterEach, expect, it, vi } from 'vitest';
import { SemanticBookSearch } from '../components/SemanticBookSearch';
import { api } from '../api/client';
import type { SemanticStatus, SearchHit } from '../api/types';

const key = 'bge-small-zh-v1.5-75c43b06';
const status = (readyBooks: number, selected = key): SemanticStatus => ({
  runtime: true,
  selected,
  books: 1,
  failed: 0,
  paused: false,
  running: false,
  models: [
    {
      key: selected,
      id: 'bge',
      title: 'BGE',
      dimensions: 512,
      modelBytes: 24010842,
      tokenizerBytes: 439125,
      source: 'mounted',
      imported: false,
      available: true,
      readyBooks,
      total: 8,
      stored: 4,
      done: readyBooks ? 8 : 4,
    },
  ],
});
const hit: SearchHit = {
  entityType: 'passage',
  entityKey: 'semantic:abc:1',
  bookKey: 'id',
  format: 'epub',
  fileSha256: 'current',
  title: '寻找',
  chapter: '山间',
  locator: 'epubcfi(/6/2)',
  preview: '用指南针辨别方向',
  rank: 0.82,
  sectionIndex: 0,
  sectionTotal: 1,
  snippet: { pre: '', match: '', post: '用指南针辨别方向' },
};
afterEach(() => {
  vi.restoreAllMocks();
  vi.unstubAllGlobals();
  vi.useRealTimers();
});
it('keeps direct book search independent and adds only current-edition semantic results on request', async () => {
  vi.stubGlobal('IS_REACT_ACT_ENVIRONMENT', true);
  vi.useFakeTimers();
  Object.assign(HTMLDialogElement.prototype, {
    showModal(this: HTMLDialogElement) { this.open = true; },
    close(this: HTMLDialogElement) { this.open = false; },
  });
  const client = new QueryClient(), el = document.createElement('div'), root = createRoot(el);
  document.body.append(el);
  const open = vi.fn();
  const literal = vi.fn();
  const apiStatus = vi.spyOn(api, 'semanticStatus').mockResolvedValue(status(0));
  const search = vi.spyOn(api, 'searchLibrary').mockResolvedValue({
    query: '野外定位', scope: 'passages', count: 3,
    hits: [{ ...hit, fileSha256: 'old', preview: 'obsolete' }, { ...hit, bookKey: 'other', preview: 'wrong book' }, hit],
    status: { totalBooks: 1, indexedBooks: 1, totalPassages: 1, lastIndexedAtMs: 12 },
  });
  const button = (name: string) => Array.from(el.querySelectorAll('button')).find((b) => b.textContent === name)!;
  const advance = () => act(async () => { await vi.advanceTimersByTimeAsync(20); });
  const click = async (name: string) => {
    await act(async () => button(name).click());
    await advance();
  };
  function Reader() {
    const [query, change] = useState('野外定位');
    const [text, setText] = useState('');
    return <SemanticBookSearch bookKey="id" sha="current" open={open} query={query}
      placeholder="原有关键词" matchCount={text ? 700 : 0} change={change} search={() => { literal(query); setText(query); }}>
      {(compact) => text && <p>原句 {text}{!compact && ' 更多原句'}</p>}
    </SemanticBookSearch>;
  }
  try {
    await act(async () => root.render(
      <MemoryRouter initialEntries={['/read/id']}><QueryClientProvider client={client}>
        <Reader />
      </QueryClientProvider></MemoryRouter>,
    ));
    await advance();
    expect(apiStatus).toHaveBeenCalledWith('id');
    expect(el.textContent).not.toMatch(/去设置|索引|模型|建立/);
    const input = el.querySelector('input')!;
    await click('搜索');
    expect(literal).toHaveBeenCalledWith('野外定位');
    expect(search).not.toHaveBeenCalled();
    expect(el.textContent).toContain('原句 野外定位');
    expect(el.querySelector('a')).toBeNull();
    await click('语义');
    expect(el.querySelector('input')).toBe(input);
    expect(el.textContent).toContain('未建语义索引');
    expect(el.querySelector('a')?.getAttribute('href')).toBe('/settings?section=index');
    expect(search).not.toHaveBeenCalled();
    apiStatus.mockResolvedValue(status(1));
    await act(async () => { await client.invalidateQueries({ queryKey: ['searchStatus', 'semanticIndex'] }); });
    await advance();
    await click('语义');
    expect(search.mock.calls[0][0]).toEqual({
      scope: 'passages', bookKey: 'id', q: '野外定位', semanticModel: key, limit: 20,
    });
    expect(el.textContent).toContain('精确匹配原句 野外定位查看全部 700 处原句相关段落');
    expect(el.textContent).not.toContain('更多原句');
    await click('查看全部 700 处原句');
    expect(el.textContent).toContain('更多原句');
    await click('收起原句');
    expect(el.textContent).not.toContain('更多原句');
    expect(el.textContent).not.toMatch(/obsolete|wrong book|去设置|模型|管理语义/);
    await click('山间用指南针辨别方向');
    expect(open).not.toHaveBeenCalled();
    await click('从此处阅读');
    expect(open).toHaveBeenCalledWith(hit);
    await act(async () => {
      client.setQueryData(['searchStatus', 'semanticIndex', 'id'], status(1, 'other-version'));
    });
    await advance();
    expect(el.textContent).toContain('模型或索引已变化');
    expect(el.textContent).not.toContain('用指南针辨别方向');
    expect(search).toHaveBeenCalledTimes(1);
    await click('关键词');
    expect(el.textContent).toContain('原句 野外定位');
    expect(el.querySelector('a')).toBeNull();
    expect(el.querySelector('input')?.value).toBe('野外定位');
    const type = (text: string) => act(async () => {
      Object.getOwnPropertyDescriptor(HTMLInputElement.prototype, 'value')!.set!.call(input, text);
      input.dispatchEvent(new Event('input', { bubbles: true }));
    });
    await type('如何确定方向');
    expect(search).toHaveBeenCalledTimes(1);
    await click('语义');
    expect(literal).toHaveBeenLastCalledWith('如何确定方向');
    expect(search.mock.calls.at(-1)?.[0]).toMatchObject({
      q: '如何确定方向', bookKey: 'id', scope: 'passages', semanticModel: 'other-version',
    });
    await click('关键词');
    await type('原'.repeat(257));
    await click('搜索');
    expect(literal).toHaveBeenLastCalledWith('原'.repeat(257));
    await click('语义');
    expect(el.textContent).toContain('请缩短至 256 个字符以内');
    expect(search).toHaveBeenCalledTimes(2);
  } finally {
    await act(async () => root.unmount());
    el.remove();
    client.clear();
  }
});
