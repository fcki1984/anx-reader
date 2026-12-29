import { useEffect, useMemo, useState } from 'react';
import { outbox } from '../api/client';
import type { CloudNote } from '../api/types';
import { outboxEvent, type Pending } from '../api/readingOutbox';

// Only preview a reversible edit of an existing discussion. Never invent
// a saved note or shadow a newer cloud row with an unconfirmed version.
export function overlayNotes(notes: CloudNote[], writes: Pending[], bookKey?: string) {
  let result = notes;
  for (const w of writes) {
    if (!w.notBefore || (w.kind !== 'edit' && w.kind !== 'delete')) continue;
    const original = result.find((n) => n.noteKey === w.key);
    if (!original || original.serverSeq !== w.base || (bookKey && original.bookKey !== bookKey)) continue;
    const branch = w.body?.branch as Record<string, number> | undefined;
    result = result.filter((n) => n.noteKey !== w.key && branch?.[n.noteKey] !== n.serverSeq);
    if (w.kind === 'edit')
      result.push({
        ...original,
        pendingId: w.id,
        color: String(w.body?.color ?? original.color),
        referenceJson:
          w.body?.referenceJson === undefined
            ? original.referenceJson
            : (w.body.referenceJson as string | null),
        readerNote: (w.body?.readerNote as string | undefined) ?? original.readerNote,
      });
  }
  return result;
}

export function usePendingThoughts(notes: CloudNote[], bookKey?: string) {
  const [writes, setWrites] = useState(() => outbox.pending());
  useEffect(() => {
    const refresh = () => setWrites(outbox.pending());
    refresh();
    window.addEventListener(outboxEvent, refresh);
    return () => window.removeEventListener(outboxEvent, refresh);
  }, []);
  return useMemo(() => overlayNotes(notes, writes, bookKey), [notes, writes, bookKey]);
}
