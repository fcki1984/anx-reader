import React, { useMemo } from 'react';
import { useQuery } from '@tanstack/react-query';
import { BarChart3, BookOpen, Calendar, Clock } from 'lucide-react';
import { useNavigate } from 'react-router-dom';
import { api } from '../api/client';
import { formatDuration } from '../components/BookCard';

export function StatisticsPage() {
  const navigate = useNavigate();
  const statsQuery = useQuery({
    queryKey: ['statistics'],
    queryFn: () => api.getStatistics(),
  });
  const booksQuery = useQuery({
    queryKey: ['books', 'stats'],
    queryFn: () => api.listBooks({ sort: 'recent' }),
  });

  const stats = statsQuery.data;
  const books = booksQuery.data?.books ?? [];

  const rankedBooks = useMemo(() => {
    if (!stats) return [];
    const byKey = new Map(books.map((b) => [b.bookKey, b]));
    return Object.entries(stats.byBook)
      .filter(([, sec]) => sec > 0)
      .sort((a, b) => b[1] - a[1])
      .slice(0, 20)
      .map(([bookKey, seconds]) => ({
        bookKey,
        seconds,
        book: byKey.get(bookKey),
      }));
  }, [stats, books]);

  // Build last 84 days (12 weeks) heatmap cells
  const heatmapDays = useMemo(() => {
    const byDate = stats?.byDate ?? {};
    const out: Array<{ date: string; seconds: number }> = [];
    const now = new Date();
    for (let i = 83; i >= 0; i--) {
      const d = new Date(now);
      d.setDate(now.getDate() - i);
      const iso = d.toISOString().slice(0, 10);
      out.push({ date: iso, seconds: byDate[iso] ?? 0 });
    }
    return out;
  }, [stats]);

  const activeDays = Object.values(stats?.byDate ?? {}).filter((s) => s > 0).length;

  return (
    <div className="flex h-full flex-col overflow-hidden">
      <header className="px-5 pb-3 pt-4">
        <h1 className="font-semibold text-[24px]">阅读统计</h1>
      </header>

      <div className="flex-1 space-y-5 overflow-y-auto px-5 pb-8">
        {/* Top Summary Cards */}
        <div className="grid grid-cols-1 gap-4 sm:grid-cols-3">
          <div className="anx-panel p-4">
            <div
              className="flex items-center gap-2 text-[13px]"
              style={{ color: 'var(--anx-on-surface-variant)' }}
            >
              <Clock size={16} style={{ color: 'var(--anx-primary)' }} />
              累计阅读时长
            </div>
            <div className="mt-2 font-semibold text-[24px]">
              {formatDuration(stats?.totalSeconds ?? 0)}
            </div>
          </div>

          <div className="anx-panel p-4">
            <div
              className="flex items-center gap-2 text-[13px]"
              style={{ color: 'var(--anx-on-surface-variant)' }}
            >
              <Calendar size={16} style={{ color: 'var(--anx-primary)' }} />
              累计阅读天数
            </div>
            <div className="mt-2 font-semibold text-[24px]">{activeDays} 天</div>
          </div>

          <div className="anx-panel p-4">
            <div
              className="flex items-center gap-2 text-[13px]"
              style={{ color: 'var(--anx-on-surface-variant)' }}
            >
              <BookOpen size={16} style={{ color: 'var(--anx-primary)' }} />
              在库书籍总数
            </div>
            <div className="mt-2 font-semibold text-[24px]">{books.length} 本</div>
          </div>
        </div>

        {/* 12-week Heatmap */}
        <div className="anx-panel p-4">
          <div className="mb-3 flex items-center justify-between">
            <div className="flex items-center gap-2 font-semibold text-[15px]">
              <BarChart3 size={17} style={{ color: 'var(--anx-primary)' }} />
              近 12 周阅读热力图
            </div>
            <span className="text-[12px]" style={{ color: 'var(--anx-on-surface-variant)' }}>
              跨所有已同步设备实时聚合
            </span>
          </div>
          <div className="grid grid-flow-col grid-rows-7 gap-1.5 overflow-x-auto pb-1">
            {heatmapDays.map((day) => {
              const level =
                day.seconds <= 0
                  ? 0
                  : day.seconds < 600
                    ? 0.25
                    : day.seconds < 1800
                      ? 0.5
                      : day.seconds < 3600
                        ? 0.75
                        : 1;
              return (
                <div
                  key={day.date}
                  title={`${day.date}：${formatDuration(day.seconds)}`}
                  className="h-4 w-4 rounded-[4px] border"
                  style={{
                    borderColor: 'var(--anx-outline-variant)',
                    backgroundColor:
                      level === 0 ? 'var(--anx-surface)' : 'var(--anx-primary)',
                    opacity: level === 0 ? 1 : level,
                  }}
                />
              );
            })}
          </div>
        </div>

        {/* Book Ranking */}
        <div className="anx-panel p-4">
          <div className="mb-3 font-semibold text-[15px]">书籍阅读排行</div>
          {rankedBooks.length === 0 ? (
            <div className="py-8 text-center text-[13.5px] opacity-65">
              尚无阅读时长记录，开始读书后会自动同步汇总。
            </div>
          ) : (
            <div className="space-y-2.5">
              {rankedBooks.map((item, i) => {
                const maxSec = rankedBooks[0]?.seconds || 1;
                const widthPct = Math.max(4, Math.round((item.seconds / maxSec) * 100));
                return (
                  <button
                    key={item.bookKey}
                    type="button"
                    onClick={() => navigate(`/read/${encodeURIComponent(item.bookKey)}`)}
                    className="block w-full rounded-xl p-2 text-left transition-colors hover:opacity-85"
                    style={{ backgroundColor: 'var(--anx-surface)' }}
                  >
                    <div className="flex items-center justify-between text-[13.5px]">
                      <span className="truncate font-medium">
                        {i + 1}. {item.book?.title ?? item.bookKey}
                      </span>
                      <span
                        className="ml-3 shrink-0 text-[12.5px]"
                        style={{ color: 'var(--anx-on-surface-variant)' }}
                      >
                        {formatDuration(item.seconds)}
                      </span>
                    </div>
                    <div
                      className="mt-1.5 h-1.5 overflow-hidden rounded-full"
                      style={{ backgroundColor: 'var(--anx-outline-variant)' }}
                    >
                      <div
                        className="h-full rounded-full"
                        style={{
                          width: `${widthPct}%`,
                          backgroundColor: 'var(--anx-primary)',
                        }}
                      />
                    </div>
                  </button>
                );
              })}
            </div>
          )}
        </div>
      </div>
    </div>
  );
}
