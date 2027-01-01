import React, { useState } from 'react';
import { useQuery } from '@tanstack/react-query';
import { ChevronUp, ChevronDown } from 'lucide-react';
import { Link } from 'react-router-dom';
import { requestJson } from '../api/client';
import type { CloudBook, ReadingStatistics } from '../api/types';
import { useSharedPreferences } from '../theme/sharedPreferences';
import { formatLocalDateIso } from '../reader/locators';
import { lastReadTime, readable, shelfPercent, shelfStatus } from '../utils/shelf';
import { NotePreview, type NoteExcerpt } from './NotePreview';
import { formatDuration } from './BookCard';

const titles = {
  totalTime: '累计阅读时长',
  libraryTotals: '书库概览',
  periodSummary: '时段小结',
  booksTotal: '读过的书',
  readingDaysTotal: '累计阅读天数',
  notesTotal: '笔记总数',
  readingStreak: '连续阅读',
  randomHighlight: '随机划线',
  readingDurationLast7: '近 7 天',
  readingDurationLast30: '近 30 天',
  completionProgress: '即将读完',
  topBook: '本期读得最多',
  continueReading: '继续阅读',
};
type Tile = keyof typeof titles;
const defaults: Tile[] = [
  'readingDaysTotal',
  'booksTotal',
  'periodSummary',
  'topBook',
  'readingStreak',
  'randomHighlight',
  'completionProgress',
  'readingDurationLast7',
  'readingDurationLast30',
];

export function nearCompletion(books: CloudBook[]) {
  return books
    .filter((b) => !b.isDeleted && b.readingPercentage >= 0.6 && shelfStatus(b) === '在读')
    .sort((a, b) => b.readingPercentage - a.readingPercentage)
    .slice(0, 5);
}

export function lastInProgress(books: CloudBook[]) {
  let recent: CloudBook | undefined;
  let latest = -Infinity;
  for (const book of books) {
    if (!readable(book) || shelfStatus(book) !== '在读') continue;
    const time = lastReadTime(book);
    if (time !== null && time > latest) {
      recent = book;
      latest = time;
    }
  }
  return recent;
}

function Trend({ stats, initial }: { stats: ReadingStatistics; initial: number }) {
  const [count, setCount] = useState(initial);
  const values = Array.from({ length: count }, (_, i) => {
    const d = new Date();
    d.setDate(d.getDate() - count + i + 1);
    const date = formatLocalDateIso(d);
    return { date, seconds: stats.byDate[date] ?? 0 };
  });
  const max = Math.max(1, ...values.map((day) => day.seconds));
  return (
    <>
      <select
        aria-label={'切换趋势范围（默认 ' + initial + ' 天）'}
        value={count}
        className="block bg-transparent text-sm"
        onChange={(e) => setCount(Number(e.target.value))}
      >
        <option value="7">近 7 天</option>
        <option value="30">近 30 天</option>
      </select>
      {formatDuration(values.reduce((sum, d) => sum + d.seconds, 0))}
      <div className="mt-1 flex h-9 items-end gap-0.5">
        {values.map((day) => (
          <span
            key={day.date}
            className="flex-1 rounded-t-sm"
            title={day.date + ' · ' + formatDuration(day.seconds)}
            style={{
              background: 'var(--anx-primary)',
              height: Math.max(3, (day.seconds / max) * 100) + '%',
              opacity: day.seconds ? 1 : 0.2,
            }}
          />
        ))}
      </div>
    </>
  );
}

function Highlight({ books }: { books: CloudBook[] }) {
  const [preview, setPreview] = useState<NoteExcerpt>();
  const { data, isError, refetch } = useQuery({
    queryKey: ['notes', 'stats'],
    queryFn: () => requestJson<{ note: NoteExcerpt | null }>('/api/statistics/highlight'),
  });
  const note = preview ?? data?.note;
  if (!note) return isError ? '暂时无法读取划线' : data ? '暂无划线' : '正在读取…';
  const source = books.find((b) => b.bookKey === note.bookKey);
  if (!source)
    return (
      <button
        onClick={() => {
          setPreview(undefined);
          void refetch();
        }}
      >
        换一条
      </button>
    );
  return (
    <div className="text-sm font-normal">
      <blockquote className="line-clamp-2">{note.content || note.chapter}</blockquote>
      <div className="flex items-center justify-between gap-2">
        <button className="truncate" onClick={() => setPreview(note)}>
          {source.title || '查看原文'}
        </button>
        {preview && <NotePreview note={preview} book={source} close={() => setPreview(undefined)} />}
        <button className="shrink-0" onClick={() => void refetch()}>
          换一条
        </button>
      </div>
    </div>
  );
}

