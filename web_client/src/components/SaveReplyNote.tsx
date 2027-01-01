import { notify } from './Notifications';
import { useRef, useState, type ReactNode } from 'react';
import { useQuery, useQueryClient } from '@tanstack/react-query';
import { api, libraryStorageKey, outbox } from '../api/client';
import { cloudAvailable, connectionEpoch } from '../api/cloudConnection';
import { messageSelections } from '../api/selectionSource';
import type { AiChatMessage, AiCitation, ChatSelection, CloudNote } from '../api/types';
import { ReferenceDialog } from '../reader/ReferenceDialog';
import { markColors, useReadingMarks } from '../reader/useReadingMarks';

type Quote = Pick<AiCitation, 'bookKey' | 'locator' | 'chapter' | 'excerpt'>;

function replyQuote(message: AiChatMessage, bookKey: string): Quote | undefined {
  const source = message.selection;
  if (source) {
    if (source.bookKey !== bookKey || !source.text) return;
    return { bookKey, locator: source.locator, chapter: source.chapter, excerpt: source.text };
  }
  const first = message.citations?.[0];
  if (!first?.locator || first.bookKey !== bookKey || first.nativeRef) return;
  if (message.legacySelectionText) return { ...first, excerpt: message.legacySelectionText };
  if (message.quotedSelection) return first;
}

export function quotedMark(bookKey: string, quote: Quote | undefined, notes: CloudNote[]) {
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

type Book = { bookKey: string; title: string; isDeleted?: boolean; fileSha256?: string | null };

// A thought or an annotation has exactly one anchor. Never pick the first
// citation (or the current page) on behalf of a multi-passage question.
export function SavePassageAction({ message, disabled, children, save }: {
  message: AiChatMessage;
  disabled?: boolean;
  children: ReactNode;
  save: (source?: ChatSelection) => void;
}) {
  const [choosing, choose] = useState(false);
  const sources = messageSelections(message);
  return (
    <>
      <button type="button" className="flex items-center gap-1 py-1 text-[var(--anx-primary)] disabled:opacity-50"
        disabled={disabled} onClick={() => sources.length > 1 ? choose(true) : save(sources[0])}>
        {children}
      </button>
      {choosing && (
        <ReferenceDialog title="选择要保存到的原文" guardReaderTouch onClose={() => choose(false)}>
          <div className="grid gap-2 overflow-auto">
            {sources.map((source, i) => (
              <button type="button" key={i} className="rounded-lg border p-2 text-left"
                disabled={disabled} onClick={() => { choose(false); save(source); }}>
                <strong>选文 {i + 1}{source.chapter && ' · ' + source.chapter}</strong>
                <span className="block whitespace-pre-wrap [overflow-wrap:anywhere]">{source.text}</span>
              </button>
            ))}
          </div>
        </ReferenceDialog>
      )}
    </>
  );
}

export function SaveReplyNote({
  message,
  book,
  disabled,
}: {
  message: AiChatMessage;
  book?: Book;
  disabled: boolean;
}) {
  const [open, setOpen] = useState<{ selection?: ChatSelection }>();
  if (!book || book.isDeleted || message.role !== 'assistant' || !message.content.trim() || message.internal)
    return null;
  return (
    <>
      <SavePassageAction message={message} disabled={disabled} save={selection => setOpen({ selection })}>
        存为笔记
      </SavePassageAction>
      {open && (
        <Editor
          key={JSON.stringify([book.bookKey, message.id])}
          message={{ ...message, selection: open.selection }}
          book={book}
          disabled={disabled}
          close={(result) => {
            if (result) notify(result);
            setOpen(undefined);
          }}
        />
      )}
    </>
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
  // Metadata may refresh while the user is editing this reply.
  const [fileSha256] = useState(book.fileSha256 || undefined);
  // Only the selection sent in this turn can identify a target. A later
  // selection, search hit, another book or the current page is not evidence.
  const quote = replyQuote(message, bookKey);
  const oldEdition = !!message.selection && message.selection.fileSha256 !== fileSha256;
  const canCheckMark = !!quote?.locator && !!fileSha256 && !oldEdition;
  const query = useQuery({
    queryKey: ['bookNotes', bookKey],
    queryFn: () => api.listBookNotes(bookKey),
    enabled: canCheckMark,
    refetchOnMount: 'always',
  });
  const eligible = canCheckMark ? quotedMark(bookKey, quote, query.data?.notes ?? []) : undefined;
  const [append, setAppend] = useState<CloudNote>();
  const [body, setBody] = useState(message.content.trim());
  const [excerpt, setExcerpt] = useState(quote?.excerpt || title);
  const marks = useReadingMarks();
  const [chosenColor, setColor] = useState<string>();
  const color = chosenColor ?? marks.color;
  const [busy, setBusy] = useState(false);
  const submitting = useRef(false);
  const [error, setError] = useState('');
  const stale = append && (append.noteKey !== eligible?.noteKey || append.serverSeq !== eligible.serverSeq);
  async function save() {
    if (
      submitting.current ||
      disabled ||
      stale ||
      !body.trim() ||
      library !== libraryStorageKey('save-reply')
    )
      return;
    submitting.current = true;
    const epoch = connectionEpoch();
    const current = () =>
      epoch === connectionEpoch() && cloudAvailable() && library === libraryStorageKey('save-reply');
    setBusy(true);
    setError('');
    try {
      if (append) {
        const latest = quotedMark(
          bookKey,
          quote,
          (await query.refetch({ throwOnError: true })).data?.notes ?? [],
        );
        if (!current()) return;
        if (
          !latest ||
          latest.noteKey !== append.noteKey ||
          latest.serverSeq !== append.serverSeq ||
          outbox.pending().some((w) => w.key === append.noteKey)
        ) {
          setError('原标注已变更，请核对后重试，或另存新笔记。');
          return;
        }
      }
      await outbox.save(
        append
          ? {
              kind: 'edit',
              key: append.noteKey,
              original: append,
              base: append.serverSeq,
              body: {
                fileSha256,
                bookKey,
                appendSelection: { locator: quote!.locator, text: quote!.excerpt },
                readerNote: append.readerNote?.trim()
                  ? append.readerNote + '\n\n---\n' + body.trim()
                  : body.trim(),
              },
            }
          : {
              kind: 'notes',
              key: bookKey,
              body: {
                fileSha256,
                type: 'highlight',
                cfi: 'ai-note:' + Date.now(),
                color,
                chapter: quote?.chapter ?? '',
                content: excerpt.trim() ? excerpt : title,
                readerNote: body.trim(),
              },
            },
      );
      if (!current()) return;
      for (const key of ['notes', 'bookNotes', 'books']) void client.invalidateQueries({ queryKey: [key] });
      close(append ? '已追加到标注' : '已保存笔记');
    } catch {
      if (current()) setError('未能确认保存，请先核对云端笔记。');
    } finally {
      submitting.current = false;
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
          {oldEdition && (
            <small>原选文来自另一版本，不能追加到当前版本的标注。仍可另存独立笔记。</small>
          )}
          {!oldEdition && quote && !quote.locator && (
            <small>原选文没有可核对的位置，只能另存为独立笔记。</small>
          )}
          {(eligible || append) && !message.selection && (
            <small>旧对话未记录书籍版本，请核对原文和标注后再确认追加。</small>
          )}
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
