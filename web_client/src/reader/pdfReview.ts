import type { PDFDocumentProxy } from 'pdfjs-dist';
import { requestJson, libraryStorageKey } from '../api/client';
import { cloudState } from '../api/cloudState';
import type { Correction, OcrPage } from './PdfOcr';
import type { OcrBatch } from './pdfOcrBatch';
import { readPdfText, waitForPdf } from './pdfData';
import { ocrText, wholeOcr } from './pdfSearch';

type Box = OcrPage['lines'][number]['box'];
export type Choice = 'accept' | 'reject' | 'manual';
export type Suggestion = { line: number; before: string; after: string; choice?: Choice; manual?: string };
export type ProofInput = { source: string; base?: string; boxes?: Box[] };
export type ReviewRow = {
  page: number;
  source: string;
  revision: string;
  status: 'draft' | 'checked' | 'pending' | 'reviewed' | 'failed' | 'checking';
  dirty: boolean;
  confirmation?: 'correct' | 'empty';
  base?: string;
  boxes?: Box[];
  text?: string;
  changes?: Suggestion[];
};
export type PageRef = Pick<ReviewRow, 'page' | 'revision' | 'source'>;
export type ConfirmationAction = 'confirm' | 'confirmEmpty' | 'confirmChecked' | 'unconfirm';
export type ProofContext = {
  bookKey: string;
  sha: string;
  doc: PDFDocumentProxy;
  edits: Map<number, Correction>;
  batch: OcrBatch;
  id: string;
};
export function legacyDraft(context: ProofContext, page: number) {
  const { bookKey, sha, id } = context;
  return !!cloudState.getItem(
    libraryStorageKey('draft.' + JSON.stringify(['pdf-ocr', bookKey, sha, id + '/' + page])),
  );
}
export const reviewUrl = ({ bookKey, sha }: Pick<ProofContext, 'bookKey' | 'sha'>, page?: number) =>
  '/api/pdf/' +
  encodeURIComponent(bookKey) +
  '/review' +
  (page ? '/' + page : '') +
  '?sha=' +
  encodeURIComponent(sha);

export async function reviewSnapshot(context: Pick<ProofContext, 'bookKey' | 'sha'>) {
  const { items } = await requestJson<{ items: ReviewRow[] }>(reviewUrl(context));
  return new Map(items.map((item) => [item.page, item]));
}

// Anchor horizontally written PDF.js lines only when all runs have compatible
// baselines. Mixed directions, rotated pages and two separated columns retain
// their text and the full page image without guessing a highlight rectangle.
export async function nativePage(doc: PDFDocumentProxy, page: number): Promise<OcrPage> {
  const pdfPage = await waitForPdf(doc, doc.getPage(page));
  const content = await readPdfText(doc, page);
  const view = pdfPage.getViewport({ scale: 1 });
  const lines: OcrPage['lines'] = [];
  let text = '',
    rect: Box | null = null,
    reliable = true;
  function flush() {
    lines.push({ text, box: reliable && rect ? rect : [0, 0, 0, 0] });
    text = '';
    rect = null;
    reliable = true;
  }
  for (const item of content.items) {
    if (!('str' in item)) continue;
    text += item.str;
    if (item.str.trim()) {
      const [a, b, c, d, x, y] = item.transform;
      const h = Math.abs(item.height);
      if (
        view.rotation ||
        item.dir !== 'ltr' ||
        !h ||
        !item.width ||
        a <= 0 ||
        d <= 0 ||
        Math.abs(b) + Math.abs(c) > 0.01
      )
        reliable = false;
      else {
        const [l, t] = view.convertToViewportPoint(x, y + h * 0.85);
        const [r, bt] = view.convertToViewportPoint(x + item.width, y - h * 0.15);
        const part: Box = [
          Math.max(0, l / view.width),
          Math.max(0, t / view.height),
          Math.min(1, r / view.width),
          Math.min(1, bt / view.height),
        ];
        if (!part.every(Number.isFinite) || part[0] >= part[2] || part[1] >= part[3]) reliable = false;
        if (!rect) rect = part;
        else {
          if (part[0] - rect[2] > 0.07 || part[1] >= rect[3] || part[3] <= rect[1]) reliable = false;
          rect = [
            Math.min(rect[0], part[0]),
            Math.min(rect[1], part[1]),
            Math.max(rect[2], part[2]),
            Math.max(rect[3], part[3]),
          ];
        }
      }
    }
    if (item.hasEOL) flush();
  }
  if (text || !lines.length) flush();
  return { lines };
}

