import { useEffect, useState, useMemo } from 'react';
import { outbox } from '../api/client';
import type { CloudNote } from '../api/types';
import { outboxEvent, type Pending } from '../api/readingOutbox';

function localNote(w: Pending): CloudNote {
  const b = w.body!;
  const date = new Date(w.created).toISOString();
  const isThought = b.type === 'thought';
  return {
    noteKey: 'pending:' + w.id,
    pendingId: w.id,
    bookKey: w.key,
    cfi: String(b.cfi ?? ''),
    content: String(b.content ?? ''),
    chapter: String(b.chapter ?? ''),
    type: String(b.type),
    color: String(w.followUp?.color ?? b.color ?? '66CCFF'),
    readerNote: b.readerNote as string | undefined,
    referenceJson: b.referenceJson as string | undefined,
    isThought,
    isAiThought: isThought && b.isAi === true,
    thoughtId: isThought ? (b.clientThoughtId as string | undefined) : undefined,
    replyTo: b.replyTo as string | undefined,
    createTimeIso: date,
    updateTimeIso: date,
    isDeleted: false,
    hasConflict: false,
    serverSeq: 0,
    styleHlc: '',
    readerNoteHlc: '',
  };
}

export function overlayNotes(notes: CloudNote[], writes: Pending[], bookKey?: string) {
  let result = notes;
  for (const w of writes) {
    const removing = w.kind === 'delete' || (w.followUp && !w.followUp.color);
    if (w.kind === 'notes' && w.body) {
      if (bookKey && w.key !== bookKey) continue;
      const local = localNote(w);
      // The GET can race the POST receipt. A different thought at the same
      // anchor remains a separate floor, even when its text is identical.
      const saved = result.find(
        (n) =>
          n.bookKey === w.key &&
          n.cfi === local.cfi &&
          (local.isThought ? local.thoughtId && n.thoughtId === local.thoughtId : n.type === local.type),
      );
      if (!saved) {
        if (!removing) result = [...result, local];
      } else if (removing) result = result.filter((n) => n !== saved);
      else if (w.followUp?.color)
        result = result.map((n) => (n === saved ? { ...n, color: local.color, pendingId: w.id } : n));
      continue;
    }
    if (w.kind !== 'edit' && w.kind !== 'delete') continue;
    const original = result.find((n) => n.noteKey === w.key) ?? w.original;
    // Do not hide a newer remote version behind an obsolete local edit.
    if (!original || original.serverSeq !== w.base || (bookKey && original.bookKey !== bookKey)) continue;
    const branch = w.body?.branch as Record<string, number> | undefined;
    result = result.filter((n) => n.noteKey !== w.key && branch?.[n.noteKey] !== n.serverSeq);
    if (!removing)
      result.push({
        ...original,
        pendingId: w.id,
        updateTimeIso: new Date(w.created).toISOString(),
        color: String(w.followUp?.color ?? w.body?.color ?? original.color),
        referenceJson: w.body?.referenceJson === undefined
          ? original.referenceJson
          : w.body.referenceJson as string | null,
        readerNote: (w.body?.readerNote as string | undefined) ?? original.readerNote,
      });
  }
  return result;
}

function readPending() {
  try {
    return outbox
      .pending()
      .filter(
        (w) => (w.kind === 'notes' || w.kind === 'edit' || w.kind === 'delete') && !outbox.rejected.has(w.id),
      );
  } catch {
    return [];
  }
}

export function usePendingThoughts(notes: CloudNote[], bookKey?: string) {
  const [writes, setWrites] = useState(readPending);
  useEffect(() => {
    const refresh = () => setWrites(readPending());
    refresh();
    window.addEventListener('storage', refresh);
    window.addEventListener(outboxEvent, refresh);
    return () => {
      window.removeEventListener('storage', refresh);
      window.removeEventListener(outboxEvent, refresh);
    };
  }, []);
  return useMemo(() => overlayNotes(notes, writes, bookKey), [notes, writes, bookKey]);
}
