import { useCallback, useEffect, useRef, useState } from 'react';
import { ApiError } from '../api/client';
import type { CloudBook } from '../api/types';
import { useReadingDraft } from '../api/useReadingDraft';
import type { PdfRegionAnchor } from './locators';
import type { OcrPage } from './PdfOcr';
import {
  cacheScope,
  adoptCache,
  clearedKey,
  clearCache,
  completePages,
  readCache,
  writeCache,
} from './pdfOcrCache';
import { defaultEngine, defaultKey, engineNames, isRemote, requestOcr, useOcrEngines } from './pdfOcrEngines';

type Job = {
  pages: number[];
  engine: string;
  total: number;
  area?: PdfRegionAnchor;
  failed?: boolean;
  scope?: string;
};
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
    // Keep an older server-local job's exact pages and crop. Resume still
    // requires an available local model and explicit confirmation.
    if (job?.engine === 'local') job.engine = 'rapid';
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
export function mergeArea(source: OcrPage | undefined, area: PdfRegionAnchor, result: OcrPage): OcrPage {
  const outside =
    source?.lines.filter(({ box: [l, t, r, b] }) => {
      const x = (l + r) / 2,
        y = (t + b) / 2;
      return l === r || t === b || x < area.left || x > area.right || y < area.top || y > area.bottom;
    }) ?? [];
  const lines = [...outside, ...result.lines].sort((a, b) => a.box[1] - b.box[1] || a.box[0] - b.box[0]);
  return !source || source.partial ? { lines, partial: true } : { lines };
}

