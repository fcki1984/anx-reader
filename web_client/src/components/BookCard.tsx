import { useState } from 'react';
import { BookOpen, MoreVertical, RotateCcw, Trash2 } from 'lucide-react';
import { bookCoverUrl } from '../api/client';
import type { CloudBook } from '../api/types';
import { pageLabel, shelfPercent } from '../utils/shelf';

export function formatDuration(seconds: number): string {
  if (!seconds || seconds <= 0) return '暂无时长记录';
  const hrs = Math.floor(seconds / 3600);
  const mins = Math.floor((seconds % 3600) / 60);
  if (hrs > 0) return hrs + '小时' + (mins ? mins + '分' : '');
  return mins > 0 ? mins + '分钟' : seconds + '秒';
}

type Display = Record<string, unknown>;
export function ShelfCover({
  book,
  small = false,
  display = {},
}: {
  book: CloudBook;
  small?: boolean;
  display?: Display;
}) {
  const [failed, setFailed] = useState('');
  const url = bookCoverUrl(book);
  return book.hasCover && failed !== url ? (
    <img
      draggable={false}
      src={url}
      alt={book.title}
      loading="lazy"
      onError={() => setFailed(url)}
      className={
        display.useOriginalCoverRatio ? 'h-full w-full object-contain' : 'h-full w-full object-cover'
      }
    />
  ) : (
    <span className="flex h-full flex-col items-center justify-center gap-2 bg-[var(--anx-primary-container)] px-2 text-center text-[var(--anx-on-primary-container)]">
      {display.showBookTitleOnDefaultCover !== false && (
        <span
          className={
            small ? 'line-clamp-1 text-[10px]' : 'line-clamp-2 text-sm font-medium [overflow-wrap:anywhere]'
          }
        >
          {book.title}
        </span>
      )}
      {!small && <BookOpen size={18} />}
      {display.showAuthorOnDefaultCover !== false && book.author && (
        <span className="line-clamp-1 max-w-full text-[10px] opacity-80">{book.author}</span>
      )}
    </span>
  );
}

export function FolderCover({ books, display }: { books: CloudBook[]; display: Display }) {
  const grid = display.bookshelfFolderStyle === 'grid2x2';
  return (
    <span
      aria-hidden="true"
      data-layout={grid ? 'grid2x2' : 'stacked'}
      className={
        'relative h-12 w-12 shrink-0 rounded-md bg-[var(--anx-surface)] ' +
        (grid ? 'grid grid-cols-2 grid-rows-2 gap-0.5 p-0.5' : 'block')
      }
    >
      {books.slice(0, grid ? 4 : 3).map((book, i) => (
        <span
          key={book.bookKey}
          className={'overflow-hidden rounded-sm border border-black/10 ' + (grid ? '' : 'absolute h-10 w-7')}
          style={grid ? undefined : { left: 3 + i * 7, top: 6 - i * 2, zIndex: 3 - i }}
        >
          <ShelfCover book={book} display={display} small />
        </span>
      ))}
    </span>
  );
}

interface BookCardProps {
  display?: Display;
  book: CloudBook;
  list?: boolean;
  onOpen: (book: CloudBook) => void;
  onShowDetail: (book: CloudBook) => void;
  onDelete?: (book: CloudBook) => void;
  onRestore?: (book: CloudBook) => void;
  selected?: boolean;
}

export function BookCard({
  book,
  display,
  list,
  selected,
  onOpen,
  onShowDetail,
  onDelete,
  onRestore,
}: BookCardProps) {
  const pct = shelfPercent(book);
  const manual = selected != null;
  const open = () => {
    if (!book.isDeleted) onOpen(book);
  };
  return (
    <article
      data-book={book.bookKey}
      draggable={!book.isDeleted && !manual}
      onDragStart={(e) => {
        e.dataTransfer.effectAllowed = 'move';
        e.dataTransfer.setData('application/x-anx-book', book.bookKey);
      }}
      className={
        'anx-card anx-panel relative flex min-w-0 overflow-hidden ' +
        (list ? 'items-center gap-3 p-2' : 'flex-col') +
        (selected ? ' ring-2 ring-[var(--anx-primary)]' : '')
      }
    >
      <button
        disabled={book.isDeleted}
        onClick={open}
        aria-pressed={selected}
        aria-label={(manual ? '选择' : '打开') + book.title}
        className={'relative aspect-[5/7] shrink-0 overflow-hidden ' + (list ? 'w-16 rounded-lg' : 'w-full')}
      >
        <ShelfCover book={book} small={list} display={display} />
        <span className="absolute top-2 left-2 rounded-md bg-black/60 px-1.5 py-0.5 text-[10px] uppercase text-white">
          {book.format}
        </span>
        {manual && (
          <span className="absolute top-2 right-2 rounded-full bg-[var(--anx-surface)] px-2 text-lg">
            {selected ? '✓' : '○'}
          </span>
        )}
        <span className="absolute inset-x-0 bottom-0 h-1 bg-black/15">
          <span className="block h-full bg-[var(--anx-primary)]" style={{ width: pct + '%' }} />
        </span>
      </button>
      <div className={'flex min-w-0 flex-1 flex-col justify-between ' + (list ? '' : 'px-2 pt-2')}>
        <button disabled={book.isDeleted} onClick={open} className="text-left">
          <span className="line-clamp-2 text-sm font-semibold [overflow-wrap:anywhere]">{book.title}</span>
          {book.author && <span className="line-clamp-1 text-xs opacity-70">{book.author}</span>}
        </button>
        {book.conflictNoteCount > 0 && (
          <span className="text-xs text-[var(--anx-primary)]">{book.conflictNoteCount} 条想法待核对</span>
        )}
        {!book.hasFile && (
          <span className="mt-1 text-xs font-semibold text-[var(--anx-primary)]">缺原件</span>
        )}
        <div className="flex min-h-11 flex-wrap items-center justify-between gap-1">
          <span className="min-w-0 text-xs opacity-75 [overflow-wrap:anywhere]">
            {book.isDeleted
              ? '剩余 ' + book.daysLeft + ' 天'
              : (list ? pageLabel(book) : '') +
                pct +
                '%' +
                (list ? ' · ' + formatDuration(book.totalReadingSeconds) : '')}
          </span>
          {!manual && (
            <div className="flex shrink-0 items-center">
              {book.isDeleted ? (
                <button onClick={() => onRestore?.(book)} title="恢复到书架" className="p-3">
                  <RotateCcw size={17} />
                </button>
              ) : (
                <>
                  <button onClick={() => onShowDetail(book)} title="书籍详情" className="p-2.5">
                    <MoreVertical size={18} />
                  </button>
                  {onDelete && (
                    <button onClick={() => onDelete(book)} title="移至最近删除" className="p-2.5 opacity-65">
                      <Trash2 size={16} />
                    </button>
                  )}
                </>
              )}
            </div>
          )}
        </div>
      </div>
    </article>
  );
}
