import type { PDFPageProxy } from 'pdfjs-dist';
import type { PdfRegionAnchor, PdfSelectionAnchor } from './locators';

export type PdfTextContent = Awaited<ReturnType<PDFPageProxy['getTextContent']>>;
export type PdfSpeechRange = { page: number; start: number; end: number };

export function pdfText(content: PdfTextContent, spans?: HTMLElement[]) {
  // PDFium's structured text and DOM ranges both count UTF-16 code units.
  // Include line breaks but don't invent spaces between runs of Chinese text.
  let full = '',
    index = 0;
  for (const item of content.items) {
    if (!('str' in item)) continue;
    const span = spans?.[index++];
    if (span) span.dataset.pdfOffset = String(full.length);
    full += item.str + (item.hasEOL ? '\n' : '');
  }
  return full;
}

// Some touch-enabled desktop browsers dispatch only a click after a
// stationary long press. Fill in the native range only on a real glyph.
export function selectPdfWord(target: EventTarget, x: number, y: number) {
  const selection = window.getSelection();
  if (!selection?.isCollapsed || !(target instanceof Element) || !Intl.Segmenter) return;
  const span = target.closest('[data-pdf-offset]');
  const caret = document.caretPositionFromPoint?.(x, y);
  const fallback = !caret && document.caretRangeFromPoint?.(x, y);
  const node = caret?.offsetNode ?? (fallback && fallback.startContainer);
  if (!(node instanceof Text) || !span?.contains(node)) return;
  const offset = caret?.offset ?? (fallback ? fallback.startOffset : 0);
  const words = new Intl.Segmenter(undefined, { granularity: 'word' }).segment(node.data);
  for (const i of [offset, offset - 1]) {
    const word = words.containing(i);
    if (!word?.segment.trim()) continue;
    const range = new Range();
    range.setStart(node, word.index);
    range.setEnd(node, word.index + word.segment.length);
    if (![...range.getClientRects()].some(r => x >= r.left && x <= r.right && y >= r.top && y <= r.bottom)) continue;
    selection.removeAllRanges();
    selection.addRange(range);
    return;
  }
}

export function endpoint(node: Node, offset: number) {
  const parent = node.nodeType === Node.TEXT_NODE ? node.parentElement : (node as HTMLElement);
  const span = parent?.closest<HTMLElement>('[data-pdf-offset]');
  const page = Number(span?.closest<HTMLElement>('[data-pdf-page]')?.dataset.pdfPage);
  const base = Number(span?.dataset.pdfOffset);
  if (!span || !Number.isSafeInteger(page) || page < 1 || !Number.isSafeInteger(base) || base < 0) return null;
  const range = document.createRange();
  range.setStart(span, 0);
  range.setEnd(node, offset);
  return { page, offset: base + range.toString().length };
}

// Scroll mode only mounts nearby canvases. A DOM selection can therefore
// contain both endpoints and omit every page in between. Read the actual
// pages in order, without loading a second set of canvases.
export async function selectedPdfText(
  anchor: PdfSelectionAnchor,
  read: (page: number) => Promise<{ text: string; native: boolean }>,
  active: () => boolean,
) {
  const parts: string[] = [];
  for (let page = anchor.startPage; page <= anchor.endPage; page++) {
    if (!active()) return;
    const { text, native } = await read(page);
    if (!active()) return;
    const start = page === anchor.startPage ? anchor.startOffset : 0;
    const end = page === anchor.endPage ? anchor.endOffset : text.length;
    if (start > end || end > text.length ||
        (!native && (page === anchor.startPage || page === anchor.endPage))) throw Error('选文位置已变化');
    parts.push(text.slice(start, end));
  }
  return parts.join('\n').trim();
}

export function rotateBox(box: PdfRegionAnchor, degrees: number) {
  let result = box;
  for (let i = 0; i < ((degrees % 360) + 360) % 360; i += 90) {
    const { left, top, right, bottom, pageNumber } = result;
    result = { pageNumber, left: 1 - bottom, top: left, right: 1 - top, bottom: right };
  }
  return result;
}

