import { useRef, useState } from 'react';
import { ArrowLeft, ArrowRight, Settings2 } from 'lucide-react';
import type { CloudBook } from '../api/types';
import { useMedia } from '../theme/useMedia';
import { pageLabel, shelfPercent, shelfProgressLabel, shelfViews, type ShelfView } from '../utils/shelf';
import { ShelfCover, formatDuration } from './BookCard';

export function RecentBooks({
  books,
  view,
  display,
  onRead,
  onSettings,
}: {
  books: CloudBook[];
  view: ShelfView;
  display: Record<string, unknown>;
  onRead: (book: CloudBook) => void;
  onSettings?: () => void;
}) {
  const desktop = useMedia('(min-width: 1000px)');
  const phone = useMedia('(max-width: 600px)');
  const columns = phone ? 1 : desktop ? 3 : 2;
  const strip = useRef<HTMLDivElement>(null);
  const [offset, setOffset] = useState(0);
  const count = Math.ceil(books.length / columns);
  const page = Math.min(count - 1, offset);
  const first = Math.max(0, page - 2);
  const end = Math.min(count, page + 3);
  const move = (direction: number) => {
    const node = strip.current!;
    node.scrollTo({ left: (page + direction) * node.clientWidth });
  };
  return (
    <section
      aria-label={'最近阅读 · ' + shelfViews[view]}
      className="mb-4 border-b border-[var(--anx-outline-variant)] pb-3"
    >
      <header className="flex items-center justify-between">
        <h2 className="py-2 font-semibold">最近阅读</h2>
        <div className="flex items-center text-xs">
          {onSettings && (
            <button
              type="button"
              className="inline-flex min-h-11 items-center gap-1 px-2"
              aria-label="设置最近阅读数量"
              title="设置最近阅读数量"
              onClick={onSettings}
            >
              {books.length} 本 <Settings2 size={16} />
            </button>
          )}
          {count > 1 && (
            <>
              <button
                type="button"
                className="p-3 disabled:opacity-40"
                aria-label="向前浏览最近阅读"
                disabled={page === 0}
                onClick={() => move(-1)}
              >
                <ArrowLeft size={18} />
              </button>
              <span aria-live="polite">
                {page + 1} / {count}
              </span>
              <button
                type="button"
                className="p-3 disabled:opacity-40"
                aria-label="向后浏览最近阅读"
                disabled={page === count - 1}
                onClick={() => move(1)}
              >
                <ArrowRight size={18} />
              </button>
            </>
          )}
        </div>
      </header>
      <div
        ref={strip}
        className="flex snap-x snap-proximity overflow-x-auto overscroll-x-contain pb-2 [overflow-anchor:none]"
        onScroll={({ currentTarget: node }) => {
          if (node.clientWidth) setOffset(Math.round(node.scrollLeft / node.clientWidth));
        }}
      >
        {/* Keep the full scroll range without mounting one node per book. */}
        <div aria-hidden className="shrink-0" style={{ width: first * 100 + '%' }} />
        {Array.from({ length: end - first }, (_, i) => first + i).map((index) => (
          <div
            key={index}
            className="grid w-full shrink-0 snap-start gap-3"
            style={{ gridTemplateColumns: 'repeat(' + columns + ', minmax(0, 1fr))' }}
          >
            {books.slice(index * columns, (index + 1) * columns).map((book) => (
              <button
                type="button"
                key={book.bookKey}
                data-recent-book={book.bookKey}
                className="anx-panel flex min-w-0 items-center gap-3 p-3 text-left"
                aria-label={'立即续读《' + book.title + '》'}
                onClick={() => onRead(book)}
              >
                <span className="h-[4.75rem] w-[3.375rem] shrink-0 overflow-hidden rounded-md">
                  <ShelfCover book={book} small display={display} />
                </span>
                <span className="min-w-0 flex-1">
                  <strong className="block truncate text-sm" title={book.title}>
                    {book.title}
                  </strong>
                  <span className="my-1 block truncate text-xs opacity-70">
                    {pageLabel(book)}
                    {formatDuration(book.totalReadingSeconds)}
                  </span>
                  <span className="flex items-center gap-2 text-xs text-[var(--anx-primary)]">
                    <span className="h-1 flex-1 overflow-hidden rounded-full bg-[var(--anx-outline-variant)]">
                      <span
                        className="block h-full bg-[var(--anx-primary)]"
                        style={{ width: shelfPercent(book) + '%' }}
                      />
                    </span>
                    {book.readingPercentage > 0 && '已读 '}
                    {shelfProgressLabel(book)}
                  </span>
                </span>
              </button>
            ))}
          </div>
        ))}
        <div aria-hidden className="shrink-0" style={{ width: (count - end) * 100 + '%' }} />
      </div>
    </section>
  );
}
