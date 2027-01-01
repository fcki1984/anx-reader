import { useState } from 'react';
import { useParams } from 'react-router-dom';
import { useQuery } from '@tanstack/react-query';
import { X } from 'lucide-react';
import { api } from '../api/client';
import type { CloudBook } from '../api/types';
import {
  uniqueSource,
  validSourceAnchor,
  matchesSource,
  notePassage,
  stagedPassages,
  type NoteReference,
} from './noteReference';
import { availableEpub } from './referencePosition';
import { ReferenceDialog } from './ReferenceDialog';
import { usePendingThoughts } from './usePendingThoughts';
import { onDemand } from '../components/onDemand';

const CitationBook = onDemand(() => import('./CitationBook').then((m) => m.default), 'PDF 原页');

export type OpenReference = (book: CloudBook, passage: NoteReference) => void;

function label(p: NoteReference) {
  return [p.bookTitle, p.chapter].filter(Boolean).join(' · ');
}

export function ThoughtReference({ passage, onOpen }: { passage: NoteReference; onOpen?: OpenReference }) {
  const { bookKey } = useParams();
  const [preview, setPreview] = useState(false);
  const [pdf, setPdf] = useState<CloudBook>();
  const [busy, setBusy] = useState(false);
  const [error, setError] = useState('');
  async function open(button: HTMLButtonElement) {
    setBusy(true);
    setError('');
    try {
      // A legacy path key may have acquired a content-based key on import.
      const key = passage.bookKey.startsWith('path:')
        ? uniqueSource(passage, (await api.listBooks()).books)?.bookKey
        : passage.bookKey;
      if (!key || !button.isConnected) throw Error();
      const current = await api.getBook(key);
      if (!matchesSource(passage, current)) throw Error();
      if (!button.isConnected) return;
      if (availableEpub(current)) {
        setPreview(false);
        onOpen?.(current, passage);
      } else setPdf(current);
    } catch {
      setError('原件缺失、版本不符或暂时无法访问，仍可查看保存的选文。');
    } finally {
      setBusy(false);
    }
  }
  return (
    <>
      <button
        type="button"
        className="my-1 block w-full rounded-lg border p-2 text-left text-xs"
        onClick={() => {
          setError('');
          setPreview(true);
        }}
      >
        <strong className="block truncate text-[var(--anx-primary)]">出处 · {label(passage)}</strong>
        <span className="line-clamp-2">{passage.content}</span>
      </button>
      {preview && (
        <ReferenceDialog
          title="出处预览"
          onClose={() => {
            setPdf(undefined);
            setPreview(false);
          }}
        >
          <strong>{label(passage)}</strong>
          <blockquote className="my-3 overflow-auto whitespace-pre-wrap break-words leading-relaxed">
            {passage.content}
          </blockquote>
          {error && <p role="alert">{error}</p>}
          {pdf ? (
            <CitationBook
              pdfOnly
              sha={pdf.fileSha256 || undefined}
              citation={{ bookKey: pdf.bookKey, locator: passage.cfi, chapter: passage.chapter, excerpt: passage.content }}
              onRead={bookKey === pdf.bookKey && onOpen ? (cfi, current) => {
                setPdf(undefined);
                setPreview(false);
                onOpen(current, { ...passage, cfi });
              } : undefined}
            />
          ) : (
            onOpen && (
              <button
                type="button"
                disabled={busy}
                className="self-end p-2 text-[var(--anx-primary)]"
                onClick={(e) => void open(e.currentTarget)}
              >
                在参考窗打开原书
              </button>
            )
          )}
        </ReferenceDialog>
      )}
    </>
  );
}

export function PassagePicker({
  bookKey,
  cfi,
  onChoose,
  onClose,
}: {
  bookKey: string;
  cfi: string;
  onChoose: (passage: NoteReference) => void;
  onClose: () => void;
}) {
  const [query, setQuery] = useState('');
  const [staged, setStaged] = useState(() => [...stagedPassages()]);
  const books = useQuery({ queryKey: ['books', 'lookup'], queryFn: () => api.listBooks() });
  const all = useQuery({ queryKey: ['notes', 'all'], queryFn: () => api.listAllNotes() });
  const notes = usePendingThoughts(all.data?.notes ?? []);
  const byKey = new Map(books.data?.books.map((book) => [book.bookKey, book]));
  const seen = new Set([JSON.stringify([bookKey, cfi])]);
  const matches = [
    ...staged,
    ...notes.flatMap((note) => {
      const book = byKey.get(note.bookKey);
      return book &&
        !note.isDeleted &&
        !note.isAiThought &&
        note.type !== 'bookmark' &&
        note.content.trim() &&
        validSourceAnchor(book, note.cfi)
        ? [notePassage(book, note)]
        : [];
    }),
  ].filter((p) => {
    const key = JSON.stringify([p.bookKey, p.cfi]);
    if (seen.has(key)) return false;
    seen.add(key);
    return (label(p) + ' ' + p.author + ' ' + p.content).toLowerCase().includes(query.trim().toLowerCase());
  });
  return (
    <ReferenceDialog title="添加出处" onClose={onClose}>
      <p>可选暂存的原文或已有笔记的选文。暂存内容在刷新页面后清空。</p>
      <input
        className="my-2 rounded-xl border p-2"
        placeholder="查找书名、作者或选文"
        value={query}
        onKeyDown={(e) => {
          if (e.key === 'Enter' && !e.nativeEvent.isComposing) e.preventDefault();
        }}
        onChange={(e) => setQuery(e.target.value)}
      />
      <div className="overflow-auto">
        {matches.map((p) => (
          <div key={JSON.stringify([p.bookKey, p.cfi])} className="flex items-center border-b">
            <button type="button" className="min-w-0 flex-1 p-2 text-left" onClick={() => onChoose(p)}>
              <span className="line-clamp-3">{p.content}</span>
              <small>
                {staged.includes(p) && '暂存 · '}
                {label(p)}
              </small>
            </button>
            {staged.includes(p) && (
              <button
                type="button"
                className="p-3"
                aria-label="移除暂存"
                onClick={() => {
                  const list = stagedPassages(),
                    index = list.indexOf(p);
                  if (index >= 0) list.splice(index, 1);
                  setStaged([...list]);
                }}
              >
                <X size={16} />
              </button>
            )}
          </div>
        ))}
        {books.isError || all.isError
          ? '暂时无法读取已有笔记。'
          : books.isLoading || all.isLoading
            ? '正在查找…'
            : !matches.length && '暂无其他匹配的选文。'}
      </div>
    </ReferenceDialog>
  );
}
