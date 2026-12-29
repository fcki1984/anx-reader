import type { CloudBook, CloudNote } from './types';

// One entry per write. A second tab can acknowledge exactly the same id, but
// cannot remove another tab's later edit or redirect a request to another URL.
type Kind = 'progress' | 'opened' | 'reading-time' | 'notes' | 'edit' | 'delete';
export interface ReadingWrite {
  kind: Kind;
  key: string;
  body?: Record<string, unknown>;
  base?: number;
  notBefore?: number;
  // Local fallback when the all-notes query has never loaded on this device.
  original?: CloudNote;
}
interface ProgressReceipt {
  serverSeq?: number;
  title?: string;
  lastReadPosition: string;
  readingPercentage: number;
  progressHlc: string;
}
export interface Pending extends ReadingWrite {
  conflict?: ProgressReceipt;
  sourceTab?: string;
  unsent?: boolean;
  // Once a request may have reached the server its id and body are immutable.
  followUp?: { id: string; color?: string };
  requestId?: string;
  id: string;
  created: number;
}
type Sender = (url: string, init: RequestInit) => Promise<unknown>;

function operationId() {
  return Array.from(crypto.getRandomValues(new Uint8Array(16)), (n) => n.toString(16).padStart(2, '0')).join(
    '',
  );
}
export const readingTab = operationId();
export const inspectProgressEvent = 'anx:inspect-progress';
export const resolvedProgressEvent = 'anx:resolved-progress';
export const noteReceiptEvent = 'anx:note-receipt';
export const outboxEvent = 'anx:reading-outbox';
export function storageWarning() {
  window.dispatchEvent(new CustomEvent(outboxEvent, { detail: 'storage' }));
}
const changed = (detail = '') => window.dispatchEvent(new CustomEvent(outboxEvent, { detail }));

