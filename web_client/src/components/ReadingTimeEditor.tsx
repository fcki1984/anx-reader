import { useEffect, useRef, useState } from 'react';
import { useMutation, useQueryClient } from '@tanstack/react-query';
import { api, ApiError, readingCache } from '../api/client';
import type { CloudBook, ReadingTimeEntry } from '../api/types';

export function exactDuration(seconds: number) {
  return [Math.floor(seconds / 3600), Math.floor(seconds / 60) % 60, seconds % 60]
    .map((n) => String(n).padStart(2, '0'))
    .join(':');
}

export function ReadingTimeEditor({
  books,
  entries,
  initial,
  today,
  observedSeq,
  close,
}: {
  books: CloudBook[];
  entries: ReadingTimeEntry[];
  initial: ReadingTimeEntry;
  today: string;
  observedSeq?: number;
  close: () => void;
}) {
  const ref = useRef<HTMLDialogElement>(null);
  const client = useQueryClient();
  const [bookKey, setBook] = useState(initial.bookKey);
  const [date, setDate] = useState(initial.date);
  const [minutes, setMinutes] = useState(String(Math.floor(initial.seconds / 60)));
  const [seconds, setSeconds] = useState(String(initial.seconds % 60));
  const target = Number(minutes) * 60 + Number(seconds);
  const valid = minutes !== '' && seconds !== '' && Number.isSafeInteger(target) && target > 0 &&
    Number.isInteger(Number(minutes)) && Number(minutes) >= 0 &&
    Number.isInteger(Number(seconds)) && Number(seconds) >= 0 && Number(seconds) < 60;
  // The target and revision belong to the same snapshot. A background
  // refresh must not silently authorize overwriting someone else's reading.
  const [snapshot] = useState(() => ({ entries, observedSeq }));
  const old = snapshot.entries.find((e) => e.bookKey === bookKey && e.date === date)?.seconds ?? 0;
  useEffect(() => {
    const dialog = ref.current!;
    dialog.showModal();
    return () => dialog.close();
  }, []);
  const save = useMutation({
    mutationFn: api.setReadingTime,
    onMutate: readingCache.scope,
    onSettled: async (receipt, error, submitted, scope) => {
      if (scope !== readingCache.scope()) return;
      await readingCache.settleTime(client, submitted.bookKey, receipt);
      if (!error) close();
    },
  });
  const changed = save.error instanceof ApiError && save.error.status === 409;
  return (
    <dialog
      ref={ref}
      className="anx-panel m-auto w-[min(94vw,420px)] p-5 backdrop:bg-black/40"
      onCancel={(e) => {
        e.preventDefault();
        if (!save.isPending) close();
      }}
    >
      <form
        className="space-y-4"
        onSubmit={(e) => {
          e.preventDefault();
          if (changed || !valid || target === old || save.isPending) return;
          if (
            old &&
            !window.confirm(
              '将这一天的总时长从 ' + exactDuration(old) + ' 改为 ' + exactDuration(target) + '？',
            )
          )
            return;
          save.mutate({ bookKey, date, seconds: target, observedSeq: snapshot.observedSeq });
        }}
      >
        <h2 className="text-lg font-semibold">设置单日阅读时长</h2>
        <label className="block">
          书籍
          <select
            required
            className="anx-field"
            disabled={save.isPending}
            value={bookKey}
            onChange={(e) => setBook(e.target.value)}
          >
            {books.map((b) => (
              <option key={b.bookKey} value={b.bookKey}>
                {b.title}
                {b.author ? ' · ' + b.author : ''}
              </option>
            ))}
          </select>
        </label>
        <label className="block">
          日期
          <input
            required
            type="date"
            disabled={save.isPending}
            className="anx-field"
            value={date}
            max={today}
            onChange={(e) => setDate(e.target.value)}
          />
        </label>
        <p className="text-sm">当前合计 {exactDuration(old)}，保存后替换当天总时长。</p>
        <div className="flex flex-wrap gap-3">
          <label className="min-w-0 flex-[2_1_21ch]">
            分钟
            <input
              required
              type="number"
              min={0}
              disabled={save.isPending}
              value={minutes}
              className="anx-field"
              onChange={(e) => setMinutes(e.target.value)}
            />
          </label>
          <label className="min-w-0 flex-[1_1_5.5rem]">
            秒
            <input
              required
              type="number"
              min={0}
              max={59}
              disabled={save.isPending}
              value={seconds}
              className="anx-field"
              onChange={(e) => setSeconds(e.target.value)}
            />
          </label>
        </div>
        {!valid && (
          <p role="alert">
            {target > Number.MAX_SAFE_INTEGER
              ? '总时长超过可精确保存的范围，请减少时长。'
              : '请填入完整分钟和 0 至 59 秒，合计至少 1 秒。清除记录请使用删除按钮。'}
          </p>
        )}
        {save.isError && (
          <p role="alert">
            {changed ? '时长已更新，请关闭后重新核对记录。' : '未能保存时长，请检查网络或书籍状态后重试。'}
          </p>
        )}
        <div className="flex items-center justify-end gap-3">
          <button type="button" disabled={save.isPending} onClick={close}>
            取消
          </button>
          <button
            className="anx-save"
            data-testid="stats-save-time-btn"
            disabled={changed || save.isPending || !valid || target === old}
          >
            {save.isPending ? '正在保存…' : '保存并同步'}
          </button>
        </div>
      </form>
    </dialog>
  );
}
