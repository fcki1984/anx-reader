import { act } from 'react';
import { createRoot } from 'react-dom/client';
import { QueryClient, QueryClientProvider } from '@tanstack/react-query';
import { afterEach, expect, it, vi } from 'vitest';
import { SemanticBookSearch, SemanticIndex, SemanticTool } from '../components/SemanticIndex';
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
it('does not silently mix modes, search a stale original or jump when previewing', async () => {
  vi.stubGlobal('IS_REACT_ACT_ENVIRONMENT', true);
  vi.useFakeTimers();
  const client = new QueryClient(),
    el = document.createElement('div'),
    root = createRoot(el);
  document.body.append(el);
  const open = vi.fn();
  const apiStatus = vi.spyOn(api, 'semanticStatus').mockResolvedValue(status(0));
  const search = vi.spyOn(api, 'searchLibrary').mockResolvedValue({
    query: '野外定位',
    scope: 'passages',
    count: 2,
    hits: [{ ...hit, fileSha256: 'old', preview: 'obsolete' }, hit],
    status: { totalBooks: 1, indexedBooks: 1, totalPassages: 1, lastIndexedAtMs: 12 },
  });
  const button = (name: string) =>
    Array.from(el.querySelectorAll('button')).find((b) => b.textContent === name)!;
  const advance = () =>
    act(async () => {
      await vi.advanceTimersByTimeAsync(15);
    });
  try {
    await act(async () =>
      root.render(
        <QueryClientProvider client={client}>
          <SemanticBookSearch bookKey="id" sha="current" open={open}>
            <input placeholder="原有关键词" />
          </SemanticBookSearch>
        </QueryClientProvider>,
      ),
    );
    await advance();
    expect(button('语义').disabled).toBe(true);
    await act(async () => button('管理语义索引').click());
    await advance();
    expect(button('继续建立本书语义索引').disabled).toBe(false);
    expect(el.querySelector('input[placeholder="原有关键词"]')).not.toBeNull();
    apiStatus.mockResolvedValue(status(1));
    await act(async () => {
      await client.invalidateQueries({ queryKey: ['searchStatus', 'semanticIndex'] });
    });
    await advance();
    await act(async () => button('语义').click());
    expect(el.querySelector('input[placeholder="原有关键词"]')).toBeNull();
    const input = el.querySelector('input[aria-label="书内语义问题"]')!;
    await act(async () => {
      Object.getOwnPropertyDescriptor(HTMLInputElement.prototype, 'value')!.set!.call(input, '野外定位');
      input.dispatchEvent(new Event('input', { bubbles: true }));
    });
    expect(search).not.toHaveBeenCalled();
    await act(async () => button('搜索').click());
    await advance();
    expect(search.mock.calls[0][0]).toEqual({
      scope: 'passages',
      bookKey: 'id',
      q: '野外定位',
      semanticModel: key,
      limit: 20,
    });
    expect(el.textContent).not.toContain('obsolete');
    await act(async () => button('山间用指南针辨别方向').click());
    expect(open).not.toHaveBeenCalled();
    await act(async () => button('从这里继续读').click());
    expect(open).toHaveBeenCalledWith(hit);
    await act(async () => {
      client.setQueryData(['searchStatus', 'semanticIndex', 'id'], status(1, 'other-version'));
    });
    await advance();
    expect(el.textContent).toContain('模型或索引已变化');
    expect(search).toHaveBeenCalledTimes(1);
    await act(async () => button('关键词').click());
    expect(el.querySelector('input[placeholder="原有关键词"]')).not.toBeNull();
  } finally {
    await act(async () => root.unmount());
    el.remove();
    client.clear();
  }
});
it('does not grant a replacement embedding model to an existing AI tool', async () => {
  vi.stubGlobal('IS_REACT_ACT_ENVIRONMENT', true);
  vi.useFakeTimers();
  const client = new QueryClient(),
    el = document.createElement('div'),
    root = createRoot(el);
  document.body.append(el);
  const change = vi.fn();
  vi.spyOn(api, 'semanticStatus').mockResolvedValue(status(1));
  try {
    await act(async () =>
      root.render(
        <QueryClientProvider client={client}>
          <SemanticTool bookKey="id" value="old-version" change={change} />
        </QueryClientProvider>,
      ),
    );
    await act(async () => {
      await vi.advanceTimersByTimeAsync(15);
    });
    expect(change).not.toHaveBeenCalled();
    expect(el.textContent).toContain('请取消勾选并重新确认');
    await act(async () => el.querySelector('input')!.click());
    expect(change).toHaveBeenCalledWith(undefined);
  } finally {
    await act(async () => root.unmount());
    el.remove();
    client.clear();
  }
});
it('connects to the pinned model source only after a separate confirmation', async () => {
  vi.stubGlobal('IS_REACT_ACT_ENVIRONMENT', true);
  vi.useFakeTimers();
  const client = new QueryClient(),
    el = document.createElement('div'),
    root = createRoot(el);
  document.body.append(el);
  const none = status(0);
  none.selected = 'off';
  Object.assign(none.models[0], { source: 'missing', available: false, done: 0, total: 0, stored: 0 });
  none.models.push({
    ...none.models[0],
    key: 'multilingual-e5-small-761b726d',
    id: 'e5',
    title: 'E5',
    dimensions: 384,
    modelBytes: 118308185,
    tokenizerBytes: 17082730,
  });
  vi.spyOn(api, 'semanticStatus').mockResolvedValue(none);
  const actOnModel = vi.spyOn(api, 'changeSemantic').mockResolvedValue(none);
  const ask = vi.spyOn(window, 'confirm').mockReturnValueOnce(false).mockReturnValueOnce(true);
  try {
    await act(async () =>
      root.render(
        <QueryClientProvider client={client}>
          <SemanticIndex />
        </QueryClientProvider>,
      ),
    );
    await act(async () => {
      await vi.advanceTimersByTimeAsync(15);
    });
    expect(el.textContent).toContain('中文提问，查找中文书中的相关段落');
    expect(el.textContent).toContain('多语言和跨语言检索');
    expect(el.textContent).toContain('用中文查英文原著');
    expect(el.textContent).toContain('模型和分词器 23.32 MiB');
    expect(el.textContent).toContain('每万段向量约 19.53 MiB');
    expect(el.textContent).toContain('模型和分词器 129.12 MiB');
    expect(el.textContent).toContain('每万段向量约 14.65 MiB');
    expect(el.textContent).toContain('不含正文、位置和数据库开销');
    expect(actOnModel).not.toHaveBeenCalled();
    expect(ask).not.toHaveBeenCalled();
    const download = Array.from(el.querySelectorAll('button')).find(
      (b) => b.textContent === '从 Hugging Face 下载',
    )!;
    await act(async () => download.click());
    expect(ask.mock.calls[0][0]).toContain('huggingface.co');
    expect(actOnModel).not.toHaveBeenCalled();
    await act(async () => download.click());
    expect(actOnModel.mock.calls.map((args) => args.slice(0, 2))).toEqual([['download', key]]);
  } finally {
    await act(async () => root.unmount());
    el.remove();
    client.clear();
  }
});
