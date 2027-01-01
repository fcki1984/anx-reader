import type { SearchHit } from '../api/types';
import { encodePdfPageCfi, encodePdfSelectionAnchor, pdfSourcePage } from './locators';
import type { OcrPage } from './PdfOcr';

export const ocrText = (page?: OcrPage) => page?.lines.map((line) => line.text).join('\n') ?? '';

// A crop has no page-wide offsets. Keep it in the recognition panel only,
// even on a scan with no other text.
export function wholeOcr(page?: OcrPage) {
  return page && !page.partial && page.lines.some((line) => line.text.trim()) ? page : undefined;
}

export function pdfPageLayers(native: string, edit?: OcrPage, machine?: OcrPage) {
  const full = wholeOcr(edit) ?? wholeOcr(machine);
  const text = full ? ocrText(full) : native;
  return { text, full, search: text, native: !full && !!text.trim() };
}

// Search, speech and AI all resolve the same source. Avoid
// fetching the other layer when the first one already supplies the page.
export async function readPdfPage(
  edit: OcrPage | undefined,
  readNative: () => Promise<string>,
  readMachine: () => Promise<OcrPage | undefined>,
) {
  const full = wholeOcr(edit) ?? wholeOcr(await readMachine());
  return full ? pdfPageLayers('', full) : pdfPageLayers(await readNative());
}

type Hit = { pageNumber: number; snippet: string; snippetOffset: number; matchIndex: number };
export type PdfSearch = { hits: Hit[]; failed: number[]; attempted: number };
export const emptySearch: PdfSearch = { hits: [], failed: [], attempted: 0 };

// Match in the original UTF-16 string. Lowercasing the entire page can
// expand a character such as İ and shift every later selection anchor.
export function* pdfMatches(text: string, query: string) {
  if (!query) return;
  const literal = query.replace(/[.*+?^${}()|[\]\\]/g, '\\$&');
  for (const match of text.matchAll(new RegExp(literal, 'giu'))) yield match.index!;
}

// The server offset belongs to an indexed chunk, not to the PDF.js page.
// Preserve both sides of the selected occurrence in navigation state only.
export function pdfSearchTarget(hit: Pick<SearchHit, 'preview' | 'matchOffset' | 'snippet'>) {
  const { preview, matchOffset, snippet } = hit;
  const text = snippet.match || preview;
  if (!text?.trim()) return;
  if (!snippet.match) return { text, before: '', after: '' };
  const at = matchOffset != null && preview?.startsWith(text, matchOffset) ? matchOffset : undefined;
  const before = snippet.pre.replace(/^…/, '');
  const after = snippet.post.replace(/…$/, '');
  // A chunk can begin or end inside a sentence. Prefer the larger window
  // if the extractor supplied its neighbors in the hit snippet.
  return {
    text,
    before: at != null && at > before.length ? preview!.slice(0, at) : before,
    after: at != null && preview!.length - at - text.length > after.length
      ? preview!.slice(at + text.length) : after,
  };
}

export type PdfSearchTarget = NonNullable<ReturnType<typeof pdfSearchTarget>>;

// Different text engines can insert line breaks between glyphs. Recheck
// against the current reading layer and project back to its UTF-16 offsets.
// Ambiguous or changed text leaves the reader on the page without guessing.
export function locatePdfHit(page: string, target: PdfSearchTarget) {
  const compact = (value: string) => value.replace(/\s+/gu, '');
  const text = compact(target.text);
  if (!text) return;
  const before = compact(target.before);
  const context = before + text + compact(target.after);
  const source = compact(page);
  const at = source.indexOf(context);
  if (at < 0 || source.indexOf(context, at + 1) !== -1) return;
  const from = at + before.length;
  let start = 0, index = 0;
  for (let i = 0; i < page.length; i++) {
    if (/\s/u.test(page[i])) continue;
    if (index === from) start = i;
    if (++index === from + text.length) return { start, end: i + 1 };
  }
}

