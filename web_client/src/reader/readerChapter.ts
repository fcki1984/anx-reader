import { nextChapterHref } from './epubOutline';
import type { FoliateBridge, TocItem } from './foliateBridge';

export type ChapterText = { text: string; range?: string };

export async function epubChapter(
  bridge: FoliateBridge,
  href: string | undefined,
  toc: TocItem[],
  maxChars?: number,
): Promise<ChapterText> {
  // A chapter can occupy only part of one XHTML file. Use the same detached
  // document and sibling boundary for both full copies and bounded AI context.
  if (!href) return { text: (await bridge.theChapterContent(maxChars ? { maxChars } : undefined)).trim() };
  const entries: TocItem[] = [];
  function visit(items: TocItem[]) {
    for (const item of items) {
      entries.push(item);
      if (item.subitems) visit(item.subitems);
    }
  }
  visit(toc);
  const index = entries.findIndex((item) => item.href === href);
  const nextHref = nextChapterHref(entries, index);
  const text = await bridge.call<string>('getChapterContentByHref', href, { nextHref, maxChars });
  return { text: text.trim() };
}

export async function pdfChapter(
  page: number,
  total: number,
  starts: (number | null)[],
  read: (page: number) => Promise<string>,
  signal: AbortSignal,
): Promise<ChapterText> {
  // PDF outlines can contain parent links, aliases and broken destinations.
  // Compare page numbers, independent of how those labels were ordered.
  let start = 0,
    end = total;
  for (const n of starts) {
    if (!n || !Number.isInteger(n) || n < 1 || n > total) continue;
    if (n <= page) start = Math.max(start, n);
    else end = Math.min(end, n - 1);
  }
  const nearby = !start && end === total;
  if (!start) {
    // Match the native reader before its first chapter, or without a TOC.
    start = nearby ? Math.max(1, page - 1) : page;
    end = nearby ? Math.min(total, page + 2) : page;
  }
  let limited = end - start + 1 > 15;
  if (limited) {
    start = Math.max(start, page - 2);
    end = Math.min(end, start + 14);
  }
  let text = '';
  for (let n = start; n <= end; n++) {
    signal.throwIfAborted();
    const body = (await read(n)).trim();
    if (!body) continue;
    const prefix = (text ? '\n\n' : '') + '[Page ' + n + ']\n';
    const remaining = 12000 - text.length - prefix.length;
    if (body.length > remaining) {
      const excerpt = body.slice(0, Math.max(0, remaining)).replace(/[\uD800-\uDBFF]$/, '');
      if (excerpt) text += prefix + excerpt;
      end = excerpt ? n : n - 1;
      limited = true;
      break;
    }
    text += prefix + body;
  }
  const pages = start === end ? String(start) : start + '–' + end;
  return { text, range: '第 ' + pages + ' 页' + (limited ? '，仅复制部分内容' : nearby ? '，无目录' : '') };
}
