import React, { act } from 'react';
import { createRoot } from 'react-dom/client';
import { afterEach, beforeEach, expect, it, vi } from 'vitest';
import type { PDFDocumentProxy } from 'pdfjs-dist';
import type { CloudBook } from '../api/types';
import { PdfOcr } from '../reader/PdfOcr';
import { lineCrop, ProofDiff, region } from '../reader/PdfOcrRegion';
import { useOcrBatch, loadJob, type OcrBatch } from '../reader/pdfOcrBatch';
import { cacheScope, changeJob, readCache, type OcrManifest } from '../reader/pdfOcrCache';
import { defaultEngine, defaultKey, requestOcr } from '../reader/pdfOcrEngines';
import { libraryStorageKey } from '../api/client';
import { cloudState, resetCloudState } from '../api/cloudState';
import { setSceneEnabled } from '../api/scenePermissions';

vi.mock('../reader/pdfOcrCache', async (importOriginal) => ({
  ...(await importOriginal<typeof import('../reader/pdfOcrCache')>()),
  readCache: vi.fn(),
  changeJob: vi.fn(),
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
const records = new Map<string, OcrManifest>();
const texts = new Map<string, typeof machine>();
let serial = 0;
const edition = (sha = 'first') => cacheScope({ ...book, fileSha256: sha });
const manifest = (scope = edition()): OcrManifest => {
  if (!records.has(scope)) records.set(scope, { revision: '', pages: [] });
  return records.get(scope)!;
};
const committed = vi.fn();
let loseReply = false;

function Reader({ sha, edits, show }: { sha: string; edits?: Map<number, unknown>; show?: boolean }) {
  batch = useOcrBatch({ ...book, fileSha256: sha }, 5, 1, edits ?? new Map(), true, {
    manifest: manifest(edition(sha)),
    refresh: async () => manifest(edition(sha)),
  });
  return show ? (
    <PdfOcr
      doc={{} as PDFDocumentProxy}
      readingViewport={{current:null}}
      visiblePages={[1]}
      edits={new Map()}
      askAi={vi.fn()}
      bookKey={book.bookKey}
      sha={sha}
      page={1}
      id="sample"
      total={5}
      batch={batch}
      allowCopy={false}
      original="PDF 旧原文"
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
  loseReply = false;
  serial = 0;
  records.clear();
  texts.clear();
  resetCloudState();
  localStorage.clear();
  vi.stubGlobal('IS_REACT_ACT_ENVIRONMENT', true);
  root = createRoot(host);
  vi.mocked(readCache).mockImplementation(async (_scope, _page, revision) => texts.get(revision)!);
  vi.mocked(changeJob).mockImplementation(async (scope, revision, job) => {
    const current = manifest(scope);
    if (revision !== current.revision) throw Error('陈旧识别任务');
    const work = { revision: String(++serial), job: job ?? undefined };
    records.set(scope, { ...work, pages: current.pages });
    return work;
  });
  vi.stubGlobal('fetch', async (url: string, init: RequestInit) => {
    const body = JSON.parse(String(init.body));
    const reply = await fetcher(url, init);
    if (!reply.ok || !body.revision) return reply;
    const data = await reply.json();
    const scope = edition(body.sha);
    const current = manifest(scope);
    if (body.revision !== current.revision || !current.job)
      return response({ message: '任务已更新' }, 409);
    const page = Number(url.split('/').at(-1));
    const remaining = current.job.pages.filter((p) => p !== page);
    const next = {
      revision: String(++serial),
      job: remaining.length ? { ...current.job, pages: remaining } : undefined,
    };
    const pages = [...current.pages];
    if (!data.skipped) {
      committed();
      pages.push({ page, revision: next.revision, partial: data.partial });
      texts.set(next.revision, data);
    }
    records.set(scope, { ...next, pages });
    if (loseReply) {
      loseReply = false;
      throw new TypeError('response lost');
    }
    return response({ ...data, work: next });
  });
  vi.stubGlobal('confirm', ask.mockReturnValue(true));
});
afterEach(() => {
  act(() => root.unmount());
  resetCloudState();
  vi.clearAllMocks();
  vi.unstubAllGlobals();
  localStorage.clear();
});

it('validates restored jobs, bounded crops and Unicode comparison ranges', () => {
  const area = region(2, [0.1, 0.2, 0.7, 0.9]);
  const job = { engine: 'rapid', pages: [2], total: 1, area };
  expect(loadJob(JSON.stringify(job), 5)).toEqual(job);
  expect(loadJob(JSON.stringify({ ...job, preferOcr: false }), 5)).toEqual(job);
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
  cloudState.setItem(defaultKey(), 'vision');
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
  await act(async () => batch.run([1]));
  expect(ask).not.toHaveBeenCalled();
  expect(fetcher).not.toHaveBeenCalled();
  expect(committed).not.toHaveBeenCalled();
});

it('never resumes old crop tasks or merges them into a full page', async () => {
  localReady = false;
  cloudState.setItem(defaultKey(), 'vision');
  const key = libraryStorageKey('draft.' + JSON.stringify(['pdf-batch', book.bookKey, 'first']));
  const area = region(1, [0.1, 0.2, 0.5, 0.6]);
  localStorage.setItem(key, JSON.stringify({ engine: 'vision', pages: [4], total: 1 }));
  records.set(edition(), { revision: 'paused', pages: [],
    job: { engine: 'rapid', pages: [1], total: 1, failed: true, area } });
  await render('first', undefined, true);
  expect(batch.pending).toMatchObject({ engine: 'rapid', pages: [1], area });
  expect(button('重试失败页')).toBeUndefined();
  expect(host.textContent).toContain('旧版框选任务不能继续');
  localReady = true;
  await render('first', undefined, true);
  await act(async () => batch.resume());
  expect(ask).not.toHaveBeenCalled();
  expect(fetcher).not.toHaveBeenCalled();
  await act(async () => batch.discard());
  expect(batch.pending).toBeUndefined();
});

it('skips complete and corrected pages before confirmation and retries isolated errors only', async () => {
  manifest().pages.push({ page: 3, revision: 'verified' });
  await render('first', new Map([[2, {}]]));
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
  expect(committed).toHaveBeenCalledTimes(2);
  expect(batch.machine[1]).toEqual(machine);
});

it('keeps completed blanks for batches and permits explicit page retry', async () => {
  await render();
  fetcher.mockResolvedValueOnce(response({ lines: [] }));
  await act(async () => batch.run([1]));
  expect(batch.machine[1]).toEqual({ lines: [] });
  expect(batch.pending).toBeUndefined();
  expect(batch.status).toContain('未识别出文字 1 页');
  await act(async () => batch.run([1],true));
  expect(ask).toHaveBeenCalledTimes(1);
  expect(committed).toHaveBeenCalledTimes(1);
  fetcher.mockResolvedValueOnce(response({ skipped:true, kept:true }));
  await act(async () => batch.run([1]));
  expect(ask).toHaveBeenCalledTimes(2);
  expect(batch.status).toContain('已保留原结果');
});

it('stops submitting after a service change and leaves the unresolved pages resumable', async () => {
  await render();
  act(() => batch.setName('vision'));
  fetcher.mockResolvedValueOnce(response({ error: 'changed_service', message: '已变更' }, 409));
  await act(async () => batch.run([1, 2, 3]));
  expect(batch.pending?.pages).toEqual([1, 2, 3]);
  expect(fetcher).toHaveBeenCalledTimes(1);
  expect(batch.status).toContain('已变更');
  expect(committed).not.toHaveBeenCalled();
  await act(async () => batch.discard());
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
  expect(batch.status).toContain('当前云库已关闭');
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
  act(() => setSceneEnabled('ocr', false));
  await expect(requestOcr(book.bookKey,1,{sha:'first',engine:'vision',scope:'fixture',
    proofPage:{base:'中文',revision:'',single:true,source:'native'}})).rejects.toThrow('当前云库已关闭');
  expect(fetcher).not.toHaveBeenCalled();
});

it('a correction received while a page is in flight wins over late machine output', async () => {
  const edits = new Map<number, unknown>();
  await render('first', edits);
  fetcher.mockImplementationOnce(async () => {
    edits.set(1, {});
    return response({ skipped: true });
  });
  await act(async () => batch.run([1]));
  expect(committed).not.toHaveBeenCalled();
  expect(batch.machine[1]).toBeUndefined();
});

it('recovers the committed result when the reply is lost without retrying its paid page', async () => {
  await render();
  act(() => batch.setName('vision'));
  fetcher.mockResolvedValueOnce(response(machine));
  loseReply = true;
  await act(async () => batch.run([1, 2]));
  expect(batch.machine[1]).toEqual(machine);
  expect(batch.pending?.pages).toEqual([2]);
  expect(fetcher).toHaveBeenCalledTimes(1);
  await render('next');
  expect(batch.pending).toBeUndefined();
  expect(batch.machine[1]).toBeUndefined();
  await render('first');
  expect(batch.pending?.pages).toEqual([2]);
  expect(batch.machine[1]).toEqual(machine);
  expect(fetcher).toHaveBeenCalledTimes(1);
  fetcher.mockResolvedValueOnce(response(machine));
  await act(async () => batch.resume());
  expect(fetcher.mock.calls.map(([url]) => url)).toEqual(['/api/pdf/sample/ocr/1', '/api/pdf/sample/ocr/2']);
});

it('does not resubmit when another device completed the pending job', async () => {
  manifest().job = { engine: 'rapid', pages: [2], total: 1 };
  await render();
  records.set(edition(), { revision: 'completed-elsewhere', pages: [] });
  await act(async () => batch.resume());
  expect(batch.pending).toBeUndefined();
  expect(fetcher).not.toHaveBeenCalled();
  expect(ask).not.toHaveBeenCalled();
});

it('never runs a recognition when the server could not save the selected job', async () => {
  await render();
  vi.mocked(changeJob).mockRejectedValueOnce(new Error('保存失败'));
  await act(async () => batch.run([1, 2]));
  expect(batch.machine[1]).toBeUndefined();
  expect(batch.status).toContain('保存失败');
  expect(batch.pending).toBeUndefined();
  expect(fetcher).not.toHaveBeenCalled();
});

it('does not send the page on entry and blocks copying when disallowed',async()=>{
  await render('first',undefined,true);
  expect(button('复制本页文字')).toBeUndefined();
  const field=host.querySelector('textarea')!;
  expect(field.readOnly).toBe(true);
  expect(field.value).toBe('A🙂甲');
  expect(host.textContent).not.toContain('本书优先使用识别文字');
  expect(field.dispatchEvent(new Event('copy',{bubbles:true,cancelable:true}))).toBe(false);
  expect(button('对照校正')).toBeDefined();
  expect(fetcher).not.toHaveBeenCalled();
  expect(committed).not.toHaveBeenCalled();
});

it('keeps unsaved legacy edits out of the active text and the recognition request', async () => {
  const name = libraryStorageKey('draft.' + JSON.stringify(['pdf-ocr', book.bookKey, 'first', 'sample/1']));
  cloudState.setItem(name, JSON.stringify({ text: '仅在草稿中的修改' }));
  await render('first', undefined, true);
  expect(host.querySelector('textarea')?.value).toBe('仅在草稿中的修改');
  expect(host.querySelector('details pre')?.textContent).toBe('A🙂甲');
  expect(host.textContent).not.toContain('本书优先使用识别文字');
  expect(fetcher).not.toHaveBeenCalled();
  expect(committed).not.toHaveBeenCalled();
});

it('resumes a pre-upgrade job without sending its obsolete text-source flag', async () => {
  const oldJob = { engine: 'rapid', pages: [2], total: 1, preferOcr: false };
  manifest().job = oldJob;
  await render();
  fetcher.mockResolvedValueOnce(response(machine));
  await act(async () => batch.resume());
  expect(fetcher).toHaveBeenCalledTimes(1);
  const resumed = vi.mocked(changeJob).mock.calls.at(-1)?.[2];
  expect(resumed).toMatchObject({ engine: 'rapid', pages: [2] });
  expect(resumed).not.toHaveProperty('preferOcr');
});

it('skips cloud drafts for a batch, including a one-page range, until released',async()=>{
  manifest().protectedPages=[1,2];
  await render();
  await act(async()=>batch.run([1],true));
  expect(ask).not.toHaveBeenCalled();
  expect(fetcher).not.toHaveBeenCalled();
  fetcher.mockResolvedValueOnce(response(machine));
  await act(async()=>batch.run([1,2,4],true));
  expect(ask).toHaveBeenCalledWith(expect.stringContaining('本次处理 1 页'));
  const job = vi.mocked(changeJob).mock.calls.at(-1)?.[2];
  expect(job).toMatchObject({ batch: true, pages: [4] });
  expect(job).not.toHaveProperty('preferOcr');
});

it('protects confirmed pages from a range or a whole book but permits an explicit single retry', async () => {
  manifest().confirmedPages = [1,2];
  await render();
  await act(async () => batch.run([1],true));
  await act(async () => batch.run([1,2]));
  expect(ask).not.toHaveBeenCalled();
  expect(fetcher).not.toHaveBeenCalled();
  fetcher.mockResolvedValueOnce(response(machine));
  await act(async () => batch.run([1], false));
  expect(ask).toHaveBeenCalledWith(expect.stringContaining('本页已人工确认'));
  expect(fetcher).toHaveBeenCalledTimes(1);
});

it('loads only displayed text, shares in-flight reads and drops cleared or changed revisions', async () => {
  records.set(edition(), { revision: 'one', pages: [{ page: 1, revision: 'a' }, { page: 2, revision: 'b' }] });
  texts.set('a', machine);
  texts.set('b', machine);
  await render();
  expect(readCache).toHaveBeenCalledExactlyOnceWith(edition(), 1, 'a');
  expect(batch.machine).toEqual({ 1: machine });
  expect(await Promise.all([batch.read(2), batch.read(2)])).toEqual([machine, machine]);
  expect(readCache).toHaveBeenCalledTimes(2);
  records.set(edition(), { revision: 'two', pages: [] });
  await render();
  expect(batch.machine).toEqual({});
  expect(await batch.read(1)).toBeUndefined();
  expect(fetcher).not.toHaveBeenCalled();
});

it('does not submit additional OCR pages after the active visit ends', async () => {
  await render();
  fetcher.mockImplementationOnce(async () => {
    window.dispatchEvent(new Event('anx:cloud-paused'));
    return response(machine);
  });
  await act(async () => batch.run([1, 2, 3]));
  expect(fetcher).toHaveBeenCalledTimes(1);
  expect(manifest().job?.pages).toEqual([2, 3]);
});

it('allows retrying a failed cloud read without submitting another recognition', async () => {
  records.set(edition(), { revision: 'unchanged', pages: [{ page: 1, revision: 'existing' }] });
  texts.set('existing', machine);
  vi.mocked(readCache).mockRejectedValueOnce(new Error('read interrupted'));
  await render('first', undefined, true);
  expect(batch.machine).toEqual({});
  expect(batch.readError).toContain('未能读取');
  expect(button('重试读取')).toBeDefined();
  await act(async () => button('重试读取')!.click());
  expect(button('重试读取')).toBeUndefined();
  expect(readCache).toHaveBeenCalledTimes(2);
  expect(batch.machine[1]).toEqual(machine);
  expect(batch.status).toBe('');
  expect(fetcher).not.toHaveBeenCalled();
});

it('cancels the waiting page, keeps the pending job and resumes only on another confirmation', async () => {
  vi.useFakeTimers();
  try {
    await render();
    const held = { queue: { ticket: 'next', ahead: 3 } };
    const transport = vi.fn(async (_url: string, init: RequestInit) =>
      init.method === 'POST' ? response(held, 202) : response({ cancelled: true }),
    );
    vi.stubGlobal('fetch', transport);
    let running!: Promise<void>;
    await act(async () => { running = batch.run([1, 2]); });
    expect(batch.queued).toBe(true);
    expect(batch.progress).toContain('前方 3 页');
    await act(async () => batch.stop());
    await act(async () => {
      await vi.advanceTimersByTimeAsync(800);
      await running;
    });
    expect(transport.mock.calls.map(([url, init]) => [url, init.method])).toEqual([
      ['/api/pdf/sample/ocr/1', 'POST'],
      ['/api/pdf/ocr-queue/next', 'DELETE'],
    ]);
    expect(batch.status).toContain('已取消排队');
    expect(batch.pending?.pages).toEqual([1, 2]);
    expect(batch.queued).toBe(false);
    await vi.advanceTimersByTimeAsync(30000);
    expect(transport).toHaveBeenCalledTimes(2);
    ask.mockReturnValueOnce(false);
    await act(async () => { await batch.resume(); });
    expect(ask).toHaveBeenCalledTimes(2);
    expect(transport).toHaveBeenCalledTimes(2);
  } finally {
    vi.useRealTimers();
  }
});

it('keeps waiting until the queue is ready, then only posts the same paid page once', async () => {
  vi.useFakeTimers();
  try {
    const transport = vi.fn<typeof fetch>();
    vi.stubGlobal('fetch', transport);
    const position = (ahead: number) => response({ queue: { ticket: 'q', ahead } }, 202);
    transport.mockResolvedValueOnce(position(2)).mockResolvedValueOnce(position(1))
      .mockResolvedValueOnce(position(0)).mockResolvedValueOnce(response({ text: 'ready' }));
    const report = vi.fn();
    const result = requestOcr('b', 6, {
      engine: 'vision', scope: 'v', sha: 'version', area: [0, 0, 1, 1], extract: 'text',
    }, { active: () => true, report });
    await vi.advanceTimersByTimeAsync(1600);
    expect(await result).toEqual({ text: 'ready' });
    expect(report.mock.calls).toEqual([[2], [1], [null]]);
    const posts = transport.mock.calls.filter(([, init]) => init!.method === 'POST');
    expect(posts).toHaveLength(2);
    expect(JSON.parse(String(posts[1][1]!.body))).toEqual({
      ...JSON.parse(String(posts[0][1]!.body)), ticket: 'q',
    });
  } finally {
    vi.useRealTimers();
  }
});

it('never sends a queued page after cancellation while a position check is in flight', async () => {
  vi.useFakeTimers();
  try {
    let active = true;
    const transport = vi.fn<typeof fetch>();
    vi.stubGlobal('fetch', transport);
    transport.mockResolvedValueOnce(response({ queue: { ticket: 'q', ahead: 1 } }, 202))
      .mockImplementationOnce(async () => {
        active = false;
        return response({ queue: { ticket: 'q', ahead: 0 } }, 202);
      }).mockResolvedValueOnce(response({ cancelled: true }));
    const result = requestOcr('b', 4, {
      engine: 'vision', scope: 'v', sha: 'version', proofPage: { source: 'native', base: 'text', revision: '', single: true },
    }, { active: () => active, report: () => {} });
    const check = expect(result).rejects.toMatchObject({ code: 'ocr_cancelled' });
    await vi.advanceTimersByTimeAsync(800);
    await check;
    expect(transport.mock.calls.map(([, init]) => init!.method)).toEqual(['POST', 'GET', 'DELETE']);
  } finally {
    vi.useRealTimers();
  }
});
