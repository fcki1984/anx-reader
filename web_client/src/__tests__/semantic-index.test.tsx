import { act } from 'react';
import { createRoot } from 'react-dom/client';
import { QueryClient, QueryClientProvider } from '@tanstack/react-query';
import { afterEach, expect, it, vi } from 'vitest';
import { SemanticIndex } from '../components/SemanticIndex';
import { api } from '../api/client';
import type { SemanticStatus } from '../api/types';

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
afterEach(() => {
  vi.restoreAllMocks();
  vi.unstubAllGlobals();
  vi.useRealTimers();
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

it('keeps a paused model visible without starting a background job', async () => {
  vi.stubGlobal('IS_REACT_ACT_ENVIRONMENT', true);
  const client = new QueryClient(),
    el = document.createElement('div'),
    root = createRoot(el);
  const paused = { ...status(0), paused: true };
  vi.spyOn(api, 'semanticStatus').mockResolvedValue(paused);
  const change = vi.spyOn(api, 'changeSemantic').mockResolvedValue(paused);
  try {
    await act(async () => {
      root.render(
        <QueryClientProvider client={client}>
          <SemanticIndex />
        </QueryClientProvider>,
      );
    });
    await act(async () => {
      await new Promise((resolve) => setTimeout(resolve, 20));
    });
    expect(el.textContent).toContain('语义索引已暂停，定时任务也会跳过');
    expect(change).not.toHaveBeenCalled();
  } finally {
    await act(async () => root.unmount());
    client.clear();
  }
});