export function readingOutbox(
  scope: () => string | undefined,
  send: Sender,
  receive?: (key: string, receipt?: Partial<CloudBook> & { seq?: number }, submittedAt?: unknown) => void,
) {
  let active: Promise<void> | undefined;
  let wake = false;
  const rejected = new Set<string>();
  const prefix = () => (scope() ? scope() + ':' : undefined);

  const progressVersions = new Map<string, { progressHlc: string; serverSeq: number }>();
  type Position = Pick<ProgressReceipt, 'lastReadPosition' | 'readingPercentage'>;
  // Only the primary reader subscribes. A preview or background GET never
  // opens a book or moves its local position.
  let reading:
    | {
        id: string;
        title?: string;
        position: Position;
        beforeFirstPage?: ProgressReceipt;
        accepts?: (position: string) => boolean;
      }
    | undefined;
  function trackReading(key: string, initial: ProgressReceipt) {
    const current = {
      id: prefix() + key,
      title: initial.title,
      position: { lastReadPosition: initial.lastReadPosition, readingPercentage: initial.readingPercentage },
    };
    reading = current;
    rememberVersion(key, initial);
    return () => {
      if (reading === current) reading = undefined;
    };
  }
  function markPosition(
    key: string,
    position: Position,
    options?: {
      first?: boolean;
      accepts?: (remote: string) => boolean;
    },
  ) {
    if (reading?.id !== prefix() + key || !position.lastReadPosition) return;
    if (options?.accepts) reading.accepts = options.accepts;
    if (options?.first && reading.position.lastReadPosition) return;
    reading.position = position;
    if (reading.beforeFirstPage) {
      const delayed = reading.beforeFirstPage;
      delete reading.beforeFirstPage;
      observeProgress(key, delayed);
    }
  }

  function rememberVersion(key: string, receipt: ProgressReceipt) {
    if (!receipt.progressHlc || !prefix()) return;
    const scopedKey = prefix() + key;
    const serverSeq = receipt.serverSeq ?? 0;
    if ((progressVersions.get(scopedKey)?.serverSeq ?? 0) <= serverSeq)
      progressVersions.set(scopedKey, { serverSeq, progressHlc: receipt.progressHlc });
  }

  // SSE and reconnect GETs pass through the same gate. A different cloud
  // position is evidence for a choice, not permission to rebase a local write.
  function observeProgress(key: string, receipt: ProgressReceipt) {
    const start = prefix();
    if (!start || !receipt.progressHlc) return;
    const version = progressVersions.get(start + key);
    if (version && (receipt.serverSeq ?? 0) < version.serverSeq) return;
    if (
      reading?.id !== start + key ||
      receipt.progressHlc === version?.progressHlc ||
      !receipt.lastReadPosition ||
      !Number.isFinite(receipt.readingPercentage) ||
      (reading.accepts && !reading.accepts(receipt.lastReadPosition))
    ) {
      rememberVersion(key, receipt);
      return;
    }
    const { lastReadPosition, readingPercentage, progressHlc, serverSeq } = receipt;
    const local = reading.position;
    // A brand new book can receive another device's progress before its
    // own first page has rendered. Do not silently adopt that write base.
    if (!local.lastReadPosition) {
      if ((reading.beforeFirstPage?.serverSeq ?? 0) <= (serverSeq ?? 0)) reading.beforeFirstPage = receipt;
      return;
    }
    try {
      const row = pending().find((r) => r.kind === 'progress' && r.key === key);
      if (
        row?.conflict &&
        (row.conflict.progressHlc === progressHlc || (row.conflict.serverSeq ?? 0) > (serverSeq ?? 0))
      )
        return;
      if (local.lastReadPosition !== lastReadPosition) {
        const created = Date.now();
        const entry: Pending = {
          id: operationId(),
          kind: 'progress',
          key,
          created,
          sourceTab: readingTab,
          // An incoming conflict is not another local visit. Keep the actual
          // offline timestamp, if there was a pending movement.
          body: { ...row?.body, ...local },
          conflict: {
            title: receipt.title ?? reading.title,
            lastReadPosition,
            readingPercentage,
            progressHlc,
            serverSeq,
          },
        };
        localStorage.setItem(start + entry.id, JSON.stringify(entry));
        if (row && stillPending(start, row)) localStorage.removeItem(start + row.id);
        changed();
      } else if (row?.conflict && local.lastReadPosition === lastReadPosition && stillPending(start, row)) {
        discard(row.id);
      }
      rememberVersion(key, receipt);
    } catch {
      // Preserve the old write base if even saving the choice failed.
      storageWarning();
    }
  }

  function pending() {
    const start = prefix();
    const rows: Pending[] = [];
    if (!start) return rows;
    try {
      for (const k of Object.keys(localStorage)) {
        if (!k.startsWith(start)) continue;
        const raw = localStorage.getItem(k);
        if (!raw) continue;
        const item = JSON.parse(raw) as Pending;
        if (k === start + item.id && typeof item.key === 'string') rows.push(item);
      }
    } catch {
      throw new Error('浏览器无法读取待同步记录');
    }
    return rows.sort((a, b) => a.created - b.created);
  }

  function discard(id: string) {
    if (!scope()) return;
    localStorage.removeItem(prefix() + id);
    rejected.delete(id);
    changed();
  }

  function stillPending(start: string, item: Pending) {
    return prefix() === start && localStorage.getItem(start + item.id) === JSON.stringify(item);
  }

  // An offline bookmark toggle cancels the unsent POST. If its response
  // was lost, replay it first and use its real key and version for DELETE.
  async function reviseMark(id: string, color?: string) {
    const start = prefix();
    const row = pending().find((w) => w.id === id);
    if (
      !start ||
      !row ||
      !stillPending(start, row) ||
      rejected.has(id) ||
      (row.kind !== 'notes' && row.kind !== 'edit') ||
      row.body?.branch ||
      row.body?.type === 'thought'
    )
      return;
    if (row.unsent) {
      if (!color && row.kind === 'notes') return discard(id);
      if (color) row.body = { ...row.body, color };
      else {
        row.kind = 'delete';
        delete row.body;
      }
    } else {
      row.followUp = { id: operationId(), color };
    }
    try {
      localStorage.setItem(start + id, JSON.stringify(row));
    } catch (e) {
      storageWarning();
      throw e;
    }
    changed();
    void flush();
  }

  function acknowledgeNote(start: string, item: Pending, response: unknown) {
    const note = response as CloudNote | undefined;
    if (item.followUp && !note?.isDeleted) {
      if (!note?.noteKey || !note.serverSeq) throw new Error('云端未确认笔记');
      // A replay can return a newer cloud version. Never overwrite
      // another device's changes while finishing a local toggle.
      if (
        note.color !== item.body?.color ||
        (item.kind === 'notes' &&
          (note.cfi !== item.body?.cfi ||
            note.type !== item.body?.type ||
            note.content !== item.body?.content ||
            note.chapter !== item.body?.chapter ||
            (note.readerNote ?? '') !== (item.body?.readerNote ?? '') ||
            (note.referenceJson ?? '') !== (item.body?.referenceJson ?? '')))
      )
        throw { status: 409 };
      const { id, color } = item.followUp;
      const next: Pending = {
        id: item.id,
        requestId: id,
        created: item.created,
        unsent: true,
        kind: color ? 'edit' : 'delete',
        key: note.noteKey,
        base: note.serverSeq,
        original: note,
        body: color ? { bookKey: note.bookKey, color } : undefined,
      };
      localStorage.setItem(start + item.id, JSON.stringify(next));
      wake = true;
    } else localStorage.removeItem(start + item.id);
    if (note?.noteKey) window.dispatchEvent(new CustomEvent(noteReceiptEvent, { detail: { item, note } }));
  }

  function acknowledgeProgress(start: string, item: Pending, response: unknown, useCloud = false) {
    const receipt = response as ProgressReceipt | null;
    if (
      !receipt ||
      typeof receipt.lastReadPosition !== 'string' ||
      !Number.isFinite(receipt.readingPercentage) ||
      !receipt.progressHlc
    ) {
      throw new Error('云端未确认阅读位置');
    }
    const { title, lastReadPosition, readingPercentage, progressHlc } = receipt;
    // A successful HTTP response also carries the winning position when a
    // delayed write lost. Keep both versions across reloads until chosen.
    if (!useCloud && lastReadPosition !== item.body?.lastReadPosition) {
      const conflict = {
        title,
        lastReadPosition,
        readingPercentage,
        progressHlc,
        serverSeq: receipt.serverSeq,
      };
      try {
        localStorage.setItem(start + item.id, JSON.stringify({ ...item, conflict }));
      } catch (error) {
        storageWarning();
        throw error;
      }
      receive?.(item.key, receipt);
      changed('progress');
      return false;
    }
    rememberVersion(item.key, receipt);
    if (item.conflict) markPosition(item.key, { lastReadPosition, readingPercentage });
    localStorage.removeItem(start + item.id);
    receive?.(item.key, receipt, item.body?.readAt);
    changed('progress');
    if (item.conflict) {
      window.dispatchEvent(
        new CustomEvent(resolvedProgressEvent, {
          detail: { bookKey: item.key, lastReadPosition, readingPercentage },
        }),
      );
    }
    return true;
  }

  async function resolveProgress(item: Pending, choice: 'local' | 'cloud') {
    const start = prefix();
    if (!start || !item.conflict || item.kind !== 'progress' || !stillPending(start, item)) return;
    const url = '/api/books/' + encodeURIComponent(item.key);
    const local = choice === 'local';
    const response = await send(
      local ? url + '/progress' : url,
      local
        ? {
            method: 'PATCH',
            headers: { 'X-Anx-Operation': item.id, 'X-Anx-Tab': readingTab },
            body: JSON.stringify({ ...item.body, resolveProgressHlc: item.conflict.progressHlc }),
            signal: AbortSignal.timeout(15000),
          }
        : { method: 'GET', signal: AbortSignal.timeout(15000) },
    );
    if (!stillPending(start, item)) return;
    if (!acknowledgeProgress(start, item, response, !local))
      throw new Error('云端位置又有变化，请重新选择。');
  }

  async function drain(start: string) {
    const rows = pending();
    for (const item of rows) {
      if (prefix() !== start || !navigator.onLine) break;
      if (item.notBefore && item.notBefore > Date.now()) continue;
      if (item.conflict || rejected.has(item.id) || !stillPending(start, item)) continue;
      const key = encodeURIComponent(item.key);
      const routes = {
        progress: ['PATCH', '/api/books/' + key + '/progress'],
        opened: ['POST', '/api/books/' + key + '/opened'],
        'reading-time': ['POST', '/api/books/' + key + '/reading-time'],
        notes: ['POST', '/api/books/' + key + '/notes'],
        edit: ['PUT', '/api/notes/' + key],
        delete: ['DELETE', '/api/notes/' + key],
      };
      if (!Object.hasOwn(routes, item.kind)) continue;
      const [method, url] = routes[item.kind];
      const headers = new Headers({ 'X-Anx-Operation': item.requestId ?? item.id });
      if (item.kind === 'progress' || item.kind === 'opened' || item.kind === 'reading-time')
        headers.set('X-Anx-Tab', item.sourceTab ?? readingTab);
      if (item.base != null) headers.set('X-Anx-Base-Seq', String(item.base));
      if (item.unsent) {
        delete item.unsent;
        localStorage.setItem(start + item.id, JSON.stringify(item));
      }
      const controller = new AbortController();
      const timer = setTimeout(() => controller.abort(), 15000);
      try {
        const response = await send(url, {
          method,
          headers,
          body: JSON.stringify(item.body),
          keepalive: item.kind === 'progress' || item.kind === 'opened' || item.kind === 'reading-time',
          signal: controller.signal,
        });
        if (prefix() !== start) return;
        if (!stillPending(start, item)) {
          // A fast page turn may replace a request that was already on the wire.
          // Only advance the successor's base for our own confirmed position.
          if (item.kind === 'progress' && item.sourceTab === readingTab) {
            const receipt = response as ProgressReceipt;
            if (receipt?.progressHlc && receipt.lastReadPosition === item.body?.lastReadPosition) {
              rememberVersion(item.key, receipt);
              const next = pending().find(
                (r) =>
                  r.kind === 'progress' &&
                  r.key === item.key &&
                  r.sourceTab === readingTab &&
                  !r.conflict &&
                  r.body?.baseProgressHlc === item.body?.baseProgressHlc,
              );
              if (next && stillPending(start, next)) {
                next.body = { ...next.body, baseProgressHlc: receipt.progressHlc };
                localStorage.setItem(start + next.id, JSON.stringify(next));
              }
            }
          }
          continue;
        }
        if (item.kind === 'progress') {
          acknowledgeProgress(start, item, response);
          continue;
        }
        if (item.kind === 'opened' || item.kind === 'reading-time') {
          const receipt = response as { lastReadAtIso?: string; totalReadingSeconds?: number; seq?: number };
          if (item.kind === 'opened' && !Number.isFinite(Date.parse(receipt?.lastReadAtIso ?? '')))
            throw new Error('云端未确认最近阅读时间');
          localStorage.removeItem(start + item.id);
          // Neither an open nor a time receipt can advance the location version.
          receive?.(
            item.key,
            item.kind === 'opened'
              ? { lastReadAtIso: receipt.lastReadAtIso }
              : { totalReadingSeconds: receipt?.totalReadingSeconds, seq: receipt?.seq },
            item.body?.readAt,
          );
        } else acknowledgeNote(start, item, response);
        changed(item.kind);
      } catch (error) {
        const { status, code } = error as { status?: number; code?: string };
        // Older servers can lack visit receipts. Keep a transiently failed
        // visit for retry without blocking a page turn or an independent note.
        if (item.kind === 'opened' && (!status || status >= 500) && code !== 'library_changed') continue;
        if (
          !status ||
          status >= 500 ||
          status === 401 ||
          status === 403 ||
          status === 429 ||
          code === 'library_changed'
        )
          break;
        // An obsolete edit must not block time, progress or independent notes.
        rejected.add(item.id);
        changed();
      } finally {
        clearTimeout(timer);
      }
    }
  }

  function flush(): Promise<void> {
    const start = prefix();
    if (!start) return Promise.resolve();
    if (active) {
      wake = true;
      return active;
    }
    active = (async () => {
      do {
        wake = false;
        await drain(start);
      } while (wake && start === prefix());
    })()
      .catch(storageWarning)
      .finally(() => {
        active = undefined;
        // A reconnect may arrive after the drain loop exits but before
        // this promise settles. Join the new pass instead of losing it.
        if (wake && start === prefix()) return flush();
      });
    return active;
  }

  async function saveWithId(write: ReadingWrite) {
    const start = prefix();
    if (!start) throw new Error('请先连接书库');
    const id = operationId();
    const created = Date.now();
    const entry: Pending = { ...write, id, created };
    if (write.kind === 'notes' && write.body?.type === 'thought') {
      entry.body = { ...write.body, clientThoughtId: operationId() };
    }
    if (write.kind === 'notes' || write.kind === 'edit' || write.original?.type === 'bookmark')
      entry.unsent = true;
    if (write.body?.branch) {
      const count = Object.keys(write.body.branch).length;
      if (count && !window.confirm('这条想法下的 ' + count + ' 条回复也会移除，10 秒内可撤销。继续吗？'))
        throw new Error('已取消');
      entry.notBefore = Date.now() + 10000;
    }
    try {
      if (
        entry.kind === 'progress' &&
        typeof entry.body?.lastReadPosition === 'string' &&
        Number.isFinite(entry.body.readingPercentage)
      ) {
        markPosition(entry.key, {
          lastReadPosition: entry.body.lastReadPosition,
          readingPercentage: Number(entry.body.readingPercentage),
        });
      }
      const earlier =
        entry.kind === 'progress' || entry.kind === 'opened'
          ? pending().filter((r) => r.kind === entry.kind && r.key === entry.key)
          : [];
      if (entry.kind === 'progress') {
        const conflict = earlier.find((row) => row.conflict);
        if (conflict) {
          if (!entry.body?.lastReadPosition || !Number.isFinite(entry.body.readingPercentage))
            return conflict.id;
          entry.conflict = conflict.conflict;
        }
        entry.sourceTab = readingTab;
        const baseProgressHlc =
          earlier.at(-1)?.body?.baseProgressHlc ?? progressVersions.get(start + entry.key)?.progressHlc;
        entry.body = { readAt: new Date(created).toISOString(), baseProgressHlc, ...entry.body };
      }
      if (entry.kind === 'opened' || entry.kind === 'reading-time') entry.sourceTab = readingTab;
      if (entry.kind === 'reading-time') entry.body = { ...entry.body, idempotencyKey: 'web-time-' + id };
      localStorage.setItem(start + id, JSON.stringify(entry));
      for (const row of earlier) {
        if (row.created <= created && stillPending(start, row)) localStorage.removeItem(start + row.id);
      }
    } catch (e) {
      storageWarning();
      throw e;
    }
    if (entry.kind === 'progress' || entry.kind === 'opened') receive?.(entry.key);
    changed();
    if (entry.notBefore) window.setTimeout(() => void flush(), Math.max(1, entry.notBefore - Date.now() + 1));
    if (!entry.conflict) void flush();
    return id;
  }
  async function save(write: ReadingWrite) {
    await saveWithId(write);
  }

  function retry() {
    rejected.clear();
    return flush();
  }

  return {
    save,
    saveWithId,
    flush,
    retry,
    pending,
    discard,
    rejected,
    reviseMark,
    resolveProgress,
    observeProgress,
    trackReading,
    markPosition,
  };
}
