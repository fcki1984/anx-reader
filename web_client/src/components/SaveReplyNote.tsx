import { useState } from 'react';
import { useQuery, useQueryClient } from '@tanstack/react-query';
import { api, libraryStorageKey, outbox } from '../api/client';
import type { AiChatMessage, AiCitation, CloudNote } from '../api/types';
import { ReferenceDialog } from '../reader/ReferenceDialog';
import { markColors, useReadingMarks } from '../reader/useReadingMarks';

export function quotedMark(bookKey: string, quote: AiCitation | undefined, notes: CloudNote[]) {
  if (!quote?.locator || !quote.excerpt || quote.bookKey !== bookKey) return;
  const exact = notes.filter(
    (n) =>
      n.bookKey === bookKey &&
      n.cfi === quote.locator &&
      !n.isDeleted &&
      (n.type === 'highlight' || n.type === 'underline'),
  );
  if (exact.length !== 1) return;
  const n = exact[0];
  if (
    !n.hasConflict &&
    !n.pendingId &&
    !n.isThought &&
    n.serverSeq > 0 &&
    n.content.trim() === quote.excerpt.trim()
  )
    return n;
}

type Book = { bookKey: string; title: string; isDeleted?: boolean };

export function SaveReplyNote({
  message,
  book,
  disabled,
}: {
  message: AiChatMessage;
  book?: Book;
  disabled: boolean;
}) {
  const [open, setOpen] = useState(false);
  const [status, setStatus] = useState('');
  if (!book || book.isDeleted || message.role !== 'assistant' || !message.content.trim() || message.internal)
    return null;
  return (
    <div className="my-1 flex flex-wrap items-center justify-end gap-2 whitespace-normal text-xs">
      {status && <span role="status">{status}</span>}
      <button
        type="button"
        className="py-1 text-[var(--anx-primary)] disabled:opacity-50"
        disabled={disabled}
        onClick={() => {
          setOpen(true);
          setStatus('');
        }}
      >
        存为笔记
      </button>
      {open && (
        <Editor
          key={JSON.stringify([book.bookKey, message.id])}
          message={message}
          book={book}
          disabled={disabled}
          close={(result) => {
            setStatus(result ?? '');
            setOpen(false);
          }}
        />
      )}
    </div>
  );
}

