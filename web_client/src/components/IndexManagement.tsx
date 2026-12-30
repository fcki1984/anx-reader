import { useEffect, useRef, useState } from 'react';
import { useMutation, useQuery, useQueryClient } from '@tanstack/react-query';
import { Clock, Search } from 'lucide-react';
import { api, ApiError } from '../api/client';
import type { IndexPlan, IndexSchedule, PendingBook } from '../api/types';
import { SemanticIndex, useSemanticIndex } from './SemanticIndex';

const button = 'rounded-full border px-3 py-2 text-sm disabled:opacity-45';
const primary =
  'rounded-full bg-[var(--anx-primary)] px-4 py-2 text-sm text-[var(--anx-on-primary)] disabled:opacity-45';
const scheduleKey = ['searchStatus', 'schedule'];
const labels = {
  running: '运行中',
  complete: '已完成',
  partial: '部分未完成，请检查索引状态',
  interrupted: '已中断',
  failed: '更新失败',
  busy: '已有任务运行，本次跳过',
  modelUnavailable: '未启用可用模型，已跳过语义索引',
};
const modes = { keywords: '关键词', semantic: '语义', both: '关键词和语义' };

function zone(offset: number) {
  const part = (n: number) => String(Math.abs(n)).padStart(2, '0');
  return 'UTC' + (offset < 0 ? '−' : '+') + part(Math.trunc(offset / 60)) + ':' + part(offset % 60);
}

function at(ms: number, offset: number) {
  return new Date(ms + offset * 60000).toISOString().slice(5, 16).replace('T', ' ');
}

function fields(schedule: IndexSchedule): IndexPlan {
  const { revision, enabled, mode, time, utcOffsetMinutes } = schedule;
  return {
    revision,
    enabled,
    mode,
    time,
    utcOffsetMinutes: revision === 0 ? -new Date().getTimezoneOffset() : utcOffsetMinutes,
  };
}

