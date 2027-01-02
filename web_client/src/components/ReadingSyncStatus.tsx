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
import { createPortal } from 'react-dom';
import { CircleAlert, Wifi } from 'lucide-react';
import { ReferenceDialog } from '../reader/ReferenceDialog';
import { notify } from './Notifications';
import { useQueryClient } from '@tanstack/react-query';
import { outbox, readingCache } from '../api/client';
import { readingUpdateEvent, type ReadingUpdate } from '../api/readingState';
import type { CloudNote } from '../api/types';
import { inspectProgressEvent, noteReceiptEvent, outboxEvent, type Pending } from '../api/readingOutbox';

// A native reference dialog makes controls outside the dialog inert.
// Keep the undo controls in the open discussion, falling back to the page
// when the reader dismisses the discussion during the grace period.
export const ThoughtUndoHost = createContext<((host: HTMLDivElement | null) => void) | undefined>(undefined);

const SyncInfo = createContext({ problem: '', offline: false, open: false, show: () => {} });

export function useReadingAlert() {
  return useContext(SyncInfo);
}

// Position choices stay available without interrupting a page turn.
export function ReadingAlert({ home = false }: { home?: boolean }) {
  const { problem, offline, show } = useReadingAlert();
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
      <Icon aria-hidden size={home ? 18 : 19} color={problem ? 'var(--anx-error)' : 'var(--anx-primary)'} />
      {home && <span className={problem ? 'text-xs' : 'text-xs max-[600px]:hidden'}>
        {offline ? '已断开' : problem ? '待核对' : '已连接'}
      </span>}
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
  const [undoHost, setUndoHost] = useState<HTMLDivElement | null>(null);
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
      if (!outbox.pending().some((r) => r.conflict)) setOpen(false);
    } catch (e) {
      setError({
        id: row.id,
        message: e instanceof Error ? e.message : '未能确认进度，请核对云端位置。',
      });
    } finally {
      setResolving(undefined);
    }
  }
  useEffect(() => {
    // A successful POST followed by a failed refresh must not make the
    // newly committed note disappear from an already opened list.
    const receipt = (event: Event) => {
      const { item, note } = (
        event as CustomEvent<{ item: Pending; note: CloudNote & { seq?: number; preserved?: CloudNote } }>
      ).detail;
      const deleted = item.kind === 'delete' || item.kind === 'remove-mark' || note.isDeleted;
      const book = note.bookKey ?? item.original?.bookKey;
      for (const queryKey of [['notes', 'all'], book ? ['bookNotes', book] : ['bookNotes']]) {
        qc.setQueriesData<{ latestSeq?: number; notes: CloudNote[] }>(
          { queryKey, exact: !!queryKey[1] },
          (data) => {
            if (!data || (data.latestSeq ?? 0) > (note.seq ?? note.serverSeq)) return data;
            const previous = data.notes.find((n) => n.noteKey === note.noteKey);
            if (previous && previous.serverSeq > (deleted ? (item.base ?? 0) : note.serverSeq)) return data;
            const notes = data.notes.filter((n) => n.noteKey !== note.noteKey);
            if (!deleted) notes.unshift(note);
            if (note.preserved && !notes.some((n) => n.noteKey === note.preserved!.noteKey))
              notes.unshift(note.preserved);
            return { ...data, notes };
          },
        );
      }
    };
    const update = (e?: Event) => {
      const kind = (e as CustomEvent | undefined)?.detail;
      if (kind === 'storage') setFailed(true);
      if (
        kind === 'notes' ||
        kind === 'edit' ||
        kind === 'delete' ||
        kind === 'remove-mark' ||
        kind === 'note-conflict'
      ) {
        for (const key of ['bookNotes', 'notes', 'books', 'book', 'statistics'])
          void qc.invalidateQueries({ queryKey: [key] });
      }
      setRows(outbox.pending());
      setNow(Date.now());
    };
    update();
    const recovery = outbox.consumeRecoveryNotice();
    if (recovery === 'saved') notify('断线前的阅读记录已同步。');
    if (recovery === 'conflict') notify('断线期间云端位置有变化，请在同步详情中选择阅读位置。');
    if (recovery === 'failed' || recovery === 'changed') {
      setFailed(true);
      notify(recovery === 'changed'
        ? '登录或书库已切换，未补记上次断线前的阅读记录。'
        : '部分断线前的阅读记录未能补记，请核对原件、进度和时长。');
    }
    const readingUpdate = (event: Event) =>
      readingCache.patchQueries(qc, (event as CustomEvent<ReadingUpdate>).detail);
    window.addEventListener(readingUpdateEvent, readingUpdate);
    window.addEventListener(noteReceiptEvent, receipt);
    window.addEventListener(outboxEvent, update);
    return () => {
      window.removeEventListener(readingUpdateEvent, readingUpdate);
      window.removeEventListener(noteReceiptEvent, receipt);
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
      },
      Math.min(500, Math.max(1, Math.min(...deadlines) - Date.now())),
    );
    return () => clearTimeout(timer);
  }, [rows, now]);

  // Adjacent pages of a long book can round to the same whole percentage.
  function positionLabel(row: Pending, local: boolean) {
    const here = Number(row.body?.readingPercentage) * 100;
    const remote = Number(row.conflict?.readingPercentage) * 100;
    const digits = Math.round(here) === Math.round(remote) ? 3 : 0;
    return Number((local ? here : remote).toFixed(digits)) + '%';
  }
  const needsReview = rows.some((r) => r.conflict);
  const problem = failed
    ? '云端未确认修改'
    : needsReview
      ? '有修改需核对'
      : offline
        ? '正在重新连接云端'
        : '';
  const show = useCallback(() => {
    window.dispatchEvent(new Event(inspectProgressEvent));
    setRows(outbox.pending());
    setOpen(true);
  }, []);
  useEffect(() => {
    window.addEventListener('anx:native-conflict', show);
    return () => window.removeEventListener('anx:native-conflict', show);
  }, [show]);
  const info = useMemo(() => ({ problem, offline, open, show }), [problem, offline, open, show]);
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
    // Wait for the outgoing view transition and the final progress receipt.
    const timer = window.setTimeout(() => {
      leaving.current = false;
      if (latest.current) notify(latest.current, { label: '查看详情', onClick: show });
    }, 350);
    return () => clearTimeout(timer);
  }, [reading, show]);

  const undoBar = (
    <div className={undoHost
      ? 'flex max-h-[20dvh] flex-col items-center gap-1 overflow-y-auto text-sm'
      : "pointer-events-none fixed inset-x-0 bottom-[calc(5rem+env(safe-area-inset-bottom))] z-[105] flex flex-col items-center gap-1 text-sm"}>
      {rows
        .filter((row) => row.notBefore && row.notBefore > now)
        .map((row) => (
          <div
            key={row.id}
            className="anx-panel pointer-events-auto flex items-center justify-center gap-3 px-4 py-1 shadow-lg"
            role="status"
          >
            {row.kind === 'delete' ? '即将删除想法' : '即将修改想法'}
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
  );
  return (
    <SyncInfo.Provider value={info}>
      <ThoughtUndoHost.Provider value={setUndoHost}>{children}</ThoughtUndoHost.Provider>
      {undoHost ? createPortal(undoBar, undoHost) : undoBar}
      {open && (
        <ReferenceDialog title="同步详情" onClose={() => setOpen(false)}>
          <div className="space-y-3 overflow-y-auto p-1">
            {problem && <p className="font-semibold">{problem}</p>}
            {failed && (
              <div role="alert" className="max-w-xs p-3">
                <p>云端未确认这次修改，请先核对最新记录。</p>
                <button
                  type="button"
                  className="mt-2 font-semibold underline"
                  onClick={() => setFailed(false)}
                >
                  已了解
                </button>
              </div>
            )}
            {!rows.length && !failed && !offline && <p>云端已连接。</p>}
            {rows.some((r) => r.notBefore) && <p>撤销期结束或在这段邀请 AI 时提交修改。断开连接会取消尚未提交的修改。</p>}
            {rows
              .filter((r) => r.conflict)
              .map((r) => (
                <div
                  key={r.id}
                  className="border-t pt-2"
                  style={{ borderColor: 'var(--anx-outline-variant)' }}
                >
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
                          {r.interrupted ? '使用断线前的位置' : '使用当前页面位置'}（{positionLabel(r, true)}）
                        </button>
                        <button
                          className="underline"
                          disabled={!!resolving}
                          onClick={() => void resolve(r, 'cloud')}
                        >
                          使用云端位置（{positionLabel(r, false)}）
                        </button>
                      </div>
                      {resolving === r.id && <p>正在核对进度…</p>}
                      {error?.id === r.id && <p>{error.message}</p>}
                    </div>
                  )}
                </div>
              ))}
          </div>
        </ReferenceDialog>
      )}
    </SyncInfo.Provider>
  );
}