function Editor({
  message,
  book,
  disabled,
  close,
}: {
  message: AiChatMessage;
  book: Book;
  disabled: boolean;
  close: (status?: string) => void;
}) {
  const client = useQueryClient();
  const [library] = useState(() => libraryStorageKey('save-reply'));
  const { bookKey, title } = book;
  // Only the selection sent in this turn can identify a target. A later
  // selection, search hit, another book or the current page is not evidence.
  const source = message.quotedSelection ? message.citations?.[0] : undefined;
  const quote = source?.bookKey === bookKey && source.locator ? source : undefined;
  const query = useQuery({
    queryKey: ['bookNotes', bookKey],
    queryFn: () => api.listBookNotes(bookKey),
    enabled: !!quote,
    refetchOnMount: 'always',
  });
  const eligible = quotedMark(bookKey, quote, query.data?.notes ?? []);
  const [append, setAppend] = useState<CloudNote>();
  const [body, setBody] = useState(message.content.trim());
  const [excerpt, setExcerpt] = useState(quote?.excerpt || title);
  const marks = useReadingMarks();
  const [chosenColor, setColor] = useState<string>();
  const color = chosenColor ?? marks.color;
  const [busy, setBusy] = useState(false);
  const [error, setError] = useState('');
  const stale = append && (append.noteKey !== eligible?.noteKey || append.serverSeq !== eligible.serverSeq);
  async function save() {
    if (busy || disabled || stale || !body.trim() || library !== libraryStorageKey('save-reply')) return;
    setBusy(true);
    setError('');
    try {
      if (append) {
        const latest = quotedMark(
          bookKey,
          quote,
          (await query.refetch({ throwOnError: true })).data?.notes ?? [],
        );
        if (library !== libraryStorageKey('save-reply')) return;
        if (
          !latest ||
          latest.noteKey !== append.noteKey ||
          latest.serverSeq !== append.serverSeq ||
          outbox.pending().some((w) => w.key === append.noteKey)
        ) {
          setError('原标注已变更或有待同步修改，请核对后重试，或另存新笔记。');
          return;
        }
      }
      const id = await outbox.saveWithId(
        append
          ? {
              kind: 'edit',
              key: append.noteKey,
              original: append,
              base: append.serverSeq,
              body: {
                bookKey,
                readerNote: [append.readerNote?.trim(), body.trim()].filter(Boolean).join('\n\n---\n'),
              },
            }
          : {
              kind: 'notes',
              key: bookKey,
              body: {
                type: 'highlight',
                cfi: 'ai-note:' + Date.now(),
                color,
                chapter: quote?.chapter ?? '',
                content: excerpt.trim() || title,
                readerNote: body.trim(),
              },
            },
      );
      if (library !== libraryStorageKey('save-reply')) return;
      await outbox.flush();
      if (library !== libraryStorageKey('save-reply')) return;
      for (const key of ['notes', 'bookNotes', 'books']) void client.invalidateQueries({ queryKey: [key] });
      close(
        outbox.rejected.has(id)
          ? '云端未接受修改，请在待同步记录中核对。'
          : outbox.pending().some((w) => w.id === id)
            ? '本机已保存，待同步'
            : append
              ? '已追加到标注'
              : '已保存笔记',
      );
    } catch {
      setError('未能确认保存，请先检查待同步记录。输入已保留。');
    } finally {
      setBusy(false);
    }
  }
  return (
    <ReferenceDialog
      title="存为读书笔记"
      onClose={() => {
        if (!busy) close();
      }}
    >
      <form
        className="grid min-w-0 gap-3 overflow-y-auto p-1"
        onSubmit={(e) => {
          e.preventDefault();
          void save();
        }}
      >
        <strong className="[overflow-wrap:anywhere]">
          《{title}》{quote?.chapter && ' · ' + quote.chapter}
        </strong>
        <fieldset disabled={busy || disabled} className="grid min-w-0 gap-3">
          {(eligible || append) && (
            <label className="flex items-center gap-2">
              <input
                type="checkbox"
                checked={!!append}
                onChange={(e) => {
                  setError('');
                  setAppend(e.target.checked ? eligible : undefined);
                }}
              />
              追加到本轮选文的原标注
            </label>
          )}
          {append ? (
            <blockquote className="max-h-32 overflow-auto whitespace-pre-wrap rounded-lg border p-2 [overflow-wrap:anywhere]">
              {append.content}
              {append.readerNote && '\n\n' + append.readerNote}
            </blockquote>
          ) : (
            <>
              <small>新建独立笔记，不加入书中讨论。</small>
              <label className="grid gap-1">
                摘录
                <textarea
                  rows={2}
                  className="min-w-0 rounded-lg border bg-transparent p-2"
                  value={excerpt}
                  onChange={(e) => setExcerpt(e.target.value)}
                />
              </label>
              <div className="flex flex-wrap gap-2">
                {markColors(color).map((c) => (
                  <button
                    type="button"
                    key={c.hex}
                    aria-label={c.label}
                    title={c.label}
                    aria-pressed={color === c.hex}
                    className="size-7 rounded-full text-black"
                    style={{ backgroundColor: '#' + c.hex }}
                    onClick={() => setColor(c.hex)}
                  >
                    {color === c.hex ? '✓' : ''}
                  </button>
                ))}
              </div>
            </>
          )}
          <label className="grid gap-1">
            笔记正文
            <textarea
              required
              rows={7}
              className="min-w-0 rounded-lg border bg-transparent p-2"
              value={body}
              onChange={(e) => setBody(e.target.value)}
            />
          </label>
          {(stale || error) && (
            <small role="alert">{stale ? '原标注已变更，请取消追加或重新打开。' : error}</small>
          )}
          <div className="flex justify-end gap-4">
            <button type="button" onClick={() => close()}>
              取消
            </button>
            <button
              type="submit"
              className="rounded-xl bg-[var(--anx-primary)] px-4 py-2 text-[var(--anx-on-primary)] disabled:opacity-50"
              disabled={!!stale || !body.trim()}
            >
              {busy ? '正在保存…' : append ? '确认追加' : '保存'}
            </button>
          </div>
        </fieldset>
      </form>
    </ReferenceDialog>
  );
}