function DailyIndex({ modelAvailable }: { modelAvailable: boolean }) {
  const client = useQueryClient();
  const [draft, setDraft] = useState<IndexPlan>();
  const schedule = useQuery({
    queryKey: scheduleKey,
    queryFn: api.getIndexSchedule,
    staleTime: 0,
    retry: false,
    refetchInterval: (q) => {
      const current = q.state.data;
      if (current?.last?.state === 'running') return 1500;
      return current?.enabled && current.nextRunMs
        ? Math.max(10000, current.nextRunMs - Date.now() + 500)
        : false;
    },
  });
  const result = schedule.data;
  const last = result?.last;
  const lastState = last?.state;
  useEffect(() => {
    if (!lastState) return;
    void client.invalidateQueries({ queryKey: ['searchStatus'], exact: true });
    void client.invalidateQueries({ queryKey: ['searchStatus', 'semanticIndex'] });
    void client.invalidateQueries({ queryKey: ['globalSearch'] });
  }, [client, last?.atMs, lastState]);
  const save = useMutation({
    mutationFn: api.saveIndexSchedule,
    onSuccess: (saved) => {
      client.setQueryData(scheduleKey, saved);
      setDraft(undefined);
    },
    onError: (e) => {
      if (e instanceof ApiError && e.code === 'schedule_changed') void schedule.refetch();
    },
  });
  if (!result)
    return schedule.isError ? (
      <button className={button} type="button" onClick={() => void schedule.refetch()}>
        无法读取定时索引，点击重试
      </button>
    ) : (
      <p>正在读取定时索引…</p>
    );
  const value = draft ?? fields(result);
  const zoneOffset = value.utcOffsetMinutes;
  const conflict = draft && draft.revision !== result.revision;
  const change = (patch: Partial<IndexPlan>) => {
    save.reset();
    const update = { ...value, ...patch };
    setDraft(JSON.stringify(update) === JSON.stringify(fields(result)) ? undefined : update);
  };
  return (
    <section className="anx-panel space-y-3 p-5 text-sm" aria-label="定时索引">
      <fieldset className="space-y-3" disabled={save.isPending}>
        <label className="flex items-center gap-2 text-base font-semibold">
          <Clock size={18} className="text-[var(--anx-primary)]" />
          定时索引
          <input
            type="checkbox"
            className="ml-auto size-5 accent-[var(--anx-primary)]"
            checked={value.enabled}
            onChange={(event) => change({ enabled: event.target.checked, time: value.time || result.time })}
          />
        </label>
        <p className="text-xs leading-relaxed opacity-80">
          默认手动更新。开启后，云服务每天补建缺失或过期的索引，关闭浏览器仍会执行。不会启动
          OCR、下载模型或请求外部服务。
        </p>
        {value.enabled && (
          <>
            <div className="flex flex-wrap items-center gap-2">
              <label className="flex items-center gap-2">
                每天
                <input
                  aria-label="每日执行时间"
                  type="time"
                  className="rounded-lg border bg-transparent p-1.5"
                  required
                  value={value.time}
                  onChange={(e) => change({ time: e.target.value })}
                />
              </label>
              <span className="text-xs opacity-70">{zone(zoneOffset)}</span>
              <select
                aria-label="定时索引类型"
                className="rounded-lg border bg-[var(--anx-surface)] p-2"
                value={value.mode}
                onChange={(e) => change({ mode: e.target.value as IndexPlan['mode'] })}
              >
                {Object.entries(modes).map(([id, title]) => (
                  <option key={id} value={id}>
                    {title}
                  </option>
                ))}
              </select>
            </div>
            {value.mode !== 'keywords' && (
              <p className="text-xs">
                {modelAvailable
                  ? '使用执行时选中的云库嵌入模型。PDF 会先更新与关键词检索共用的正文。'
                  : '尚未启用可用的嵌入模型，语义索引将跳过。可在下方选择模型。'}
              </p>
            )}
          </>
        )}
        {conflict && <p role="alert">另一处已修改计划。请取消当前更改，再按最新设置编辑。</p>}
        {draft && (
          <div className="flex items-center gap-3">
            <button
              type="button"
              className={primary}
              disabled={conflict || (value.enabled && !value.time)}
              onClick={() => save.mutate(value)}
            >
              保存计划
            </button>
            <button
              type="button"
              onClick={() => {
                setDraft(undefined);
                save.reset();
              }}
            >
              取消
            </button>
          </div>
        )}
        {save.isError && !conflict && <p role="alert">定时设置未保存，请重试。</p>}
      </fieldset>
      {!draft && (
        <div role="status" className="text-xs opacity-80">
          {result.enabled && result.nextRunMs
            ? '下次执行 ' + at(result.nextRunMs, zoneOffset) + ' ' + zone(zoneOffset)
            : '仅手动更新'}
        </div>
      )}
      {last && (
        <p className="text-xs leading-relaxed opacity-80">
          上次 {at(last.atMs, zoneOffset)} · {modes[last.mode]} · {labels[last.state]}
          {last.keywords != null && ` · 关键词 ${last.keywords} 本`}
          {last.semantic != null && ` · 语义 ${last.semantic} 本`}
          {last.keywordError && ' · 关键词有未完成项'}
        </p>
      )}
    </section>
  );
}

