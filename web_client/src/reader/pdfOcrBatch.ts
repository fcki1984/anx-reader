import { useCallback, useEffect, useMemo, useRef, useState } from 'react';
import { ApiError } from '../api/client';
import { cloudAvailable } from '../api/cloudConnection';
import type { CloudBook } from '../api/types';
import type { PdfRegionAnchor } from './locators';
import type { OcrPage } from './PdfOcr';
import {
  cacheScope, changeJob, clearCache, readCache, type Job, type OcrManifest, type OcrReceipt, type OcrWork,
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
    return job;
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
  const [snapshot, setSnapshot] = useState(source.manifest);
  const pending = useMemo(() => snapshot?.job && loadJob(JSON.stringify(snapshot.job), total), [snapshot?.job, total]);
  const index = useMemo(() => new Map(snapshot?.pages.map((item) => [item.page, item])), [snapshot?.pages]);
  const [progress, setProgress] = useState('');
  const [status, setStatus] = useState('');
  const [retryRead, setRetryRead] = useState(0);
  const [area, setArea] = useState<PdfRegionAnchor>();
  const [selected, setName] = useState<string>();
  const preferred = useDefaultEngine();
  const name = selected ?? preferred;
  const { engines, providers } = useOcrEngines(shown);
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
    };
    window.addEventListener('anx:cloud-paused', stop);
    return () => {
      stop();
      window.removeEventListener('anx:cloud-paused', stop);
    };
  }, [scope]);
  const requests = useRef(new Map<string, Promise<OcrPage>>());
  const getPage = useCallback((page: number, revision: string) => {
    const key = JSON.stringify([scope, page, revision]);
    const inFlight = requests.current.get(key);
    if (inFlight) return inFlight;
    const pending = readCache(scope, page, revision).finally(() => requests.current.delete(key));
    requests.current.set(key, pending);
    return pending;
  }, [scope]);
  const read = useCallback(async (page: number, fresh?: OcrManifest) => {
    if (machine[page]) return machine[page];
    const entry = fresh
      ? fresh.pages.find((item) => item.page === page)
      : index.get(page);
    return entry && getPage(page, entry.revision);
  }, [machine, getPage, index]);
  useEffect(() => {
    let live = true;
    setLoaded((previous) => {
      const entries = Object.entries(previous);
      const keep = entries.filter(([p, item]) => rendered.has(+p) && index.get(+p)?.revision === item.revision);
      return keep.length === entries.length ? previous : Object.fromEntries(keep);
    });
    for (const page of rendered) {
      const item = index.get(page);
      if (!item || page <= 0 || page > total || loaded[page]?.revision === item.revision) continue;
      void getPage(page, item.revision).then((data) => {
        if (live) setLoaded((prev) => ({ ...prev, [page]: { revision: item.revision, data } }));
      }).catch(() => {
        if (live && page === current) setStatus('未能读取本页识别结果，请重新连接云库后刷新。');
      });
    }
    return () => { live = false; };
  }, [rendered, current, total, index, getPage, retryRead]);

  async function reload() {
    const manifest = await sourceRef.current.refresh();
    if (!manifest) throw Error('尚未核对本书的云端识别记录。');
    setSnapshot(manifest);
    return manifest;
  }

  async function manage(discard: boolean, page?: number) {
    if (!cloudAvailable() || locked.current || !snapshot) return;
    if (!discard && !window.confirm('清除云库中' + (page ? '本页' : '整本书') +
        '的机器识别结果？所有设备都会失去这些结果。保留校正、草稿和批注。')) return;
    locked.current = true;
    const id = ++active.current;
    try {
      const next = discard ? await changeJob(scope, snapshot.revision, null) :
        await clearCache(scope, snapshot.revision, page);
      if (id !== active.current) return;
      setSnapshot({ ...next, pages: discard ? snapshot.pages : snapshot.pages.filter((item) => page && item.page !== page) });
      if (discard) setArea(undefined);
      setStatus(discard ? '已放弃剩余任务。' : page ? '已清除本页识别结果。' : '已清除本书识别结果。');
    } catch (error) {
      if (id !== active.current) return;
      setStatus(error instanceof ApiError ? error.message : '云库操作未确认，请刷新核对。');
      await reload().catch(() => {});
    } finally {
      if (id === active.current) locked.current = false;
    }
  }

  const run = async (job: Job, resume = false) => {
    if (!cloudAvailable() || locked.current || !job.pages.length) return;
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
    let done = 0, blank = 0;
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
      const pages = job.pages.filter((p) => !latest.current.has(p) &&
        (job.total === 1 || !pagesByNumber.has(p) || pagesByNumber.get(p)?.partial));
      let skipped = job.pages.length - pages.length;
      if (!pages.length) {
        if (resume) setSnapshot({ ...await changeJob(scope, fresh.revision, null), pages: fresh.pages });
        setStatus('已跳过 ' + skipped + ' 页，均已校正或识别完成。');
        return;
      }
      const description = job.area
        ? '第 ' + pages[0] + ' 页框选区域'
        : '第 ' + formatPages(pages) + ' 页的整页图像';
      const notice =
        (job.scope && job.scope !== engine.scope ? '识别服务已变更，请重新核对。\n' : '') +
        (job.total === 1 && !job.area && pagesByNumber.has(pages[0])
          ? '重新识别会更新本页机器结果，已有校正和草稿将保留。\n' : '') +
        '共 ' + job.total + ' 页，本次处理 ' + pages.length + ' 页，跳过已校正或完整识别 ' + skipped + ' 页。\n' +
        (isRemote(engine.name)
          ? '将向 ' + engine.label + ' 发送' + description + '，可能产生费用。'
          : '由 ' + engine.label + ' 处理' + description + '，图像不会发往外部服务。') +
        '识别结果保存在此云库。继续吗？';
      if (active.current !== id || pausing.current || !window.confirm(notice)) return;
      let work: OcrWork = await changeJob(scope, fresh.revision, {
        ...job, pages, scope: engine.scope, failed: false,
      });
      if (active.current !== id) return;
      setSnapshot({ ...work, pages: fresh.pages });
      for (let i = 0; i < pages.length; i++) {
        if (active.current !== id || pausing.current) break;
        const page = pages[i];
        setProgress('第 ' + page + ' 页 · ' + (job.total - pages.length + i + 1) + ' / ' + job.total);
        const a = job.area;
        let result: OcrReceipt;
        try {
          result = await requestOcr<OcrReceipt>(bookKey, page, {
            sha, engine: engine.name, scope: engine.scope, revision: work.revision,
            area: a ? [a.left, a.top, a.right, a.bottom] : undefined,
          });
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
        if (result.skipped || latest.current.has(page)) skipped++;
        else {
          const value: OcrPage = { lines: result.lines, ...(result.partial && { partial: true }) };
          const revision = work.revision;
          pagesByNumber.set(page, { page, revision, partial: value.partial });
          if (visible.current.has(page))
            setLoaded((prev) => ({ ...prev, [page]: { revision, data: value } }));
          if (value.lines.length) done++;
          else blank++;
        }
        setSnapshot({ ...work, pages: [...pagesByNumber.values()] });
      }
      if (active.current !== id) return;
      if (failed.length && work.job && work.job.pages.length === failed.length) {
        work = await changeJob(scope, work.revision, { ...work.job, failed: true });
        if (active.current !== id) return;
        setSnapshot({ ...work, pages: [...pagesByNumber.values()] });
      }
      setArea(undefined);
      setStatus(
        (pausing.current ? '已暂停，已完成的页面仍可查看。' : '') +
        '已识别 ' + done + ' 页，跳过 ' + skipped + ' 页，未识别出文字 ' + blank + ' 页。' +
        (failed.length ? '第 ' + formatPages(failed) + ' 页失败。' + lastFailure : ''),
      );
    } catch (error) {
      if (id === active.current) {
        setStatus('识别已暂停。' + (error instanceof Error && !(error instanceof TypeError)
          ? error.message : '请检查网络后核对云端任务。'));
        await reload().catch(() => {});
      }
    } finally {
      if (id === active.current) {
        locked.current = false;
        setProgress('');
      }
    }
  };
  return {
    pending, progress, status,
    area: area?.pageNumber === current ? area : undefined,
    setArea, engines, name, setName,
    checking: providers.isFetching,
    unavailable: providers.isError || !!providers.data?.locked,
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
        if (id === active.current) setStatus('无法读取云端识别记录。');
      }
    },
    run: (pages: number[]) => run({
      pages, engine: name, total: pages.length,
      area: area?.pageNumber === current ? area : undefined,
    }),
    resume: () => pending && run(pending, true),
    discard: () => manage(true),
    stop: () => {
      pausing.current = true;
      setProgress('本页完成后暂停');
    },
    machine, read, pages: snapshot?.pages, pageRevision: index.get(current)?.revision,
    clear: (page?: number) => manage(false, page),
  };
}
export type OcrBatch = ReturnType<typeof useOcrBatch>;
