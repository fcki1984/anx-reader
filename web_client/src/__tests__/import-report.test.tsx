import { QueryClient, QueryClientProvider } from '@tanstack/react-query';
import { act } from 'react';
import { createRoot } from 'react-dom/client';
import { afterEach, beforeEach, expect, it, vi } from 'vitest';
import { api, ApiError } from '../api/client';
import { ImportReportDialog } from '../components/ImportReport';
import { Notifications } from '../components/Notifications';
import { ScanImportPanel } from '../components/ScanImportPanel';
import { useShelfImport } from '../components/ShelfImport';
import { shelfError } from '../components/ShelfDialogs';

function Shelf() {
  const { button, panel, results } = useShelfImport('book', 'new', '新文件夹', [], false);
  return (
    <>
      {button}
      {panel}
      {results}
    </>
  );
}

function setup() {
  vi.stubGlobal('IS_REACT_ACT_ENVIRONMENT', true);
  const client = new QueryClient();
  const target = document.createElement('div');
  const root = createRoot(target);
  const dialog = Object.getPrototypeOf(document.createElement('dialog'));
  const previous = [dialog.showModal, dialog.close];
  dialog.showModal = dialog.close = vi.fn();
  const render = async (page: 'shelf' | 'scan' | 'reader') => {
    history.replaceState(null, '', page === 'reader' ? '/read/book' : page === 'scan' ? '/settings' : '/');
    await act(async () => {
      root.render(
        <QueryClientProvider client={client}>
          <Notifications key={page === 'reader' ? 'reader' : 'home'} />
          {page !== 'reader' && <ImportReportDialog />}
          {page === 'shelf' && <Shelf />}
          {page === 'scan' && <ScanImportPanel />}
        </QueryClientProvider>,
      );
    });
  };
  const button = (label: string) =>
    [...target.querySelectorAll('button')].find((b) => (b.ariaLabel || b.textContent) === label);
  const click = async (label: string) => {
    await act(async () => {
      button(label)!.click();
      // Flush the query cache notification scheduled by a report button.
      await new Promise((resolve) => setTimeout(resolve, 0));
    });
  };
  const upload = async () => {
    const input = target.querySelector<HTMLInputElement>('input[type=file]')!;
    Object.defineProperty(input, 'files', { value: [new File(['fixture'], '书.epub')] });
    await act(async () => {
      input.dispatchEvent(new Event('change', { bubbles: true }));
    });
  };
  const cleanup = async () => {
    await act(async () => root.unmount());
    client.clear();
    [dialog.showModal, dialog.close] = previous;
  };
  return { target, render, click, button, upload, cleanup };
}

beforeEach(() => {
  vi.stubGlobal('fetch', async () => Response.json({ records: [] }));
});

afterEach(() => {
  history.replaceState(null, '', '/');
  vi.restoreAllMocks();
  vi.unstubAllGlobals();
});

it('keeps the correct import report after changing pages, and stays quiet while reading', async () => {
  const { target, render, click, button, upload, cleanup } = setup();
  type Result = Awaited<ReturnType<typeof api.importBookFile>>;
  let finish!: (result: Partial<Result>) => void;
  vi.spyOn(api, 'importBookFile').mockImplementation(
    () => new Promise((resolve) => (finish = (result) => resolve(result as Result))),
  );
  try {
    await render('shelf');
    await upload();
    await render('scan');
    await act(async () => finish({ bookKey: 'book:1', groupKey: 'old', repaired: true }));
    expect(button('上次导入结果')).toBeUndefined();
    await click('查看结果');
    expect(target.querySelector('dialog')?.textContent).toContain('书.epub · 书籍 · 保留原位置 · 已补齐原件');
    await click('关闭');
    await render('shelf');
    await click('上次导入结果');
    expect(target.querySelector('dialog')?.textContent).toContain('已补齐 1 本原件');
    await click('关闭');
    await upload();
    await render('reader');
    await act(async () => finish({ bookKey: 'book:2', groupKey: 'new' }));
    expect(target.querySelector('[role=status],dialog')).toBeNull();
    await render('shelf');
    expect(target.querySelector('[role=status],dialog')).toBeNull();
    await click('上次导入结果');
    expect(target.querySelector('dialog')?.textContent).toContain('书.epub · 书籍 / 新文件夹 · 已导入');
  } finally {
    await cleanup();
  }
});

