import type { PDFDocumentProxy } from 'pdfjs-dist';
import { waitForPdf } from './pdfData';
import { formatPages } from './pdfOcrBatch';

export type PdfOutline = { item: { title: string; pageNumber: number | null }; depth: number }[];

export async function resolveOutlineDestPage(doc: PDFDocumentProxy, dest: unknown): Promise<number | null> {
  try {
    const resolved = typeof dest === 'string' ? await waitForPdf(doc, doc.getDestination(dest)) : dest;
    if (!Array.isArray(resolved) || !resolved.length) return null;
    const ref = resolved[0];
    const index = typeof ref === 'number' ? ref : ref && typeof ref === 'object'
      ? await waitForPdf(doc, doc.getPageIndex(ref)) : null;
    if (index != null && Number.isSafeInteger(index) && index >= 0 && index < doc.numPages) return index + 1;
  } catch {
    // A broken link must not become a chapter boundary or a jump to page one.
  }
  return null;
}

// Keep the display order and nesting of the reader's actual PDF.js outline.
// A failed outline differs from a document with no bookmarks.
export async function readPdfOutline(doc: PDFDocumentProxy): Promise<PdfOutline | null> {
  const rows: PdfOutline = [];
  async function visit(items: Awaited<ReturnType<PDFDocumentProxy['getOutline']>>, depth: number) {
    for (const item of items ?? []) {
      const pageNumber = await resolveOutlineDestPage(doc, item.dest);
      rows.push({ item: { title: item.title || '(无标题)', pageNumber }, depth });
      if (item.items?.length) await visit(item.items, depth + 1);
    }
  }
  try {
    await visit(await waitForPdf(doc, doc.getOutline()), 0);
    return rows;
  } catch {
    return null;
  }
}

export function pdfChapterRange(outline: PdfOutline | null, page: number, total: number) {
  if (!Number.isSafeInteger(page) || page < 1 || page > total) throw Error('当前页超出 PDF 页数。');
  let first = 0, last = total;
  const titles: string[] = [];
  for (const { item } of outline ?? []) {
    const n = item.pageNumber;
    if (!n || n > total) continue;
    if (n > page) {
      last = Math.min(last, n - 1);
    } else if (n >= first) {
      if (n > first) titles.length = 0;
      first = n;
      titles.push(item.title);
    }
  }
  if (!first) {
    const reason = !outline ? '目录读取失败' : last < total ? '当前页位于首章之前' : '没有有效目录';
    return { first: page, last: page, description: `${reason}，仅取第 ${page} 页。` };
  }
  const pages = first === last ? String(first) : `${first}–${last}`;
  const shared = titles.length > 1 ? '多个书签起于同一页，按整页合并，无法区分页内边界。' : '';
  const missing = outline?.some(({ item }) => !item.pageNumber) ? '已按能定位的书签确定范围。' : '';
  return { first, last, description: `${titles.join('、')}，第 ${pages} 页。${shared}${missing}` };
}

export async function readPdfChapter(
  range: ReturnType<typeof pdfChapterRange>,
  read: (page: number) => Promise<{ text: string }>,
  signal: AbortSignal,
) {
  const pages: string[] = [], blank: number[] = [], failed: number[] = [];
  for (let page = range.first; page <= range.last; page++) {
    signal.throwIfAborted();
    try {
      const { text } = await read(page);
      if (text.trim()) pages.push(`【第 ${page} 页】\n${text}`);
      else blank.push(page);
    } catch {
      failed.push(page);
    }
  }
  signal.throwIfAborted();
  const issue = (blank.length ? `第 ${formatPages(blank)} 页无可读文字。` : '') +
    (failed.length ? `第 ${formatPages(failed)} 页读取失败。` : '');
  const header = `【PDF 章节范围】${range.description}${issue}`;
  return { issue, text: pages.length ? [header, ...pages].join('\n\n') : '' };
}
