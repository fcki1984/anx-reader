import { useState } from 'react';
import { useMutation, useQuery, useQueryClient } from '@tanstack/react-query';
import { RefreshCw, Trash2 } from 'lucide-react';
import { ApiError, libraryStorageKey } from '../api/client';
import { maintenance } from '../api/cloudMaintenance';

const names: Record<string, string> = {
  service: '云服务',
  library: '书库',
  reading: '阅读',
  search: '搜索',
  model: '模型',
  tool: '工具',
  chat: '会话',
  ocr: '文字识别',
  translate: '翻译',
  tts: '朗读',
  sync: '同步',
  settings: '设置',
  backup: '备份',
};
const states = { ok: '成功', error: '失败', cancelled: '已取消' };
const button = 'inline-flex items-center gap-1.5 rounded-full border px-3 py-1.5';
const muted = 'text-[13px] leading-relaxed text-[var(--anx-on-surface-variant)]';

export function CloudLogs() {
  const client = useQueryClient();
  const [history, setHistory] = useState<string[]>([]);
  const before = history.at(-1);
  const base = ['cloudLogs', libraryStorageKey('logs')];
  const queryKey = [...base, before];
  const logs = useQuery({
    queryKey,
    queryFn: ({ signal }) => maintenance.logs(signal, before),
    retry: false,
    staleTime: 0,
    gcTime: 0,
    // A moving first page must not move the cursor while reading history.
    refetchInterval: (q) => (!before && !q.state.error && q.state.data?.enabled ? 5000 : false),
  });
  const edit = useMutation({
    mutationFn: (action: boolean | 'clear') =>
      action === 'clear' ? maintenance.clearLogs() : maintenance.setLogging(action),
    onSuccess: (report) => {
      client.setQueryData([...base, undefined], report);
      setHistory([]);
    },
    onError: () => {
      void logs.refetch();
    },
  });
  // A deleted page or revoked visit must not keep rendering cached rows.
  const report = logs.isError ? undefined : logs.data;
  const busy = edit.isPending || logs.isFetching;
  const error = logs.error ?? edit.error;
  const clear = () => {
    if (
      window.confirm('清空当前云库的全部运行日志？\n清空后无法撤销。聊天记录、阅读数据和日志开关不会改变。')
    ) {
      edit.mutate('clear');
    }
  };
  return (
    <section
      className="anx-panel min-w-0 space-y-3 p-5 text-sm [overflow-wrap:anywhere]"
      aria-label="云库运行日志"
    >
      {report && (
        <>
          <label className="flex min-h-10 items-center justify-between gap-2 text-base font-semibold">
            记录运行日志
            <input
              type="checkbox"
              className="size-5 accent-[var(--anx-primary)]"
              checked={report.enabled}
              disabled={busy || logs.isError}
              onChange={(event) => edit.mutate(event.target.checked)}
            />
          </label>
          <p className={muted}>
            {report.enabled ? '已开启' : '已关闭，已有日志保留'} ·
            {report.total == null
              ? ' 当前云库最多保留最近 ' + report.limit + ' 条。'
              : ' 共 ' +
                report.total +
                ' 条' +
                (report.sizeBytes ? '，约占 ' + (report.sizeBytes / 1024 / 1024).toFixed(2) + ' MiB' : '') +
                '。保留到手动清空或恢复云库，可翻页查看。'}
            仅记录操作类别、时间、耗时、结果和故障信息，不记录书籍原文、聊天正文或密钥。
          </p>
        </>
      )}
      <div className="flex flex-wrap items-center justify-between gap-2">
        <h3 className="font-medium">运行日志{report && '（本页 ' + report.entries.length + ' 条）'}</h3>
        <div className="flex flex-wrap gap-2">
          <button
            type="button"
            className={button}
            disabled={busy}
            aria-label="刷新日志"
            onClick={() => {
              edit.reset();
              if (before) setHistory([]);
              else void logs.refetch();
            }}
          >
            <RefreshCw size={15} />
            刷新
          </button>
          <button
            type="button"
            className={button}
            disabled={busy || logs.isError || !report?.entries.length}
            onClick={clear}
          >
            <Trash2 size={15} />
            清空日志
          </button>
        </div>
      </div>
      {(edit.isPending || logs.isLoading) && (
        <p role="status">{edit.isPending ? '正在更新日志…' : '正在读取日志…'}</p>
      )}
      {edit.isSuccess && !busy && (
        <p role="status">
          {edit.variables === 'clear'
            ? report?.entries.length
              ? '此前的运行日志已清空，以下为新日志。'
              : '已清空运行日志。'
            : report?.enabled
              ? '已开启日志。'
              : '已关闭日志。'}
        </p>
      )}
      {error && (
        <p role="alert">
          {error instanceof ApiError && error.code === 'logs_changed'
            ? error.message
            : error instanceof ApiError && error.status === 403
              ? '请使用登录当前云库的网页管理日志。'
              : logs.isError
                ? '无法读取最新运行日志，请检查连接后刷新。'
                : '操作未确认，请核对日志状态后重试。'}
        </p>
      )}
      {report && !logs.isError && !report.entries.length && <p className={muted}>暂无运行日志。</p>}
      <ol className="divide-y divide-[var(--anx-outline-variant)]">
        {report?.entries.map((entry) => (
          <li key={entry.id} className="space-y-1 py-2">
            <div className="flex flex-wrap items-center justify-between gap-2">
              <strong className="font-medium">
                {names[entry.category] ?? '其他'} · {states[entry.status]}
              </strong>
              <span className={muted}>{new Date(entry.atMs).toLocaleString()}</span>
            </div>
            <p className={muted}>
              {[
                entry.durationMs + ' ms',
                entry.httpStatus && 'HTTP ' + entry.httpStatus,
                entry.code,
                entry.message,
              ]
                .filter(Boolean)
                .join(' · ')}
            </p>
          </li>
        ))}
      </ol>
      {(before || report?.nextBefore) && (
        <nav className="flex flex-wrap gap-2" aria-label="日志翻页">
          <button
            type="button"
            className={button}
            disabled={busy || !before}
            onClick={() => setHistory(history.slice(0, -1))}
          >
            较新日志
          </button>
          <button
            type="button"
            className={button}
            disabled={busy || !report?.nextBefore}
            onClick={() => report?.nextBefore && setHistory([...history, report.nextBefore])}
          >
            更早日志
          </button>
        </nav>
      )}
    </section>
  );
}