it('distinguishes a vanished folder or book from a bad file and never retries a vanished target', async () => {
  const { target, render, click, button, upload, cleanup } = setup();
  vi.spyOn(api, 'importBookFile').mockRejectedValue(new ApiError(409, 'group_changed', ''));
  try {
    await render('shelf');
    await upload();
    expect(target.textContent).toContain('文件夹已变动，请在目标文件夹重新选择文件导入。');
    expect(button('重试失败项')).toBeUndefined();
    expect(button('重试 书.epub')).toBeUndefined();
    await click('查看结果');
    expect(target.querySelector('dialog')?.textContent).toContain('文件夹已变动');
    expect(shelfError(new ApiError(409, 'book_changed', ''))).toContain('返回书架或回收站核对');
    expect(shelfError(new ApiError(400, 'invalid_book', ''))).toContain('损坏');
    expect(shelfError(new ApiError(400, 'different_edition', ''))).toContain('相同版本');
  } finally {
    await cleanup();
  }
});

it('requires a new scan for changed files, retries network errors, and reports after leaving settings', async () => {
  const { target, render, click, button, cleanup } = setup();
  const submitted: string[] = [];
  let version = 0;
  let finish!: (response: Response) => void;
  vi.stubGlobal('fetch', async (url: string, init: RequestInit) => {
    if (url === '/api/uploads') return Response.json({ records: [] });
    if (url === '/api/import/scan') {
      version++;
      return Response.json({
        items: ['a.cbz', 'b.cbz'].map((name) => ({
          name,
          size: 2,
          status: 'ready',
          version: name + version,
        })),
      });
    }
    const body = JSON.parse(String(init.body));
    submitted.push(body.version);
    if (body.version === 'a.cbz1') return Response.json({ error: 'inbox_changed' }, { status: 409 });
    if (submitted.length === 2) throw new Error('offline');
    if (submitted.length === 4) return new Promise((resolve) => (finish = resolve));
    return Response.json({ format: 'cbz' });
  });
  try {
    await render('scan');
    await click('扫描文件夹');
    await click('全选可导入文件');
    await click('导入所选 2 本');
    expect(target.textContent).toContain('文件或扫描凭据已变化，请重新扫描后选择。');
    expect([...target.querySelectorAll<HTMLInputElement>('input')].map((e) => e.disabled)).toEqual([
      true,
      false,
    ]);
    await click('重试失败项');
    expect(submitted).toEqual(['a.cbz1', 'b.cbz1', 'b.cbz1']);
    expect(button('重试失败项')).toBeUndefined();
    expect(button('重试')).toBeUndefined();
    expect(button('全选可导入文件')).toBeUndefined();
    await click('重新扫描');
    await act(async () => target.querySelector<HTMLInputElement>('input')!.click());
    await click('导入所选 1 本');
    await render('shelf');
    await act(async () => finish(Response.json({ format: 'cbz' })));
    expect(submitted.at(-1)).toBe('a.cbz2');
    await click('查看结果');
    expect(target.querySelector('dialog')?.textContent).toContain('a.cbz · 已导入「漫画」');
    await click('关闭');
    await render('scan');
    await click('上次导入结果');
    expect(target.querySelector('dialog')?.textContent).toContain('a.cbz · 已导入「漫画」');
  } finally {
    await cleanup();
  }
});

