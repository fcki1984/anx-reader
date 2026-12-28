import React, { act } from 'react';
import { createRoot } from 'react-dom/client';
import { afterEach, beforeEach, expect, it, vi } from 'vitest';
import type { CloudBook } from '../api/types';
import { PdfOcr } from '../reader/PdfOcr';
import { lineCrop, ProofDiff, region } from '../reader/PdfOcrRegion';
import { useOcrBatch, loadJob, type OcrBatch } from '../reader/pdfOcrBatch';
import { cacheScope, completePages, readCache, writeCache } from '../reader/pdfOcrCache';
import { defaultEngine, defaultKey } from '../reader/pdfOcrEngines';
import { libraryStorageKey } from '../api/client';
import { setSceneEnabled } from '../api/scenePermissions';

vi.mock('../reader/pdfOcrCache', async (importOriginal) => ({
  ...(await importOriginal<typeof import('../reader/pdfOcrCache')>()),
  adoptCache: vi.fn(async () => {}),
  readCache: vi.fn(async () => undefined),
  writeCache: vi.fn(async () => {}),
  completePages: vi.fn(async () => new Set()),
}));
vi.mock('../reader/pdfOcrEngines', async (importOriginal) => ({
  ...(await importOriginal<typeof import('../reader/pdfOcrEngines')>()),
  useOcrEngines: () => ({
    engines: [
      { name: 'vision', label: '图像模型', scope: 'fixture' },
      ...(localReady ? [{ name: 'rapid', label: 'RapidOCR · 云库本机', scope: 'rapid-fixture' }] : []),
    ],
    providers: { isFetching: false, isError: false, refetch: vi.fn() },
  }),
}));

const host = document.createElement('div');
let root: ReturnType<typeof createRoot>;
let batch: OcrBatch;
let localReady = true;
const book = { bookKey: 'sample', title: '样书', fileSha256: 'first' } as CloudBook;
const machine = { lines: [{ text: 'A🙂甲', box: [0.1, 0.2, 0.9, 0.3] as [number, number, number, number] }] };
const response = (data: unknown, status = 200) => new Response(JSON.stringify(data), { status });
const fetcher = vi.fn<typeof fetch>();
const ask = vi.fn<() => boolean>();

function Reader({ sha, edits, show }: { sha: string; edits?: Map<number, unknown>; show?: boolean }) {
  batch = useOcrBatch({ ...book, fileSha256: sha }, 5, 1, edits ?? new Map(), true);
  return show ? (
    <PdfOcr
      bookKey={book.bookKey}
      sha={sha}
      page={1}
      id="sample"
      total={5}
      batch={batch}
      allowCopy={false}
      original=""
      machine={machine}
      refresh={async () => {}}
      jump={vi.fn()}
    />
  ) : null;
}
const render = (sha = 'first', edits?: Map<number, unknown>, show = false) =>
  act(async () => {
    root.render(<Reader key={sha} sha={sha} edits={edits} show={show} />);
  });
const button = (name: string) =>
  Array.from(host.querySelectorAll('button')).find((b) => b.textContent === name);

beforeEach(() => {
  localReady = true;
  localStorage.clear();
  vi.stubGlobal('IS_REACT_ACT_ENVIRONMENT', true);
  root = createRoot(host);
  vi.stubGlobal('fetch', fetcher);
  vi.stubGlobal('confirm', ask.mockReturnValue(true));
});
afterEach(() => {
  act(() => root.unmount());
  vi.clearAllMocks();
  vi.unstubAllGlobals();
  localStorage.clear();
});

it('validates restored jobs, bounded crops and Unicode comparison ranges', () => {
  const area = region(2, [0.1, 0.2, 0.7, 0.9]);
  const job = { engine: 'rapid', pages: [2], total: 1, area };
  expect(loadJob(JSON.stringify(job), 5)).toEqual(job);
  for (const patch of [
    { pages: [3] },
    { pages: [2, 2] },
    { total: 9 },
    { area: { ...area, bottom: 3 } },
    { engine: 'missing' },
  ]) {
    expect(loadJob(JSON.stringify({ ...job, ...patch }), 5)).toBeUndefined();
  }
  expect(lineCrop([0, 0, 1, 1])).toEqual([0, 0, 1, 1]);
  expect(region(1, [0, 0, 0.001, 0.1])).toBeUndefined();
  act(() => root.render(<ProofDiff before="甲🙂乙" after="甲😀乙" />));
  expect([...host.querySelectorAll('mark')].map((e) => e.textContent)).toEqual(['🙂', '😀']);
});