export function IndexManagement() {
  const client = useQueryClient();
  const semantic = useSemanticIndex();
  const [expanded, setExpanded] = useState(false);
  const [limit, setLimit] = useState(40);
  const status = useQuery({
    queryKey: ['searchStatus'],
    queryFn: api.getSearchStatus,
    staleTime: 0,
    refetchInterval: (q) => (q.state.data?.indexing ? 1000 : false),
  });
  const info = status.data;
  const update = useMutation({
    mutationFn: ({ force, book }: { force?: boolean; book?: PendingBook }) =>
      api.startKeywordIndex(force, book),
    onSuccess: (data) => client.setQueryData(['searchStatus'], data),
    onSettled: () => void client.invalidateQueries({ queryKey: ['searchStatus'] }),
  });
  const running = !!info?.indexing || !!semantic.status?.running || update.isPending;
  const wasRunning = useRef(false);
  useEffect(() => {
    if (wasRunning.current && !running) {
      void client.invalidateQueries({ queryKey: ['searchStatus'] });
      void client.invalidateQueries({ queryKey: ['globalSearch'] });
    }
    wasRunning.current = running;
  }, [client, running]);
  const pending = useQuery({
    queryKey: ['searchStatus', 'pending'],
    queryFn: api.getPendingBooks,
    enabled: expanded && !!info?.pendingBooks && !running,
    staleTime: 0,
  });
  return (
    <div className="space-y-4">
      <section className="anx-panel space-y-3 p-5 text-sm" aria-label="全库关键词索引">
        <h3 className="flex items-center gap-2 text-base font-semibold">
          <Search size={18} className="text-[var(--anx-primary)]" />
          全库关键词索引
        </h3>
        <p className="text-xs leading-relaxed opacity-80">
          书名、笔记和会话可直接搜索。新书或 PDF 文字变更后，更新索引才能检索对应正文。按 Ctrl+K
          打开全库搜索。
        </p>
        {info && (
          <div className="space-y-1 rounded-xl bg-[var(--anx-surface)] p-3" role="status">
            <p>
              {info.indexing ? '正在整理正文' : '正文已就绪'}{' '}
              <strong>
                {info.indexedBooks} / {info.totalBooks}
              </strong>{' '}
              本 · {info.totalPassages} 段
            </p>
            <p>
              未建 {info.unindexedBooks ?? 0} 本 · 已过期 {info.staleBooks ?? 0} 本 · 缺原件{' '}
              {info.unavailableBooks ?? 0} 本
            </p>
            {!!info.emptyBooks && <p>{info.emptyBooks} 本未提取到正文，请检查文字层。</p>}
            {!!info.limitedBooks && <p>{info.limitedBooks} 本达到提取上限，只包含部分正文。</p>}
            {info.metadataPending && (
              <p className="text-xs opacity-75">书目、笔记或会话有改动。更新前仍可直接查找。</p>
            )}
          </div>
        )}
        <div className="flex flex-wrap items-center gap-2">
          <button
            data-testid="settings-reindex-btn"
            type="button"
            className={primary}
            disabled={running || !info}
            onClick={() => update.mutate({})}
          >
            更新待处理
          </button>
          <button
            type="button"
            className={button}
            disabled={running || !info}
            onClick={() => {
              if (window.confirm('重新提取全库所有可用原件并重建关键词索引？已就绪的书也会重新处理。'))
                update.mutate({ force: true });
            }}
          >
            重建全部
          </button>
        </div>
        {(status.isError || info?.indexError || update.isError) && (
          <p role="alert">
            {update.error instanceof ApiError
              ? update.error.message
              : '关键词索引或状态更新未完成，请检查后重试。'}
          </p>
        )}
        {!!info?.pendingBooks && (
          <details onToggle={(e) => setExpanded(e.currentTarget.open)}>
            <summary className="cursor-pointer py-1 text-[var(--anx-primary)]">
              查看待更新书籍（{info.pendingBooks}）
            </summary>
            {expanded && (
              <div className="max-h-72 overflow-auto">
                {pending.isError && (
                  <button className={button} type="button" onClick={() => void pending.refetch()}>
                    重新获取待更新书籍
                  </button>
                )}
                {running ? (
                  <p>任务完成后自动更新列表。</p>
                ) : (
                  pending.data?.books.slice(0, limit).map((book) => (
                    <div key={book.bookKey} className="flex items-center gap-2 border-b py-1.5">
                      <span className="min-w-0 flex-1 break-words">
                        {book.title} <small>· {book.state === 'stale' ? '已过期' : '未建'}</small>
                      </span>
                      <button
                        type="button"
                        className="shrink-0 py-2 text-[var(--anx-primary)]"
                        onClick={() => update.mutate({ book })}
                      >
                        仅更新这本
                      </button>
                    </div>
                  ))
                )}
                {!running && (pending.data?.books.length ?? 0) > limit && (
                  <button type="button" className={button} onClick={() => setLimit((n) => n + 40)}>
                    显示更多
                  </button>
                )}
              </div>
            )}
          </details>
        )}
      </section>
      <DailyIndex modelAvailable={!!semantic.model?.available} />
      <section className="anx-panel p-5">
        <SemanticIndex />
      </section>
    </div>
  );
}