it('distinguishes upstream, protocol, length, metadata and content errors', () => {
  for (const [code, reason] of [
    ['request_failed', '反向代理'],
    ['upload_size_unrepresentable', '无法精确核对'],
    ['upload_length_exceeded', '申报的长度'],
    ['upload_metadata_too_large', '任务信息超过 16 KiB'],
    ['fb2_edition_limit', '解压后的文档'],
    ['fb2_unavailable', '解析程序不可用'],
  ]) {
    const explanation = shelfError(new ApiError(413, code, ''));
    expect(explanation).toContain(reason);
    expect(explanation).not.toContain('损坏');
  }
  expect(shelfError(new ApiError(400, 'invalid_book', ''))).toContain('损坏');
});

it('explains an inexact scan length without displaying a rounded byte count', async () => {
  const { target, render, click, button, cleanup } = setup();
  vi.stubGlobal('fetch', async () => Response.json({
    items: [{ name: '大.pdf', size: 2 ** 53, status: 'too_large' }],
  }));
  try {
    await render('scan');
    await click('扫描文件夹');
    expect(target.textContent).toContain('无法精确核对');
    expect(target.textContent).not.toContain('MiB');
    expect(target.querySelector('input')?.disabled).toBe(true);
    expect(button('全选可导入文件')).toBeUndefined();
  } finally {
    await cleanup();
  }
});

it('separates sent bytes, server confirmation and availability across reader navigation', async () => {
  const { target, render, click, button, upload, cleanup } = setup();
  type Result = Awaited<ReturnType<typeof api.importBookFile>>;
  let finish!: (result: Result) => void;
  let sent!: () => void;
  vi.spyOn(api, 'importBookFile').mockImplementation(
    (file, _group, _repair, progress) =>
      new Promise((resolve) => {
        progress!({ complete: false, elapsedMs: 100, loaded: 3 });
        sent = () => progress!({ complete: true, elapsedMs: 250, loaded: file.size });
        finish = resolve;
      }),
  );
  try {
    await render('shelf');
    await upload();
    expect(target.querySelector('progress')?.value).toBe(3);
    expect(target.textContent).toContain('已接收 0 B / 7 B');
    expect(target.textContent).toContain('已入库 0 / 1');
    await click('收起明细');
    expect(button('显示明细')).toBeDefined();
    await render('reader');
    await act(async () => sent());
    expect(target.querySelector('[role=status],dialog,progress')).toBeNull();
    await render('shelf');
    expect(target.textContent).toContain('已发送，等待入库确认');
    expect(target.textContent).toContain('已入库 0 / 1');
    expect(button('取消上传')).toBeUndefined();
    await render('reader');
    await act(async () => finish({ bookKey: 'example', groupKey: 'new' } as Result));
    expect(target.querySelector('[role=status],dialog,progress')).toBeNull();
    await render('shelf');
    expect(target.querySelector('[aria-label="本批导入结果"]')?.textContent).toContain('已导入 1 本');
    await click('查看本批结果');
    expect(target.querySelector('dialog')?.textContent).toContain('书.epub · 书籍 / 新文件夹 · 已导入');
    await click('关闭');
    await click('收起本批结果');
    expect(target.querySelector('[aria-label="本批导入结果"]')).toBeNull();
    expect(button('上次导入结果')).toBeDefined();
  } finally {
    await cleanup();
  }
});

