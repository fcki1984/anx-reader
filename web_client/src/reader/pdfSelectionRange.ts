import { decodePdfSelectionAnchor, encodePdfSelectionAnchor } from './locators';
import type { PdfTextSelectionPopup } from './PdfSelectionMenu';
import type { PdfTextContent } from './pdfText';

export type PdfScope = 'word' | 'sentence' | 'paragraph' | 'previous' | 'restore';
export type NativePdfPage = { full: string; spans: HTMLElement[]; paragraphs: number[] };
export type NativePdfRange = { first: NativePdfPage; last: NativePdfPage };

// A cross-page gesture can finish on either page. Each mounted layer owns its
// runs, so a second copy of this book cannot supply the other pane's offsets.
const layers = new WeakMap<Element, NativePdfPage>();
export function registerPdfTextLayer(layer: HTMLElement, text: NativePdfPage) {
  layers.set(layer, text);
  return () => { layers.delete(layer); };
}
export function nativePdfRange(range: Range): NativePdfRange | undefined {
  const page = (node: Node) => {
    const layer = (node instanceof Element ? node : node.parentElement)?.closest('.anx-pdf-text-layer');
    return layer && !layer.closest('[inert]') ? layers.get(layer) : undefined;
  };
  const first = page(range.startContainer), last = page(range.endContainer);
  if (first && last) return { first, last };
}

