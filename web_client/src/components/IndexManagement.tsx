import { useEffect, useRef, useState } from 'react';
import { useMutation, useQuery, useQueryClient } from '@tanstack/react-query';
import { Clock, Search } from 'lucide-react';
import { api, ApiError } from '../api/client';
import type { IndexPlan, IndexSchedule } from '../api/types';
import { indexApi, type IndexBook, type IndexKind } from '../api/indexCatalog';
import { IndexCatalog } from './IndexCatalog';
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
  busy: '已有任务运行，等待补建',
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
    void client.invalidateQueries({ queryKey: ['searchStatus', 'catalog'] });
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
          默认手动更新。开启后，云服务每天补建缺失或过期的索引，关闭浏览器仍会执行。遇忙、临时失败或停机后会补建，改回手动将停止后续补建。不会启动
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
                  ? '使用执行时选中的云库嵌入模型。EPUB 以外的书会先更新与关键词检索共用的正文。'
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
            ? last?.state === 'running'
              ? '正在更新索引'
              : (result.dueAtMs != null ? '待补建 · 下次尝试 ' : '下次执行 ') +
                at(result.nextRunMs, zoneOffset) +
                ' ' +
                zone(zoneOffset)
            : '仅手动更新'}
        </div>
      )}
      {last && (
        <p className="text-xs leading-relaxed opacity-80">
          上次 {at(last.atMs, zoneOffset)} · {modes[last.mode]} ·{' '}
          {last.state === 'busy' && !result.dueAtMs ? '遇到其他索引任务' : labels[last.state]}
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
  const status = useQuery({
    queryKey: ['searchStatus'],
    queryFn: api.getSearchStatus,
    staleTime: 0,
    refetchInterval: (q) => (q.state.data?.indexing ? 1000 : false),
  });
  const info = status.data;
  const catalog = useQuery({
    queryKey: ['searchStatus', 'catalog', semantic.status?.selected],
    queryFn: ({ signal }) => indexApi.catalog(signal),
    enabled: !!semantic.status || semantic.query.isError,
    staleTime: 0,
    retry: false,
  });
  const model = semantic.model;
  const update = useMutation({
    mutationFn: async ({ kind, books }: { kind: IndexKind | 'rebuild' | 'clear'; books: IndexBook[] }) => {
      const selection = Object.fromEntries(books.map((b) => [b.bookKey, b.fileSha256!]));
      if (kind === 'keywords' || kind === 'rebuild') {
        const data =
          kind === 'rebuild' ? await api.startKeywordIndex(true) : await indexApi.updateKeywords(selection);
        client.setQueryData(['searchStatus'], data);
      } else if (kind === 'clear') {
        await indexApi.clearSemantic(model!.key, books[0]);
      } else {
        const result = await api.changeSemantic('build', model!.key, undefined, { selection });
        client.setQueryData(['searchStatus', 'semanticIndex', ''], result);
      }
    },
    onSettled: () => {
      for (const key of ['searchStatus', 'globalSearch', 'servicesConfig']) {
        void client.invalidateQueries({ queryKey: [key] });
      }
    },
  });
  const running = !!info?.indexing || !!semantic.status?.running || update.isPending;
  const wasRunning = useRef(false);
  useEffect(() => {
    if (wasRunning.current && !running) {
      for (const key of ['searchStatus', 'globalSearch', 'servicesConfig']) {
        void client.invalidateQueries({ queryKey: [key] });
      }
    }
    wasRunning.current = running;
  }, [client, running]);
  const list = catalog.data;
  const refresh = () => void client.invalidateQueries({ queryKey: ['searchStatus'] });
  const busy = running || !info || status.isError || catalog.isError;
  return (
    <div className="min-w-0 space-y-4">
      <section className="anx-panel min-w-0 space-y-3 p-3 text-sm sm:p-5" aria-label="全库索引">
        <h3 className="flex items-center gap-2 text-base font-semibold">
          <Search size={18} className="text-[var(--anx-primary)]" />
          全库索引
          <button
            type="button"
            className="ml-auto py-1 text-xs font-normal text-[var(--anx-primary)] underline"
            onClick={refresh}
          >
            刷新状态
          </button>
        </h3>
        <p className="text-xs leading-relaxed opacity-80">
          书名、笔记和会话可直接搜索。新书或 PDF 文字变更后，请手动更新正文索引，或在下方开启定时索引。
        </p>
        {running && (
          <p role="status">
            {semantic.status?.running
              ? `正在建立语义索引 · ${semantic.status.current || '准备中'}`
              : '正在更新索引…'}
          </p>
        )}
        {(status.isError || catalog.isError) && (
          <button type="button" className={button} onClick={refresh}>
            无法读取索引清单，点击重试
          </button>
        )}
        {update.isError && (
          <p role="alert">
            {update.error instanceof ApiError ? update.error.message : '索引操作未完成，请刷新重试。'}
          </p>
        )}
        {info?.indexError && <p role="alert">上次关键词索引未完成，请查看任务记录或检查服务器剩余空间。</p>}
        {list ? (
          <IndexCatalog
            key={list.selected}
            data={list}
            model={semantic.query.isError ? undefined : model}
            busy={busy}
            update={(kind, books) => update.mutate({ kind, books })}
            clear={(book, name) => {
              if (window.confirm(`清除《${name}》的 ${model?.title} 语义索引？原书、关键词索引和笔记不变。`))
                update.mutate({ kind: 'clear', books: [book] });
            }}
          />
        ) : (
          !catalog.isError && <p>正在读取索引清单…</p>
        )}
        <button
          type="button"
          className={button}
          disabled={busy || !info?.totalBooks}
          onClick={() => {
            if (window.confirm('重新提取全库所有可用原件并重建关键词索引？已就绪的书也会重新处理。'))
              update.mutate({ kind: 'rebuild', books: [] });
          }}
        >
          重建全部关键词索引
        </button>
      </section>
      <DailyIndex modelAvailable={!!model?.available} />
      <section className="anx-panel min-w-0 p-3 sm:p-5">
        <SemanticIndex keywordBusy={!!info?.indexing || update.isPending} />
      </section>
    </div>
  );
}