it('checks cloud receipts in a clean browser on demand, without replaying notices or posting files', async () => {
  const { target, render, click, button, cleanup } = setup();
  const calls: string[] = [];
  let pending = true;
  vi.stubGlobal('fetch', async (url: string, init: RequestInit) => {
    expect(init.method).toBe('GET');
    calls.push(url);
    if (url === '/api/uploads')
      return Response.json({
        records: pending
          ? [
              {
                id: 'one-synthetic-upload',
                fileName: '在途.epub',
                sizeBytes: 32 << 20,
                receivedBytes: 8 << 20,
                state: 'uploading',
                target: { purpose: 'import', groupKey: 'group:root' },
              },
            ]
          : [],
      });
    if (url.endsWith('before=900.3')) return Response.json({
      results: [
        { fileName: '早期.txt', finishedAtMs: 899, outcome: 'failed', errorCode: 'different_edition' },
        { fileName: '旧上传.epub', finishedAtMs: 898, outcome: 'failed', errorCode: 'file_too_large' },
        { fileName: '一.txt', bookKey: 'two', title: '旧书', finishedAtMs: 890, outcome: 'imported',
          hasFile: true, hasTextSource: false },
      ],
    });
    const shelf = url.endsWith('source=shelf');
    return Response.json({
      limit: 100,
      nextCursor: shelf ? '900.3' : undefined,
      results: [
        {
          fileName: shelf ? '原件.epub' : '扫描.cbz',
          bookKey: 'one',
          title: '已存图书',
          hasFile: shelf,
          isDeleted: !shelf,
          finishedAtMs: 1000,
          outcome: shelf ? 'imported' : 'duplicate',
        },
      ],
    });
  });
  const flush = async () =>
    act(async () => {
      await new Promise((resolve) => setTimeout(resolve, 20));
    });
  try {
    await render('shelf');
    expect(target.textContent).toContain('已接收 8.0 MiB / 32.0 MiB');
    expect(button('上次导入结果')).toBeUndefined();
    expect(target.querySelector('[role=status],dialog')).toBeNull();
    expect(calls).toEqual(['/api/uploads']);
    pending = false;
    await click('核对云端任务');
    expect(target.textContent).not.toContain('在途.epub');
    expect(target.textContent).toContain('暂无其他待处理的书架上传');
    await click('云端导入结果');
    await flush();
    const dialog = () => target.querySelector('dialog')?.textContent;
    expect(dialog()).toContain('原件.epub · 已导入');
    expect(dialog()).toContain('《已存图书》 · 当前在书架 · 有原件');
    await click('加载更早的结果');
    await flush();
    expect(dialog()).toContain('早期.txt · 未导入');
    expect(dialog()).toContain('文件与原书内容不符');
    expect(dialog()).toContain('旧上传.epub · 未导入');
    expect(dialog()).toContain('超过当时允许的大小');
    expect(dialog()).not.toContain('2 GiB');
    expect(dialog()).toContain('已显示 4 项');
    expect(dialog()).toContain('有阅读文件 · 缺 TXT 原件');
    expect(button('加载更早的结果')).toBeUndefined();
    await click('关闭');
    await render('scan');
    await click('云端导入结果');
    await flush();
    expect(dialog()).toContain('扫描.cbz · 跳过重复原件');
    expect(dialog()).toContain('当前在回收站 · 缺原件');
    expect(calls).toEqual([
      '/api/uploads',
      '/api/uploads',
      '/api/import/results?source=shelf',
      '/api/import/results?source=shelf&before=900.3',
      '/api/import/results?source=scan',
    ]);
  } finally {
    await cleanup();
  }
});

it('does not replace the known pending list with an empty list on a failed status refresh', async () => {
  const { target, render, click, cleanup } = setup();
  const record = {
    id: 'one-synthetic-upload',
    fileName: '在途.epub',
    sizeBytes: 32 << 20,
    receivedBytes: 8 << 20,
    state: 'uploading',
    target: { purpose: 'import', groupKey: 'group:root' },
  };
  const lookup = vi
    .fn()
    .mockResolvedValueOnce(Response.json({ records: [record] }))
    .mockRejectedValueOnce(new TypeError('network'))
    .mockResolvedValueOnce(Response.json({ records: [] }));
  vi.stubGlobal('fetch', lookup);
  try {
    await render('shelf');
    await click('核对云端任务');
    expect(target.textContent).toContain('暂时无法核对云端上传任务');
    expect(target.textContent).toContain('在途.epub');
    await click('重新核对');
    expect(target.textContent).not.toContain('在途.epub');
    expect(lookup).toHaveBeenCalledTimes(3);
  } finally {
    await cleanup();
  }
});
