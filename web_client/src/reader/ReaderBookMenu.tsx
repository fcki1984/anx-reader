import { useEffect, useLayoutEffect, useRef, useState, type ReactNode } from 'react';
import { useQuery, useQueryClient } from '@tanstack/react-query';
import { Bookmark, BookmarkMinus, BookOpen, MoreVertical } from 'lucide-react';
import { api } from '../api/client';
import type { CloudBook, CloudNote } from '../api/types';
import { BookDetail } from '../components/ShelfDialogs';
import { root } from '../utils/shelf';
import { ReferenceDialog } from './ReferenceDialog';

type PageBookmark = {
  locate: () => Promise<CloudNote | undefined>;
  change: (note?: CloudNote) => void;
  busy: boolean;
};

const action =
  'flex min-h-12 items-center gap-3 rounded-xl px-3 text-left hover:bg-[var(--anx-surface-container)] disabled:opacity-50';

export function useReaderBookMenu(
  book: CloudBook,
  openNotes: () => void,
  bookmark?: PageBookmark,
  extra?: (close: () => void) => ReactNode,
) {
  const [view, setView] = useState<'menu' | 'details'>();
  const [receipt, setReceipt] = useState('');
  const trigger = useRef<HTMLButtonElement>(null);
  const restoreFocus = useRef(false);
  useLayoutEffect(() => {
    if (!view && restoreFocus.current) {
      restoreFocus.current = false;
      trigger.current?.focus({ preventScroll: true });
    }
  }, [view]);
  useEffect(() => {
    if (!receipt) return;
    const timeout = window.setTimeout(() => setReceipt(''), 4000);
    return () => window.clearTimeout(timeout);
  }, [receipt]);
  const close = () => setView(undefined);
  const done = (message: string) => {
    close();
    setReceipt(message);
  };
  const open = () => {
    restoreFocus.current = !!bookmark;
    setReceipt('');
    setView('menu');
  };
  return {
    open,
    dismiss: view && close,
    showReceipt: setReceipt,
    button: (
      <button
        type="button"
        ref={trigger}
        title="更多阅读操作"
        aria-label="更多阅读操作"
        aria-haspopup="dialog"
        aria-expanded={!!view}
        className="grid size-9 shrink-0 place-items-center rounded-full hover:bg-black/5"
        onClick={open}
      >
        <MoreVertical size={19} />
      </button>
    ),
    layer:
      view === 'menu' ? (
        <ReferenceDialog title="更多" onClose={close} guardReaderTouch>
          {extra?.(close)}
          {bookmark && <BookmarkAction {...bookmark} close={close} />}
          <button type="button" className={action} onClick={() => setView('details')}>
            <BookOpen size={18} />
            书籍详情
          </button>
        </ReferenceDialog>
      ) : view === 'details' ? (
        <ReaderDetails
          book={book}
          close={close}
          done={done}
          openNotes={() => {
            close();
            openNotes();
          }}
        />
      ) : (
        receipt && (
          // Never change the viewport height of a paginated book to show feedback.
          <div
            role="status"
            className="anx-panel pointer-events-none fixed inset-x-2 top-20 z-50 mx-auto w-fit max-w-[95vw] px-4 py-2 text-sm shadow-lg"
          >
            {receipt}
          </div>
        )
      ),
  };
}

// A page can change while the dialog is open, including during reflow.
// Never offer the previous page's action while checking the new range.
function BookmarkAction({ locate, change, busy, close }: PageBookmark & { close: () => void }) {
  const [result, setResult] = useState<{ note?: CloudNote } | 'failed'>();
  const [retry, setRetry] = useState(0);
  useLayoutEffect(() => {
    let live = true;
    setResult(undefined);
    void locate().then(
      (note) => { if (live) setResult({ note }); },
      () => { if (live) setResult('failed'); },
    );
    return () => { live = false; };
  }, [locate, retry]);
  if (result === 'failed') {
    return <button type="button" className={action} onClick={() => setRetry(retry + 1)}>
      <Bookmark size={18} />
      重试读取书签
    </button>;
  }
  return (
    <button
      type="button"
      className={action}
      disabled={!result || busy}
      onClick={() => {
        close();
        change(result?.note);
      }}
    >
      {result?.note ? <BookmarkMinus size={18} /> : <Bookmark size={18} />}
      {busy ? '正在保存书签…' : !result ? '正在读取书签…' : result.note ? '移除书签' : '添加书签'}
    </button>
  );
}

type DialogActions = { close: () => void; done: (message: string) => void };

function ReaderDetails({
  book,
  close,
  done,
  openNotes,
}: DialogActions & {
  book: CloudBook;
  openNotes: () => void;
}) {
  const client = useQueryClient();
  const books = useQuery({ queryKey: ['books', 'stats'], queryFn: () => api.listBooks({ sort: 'recent' }) });
  const groups = useQuery({ queryKey: ['groups'], queryFn: api.listGroups });
  const tags = useQuery({ queryKey: ['tags'], queryFn: api.listTags });
  return (
    <BookDetail
      book={book}
      books={books.data?.books ?? [book]}
      groups={(groups.data?.groups ?? []).filter((g) => g.groupKey !== root)}
      tags={tags.data?.tags ?? []}
      open={close}
      close={close}
      openNotes={openNotes}
      done={(message) => {
        done(message);
        for (const key of ['books', 'book', 'groups', 'tags', 'notes', 'statistics'])
          void client.invalidateQueries({ queryKey: [key] });
      }}
    />
  );
}
