import { useMemo } from 'react';
import { useQuery } from '@tanstack/react-query';
import { api } from '../api/client';
import type { CloudBook, ReadingTimeEntry } from '../api/types';
import { formatLocalDateIso } from '../reader/locators';
import { exactDuration } from './ReadingTimeEditor';

export function bookHistory(key: string, entries: ReadingTimeEntry[], books: CloudBook[]) {
  const first = new Map<string, string>();
  const days = new Map<string, number>();
  for (const { bookKey, date, seconds } of entries) {
    if (seconds <= 0) continue;
    const day = date.slice(0, 10);
    if (
      !/^\d{4}-\d{2}-\d{2}$/.test(day) ||
      !Number.isFinite(Date.parse(day)) ||
      new Date(day).toISOString().slice(0, 10) !== day
    )
      continue;
    if (!first.has(bookKey) || first.get(bookKey)! > day) first.set(bookKey, day);
    if (bookKey === key) days.set(day, (days.get(day) ?? 0) + seconds);
  }
  // Native ties use the local numeric id. Cloud records instead have stable
  // creation times and edition keys, independent of the current shelf sort.
  const created = new Map(books.map((b) => [b.bookKey, Date.parse(b.createTimeIso) || 0]));
  const order = [...first.keys()].sort(
    (a, b) =>
      first.get(a)!.localeCompare(first.get(b)!) ||
      (created.get(a) ?? 0) - (created.get(b) ?? 0) ||
      (a < b ? -1 : a > b ? 1 : 0),
  );
  return { ordinal: order.indexOf(key) + 1, rows: [...days].sort(([a], [b]) => b.localeCompare(a)) };
}

function localDay(iso: string) {
  const date = new Date(iso);
  return Number.isFinite(date.getTime()) ? formatLocalDateIso(date) : '未知';
}

export function BookReadingHistory({ book, books }: { book: CloudBook; books: CloudBook[] }) {
  const today = formatLocalDateIso();
  const stats = useQuery({ queryKey: ['statistics', today], queryFn: () => api.getStatistics(today) });
  const { ordinal, rows } = useMemo(
    () => bookHistory(book.bookKey, stats.data?.entries ?? [], books),
    [book.bookKey, stats.data, books],
  );
  const max = rows.reduce((largest, [, s]) => Math.max(largest, s), 1);
  return (
    <section
      className="space-y-2 rounded-xl bg-[var(--anx-surface-container)] p-3 text-xs"
      aria-label="本书阅读记录"
    >
      <div className="flex flex-wrap justify-between gap-2">
        <span>导入日期 {localDay(book.createTimeIso)}</span>
        <span>
          上次阅读{' '}
          {book.lastReadAtIso || book.lastReadPosition || book.readingPercentage > 0
            ? localDay(book.lastReadAtIso || book.progressUpdateTimeIso)
            : (rows[0]?.[0] ?? '—')}
        </span>
      </div>
      {stats.isError && (
        <button className="underline" onClick={() => void stats.refetch()}>
          时长未能刷新，点击重试
        </button>
      )}
      {!stats.data ? (
        !stats.isError && <p>{stats.isPaused ? '联网后可查看每日时长。' : '正在读取时长…'}</p>
      ) : !ordinal ? (
        <p>尚无阅读时长记录</p>
      ) : (
        <>
          <p className="font-semibold">
            第 {ordinal} 本读的书 · 共 {rows.length} 天
          </p>
          <p className="opacity-75">按首次记录时长的日期排列，同日按导入时间和书籍键排序。</p>
          <ol aria-label="每日阅读时长" className="max-h-36 space-y-1 overflow-y-auto tabular-nums">
            {rows.map(([day, seconds]) => (
              <li key={day} className="flex items-center gap-2">
                <time dateTime={day}>{day}</time>
                <span className="flex-1 rounded-full bg-[var(--anx-outline-variant)]">
                  <span
                    className="block h-2 min-w-px rounded-full bg-[var(--anx-primary)]"
                    style={{ width: (seconds / max) * 100 + '%' }}
                  />
                </span>
                {exactDuration(seconds)}
              </li>
            ))}
          </ol>
        </>
      )}
    </section>
  );
}
