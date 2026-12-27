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

function parseParams(raw: string): Record<string, string> {
  const out: Record<string, string> = {};
  for (const part of raw.split('&')) {
    if (!part) continue;
    const eq = part.indexOf('=');
    if (eq <= 0) continue;
    out[part.slice(0, eq)] = part.slice(eq + 1);
  }
  return out;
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
  if (!Number.isFinite(step) || step < 2 || step % 2 !== 0) return null;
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
  const params = parseParams(trimmed.slice(PDF_SEL_PREFIX.length));
  const startPage = Number.parseInt(params.p ?? '', 10);
  const startOffset = Number.parseInt(params.s ?? '', 10);
  const endOffset = Number.parseInt(params.e ?? '', 10);
  if (
    !Number.isFinite(startPage) ||
    !Number.isFinite(startOffset) ||
    !Number.isFinite(endOffset) ||
    startPage < 1 ||
    startOffset < 0 ||
    endOffset < 0
  ) {
    return null;
  }
  const endPage = params.ep != null ? Number.parseInt(params.ep, 10) : startPage;
  if (!Number.isFinite(endPage) || endPage < startPage) return null;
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
  const params = parseParams(trimmed.slice(PDF_RECT_PREFIX.length));
  const pageNumber = Number.parseInt(params.p ?? '', 10);
  const parts = (params.r ?? '').split(',');
  if (!Number.isFinite(pageNumber) || pageNumber < 1 || parts.length !== 4) {
    return null;
  }
  if (maxPage && maxPage > 0 && pageNumber > maxPage) return null;
  const [l, t, r, b] = parts.map((v) => Number.parseFloat(v));
  if (![l, t, r, b].every(Number.isFinite)) return null;
  if (r <= l || b <= t || l < 0 || t < 0 || r > 1 || b > 1) return null;
  return { pageNumber, left: l, top: t, right: r, bottom: b };
}

export function extractPdfPageNumber(raw: string, maxPage?: number): number | null {
  const trimmed = raw.trim();
  if (!trimmed) return null;
  const sel = decodePdfSelectionAnchor(trimmed, maxPage);
  if (sel) return sel.startPage;
  const rect = decodePdfRegionAnchor(trimmed, maxPage);
  if (rect) return rect.pageNumber;
  if (trimmed.startsWith(PDF_DEST_PREFIX)) {
    const params = parseParams(trimmed.slice(PDF_DEST_PREFIX.length));
    const p = Number.parseInt(params.p ?? '', 10);
    if (Number.isFinite(p) && p >= 1) {
      return maxPage && maxPage > 0 ? clamp(p, 1, maxPage) : p;
    }
  }
  const cfi = decodePdfPageCfi(trimmed, maxPage);
  if (cfi != null) return cfi;
  // Also tolerate plain `pdf-page:N` legacy values
  const plain = /^pdf-page:(\d+)$/.exec(trimmed);
  if (plain) {
    const p = Number.parseInt(plain[1], 10);
    if (p >= 1) return maxPage && maxPage > 0 ? clamp(p, 1, maxPage) : p;
  }
  return null;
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
  const blob = new Blob([content], { type: mimeType });
  const url = URL.createObjectURL(blob);
  const a = document.createElement('a');
  a.href = url;
  a.download = filename;
  document.body.appendChild(a);
  a.click();
  document.body.removeChild(a);
  setTimeout(() => URL.revokeObjectURL(url), 1000);
}
