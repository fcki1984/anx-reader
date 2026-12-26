import React, { useMemo, useState } from 'react';
import { useMutation, useQuery, useQueryClient } from '@tanstack/react-query';
import {
  BarChart3,
  BookOpen,
  Calendar,
  ChevronLeft,
  ChevronRight,
  Clock,
  Edit3,
  Flame,
  Plus,
  Trash2,
  X,
} from 'lucide-react';
import {
  Bar,
  BarChart,
  CartesianGrid,
  ResponsiveContainer,
  Tooltip,
  XAxis,
  YAxis,
} from 'recharts';
import { useNavigate } from 'react-router-dom';
import { api, bookCoverUrl } from '../api/client';
import type { CloudBook, ReadingTimeEntry } from '../api/types';
import { formatDuration } from '../components/BookCard';
import { formatLocalDateIso } from '../reader/locators';

type PeriodMode = 'week' | 'month' | 'year' | 'all';

function startOfWeek(d: Date): Date {
  const copy = new Date(d.getFullYear(), d.getMonth(), d.getDate());
  const day = copy.getDay();
  const diff = day === 0 ? -6 : 1 - day; // Monday-based week
  copy.setDate(copy.getDate() + diff);
  return copy;
}

function addDays(d: Date, delta: number): Date {
  const copy = new Date(d.getFullYear(), d.getMonth(), d.getDate());
  copy.setDate(copy.getDate() + delta);
  return copy;
}

