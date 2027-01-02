import { useEffect, useLayoutEffect, useMemo, useReducer } from 'react';
import { libraryStorageKey } from '../api/client';
import { cloudState } from '../api/cloudState';
import type { CloudBook } from '../api/types';
import { subscribeDrafts, useReadingDraft } from '../api/useReadingDraft';

type Book = Pick<CloudBook, 'bookKey' | 'fileSha256' | 'fileMd5'>;
export const draftVersion = (book?: Book) => book?.fileSha256 || book?.fileMd5 || '';

export type ThoughtAnchor = {
  cfi: string;
  chapter: string;
  quote: string;
  focusNoteKey?: string;
  // Old drafts were keyed by a parent ID. Recover their text without
  // creating a new parent link or overwriting another unfinished draft.
  legacyDraftId?: string;
};
type Fields = { text: string; chapter: string; quote: string; color?: string; referenceJson?: string };
type Kind = 'thought' | 'pdf-region';

function parseFields(raw: string): Fields | undefined {
  try {
    const data = JSON.parse(raw);
    if (
      typeof data?.text === 'string' &&
      typeof data.quote === 'string' &&
      typeof data.chapter === 'string' &&
      (data.referenceJson === undefined || typeof data.referenceJson === 'string') &&
      (data.color === undefined || typeof data.color === 'string')
    )
      return data;
  } catch {
    // A damaged record must not prevent reopening the others.
  }
}

// One atomic value per selection/reply, including the original (untranslated)
// quote. A late save can only clear the version it submitted.
export function useAnnotationDraft(
  bookKey: string,
  version: string,
  kind: Kind,
  cfi: string,
  initial: Fields,
  replyTo = '',
) {
  const [raw, write, clear] = useReadingDraft('annotation', bookKey, version, kind, cfi, replyTo);
  const fields = (raw && parseFields(raw)) || initial;
  function change(patch: Partial<Fields>) {
    const next = { ...fields, ...patch };
    write(kind === 'thought' && !next.text && !next.referenceJson ? '' : JSON.stringify(next));
  }
  return [fields, change, clear, !!raw] as const;
}

type Row = { key: string; text: string; anchor: ThoughtAnchor; kind: Kind };

function readDrafts(bookKey: string, version: string) {
  const rows: Row[] = [];
  for (const key of cloudState.keys()) {
    if (!key.startsWith('["draft.')) continue;
    try {
      const [name] = JSON.parse(key);
      if (libraryStorageKey(name) !== key) continue;
      const [type, book, sha, kind, cfi, replyTo] = JSON.parse(name.slice('draft.'.length));
      if (
        type !== 'annotation' ||
        book !== bookKey ||
        sha !== version ||
        (kind !== 'thought' && kind !== 'pdf-region') ||
        !cfi ||
        typeof cfi !== 'string' ||
        typeof replyTo !== 'string'
      )
        continue;
      const data = parseFields(cloudState.getItem(key) ?? '');
      if (!data) continue;
      const { chapter, quote, text } = data;
      rows.push({ key, text, kind, anchor: { cfi, chapter, quote, legacyDraftId: replyTo } });
    } catch {
      // A malformed key or a chat draft with a suffix is not an annotation.
    }
  }
  return rows;
}

// Mounted outside the composer. Opening a book or closing a draft reads the
// current edition's entries without moving reading progress.
export function AnnotationDrafts({
  book,
  onThought,
  onRegion,
  onPresenceChange,
}: {
  book: Book;
  onThought: (anchor: ThoughtAnchor) => void;
  onRegion?: (cfi: string) => void;
  onPresenceChange?: (visible: boolean) => void;
}) {
  const { bookKey } = book;
  const version = draftVersion(book);
  const [revision, refresh] = useReducer((n) => n + 1, 0);
  useEffect(
    () =>
      subscribeDrafts((keys) => {
        if (keys.some((key) => key.startsWith('["draft.'))) refresh();
      }),
    [],
  );
  const rows = useMemo(() => readDrafts(bookKey, version), [bookKey, version, revision]);
  const present = rows.length > 0;
  useLayoutEffect(() => {
    if (!present || !onPresenceChange) return;
    onPresenceChange(true);
    return () => onPresenceChange(false);
  }, [present, onPresenceChange]);
  if (!present) return null;
  return (
    // Both hosted readers already put the list in a floating container.
    // Keep a narrow EPUB's Back button clear when Web controls reappear.
    <div
      style={onPresenceChange ? { position: 'static' } : undefined}
      className="anx-reader-drafts shrink-0 bg-[var(--anx-primary-container)] px-3 text-sm text-[var(--anx-on-primary-container)]"
    >
      <div className="flex max-h-[28dvh] flex-col overflow-y-auto">
        {rows.map(({ key, text, kind, anchor }) => (
          <button
            type="button"
            key={key}
            className="max-w-full shrink-0 truncate py-2 text-left"
            onClick={() => (kind === 'pdf-region' ? onRegion?.(anchor.cfi) : onThought(anchor))}
          >
            继续{kind === 'pdf-region' ? '框选' : '想法'}草稿 · {anchor.chapter}{' '}
            {text || anchor.quote}
          </button>
        ))}
      </div>
    </div>
  );
}