export function locateQuote(full: string, start: number, end: number, quote: string) {
  if (!quote || full.slice(start, end).trim() === quote.trim()) return { start, end };
  // Different engines can insert different word separators. Prefer the
  // occurrence closest to the native anchor, never the first repeated quote.
  let nearest = -1;
  for (let pos = full.indexOf(quote); pos >= 0; pos = full.indexOf(quote, pos + 1)) {
    if (nearest < 0 || Math.abs(start - pos) < Math.abs(start - nearest)) nearest = pos;
  }
  return nearest < 0 ? { start, end } : { start: nearest, end: nearest + quote.length };
}

export function detectMargins(pixels: Uint8ClampedArray, width: number, height: number) {
  const ink = new Int32Array(width);
  for (let i = 0; i < width * height; i++) {
    const p = i * 4;
    if (77 * pixels[p] + 150 * pixels[p + 1] + 29 * pixels[p + 2] < 240 * 256) ink[i % width]++;
  }
  const threshold = Math.max(2, Math.round(height * 0.008));
  const l = ink.findIndex((n) => n >= threshold);
  if (l < 0) return [0, 0];
  const r = ink.reverse().findIndex((n) => n >= threshold);
  return [l, r].map((edge) => Math.min(0.25, Math.max(0, edge / width - 0.018)));
}

export function pageMargins(canvas: HTMLCanvasElement) {
  const probe = document.createElement('canvas');
  probe.width = 240;
  probe.height = Math.max(16, Math.min(480, Math.round((canvas.height * 240) / canvas.width)));
  const ctx = probe.getContext('2d');
  if (!ctx) return [0, 0];
  ctx.drawImage(canvas, 0, 0, probe.width, probe.height);
  return detectMargins(ctx.getImageData(0, 0, probe.width, probe.height).data, probe.width, probe.height);
}

export type ColumnOrder = 'auto' | 'original' | 'leftFirst' | 'rightFirst';
type Fragment = { text: string; box: [number, number, number, number] };

// Keep spanning headings between sections and avoid treating page numbers
// or vertically disjoint text blocks as a second column.
export function orderColumns(lines: Fragment[], order: ColumnOrder) {
  if (order === 'original' || lines.some(({ box }) => box[2] <= box[0])) return lines;
  const left = lines.filter((line) => line.box[2] <= 0.51);
  const right = lines.filter((line) => line.box[0] >= 0.49);
  if (order === 'auto') {
    const spans = (rows: Fragment[]) =>
      rows.length >= 2 &&
      Math.max(...rows.map((row) => row.box[2])) - Math.min(...rows.map((row) => row.box[0])) >= 0.12;
    const min = (rows: Fragment[]) => Math.min(...rows.map((row) => row.box[1]));
    const max = (rows: Fragment[]) => Math.max(...rows.map((row) => row.box[3]));
    if (
      !spans(left) ||
      !spans(right) ||
      left.length + right.length < lines.length * 0.75 ||
      max(left) <= min(right) ||
      max(right) <= min(left)
    )
      return lines;
  }
  const output: Fragment[] = [],
    l: Fragment[] = [],
    r: Fragment[] = [];
  function flush() {
    output.push(...(order === 'rightFirst' ? r : l), ...(order === 'rightFirst' ? l : r));
    l.length = 0;
    r.length = 0;
  }
  for (const row of [...lines].sort((a, b) => a.box[1] - b.box[1] || a.box[0] - b.box[0])) {
    if (row.box[2] <= 0.51) l.push(row);
    else if (row.box[0] >= 0.49) r.push(row);
    else {
      flush();
      output.push(row);
    }
  }
  flush();
  return output;
}

export function reflowPage(content: PdfTextContent, width: number, height: number, order: ColumnOrder) {
  const rows: Fragment[] = [];
  for (const item of content.items) {
    if (!('str' in item) || !item.str.trim()) continue;
    const [, , , , x, y] = item.transform;
    rows.push({
      text: item.str,
      box: [x / width, 1 - (y + item.height) / height, (x + item.width) / width, 1 - y / height],
    });
  }
  const ordered = orderColumns(rows, order);
  if (ordered === rows) return pdfText(content);
  return ordered.map((row) => row.text).join('\n');
}
