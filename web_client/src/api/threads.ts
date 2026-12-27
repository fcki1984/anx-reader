import type { CloudNote } from './types';

// Display two levels, preserving the actual reply chain for editing/undo.
export function threadRows(notes: CloudNote[]) {
  const ids = new Set(notes.map((n) => n.thoughtId).filter(Boolean));
  const links = new Map<string, CloudNote[]>();
  for (const n of notes)
    if (n.replyTo) {
      const list = links.get(n.replyTo) ?? [];
      list.push(n);
      links.set(n.replyTo, list);
    }
  const seen = new Set<string>();
  const result: { note: CloudNote; child: boolean; floor: number }[] = [];
  let floor = 0;
  const visit = (root: CloudNote) => {
    if (seen.has(root.noteKey)) return;
    floor++;
    const queue = [root];
    for (let i = 0; i < queue.length; i++) {
      const n = queue[i];
      if (seen.has(n.noteKey)) continue;
      seen.add(n.noteKey);
      result.push({ note: n, child: i > 0, floor });
      if (n.thoughtId) queue.push(...(links.get(n.thoughtId) ?? []));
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