export async function scanPdf(
  query: string,
  total: number,
  read: (page: number) => Promise<string>,
  active: () => boolean,
  report: (state: PdfSearch) => void,
  retry?: PdfSearch,
) {
  const hits = retry?.hits.slice() ?? [];
  const failed: number[] = [];
  if (!query) return;
  const count = retry?.failed.length ?? total;
  let reported = performance.now();
  for (let i = 0; i < count && active(); i++) {
    const pageNumber = retry ? retry.failed[i] : i + 1;
    try {
      const text = await read(pageNumber);
      if (!active()) return;
      for (const index of pdfMatches(text, query)) {
        let start = Math.max(0, index - 28);
        let end = Math.min(text.length, index + query.length + 40);
        if (start && /[\uDC00-\uDFFF]/.test(text[start])) start--;
        if (end < text.length && /[\uDC00-\uDFFF]/.test(text[end])) end++;
        hits.push({
          pageNumber,
          snippet: `${start > 0 ? '…' : ''}${text.slice(start, end)}${end < text.length ? '…' : ''}`,
          matchIndex: index,
          snippetOffset: index - start + (start > 0 ? 1 : 0),
        });
      }
    } catch {
      failed.push(pageNumber);
    }
    if (!active()) return;
    if (i === count - 1) {
      // Only a retry can insert recovered pages before existing results.
      if (retry) hits.sort((a, b) => a.pageNumber - b.pageNumber);
      report({ hits, failed, attempted: retry?.attempted ?? count });
    } else if (performance.now() - reported >= 100) {
      if (!retry) report({ hits: hits.slice(), failed: failed.slice(), attempted: i + 1 });
      // A cached book can scan entirely in microtasks. Let cancellation run.
      await new Promise((resolve) => setTimeout(resolve, 0));
      reported = performance.now();
    }
  }
}

// Literal hits have offsets in the current reading layer. Expand to the
// complete matching line(s) instead of sending the ellipses in the snippet.
export function pdfSearchLines(text: string, hit: Hit, length: number) {
  const index = hit.matchIndex;
  if (length <= 0 || text.slice(index, index + length) !==
      hit.snippet.slice(hit.snippetOffset, hit.snippetOffset + length)) return;
  const from = text.lastIndexOf('\n', index - 1) + 1;
  const to = text.indexOf('\n', index + length);
  const line = text.slice(from, to < 0 ? text.length : to);
  const start = from + line.length - line.trimStart().length;
  return { start, end: start + line.trim().length, text: line.trim() };
}

// Index text may be repeated on the page or come from a corrected OCR layer.
// An exact native PDF selection is only valid for a unique text range.
export function pdfPassage(
  page: number, layer: Pick<ReturnType<typeof pdfPageLayers>, 'search' | 'native'>,
  text: string, range = locatePdfHit(layer.search, { text, before: '', after: '' }),
) {
  if (!text.trim() || (!range && !layer.search.replace(/\s+/gu, '').includes(text.replace(/\s+/gu, '')))) return;
  const exact = layer.native && range;
  return {
    text, fromSearch: true, chapter: '第 ' + page + ' 页' + (exact ? '' : '（仅定位到页）'),
    cfi: exact ? encodePdfSelectionAnchor({ startPage: page, startOffset: exact.start, endOffset: exact.end })
      : encodePdfPageCfi(page),
  };
}

// A stale semantic hit may share text with the last page. Verify its
// physical page before looking up that text or attaching it to a draft.
export async function resolvePdfPassage(
  hit: Pick<SearchHit, 'locator' | 'searchText' | 'preview'>,
  pageCount: number,
  read: (page: number) => Promise<ReturnType<typeof pdfPageLayers>>,
) {
  const page = pdfSourcePage(hit.locator, pageCount);
  const text = hit.searchText ?? hit.preview;
  if (!page || !text) return;
  return pdfPassage(page, await read(page), text);
}