it('binds cached pages and pending tasks to the exact edition, preserves defaults on a per-library key', async () => {
  expect(cacheScope(book)).not.toBe(cacheScope({ ...book, fileSha256: 'next' }));
  expect(defaultEngine()).toBe('rapid');
  localStorage.setItem(defaultKey(), 'local');
  expect(defaultEngine()).toBe('rapid');
  localStorage.setItem(defaultKey(), 'vision');
  await render();
  expect(batch.name).toBe('vision');
  fetcher.mockRejectedValueOnce(new TypeError('offline'));
  await act(async () => batch.run([1, 2]));
  expect(fetcher).toHaveBeenCalledTimes(1);
  expect(batch.pending?.pages).toEqual([1, 2]);
  expect(batch.status).toContain('网络');
  await render('next');
  expect(batch.pending).toBeUndefined();
  await render();
  expect(batch.pending?.pages).toEqual([1, 2]);
  ask.mockReturnValueOnce(false);
  await act(async () => batch.resume());
  expect(fetcher).toHaveBeenCalledTimes(1);
});

it('never selects a remote engine when the local model is missing, even with cached results', async () => {
  localReady = false;
  localStorage.setItem(defaultKey(), 'local');
  await render('first', undefined, true);
  expect(batch.name).toBe('rapid');
  const select = host.querySelector<HTMLSelectElement>('[aria-label="识别服务"]')!;
  expect(select.value).toBe('rapid');
  expect([...select.options].map((e) => e.value)).toEqual(['rapid', 'vision']);
  expect(button('重新识别本页')?.disabled).toBe(true);
  expect(host.querySelector('a[href="/settings?section=ocr#rapidocr"]')).toBeTruthy();
  expect(host.querySelector('textarea')?.value).toBe('A🙂甲');
  await act(async () => batch.run([1, 2]));
  act(() => batch.setArea(region(1, [0.1, 0.1, 0.7, 0.5])));
  await act(async () => batch.run([1]));
  expect(ask).not.toHaveBeenCalled();
  expect(fetcher).not.toHaveBeenCalled();
  expect(writeCache).not.toHaveBeenCalled();
});

it('keeps the pages and exact crop of a retired local job until the user confirms RapidOCR', async () => {
  localReady = false;
  localStorage.setItem(defaultKey(), 'vision');
  const key = libraryStorageKey('draft.' + JSON.stringify(['pdf-batch', book.bookKey, 'first']));
  const area = region(1, [0.1, 0.2, 0.5, 0.6]);
  localStorage.setItem(key, JSON.stringify({ engine: 'local', pages: [1], total: 1, failed: true, area }));
  await render('first', undefined, true);
  expect(batch.pending).toMatchObject({ engine: 'rapid', pages: [1], area });
  expect(button('重试失败页')?.disabled).toBe(true);
  await act(async () => batch.resume());
  expect(ask).not.toHaveBeenCalled();
  expect(fetcher).not.toHaveBeenCalled();
  localReady = true;
  await render('first', undefined, true);
  ask.mockReturnValueOnce(false);
  await act(async () => batch.resume());
  expect(ask).toHaveBeenCalledWith(expect.stringMatching(/RapidOCR.*第 1 页框选区域/));
  expect(fetcher).not.toHaveBeenCalled();
  fetcher.mockResolvedValueOnce(response(machine));
  await act(async () => batch.resume());
  expect(fetcher).toHaveBeenCalledTimes(1);
  expect(JSON.parse(String(fetcher.mock.calls[0][1]?.body))).toMatchObject({
    engine: 'rapid',
    scope: 'rapid-fixture',
    area: [0.1, 0.2, 0.5, 0.6],
  });
  expect(batch.pending).toBeUndefined();
});

it('skips complete and corrected pages before confirmation and retries isolated errors only', async () => {
  await render('first', new Map([[2, {}]]));
  vi.mocked(completePages).mockResolvedValueOnce(new Set([3]));
  fetcher
    .mockResolvedValueOnce(response({ error: 'ocr_failed', message: '样例失败' }, 422))
    .mockResolvedValueOnce(response(machine));
  await act(async () => batch.run([1, 2, 3, 4]));
  expect(fetcher.mock.calls.map(([url]) => url)).toEqual(['/api/pdf/sample/ocr/1', '/api/pdf/sample/ocr/4']);
  expect(ask).toHaveBeenCalledWith(expect.stringContaining('本次处理 2 页'));
  expect(batch.pending).toMatchObject({ total: 4, pages: [1], failed: true });
  fetcher.mockResolvedValueOnce(response(machine));
  await act(async () => batch.resume());
  expect(batch.pending).toBeUndefined();
  expect(fetcher).toHaveBeenCalledTimes(3);
  expect(writeCache).toHaveBeenCalledTimes(2);
  expect(batch.machine[1]).toEqual(machine);
});