export function StatisticsPage() {
  const navigate = useNavigate();
  const queryClient = useQueryClient();
  const todayIso = useMemo(() => formatLocalDateIso(), []);

  const [period, setPeriod] = useState<PeriodMode>('week');
  const [anchorDate, setAnchorDate] = useState<Date>(() => new Date());
  const [selectedDate, setSelectedDate] = useState<string | null>(null);
  const [selectedBookKey, setSelectedBookKey] = useState<string | null>(null);
  const [editingEntry, setEditingEntry] = useState<{
    bookKey: string;
    date: string;
    minutes: string;
  } | null>(null);
  const [addingManual, setAddingManual] = useState(false);
  const [manualBookKey, setManualBookKey] = useState('');
  const [manualDate, setManualDate] = useState(todayIso);
  const [manualMinutes, setManualMinutes] = useState('30');

  const statsQuery = useQuery({
    queryKey: ['statistics', todayIso],
    queryFn: () => api.getStatistics(todayIso),
  });
  const booksQuery = useQuery({
    queryKey: ['books', 'stats'],
    queryFn: () => api.listBooks({ sort: 'recent' }),
  });

  const setTimeMut = useMutation({
    mutationFn: (payload: { bookKey: string; date: string; seconds: number }) =>
      api.setReadingTime(payload),
    onSuccess: () => {
      setEditingEntry(null);
      setAddingManual(false);
      void queryClient.invalidateQueries({ queryKey: ['statistics'] });
      void queryClient.invalidateQueries({ queryKey: ['books'] });
    },
  });

  const deleteTimeMut = useMutation({
    mutationFn: ({ bookKey, date }: { bookKey: string; date: string }) =>
      api.deleteReadingTime(bookKey, date),
    onSuccess: () => {
      void queryClient.invalidateQueries({ queryKey: ['statistics'] });
      void queryClient.invalidateQueries({ queryKey: ['books'] });
    },
  });

  const stats = statsQuery.data;
  const books = booksQuery.data?.books ?? [];
  const bookMap = useMemo(() => new Map<string, CloudBook>(books.map((b) => [b.bookKey, b])), [books]);
  const entries = useMemo<ReadingTimeEntry[]>(() => stats?.entries ?? [], [stats]);

  const finishedCount = useMemo(
    () => books.filter((b) => !b.isDeleted && b.readingPercentage >= 0.95).length,
    [books],
  );

  // Build chart data & period label for Week / Month / Year / All
  const chartBundle = useMemo(() => {
    const byDate = stats?.byDate ?? {};
    const rows: Array<{ label: string; key: string; minutes: number; seconds: number }> = [];
    let title = '';
    let rangeStart = '';
    let rangeEnd = '';

    if (period === 'week') {
      const mon = startOfWeek(anchorDate);
      const dayLabels = ['一', '二', '三', '四', '五', '六', '日'];
      for (let i = 0; i < 7; i++) {
        const d = addDays(mon, i);
        const iso = formatLocalDateIso(d);
        const sec = byDate[iso] ?? 0;
        rows.push({
          label: `周${dayLabels[i]}`,
          key: iso,
          seconds: sec,
          minutes: Math.round(sec / 60),
        });
      }
      rangeStart = rows[0].key;
      rangeEnd = rows[6].key;
      title = `${rangeStart} 至 ${rangeEnd}`;
    } else if (period === 'month') {
      const y = anchorDate.getFullYear();
      const m = anchorDate.getMonth();
      const daysInMonth = new Date(y, m + 1, 0).getDate();
      for (let day = 1; day <= daysInMonth; day++) {
        const iso = `${y}-${String(m + 1).padStart(2, '0')}-${String(day).padStart(2, '0')}`;
        const sec = byDate[iso] ?? 0;
        rows.push({
          label: `${day}`,
          key: iso,
          seconds: sec,
          minutes: Math.round(sec / 60),
        });
      }
      rangeStart = rows[0].key;
      rangeEnd = rows[rows.length - 1].key;
      title = `${y} 年 ${m + 1} 月`;
    } else if (period === 'year') {
      const y = anchorDate.getFullYear();
      const byMonth = new Array<number>(12).fill(0);
      for (const [iso, sec] of Object.entries(byDate)) {
        if (iso.startsWith(`${y}-`)) {
          const mIdx = Number.parseInt(iso.slice(5, 7), 10) - 1;
          if (mIdx >= 0 && mIdx < 12) byMonth[mIdx] += sec;
        }
      }
      for (let m = 0; m < 12; m++) {
        rows.push({
          label: `${m + 1}月`,
          key: `${y}-${String(m + 1).padStart(2, '0')}`,
          seconds: byMonth[m],
          minutes: Math.round(byMonth[m] / 60),
        });
      }
      rangeStart = `${y}-01-01`;
      rangeEnd = `${y}-12-31`;
      title = `${y} 年`;
    } else {
      const byYear = new Map<string, number>();
      for (const [iso, sec] of Object.entries(byDate)) {
        const y = iso.slice(0, 4);
        byYear.set(y, (byYear.get(y) ?? 0) + sec);
      }
      const years = Array.from(byYear.keys()).sort();
      if (years.length === 0) years.push(String(new Date().getFullYear()));
      for (const y of years) {
        const sec = byYear.get(y) ?? 0;
        rows.push({
          label: `${y}年`,
          key: y,
          seconds: sec,
          minutes: Math.round(sec / 60),
        });
      }
      title = '全部历史年份';
    }

    const periodSeconds = rows.reduce((acc, r) => acc + r.seconds, 0);
    const activeInPeriod = rows.filter((r) => r.seconds > 0).length;
    return { rows, title, rangeStart, rangeEnd, periodSeconds, activeInPeriod };
  }, [stats, period, anchorDate]);

  // Rank books either for the selected period or all time
  const rankedBooks = useMemo(() => {
    const totals = new Map<string, number>();
    if (period === 'all' || entries.length === 0) {
      for (const [bk, sec] of Object.entries(stats?.byBook ?? {})) {
        if (sec > 0) totals.set(bk, sec);
      }
    } else {
      for (const e of entries) {
        if (e.date >= chartBundle.rangeStart && e.date <= chartBundle.rangeEnd) {
          totals.set(e.bookKey, (totals.get(e.bookKey) ?? 0) + e.seconds);
        }
      }
    }
    return Array.from(totals.entries())
      .filter(([, sec]) => sec > 0)
      .sort((a, b) => b[1] - a[1])
      .slice(0, 30)
      .map(([bookKey, seconds]) => ({
        bookKey,
        seconds,
        book: bookMap.get(bookKey),
      }));
  }, [stats, entries, period, chartBundle.rangeStart, chartBundle.rangeEnd, bookMap]);

  // Full 52-week (364-day) calendar heatmap aligned to Sunday end
  const heatmapWeeks = useMemo(() => {
    const byDate = stats?.byDate ?? {};
    const now = new Date();
    const end = new Date(now.getFullYear(), now.getMonth(), now.getDate());
    const start = addDays(end, -363);
    const alignedStart = startOfWeek(start);
    const weeks: Array<{
      monthLabel: string;
      days: Array<{ date: string; seconds: number; future: boolean }>;
    }> = [];

    let cur = alignedStart;
    let prevMonth = -1;
    while (cur <= end) {
      const days: Array<{ date: string; seconds: number; future: boolean }> = [];
      const firstMonth = cur.getMonth();
      const monthLabel = firstMonth !== prevMonth ? `${firstMonth + 1}月` : '';
      prevMonth = firstMonth;
      for (let i = 0; i < 7; i++) {
        const d = addDays(cur, i);
        const iso = formatLocalDateIso(d);
        days.push({
          date: iso,
          seconds: byDate[iso] ?? 0,
          future: d > end,
        });
      }
      weeks.push({ monthLabel, days });
      cur = addDays(cur, 7);
    }
    return weeks;
  }, [stats]);

  // Entries shown in the Detail / Editor drawer
  const filteredEntries = useMemo(() => {
    let list = entries;
    if (selectedDate) list = list.filter((e) => e.date === selectedDate);
    if (selectedBookKey) list = list.filter((e) => e.bookKey === selectedBookKey);
    return list.slice(0, 60);
  }, [entries, selectedDate, selectedBookKey]);

  const shiftPeriod = (delta: number) => {
    setAnchorDate((prev) => {
      if (period === 'week') return addDays(prev, delta * 7);
      if (period === 'month') return new Date(prev.getFullYear(), prev.getMonth() + delta, 1);
      if (period === 'year') return new Date(prev.getFullYear() + delta, 0, 1);
      return prev;
    });
  };

  const activeDays = stats?.activeDays ?? Object.values(stats?.byDate ?? {}).filter((s) => s > 0).length;

  return (
    <div className="flex h-full flex-col overflow-hidden">
      <header className="flex flex-wrap items-center justify-between gap-3 px-5 pb-3 pt-4">
        <div>
          <h1 className="font-semibold text-[24px]">阅读统计</h1>
          <p className="text-[12.5px]" style={{ color: 'var(--anx-on-surface-variant)' }}>
            跨设备 G-Counter 实时聚合 · 支持编辑与补录每日时长
          </p>
        </div>
        <button
          type="button"
          data-testid="stats-add-time-btn"
          onClick={() => {
            setManualBookKey(books[0]?.bookKey ?? '');
            setManualDate(selectedDate ?? todayIso);
            setManualMinutes('30');
            setAddingManual(true);
          }}
          disabled={books.length === 0}
          className="flex h-10 items-center gap-1.5 rounded-full px-4 text-[13.5px] font-medium disabled:opacity-45"
          style={{
            backgroundColor: 'var(--anx-primary)',
            color: 'var(--anx-on-primary)',
          }}
        >
          <Plus size={16} />
          补录/编辑时长
        </button>
      </header>

      <div className="flex-1 space-y-5 overflow-y-auto px-5 pb-8">
        {/* Top KPI Cards */}
        <div className="grid grid-cols-2 gap-3.5 lg:grid-cols-4">
          <div className="anx-panel p-4">
            <div
              className="flex items-center gap-1.5 text-[12.5px]"
              style={{ color: 'var(--anx-on-surface-variant)' }}
            >
              <Clock size={15} style={{ color: 'var(--anx-primary)' }} />
              累计阅读时长
            </div>
            <div className="mt-2 font-semibold text-[22px]">
              {formatDuration(stats?.totalSeconds ?? 0)}
            </div>
            <div className="mt-1 text-[12px]" style={{ color: 'var(--anx-on-surface-variant)' }}>
              今日 {formatDuration(stats?.todaySeconds ?? 0)}
            </div>
          </div>

          <div className="anx-panel p-4">
            <div
              className="flex items-center gap-1.5 text-[12.5px]"
              style={{ color: 'var(--anx-on-surface-variant)' }}
            >
              <Flame size={15} style={{ color: 'var(--anx-primary)' }} />
              连续阅读
            </div>
            <div className="mt-2 font-semibold text-[22px]">
              {stats?.currentStreakDays ?? 0} 天
            </div>
            <div className="mt-1 text-[12px]" style={{ color: 'var(--anx-on-surface-variant)' }}>
              历史最长 {stats?.longestStreakDays ?? 0} 天
            </div>
          </div>

          <div className="anx-panel p-4">
            <div
              className="flex items-center gap-1.5 text-[12.5px]"
              style={{ color: 'var(--anx-on-surface-variant)' }}
            >
              <Calendar size={15} style={{ color: 'var(--anx-primary)' }} />
              累计阅读天数
            </div>
            <div className="mt-2 font-semibold text-[22px]">{activeDays} 天</div>
            <div className="mt-1 text-[12px]" style={{ color: 'var(--anx-on-surface-variant)' }}>
              日均{' '}
              {activeDays > 0
                ? formatDuration(Math.round((stats?.totalSeconds ?? 0) / activeDays))
                : '0 分钟'}
            </div>
          </div>

          <div className="anx-panel p-4">
            <div
              className="flex items-center gap-1.5 text-[12.5px]"
              style={{ color: 'var(--anx-on-surface-variant)' }}
            >
              <BookOpen size={15} style={{ color: 'var(--anx-primary)' }} />
              藏书与读完
            </div>
            <div className="mt-2 font-semibold text-[22px]">{books.length} 本</div>
            <div className="mt-1 text-[12px]" style={{ color: 'var(--anx-on-surface-variant)' }}>
              已读完 {finishedCount} 本
            </div>
          </div>
        </div>

        {/* Period Switcher + Recharts Bar Chart */}
        <div className="anx-panel p-4">
          <div className="mb-4 flex flex-wrap items-center justify-between gap-3">
            <div className="flex items-center gap-2">
              <div
                className="flex rounded-full p-0.5 text-[13px]"
                style={{ backgroundColor: 'var(--anx-surface)' }}
              >
                {(
                  [
                    ['week', '周'],
                    ['month', '月'],
                    ['year', '年'],
                    ['all', '全部'],
                  ] as const
                ).map(([m, label]) => (
                  <button
                    key={m}
                    type="button"
                    data-testid={`stats-period-${m}`}
                    onClick={() => setPeriod(m)}
                    className="rounded-full px-3.5 py-1 font-medium"
                    style={{
                      backgroundColor:
                        period === m ? 'var(--anx-primary-container)' : 'transparent',
                      color:
                        period === m
                          ? 'var(--anx-on-primary-container)'
                          : 'var(--anx-on-surface-variant)',
                    }}
                  >
                    {label}
                  </button>
                ))}
              </div>
              {period !== 'all' && (
                <div className="flex items-center gap-1">
                  <button
                    type="button"
                    onClick={() => shiftPeriod(-1)}
                    className="flex h-8 w-8 items-center justify-center rounded-lg hover:opacity-80"
                    title="上一时段"
                  >
                    <ChevronLeft size={16} />
                  </button>
                  <button
                    type="button"
                    onClick={() => setAnchorDate(new Date())}
                    className="rounded-lg border px-2.5 py-1 text-[12px]"
                    style={{ borderColor: 'var(--anx-outline-variant)' }}
                  >
                    今天
                  </button>
                  <button
                    type="button"
                    onClick={() => shiftPeriod(1)}
                    className="flex h-8 w-8 items-center justify-center rounded-lg hover:opacity-80"
                    title="下一时段"
                  >
                    <ChevronRight size={16} />
                  </button>
                </div>
              )}
            </div>

            <div className="text-right">
              <div className="font-semibold text-[15px]">
                {chartBundle.title} · {formatDuration(chartBundle.periodSeconds)}
              </div>
              <div
                className="text-[12px]"
                style={{ color: 'var(--anx-on-surface-variant)' }}
              >
                活跃 {chartBundle.activeInPeriod} 周期单元
              </div>
            </div>
          </div>

          <div className="h-60 w-full">
            <ResponsiveContainer width="100%" height="100%">
              <BarChart
                data={chartBundle.rows}
                margin={{ top: 8, right: 12, left: -12, bottom: 0 }}
              >
                <CartesianGrid
                  strokeDasharray="3 3"
                  vertical={false}
                  stroke="var(--anx-outline-variant)"
                />
                <XAxis
                  dataKey="label"
                  tick={{ fill: 'var(--anx-on-surface-variant)', fontSize: 11.5 }}
                  axisLine={{ stroke: 'var(--anx-outline-variant)' }}
                  tickLine={false}
                />
                <YAxis
                  tick={{ fill: 'var(--anx-on-surface-variant)', fontSize: 11.5 }}
                  axisLine={false}
                  tickLine={false}
                  unit="分"
                />
                <Tooltip
                  cursor={{ fill: 'var(--anx-primary-container)', opacity: 0.35 }}
                  contentStyle={{
                    backgroundColor: 'var(--anx-surface-container)',
                    borderColor: 'var(--anx-outline-variant)',
                    borderRadius: 12,
                    color: 'var(--anx-on-surface)',
                    fontSize: 12.5,
                  }}
                  formatter={(value: unknown, _name: unknown, item: { payload?: { seconds?: number } }) => [
                    formatDuration(item?.payload?.seconds ?? Number(value ?? 0) * 60),
                    '阅读时长',
                  ]}
                />
                <Bar
                  dataKey="minutes"
                  fill="var(--anx-primary)"
                  radius={[6, 6, 0, 0]}
                  maxBarSize={36}
                  onClick={(barData) => {
                    const key = (barData as { key?: string })?.key;
                    if (key && /^\d{4}-\d{2}-\d{2}$/.test(key)) {
                      setSelectedDate(key);
                      setSelectedBookKey(null);
                    }
                  }}
                />
              </BarChart>
            </ResponsiveContainer>
          </div>
        </div>

        {/* Full-Year 52-Week Activity Heatmap */}
        <div className="anx-panel p-4">
          <div className="mb-3 flex flex-wrap items-center justify-between gap-2">
            <div className="flex items-center gap-2 font-semibold text-[15px]">
              <BarChart3 size={17} style={{ color: 'var(--anx-primary)' }} />
              年度阅读热力图（点击日期查看与编辑明细）
            </div>
            <div className="flex items-center gap-1.5 text-[11.5px] opacity-75">
              <span>少</span>
              {[0, 0.25, 0.5, 0.75, 1].map((lv, idx) => (
                <span
                  key={idx}
                  className="inline-block h-3 w-3 rounded-[3px] border"
                  style={{
                    borderColor: 'var(--anx-outline-variant)',
                    backgroundColor: lv === 0 ? 'var(--anx-surface)' : 'var(--anx-primary)',
                    opacity: lv === 0 ? 1 : lv,
                  }}
                />
              ))}
              <span>多</span>
            </div>
          </div>

          <div className="overflow-x-auto pb-1">
            <div className="inline-flex gap-1">
              <div className="mr-1 flex flex-col gap-1 text-[10.5px] opacity-60">
                <div className="h-4" />
                {['一', '', '三', '', '五', '', '日'].map((lbl, idx) => (
                  <span key={idx} className="flex h-3.5 items-center leading-none">
                    {lbl}
                  </span>
                ))}
              </div>
              {heatmapWeeks.map((week, wIdx) => (
                <div key={wIdx} className="flex flex-col gap-1">
                  <div className="h-4 text-[10px] opacity-65">{week.monthLabel}</div>
                  {week.days.map((day) => {
                    const level =
                      day.future || day.seconds <= 0
                        ? 0
                        : day.seconds < 600
                          ? 0.25
                          : day.seconds < 1800
                            ? 0.5
                            : day.seconds < 3600
                              ? 0.75
                              : 1;
                    const isSelected = selectedDate === day.date;
                    return (
                      <button
                        key={day.date}
                        type="button"
                        disabled={day.future}
                        onClick={() => {
                          setSelectedDate((cur) => (cur === day.date ? null : day.date));
                          setSelectedBookKey(null);
                        }}
                        title={`${day.date}：${formatDuration(day.seconds)}`}
                        className="h-3.5 w-3.5 rounded-[3px] border transition-transform hover:scale-125 disabled:opacity-20"
                        style={{
                          borderColor: isSelected
                            ? 'var(--anx-on-surface)'
                            : 'var(--anx-outline-variant)',
                          backgroundColor:
                            level === 0 ? 'var(--anx-surface)' : 'var(--anx-primary)',
                          opacity: level === 0 ? 1 : level,
                        }}
                      />
                    );
                  })}
                </div>
              ))}
            </div>
          </div>
        </div>

        {/* Two-column Bottom Section: Book Ranking + Daily Duration Editor */}
        <div className="grid grid-cols-1 gap-4 lg:grid-cols-2">
          {/* Book Reading Ranking */}
          <div className="anx-panel p-4">
            <div className="mb-3 flex items-center justify-between">
              <div className="font-semibold text-[15px]">
                书籍阅读排行（{period === 'all' ? '全部时间' : chartBundle.title}）
              </div>
              {selectedBookKey && (
                <button
                  type="button"
                  onClick={() => setSelectedBookKey(null)}
                  className="text-[12px] hover:underline"
                  style={{ color: 'var(--anx-primary)' }}
                >
                  显示全部书籍
                </button>
              )}
            </div>
            {rankedBooks.length === 0 ? (
              <div className="py-8 text-center text-[13.5px] opacity-65">
                该时间段暂无阅读时长记录。
              </div>
            ) : (
              <div className="space-y-2.5">
                {rankedBooks.map((item, i) => {
                  const maxSec = rankedBooks[0]?.seconds || 1;
                  const widthPct = Math.max(4, Math.round((item.seconds / maxSec) * 100));
                  const isFocused = selectedBookKey === item.bookKey;
                  return (
                    <div
                      key={item.bookKey}
                      className="rounded-xl p-2.5 transition-colors"
                      style={{
                        backgroundColor: isFocused
                          ? 'var(--anx-primary-container)'
                          : 'var(--anx-surface)',
                      }}
                    >
                      <div className="flex items-center gap-3">
                        {item.book?.hasCover ? (
                          <img
                            src={bookCoverUrl(item.book)}
                            alt={item.book.title}
                            className="h-11 w-8 shrink-0 rounded object-cover"
                          />
                        ) : (
                          <div
                            className="flex h-11 w-8 shrink-0 items-center justify-center rounded text-[11px] font-semibold"
                            style={{
                              backgroundColor: 'var(--anx-primary-container)',
                              color: 'var(--anx-on-primary-container)',
                            }}
                          >
                            {i + 1}
                          </div>
                        )}
                        <div className="min-w-0 flex-1">
                          <div className="flex items-center justify-between gap-2 text-[13.5px]">
                            <button
                              type="button"
                              onClick={() =>
                                navigate(`/read/${encodeURIComponent(item.bookKey)}`)
                              }
                              className="truncate text-left font-medium hover:underline"
                            >
                              {i + 1}. {item.book?.title ?? item.bookKey}
                            </button>
                            <div className="flex shrink-0 items-center gap-1.5">
                              <span
                                className="text-[12.5px] font-medium"
                                style={{ color: 'var(--anx-on-surface-variant)' }}
                              >
                                {formatDuration(item.seconds)}
                              </span>
                              <button
                                type="button"
                                onClick={() => {
                                  setSelectedBookKey(item.bookKey);
                                  setSelectedDate(null);
                                }}
                                className="rounded-md p-1 opacity-70 hover:opacity-100"
                                title="查看与编辑本书每日时长"
                              >
                                <Edit3 size={14} />
                              </button>
                            </div>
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
                        </div>
                      </div>
                    </div>
                  );
                })}
              </div>
            )}
          </div>

          {/* Daily Reading Time Detail & Editor */}
          <div className="anx-panel p-4">
            <div className="mb-3 flex flex-wrap items-center justify-between gap-2">
              <div className="font-semibold text-[15px]">
                每日时长明细与编辑
                {selectedDate ? ` · ${selectedDate}` : ''}
                {selectedBookKey
                  ? ` · ${bookMap.get(selectedBookKey)?.title ?? selectedBookKey}`
                  : ''}
              </div>
              {(selectedDate || selectedBookKey) && (
                <button
                  type="button"
                  onClick={() => {
                    setSelectedDate(null);
                    setSelectedBookKey(null);
                  }}
                  className="text-[12px] hover:underline"
                  style={{ color: 'var(--anx-primary)' }}
                >
                  清除筛选
                </button>
              )}
            </div>

            {filteredEntries.length === 0 ? (
              <div className="py-8 text-center text-[13.5px] opacity-65">
                当前筛选下无阅读明细，可点击右上角「补录/编辑时长」。
              </div>
            ) : (
              <div className="max-h-96 space-y-2 overflow-y-auto pr-1">
                {filteredEntries.map((entry) => {
                  const book = bookMap.get(entry.bookKey);
                  const isEditing =
                    editingEntry?.bookKey === entry.bookKey &&
                    editingEntry?.date === entry.date;
                  return (
                    <div
                      key={`${entry.bookKey}|${entry.date}`}
                      data-testid={`rt-row-${entry.date}`}
                      className="flex flex-wrap items-center justify-between gap-2 rounded-xl border px-3 py-2 text-[13px]"
                      style={{
                        backgroundColor: 'var(--anx-surface)',
                        borderColor: 'var(--anx-outline-variant)',
                      }}
                    >
                      <div className="min-w-0 flex-1">
                        <div className="truncate font-medium">
                          {book?.title ?? entry.bookKey}
                        </div>
                        <div
                          className="text-[11.5px]"
                          style={{ color: 'var(--anx-on-surface-variant)' }}
                        >
                          {entry.date}
                        </div>
                      </div>

                      {isEditing ? (
                        <form
                          onSubmit={(e) => {
                            e.preventDefault();
                            const mins = Number.parseFloat(editingEntry.minutes);
                            if (Number.isFinite(mins) && mins >= 0) {
                              setTimeMut.mutate({
                                bookKey: entry.bookKey,
                                date: entry.date,
                                seconds: Math.round(mins * 60),
                              });
                            }
                          }}
                          className="flex items-center gap-1.5"
                        >
                          <input
                            type="number"
                            min={0}
                            max={1440}
                            step={1}
                            value={editingEntry.minutes}
                            onChange={(e) =>
                              setEditingEntry({ ...editingEntry, minutes: e.target.value })
                            }
                            className="w-16 rounded-lg border px-2 py-1 text-center text-[12.5px] outline-none"
                            style={{
                              backgroundColor: 'var(--anx-surface-container)',
                              borderColor: 'var(--anx-primary)',
                            }}
                          />
                          <span className="text-[12px]">分钟</span>
                          <button
                            type="submit"
                            className="rounded-lg px-2.5 py-1 text-[12px] font-medium"
                            style={{
                              backgroundColor: 'var(--anx-primary)',
                              color: 'var(--anx-on-primary)',
                            }}
                          >
                            保存
                          </button>
                          <button
                            type="button"
                            onClick={() => setEditingEntry(null)}
                            className="rounded p-1 opacity-65 hover:opacity-100"
                          >
                            <X size={14} />
                          </button>
                        </form>
                      ) : (
                        <div className="flex items-center gap-1.5">
                          <span className="font-semibold">
                            {formatDuration(entry.seconds)}
                          </span>
                          <button
                            type="button"
                            data-testid={`rt-edit-${entry.date}`}
                            onClick={() =>
                              setEditingEntry({
                                bookKey: entry.bookKey,
                                date: entry.date,
                                minutes: String(Math.max(1, Math.round(entry.seconds / 60))),
                              })
                            }
                            className="rounded p-1 opacity-70 hover:opacity-100"
                            title="修改时长"
                          >
                            <Edit3 size={14} />
                          </button>
                          <button
                            type="button"
                            data-testid={`rt-del-${entry.date}`}
                            onClick={() =>
                              deleteTimeMut.mutate({
                                bookKey: entry.bookKey,
                                date: entry.date,
                              })
                            }
                            className="rounded p-1 opacity-60 hover:text-red-600 hover:opacity-100"
                            title="清除当日记录"
                          >
                            <Trash2 size={14} />
                          </button>
                        </div>
                      )}
                    </div>
                  );
                })}
              </div>
            )}
          </div>
        </div>
      </div>

      {/* Add/Edit Manual Reading Time Modal */}
      {addingManual && (
        <div
          className="fixed inset-0 z-50 flex items-center justify-center bg-black/45 p-4"
          onClick={() => setAddingManual(false)}
        >
          <form
            onSubmit={(e) => {
              e.preventDefault();
              const mins = Number.parseFloat(manualMinutes);
              if (!manualBookKey || !Number.isFinite(mins) || mins < 0) return;
              setTimeMut.mutate({
                bookKey: manualBookKey,
                date: manualDate,
                seconds: Math.round(mins * 60),
              });
            }}
            onClick={(e) => e.stopPropagation()}
            className="anx-panel w-full max-w-md space-y-3.5 p-5 shadow-2xl"
          >
            <div className="flex items-center justify-between">
              <div className="font-semibold text-[16px]">设置/补录单日阅读时长</div>
              <button type="button" onClick={() => setAddingManual(false)}>
                <X size={18} />
              </button>
            </div>
            <div>
              <label className="mb-1 block text-[12.5px] opacity-75">选择书籍</label>
              <select
                value={manualBookKey}
                onChange={(e) => setManualBookKey(e.target.value)}
                className="h-10 w-full rounded-xl border px-3 text-[13.5px] outline-none"
                style={{
                  backgroundColor: 'var(--anx-surface)',
                  borderColor: 'var(--anx-outline-variant)',
                }}
              >
                {books.map((b) => (
                  <option key={b.bookKey} value={b.bookKey}>
                    {b.title}
                  </option>
                ))}
              </select>
            </div>
            <div className="grid grid-cols-2 gap-3">
              <div>
                <label className="mb-1 block text-[12.5px] opacity-75">日期</label>
                <input
                  type="date"
                  value={manualDate}
                  onChange={(e) => setManualDate(e.target.value)}
                  className="h-10 w-full rounded-xl border px-3 text-[13.5px] outline-none"
                  style={{
                    backgroundColor: 'var(--anx-surface)',
                    borderColor: 'var(--anx-outline-variant)',
                  }}
                />
              </div>
              <div>
                <label className="mb-1 block text-[12.5px] opacity-75">当日净时长（分钟）</label>
                <input
                  type="number"
                  min={0}
                  max={1440}
                  value={manualMinutes}
                  onChange={(e) => setManualMinutes(e.target.value)}
                  className="h-10 w-full rounded-xl border px-3 text-[13.5px] outline-none"
                  style={{
                    backgroundColor: 'var(--anx-surface)',
                    borderColor: 'var(--anx-outline-variant)',
                  }}
                />
              </div>
            </div>
            <div className="flex justify-end gap-2 pt-1">
              <button
                type="button"
                onClick={() => setAddingManual(false)}
                className="rounded-xl border px-3.5 py-1.5 text-[13px]"
                style={{ borderColor: 'var(--anx-outline-variant)' }}
              >
                取消
              </button>
              <button
                type="submit"
                data-testid="stats-save-time-btn"
                className="rounded-xl px-4 py-1.5 text-[13px] font-medium"
                style={{
                  backgroundColor: 'var(--anx-primary)',
                  color: 'var(--anx-on-primary)',
                }}
              >
                保存并同步
              </button>
            </div>
          </form>
        </div>
      )}
    </div>
  );
}
