import { type RefObject, useEffect, useState } from 'react';
import type { PDFDocumentProxy } from 'pdfjs-dist';
import type { PdfRegionAnchor } from './locators';
import { readPdfText } from './pdfData';
import { pdfText } from './pdfText';
import { ocrText, pdfPageLayers, wholeOcr } from './pdfSearch';
import { PdfReviewDialog } from './PdfReviewDialog';
import { reviewBatch, reviewSnapshot } from './pdfReview';
import { useQuery } from '@tanstack/react-query';
import { api, requestJson } from '../api/client';
import type { ReadingDataItem } from '../api/types';
import { useReadingDraft } from '../api/useReadingDraft';
import type { OcrManifest } from './pdfOcrCache';
import type { OcrBatch } from './pdfOcrBatch';
import { PdfOcrControls } from './PdfOcrControls';

type Box = [number, number, number, number];
type OcrLine = { text: string; box: Box; charBoxes?: Box[] };
export type OcrPage = { lines: OcrLine[]; partial?: boolean };
export type Correction = ReadingDataItem<OcrPage> & { versions?: (OcrPage | null)[] };
type Corrections = { id: string; items: Correction[]; recognition?: OcrManifest };
export { ocrText };

export function usePdfCorrections(bookKey: string, sha?: string | null) {
  return useQuery({
    queryKey: ['pdf-corrections', bookKey, sha],
    queryFn: ({ signal }) =>
      requestJson<Corrections>(
        '/api/pdf/' + encodeURIComponent(bookKey) + '/corrections?sha=' + encodeURIComponent(sha ?? ''),
        { signal },
      ),
    retry: false,
    refetchOnMount: 'always',
    gcTime: 0,
  });
}

export function correctPage(text: string, source?: OcrPage): OcrPage {
  const values = text.replace(/\r\n?/g, '\n').split('\n');
  const sameCount = source?.lines.length === values.length;
  const lines = values.map((value, index): OcrLine => {
    const original = sameCount ? source?.lines[index] : undefined;
    if (original?.text === value) return original;
    // Never associate edited characters with stale glyph boxes. An empty
    // rectangle is the native representation of text without geometry.
    return { text: value, box: original?.box ?? [0, 0, 0, 0] };
  });
  return source?.partial ? { lines, partial: true } : { lines };
}

function readDraft(raw: string): { text: string; revision?: string } | null {
  if (!raw) return null;
  try {
    const value = JSON.parse(raw);
    if (typeof value?.text === 'string') return value;
  } catch {
    // An older draft may contain plain text and no revision.
  }
  return { text: raw, revision: 'unknown' };
}

interface Props {
  reviewOnOpen?: number;
  onReviewClosed?: () => void;
  doc: PDFDocumentProxy;
  edits: Map<number, Correction>;
  visiblePages: number[];
  readingViewport: RefObject<HTMLDivElement | null>;
  askAi: (text: string, area: PdfRegionAnchor) => void;
  bookKey: string;
  page: number;
  total: number;
  id: string;
  saved?: Correction;
  machine?: OcrPage;
  original: string;
  refresh: () => Promise<unknown>;
  batch: OcrBatch;
  sha?: string | null;
  allowCopy: boolean;
  jump: (page: number) => void;
}

export function PdfOcr(props: Props) {
  const { page, visiblePages, doc, edits, batch, original } = props;
  const [reviewPage, setReviewPage] = useState(props.reviewOnOpen);
  const [recognizePage, setRecognizePage] = useState<number>();
  const [picked, setPicked] = useState<number>();
  const target = picked && visiblePages.includes(picked) ? picked : page;
  const [alternate, setAlternate] = useState<{ page: number; text: string }>();
  const [busy, setBusy] = useState(false);
  // The reader deliberately ignores jumps while the review dialog is open.
  // A request for OCR options selects its page only after the dialog closes.
  useEffect(() => {
    if (!recognizePage || reviewPage) return;
    if (!visiblePages.includes(recognizePage)) props.jump(recognizePage);
    setPicked(recognizePage);
    setRecognizePage(undefined);
  }, [recognizePage, reviewPage, visiblePages, props.jump]);
  useEffect(() => {
    if (target === page) return;
    let active = true;
    void readPdfText(doc, target)
      .then((content) => {
        if (active) setAlternate({ page: target, text: pdfText(content) });
      })
      .catch(() => {
        if (active) setAlternate(undefined);
      });
    return () => {
      active = false;
    };
  }, [doc, page, target]);
  return (
    <div className="space-y-3 text-sm">
      {visiblePages.length > 1 && (
        <div role="group" aria-label="选择原页" className="flex items-center gap-2">
          {visiblePages.map((p) => (
            <button
              className="flex-1 rounded-xl border min-h-11 aria-pressed:bg-[var(--anx-primary-container)] aria-pressed:text-[var(--anx-on-primary-container)]"
              key={p}
              aria-pressed={p === target}
              disabled={busy || !!batch.progress}
              onClick={() => setPicked(p)}
            >
              第 {p} 页
            </button>
          ))}
        </div>
      )}
      <OcrPagePanel
        key={target}
        {...props}
        busy={busy}
        setBusy={setBusy}
        page={target}
        onReview={() => setReviewPage(target)}
        saved={edits.get(target) ?? (target === page ? props.saved : undefined)}
        machine={batch.machine[target] ?? (target === page ? props.machine : undefined)}
        original={target === page ? original : alternate?.page === target ? alternate.text : ''}
      />
      {reviewPage && props.sha && (
        <PdfReviewDialog
          context={{ ...props, sha: props.sha }}
          readingViewport={props.readingViewport}
          readingPage={page}
          initial={reviewPage}
          focusInitial={!!props.reviewOnOpen}
          total={props.total}
          allowCopy={props.allowCopy}
          refresh={props.refresh}
          onClose={(target) => {
            setReviewPage(undefined);
            setRecognizePage(target);
            props.onReviewClosed?.();
            void props.refresh();
          }}
        />
      )}
    </div>
  );
}

