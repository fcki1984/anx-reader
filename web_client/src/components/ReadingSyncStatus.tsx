import { useEffect, useState } from 'react';
import { useQueryClient } from '@tanstack/react-query';
import { outbox } from '../api/client';
import type { CloudNote } from '../api/types';
import { noteReceiptEvent, outboxEvent, type Pending } from '../api/readingOutbox';

const labels = {
  progress: '进度',
  'reading-time': '时长',
  notes: '新增笔记',
  edit: '修改笔记',
  delete: '删除笔记',
};

export function ReadingSyncStatus() {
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
    } catch (e) {
      setError({ id: row.id, message: e instanceof Error ? e.message : '请联网后重试，位置仍保存在此浏览器。' });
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
      if (
        (kind && kind !== 'storage') ||
        (e?.type === 'storage' && (e as StorageEvent).key?.includes('reading.outbox.v1'))
      ) {
        const keys =
          kind === 'progress'
            ? ['books', 'book']
            : kind === 'reading-time'
              ? ['statistics', 'book', 'books']
              : ['bookNotes', 'notes', 'books', 'book', 'statistics'];
        for (const key of keys) void qc.invalidateQueries({ queryKey: [key] });
      }
      clearTimeout(timer);
      timer = window.setTimeout(() => {
        try {
          const pending = outbox.pending();
          setRows(pending);
          setNow(Date.now());
          if (pending.some((r) => r.notBefore && r.notBefore <= Date.now() && !outbox.rejected.has(r.id)))
            void outbox.flush();
          if (!pending.length) setOpen(false);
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
    window.addEventListener(noteReceiptEvent, receipt);
    window.addEventListener('online', retry);
    document.addEventListener('visibilitychange', retry);
    window.addEventListener('storage', update);
    window.addEventListener(outboxEvent, update);
    return () => {
      clearTimeout(timer);
      clearInterval(tick);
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

  if (!rows.length && !failed) return null;
  const conflicts = rows.filter((r) => r.conflict || outbox.rejected.has(r.id));
  const readingOnly =
    !failed && !conflicts.length && rows.every((r) => r.kind === 'progress' || r.kind === 'reading-time');
  return (
    <section
      data-reading-pending={readingOnly || undefined}
      className="relative z-[100] shrink-0 text-sm"
      style={{ background: 'var(--anx-primary-container)', color: 'var(--anx-on-primary-container)' }}
      aria-label="待同步修改"
    >
      {rows
        .filter((row) => row.notBefore && row.notBefore > now)
        .map((row) => (
          <div key={row.id} className="flex items-center justify-center gap-3 p-1" role="status">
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
      {failed && (
        <div role="alert" className="max-w-xs p-3">
          浏览器存储不可用，修改可能未保存。请先复制文字并检查站点空间。
        </div>
      )}
      {rows.length > 0 && (
        <button className="w-full px-4 py-2" onClick={() => setOpen(!open)} aria-expanded={open}>
          {conflicts.length ? '有修改需核对 · ' : ''}
          {rows.length} 条待同步
        </button>
      )}
      {open && rows.length > 0 && (
        <div className="anx-panel absolute left-1/2 top-full max-h-[60dvh] w-[24rem] max-w-[96vw] -translate-x-1/2 space-y-3 overflow-auto p-4 shadow-lg">
          <p>已保存在此浏览器，恢复连接后自动提交到原书库。清除站点数据会丢失这些修改。</p>
          <button
            className="font-semibold"
            style={{ color: 'var(--anx-primary)' }}
            onClick={() => void outbox.retry()}
          >
            立即重试
          </button>
          {rows.map((r) => (
            <div key={r.id} className="border-t pt-2" style={{ borderColor: 'var(--anx-outline-variant)' }}>
              <strong>
                {r.body?.type === 'thought' ? '想法' : labels[r.kind]} ·{' '}
                {new Date(r.created).toLocaleTimeString('zh-CN')}
              </strong>
              <p className="whitespace-pre-wrap break-words select-text">
                {String(
                  r.body?.readerNote ||
                    r.body?.content ||
                    r.body?.chapterTitle ||
                    (r.kind === 'reading-time' ? r.body?.deltaSeconds + ' 秒' : r.key),
                )}
              </p>
              {r.conflict && (
                <div className="space-y-2" role="alert">
                  <p>{r.conflict.title || r.key} 的云端位置已更新。请选择从哪里继续阅读，选择前暂停同步这本书的位置。</p>
                  <div className="flex flex-wrap gap-3">
                    <button className="underline" disabled={!!resolving} onClick={() => void resolve(r, 'local')}>
                      使用本地位置（{Math.round(Number(r.body?.readingPercentage) * 100)}%）
                    </button>
                    <button className="underline" disabled={!!resolving} onClick={() => void resolve(r, 'cloud')}>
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
                      if (window.confirm('只移除此条未提交的本地修改？此操作无法撤销。'))
                        outbox.discard(r.id);
                    }}
                  >
                    放弃此条修改
                  </button>
                </>
              )}
            </div>
          ))}
        </div>
      )}
    </section>
  );
}
