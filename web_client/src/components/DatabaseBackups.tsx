import { useState } from 'react';
import { useMutation, useQuery, useQueryClient } from '@tanstack/react-query';
import { DatabaseBackup, RefreshCw, Trash2 } from 'lucide-react';
import { api, ApiError, libraryStorageKey } from '../api/client';
import { notify } from './Notifications';
import {
  maintenance,
  type Backup,
  type BackupList,
  type BackupPlan,
  type BackupSchedule,
} from '../api/cloudMaintenance';

const row = 'flex flex-wrap items-center justify-between gap-2';
const button = 'inline-flex items-center justify-center gap-1.5 rounded-full border px-3 py-1.5 text-sm';
const hint = 'text-[13px] leading-relaxed text-[var(--anx-on-surface-variant)]';
const field = 'rounded-lg border bg-[var(--anx-surface)] p-2';
const source = { legacy: '旧版热备份', manual: '手动备份', scheduled: '定时备份' };
const result = {
  running: '进行中',
  success: '成功',
  failed: '失败，请检查服务器空间与权限',
  interrupted: '已中断',
  busy: '正在等待其他备份操作完成',
};
const key = () => ['databaseBackups', libraryStorageKey('backups')];

function size(bytes: number) {
  const scale = bytes < 1024 ? 0 : bytes < 1024 ** 2 ? 1 : bytes < 1024 ** 3 ? 2 : 3;
  return (bytes / 1024 ** scale).toFixed(scale ? 1 : 0) + ' ' + ['B', 'KiB', 'MiB', 'GiB'][scale];
}

function plan({ enabled, time, maxCount, revision, utcOffsetMinutes }: BackupSchedule): BackupPlan {
  return {
    enabled,
    time,
    maxCount,
    revision,
    utcOffsetMinutes: revision === 0 ? -new Date().getTimezoneOffset() : utcOffsetMinutes,
  };
}

function DailyBackup({
  schedule,
  disabled,
  refresh,
}: {
  schedule: BackupSchedule;
  disabled: boolean;
  refresh: () => void;
}) {
  const client = useQueryClient();
  const queryKey = key();
  const [draft, setDraft] = useState<BackupPlan>();
  const save = useMutation({
    mutationFn: maintenance.schedule,
    onSuccess: (saved) => {
      client.setQueryData<BackupList>(queryKey, (old) => old && { ...old, schedule: saved });
      setDraft(undefined);
    },
    onError: refresh,
  });
  const saved = plan(schedule);
  const value = draft ?? saved;
  const change = (patch: Partial<BackupPlan>) => {
    save.reset();
    const next = { ...value, ...patch };
    setDraft(JSON.stringify(next) === JSON.stringify(saved) ? undefined : next);
  };
  const conflict =
    draft &&
    (draft.revision !== saved.revision ||
      (save.error instanceof ApiError && save.error.code === 'schedule_changed'));
  const valid = value.time && Number.isSafeInteger(value.maxCount) && value.maxCount >= 1;
  const offset = value.utcOffsetMinutes;
  const part = (n: number) => String(Math.abs(n)).padStart(2, '0');
  const zone = 'UTC' + (offset < 0 ? '−' : '+') + part(Math.trunc(offset / 60)) + ':' + part(offset % 60);
  const date = (ms: number) => new Date(ms + offset * 60000).toISOString().slice(0, 16).replace('T', ' ');
  const { last, nextRunMs } = schedule;
  const busy = save.error instanceof ApiError && save.error.code === 'backup_busy';
  return (
    <fieldset
      className="min-w-0 space-y-2 border-y border-[var(--anx-outline-variant)] py-2"
      disabled={save.isPending}
    >
      <label className={row + ' min-h-10 font-medium'}>
        每日定时备份
        <input
          className="size-5 accent-[var(--anx-primary)]"
          type="checkbox"
          checked={value.enabled}
          onChange={(e) => change(e.target.checked ? { enabled: true } : { ...saved, enabled: false })}
        />
      </label>
      {value.enabled && (
        <>
          <div className="flex flex-wrap items-center gap-x-5 gap-y-2">
            <label className="flex flex-wrap items-center gap-2">
              每天
              <input
                aria-label="每日备份时间"
                className={field}
                type="time"
                required
                value={value.time}
                onChange={(e) => change({ time: e.target.value })}
              />
              <span className={hint}>{zone}</span>
            </label>
            <label className="flex items-center gap-2">
              最多保留
              <input
                aria-label="最大定时备份数量"
                className={field + ' w-20'}
                type="number"
                inputMode="numeric"
                min={1}
                required
                value={Number.isNaN(value.maxCount) ? '' : value.maxCount}
                onChange={(e) => change({ maxCount: e.target.valueAsNumber })}
              />
              份
            </label>
          </div>
          <p className={hint}>
            云库按以上固定时区执行，关闭浏览器仍生效。遇忙、失败或停机后会补做一次最新备份。每次成功后只清理超过上限的旧定时备份，保留手动和旧版备份。
          </p>
          {!valid && <p role="alert">请填写每日备份时间和正整数份数。</p>}
        </>
      )}
      {draft && (
        <div className="flex flex-wrap items-center gap-3">
          <button
            type="button"
            className={button}
            disabled={disabled || (value.enabled && last?.state === 'running') || !!conflict || !valid}
            onClick={() => save.mutate(draft)}
          >
            {save.isPending ? '正在保存…' : '保存定时设置'}
          </button>
          <button
            type="button"
            onClick={() => {
              setDraft(undefined);
              save.reset();
            }}
          >
            {conflict ? '使用最新设置' : '取消'}
          </button>
        </div>
      )}
      {conflict ? (
        <p role="alert">另一端已修改定时设置。请核对最新设置后重新调整。</p>
      ) : (
        save.isError && (
          <p role="alert">{busy ? '备份正在进行，请稍后保存定时设置。' : '定时设置未确认，请刷新后核对。'}</p>
        )
      )}
      {!draft && (
        <p role="status" className={hint}>
          {save.isSuccess && '定时设置已保存。'}
          {schedule.enabled && nextRunMs
            ? last?.state === 'running'
              ? '正在备份，完成后才会清理旧定时备份。'
              : (schedule.dueAtMs != null ? '待补做 · 下次尝试 ' : '下次备份 ') + date(nextRunMs) + ' ' + zone
            : !schedule.enabled &&
              (last?.state === 'running' ? '已关闭定时备份，当前快照会继续完成。' : '当前仅手动备份。')}
        </p>
      )}
      {last && (
        <p className={hint}>
          上次定时备份 {date(last.atMs)} {zone} ·{' '}
          {last.state === 'busy' && !schedule.dueAtMs ? '遇到其他备份操作' : result[last.state]}
        </p>
      )}
    </fieldset>
  );
}

