import { useState } from 'react';
import { useMutation, useQuery, useQueryClient } from '@tanstack/react-query';
import { ChevronDown, ChevronUp, ListTree, RefreshCw, Trash2 } from 'lucide-react';
import { ApiError, libraryStorageKey } from '../api/client';
import {
  logLevels,
  maintenance,
  type LogLevel,
  type LogReport,
  type LogSettings,
} from '../api/cloudMaintenance';
import './cloudLogs.css';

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
const mb = 1024 ** 2;
const outcomes: Record<string, string> = {
  index_busy: '等待重试',
  index_partial: '部分完成',
  index_model: '模型不可用',
  index_paused: '已暂停',
  backup_busy: '等待中',
  backup_retry: '失败，等待重试',
};
const dateTime = new Intl.DateTimeFormat('zh-CN', {
  dateStyle: 'medium',
  timeStyle: 'medium',
  hourCycle: 'h23',
});
const time = new Intl.DateTimeFormat('zh-CN', { timeStyle: 'medium', hourCycle: 'h23' });

function Capacity({ report }: { report: LogReport }) {
  const { level, sizeBytes, capacityMb, segments, activeBytes } = report;
  return (
    <div className="log-stats">
      <div className="log-row">
        <span aria-live="polite">
          {level === 'OFF'
            ? '已停止写入，仍可查看全部历史日志'
            : '记录和显示 ' + logLevels.slice(logLevels.indexOf(level), -1).join('、')}
        </span>
        <span>
          {sizeBytes > 0 && sizeBytes < mb / 100
            ? Math.ceil(sizeBytes / 1024) + ' KB'
            : (sizeBytes / mb).toFixed(2)}{' '}
          / {capacityMb} MB
        </span>
      </div>
      <div
        className="log-bar"
        role="meter"
        aria-label="已用日志容量"
        aria-valuemin={0}
        aria-valuemax={capacityMb * mb}
        aria-valuenow={sizeBytes}
      >
        {segments > 1 && (
          <span
            style={{
              width: ((sizeBytes - activeBytes) / mb / capacityMb) * 100 + '%',
              backgroundSize: 100 / (segments - 1) + '% 100%',
            }}
          />
        )}
        {segments > 0 && <span style={{ width: (activeBytes / mb / capacityMb) * 100 + '%' }} />}
      </div>
      <div className="log-row">
        <span>每段 1 MB · 写满后移除最早的整段</span>
        <span>
          共 {report.total} 条 · {segments} 段
        </span>
      </div>
    </div>
  );
}