export function StatisticsDashboard({
  stats,
  books,
  periodSeconds,
  days,
  top,
  showDetails,
}: {
  stats: ReadingStatistics;
  books: CloudBook[];
  periodSeconds: number;
  days: number;
  top?: { book?: CloudBook; seconds: number; bookKey: string };
  showDetails: (key: string) => void;
}) {
  const shared = useSharedPreferences('shelf');
  const stored = shared.values.statisticsDashboardTiles;
  const tiles =
    Array.isArray(stored) && stored.length
      ? stored.filter((key): key is Tile => Object.hasOwn(titles, key))
      : defaults;
  const [draft, setDraft] = useState<Tile[] | null>(null);
  const notes = stats.totalNotes ?? books.reduce((total, b) => total + b.noteCount, 0);
  const finishing = nearCompletion(books);
  const recent = lastInProgress(books);
  const daysTotal = stats.activeDays ?? Object.keys(stats.byDate).length;
  function content(tile: Tile): React.ReactNode {
    switch (tile) {
      case 'totalTime':
        return formatDuration(stats.totalSeconds);
      case 'libraryTotals':
        return Object.keys(stats.byBook).length + ' 本 · ' + daysTotal + ' 天 · ' + notes + ' 条笔记';
      case 'periodSummary':
        return (
          <>
            {formatDuration(periodSeconds)}
            <small className="block font-normal">
              阅读 {days} 天 · 占累计时长{' '}
              {((100 * periodSeconds) / Math.max(stats.totalSeconds, 1)).toFixed(1)}%
            </small>
          </>
        );
      case 'booksTotal':
        return Object.keys(stats.byBook).length + ' 本';
      case 'notesTotal':
        return (
          <Link to="/notes">
            {stats.thoughts != null && stats.annotations != null ? (
              <>
                {stats.thoughts} 条想法 · {stats.annotations} 条批注
              </>
            ) : (
              notes + ' 条'
            )}
          </Link>
        );
      case 'readingDaysTotal':
        return (
          <>
            {daysTotal} 天
            <small className="block font-normal">
              日均 {formatDuration(Math.round(stats.totalSeconds / Math.max(1, daysTotal)))}
            </small>
          </>
        );
      case 'readingStreak':
        return (
          <>
            {stats.currentStreakDays ?? 0} 天
            <small className="block font-normal">最长 {stats.longestStreakDays ?? 0} 天</small>
          </>
        );
      case 'topBook':
        return top ? (
          <button className="w-full text-left" onClick={() => showDetails(top.bookKey)}>
            <span className="block truncate">{top.book?.title ?? '已移除的书'}</span>
            <small>{formatDuration(top.seconds)}</small>
          </button>
        ) : (
          '暂无记录'
        );
      case 'continueReading':
        return recent ? (
          <Link className="block truncate" to={'/read/' + encodeURIComponent(recent.bookKey)}>
            {recent.title}
          </Link>
        ) : (
          '暂无记录'
        );
      case 'completionProgress':
        return finishing.length ? (
          <>
            <span className="block text-sm font-normal">在读进度达到 60% 的前 {finishing.length} 本</span>
            平均{' '}
            {((100 * finishing.reduce((sum, b) => sum + b.readingPercentage, 0)) / finishing.length).toFixed(
              1,
            )}
            %
            {finishing.map((b) => (
              <div key={b.bookKey} className="flex items-center justify-between gap-2 text-sm font-normal">
                <span className="truncate">{b.title}</span>
                <span>{shelfPercent(b)}%</span>
              </div>
            ))}
          </>
        ) : (
          <span className="text-sm font-normal">还没有进度达到 60% 的在读书籍</span>
        );
      case 'readingDurationLast7':
      case 'readingDurationLast30':
        return <Trend stats={stats} initial={tile === 'readingDurationLast7' ? 7 : 30} />;
      case 'randomHighlight':
        return <Highlight books={books} />;
    }
  }
  return (
    <section>
      <div className="flex items-center justify-between">
        <h2 className="font-semibold">阅读看板</h2>
        <button disabled={!shared.ready} onClick={() => setDraft(draft ? null : tiles)}>
          {draft ? '取消' : '调整看板'}
        </button>
      </div>
      {shared.failed && <p role="alert">看板设置同步失败，请检查连接后重试。</p>}
      {draft ? (
        <div className="anx-panel p-4">
          {[
            ...draft,
            ...(Object.keys(titles) as Tile[]).filter((t) => t !== 'continueReading' && !draft.includes(t)),
          ].map((t, index) => {
            const enabled = draft.includes(t);
            const move = (delta: number) => {
              const list = [...draft];
              list.splice(index, 1);
              list.splice(index + delta, 0, t);
              setDraft(list);
            };
            return (
              <div key={t} className="flex items-center">
                <label className="flex min-h-12 flex-1 items-center gap-2">
                  <input
                    type="checkbox"
                    checked={enabled}
                    disabled={enabled && draft.length === 1}
                    onChange={() => setDraft(enabled ? draft.filter((v) => v !== t) : [...draft, t])}
                  />
                  {titles[t]}
                </label>
                {enabled && (
                  <>
                    <button disabled={index === 0} onClick={() => move(-1)} aria-label={'上移' + titles[t]}>
                      <ChevronUp size={18} />
                    </button>
                    <button
                      disabled={index === draft.length - 1}
                      onClick={() => move(1)}
                      aria-label={'下移' + titles[t]}
                    >
                      <ChevronDown size={18} />
                    </button>
                  </>
                )}
              </div>
            );
          })}
          <div className="flex items-center justify-between">
            <button onClick={() => setDraft(defaults)}>恢复默认</button>
            <button
              className="anx-save"
              disabled={!draft.length || shared.saving}
              onClick={() =>
                void shared
                  .save({ statisticsDashboardTiles: draft })
                  .then(() => setDraft(null))
                  .catch(() => {})
              }
            >
              保存看板
            </button>
          </div>
        </div>
      ) : (
        <div className="grid grid-cols-2 gap-3 lg:grid-cols-4">
          {tiles.map((t) => (
            <div
              key={t}
              data-testid={'stats-tile-' + t}
              className={
                'anx-panel min-w-0 p-3 ' +
                (t === 'randomHighlight' || t === 'completionProgress' ? 'col-span-2' : '')
              }
            >
              {!t.startsWith('readingDurationLast') && (
                <div className="mb-1 text-sm text-[var(--anx-on-surface-variant)]">{titles[t]}</div>
              )}
              <div className="text-lg font-semibold">{content(t)}</div>
            </div>
          ))}
        </div>
      )}
    </section>
  );
}