export function DatabaseBackups() {
  const client = useQueryClient();
  const queryKey = key();
  const list = useQuery({
    queryKey,
    queryFn: ({ signal }) => maintenance.list(signal),
    retry: false,
    staleTime: 0,
    gcTime: 0,
    refetchInterval: (q) => {
      const current = q.state.data?.schedule;
      if (q.state.error) return false;
      if (current?.last?.state === 'running') return 3000;
      return current?.enabled && current.nextRunMs
        ? Math.max(10000, current.nextRunMs - Date.now() + 500)
        : false;
    },
  });
  const refresh = () => {
    void list.refetch();
  };
  const edit = useMutation({
    mutationFn: async (item?: Backup) => {
      if (!item) {
        const created = await api.createBackup();
        return (
          '热备份已完成 · ' +
          created.fileName +
          ' · ' +
          size(created.sizeBytes) +
          ' · seq=' +
          created.latestSeq
        );
      }
      await maintenance.remove(item.fileName);
      return '已删除备份 · ' + item.fileName;
    },
    onSuccess: (message) => {
      if (queryKey[1] === libraryStorageKey('backups')) notify(message);
    },
    onSettled: () => client.invalidateQueries({ queryKey }),
  });
  const remove = (item: Backup) => {
    if (
      window.confirm(
        '删除这份' + source[item.type] + '？\n' + item.fileName + '\n删除后无法撤销，当前云库数据不会改变。',
      )
    ) {
      edit.mutate(item);
    }
  };
  const error = edit.error instanceof ApiError ? edit.error.code : '';
  const data = list.data;
  const busy = edit.isPending || data?.schedule.last?.state === 'running';
  return (
    <section
      className="anx-panel min-w-0 space-y-3 p-5 text-sm [overflow-wrap:anywhere]"
      aria-label="数据库备份"
    >
      <div className={row}>
        <h3 className="flex items-center gap-2 text-base font-semibold">
          <DatabaseBackup size={19} className="text-[var(--anx-primary)]" />
          数据库备份
        </h3>
        <button type="button" className={button} disabled={busy} onClick={() => edit.mutate(undefined)}>
          {edit.isPending && !edit.variables ? '正在热备份…' : '立即备份数据库'}
        </button>
      </div>
      <p className={hint}>
        热备份只保存数据库。换机恢复还需要书籍原件、附件和服务密钥，请在服务器上创建整库备份。
      </p>
      {edit.isError && (
        <p role="alert">
          {error === 'backup_missing'
            ? '这份备份已不存在，请核对最新列表。'
            : error === 'backup_busy'
              ? '服务器正在备份，请稍后重试。'
              : edit.variables
                ? '未能确认删除，请刷新列表后核对。'
                : '未能确认备份，请检查服务器空间与连接。'}
        </p>
      )}
      {data && (
        <DailyBackup schedule={data.schedule} disabled={list.isError || list.isFetching} refresh={refresh} />
      )}
      <div className={row}>
        <h4 className="font-medium">已有备份{data && '（' + data.backups.length + '）'}</h4>
        <button
          type="button"
          className={button}
          aria-label="刷新备份列表"
          disabled={list.isFetching || edit.isPending}
          onClick={() => {
            edit.reset();
            refresh();
          }}
        >
          <RefreshCw size={14} />
          刷新
        </button>
      </div>
      {list.isPending && <p role="status">正在读取备份…</p>}
      {list.isError && (
        <p role="alert">
          {list.error instanceof ApiError && list.error.status === 403
            ? '请使用登录当前云库的网页管理备份。'
            : '无法读取最新备份和定时设置，请检查连接后刷新。'}
        </p>
      )}
      {data && !list.isError && !data.backups.length && <p className={hint}>暂无数据库备份。</p>}
      <ul className="max-h-[55dvh] divide-y divide-[var(--anx-outline-variant)] overflow-y-auto">
        {data?.backups.map((item) => (
          <li key={item.fileName} className="flex items-center gap-2 py-2">
            <div className="min-w-0 flex-1">
              <p>
                {source[item.type]} · {size(item.sizeBytes)}
              </p>
              <p className={hint}>{new Date(item.createdAtMs).toLocaleString()}</p>
              <p className={hint}>{item.fileName}</p>
            </div>
            <button
              type="button"
              className={button + ' shrink-0'}
              disabled={busy || list.isError || list.isFetching}
              aria-label={'删除备份 ' + item.fileName}
              onClick={() => remove(item)}
            >
              <Trash2 size={15} />
              删除
            </button>
          </li>
        ))}
      </ul>
    </section>
  );
}
