type Hit = { pageNumber: number; snippet: string; matchIndex: number };
export type PdfSearch = { hits: Hit[]; failed: number[]; attempted: number };
export const emptySearch: PdfSearch = { hits: [], failed: [], attempted: 0 };

export async function scanPdf(
  query: string,
  total: number,
  read: (page: number) => Promise<string>,
  active: () => boolean,
  report: (state: PdfSearch) => void,
  retry?: PdfSearch,
) {
  const lowerQuery = query.toLowerCase();
  const hits = retry?.hits.slice() ?? [];
  const failed: number[] = [];
  if (!lowerQuery) return;
  const count = retry?.failed.length ?? total;
  for (let i = 0; i < count && active(); i++) {
    const pageNumber = retry ? retry.failed[i] : i + 1;
    try {
      const text = await read(pageNumber);
      if (!active()) return;
      const lower = text.toLowerCase();
      let index = lower.indexOf(lowerQuery);
      // A recovered page can precede hits already displayed at the 200-hit limit.
      const pageHits: Hit[] = [];
      while (index !== -1 && pageHits.length < 200) {
        const start = Math.max(0, index - 28);
        const end = Math.min(text.length, index + query.length + 40);
        pageHits.push({
          pageNumber,
          snippet: `${start > 0 ? '…' : ''}${text.slice(start, end)}${end < text.length ? '…' : ''}`,
          matchIndex: index,
        });
        index = lower.indexOf(lowerQuery, index + query.length);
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
