import React from 'react';
import { AlertTriangle, BookOpen, MoreVertical, RotateCcw, Trash2 } from 'lucide-react';
import { bookCoverUrl } from '../api/client';
import type { CloudBook } from '../api/types';

interface BookCardProps {
  book: CloudBook;
  onOpen: (book: CloudBook) => void;
  onShowDetail: (book: CloudBook) => void;
  onDelete?: (book: CloudBook) => void;
  onRestore?: (book: CloudBook) => void;
}

export function formatDuration(seconds: number): string {
  if (!seconds || seconds <= 0) return '尚未阅读';
  const hrs = Math.floor(seconds / 3600);
  const mins = Math.floor((seconds % 3600) / 60);
  if (hrs > 0) return `${hrs}小时${mins > 0 ? `${mins}分` : ''}`;
  if (mins > 0) return `${mins}分钟`;
  return `${seconds}秒`;
}

export function BookCard({
  book,
  onOpen,
  onShowDetail,
  onDelete,
  onRestore,
}: BookCardProps) {
  const pct = Math.round((book.readingPercentage ?? 0) * 100);

  return (
    <div
      className="anx-card group relative flex flex-col overflow-hidden rounded-[16px] border transition-transform hover:-translate-y-0.5"
      style={{
        backgroundColor: 'var(--anx-surface-container)',
        borderColor: 'var(--anx-outline-variant)',
      }}
    >
      <button
        type="button"
        onClick={() => onOpen(book)}
        className="relative aspect-[3/4.2] w-full overflow-hidden text-left"
        style={{ backgroundColor: 'var(--anx-primary-container)' }}
      >
        {book.hasCover ? (
          <img
            src={bookCoverUrl(book)}
            alt={book.title}
            loading="lazy"
            className="h-full w-full object-cover"
          />
        ) : (
          <div className="flex h-full w-full flex-col justify-between p-3.5 pt-9">
            <BookOpen size={22} style={{ color: 'var(--anx-primary)' }} />
            <div>
              <div className="line-clamp-3 font-semibold text-[14px] leading-snug">
                {book.title}
              </div>
              {book.author && (
                <div
                  className="mt-1 line-clamp-1 text-[12px]"
                  style={{ color: 'var(--anx-on-surface-variant)' }}
                >
                  {book.author}
                </div>
              )}
            </div>
          </div>
        )}

        {/* Format badge */}
        <span className="absolute left-2 top-2 rounded-md bg-black/55 px-1.5 py-0.5 font-medium text-[10px] uppercase text-white backdrop-blur-sm">
          {book.format}
        </span>

        {/* Conflict badge */}
        {book.conflictNoteCount > 0 && (
          <span
            className="absolute right-2 top-2 flex items-center gap-0.5 rounded-full bg-amber-500 px-1.5 py-0.5 font-semibold text-[10px] text-white"
            title={`${book.conflictNoteCount} 条段评存在跨端冲突待处理`}
          >
            <AlertTriangle size={11} />
            {book.conflictNoteCount}
          </span>
        )}

        {/* Progress strip */}
        <div className="absolute inset-x-0 bottom-0 h-1 bg-black/20">
          <div
            className="h-full transition-all"
            style={{
              width: `${pct}%`,
              backgroundColor: 'var(--anx-primary)',
            }}
          />
        </div>
      </button>

      <div className="flex flex-1 flex-col justify-between p-2.5">
        <button
          type="button"
          onClick={() => onOpen(book)}
          className="text-left"
        >
          <div className="line-clamp-2 font-semibold text-[13.5px] leading-snug">
            {book.title}
          </div>
          {book.author && (
            <div
              className="mt-0.5 line-clamp-1 text-[12px]"
              style={{ color: 'var(--anx-on-surface-variant)' }}
            >
              {book.author}
            </div>
          )}
        </button>

        <div className="mt-2 flex items-center justify-between text-[11px]">
          <span style={{ color: 'var(--anx-on-surface-variant)' }}>
            {pct}% · {formatDuration(book.totalReadingSeconds)}
          </span>
          <div className="flex items-center gap-0.5">
            {book.isDeleted && onRestore ? (
              <button
                type="button"
                onClick={() => onRestore(book)}
                className="rounded-lg p-1 hover:opacity-80"
                style={{ color: 'var(--anx-primary)' }}
                title="恢复到书架"
              >
                <RotateCcw size={15} />
              </button>
            ) : (
              <>
                <button
                  type="button"
                  onClick={() => onShowDetail(book)}
                  className="rounded-lg p-1 opacity-70 hover:opacity-100"
                  title="书籍详情"
                >
                  <MoreVertical size={15} />
                </button>
                {onDelete && (
                  <button
                    type="button"
                    onClick={() => onDelete(book)}
                    className="rounded-lg p-1 text-red-500 opacity-0 transition-opacity group-hover:opacity-80 hover:opacity-100"
                    title="移入回收站"
                  >
                    <Trash2 size={14} />
                  </button>
                )}
              </>
            )}
          </div>
        </div>
      </div>
    </div>
  );
}
