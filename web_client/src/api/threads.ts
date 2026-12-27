import type { CloudNote } from './types';

export interface ThreadRow {
  note: CloudNote;
  child: boolean;
  floor: number;
  number: string;
  rootKey: string;
  replyCount: number;
  target?: { noteKey: string; number: string };
}

// Callers supply one passage, in creation order. Keep the actual reply chain
// for editing/undo but number the entire floor chronologically, as on native.
export function threadRows(notes: CloudNote[]) {
  const ids = new Set(notes.map((n) => n.thoughtId).filter(Boolean));
  const order = new Map(notes.map((n, i) => [n, i]));
  const links = new Map<string, CloudNote[]>();
  for (const n of notes)
    if (n.replyTo) {
      const list = links.get(n.replyTo) ?? [];
      list.push(n);
      links.set(n.replyTo, list);
    }
  const seen = new Set<string>();
  const result: ThreadRow[] = [];
  let floor = 0;
  const visit = (root: CloudNote) => {
    if (seen.has(root.noteKey)) return;
    floor++;
    const queue = [root],
      replies: CloudNote[] = [];
    for (const n of queue) {
      if (seen.has(n.noteKey)) continue;
      seen.add(n.noteKey);
      if (n !== root) replies.push(n);
      if (n.thoughtId) queue.push(...(links.get(n.thoughtId) ?? []));
    }
    replies.sort((a, b) => order.get(a)! - order.get(b)!);
    result.push({
      note: root,
      child: false,
      floor,
      number: String(floor),
      rootKey: root.noteKey,
      replyCount: replies.length,
    });
    const children = replies.map((note, i) => ({
      note,
      child: true,
      floor,
      number: floor + '-' + (i + 1),
      rootKey: root.noteKey,
      replyCount: 0,
    }));
    const byId = new Map(children.map((row) => [row.note.thoughtId, row]));
    for (const row of children) {
      const target = row.note.replyTo && byId.get(row.note.replyTo);
      result.push(
        target && target !== row
          ? { ...row, target: { noteKey: target.note.noteKey, number: target.number } }
          : row,
      );
    }
  };
  notes.filter((n) => !n.replyTo || !ids.has(n.replyTo)).forEach(visit);
  notes.forEach(visit); // An orphaned or cyclic legacy thread stays readable.
  return result;
}

export function branchOf(key: string, notes: CloudNote[]) {
  const root = notes.find((n) => n.noteKey === key);
  if (!root?.isThought) return;
  const remaining = new Set(
    notes.filter(
      (n) => !n.isDeleted && n.isThought && n.bookKey === root.bookKey && n.cfi === root.cfi && n !== root,
    ),
  );
  const branch: Record<string, number> = {};
  const queue = [root];
  for (const parent of queue) {
    if (!parent.thoughtId) continue;
    for (const n of remaining)
      if (n.replyTo === parent.thoughtId) {
        remaining.delete(n);
        branch[n.noteKey] = n.serverSeq;
        queue.push(n);
      }
  }
  return branch;
}
