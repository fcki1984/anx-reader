import { orderMessages, passageKey } from '../api/threads';
import type { CloudBook, CloudNote } from '../api/types';
import { decodePdfRegionAnchor, extractPdfPageNumber } from '../reader/locators';

export const categories = {
  all: '全部笔记',
  highlights: '纯划线',
  thoughts: '含想法',
  regions: 'PDF 区域批注',
  bookmarks: '书签',
  conflicts: '版本冲突',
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

// Keep the first match's position in the user's sort. Search and bulk
// selection act on matches only. Opening a result loads the full passage.
export function discussionRows(matched: CloudNote[], all = matched, query = '') {
  const q = query.trim().toLowerCase();
  const totals = new Map<string, number>();
  for (const n of all) if (n.isThought && !n.isDeleted) {
    const key = passageKey(n);
    totals.set(key, (totals.get(key) ?? 0) + 1);
  }
  const rows: { note: CloudNote; messages: CloudNote[]; total: number; hits: CloudNote[] }[] = [];
  const groups = new Map<string, CloudNote[]>();
  for (const note of matched) {
    if (note.isDeleted) continue;
    const key = passageKey(note);
    const group = note.isThought && groups.get(key);
    if (group) group.push(note);
    else {
      const messages = [note];
      if (note.isThought) groups.set(key, messages);
      rows.push({ note, messages, total: note.isThought ? totals.get(key) ?? 1 : 1, hits: [] });
    }
  }
  for (const row of rows) {
    if (!row.note.isThought) continue;
    row.messages = orderMessages(row.messages);
    if (q) row.hits = row.messages.filter(n =>
      [n.readerNote, ...(n.conflictHeads ?? []).map(h => h.text)].some(t => t?.toLowerCase().includes(q)));
    row.note = row.hits[0] ?? row.messages.at(-1)!;
  }
  return rows;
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