// PDF.js has visual lines, not HTML paragraphs. Retain the original UTF-16
// offsets (including explicit line breaks) and use the unrotated baselines to
// separate paragraphs. A soft wrap by itself is not a paragraph boundary.
export function pdfParagraphs(content: PdfTextContent) {
  const starts = [0];
  let offset = 0;
  let previous: { x: number; y: number; size: number; right: number } | undefined;
  let lineStart = true;
  let blank = false;
  let prevEnd = '';
  for (const item of content.items) {
    if (!('str' in item)) continue;
    if (item.str.trim() && item.transform?.length >= 6) {
      const [, , , , x, y] = item.transform;
      const size = Math.max(1, item.height);
      if (previous && lineStart) {
        const em = Math.max(size, previous.size);
        const gap = previous.y - y;
        const indent = x - previous.x;
        const startsIndented = /^([ \t]{2,}|　)/u.test(item.str);
        if (blank || startsIndented || gap < -em * .5 || gap > em * 1.75 ||
            indent >= em * 1.25 || previous.right < x ||
            (/[。！？.!?][”’」』"')）]*$/u.test(prevEnd) && Math.abs(indent) > em * .75))
          starts.push(offset);
      }
      if (!previous || lineStart) previous = { x, y, size, right: x + item.width };
      else previous.right = Math.max(previous.right, x + item.width);
      prevEnd = item.str.trimEnd();
      lineStart = false;
      blank = false;
    }
    offset += item.str.length;
    if (item.hasEOL) {
      blank = lineStart;
      lineStart = true;
      offset++;
    }
  }
  return starts;
}

function trim(text: string, start: number, end: number) {
  const raw = text.slice(start, end);
  const value = raw.trim();
  if (!value) return;
  start += raw.indexOf(value);
  return { start, end: start + value.length };
}

export function pdfScopeOffsets(text: string, paragraphs: number[], start: number, end: number, kind: PdfScope) {
  if (start < 0 || end <= start || end > text.length) return;
  if (kind === 'restore') return { start, end };
  const selected = trim(text, start, end);
  if (!selected) return;
  const index = (point: number) => {
    const next = paragraphs.findIndex(pos => pos > point);
    return (next < 0 ? paragraphs.length : next) - 1;
  };
  const first = index(selected.start);
  if (first < 0) return;
  const base = paragraphs[first];
  const limit = paragraphs[first + 1] ?? text.length;
  if (kind === 'previous') {
    if (!first) return;
    return trim(text, paragraphs[first - 1], paragraphs[index(selected.end - 1) + 1] ?? text.length);
  }
  if (kind === 'paragraph') return trim(text, base, limit);
  const paragraph = text.slice(base, limit).replace(/[\r\n]/g, ' ');
  const point = selected.start - base;
  if (Intl.Segmenter) {
    const segment = new Intl.Segmenter(undefined, { granularity: kind }).segment(paragraph).containing(point);
    if (segment) return trim(text, base + segment.index, base + segment.index + segment.segment.length);
    return;
  }
  const pattern = kind === 'word' ? /[\p{L}\p{M}\p{N}]+/gu : /[^。！？.!?]+[。！？.!?]*/gu;
  for (const match of paragraph.matchAll(pattern)) {
    if (match.index <= point && match.index + match[0].length > point)
      return trim(text, base + match.index, base + match.index + match[0].length);
  }
}

// PDF.js may wrap runs in different marked-content elements. Check page and
// reader ownership instead of assuming that two runs have the same parent.
function point(page: NativePdfPage, number: number, offset: number, end: boolean) {
  let edge;
  for (const span of page.spans) {
    const base = Number(span.dataset.pdfOffset);
    if (!Number.isSafeInteger(base)) return;
    if (base > offset) break;
    const node = span.firstChild;
    if (!(node instanceof Text) || !node.length) continue;
    const at = offset - base;
    if (at > node.length) continue;
    if (!span.isConnected || span.closest('[inert]') ||
        span.closest<HTMLElement>('[data-pdf-page]')?.dataset.pdfPage !== String(number) ||
        page.full.slice(base, base + node.length) !== node.data) return;
    edge = { node, at, viewport: span.closest('[data-pdf-viewport]') };
    // A native selection can also start at the very end of a run or end
    // at the start of the next page, just before its first glyph.
    if (end ? at > 0 : at < node.length) return edge;
  }
  return edge;
}

export function adjustPdfSelection(origin: PdfTextSelectionPopup, kind: PdfScope): PdfTextSelectionPopup | undefined {
  const { nativeRange: source, pageNumber } = origin;
  const anchor = decodePdfSelectionAnchor(origin.cfi);
  const selection = window.getSelection();
  if (!anchor || anchor.startPage !== pageNumber || !source || !selection) return;
  const { first, last } = source;
  const multi = anchor.endPage !== pageNumber;
  const retainEnd = multi && (kind === 'restore' || kind === 'previous');
  const scope = kind === 'restore' ? { start: anchor.startOffset, end: anchor.endOffset }
    : pdfScopeOffsets(first.full, first.paragraphs, anchor.startOffset,
      multi ? first.full.length : anchor.endOffset, kind);
  if (!scope) return;
  const start = scope.start;
  const endPage = retainEnd ? anchor.endPage : pageNumber;
  const endText = retainEnd ? last : first;
  let end = retainEnd ? anchor.endOffset : scope.end;
  if (retainEnd && kind === 'previous') {
    // Include the complete final paragraph, like EPUB's Add previous.
    const next = last.paragraphs.find(pos => pos >= end) ?? last.full.length;
    end = Math.max(end, last.full.slice(0, next).trimEnd().length);
  }
  const a = point(first, pageNumber, start, false), b = point(endText, endPage, end, true);
  if (!a || !b || a.viewport !== b.viewport) return;
  const range = document.createRange();
  range.setStart(a.node, a.at);
  range.setEnd(b.node, b.at);
  if (range.collapsed) return;
  const rect = range.getBoundingClientRect();
  selection.removeAllRanges();
  selection.addRange(range);
  // A virtualized reader may have removed intervening pages. Preserve the
  // complete text that was assembled when the original range was selected.
  let text = origin.text;
  if (kind !== 'restore' && !retainEnd) text = first.full.slice(start, end);
  if (kind === 'previous' && retainEnd) {
    // The original quote is trimmed. Restore whitespace at the two joins
    // when it is now between words inside the expanded quote.
    const left = first.full.slice(anchor.startOffset);
    const right = last.full.slice(0, anchor.endOffset);
    const from = anchor.startOffset + left.length - left.trimStart().length;
    const through = right.trimEnd().length;
    text = first.full.slice(start, from) + origin.text + last.full.slice(through, end);
  }
  return {
    ...origin, gesture: undefined, stillSelected: undefined, text,
    nativePage: retainEnd ? undefined : first.full, nativeRange: { first, last: endText },
    cfi: encodePdfSelectionAnchor({ startPage: pageNumber, startOffset: start, endPage, endOffset: end }),
    x: rect.left + rect.width / 2, y: rect.top, bottom: rect.bottom,
    contextText: kind === 'restore' ? origin.contextText : {
      before: first.full.slice(Math.max(0, start - 120), start),
      after: endText.full.slice(end, end + 120),
    },
  };
}