export function CloudLogs() {
  const client = useQueryClient();
  const [history, setHistory] = useState<string[]>([]);
  const [chain, setChain] = useState<{ trace: string; history: string[]; entry: number }>();
  const trace = chain?.trace;
  const [expanded, setExpanded] = useState<number>();
  const [confirm, setConfirm] = useState<'clear' | number>();
  const [draft, setDraft] = useState<string>();
  const before = history.at(-1);
  const base = ['cloudLogs', libraryStorageKey('logs')];
  const queryKey = [...base, before, trace];
  const logs = useQuery({
    queryKey,
    queryFn: ({ signal }) =>
      maintenance.logs(signal, before, trace, client.getQueryData<LogReport>(queryKey)),
    retry: false,
    staleTime: 0,
    gcTime: 0,
    // Preserve the reader's place in a trace, expanded row or older page.
    refetchInterval: (q) =>
      !before &&
      !trace &&
      !q.state.data?.entries.some((entry) => entry.id === expanded) &&
      !confirm &&
      draft == null &&
      !q.state.error &&
      q.state.data?.enabled
        ? 5000
        : false,
  });
  const show = (nextChain?: typeof chain, nextHistory: string[] = []) => {
    setHistory(nextHistory);
    setChain(nextChain);
    setExpanded(undefined);
    setConfirm(undefined);
    setDraft(undefined);
  };
  const edit = useMutation({
    mutationFn: (action: LogSettings | 'clear') =>
      action === 'clear' ? maintenance.clearLogs() : maintenance.setLogging(action),
    onMutate: () => client.cancelQueries({ queryKey: base }),
    onSuccess: (report) => {
      client.setQueryData([...base, undefined, undefined], report);
      show();
    },
    onError: () => {
      setConfirm(undefined);
      setDraft(undefined);
      void logs.refetch();
    },
  });
  const report = logs.isError ? undefined : logs.data;
  const busy = edit.isPending || logs.isFetching;
  const error = logs.error ?? edit.error;
  const saveCapacity = () => {
    if (draft == null || !report) return;
    const capacityMb = Number(draft);
    if (!Number.isSafeInteger(capacityMb) || capacityMb < 1) return;
    setDraft(undefined);
    if (capacityMb === report.capacityMb) return;
    if (capacityMb < report.segments) setConfirm(capacityMb);
    else edit.mutate({ capacityMb });
  };
  return (
    <section className="anx-panel cloud-logs" aria-label="云库运行日志">
      <div className="log-row">
        <h3 className="text-lg font-semibold">运行日志</h3>
        <div className="flex flex-wrap gap-1">
          <button
            type="button"
            disabled={busy}
            aria-label="刷新日志"
            onClick={() => {
              edit.reset();
              show();
              if (!before && !trace) void logs.refetch();
            }}
          >
            <RefreshCw size={16} />
            刷新
          </button>
          <button
            type="button"
            className="log-danger"
            disabled={busy || !report?.total}
            onClick={() => setConfirm('clear')}
          >
            <Trash2 size={16} />
            清空日志
          </button>
        </div>
      </div>
      {report && (
        <>
          <div className="log-controls">
            <label>
              记录级别
              <select
                aria-label="记录级别"
                value={report.level}
                disabled={edit.isPending}
                onChange={(e) => edit.mutate({ level: e.target.value as LogLevel })}
              >
                {logLevels.map((level) => (
                  <option key={level}>{level}</option>
                ))}
              </select>
            </label>
            <label>
              总容量
              <span>
                <input
                  aria-label="总容量（MB）"
                  type="number"
                  step={1}
                  min={1}
                  required
                  disabled={edit.isPending}
                  value={draft ?? report.capacityMb}
                  onChange={(e) => {
                    setConfirm(undefined);
                    setDraft(e.target.value);
                  }}
                  onKeyDown={(e) => {
                    if (e.key === 'Enter') e.currentTarget.blur();
                    if (e.key === 'Escape') setDraft(undefined);
                  }}
                  onBlur={saveCapacity}
                />{' '}
                MB
              </span>
            </label>
          </div>
          {draft != null && (!Number.isSafeInteger(+draft) || +draft < 1) && (
            <p role="alert">请输入至少 1 MB 的整数容量。</p>
          )}
          <Capacity report={report} />
          {confirm != null && (
            <div className="log-detail" role="group" aria-label="确认清理日志">
              <strong>
                {confirm === 'clear'
                  ? '清空全部历史日志？'
                  : '将总容量改为 ' +
                    confirm +
                    ' MB 并移除最早的 ' +
                    Math.max(0, report.segments - confirm) +
                    ' 段日志？'}
              </strong>
              <span>包括当前级别下未显示的记录。清理后无法撤销。</span>
              <div className="flex gap-2">
                <button type="button" disabled={busy} onClick={() => setConfirm(undefined)}>
                  取消
                </button>
                <button
                  type="button"
                  className="log-confirm"
                  disabled={busy}
                  onClick={() => edit.mutate(confirm === 'clear' ? 'clear' : { capacityMb: confirm })}
                >
                  {confirm === 'clear' ? '确认清空' : '确认调整'}
                </button>
              </div>
            </div>
          )}
        </>
      )}
      {(edit.isPending || logs.isLoading) && (
        <p role="status">{edit.isPending ? '正在更新日志…' : '正在读取日志…'}</p>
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
      {chain && (
        <div className="log-row">
          <strong>{trace} · 同一轮会话</strong>
          <button
            type="button"
            onClick={() => {
              show(undefined, chain.history);
              setExpanded(chain.entry);
            }}
          >
            返回日志
          </button>
        </div>
      )}
      {report && !report.entries.length && (
        <p className="log-empty" role="status">
          {trace
            ? '这一轮没有可显示的记录。'
            : report.total
              ? '当前级别下暂无记录。'
              : edit.isSuccess && edit.variables === 'clear'
                ? '已清空运行日志。'
                : '暂无运行日志。'}
        </p>
      )}
      <ol>
        {report?.entries.map((entry) => {
          const open = expanded === entry.id;
          const Arrow = open ? ChevronUp : ChevronDown;
          const date = new Date(entry.atMs);
          const title = entry.operation ?? names[entry.category] ?? '其他';
          return (
            <li key={entry.id}>
              <button
                type="button"
                className="log-event"
                aria-expanded={open}
                autoFocus={open}
                onClick={() => setExpanded(open ? undefined : entry.id)}
              >
                <time title={dateTime.format(date)}>{time.format(date)}</time>
                <b data-level={entry.level}>{entry.level}</b>
                <span>
                  {title} · {(entry.code && outcomes[entry.code]) || states[entry.status]}
                  {entry.httpStatus && ' · HTTP ' + entry.httpStatus}
                </span>
                <Arrow size={16} />
              </button>
              {open && (
                <div className="log-detail">
                  <div className="flex flex-wrap gap-x-4 gap-y-1">
                    <span>{dateTime.format(date)}</span>
                    <span>{names[entry.category]}</span>
                    {entry.httpStatus && <span>HTTP {entry.httpStatus}</span>}
                    <span>{entry.durationMs} ms</span>
                    {entry.trace && <span>{entry.trace}</span>}
                  </div>
                  {(entry.code || entry.message) && (
                    <div>
                      {[entry.code === 'failed' ? undefined : entry.code, entry.message]
                        .filter(Boolean)
                        .join(' · ') || '未收到更详细的错误信息。'}
                    </div>
                  )}
                  {!trace && entry.trace && entry.related && (
                    <div>
                      <button
                        type="button"
                        className="log-link"
                        onClick={() => entry.trace && show({ trace: entry.trace, entry: entry.id, history })}
                      >
                        <ListTree size={16} />
                        同一轮会话记录
                      </button>
                    </div>
                  )}
                </div>
              )}
            </li>
          );
        })}
      </ol>
      {(before || report?.nextBefore) && (
        <nav className="flex flex-wrap gap-2" aria-label="日志翻页">
          <button type="button" disabled={busy || !before} onClick={() => show(chain, history.slice(0, -1))}>
            {trace ? '更早日志' : '较新日志'}
          </button>
          <button
            type="button"
            disabled={busy || !report?.nextBefore}
            onClick={() => report?.nextBefore && show(chain, [...history, report.nextBefore])}
          >
            {trace ? '较新日志' : '更早日志'}
          </button>
        </nav>
      )}
    </section>
  );
}
