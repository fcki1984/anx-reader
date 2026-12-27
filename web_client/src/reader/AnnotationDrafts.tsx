import { useEffect, useState } from 'react';
import { libraryStorageKey } from '../api/client';
import { storageWarning } from '../api/readingOutbox';
import type { CloudBook } from '../api/types';
import { useReadingDraft } from '../api/useReadingDraft';

type Book = Pick<CloudBook, 'bookKey' | 'fileSha256' | 'fileMd5'>;
export const draftVersion = (book?: Book) => book?.fileSha256 || book?.fileMd5 || '';

export type ThoughtAnchor = {
  cfi: string;
  chapter: string;
  quote: string;
  replyTo?: string;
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
// quote. Use the same compare-before-clear as other offline composers.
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

type Row = { key: string; raw: string; text: string; anchor?: ThoughtAnchor; kind: Kind };

function readDrafts(bookKey: string, version: string) {
  const rows: Row[] = [];
  try {
    for (const key of Object.keys(localStorage)) {
      if (!key.startsWith('["draft.')) continue;
      try {
        const [name] = JSON.parse(key);
        if (libraryStorageKey(name) !== key) continue;
        const parts = JSON.parse(name.slice('draft.'.length));
        if (parts[1] !== bookKey) continue;
        const raw = localStorage.getItem(key);
        if (!raw) continue;
        if (parts[0] === 'thought' || parts[0] === 'pdf-region') {
          // Older drafts had neither a file version nor a quote. Preserve the
          // text for manual recovery without attaching it to a different file.
          rows.push({ key, raw, text: raw, kind: parts[0] });
          continue;
        }
        const [type, , sha, kind, cfi, replyTo] = parts;
        if (type !== 'annotation' || sha !== version || (kind !== 'thought' && kind !== 'pdf-region'))
          continue;
        const data = parseFields(raw);
        if (!data || !cfi || typeof cfi !== 'string' || typeof replyTo !== 'string') continue;
        const { chapter, quote, text } = data;
        rows.push({ key, raw, text, kind, anchor: { cfi, chapter, quote, replyTo } });
      } catch {
        // Ignore invalid storage keys.
      }
    }
  } catch {
    // Storage can be disabled. Editing will still show the usual warning.
  }
  return rows;
}

// Mounted outside the composer. Opening a book or closing a draft reads the
// local entries, without scanning storage on every keystroke or moving progress.
export function AnnotationDrafts({
  book,
  onThought,
  onRegion,
}: {
  book: Book;
  onThought: (anchor: ThoughtAnchor) => void;
  onRegion?: (cfi: string) => void;
}) {
  const { bookKey } = book;
  const version = draftVersion(book);
  const [rows, setRows] = useState(() => readDrafts(bookKey, version));
  useEffect(() => {
    const refresh = (e: StorageEvent) => {
      if (!e.key || e.key.startsWith('["draft.')) setRows(readDrafts(bookKey, version));
    };
    window.addEventListener('storage', refresh);
    return () => window.removeEventListener('storage', refresh);
  }, [bookKey, version]);
  if (!rows.length) return null;
  return (
    <div className="anx-reader-drafts shrink-0 bg-[var(--anx-primary-container)] px-3 text-sm text-[var(--anx-on-primary-container)]">
      <div className="flex max-h-[28dvh] flex-col overflow-y-auto">
        {rows.map(({ key, raw, text, kind, anchor }) =>
          anchor ? (
            <button
              type="button"
              key={key}
              className="max-w-full shrink-0 truncate py-2 text-left"
              onClick={() => (kind === 'pdf-region' ? onRegion?.(anchor.cfi) : onThought(anchor))}
            >
              继续{kind === 'pdf-region' ? '框选' : anchor.replyTo ? '回复' : '想法'}草稿 · {anchor.chapter}{' '}
              {text || anchor.quote}
            </button>
          ) : (
            <details className="w-full shrink-0 py-2" key={key}>
              <summary className="cursor-pointer truncate">取回旧草稿 · {text}</summary>
              <p>旧稿未记录原件版本，请核对后复制文字。</p>
              <textarea className="w-full" readOnly value={text} onFocus={(e) => e.target.select()} />
              <button
                type="button"
                onClick={() => {
                  if (!window.confirm('丢弃这份旧草稿？')) return;
                  try {
                    if (localStorage.getItem(key) === raw) localStorage.removeItem(key);
                    setRows(readDrafts(bookKey, version));
                  } catch {
                    storageWarning();
                  }
                }}
              >
                丢弃旧草稿
              </button>
            </details>
          ),
        )}
      </div>
    </div>
  );
}
