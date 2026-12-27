import { useAnxTheme } from '../theme/ThemeContext';
import { StatisticsDashboard } from '../components/StatisticsDashboard';
import { ReadingTimeEditor, exactDuration } from '../components/ReadingTimeEditor';
import React, { useMemo, useState } from 'react';
import { useMutation, useQuery, useQueryClient } from '@tanstack/react-query';
import { BarChart3, ChevronLeft, ChevronRight, Edit3, Plus, Trash2 } from 'lucide-react';
import { Bar, BarChart, CartesianGrid, ResponsiveContainer, Tooltip, XAxis, YAxis } from 'recharts';
import { useNavigate } from 'react-router-dom';
import { BookDetail } from '../components/ShelfDialogs';
import { api, ApiError, requestJson, bookCoverUrl } from '../api/client';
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
  const { reduceMotion } = useAnxTheme();
  const [todayIso, setToday] = useState(() => formatLocalDateIso());
  const entriesContainer = React.useRef<HTMLDivElement>(null);
  const details = React.useRef<HTMLDivElement>(null);
  const heatmap = React.useRef<HTMLDivElement>(null);
  const [rankLimit, setRankLimit] = useState(30);
  const [entryLimit, setEntryLimit] = useState(60);
  React.useEffect(() => {
    const checkDate = () => {
      const now = new Date();
      const date = formatLocalDateIso(now);
      if (date === todayIso) return;
      setToday(date);
      // Only follow the live date, not a period chosen in the history.
      setAnchorDate((previous) => (formatLocalDateIso(previous) === todayIso ? now : previous));
    };
    const timer = window.setInterval(checkDate, 30000);
    window.addEventListener('focus', checkDate);
    document.addEventListener('visibilitychange', checkDate);
    return () => {
      window.clearInterval(timer);
      window.removeEventListener('focus', checkDate);
      document.removeEventListener('visibilitychange', checkDate);
    };
  }, [todayIso]);

  const [period, setPeriod] = useState<PeriodMode>('week');
  const [anchorDate, setAnchorDate] = useState<Date>(() => new Date());
  const [selectedDate, setSelectedDate] = useState<string | null>(null);
  const [selectedBookKey, setSelectedBookKey] = useState<string | null>(null);
  const [editingEntry, setEditingEntry] = useState<ReadingTimeEntry | null>(null);
  const reveal = () =>
    window.requestAnimationFrame(() => details.current?.scrollIntoView({ block: 'start' }));
  function focusBook(key: string) {
    setSelectedBookKey(key);
    reveal();
  }

  const statsQuery = useQuery({
    queryKey: ['statistics', todayIso],
    queryFn: () => api.getStatistics(todayIso),
  });
  const booksQuery = useQuery({
    queryKey: ['books', 'stats'],
    queryFn: () => api.listBooks({ sort: 'recent' }),
  });

  const [detail, setDetail] = useState<CloudBook | null>(null);
  const [message, setMessage] = useState('');
  const groups = useQuery({ queryKey: ['groups'], queryFn: api.listGroups, enabled: !!detail });
  const tags = useQuery({ queryKey: ['tags'], queryFn: api.listTags, enabled: !!detail });
  type Receipt = { seq: number; removed: Record<string, number> };
  type Change = {
    bookKey: string;
    label: string;
    from?: string;
    to?: string;
    expectedSeconds?: number;
    observedSeq?: number;
    receipt?: Receipt;
  };
  const [deleted, setDeleted] = useState<Change[]>([]);
  const deleteTimeMut = useMutation({
    mutationFn: ({ bookKey, from, to, expectedSeconds, observedSeq, receipt }: Change) =>
      requestJson<Receipt>('/api/reading-time/period', {
        method: 'POST',
        body: JSON.stringify({
          bookKey,
          from,
          to,
          expectedSeconds,
          observedSeq,
          seq: receipt?.seq,
          undo: receipt?.removed,
        }),
      }),
    onSuccess: (receipt, change) => {
      setDeleted((list) =>
        change.receipt
          ? list.filter((i) => i.receipt?.seq !== change.receipt?.seq)
          : [{ ...change, receipt }, ...list],
      );
    },
    onSettled: async (_, __, change) => {
      await Promise.all(
        [['book', change.bookKey], ['statistics'], ['books']].map((queryKey) =>
          queryClient.invalidateQueries({ queryKey }),
        ),
      );
    },
  });
  const remove = (book: CloudBook | undefined, seconds: number, day?: string) => {
    if (!book) return;
    const label = '《' + book.title + '》 · ' + (day ?? chartBundle.title) + ' · ' + exactDuration(seconds);
    if (window.confirm('清除 ' + label + ' 的阅读记录？所有设备都将同步，可在本页撤销。'))
      deleteTimeMut.mutate({
        bookKey: book.bookKey,
        label,
        from: day ?? chartBundle.rangeStart,
        to: day ?? chartBundle.rangeEnd,
        expectedSeconds: seconds,
        observedSeq: stats?.latestSeq,
      });
  };
  const stats = statsQuery.data;
  const books = booksQuery.data?.books ?? [];
  const bookMap = useMemo(() => new Map<string, CloudBook>(books.map((b) => [b.bookKey, b])), [books]);
  React.useEffect(() => {
    if (!booksQuery.isSuccess) return;
    if (selectedBookKey && !bookMap.has(selectedBookKey)) setSelectedBookKey(null);
    if (detail && !bookMap.has(detail.bookKey)) setDetail(null);
    if (editingEntry && !bookMap.has(editingEntry.bookKey)) setEditingEntry(null);
  }, [bookMap, booksQuery.isSuccess, selectedBookKey, detail, editingEntry]);
  const entries = useMemo<ReadingTimeEntry[]>(() => stats?.entries ?? [], [stats]);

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
          minutes: sec / 60,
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
          minutes: sec / 60,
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
          minutes: byMonth[m] / 60,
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
          minutes: sec / 60,
        });
      }
      title = '全部历史年份';
    }

    const periodSeconds = rows.reduce((acc, r) => acc + r.seconds, 0);
    const activeInPeriod = Object.keys(byDate).filter(
      (d) => byDate[d] > 0 && (period === 'all' || (d >= rangeStart && d <= rangeEnd)),
    ).length;
    return { rows, title, rangeStart, rangeEnd, periodSeconds, activeInPeriod };
  }, [stats, period, anchorDate]);

  // Rank books either for the selected period or all time
  const rankedBooks = useMemo(() => {
    const totals = new Map<string, number>();
    if (selectedDate) {
      for (const e of entries) if (e.date === selectedDate) totals.set(e.bookKey, e.seconds);
    } else if (period === 'all' || entries.length === 0) {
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
      .filter(([key, sec]) => sec > 0 && bookMap.has(key))
      .sort((a, b) => b[1] - a[1])
      .map(([bookKey, seconds]) => ({
        bookKey,
        seconds,
        book: bookMap.get(bookKey),
      }));
  }, [stats, entries, period, selectedDate, chartBundle.rangeStart, chartBundle.rangeEnd, bookMap]);

  const heatmapWeeks = useMemo(() => {
    const byDate = stats?.byDate ?? {};
    const year = anchorDate.getFullYear();
    const start = new Date(year, 0, 1);
    const end = new Date(year, 11, 31);
    const alignedStart = startOfWeek(start);
    const weeks: Array<{
      monthLabel: string;
      days: Array<{ date: string; seconds: number; future: boolean }>;
    }> = [];

    let cur = alignedStart;
    let prevMonth = -1;
    while (cur <= end) {
      const days: Array<{ date: string; seconds: number; future: boolean }> = [];
      const firstMonth = addDays(cur, 6).getMonth();
      const monthLabel = firstMonth !== prevMonth && addDays(cur, 6) <= end ? `${firstMonth + 1}月` : '';
      prevMonth = firstMonth;
      for (let i = 0; i < 7; i++) {
        const d = addDays(cur, i);
        const iso = formatLocalDateIso(d);
        days.push({
          date: iso,
          seconds: byDate[iso] ?? 0,
          future: d > end || d < start || iso > todayIso,
        });
      }
      weeks.push({ monthLabel, days });
      cur = addDays(cur, 7);
    }
    return weeks;
  }, [stats, anchorDate, todayIso]);

  // Entries shown in the Detail / Editor drawer
  const filteredEntries = useMemo(() => {
    let list = entries.filter((e) => bookMap.has(e.bookKey));
    if (selectedDate) list = list.filter((e) => e.date === selectedDate);
    if (selectedBookKey) list = list.filter((e) => e.bookKey === selectedBookKey);
    if (!selectedDate && period !== 'all')
      list = list.filter((e) => e.date >= chartBundle.rangeStart && e.date <= chartBundle.rangeEnd);
    return list;
  }, [entries, bookMap, selectedDate, selectedBookKey, period, chartBundle]);
  React.useEffect(() => {
    entriesContainer.current?.scrollTo(0, 0);
    setEntryLimit(60);
    setRankLimit(30);
  }, [period, anchorDate, selectedDate, selectedBookKey]);
  React.useEffect(() => {
    const map = heatmap.current;
    const target = map?.querySelector<HTMLElement>('[data-today="true"]');
    if (map && target) map.scrollLeft = target.offsetLeft - map.clientWidth * 0.68;
  }, [anchorDate, todayIso, statsQuery.isSuccess, booksQuery.isSuccess]);
  React.useEffect(() => {
    setSelectedDate(null);
  }, [anchorDate, period]);

  const shiftPeriod = (delta: number) => {
    setAnchorDate((prev) => {
      if (period === 'week') return addDays(prev, delta * 7);
      if (period === 'month') return new Date(prev.getFullYear(), prev.getMonth() + delta, 1);
      if (period === 'year') return new Date(prev.getFullYear() + delta, 0, 1);
      return prev;
    });
  };

  if (statsQuery.isError || booksQuery.isError)
    return (
      <div className="anx-panel m-4 p-4" role="alert">
        暂时无法读取统计。
        <button
          onClick={() => {
            void statsQuery.refetch();
            void booksQuery.refetch();
          }}
        >
          重试
        </button>
      </div>
    );
  if (!stats || !booksQuery.data) return <p className="p-5">正在读取统计…</p>;

  return (
    <div className="anx-stats mx-auto flex h-full w-full max-w-6xl flex-col overflow-hidden">
      <header className="flex flex-wrap items-center justify-between gap-3 px-5 pb-3 pt-4">
        <div>
          <h1 className="font-semibold text-[24px]">阅读统计</h1>
          <p className="text-[12.5px]" style={{ color: 'var(--anx-on-surface-variant)' }}>
            今天 {formatDuration(stats.todaySeconds ?? 0)} · 累计 {formatDuration(stats.totalSeconds)}
          </p>
        </div>
        <button
          type="button"
          data-testid="stats-add-time-btn"
          onClick={() => {
            setEditingEntry({
              bookKey: selectedBookKey && bookMap.has(selectedBookKey) ? selectedBookKey : books[0].bookKey,
              date: selectedDate ?? todayIso,
              seconds: 1800,
            });
          }}
          disabled={books.length === 0}
          className="flex h-10 items-center gap-1.5 rounded-full px-4 text-[13.5px] font-medium disabled:opacity-45"
          style={{
            backgroundColor: 'var(--anx-primary)',
            color: 'var(--anx-on-primary)',
          }}
        >
          <Plus size={16} />
          补录时长
        </button>
      </header>

      {message && (
        <button className="p-2 text-sm" role="status" onClick={() => setMessage('')}>
          {message} · 关闭
        </button>
      )}
      {deleteTimeMut.isError && (
        <p role="alert" className="p-2 text-sm">
          {deleteTimeMut.error instanceof ApiError && deleteTimeMut.error.status === 409
            ? '其他设备刚更新了时长，请核对新记录后重试。'
            : '操作失败，请检查连接后重试。'}
        </p>
      )}
      {deleted.length > 0 && (
        <div className="max-h-28 overflow-y-auto px-5 pb-2 text-sm">
          {deleted.map((change) => (
            <div key={change.receipt!.seq} className="flex items-center justify-between gap-2">
              <span className="truncate" title={change.label}>
                已清除 {change.label}
              </span>
              <button
                className="shrink-0 p-1"
                disabled={deleteTimeMut.isPending}
                onClick={() => deleteTimeMut.mutate(change)}
              >
                撤销
              </button>
            </div>
          ))}
        </div>
      )}
      <div className="flex-1 space-y-4 overflow-y-auto px-3 pb-8 sm:px-5">
        {(Object.keys(stats.byBook).some((key) => !bookMap.has(key)) ||
          (stats.totalNotes ?? 0) > books.reduce((total, b) => total + b.noteCount, 0)) && (
          <p className="text-xs opacity-75">累计数据保留已移除书籍的记录。排行和明细只显示当前书架上的书。</p>
        )}
        {/* Period Switcher + Recharts Bar Chart */}
        <div className="anx-panel p-4">
          <div className="mb-4 flex flex-wrap items-center justify-between gap-3">
            <div className="flex flex-wrap items-center gap-2">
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
                    aria-pressed={period === m}
                    onClick={() => setPeriod(m)}
                    className="rounded-full px-3.5 py-1 font-medium"
                    style={{
                      backgroundColor: period === m ? 'var(--anx-primary-container)' : 'transparent',
                      color:
                        period === m ? 'var(--anx-on-primary-container)' : 'var(--anx-on-surface-variant)',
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
                    disabled={chartBundle.rangeEnd >= todayIso}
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
              <div className="text-[12px]" style={{ color: 'var(--anx-on-surface-variant)' }}>
                阅读 {chartBundle.activeInPeriod} 天
              </div>
            </div>
          </div>

          <div className="h-60 w-full">
            <ResponsiveContainer width="100%" height="100%">
              <BarChart data={chartBundle.rows} margin={{ top: 8, right: 12, left: -12, bottom: 0 }}>
                <CartesianGrid strokeDasharray="3 3" vertical={false} stroke="var(--anx-outline-variant)" />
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
                  isAnimationActive={!reduceMotion}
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
                  isAnimationActive={!reduceMotion}
                  dataKey="minutes"
                  fill="var(--anx-primary)"
                  radius={[6, 6, 0, 0]}
                  maxBarSize={36}
                  onClick={(barData) => {
                    const key = barData.payload?.key;
                    if (!key) return;
                    if (key.length === 10) {
                      setSelectedDate(key);
                      setSelectedBookKey(null);
                      reveal();
                    } else {
                      setAnchorDate(new Date(Number(key.slice(0, 4)), Number(key.slice(5, 7) || 1) - 1, 1));
                      setPeriod(key.length === 4 ? 'year' : 'month');
                    }
                  }}
                />
              </BarChart>
            </ResponsiveContainer>
          </div>
        </div>

        <StatisticsDashboard
          stats={stats}
          books={books}
          periodSeconds={selectedDate ? (stats.byDate[selectedDate] ?? 0) : chartBundle.periodSeconds}
          days={selectedDate ? (stats.byDate[selectedDate] ? 1 : 0) : chartBundle.activeInPeriod}
          top={rankedBooks[0]}
          showDetails={focusBook}
        />
        <div className="anx-panel p-4">
          <div className="mb-3 flex flex-wrap items-center justify-between gap-2">
            <div className="flex items-center gap-2 font-semibold text-[15px]">
              <BarChart3 size={17} style={{ color: 'var(--anx-primary)' }} />
              <button
                onClick={() => setAnchorDate(new Date(anchorDate.getFullYear() - 1, 0, 1))}
                aria-label="上一年"
              >
                <ChevronLeft size={18} />
              </button>
              {anchorDate.getFullYear()} 年阅读热力图
              <button
                disabled={anchorDate.getFullYear() >= new Date().getFullYear()}
                onClick={() => setAnchorDate(new Date(anchorDate.getFullYear() + 1, 0, 1))}
                aria-label="下一年"
              >
                <ChevronRight size={18} />
              </button>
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

          <div ref={heatmap} className="relative overflow-x-auto pb-1">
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
                  <div className="h-4 w-3.5 whitespace-nowrap text-[10px] opacity-65">{week.monthLabel}</div>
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
                        data-today={day.date === todayIso}
                        aria-label={day.date}
                        aria-pressed={isSelected}
                        onClick={() => {
                          setSelectedDate((cur) => (cur === day.date ? null : day.date));
                          setSelectedBookKey(null);
                          reveal();
                        }}
                        title={`${day.date}：${formatDuration(day.seconds)}`}
                        className="anx-day h-3.5 w-3.5 rounded-[3px] border transition-transform hover:scale-125 disabled:opacity-20"
                        style={{
                          borderColor: isSelected ? 'var(--anx-on-surface)' : 'var(--anx-outline-variant)',
                          backgroundColor: level === 0 ? 'var(--anx-surface)' : 'var(--anx-primary)',
                          opacity: day.future ? 0.12 : level === 0 ? 1 : level,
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
          <div className="anx-panel min-w-0 p-4">
            <div className="mb-3 flex items-center justify-between">
              <div className="font-semibold text-[15px]">
                书籍阅读排行（{selectedDate ?? (period === 'all' ? '全部时间' : chartBundle.title)}）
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
              <div className="py-8 text-center text-[13.5px] opacity-65">该时间段暂无阅读时长记录。</div>
            ) : (
              <div className="space-y-2.5">
                {rankedBooks.slice(0, rankLimit).map((item, i) => {
                  const maxSec = rankedBooks[0]?.seconds || 1;
                  const widthPct = Math.max(4, Math.round((item.seconds / maxSec) * 100));
                  const isFocused = selectedBookKey === item.bookKey;
                  return (
                    <div
                      key={item.bookKey}
                      className="rounded-xl p-2.5 transition-colors"
                      style={{
                        backgroundColor: isFocused ? 'var(--anx-primary-container)' : 'var(--anx-surface)',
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
                          <div className="flex flex-col items-start justify-between text-[13.5px] sm:flex-row sm:items-center sm:gap-2">
                            <button
                              type="button"
                              onClick={() => setDetail(item.book ?? null)}
                              disabled={!item.book}
                              className="min-w-0 max-w-full truncate text-left font-medium hover:underline"
                            >
                              {item.book?.hasCover ? i + 1 + '. ' : ''}
                              {item.book?.title ?? '已移除的书'}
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
                                  focusBook(item.bookKey);
                                }}
                                className="rounded-md p-1 opacity-70 hover:opacity-100"
                                title="查看与编辑本书每日时长"
                              >
                                <Edit3 size={14} />
                              </button>
                              <button
                                type="button"
                                className="rounded-md p-1 opacity-70 hover:opacity-100"
                                title="清除本时段记录"
                                disabled={!item.book || deleteTimeMut.isPending}
                                onClick={() => remove(item.book, item.seconds, selectedDate ?? undefined)}
                              >
                                <Trash2 size={14} />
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
                {rankLimit < rankedBooks.length && (
                  <button onClick={() => setRankLimit(rankLimit + 30)}>
                    更多书籍（共 {rankedBooks.length} 本）
                  </button>
                )}
              </div>
            )}
          </div>

          <div className="anx-panel min-w-0 p-4" ref={details}>
            <div className="mb-3 flex flex-wrap items-center justify-between gap-2">
              <div className="font-semibold text-[15px]">
                每日明细
                {selectedDate ? ` · ${selectedDate}` : ''}
                {selectedBookKey ? ` · ${bookMap.get(selectedBookKey)?.title ?? selectedBookKey}` : ''}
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
              <div className="py-8 text-center text-[13.5px] opacity-65">当前筛选下无阅读明细。</div>
            ) : (
              <div ref={entriesContainer} className="max-h-96 space-y-2 overflow-y-auto pr-1">
                {filteredEntries.slice(0, entryLimit).map((entry) => {
                  const book = bookMap.get(entry.bookKey);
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
                      <div className="min-w-[7rem] flex-1">
                        <div className="truncate font-medium">{book?.title ?? entry.bookKey}</div>
                        <div className="text-[11.5px]" style={{ color: 'var(--anx-on-surface-variant)' }}>
                          {entry.date}
                        </div>
                      </div>

                      <div className="flex items-center">
                        <span className="tabular-nums">{exactDuration(entry.seconds)}</span>
                        <button
                          data-testid={`rt-edit-${entry.date}`}
                          title="修改时长"
                          disabled={!book || deleteTimeMut.isPending}
                          className="grid place-items-center"
                          onClick={() => setEditingEntry(entry)}
                        >
                          <Edit3 size={16} />
                        </button>
                        <button
                          data-testid={`rt-del-${entry.date}`}
                          title="清除当日记录"
                          disabled={!book || deleteTimeMut.isPending}
                          className="grid place-items-center"
                          onClick={() => remove(book, entry.seconds, entry.date)}
                        >
                          <Trash2 size={16} />
                        </button>
                      </div>
                    </div>
                  );
                })}
                {entryLimit < filteredEntries.length && (
                  <button onClick={() => setEntryLimit(entryLimit + 60)}>
                    更多明细（共 {filteredEntries.length} 条）
                  </button>
                )}
              </div>
            )}
          </div>
        </div>
      </div>

      {detail && (
        <BookDetail
          book={detail}
          books={books}
          groups={(groups.data?.groups ?? []).filter((g) => g.groupKey !== 'group:root')}
          tags={tags.data?.tags ?? []}
          open={() => navigate('/read/' + encodeURIComponent(detail.bookKey))}
          close={() => setDetail(null)}
          done={(msg) => {
            setMessage(msg);
            setDetail(null);
            for (const key of ['books', 'book', 'groups', 'tags', 'notes', 'statistics'])
              void queryClient.invalidateQueries({ queryKey: [key] });
          }}
        />
      )}
      {editingEntry && (
        <ReadingTimeEditor
          books={books}
          entries={entries}
          initial={editingEntry}
          observedSeq={stats.latestSeq}
          today={todayIso}
          close={() => setEditingEntry(null)}
        />
      )}
    </div>
  );
}