export function sourceName(source: string) {
  if (source.startsWith('edit:')) return '已保存校正';
  if (source.startsWith('ocr:')) return '整页识别';
  return 'PDF 自带文字';
}

// Compare the AI verdict with this edition's current page manifest, without
// downloading the text of every page or including human corrections.
export function eligibleChecks(context: ProofContext, rows: ReviewRow[]) {
  const pages = new Map(context.batch.pages?.map((row) => [row.page, row]));
  return rows.filter((row) => {
    if (
      row.status !== 'checked' ||
      row.confirmation ||
      row.dirty ||
      row.changes?.length ||
      context.edits.has(row.page) ||
      legacyDraft(context, row.page)
    )
      return false;
    const item = pages.get(row.page);
    const source = item && !item.partial && !item.empty ? 'ocr:' + item.revision : 'native';
    return row.source === source;
  });
}

export async function proofInput(context: ProofContext, page: number) {
  const saved = context.edits.get(page);
  if (saved?.hasConflict || saved?.data.partial || legacyDraft(context, page)) return;
  if (saved) return { source: 'edit:' + saved.revision, base: ocrText(saved.data), geometry: saved.data };
  const item = context.batch.pages?.find((r) => r.page === page);
  if (item && !item.partial && !item.empty) {
    const machine = wholeOcr(await context.batch.read(page));
    if (machine) return { source: 'ocr:' + item.revision, base: ocrText(machine), geometry: machine };
  }
  const geometry = await nativePage(context.doc, page);
  return {
    source: 'native',
    base: ocrText(geometry),
    boxes: geometry.lines.map((line) => line.box),
    geometry,
  };
}

export function patchLine(row: ReviewRow, index: number, value: string, choice?: Choice): ReviewRow {
  const lines = (row.text ?? row.base ?? '').split('\n');
  if (index < 0 || index >= lines.length) return row;
  lines[index] = value;
  const text = lines.join('\n');
  const changes = row.changes?.map((change) =>
    change.line === index
      ? {
          ...change,
          choice: choice ?? ('manual' as const),
          manual: !choice || choice === 'manual' ? value : change.manual,
        }
      : change,
  );
  return { ...row, changes, text, dirty: text !== row.base };
}

export async function pushDraft(context: ProofContext, row: ReviewRow) {
  return requestJson<ReviewRow>(reviewUrl(context, row.page), {
    method: 'PUT',
    body: JSON.stringify({
      revision: row.revision,
      source: row.source,
      base: row.source === 'native' ? row.base : undefined,
      text: row.text,
      boxes: row.boxes,
      manual: Object.fromEntries(
        (row.changes ?? []).filter((c) => c.manual != null).map((c) => [c.line, c.manual]),
      ),
      choices: Object.fromEntries((row.changes ?? []).filter((c) => c.choice).map((c) => [c.line, c.choice])),
    }),
  });
}

export async function discardReview(context: Pick<ProofContext, 'bookKey' | 'sha'>, row: ReviewRow) {
  await requestJson(reviewUrl(context, row.page), {
    method: 'DELETE',
    body: JSON.stringify({ revision: row.revision, confirm: true }),
  });
}

export async function reviewBatch(
  context: Pick<ProofContext, 'bookKey' | 'sha'>,
  action: 'save' | 'accept' | 'undo' | ConfirmationAction,
  refs: PageRef[],
  active: () => boolean = () => true,
) {
  const pages: number[] = [],
    conflicts: number[] = [];
  for (let i = 0; i < refs.length; i += 64) {
    if (!active()) throw Error('操作已暂停，请重新读取云端结果。');
    const data = await requestJson<{ pages: number[]; conflicts: number[] }>(reviewUrl(context), {
      method: 'POST',
      body: JSON.stringify({
        action,
        pages: refs.slice(i, i + 64).map(({ page, revision, source }) => ({ page, revision, source })),
      }),
    });
    pages.push(...data.pages);
    conflicts.push(...data.conflicts);
  }
  return { pages, conflicts };
}
