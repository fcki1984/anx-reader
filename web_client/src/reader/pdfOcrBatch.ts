import { useCallback, useEffect, useRef, useState } from 'react';
import { useQuery } from '@tanstack/react-query';
import { libraryStorageKey, requestJson } from '../api/client';
import { useReadingDraft } from '../api/useReadingDraft';
import type { PdfRegionAnchor } from './locators';
import type { OcrPage } from './PdfOcr';

export type Engine = { name: string; label: string; scope: string };
type Job = { pages: number[]; engine: string; area?: PdfRegionAnchor };
const local = { name: 'local', label: '当前云库服务器', scope: '' };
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

function loadJob(value: string, total: number): Job | undefined {
  try {
    const job = JSON.parse(value);
    if (
      !['local', 'vision', 'mineru'].includes(job.engine) ||
      !Array.isArray(job.pages) ||
      !job.pages.length ||
      !job.pages.every((p: number) => Number.isInteger(p) && p >= 1 && p <= total)
    )
      return;
    if (job.area && (job.pages.length !== 1 || job.area.pageNumber !== job.pages[0])) return;
    return job;
  } catch {
    return;
  }
}

// Machine output is local to this browser and library. Read only the pages
// needed for display, search or speech so opening a long scan stays cheap.
let connection: Promise<IDBDatabase> | undefined;
function open() {
  return (connection ??= new Promise<IDBDatabase>((resolve, reject) => {
    const req = indexedDB.open('anx-pdf-ocr', 1);
    req.onupgradeneeded = () => req.result.createObjectStore('pages');
    req.onerror = () => reject(req.error);
    req.onsuccess = () => resolve(req.result);
  }));
}
async function cache(scope: string, page: number, write?: OcrPage | null) {
  const db = await open();
  return new Promise<OcrPage | undefined>((resolve, reject) => {
    const tx = db.transaction('pages', write === undefined ? 'readonly' : 'readwrite');
    const pages = tx.objectStore('pages');
    const key = [scope, page];
    const request = write === undefined ? pages.get(key) : write ? pages.put(write, key) : pages.delete(key);
    tx.oncomplete = () => resolve(request.result as OcrPage | undefined);
    tx.onabort = () => reject(tx.error);
  });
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
  bookKey: string,
  total: number,
  current: number,
  edits: Map<number, unknown>,
  shown: boolean,
) {
  const scope = libraryStorageKey('pdf-ocr:' + bookKey);
  const [stored, setStored] = useReadingDraft('pdf-batch', bookKey);
  const pending = loadJob(stored, total);
  const [progress, setProgress] = useState('');
  const [status, setStatus] = useState('');
  const [area, setArea] = useState<PdfRegionAnchor>();
  const [name, setName] = useState('local');
  const providers = useQuery({
    queryKey: ['pdf-ocr-engines'],
    queryFn: () => requestJson<{ engines: Engine[] }>('/api/pdf/engines'),
    enabled: shown,
    staleTime: 0,
  });
  const engines = [local, ...(providers.data?.engines ?? [])];
  const [machine, setMachine] = useState<Record<number, OcrPage>>({});
  const active = useRef(0);
  const pausing = useRef(false);
  const locked = useRef(false);
  const latest = useRef(edits);
  latest.current = edits;
  useEffect(
    () => () => {
      active.current++;
    },
    [],
  );
  const read = useCallback(
    async (page: number) => machine[page] ?? (await cache(scope, page).catch(() => undefined)),
    [machine, scope],
  );
  useEffect(() => {
    let live = true;
    if (current > 0)
      for (const page of [current - 1, current, current + 1]) {
        if (page <= 0 || page > total) continue;
        void cache(scope, page)
          .then((data) => {
            if (live && data) setMachine((prev) => (prev[page] ? prev : { ...prev, [page]: data }));
          })
          .catch(() => {});
      }
    return () => {
      live = false;
    };
  }, [scope, current, total]);
  const clear = async (page: number) => {
    try {
      await cache(scope, page, null);
    } catch {
      setStatus('未能清除浏览器识别缓存。');
      return;
    }
    setMachine((prev) => {
      const next = { ...prev };
      delete next[page];
      return next;
    });
    setStatus('已清除本页识别结果。');
  };
  const run = async (job: Job) => {
    if (locked.current || !job.pages.length) return;
    const engine = engines.find((e) => e.name === job.engine);
    if (!engine) {
      setStatus('上次的识别服务不可用，请检查服务设置。');
      return;
    }
    const pages = job.pages.filter((page) => !latest.current.has(page));
    if (!pages.length) {
      setStored('');
      setStatus('已跳过人工校正页。');
      return;
    }
    const description = job.area
      ? '第 ' + pages[0] + ' 页框选区域'
      : '第 ' + formatPages(pages) + ' 页的整页图像';
    if (
      engine.name !== 'local' &&
      !window.confirm('将向 ' + engine.label + ' 发送' + description + '，可能产生费用。继续吗？')
    )
      return;
    locked.current = true;
    pausing.current = false;
    const id = ++active.current;
    let done = 0,
      blank = 0,
      skipped = job.pages.length - pages.length;
    const checkpoint = (next: number[]) =>
      setStored(next.length ? JSON.stringify({ ...job, pages: next }) : '');
    checkpoint(pages);
    setStatus('');
    try {
      for (let i = 0; i < pages.length; i++) {
        const page = pages[i];
        setProgress('第 ' + page + ' 页 · ' + (i + 1) + ' / ' + pages.length);
        const previous = await read(page);
        if (active.current !== id) return;
        if (pausing.current) break;
        if (latest.current.has(page) || (job.pages.length > 1 && previous && !previous.partial)) skipped++;
        else {
          const a = job.area;
          const result = await requestJson<OcrPage>(
            '/api/pdf/' + encodeURIComponent(bookKey) + '/ocr/' + page,
            {
              method: 'POST',
              body: JSON.stringify({
                engine: engine.name,
                scope: engine.scope,
                area: a ? [a.left, a.top, a.right, a.bottom] : undefined,
              }),
            },
          );
          if (active.current !== id) return;
          if (!result.lines.length) blank++;
          else {
            const value = a ? mergeArea(previous, a, result) : result;
            setMachine((prev) => ({ ...prev, [page]: value }));
            try {
              await cache(scope, page, value);
            } catch {
              setStatus('本页暂存于本次阅读中，浏览器无法持久保存。请先保存人工校正。');
              return;
            }
            if (active.current !== id) return;
            done++;
          }
        }
        checkpoint(pages.slice(i + 1));
        if (pausing.current && i + 1 < pages.length) break;
      }
      setArea(undefined);
      setStatus(
        pausing.current
          ? '已暂停，已完成的页面仍可查看。'
          : '已识别 ' + done + ' 页，跳过 ' + skipped + ' 页，未识别出文字 ' + blank + ' 页。',
      );
    } catch (error) {
      if (id === active.current) {
        setStatus(error instanceof Error ? error.message : '识别未完成。');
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
    run: (pages: number[]) =>
      run({ pages, engine: name, area: area?.pageNumber === current ? area : undefined }),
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
