import {
  createContext,
  useCallback,
  useContext,
  useEffect,
  useMemo,
  useRef,
  useState,
  type ReactNode,
} from 'react';
import { CircleAlert, Wifi } from 'lucide-react';
import { ReferenceDialog } from '../reader/ReferenceDialog';
import { notify } from './Notifications';
import { useQueryClient } from '@tanstack/react-query';
import { libraryStorageKey, outbox, readingCache } from '../api/client';
import { readingUpdateEvent, type ReadingUpdate } from '../api/readingState';
import type { CloudNote } from '../api/types';
import { inspectProgressEvent, noteReceiptEvent, outboxEvent, type Pending } from '../api/readingOutbox';

const labels = {
  progress: '进度',
  opened: '最近阅读',
  'reading-time': '时长',
  notes: '新增笔记',
  edit: '修改笔记',
  delete: '删除笔记',
};

const SyncInfo = createContext({ problem: '', show: () => {} });

// The reader never reserves space for the outbox or interrupts a page turn.
export function ReadingAlert({ home = false }: { home?: boolean }) {
  const { problem, show } = useContext(SyncInfo);
  if (!home && !problem) return null;
  const Icon = problem ? CircleAlert : Wifi;
  const label = (problem || '云端已连接') + '，查看同步详情';
  return (
    <button
      type="button"
      className={home ? 'anx-connection' : 'inline-grid size-9 shrink-0 place-items-center rounded-full'}
      aria-label={label}
      title={label}
      data-reading-alert={problem ? 'warning' : 'online'}
      onClick={show}
    >
      <Icon aria-hidden size={home ? 17 : 19} color={problem ? 'var(--anx-error)' : 'var(--anx-primary)'} />
    </button>
  );
}

