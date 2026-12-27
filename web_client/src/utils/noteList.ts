import { threadRows, type ThreadRow } from '../api/threads';
import type { CloudBook, CloudNote } from '../api/types';
import { decodePdfRegionAnchor, extractPdfPageNumber } from '../reader/locators';

export const categories = {
  all: '全部笔记',
  highlights: '纯划线',
  thoughts: '含想法',
  regions: 'PDF 区域批注',
  bookmarks: '书签',
  conflicts: '离线冲突',
};
export type Category = keyof typeof categories;
export function isCategory(n: CloudNote, kind: Category) {
  const region = !!decodePdfRegionAnchor(n.cfi);
  if (kind === 'conflicts') return n.hasConflict;
  if (kind === 'bookmarks') return n.type === 'bookmark';
  if (n.type === 'bookmark') return false;
  if (kind === 'regions') return region;
  const text = !!(n.isThought || n.readerNote?.trim());
  if (kind === 'thoughts') return text;
  if (kind === 'highlights') return !text && !region;
  return true;
}

export function discussionRows(matched: CloudNote[], positions?: Map<string, ThreadRow>) {
  const anchors = new Map<string, CloudNote[]>();
  for (const n of matched)
    if (n.isThought) {
      const key = JSON.stringify([n.bookKey, n.cfi]);
      const group = anchors.get(key) ?? [];
      group.push(n);
      anchors.set(key, group);
    }
  const replies = new Map<string, CloudNote[]>(),
    children = new Set<string>();
  for (const group of anchors.values()) {
    let current: CloudNote[] = [];
    group.sort(
      (a, b) =>
        Date.parse(a.createTimeIso || a.updateTimeIso) - Date.parse(b.createTimeIso || b.updateTimeIso),
    );
    for (const row of threadRows(group)) {
      const { note, child } = row;
      positions?.set(note.noteKey, row);
      if (child) {
        children.add(note.noteKey);
        current.push(note);
      } else {
        current = [];
        replies.set(note.noteKey, current);
      }
    }
  }
  return matched
    .filter((n) => !children.has(n.noteKey))
    .map((note) => ({ note, replies: replies.get(note.noteKey) ?? [] }));
}

const collator = new Intl.Collator('zh-Hans', { numeric: true });
export function sortNotes(notes: CloudNote[], books: Map<string, CloudBook>, field: string, desc: boolean) {
  return [...notes].sort((a, b) => {
    const sign = desc ? -1 : 1;
    if (field === 'updated') return sign * (Date.parse(a.updateTimeIso) - Date.parse(b.updateTimeIso));
    if (field === 'createdTime')
      return (
        sign *
        (Date.parse(a.createTimeIso || a.updateTimeIso) - Date.parse(b.createTimeIso || b.updateTimeIso))
      );
    if (a.bookKey !== b.bookKey)
      return (
        collator.compare(
          books.get(a.bookKey)?.title ?? a.bookKey,
          books.get(b.bookKey)?.title ?? b.bookKey,
        ) || a.bookKey.localeCompare(b.bookKey)
      );
    const pdf = books.get(a.bookKey)?.format === 'pdf';
    return (
      sign *
      ((pdf ? (extractPdfPageNumber(a.cfi) ?? 0) - (extractPdfPageNumber(b.cfi) ?? 0) : 0) ||
        collator.compare(a.cfi, b.cfi))
    );
  });
}
