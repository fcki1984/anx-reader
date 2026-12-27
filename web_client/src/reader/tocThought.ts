import type { TocItem } from './foliateBridge';
import { digest } from './useEpubStyle';

// Matches lib/service/book_player/toc_thought.dart. A volume without a link
// and its first chapter can open at one CFI but own independent discussions.
export function firstHref(item: TocItem): string {
  if (item.href) return item.href;
  for (const child of item.subitems ?? []) {
    const href = firstHref(child);
    if (href) return href;
  }
  return '';
}

export async function tocThoughtId(path: TocItem[]) {
  return (await digest(JSON.stringify(path.map((item) => [item.href || '', item.label.trim()])))).slice(
    0,
    24,
  );
}

export function taggedCfi(cfi: string, id: string) {
  if (!/^epubcfi\(.+\)$/.test(cfi)) throw Error('无法定位本章');
  const prefix = cfi.endsWith('])') ? cfi.slice(0, -2) : cfi.slice(0, -1) + '[';
  return prefix + ';vnd.anx.toc=' + id + '])';
}
export const tocId = (cfi: string) => /;vnd\.anx\.toc=([a-f0-9]{24})\]\)$/.exec(cfi)?.[1];
