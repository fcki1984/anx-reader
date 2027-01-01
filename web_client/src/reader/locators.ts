import { downloadTextFallback, requestOnlineExport } from '../onlineExport';

/**
 * 1:1 TypeScript ports of Flutter's `PdfLocator` (`lib/page/book_player/pdf/pdf_locator.dart`)
 * and `ComicProgress` (`lib/service/comic/comic_progress.dart`) so Web, Android, and Windows
 * share identical progress positions and annotation anchors over Anx Cloud sync.
 */

export interface PdfSelectionAnchor {
  startPage: number;
  startOffset: number;
  endPage: number;
  endOffset: number;
}

export interface PdfRegionAnchor {
  pageNumber: number;
  left: number;
  top: number;
  right: number;
  bottom: number;
}

export interface ComicProgress {
  page: number;
  total: number;
  fraction: number;
  percentage: number;
}

const LEGACY_PAGE_CFI_RE = /^epubcfi\(\/6\/(\d+)(?:!.*)?\)$/;
// Native standalone notes have a stable ID in place of a passage anchor.
export const isIndependentNote = (cfi: string) => /^ai-note:\d+$/.test(cfi);

export const PDF_DEST_PREFIX = 'pdf-dest:';
export const PDF_SEL_PREFIX = 'pdf-sel:v1:';
export const PDF_RECT_PREFIX = 'pdf-rect:v1:';

// Native v1 uses named parameters. Keep accepting a different order, but
// never truncate a malformed number or let a duplicate replace a page.
function parseParams(raw: string, keys: string[]) {
  const params: Record<string, string> = {};
  for (const pair of raw.split('&')) {
    const [key, value, extra] = pair.split('=');
    if (!keys.includes(key) || !value || extra != null || key in params) return null;
    params[key] = value;
  }
  return params;
}

function integer(raw?: string) {
  return raw && /^\d+$/.test(raw) ? Number(raw) : NaN;
}

function clamp(v: number, min: number, max: number): number {
  return Math.max(min, Math.min(max, v));
}

export function encodePdfPageCfi(pageNumber: number): string {
  const safe = Math.max(1, Math.floor(pageNumber));
  return `epubcfi(/6/${safe * 2})`;
}

export function decodePdfPageCfi(raw: string, maxPage?: number): number | null {
  const trimmed = raw.trim();
  if (!trimmed) return null;
  const match = LEGACY_PAGE_CFI_RE.exec(trimmed);
  if (!match) return null;
  const step = Number.parseInt(match[1], 10);
  if (!Number.isSafeInteger(step) || step < 2 || step % 2 !== 0) return null;
  const page = step / 2;
  if (maxPage && maxPage > 0) return clamp(page, 1, maxPage);
  return page;
}

export function encodePdfSelectionAnchor(anchor: {
  startPage: number;
  startOffset: number;
  endPage?: number;
  endOffset: number;
}): string {
  let sp = Math.max(1, Math.floor(anchor.startPage));
  let ep = Math.max(1, Math.floor(anchor.endPage ?? sp));
  let so = Math.max(0, Math.floor(anchor.startOffset));
  let eo = Math.max(0, Math.floor(anchor.endOffset));
  if (ep < sp || (ep === sp && eo < so)) {
    [sp, ep] = [ep, sp];
    [so, eo] = [eo, so];
  }
  if (sp === ep) {
    return `${PDF_SEL_PREFIX}p=${sp}&s=${so}&e=${eo}`;
  }
  return `${PDF_SEL_PREFIX}p=${sp}&s=${so}&ep=${ep}&e=${eo}`;
}

export function decodePdfSelectionAnchor(
  raw: string,
  maxPage?: number,
): PdfSelectionAnchor | null {
  const trimmed = raw.trim();
  if (!trimmed.startsWith(PDF_SEL_PREFIX)) return null;
  const params = parseParams(trimmed.slice(PDF_SEL_PREFIX.length), ['p', 's', 'ep', 'e']);
  if (!params) return null;
  const startPage = integer(params.p), startOffset = integer(params.s);
  const endPage = integer(params.ep ?? params.p), endOffset = integer(params.e);
  if (![startPage, startOffset, endPage, endOffset].every(Number.isSafeInteger) ||
      startPage < 1 || endPage < startPage) return null;
  if (startPage === endPage && endOffset <= startOffset) return null;
  if (maxPage && maxPage > 0 && (startPage > maxPage || endPage > maxPage)) {
    return null;
  }
  return { startPage, startOffset, endPage, endOffset };
}

export function encodePdfRegionAnchor(anchor: PdfRegionAnchor): string {
  const safePage = Math.max(1, Math.floor(anchor.pageNumber));
  let l = clamp(anchor.left, 0, 1);
  let r = clamp(anchor.right, 0, 1);
  let t = clamp(anchor.top, 0, 1);
  let b = clamp(anchor.bottom, 0, 1);
  if (r < l) [l, r] = [r, l];
  if (b < t) [t, b] = [b, t];
  return `${PDF_RECT_PREFIX}p=${safePage}&r=${l.toFixed(4)},${t.toFixed(4)},${r.toFixed(4)},${b.toFixed(4)}`;
}

