import { useState } from 'react';
import { BookOpen, MoreHorizontal, RotateCcw, Trash2 } from 'lucide-react';
import { bookCoverUrl } from '../api/client';
import type { CloudBook } from '../api/types';
import { pageLabel, shelfPercent, shelfProgressLabel } from '../utils/shelf';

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
        display.useOriginalCoverRatio !== false ? 'h-full w-full object-contain' : 'h-full w-full object-cover'
      }
    />
  ) : (
    <span
      className={
        'flex h-full flex-col items-center justify-center gap-2 bg-[var(--anx-primary-container)] text-center text-[var(--anx-on-primary-container)] ' +
        (small ? 'px-0.5' : 'px-2')
      }
    >
      {display.showBookTitleOnDefaultCover !== false && (
        <span
          className={
            small ? 'line-clamp-1 max-w-full text-[10px]' : 'line-clamp-2 text-sm font-medium [overflow-wrap:anywhere]'
          }
        >
          {book.title}
        </span>
      )}
      {!small && <BookOpen size={18} />}
      {display.showAuthorOnDefaultCover !== false && book.author?.trim() && (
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
        'relative h-full w-full shrink-0 rounded-md bg-[var(--anx-surface)] ' +
        (grid ? 'grid grid-cols-2 grid-rows-2 gap-0.5 p-0.5' : 'block')
      }
    >
      {books.slice(0, grid ? 4 : 3).map((book, i) => (
        <span
          key={book.bookKey}
          className={
            'overflow-hidden rounded-sm border border-black/10 ' +
            (grid ? '' : 'absolute h-[82%] w-[66%] shadow-sm')
          }
          style={grid ? undefined : { left: 5 + i * 12 + '%', top: 13 - i * 4 + '%', zIndex: 3 - i }}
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
  tags?: string[];
  onOpen: (book: CloudBook) => void;
  onShowDetail: (book: CloudBook) => void;
  onDelete?: (book: CloudBook) => void;
  path?: string;
  onRestore?: (book: CloudBook) => void;
  selected?: boolean;
}

export function BookCard({
  book,
  display,
  list,
  tags = [],
  selected,
  onOpen,
  onShowDetail,
  onDelete,
  path,
  onRestore,
}: BookCardProps) {
  const pct = shelfPercent(book);
  const shown = tags.slice(0, list ? 2 : 1);
  // A two-line preview should never lay out every paragraph of a long book description.
  const description = list || display?.webShelfGridDescription === true
    ? book.description?.trimStart().slice(0, 512).replace(/[\uD800-\uDBFF]$/, '').trimEnd() : '';
  const manual = selected != null;
  const open = () => {
    if (!book.isDeleted || manual) onOpen(book);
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
        disabled={book.isDeleted && !manual}
        onClick={open}
        aria-pressed={selected}
        aria-label={(manual ? '选择' : '打开') + book.title}
        className={'relative aspect-[5/7] shrink-0 overflow-hidden ' + (list ? 'w-16 rounded-lg' : 'w-full')}
      >
        <ShelfCover book={book} small={list} display={display} />
        {manual && (
          <span className="absolute top-2 right-2 rounded-full bg-[var(--anx-surface)] px-2 text-lg">
            {selected ? '✓' : '○'}
          </span>
        )}
      </button>
      <div className={'flex min-w-0 flex-1 flex-col justify-between ' + (list ? '' : 'px-2 pt-2')}>
        <button disabled={book.isDeleted && !manual} onClick={open} className="min-w-0 text-left">
          <span className="line-clamp-2 text-sm font-semibold [overflow-wrap:anywhere]">{book.title}</span>
          {book.author?.trim() && <span className="line-clamp-1 text-xs opacity-70">{book.author}</span>}
          {(book.rating > 0 || shown.length > 0) && (
            <span className="mt-1 flex flex-wrap items-center gap-1 text-xs">
              {book.rating > 0 && (
                <span aria-label={`个人评分 ${book.rating} 星`} className="whitespace-nowrap font-medium text-[var(--anx-primary)]">
                  ★ {book.rating}
                </span>
              )}
              {shown.length > 0 && (
                <span className="flex min-w-0 max-w-full items-center gap-1" title={tags.join('、')}>
                  {shown.map((tag, i) => (
                    <span key={i} className="min-w-0 max-w-[10em] truncate rounded-md bg-[var(--anx-primary-container)] px-1.5 py-0.5 text-[var(--anx-on-primary-container)]">{tag}</span>
                  ))}
                  {tags.length > shown.length && <span className="shrink-0 opacity-75">+{tags.length - shown.length}</span>}
                </span>
              )}
            </span>
          )}
          {description && <span className="mt-1 line-clamp-2 text-xs leading-5 opacity-80 [overflow-wrap:anywhere]">{description}</span>}
        </button>
        {path && (
          <span className="truncate text-xs opacity-70" title={path}>
            {path}
          </span>
        )}
        {book.conflictNoteCount > 0 && (
          <span className="text-xs text-[var(--anx-primary)]">{book.conflictNoteCount} 条想法待核对</span>
        )}
        {!book.hasFile && (
          <span className="mt-1 text-xs font-semibold text-[var(--anx-primary)]">缺原件</span>
        )}
        <div className="mt-1 h-1 overflow-hidden rounded-full bg-[var(--anx-outline-variant)]">
          <div className="h-full bg-[var(--anx-primary)]" style={{ width: pct + '%' }} />
        </div>
        <div className={'flex min-h-11 items-center justify-between gap-1 ' + (book.isDeleted ? 'flex-wrap' : '')}>
          <span className="min-w-0 text-xs opacity-75 [overflow-wrap:anywhere]">
            <span className="text-[10px] uppercase">{book.format}</span>{' '}
            {book.isDeleted
              ? book.daysLeft == null ? '待核对恢复期限' : '剩余 ' + book.daysLeft + ' 天'
              : (list ? pageLabel(book) : '') +
                shelfProgressLabel(book) +
                (list ? ' · ' + formatDuration(book.totalReadingSeconds) : '')}
          </span>
          {!manual && (
            <div className="flex max-w-full items-center">
              {book.isDeleted ? (
                <div className="flex flex-wrap gap-2">
                  <button
                    onClick={() => onRestore?.(book)}
                    aria-label={'恢复' + book.title}
                    className="inline-flex min-h-10 items-center gap-1 text-xs"
                  >
                    <RotateCcw size={14} />
                    恢复
                  </button>
                  <button
                    onClick={() => onDelete?.(book)}
                    aria-label={'永久删除' + book.title}
                    className="inline-flex min-h-10 items-center gap-1 text-xs"
                  >
                    <Trash2 size={14} />
                    永久删除
                  </button>
                </div>
              ) : (
                <button
                  onClick={() => onShowDetail(book)}
                  aria-label={book.title + '的详情'}
                  title="书籍详情"
                  className="p-2.5"
                >
                  <MoreHorizontal size={18} />
                </button>
              )}
            </div>
          )}
        </div>
      </div>
    </article>
  );
}