it('keeps a completed blank page and retries an empty crop without erasing any previous result', async () => {
  await render();
  fetcher.mockResolvedValueOnce(response({ lines: [] }));
  await act(async () => batch.run([1]));
  expect(batch.machine[1]).toEqual({ lines: [] });
  expect(batch.pending).toBeUndefined();
  expect(batch.status).toContain('未识别出文字 1 页');
  act(() => batch.setArea(region(1, [0.1, 0.2, 0.5, 0.6])));
  fetcher.mockResolvedValueOnce(response({ lines: [], partial: true }));
  await act(async () => batch.run([1]));
  expect(batch.pending).toMatchObject({ total: 1, pages: [1], failed: true, area: { pageNumber: 1 } });
  expect(batch.status).toContain('重新框选');
  expect(writeCache).toHaveBeenCalledTimes(1);
});

it('stops submitting after a service change and leaves the unresolved pages resumable', async () => {
  await render();
  act(() => batch.setName('vision'));
  fetcher.mockResolvedValueOnce(response({ error: 'changed_service', message: '已变更' }, 409));
  await act(async () => batch.run([1, 2, 3]));
  expect(batch.pending?.pages).toEqual([1, 2, 3]);
  expect(fetcher).toHaveBeenCalledTimes(1);
  expect(batch.status).toContain('已变更');
  expect(writeCache).not.toHaveBeenCalled();
  act(() => batch.discard());
  expect(batch.pending).toBeUndefined();
});

it('keeps unsent pages pending if vision is disabled mid-batch and resumes only on explicit retry', async () => {
  await render();
  act(() => batch.setName('vision'));
  fetcher.mockImplementationOnce(async () => {
    setSceneEnabled('ocr', false);
    return response(machine);
  });
  await act(async () => batch.run([1, 2]));
  expect(batch.pending?.pages).toEqual([2]);
  expect(batch.status).toContain('本浏览器已关闭');
  await act(async () => batch.resume());
  expect(fetcher).toHaveBeenCalledTimes(1);
  act(() => setSceneEnabled('ocr', true));
  expect(fetcher).toHaveBeenCalledTimes(1);
  fetcher.mockResolvedValueOnce(response(machine));
  await act(async () => batch.resume());
  expect(fetcher.mock.calls.map(([url]) => url)).toEqual(['/api/pdf/sample/ocr/1', '/api/pdf/sample/ocr/2']);
  expect(batch.pending).toBeUndefined();
});

it('rechecks the OCR scene after proofreading confirmation', async () => {
  await render('first', undefined, true);
  ask.mockImplementationOnce(() => {
    setSceneEnabled('ocr', false);
    return true;
  });
  await act(async () => button('AI 校对本行')!.click());
  expect(host.textContent).toContain('本浏览器已关闭');
  expect(fetcher).not.toHaveBeenCalled();
});

it('a correction received while a page is in flight wins over late machine output', async () => {
  const edits = new Map<number, unknown>();
  await render('first', edits);
  fetcher.mockImplementationOnce(async () => {
    edits.set(1, {});
    return response(machine);
  });
  await act(async () => batch.run([1]));
  expect(writeCache).not.toHaveBeenCalled();
  expect(batch.machine[1]).toBeUndefined();
});

it('retains the page in memory after a storage failure, without pretending that it was committed', async () => {
  await render();
  fetcher.mockResolvedValueOnce(response(machine));
  vi.mocked(writeCache).mockRejectedValueOnce(new Error('quota'));
  await act(async () => batch.run([1, 2]));
  expect(batch.machine[1]).toEqual(machine);
  expect(batch.status).toContain('无法持久保存');
  expect(batch.pending?.pages).toEqual([1, 2]);
  expect(fetcher).toHaveBeenCalledTimes(1);
});

it('does not send an unconfirmed line, hides COPY and only adopts a proposed change into a draft', async () => {
  await render('first', undefined, true);
  expect(button('复制本页文字')).toBeUndefined();
  const field = host.querySelector('textarea')!;
  expect(field.dispatchEvent(new Event('copy', { bubbles: true, cancelable: true }))).toBe(false);
  ask.mockReturnValueOnce(false);
  await act(async () => button('AI 校对本行')!.click());
  expect(fetcher).not.toHaveBeenCalled();
  fetcher.mockResolvedValueOnce(response({ lines: [{ text: 'A🙂乙' }] }));
  await act(async () => button('AI 校对本行')!.click());
  expect(JSON.parse(String(fetcher.mock.calls[0][1]?.body))).toEqual({
    sha: 'first',
    engine: 'vision',
    scope: 'fixture',
    area: lineCrop(machine.lines[0].box),
    proofread: 'A🙂甲',
  });
  expect(field.value).toBe('A🙂甲');
  act(() => button('采用到草稿')!.click());
  expect(field.value).toBe('A🙂乙');
  expect(fetcher).toHaveBeenCalledTimes(1);
  expect(writeCache).not.toHaveBeenCalled();
});