export function decodePdfRegionAnchor(
  raw: string,
  maxPage?: number,
): PdfRegionAnchor | null {
  const trimmed = raw.trim();
  if (!trimmed.startsWith(PDF_RECT_PREFIX)) return null;
  const params = parseParams(trimmed.slice(PDF_RECT_PREFIX.length), ['p', 'r']);
  if (!params) return null;
  const pageNumber = integer(params.p);
  const parts = (params.r ?? '').split(',');
  if (!Number.isSafeInteger(pageNumber) || pageNumber < 1 || parts.length !== 4 ||
      parts.some((v) => !/^(?:\d+(?:\.\d+)?|\.\d+)$/.test(v))) return null;
  if (maxPage && maxPage > 0 && pageNumber > maxPage) return null;
  const [l, t, r, b] = parts.map(Number);
  if (![l, t, r, b].every(Number.isFinite)) return null;
  if (r <= l || b <= t || l < 0 || t < 0 || r > 1 || b > 1) return null;
  return { pageNumber, left: l, top: t, right: r, bottom: b };
}

// Native destinations can carry a vertical fraction or OCR line offsets.
// The web reader can resume these at the physical page. A TOC placeholder
// with an id but no actual destination must not be interpreted as page 1.
export function legacyPdfPage(raw: string): number | null {
  const match = /^(?:pdf-page:([1-9]\d*)|pdf-dest:p=([1-9]\d*)(?:&y=(?:0(?:\.\d+)?|1(?:\.0+)?)|&ocr=(\d+),(\d+)&partial=[01])?)$/.exec(raw);
  if (!match) return null;
  const page = Number(match[1] ?? match[2]);
  if (!Number.isSafeInteger(page * 2)) return null;
  if (match[3] != null) {
    const start = Number(match[3]), end = Number(match[4]);
    if (!Number.isSafeInteger(start) || !Number.isSafeInteger(end) || start >= end) return null;
  }
  return page;
}

export function pdfReadingLocator(raw: string): string {
  const page = legacyPdfPage(raw);
  return page ? encodePdfPageCfi(page) : raw;
}

export function extractPdfPageNumber(raw: string, maxPage?: number): number | null {
  const trimmed = raw.trim();
  if (!trimmed) return null;
  const sel = decodePdfSelectionAnchor(trimmed, maxPage);
  if (sel) return sel.startPage;
  const rect = decodePdfRegionAnchor(trimmed, maxPage);
  if (rect) return rect.pageNumber;
  const page = legacyPdfPage(trimmed);
  if (page) return maxPage && maxPage > 0 ? clamp(page, 1, maxPage) : page;
  return decodePdfPageCfi(trimmed, maxPage);
}

// Recovery of old progress may clamp a page. An original passage must
// have both endpoints in this document and may never silently move to EOF.
export function pdfSourcePage(raw: string, pageCount: number): number | null {
  if (!Number.isSafeInteger(pageCount) || pageCount < 1) return null;
  const page = extractPdfPageNumber(raw);
  return page && page <= pageCount && page === extractPdfPageNumber(raw, pageCount) ? page : null;
}

export function isPdfRegionAnchor(raw: string): boolean {
  return raw.trim().startsWith(PDF_RECT_PREFIX);
}

export function encodeComicProgress(
  page: number,
  total: number,
  fraction = 0,
): string {
  const safeTotal = Math.max(0, Math.floor(total));
  const safePage = safeTotal > 0 ? clamp(Math.floor(page), 1, safeTotal) : Math.max(1, Math.floor(page));
  const safeFrac = Math.round(clamp(fraction, 0, 1) * 1_000_000);
  return `cbz:1:${safePage}:${safeTotal}:${safeFrac}`;
}

export function parseComicProgress(raw: string): ComicProgress {
  const parts = raw.trim().split(':');
  if (parts.length !== 5 || parts[0] !== 'cbz' || parts[1] !== '1') {
    return { page: 1, total: 0, fraction: 0, percentage: 0 };
  }
  const page = Number.parseInt(parts[2], 10);
  const total = Number.parseInt(parts[3], 10);
  const rawFrac = Number.parseInt(parts[4], 10);
  if (
    !Number.isFinite(page) ||
    !Number.isFinite(total) ||
    !Number.isFinite(rawFrac) ||
    page < 1 ||
    total < page ||
    rawFrac < 0 ||
    rawFrac > 1_000_000
  ) {
    return { page: 1, total: 0, fraction: 0, percentage: 0 };
  }
  const fraction = rawFrac / 1_000_000;
  return {
    page,
    total,
    fraction,
    percentage: total < 1 ? 0 : clamp(page / total, 0, 1),
  };
}

export function formatLocalDateIso(date: Date = new Date()): string {
  const y = date.getFullYear();
  const m = String(date.getMonth() + 1).padStart(2, '0');
  const d = String(date.getDate()).padStart(2, '0');
  return `${y}-${m}-${d}`;
}

export function triggerDownload(filename: string, content: string, mimeType: string) {
  void requestOnlineExport(
    { kind: 'text', fileName: filename, content, mimeType },
    () => downloadTextFallback(filename, content, mimeType),
  );
}