export function useOcrBatch(
  book: CloudBook,
  total: number,
  current: number,
  edits: Map<number, unknown>,
  shown: boolean,
) {
  const { bookKey, fileSha256: sha } = book;
  const scope = cacheScope(book);
  const [stored, setStored] = useReadingDraft('pdf-batch', bookKey, sha ?? '');
  const pending = loadJob(stored, total);
  const [progress, setProgress] = useState('');
  const [status, setStatus] = useState('');
  const [area, setArea] = useState<PdfRegionAnchor>();
  const [name, setName] = useState(defaultEngine);
  const { engines, providers } = useOcrEngines(shown);
  const [machine, setMachine] = useState<Record<number, OcrPage>>({});
  const active = useRef(0);
  const pausing = useRef(false);
  const locked = useRef(false);
  const latest = useRef(edits);
  const visible = useRef(current);
  latest.current = edits;
  visible.current = current;
  useEffect(() => {
    function changed(event: StorageEvent) {
      if (event.key === defaultKey()) setName(defaultEngine());
      if (event.key === clearedKey() && event.newValue) {
        try {
          const [changedScope, page] = JSON.parse(event.newValue);
          if (changedScope === scope) forget(page);
        } catch {
          /* Invalid notification. */
        }
      }
    }
    window.addEventListener('storage', changed);
    return () => {
      active.current++;
      window.removeEventListener('storage', changed);
    };
  }, [scope]);
  const read = useCallback(
    async (page: number) => machine[page] ?? (await readCache(scope, page).catch(() => undefined)),
    [machine, scope],
  );
  useEffect(() => {
    void adoptCache(book).catch(() => {});
  }, [scope]);
  useEffect(() => {
    let live = true;
    if (current > 0) {
      for (const page of [current - 1, current, current + 1]) {
        if (page <= 0 || page > total) continue;
        void readCache(scope, page)
          .then((data) => {
            if (live && data) setMachine((prev) => (prev[page] ? prev : { ...prev, [page]: data }));
          })
          .catch(() => {});
      }
    }
    return () => {
      live = false;
    };
  }, [scope, current, total]);
  function forget(page?: number) {
    setMachine((prev) => {
      if (!page) return {};
      const next = { ...prev };
      delete next[page];
      return next;
    });
  }
  const clear = async (page?: number) => {
    if (
      locked.current ||
      !window.confirm(
        '清除本浏览器中' + (page ? '本页' : '整本书') + '的机器识别缓存？保留校正、草稿和批注。',
      )
    )
      return;
    try {
      await clearCache(scope, page);
      forget(page);
      setStatus(page ? '已清除本页识别结果。' : '已清除本书识别缓存。');
    } catch {
      setStatus('未能清除浏览器识别缓存。');
    }
  };
  const run = async (job: Job) => {
    if (locked.current || !job.pages.length) return;
    const engine = engines.find((e) => e.name === job.engine);
    if (!engine) {
      setStatus('上次的识别服务不可用，请到「设置 → 文字识别（OCR）」检查。');
      return;
    }
    locked.current = true;
    pausing.current = false;
    const id = ++active.current;
    setProgress('核对页码和缓存…');
    setStatus('');
    let done = 0,
      blank = 0;
    const failed: number[] = [];
    let lastFailure = '';
    try {
      const complete =
        job.total > 1 ? await completePages(scope).catch(() => new Set<number>()) : new Set<number>();
      if (active.current !== id || pausing.current) return;
      const pages = job.pages.filter((p) => !latest.current.has(p) && !complete.has(p));
      let skipped = job.pages.length - pages.length;
      if (!pages.length) {
        setStored('');
        setStatus('已跳过 ' + skipped + ' 页，均已校正或识别完成。');
        return;
      }
      const description = job.area
        ? '第 ' + pages[0] + ' 页框选区域'
        : '第 ' + formatPages(pages) + ' 页的整页图像';
      const notice =
        (job.scope && job.scope !== engine.scope ? '识别服务已变更，请重新核对。\n' : '') +
        (job.total === 1 && !job.area && (await read(pages[0]))
          ? '重新识别会更新本页机器结果，已有校正和草稿将保留。\n'
          : '') +
        '共 ' +
        job.total +
        ' 页，本次处理 ' +
        pages.length +
        ' 页，跳过已校正或完整识别 ' +
        skipped +
        ' 页。\n' +
        (isRemote(engine.name)
          ? '将向 ' + engine.label + ' 发送' + description + '，可能产生费用。'
          : '由 ' + engine.label + ' 处理' + description + '，图像不会发往外部服务。') +
        '继续吗？';
      if (active.current !== id || pausing.current || !window.confirm(notice)) return;
      const checkpoint = (remaining: number[]) => {
        const next = [...failed, ...remaining];
        setStored(
          next.length
            ? JSON.stringify({ ...job, scope: engine.scope, pages: next, failed: !remaining.length })
            : '',
        );
      };
      checkpoint(pages);
      for (let i = 0; i < pages.length; i++) {
        const page = pages[i];
        setProgress('第 ' + page + ' 页 · ' + (job.total - pages.length + i + 1) + ' / ' + job.total);
        const previous = await read(page);
        if (active.current !== id) return;
        if (pausing.current) break;
        if (latest.current.has(page) || (job.total > 1 && previous && !previous.partial)) skipped++;
        else {
          const a = job.area;
          let result: OcrPage;
          try {
            result = await requestOcr<OcrPage>(bookKey, page, {
              sha,
              engine: engine.name,
              scope: engine.scope,
              area: a ? [a.left, a.top, a.right, a.bottom] : undefined,
            });
          } catch (error) {
            if (active.current !== id) return;
            // Do not continue transmitting on lost connectivity, service changes,
            // a different book, or rate limits. Only this page failed for 422.
            if (!(error instanceof ApiError) || error.status !== 422) throw error;
            failed.push(page);
            lastFailure = error.message;
            checkpoint(pages.slice(i + 1));
            if (pausing.current) break;
            continue;
          }
          if (active.current !== id) return;
          if (latest.current.has(page)) skipped++;
          else if (a && !result.lines.length) {
            // An empty crop must never erase the old lines in that region.
            failed.push(page);
            lastFailure = '框选区域未识别出文字。可重试，或结束任务后重新框选。';
          } else {
            const value = a ? mergeArea(previous, a, result) : result;
            try {
              await writeCache(scope, page, { ...value, title: book.title });
            } catch {
              if (active.current !== id) return;
              setMachine((prev) => ({ ...prev, [page]: value }));
              setStatus('第 ' + page + ' 页暂存在本次阅读中，浏览器无法持久保存。已暂停，请先保存人工校正。');
              return;
            }
            if (active.current !== id) return;
            if (Math.abs(visible.current - page) <= 1 || machine[page]) {
              setMachine((prev) => ({ ...prev, [page]: value }));
            }
            if (value.lines.length) done++;
            else blank++;
          }
        }
        checkpoint(pages.slice(i + 1));
        if (pausing.current && i + 1 < pages.length) break;
      }
      setArea(undefined);
      setStatus(
        (pausing.current ? '已暂停，已完成的页面仍可查看。' : '') +
          '已识别 ' +
          done +
          ' 页，跳过 ' +
          skipped +
          ' 页，未识别出文字 ' +
          blank +
          ' 页。' +
          (failed.length ? '第 ' + formatPages(failed) + ' 页失败。' + lastFailure : ''),
      );
    } catch (error) {
      if (id === active.current) {
        setStatus('识别已暂停。' + (error instanceof ApiError ? error.message : '请检查网络后继续识别。'));
        void providers.refetch();
      }
    } finally {
      if (id === active.current) {
        locked.current = false;
        setProgress('');
      }
    }
  };
  return {
    pending,
    progress,
    status,
    area: area?.pageNumber === current ? area : undefined,
    setArea,
    engines,
    name,
    setName,
    checking: providers.isFetching,
    unavailable: providers.isError || !!providers.data?.locked,
    refresh: () => providers.refetch(),
    run: (pages: number[]) =>
      run({
        pages,
        engine: name,
        total: pages.length,
        area: area?.pageNumber === current ? area : undefined,
      }),
    resume: () => pending && run(pending),
    discard: () => {
      setStored('');
      setArea(undefined);
      setStatus('');
    },
    stop: () => {
      pausing.current = true;
      setProgress('本页完成后暂停');
    },
    machine,
    read,
    clear,
  };
}
export type OcrBatch = ReturnType<typeof useOcrBatch>;
