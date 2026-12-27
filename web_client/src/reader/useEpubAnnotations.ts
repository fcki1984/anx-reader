import { useSharedPreferences } from '../theme/sharedPreferences';
import { tocId } from './tocThought';
import { isIndependentNote } from './locators';
import { useEffect, useRef, type RefObject } from 'react';
import type { CloudNote } from '../api/types';
import type { FoliateBridge } from './foliateBridge';

// A bookmark has one anchor per book. Keep its rendering identity when
// the local pending key is replaced by the server's receipt.
const renderId = (note: CloudNote) => note.type === 'bookmark' ? 'bookmark:' + note.cfi : note.noteKey;

export function toFoliateAnnotations(items: CloudNote[]) {
  return items
    .filter((n) => !n.isDeleted && !n.isThought && n.cfi && !isIndependentNote(n.cfi))
    .map((n) => ({
      id: renderId(n),
      value: n.cfi,
      type: n.type,
      color: n.type === 'bookmark' ? '' : '#' + (n.color.replace(/^#/, '') || '66CCFF'),
      note: n.readerNote ?? '',
    }));
}

// Both readers observe the same book's notes, including unsent changes. Rendering
// does not create another write or need a second source of annotation IDs.
export function useEpubAnnotations(
  bridgeRef: RefObject<FoliateBridge | null>,
  ready: boolean,
  notes: CloudNote[],
) {
  const showCounts = useSharedPreferences('notes').values.showThoughtCounts !== false;
  const notesRef = useRef(notes);
  notesRef.current = notes;
  const rendered = useRef<CloudNote[]>([]);
  useEffect(() => {
    if (!ready || !bridgeRef.current) return;
    const bridge = bridgeRef.current;
    const counts: Record<string, number> = Object.create(null);
    const quotes: Record<string, string> = Object.create(null);
    const ids = new Set<string>();
    for (const n of notes) {
      if (n.isDeleted || !n.cfi || isIndependentNote(n.cfi)) continue;
      if (n.type !== 'bookmark' && n.readerNote?.trim() && !tocId(n.cfi)) {
        counts[n.cfi] = (counts[n.cfi] ?? 0) + 1;
        quotes[n.cfi] = n.content;
      }
      if (!n.isThought) ids.add(renderId(n));
    }
    for (const n of rendered.current)
      if (!n.isThought && !isIndependentNote(n.cfi) && !ids.has(renderId(n)))
        void bridge.removeAnnotation(n.cfi, renderId(n), n.type).catch(() => {});
    rendered.current = notes;
    void bridge.call('__anxThoughts', counts, quotes, showCounts).catch(() => {});
    void bridge.renderAnnotations(toFoliateAnnotations(notes)).catch(() => {});
  }, [bridgeRef, ready, notes, showCounts]);
  return notesRef;
}
