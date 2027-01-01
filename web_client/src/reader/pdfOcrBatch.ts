import { useCallback, useContext, useEffect, useMemo, useRef, useState } from 'react';
import { ReadingPausedContext } from './useReadingClock';
import { ApiError } from '../api/client';
import { cloudAvailable } from '../api/cloudConnection';
import type { CloudBook } from '../api/types';
import type { OcrPage } from './PdfOcr';
import {
  cacheScope,
  changeJob,
  clearCache,
  readCache,
  type Job,
  type OcrManifest,
  type OcrReceipt,
  type OcrWork,
} from './pdfOcrCache';
import { engineNames, isRemote, requestOcr, useDefaultEngine, useOcrEngines } from './pdfOcrEngines';

export function parsePages(value: string, total: number) {
  const pages = new Set<number>();
  for (const token of value.split(/[,，]/)) {
    const m = /^(\d+)(?:\s*[-–—]\s*(\d+))?$/.exec(token.trim());
    if (!m) return [];
    const start = +m[1],
      end = +(m[2] ?? m[1]);
    if (start < 1 || start > end || end > total) return [];
    for (let i = start; i <= end; i++) pages.add(i);
  }
  return [...pages].sort((a, b) => a - b);
}
export function formatPages(pages: number[]) {
  const ranges = [];
  for (let i = 0; i < pages.length; i++) {
    const start = pages[i];
    while (pages[i + 1] === pages[i] + 1) i++;
    ranges.push(start === pages[i] ? String(start) : start + '–' + pages[i]);
  }
  return ranges.join(', ');
}

export function loadJob(value: string, total: number): Job | undefined {
  try {
    const job = JSON.parse(value);
    if (
      !engineNames.includes(job.engine) ||
      !Array.isArray(job.pages) ||
      !job.pages.length ||
      !Number.isInteger(job.total) ||
      job.total < job.pages.length ||
      job.total > total ||
      !job.pages.every(
        (p: number, i: number) =>
          Number.isInteger(p) && p >= 1 && p <= total && (i === 0 || p > job.pages[i - 1]),
      )
    )
      return;
    if (job.area) {
      const { pageNumber, left, top, right, bottom } = job.area;
      if (
        job.total !== 1 ||
        pageNumber !== job.pages[0] ||
        ![left, top, right, bottom].every((n) => Number.isFinite(n) && n >= 0 && n <= 1) ||
        left >= right ||
        top >= bottom
      )
        return;
    }
    // Resume only job parameters, never a retired reading-source setting.
    const { engine, pages, total: count, area, batch, failed, scope } = job;
    return { engine, pages, total: count, area, batch, failed, scope };
  } catch {
    return;
  }
}
type RecognitionSource = {
  renderedPages?: number[];
  manifest?: OcrManifest;
  refresh: () => Promise<OcrManifest | undefined>;
};

