import type { CloudNote } from './types';

export const passageKey = (n: CloudNote) => JSON.stringify([n.bookKey, n.cfi || n.noteKey]);

// Dart writes microseconds. Date.parse alone can tie two distinct writes.
// Use the immutable key as the final tie-breaker, even after an edit.
function created(n: CloudNote) {
  const iso = n.createTimeIso || n.updateTimeIso;
  const fraction = iso?.match(/\.(\d{4,})/)?.[1] ?? '';
  return (Date.parse(iso) || 0) * 1000 + Number(fraction.padEnd(6, '0').slice(3, 6));
}

// Sort one passage, matching orderPassageMessages on the server. Legacy
// timestamps can be date-only. Resolve tied predecessors as a chain, since
// pairwise comparisons of direct relatives would not be transitive.
export function orderMessages(messages: CloudNote[]) {
  const rows = messages.map(note => ({ note, time: created(note) }))
    .sort((a, b) => a.time - b.time ||
      (a.note.noteKey < b.note.noteKey ? -1 : a.note.noteKey > b.note.noteKey ? 1 : 0));
  const byId = new Map<string, number | undefined>();
  rows.forEach(({ note, time }, index) => {
    if (!note.thoughtId) return;
    const key = time + ':' + note.thoughtId;
    // Duplicated IDs cannot identify a unique predecessor.
    byId.set(key, byId.has(key) ? undefined : index);
  });
  const seen = new Set<number>();
  const ordered: CloudNote[] = [];
  for (let start = 0; start < rows.length; start++) {
    if (seen.has(start)) continue;
    const chain: CloudNote[] = [];
    let index: number | undefined = start;
    // No recursion or loss of rows on broken links, cycles or very long chains.
    while (index !== undefined && !seen.has(index)) {
      seen.add(index);
      const { note, time }: (typeof rows)[number] = rows[index];
      chain.push(note);
      index = note.replyTo ? byId.get(time + ':' + note.replyTo) : undefined;
    }
    while (chain.length) ordered.push(chain.pop()!);
  }
  return ordered;
}

export function passageMessages(notes: CloudNote[], book: string, cfi: string) {
  return orderMessages(notes.filter(n => n.isThought && n.bookKey === book && n.cfi === cfi && !n.isDeleted));
}
