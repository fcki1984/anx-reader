import type { OcrPage } from './PdfOcr';

export const ocrText = (page?: OcrPage) => page?.lines.map((line) => line.text).join('\n') ?? '';

// A crop has no page-wide offsets. Keep it in the recognition panel only,
// even on a scan with no other text.
export function wholeOcr(page?: OcrPage) {
  return page && !page.partial && page.lines.some((line) => line.text.trim()) ? page : undefined;
}

export function pdfPageLayers(native: string, edit?: OcrPage, machine?: OcrPage, preferOcr = false) {
  const full = wholeOcr(edit) ?? (preferOcr || !native.trim() ? wholeOcr(machine) : undefined);
  const text = full ? ocrText(full) : native;
  return { text, full, search: text, native: !full && !!text.trim() };
}

// Search, speech, chapter copy and AI all resolve the same source. Avoid
// fetching the other layer when the first one already supplies the page.
export async function readPdfPage(
  edit: OcrPage | undefined,
  preferOcr: boolean,
  readNative: () => Promise<string>,
  readMachine: () => Promise<OcrPage | undefined>,
) {
  if (wholeOcr(edit)) return pdfPageLayers('', edit);
  if (preferOcr) {
    const machine = await readMachine();
    if (wholeOcr(machine)) return pdfPageLayers('', undefined, machine, true);
    return pdfPageLayers(await readNative());
  }
  const native = await readNative();
  return pdfPageLayers(native, undefined, native.trim() ? undefined : await readMachine());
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
  for (let i = 0; i < count && active(); i++) {
    const pageNumber = retry ? retry.failed[i] : i + 1;
    try {
      const text = await read(pageNumber);
      if (!active()) return;
      // A recovered page can precede hits already displayed at the 200-hit limit.
      const pageHits: Hit[] = [];
      for (const index of pdfMatches(text, query)) {
        const start = Math.max(0, index - 28);
        const end = Math.min(text.length, index + query.length + 40);
        pageHits.push({
          pageNumber,
          snippet: `${start > 0 ? '…' : ''}${text.slice(start, end)}${end < text.length ? '…' : ''}`,
          matchIndex: index,
          snippetOffset: index - start + (start > 0 ? 1 : 0),
        });
        if (pageHits.length >= 200) break;
      }
      hits.push(...pageHits);
      if (retry && pageHits.length) hits.sort((a, b) => a.pageNumber - b.pageNumber);
      if (hits.length > 200) hits.length = 200;
    } catch {
      failed.push(pageNumber);
    }
    if (!active()) return;
    const capped = !retry && hits.length === 200;
    if (capped || i === count - 1 || (!retry && (i + 1) % 5 === 0)) {
      report({ hits: hits.slice(), failed: failed.slice(), attempted: retry?.attempted ?? i + 1 });
    }
    if (capped) return;
  }
}