export function useOcrBatch(
  book: CloudBook,
  total: number,
  current: number,
  edits: Map<number, unknown>,
  shown: boolean,
  source: RecognitionSource,
) {
  const { bookKey, fileSha256: sha } = book;
  const scope = cacheScope(book);
  const [localSnapshot, setSnapshot] = useState(source.manifest);
  const snapshot = localSnapshot ?? source.manifest;
  const pending = useMemo(
    () => snapshot?.job && loadJob(JSON.stringify(snapshot.job), total),
    [snapshot?.job, total],
  );
  const index = useMemo(() => new Map(snapshot?.pages.map((item) => [item.page, item])), [snapshot?.pages]);
  const [progress, setProgress] = useState('');
  const [queued, setQueued] = useState(false);
  const [status, setStatus] = useState('');
  const [readError, setReadError] = useState('');
  const [retryRead, setRetryRead] = useState(0);
  const [selected, setName] = useState<string>();
  const preferred = useDefaultEngine();
  const name = selected ?? preferred;
  // Re-enable the engines query when returning from in-reader settings.
  const configuring = useContext(ReadingPausedContext);
  const { engines, providers } = useOcrEngines(shown && !configuring);
  // Only keep nearby rendered pages in memory. An invalidation replaces the
  // manifest, so old text cannot survive a clear or an edition change.
  const [loaded, setLoaded] = useState<Record<number, { revision: string; data: OcrPage }>>({});
  const machine = useMemo(() => {
    const pages: Record<number, OcrPage> = {};
    for (const [page, item] of Object.entries(loaded)) {
      if (item.revision === index.get(+page)?.revision) pages[+page] = item.data;
    }
    return pages;
  }, [loaded, index]);
  const active = useRef(0);
  const pausing = useRef(false);
  const locked = useRef(false);
  const latest = useRef(edits);
  const rendered = useMemo(
    () => new Set([current, ...(source.renderedPages ?? [])]),
    [current, source.renderedPages],
  );
  const visible = useRef(rendered);
  const sourceRef = useRef(source);
  latest.current = edits;
  visible.current = rendered;
  sourceRef.current = source;
  useEffect(() => {
    if (!locked.current) setSnapshot(source.manifest);
  }, [source.manifest]);
  useEffect(() => {
    setLoaded({});
    const stop = () => {
      active.current++;
      pausing.current = true;
      locked.current = false;
      setQueued(false);
      setProgress('');
    };
    window.addEventListener('anx:cloud-paused', stop);
    return () => {
      stop();
      window.removeEventListener('anx:cloud-paused', stop);
    };
  }, [scope]);
  const requests = useRef(new Map<string, Promise<OcrPage>>());
  const getPage = useCallback(
    (page: number, revision: string) => {
      const key = JSON.stringify([scope, page, revision]);
      const inFlight = requests.current.get(key);
      if (inFlight) return inFlight;
      const pending = readCache(scope, page, revision).finally(() => requests.current.delete(key));
      requests.current.set(key, pending);
      return pending;
    },
    [scope],
  );
  const read = useCallback(
    async (page: number, fresh?: OcrManifest) => {
      if (!fresh && machine[page]) return machine[page];
      const entry = fresh ? fresh.pages.find((item) => item.page === page) : index.get(page);
      return entry && getPage(page, entry.revision);
    },
    [machine, getPage, index],
  );
  useEffect(() => {
    let live = true;
    setReadError('');
    setLoaded((previous) => {
      const entries = Object.entries(previous);
      const keep = entries.filter(
        ([p, item]) => rendered.has(+p) && index.get(+p)?.revision === item.revision,
      );
      return keep.length === entries.length ? previous : Object.fromEntries(keep);
    });
    for (const page of rendered) {
      const item = index.get(page);
      if (!item || page <= 0 || page > total || loaded[page]?.revision === item.revision) continue;
      void getPage(page, item.revision)
        .then((data) => {
          if (live) setLoaded((prev) => ({ ...prev, [page]: { revision: item.revision, data } }));
        })
        .catch(() => {
          if (live && page === current) setReadError('未能读取本页识别结果，请检查云库连接。');
        });
    }
    return () => {
      live = false;
    };
  }, [rendered, current, total, index, getPage, retryRead]);

  async function reload() {
    const manifest = await sourceRef.current.refresh();
    if (!manifest) throw Error('尚未核对本书的云端识别记录。');
    setSnapshot(manifest);
    return manifest;
  }

  async function manage(discard: boolean, page?: number) {
    if (!cloudAvailable() || locked.current || !snapshot) return;
    if (
      !discard &&
      !window.confirm(
        '清除云库中' +
          (page ? '本页' : '整本书') +
          '的机器识别结果？所有设备都会失去这些结果。保留校正、草稿和批注。',
      )
    )
      return;
    locked.current = true;
    const id = ++active.current;
    try {
      const next = discard
        ? await changeJob(scope, snapshot.revision, null)
        : await clearCache(scope, snapshot.revision, page);
      if (id !== active.current) return;
      setSnapshot({
        protectedPages: snapshot.protectedPages,
        confirmedPages: snapshot.confirmedPages,
        ...next,
        pages: discard ? snapshot.pages : snapshot.pages.filter((item) => page && item.page !== page),
      });
      setStatus(discard ? '已放弃剩余任务。' : page ? '已清除本页识别结果。' : '已清除本书识别结果。');
      if (!discard && snapshot.confirmedPages?.length) await reload();
    } catch (error) {
      if (id !== active.current) return;
      setStatus(error instanceof ApiError ? error.message : '云库操作未确认，请刷新核对。');
      await reload().catch(() => {});
    } finally {
      if (id === active.current) locked.current = false;
    }
  }

  const run = async (job: Job, resume = false) => {
    if (!cloudAvailable() || locked.current || !job.pages.length || job.area) return;
    const engine = engines.find((e) => e.name === job.engine);
    if (!engine) {
      setStatus('上次的识别服务不可用，请到「设置 → 文字识别（OCR）」检查。');
      return;
    }
    locked.current = true;
    pausing.current = false;
    const id = ++active.current;
    setProgress('核对页码和云端记录…');
    setStatus('');
    let done = 0,
      blank = 0,
      kept = 0;
    const failed: number[] = [];
    let lastFailure = '';
    try {
      // Re-read before confirmation, including after a lost response. An old
      // tab cannot silently replace a new job or retry a paid page.
      const fresh = await reload();
      if (active.current !== id || pausing.current) return;
      if (fresh.revision !== snapshot?.revision || !!fresh.job !== resume) {
        setStatus('云端识别记录已更新，请核对后继续。');
        return;
      }
      const pagesByNumber = new Map(fresh.pages.map((item) => [item.page, item]));
      const protectedPages = new Set(fresh.protectedPages);
      const confirmed = new Set(fresh.confirmedPages);
      const single = !job.batch && job.total === 1;
      const pages = job.pages.filter(
        (p) =>
          !protectedPages.has(p) &&
          !latest.current.has(p) &&
          (single || (!confirmed.has(p) && (!pagesByNumber.has(p) || pagesByNumber.get(p)?.partial))),
      );
      let skipped = job.pages.length - pages.length;
      if (!pages.length) {
        if (resume)
          setSnapshot({ ...fresh, job: undefined, ...(await changeJob(scope, fresh.revision, null)) });
        setStatus('已跳过 ' + skipped + ' 页，已有校正、草稿、人工确认或完整识别。');
        return;
      }
      const description = '第 ' + formatPages(pages) + ' 页的整页图像';
      const notice =
        (resume && isRemote(engine.name) ? '此前未收到结果的页面可能已计费，继续将重新发送待办页。\n' : '') +
        (job.scope && job.scope !== engine.scope ? '识别服务已变更，请重新核对。\n' : '') +
        (single && confirmed.has(pages[0]) ? '本页已人工确认。识别后文字变化时需要重新核对。\n' : '') +
        (job.total === 1 && !job.batch && pagesByNumber.has(pages[0])
          ? '重新识别会更新本页机器结果，已有校正和草稿将保留。\n'
          : '') +
        '共 ' +
        job.total +
        ' 页，本次处理 ' +
        pages.length +
        ' 页，跳过已保护或已完成 ' +
        skipped +
        ' 页。\n' +
        (isRemote(engine.name)
          ? '将向 ' + engine.label + ' 发送' + description + '，可能产生费用。'
          : '由 ' + engine.label + ' 处理' + description + '，图像不会发往外部服务。') +
        '识别结果自动保存在云库。有整页校正时使用校正，否则使用完整的识别文字。继续吗？';
      if (active.current !== id || pausing.current || !window.confirm(notice)) return;
      let work: OcrWork = await changeJob(scope, fresh.revision, {
        ...job,
        pages,
        scope: engine.scope,
        failed: false,
      });
      if (active.current !== id) return;
      const protections = { protectedPages: fresh.protectedPages, confirmedPages: fresh.confirmedPages };
      setSnapshot({ ...protections, ...work, pages: fresh.pages });
      for (let i = 0; i < pages.length; i++) {
        if (active.current !== id || pausing.current) break;
        const page = pages[i];
        const progress = '第 ' + page + ' 页 · ' + (job.total - pages.length + i + 1) + ' / ' + job.total;
        setProgress(progress);
        let result: OcrReceipt;
        try {
          result = await requestOcr<OcrReceipt>(
            bookKey,
            page,
            {
              sha,
              engine: engine.name,
              scope: engine.scope,
              revision: work.revision,
            },
            {
              active: () => active.current === id && !pausing.current,
              report: (ahead) => {
                setQueued(ahead !== null);
                setProgress(progress + (ahead === null ? '' : ' · 排队中，前方 ' + ahead + ' 页'));
              },
            },
          );
        } catch (error) {
          if (active.current !== id) return;
          if (!(error instanceof ApiError) || error.status !== 422) throw error;
          failed.push(page);
          lastFailure = error.message;
          continue;
        }
        if (active.current !== id) return;
        // The server committed the result and removed this page from the job
        // in one transaction. Proofreading and quick extracts never enter it.
        work = result.work;
        if (result.skipped && result.kept) kept++;
        else if (result.skipped || latest.current.has(page)) skipped++;
        else {
          const value: OcrPage = { lines: result.lines, ...(result.partial && { partial: true }) };
          const revision = work.revision;
          pagesByNumber.set(page, { page, revision, empty: !value.lines.some((line) => line.text.trim()) });
          if (visible.current.has(page))
            setLoaded((prev) => ({ ...prev, [page]: { revision, data: value } }));
          if (value.lines.some((line) => line.text.trim())) done++;
          else blank++;
        }
        setSnapshot({ ...protections, ...work, pages: [...pagesByNumber.values()] });
      }
      if (active.current !== id) return;
      if (failed.length && work.job && work.job.pages.length === failed.length) {
        work = await changeJob(scope, work.revision, { ...work.job, failed: true });
        if (active.current !== id) return;
        setSnapshot({ ...protections, ...work, pages: [...pagesByNumber.values()] });
      }
      setStatus(
        (pausing.current ? '已暂停，已完成的页面仍可查看。' : '') +
          '已识别 ' +
          done +
          ' 页，跳过 ' +
          skipped +
          ' 页，未识别出文字 ' +
          blank +
          ' 页。' +
          (kept ? '另有 ' + kept + ' 页未识别出文字，已保留原结果。' : '') +
          (failed.length ? '第 ' + formatPages(failed) + ' 页失败。' + lastFailure : ''),
      );
    } catch (error) {
      if (id === active.current) {
        setStatus(
          '识别已暂停。' +
            (error instanceof Error && !(error instanceof TypeError)
              ? error.message
              : '请检查网络后核对云端任务。'),
        );
        await reload().catch(() => {});
      }
    } finally {
      if (id === active.current) {
        locked.current = false;
        setProgress('');
        setQueued(false);
        void sourceRef.current.refresh().catch(() => {});
      }
    }
  };
  return {
    pending,
    progress,
    queued,
    status,
    readError,
    engines,
    name,
    setName,
    textRevision: snapshot?.textRevision ?? '',
    protectedPages: snapshot?.protectedPages ?? [],
    confirmedPages: snapshot?.confirmedPages ?? [],
    checking: providers.isFetching,
    serviceError: providers.isError
      ? '无法读取识别服务，请检查云库连接。'
      : providers.data?.locked
        ? '云库无法解锁外部识别服务的凭据。'
        : '',
    checkEngines: providers.refetch,
    refresh: async () => {
      const id = active.current;
      await providers.refetch();
      if (id !== active.current) return;
      try {
        await reload();
        if (id === active.current) {
          setStatus('');
          setRetryRead((n) => n + 1);
        }
      } catch {
        if (id === active.current) setReadError('无法读取云端识别记录。');
      }
    },
    run: (pages: number[], batch = pages.length > 1) =>
      run({
        pages,
        engine: name,
        total: pages.length,
        batch,
      }),
    resume: () => pending && run(pending, true),
    discard: () => manage(true),
    stop: () => {
      pausing.current = true;
      setProgress(queued ? '正在取消排队…' : '本页完成后暂停');
    },
    machine,
    read,
    pages: snapshot?.pages,
    pageRevision: index.get(current)?.revision,
    clear: (page?: number) => manage(false, page),
  };
}
export type OcrBatch = ReturnType<typeof useOcrBatch>;
