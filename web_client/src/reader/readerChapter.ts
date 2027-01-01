import type { FoliateBridge, TocItem } from './foliateBridge';

export async function epubChapter(
  bridge: FoliateBridge,
  href: string | undefined,
  toc: TocItem[],
  maxChars?: number,
  currentCfi?: string,
): Promise<{ text: string }> {
  // An unmatched or obsolete href has no safe chapter boundary. Only read
  // the referenced document in that case, never the rest of the book.
  if (!href && currentCfi) {
    return { text: (await bridge.call<string>('__anxLocalChapter', currentCfi, maxChars)).trim() };
  }
  if (!href) return { text: (await bridge.theChapterContent(maxChars ? { maxChars } : undefined)).trim() };
  // Multiple labels (including a parent and its first child) can identify
  // one location. Let the engine compare the actual anchors in reading order.
  const entries = new Set<string>();
  function visit(items: TocItem[]) {
    for (const item of items) {
      if (item.href) entries.add(item.href);
      if (item.subitems) visit(item.subitems);
    }
  }
  visit(toc);
  const chapterHrefs = entries.has(href) ? [...entries] : undefined;
  const text = await bridge.call<string>('getChapterContentByHref', href, { chapterHrefs, maxChars });
  return { text: text.trim() };
}