function OcrPagePanel(props: Props & { onReview: () => void; busy: boolean; setBusy: (busy: boolean) => void }) {
  const {
    bookKey,
    page,
    total,
    id,
    saved,
    machine,
    original,
    refresh,
    batch,
    sha,
    allowCopy,
    jump,
    askAi,
    busy,
    setBusy,
  } = props;
  const key = id + '/' + page;
  const [draft, setDraft, clear] = useReadingDraft('pdf-ocr', bookKey, sha ?? '', key);
  const old = readDraft(draft);
  const changed = !!old && old.revision !== saved?.revision;
  const [message, setMessage] = useState('');
  const entry = batch.pages?.find((row) => row.page === page);
  const source = saved?.data ?? machine;
  const partial = source?.partial || (!saved && entry?.partial);
  const pending = entry && !entry.partial && !entry.empty && !machine && !wholeOcr(saved?.data);
  const active = pdfPageLayers(original, saved?.data, entry?.partial || entry?.empty ? undefined : machine);
  const text = old?.text ?? (partial ? ocrText(source) : pending ? '' : active.text);
  const copyLabel = old ? '草稿' : partial ? '局部文字' : '本页文字';
  const label = pending ? '正在读取识别文字…' : active.full
    ? active.full === saved?.data ? '已校正' : '识别结果'
    : active.native ? 'PDF 自带文字' : '扫描页';
  const legacy = !!old || !!saved?.hasConflict;
  const context = { ...props, sha: sha ?? '' };
  const permission = (event: { preventDefault: () => void }) => {
    if (!allowCopy) event.preventDefault();
  };
  const write = async (remove = false) => {
    if (busy || changed || !sha) return;
    if (
      saved?.hasConflict &&
      !window.confirm(remove ? '确认舍弃本页所有校正版本并删除？' : '确认以编辑框中的内容合并本页所有版本？')
    )
      return;
    if (
      remove &&
      !saved?.hasConflict &&
      !window.confirm('撤销本页人工校正？保留原 PDF 和机器结果，之后可以重新识别。')
    )
      return;
    setBusy(true);
    setMessage('');
    try {
      if (saved?.hasConflict) {
        const chosen = saved.versions?.find((v) => v && ocrText(v) === text) ?? source;
        await requestJson('/api/pdf/' + encodeURIComponent(bookKey) + '/resolve/' + page, {
          method: 'POST',
          body: JSON.stringify({ sha, revision: saved.revision, delete: remove, data: correctPage(text, chosen) }),
        });
      } else if (remove) {
        const row = (await reviewSnapshot(context)).get(page);
        if (row?.dirty || row?.status === 'pending' || row?.status === 'checking')
          throw Error('请先处理本页校对草稿和待处理建议。');
        const result = await reviewBatch(context, 'undo', [
          { page, revision: row?.revision ?? '', source: 'edit:' + saved?.revision },
        ]);
        if (!result.pages.includes(page)) throw Error('本页校正已更新，请核对后重试。');
      } else {
        // Only a draft created by the old reader reaches this path.
        await api.upsertReadingData('corrections', key, correctPage(text, source), saved?.revision);
      }
      clear();
      await refresh();
      setMessage(remove ? '已撤销本页校正。' : '校正已保存。');
    } catch (error) {
      setMessage(error instanceof Error ? error.message : '操作未完成，请联网后重试。');
      await refresh();
    } finally {
      setBusy(false);
    }
  };
  return (
    <div className="space-y-3" onCopy={permission} onCut={permission}>
      <div className="flex items-center gap-2 flex-wrap justify-between">
        <strong>
          第 {page} 页 ·{' '}
          {label}
          {partial ? '（另有历史局部）' : ''}
        </strong>
        {!legacy && !saved?.data.partial && (
          <button
            className="rounded-xl px-3 min-h-11 bg-[var(--anx-primary)] text-[var(--anx-on-primary)]"
            disabled={!sha || busy || !!batch.progress}
            onClick={props.onReview}
          >
            对照校正
          </button>
        )}
      </div>
      {partial && (
        <p>
          历史局部只在这里保留，不进入整页正文。{saved ? '请先留存需要的文字，撤销局部校正后可重识整页。' : ''}
        </p>
      )}
      {(partial || old) && !pending && active.text.trim() && (
        <details>
          <summary className="cursor-pointer">查看当前正文</summary>
          <pre className="whitespace-pre-wrap max-h-40 overflow-auto">{active.text}</pre>
        </details>
      )}
      {machine && !machine.partial && !wholeOcr(machine) && <p>本页未识别出文字，可单独重试。</p>}
      {saved?.hasConflict && (
        <section className="space-y-2">
          <p role="alert">本页有多个版本，选择一个版本后可继续编辑。</p>
          {saved.versions?.map((version, i) => (
            <div key={i} className="border rounded p-2">
              <pre className="whitespace-pre-wrap break-words max-h-36 overflow-auto">
                {version ? ocrText(version) : '已删除'}
              </pre>
              {version && (
                <button
                  className="underline min-h-10"
                  onClick={() => setDraft(JSON.stringify({ text: ocrText(version), revision: saved.revision }))}
                >
                  选用版本 {i + 1}
                </button>
              )}
            </div>
          ))}
        </section>
      )}
      {legacy ? (
        <>
          <textarea
            aria-label="PDF 校正文字"
            className="block rounded-xl border p-3 w-full leading-relaxed"
            rows={6}
            value={text}
            disabled={busy}
            onChange={(e) =>
              setDraft(JSON.stringify({ text: e.target.value, revision: old ? old.revision : saved?.revision }))
            }
          />
          {changed && (
            <>
              <p role="alert">本页已有其他修改，请核对后再保存。</p>
              <pre className="whitespace-pre-wrap">当前版本 · {ocrText(saved?.data) || '已删除'}</pre>
              <button
                className="underline min-h-10"
                onClick={() => setDraft(JSON.stringify({ text, revision: saved?.revision }))}
              >
                已核对，继续编辑草稿
              </button>
            </>
          )}
          <div className="flex gap-3 flex-wrap">
            {draft && (
              <button
                disabled={busy}
                className="underline min-h-10"
                onClick={() => {
                  if (window.confirm('放弃本页旧草稿？')) clear();
                }}
              >
                放弃本页草稿
              </button>
            )}
            <button
              className="rounded-xl border px-3 min-h-10"
              disabled={busy || changed || !text.trim()}
              onClick={() => void write()}
            >
              {saved?.hasConflict ? '合并校正' : '保存旧草稿'}
            </button>
          </div>
        </>
      ) : text.trim() ? (
        <textarea
          readOnly
          aria-label={'PDF ' + copyLabel}
          className="w-full rounded-xl p-3 bg-[var(--anx-surface-container)] leading-relaxed"
          value={text}
          rows={4}
        />
      ) : null}
      <div className="flex flex-wrap gap-3">
        {allowCopy && text.trim() && (
          <button
            className="underline min-h-10"
            onClick={async () => {
              try {
                await navigator.clipboard.writeText(text);
                setMessage('已复制' + copyLabel + '。');
              } catch {
                setMessage('复制失败，请选择文字后复制。');
              }
            }}
          >
            复制{copyLabel}
          </button>
        )}
        {!allowCopy && <p>此 PDF 不允许复制文字。</p>}
        {saved && (
          <button
            className="underline min-h-10"
            disabled={busy || changed || (!!draft && !saved.hasConflict)}
            onClick={() => void write(true)}
          >
            {saved.hasConflict ? '删除冲突校正' : '撤销本页校正'}
          </button>
        )}
      </div>
      {message && <p role="status">{message}</p>}
      <PdfOcrControls
        {...{ batch, page, total, bookKey, sha, allowCopy, busy, setBusy, jump, askAi }}
        saved={!!saved}
        machine={!!machine}
      />
    </div>
  );
}