export function ReadingSyncStatus({
  children,
  reading = false,
  connected = true,
}: {
  children?: ReactNode;
  reading?: boolean;
  connected?: boolean;
}) {
  const [offline, setOffline] = useState(!navigator.onLine);
  useEffect(() => {
    // A browser 'online' event only confirms the network adapter. If we
    // lost the cloud connection, keep the warning until it reconnects.
    const update = () => {
      if (!navigator.onLine) setOffline(true);
      else if (connected) setOffline(false);
    };
    // Do not surface the normal EventSource connection delay as offline.
    const timer = connected ? undefined : window.setTimeout(() => setOffline(true), 5000);
    if (connected) update();
    window.addEventListener('offline', update);
    window.addEventListener('online', update);
    return () => {
      clearTimeout(timer);
      window.removeEventListener('offline', update);
      window.removeEventListener('online', update);
    };
  }, [connected]);
  const qc = useQueryClient();
  const [rows, setRows] = useState<Pending[]>([]);
  const [open, setOpen] = useState(false);
  const [failed, setFailed] = useState(false);
  const [resolving, setResolving] = useState<string>();
  const [error, setError] = useState<{ id: string; message: string }>();
  async function resolve(row: Pending, choice: 'local' | 'cloud') {
    setResolving(row.id);
    setError(undefined);
    try {
      await outbox.resolveProgress(row, choice);
      if (!outbox.pending().some((r) => r.conflict || outbox.rejected.has(r.id))) setOpen(false);
    } catch (e) {
      setError({
        id: row.id,
        message: e instanceof Error ? e.message : '请联网后重试，位置仍保存在此浏览器。',
      });
    } finally {
      setResolving(undefined);
    }
  }
  useEffect(() => {
    // A successful POST followed by a failed refresh must not make the
    // newly committed note disappear from an already opened list.
    const receipt = (event: Event) => {
      const { item, note } = (event as CustomEvent<{ item: Pending; note: CloudNote }>).detail;
      const deleted = item.kind === 'delete' || note.isDeleted;
      const branch = item.body?.branch as Record<string, number> | undefined;
      const book = note.bookKey ?? item.original?.bookKey;
      for (const queryKey of [['notes', 'all'], book ? ['bookNotes', book] : ['bookNotes']]) {
        qc.setQueriesData<{ notes: CloudNote[] }>({ queryKey, exact: !!queryKey[1] }, (data) => {
          if (!data) return;
          const previous = data.notes.find((n) => n.noteKey === note.noteKey);
          if (previous && previous.serverSeq > (deleted ? (item.base ?? 0) : note.serverSeq)) return data;
          const notes = data.notes.filter(
            (n) => n.noteKey !== note.noteKey && branch?.[n.noteKey] !== n.serverSeq,
          );
          if (!deleted) notes.unshift(note);
          return { ...data, notes };
        });
      }
    };
    let timer: number;
    const update = (e?: Event) => {
      const kind = (e as CustomEvent | undefined)?.detail;
      if (kind === 'storage') setFailed(true);
      let operation = kind;
      if (e?.type === 'storage') {
        const event = e as StorageEvent;
        if (!event.key?.startsWith(libraryStorageKey('reading.outbox.v1') + ':')) return;
        try {
          const row = JSON.parse(event.newValue ?? event.oldValue ?? 'null') as Pending | null;
          operation = row?.kind;
          if (row && (operation === 'progress' || operation === 'opened')) readingCache.notify(row.key);
        } catch {
          /* The outbox will report a malformed entry. */
        }
      }
      if (operation === 'notes' || operation === 'edit' || operation === 'delete') {
        for (const key of ['bookNotes', 'notes', 'books', 'book', 'statistics'])
          void qc.invalidateQueries({ queryKey: [key] });
      }
      clearTimeout(timer);
      timer = window.setTimeout(() => {
        try {
          const pending = outbox.pending();
          setRows(pending);
          setNow(Date.now());
          if (pending.some((r) => r.notBefore && r.notBefore <= Date.now() && !outbox.rejected.has(r.id)))
            void outbox.flush();
        } catch {
          setFailed(true);
        }
      }, 50);
    };
    const retry = () => {
      if (!document.hidden) void outbox.flush();
    };
    update();
    retry();
    const tick = window.setInterval(retry, 30000);
    const readingUpdate = (event: Event) =>
      readingCache.patchQueries(qc, (event as CustomEvent<ReadingUpdate>).detail);
    window.addEventListener(readingUpdateEvent, readingUpdate);
    window.addEventListener(noteReceiptEvent, receipt);
    window.addEventListener('online', retry);
    document.addEventListener('visibilitychange', retry);
    window.addEventListener('storage', update);
    window.addEventListener(outboxEvent, update);
    return () => {
      clearTimeout(timer);
      clearInterval(tick);
      window.removeEventListener(readingUpdateEvent, readingUpdate);
      window.removeEventListener(noteReceiptEvent, receipt);
      window.removeEventListener('online', retry);
      document.removeEventListener('visibilitychange', retry);
      window.removeEventListener('storage', update);
      window.removeEventListener(outboxEvent, update);
    };
  }, [qc]);

  const [now, setNow] = useState(Date.now);
  useEffect(() => {
    const deadlines = rows.flatMap((r) => (r.notBefore && r.notBefore > now ? [r.notBefore] : []));
    if (!deadlines.length) return;
    const timer = window.setTimeout(
      () => {
        const stamp = Date.now();
        setNow(stamp);
        if (deadlines.some((t) => t <= stamp)) void outbox.flush();
      },
      Math.min(500, Math.max(1, Math.min(...deadlines) - Date.now())),
    );
    return () => clearTimeout(timer);
  }, [rows, now]);

  const needsReview = rows.some((r) => r.conflict || outbox.rejected.has(r.id));
  const problem = failed
    ? '浏览器无法保存修改'
    : needsReview
      ? '有修改需核对'
      : offline
        ? '正在重新连接云端'
        : '';
  const show = useCallback(() => {
    window.dispatchEvent(new Event(inspectProgressEvent));
    try {
      setRows(outbox.pending());
    } catch {
      setFailed(true);
    }
    setOpen(true);
  }, []);
  const info = useMemo(() => ({ problem, show }), [problem, show]);
  const leaving = useRef(reading);
  const latest = useRef(problem);
  latest.current = problem;
  useEffect(() => {
    setOpen(false);
    if (reading) {
      leaving.current = true;
      return;
    }
    if (!leaving.current) return;
    // Allow the reader's last synchronous local write to reach the outbox
    // and the outgoing view transition to finish. A slow PATCH is normal.
    const timer = window.setTimeout(() => {
      leaving.current = false;
      if (latest.current) notify(latest.current, { label: '查看详情', onClick: show });
    }, 350);
    return () => clearTimeout(timer);
  }, [reading, show]);

  return (
    <SyncInfo.Provider value={info}>
      {children}
      <div className="pointer-events-none fixed inset-x-0 bottom-[calc(5rem+env(safe-area-inset-bottom))] z-[105] flex flex-col items-center gap-1 text-sm">
        {rows
          .filter((row) => row.notBefore && row.notBefore > now)
          .map((row) => (
            <div
              key={row.id}
              className="anx-panel pointer-events-auto flex items-center justify-center gap-3 px-4 py-1 shadow-lg"
              role="status"
            >
              {row.kind === 'delete' ? '想法已删除' : '想法已修改'}
              <button
                type="button"
                className="rounded-lg px-3 py-1 font-bold underline"
                onClick={() => {
                  if (Date.now() < row.notBefore!) outbox.discard(row.id);
                }}
              >
                撤销 ({Math.ceil((row.notBefore! - now) / 1000)} 秒)
              </button>
            </div>
          ))}
      </div>
      {open && (
        <ReferenceDialog title="同步详情" onClose={() => setOpen(false)}>
          <div className="space-y-3 overflow-y-auto p-1">
            {problem && <p className="font-semibold">{problem}</p>}
            {failed && (
              <div role="alert" className="max-w-xs p-3">
                <p>写入浏览器时出现错误，修改可能未保存。请先复制文字，检查站点空间后重新保存。</p>
                <button
                  type="button"
                  className="mt-2 font-semibold underline"
                  onClick={() => setFailed(false)}
                >
                  已了解
                </button>
              </div>
            )}
            {!rows.length && !failed && <p>没有待同步的修改。</p>}
            {rows.length > 0 && (
              <>
                <p>{rows.length} 条待同步</p>
                <p>
                  以下记录已留在此浏览器。恢复连接后自动提交到原书库，需要核对的修改会等你选择。清除站点数据会丢失这些记录。
                </p>
                {rows.some((r) => !r.conflict && (!r.notBefore || r.notBefore <= now)) && (
                  <button
                    className="font-semibold text-[var(--anx-primary)]"
                    onClick={() => void outbox.retry()}
                  >
                    立即重试
                  </button>
                )}
              </>
            )}
            {rows.map((r) => (
              <div key={r.id} className="border-t pt-2" style={{ borderColor: 'var(--anx-outline-variant)' }}>
                <strong>
                  {r.body?.type === 'thought' ? '想法' : labels[r.kind]} ·{' '}
                  {new Date(r.created).toLocaleTimeString('zh-CN')}
                </strong>
                {!r.conflict && (
                  <p className="whitespace-pre-wrap break-words select-text">
                    {String(
                      r.body?.readerNote ||
                        r.body?.content ||
                        r.body?.chapterTitle ||
                        (r.kind === 'reading-time'
                          ? r.body?.deltaSeconds + ' 秒'
                          : r.kind === 'progress'
                            ? Math.round(Number(r.body?.readingPercentage) * 100) + '%'
                            : ''),
                    )}
                  </p>
                )}
                {r.conflict && (
                  <div className="space-y-2" role="alert">
                    <p>
                      {r.conflict.title || '这本书'}{' '}
                      的云端位置已更新。请选择从哪里继续阅读，选择前暂停同步这本书的位置。
                    </p>
                    <div className="flex flex-wrap gap-3">
                      <button
                        className="underline"
                        disabled={!!resolving}
                        onClick={() => void resolve(r, 'local')}
                      >
                        使用本地位置（{Math.round(Number(r.body?.readingPercentage) * 100)}%）
                      </button>
                      <button
                        className="underline"
                        disabled={!!resolving}
                        onClick={() => void resolve(r, 'cloud')}
                      >
                        使用云端位置（{Math.round(r.conflict.readingPercentage * 100)}%）
                      </button>
                    </div>
                    {resolving === r.id && <p>正在核对进度…</p>}
                    {error?.id === r.id && <p>{error.message}</p>}
                  </div>
                )}
                {!r.conflict && outbox.rejected.has(r.id) && (
                  <>
                    <p>云端未接受此修改。请复制需要保留的内容，核对云端版本后再编辑。</p>
                    <button
                      className="mt-1 underline"
                      onClick={() => {
                        if (!window.confirm('只移除此条未提交的本地修改？此操作无法撤销。')) return;
                        outbox.discard(r.id);
                        if (r.kind === 'opened' || r.kind === 'progress') {
                          // Explicit discard removes the optimistic projection.
                          void qc.invalidateQueries({ queryKey: ['book', r.key] });
                          void qc.invalidateQueries({ queryKey: ['books'] });
                        }
                      }}
                    >
                      放弃此条修改
                    </button>
                  </>
                )}
              </div>
            ))}
          </div>
        </ReferenceDialog>
      )}
    </SyncInfo.Provider>
  );
}
