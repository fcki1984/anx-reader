import type { QueryClient } from '@tanstack/react-query';
import { api, ApiError, checkUploadSize } from './client';
import type { CloudBook } from './types';
import { importError, shelfViews, type ShelfView } from '../utils/shelf';
import {
  shouldChunk,
  uploadIdentityChanged,
  stopUploads,
  availableUploads,
  uploadScope,
  UploadTask,
  type Transfer,
  type UploadRecord,
} from './uploadTasks';
import { maxParallelParts, TransferRate } from './uploadScheduler';

type Location = {
  destination: string;
  folder: string;
  groupCreatedAt?: string;
  cabinetPath?: string;
  view: ShelfView;
  repairKey?: string;
  accept?: string;
};
type Outcome = 'imported' | 'duplicate' | 'deleted' | 'repaired' | 'failed' | 'cancelled';
type Phase = 'select' | 'paused' | 'queued' | Transfer['phase'] | Outcome;
type Report = { summary: string; details: string[] };
export type ImportRow = Location & {
  id: number;
  file?: File;
  name: string;
  size: number;
  task?: UploadTask;
  phase: Phase;
  received: number;
  checked?: number;
  transferred: number;
  sent: number;
  folderChanged?: boolean;
  reason?: string;
  result?: string;
  controller?: AbortController;
  batch: number;
  missing?: Set<string>;
};

export function fileAmount(bytes: number) {
  return bytes >= 1024 ** 2
    ? (bytes / 1024 ** 2).toFixed(1) + ' MiB'
    : bytes >= 1024
      ? (bytes / 1024).toFixed(1) + ' KiB'
      : bytes + ' B';
}

export function uploadEstimate(bytes: number, mbPerSecond: number) {
  if (bytes <= 0 || mbPerSecond <= 0) return '';
  const seconds = Math.ceil(bytes / 1_000_000 / mbPerSecond);
  const remaining = seconds < 60 ? seconds + ' 秒'
    : seconds < 3600 ? Math.ceil(seconds / 60) + ' 分钟'
      : Math.floor(seconds / 3600) + ' 小时 ' + Math.floor((seconds % 3600) / 60) + ' 分钟';
  const rate = mbPerSecond < 1 ? Math.max(1, Math.round(mbPerSecond * 1000)) + ' KB/s'
    : mbPerSecond.toFixed(2) + ' MB/s';
  return rate + ' · 还需约 ' + remaining;
}

export function canPause(row: ImportRow) {
  return ['queued', 'checking', 'uploading'].includes(row.phase);
}
export function inProgress(row: ImportRow) {
  return canPause(row) || row.phase === 'paused' || row.phase === 'processing';
}
function location(row: ImportRow) {
  return row.name + ' · ' + shelfViews[row.view] + ' / ' + row.folder + ' · ';
}

function report(rows: ImportRow[]): Report {
  const count = (phase: Phase) => rows.filter((r) => r.phase === phase).length;
  const summary = [
    '已导入 ' + count('imported') + ' 本',
    count('repaired') && '已补齐 ' + count('repaired') + ' 本原件',
    count('duplicate') && '跳过重复 ' + count('duplicate') + ' 本',
    count('deleted') && count('deleted') + ' 本仍在回收站',
    count('failed') && count('failed') + ' 本未导入',
    count('cancelled') && '已取消 ' + count('cancelled') + ' 本',
  ]
    .filter(Boolean)
    .join('，');
  return { summary, details: rows.map((row) => row.result ?? location(row) + row.reason) };
}

class ImportQueue {
  readonly scope = uploadScope();
  private listeners = new Set<() => void>();
  private rows: ImportRow[] = [];
  private sequence = 0;
  private running = false;
  private stopped = false;
  private batch = 0;
  private readonly rate = new TransferRate();
  private lastTick?: ReturnType<typeof setTimeout>;
  private refresh?: ReturnType<typeof setTimeout>;
  private restoring?: Promise<void>;
  private lookupError = '';
  private snapshot = { rows: this.rows, batch: 0, speed: 0, summary: '', lookupError: '' };

  constructor(
    private client: QueryClient,
    private finish: (value: Report) => void,
    private describe: (error: unknown) => string,
  ) {
    void this.refreshUploads();
  }

  refreshUploads() {
    if (this.restoring || !this.current()) return this.restoring;
    const pending = availableUploads()
      .then((records) => {
        if (!this.current()) return;
        this.lookupError = '';
        this.rows = this.rows.filter((row) => row.phase !== 'select');
        for (const record of records) {
          if (
            record.target.purpose !== 'import' ||
            this.rows.some((row) => row.task?.record.id === record.id)
          )
            continue;
          this.rows.push(this.restored(record, record.target.groupKey ?? '', record.target.repairKey));
        }
      })
      .catch((error: unknown) => {
        if (!this.current()) return;
        if (
          error instanceof ApiError &&
          ['unauthorized', 'device_changed', 'library_changed'].includes(error.code)
        ) {
          this.lookupError = this.describe(error);
          this.rows = this.rows.filter((row) => row.phase !== 'select');
        } else {
          this.lookupError = '暂时无法核对云端上传任务，请联网后重试。';
        }
      })
      .finally(() => {
        this.restoring = undefined;
        if (this.current()) this.emit();
      });
    this.restoring = pending;
    return pending;
  }

  private restored(record: UploadRecord, destination: string, repairKey?: string): ImportRow {
    const file = { name: record.fileName, size: record.sizeBytes };
    return {
      ...file,
      destination,
      repairKey,
      cabinetPath: record.target.purpose === 'import' ? record.target.cabinetPath : undefined,
      groupCreatedAt: record.target.purpose === 'import' ? record.target.groupCreatedAt : undefined,
      folder: record.folder ?? (repairKey ? '补原件' : destination === 'group:root' ? '根目录' : '原文件夹'),
      view: /\.cbz$/i.test(file.name) ? 'comic' : 'book',
      id: ++this.sequence,
      phase: 'select',
      batch: 0,
      task: new UploadTask(file, record.target, record.folder, record),
      sent: record.receivedBytes ?? 0,
      received: record.receivedBytes ?? 0,
      transferred: 0,
    };
  }

  subscribe = (fn: () => void) => {
    this.listeners.add(fn);
    return () => {
      this.listeners.delete(fn);
    };
  };
  getSnapshot = () => this.snapshot;
  private current() {
    return !this.stopped && this.scope === uploadScope();
  }

  private emit(bytesSent = 0) {
    if (!this.current()) return;
    const batch = this.rows.filter((row) => row.batch === this.batch);
    const transmitting = batch.some((row) => row.phase === 'uploading' && row.sent < row.size);
    if (!transmitting) this.rate.reset();
    const speed = transmitting ? this.rate.update(bytesSent) / 1_000_000 : 0;
    // Drop stale speeds when no more progress events arrive during a stall.
    clearTimeout(this.lastTick);
    if (speed > 0) {
      this.lastTick = setTimeout(() => this.emit(), 1000);
    }
    const finished = this.running && !batch.some(inProgress) ? report(batch) : undefined;
    this.snapshot = {
      rows: [...this.rows],
      batch: this.batch,
      speed,
      summary: finished?.summary ?? (this.running ? '' : this.snapshot.summary),
      lookupError: this.lookupError,
    };
    if (finished) {
      this.running = false;
      this.finish(finished);
      this.invalidate();
    }
    for (const fn of this.listeners) fn();
  }

  dismissSummary() {
    this.snapshot = { ...this.snapshot, summary: '' };
    for (const fn of this.listeners) fn();
  }

  private begin() {
    if (this.running) return;
    this.running = true;
    this.rate.reset();
    this.batch++;
    this.rows = this.rows.filter((row) => row.phase === 'failed' || row.phase === 'select');
  }

  add(files: File[], target: Location, books: CloudBook[]) {
    if (!files.length || !this.current()) return;
    if (this.restoring) {
      void this.restoring.then(() => this.add(files, target, books));
      return;
    }
    this.begin();
    const missing = new Set(books.filter((book) => !book.hasFile).map((book) => book.bookKey));
    for (const file of files) {
      const match = this.rows.find(
        (row) =>
          row.phase === 'select' &&
          row.name === file.name &&
          row.size === file.size &&
          row.view === target.view &&
          row.repairKey === target.repairKey &&
          (row.repairKey ||
            (row.destination === target.destination && row.groupCreatedAt === target.groupCreatedAt &&
              row.cabinetPath === target.cabinetPath)),
      );
      if (match) {
        this.prepare(match, file);
        match.missing = missing;
      } else {
        this.rows.push({
          ...target,
          file,
          name: file.name,
          size: file.size,
          id: ++this.sequence,
          phase: 'queued',
          batch: this.batch,
          sent: 0,
          received: 0,
          transferred: 0,
          missing,
        });
      }
    }
    this.pump();
  }

  private prepare(row: ImportRow, file: File) {
    if (
      row.task?.expired ||
      (row.task && !row.task.record.state && !shouldChunk(row.task.record.sizeBytes) && file !== row.file)
    ) {
      void row.task?.discard();
      row.task = undefined;
    }
    row.phase = 'queued';
    row.batch = this.batch;
    row.file = file;
    row.reason = undefined;
    row.checked = undefined;
    row.sent = row.received = row.transferred = 0;
  }

  retry(rows: ImportRow[], replacement?: File, refreshed = false) {
    if (!this.current()) return;
    if (!refreshed && rows.some((row) => row.task?.expired && row.file)) {
      // The original tab may have closed since our failed claim. Re-read the
      // server only on a user retry and attach the matching task, if any.
      void this.refreshUploads()?.then(() => {
        if (!this.current() || this.lookupError) return;
        for (const row of rows.filter((item) => item.task?.expired)) {
          const saved = this.rows.find(
            (item) =>
              item.phase === 'select' &&
              item.name === row.name &&
              item.size === row.size &&
              item.destination === row.destination &&
              item.repairKey === row.repairKey &&
              item.groupCreatedAt === row.groupCreatedAt && item.cabinetPath === row.cabinetPath,
          );
          if (!saved) continue;
          row.task = saved.task;
          this.rows = this.rows.filter((item) => item !== saved);
        }
        this.retry(rows, replacement, true);
      });
      return;
    }
    const allowed = rows.filter(
      (r) =>
        this.rows.includes(r) &&
        !r.folderChanged &&
        ((r.phase === 'failed' && (r.file || replacement)) || (r.phase === 'select' && replacement)),
    );
    if (!allowed.length) return;
    this.begin();
    for (const row of allowed) {
      const file = replacement ?? row.file!;
      if (
        replacement &&
        row.phase === 'failed' &&
        !row.task?.record.state &&
        (row.size !== file.size || row.name !== file.name)
      ) {
        void row.task?.discard();
        row.task = undefined;
        row.name = file.name;
        row.size = file.size;
      }
      this.prepare(row, file);
    }
    this.pump();
  }

  pause(rows: ImportRow[]) {
    for (const row of rows.filter(canPause)) {
      row.phase = 'paused';
      row.controller?.abort();
      row.controller = undefined;
      row.sent = row.received;
      row.transferred = Math.min(row.transferred, row.received);
    }
    this.pump();
  }

  resume(rows: ImportRow[]) {
    for (const row of rows) if (row.phase === 'paused') row.phase = 'queued';
    this.pump();
  }

  cancel(rows: ImportRow[]) {
    for (const row of rows) {
      if (row.phase === 'processing') continue;
      if (['failed', 'select'].includes(row.phase)) this.rows = this.rows.filter((r) => row !== r);
      else if (!canPause(row) && row.phase !== 'paused') continue;
      row.controller?.abort();
      if (row.phase === 'failed' && row.task?.record.state) {
        // Closing an error does not cancel a shared cloud upload.
        row.task.abandon();
        void this.refreshUploads();
      } else {
        const shared = row.phase === 'select';
        void row.task?.discard().then((confirmed) => {
          if (shared && !confirmed && this.current()) void this.refreshUploads();
        });
      }
      row.phase = 'cancelled';
      row.reason = '已取消';
      this.release(row);
    }
    this.pump();
  }

  private release(row: ImportRow) {
    row.controller = undefined;
    row.file = undefined;
    row.task = undefined;
    row.missing = undefined;
  }

  stop() {
    this.stopped = true;
    clearTimeout(this.refresh);
    clearTimeout(this.lastTick);
    for (const row of this.rows) {
      row.controller?.abort();
      row.task?.abandon();
      this.release(row);
    }
    this.rows = [];
    this.snapshot = { rows: [], batch: 0, speed: 0, summary: '', lookupError: '' };
    for (const fn of this.listeners) fn();
  }

  private invalidate() {
    if (!this.current()) return;
    clearTimeout(this.refresh);
    this.refresh = undefined;
    // A background import shouldn't repeatedly refetch the open reader.
    const refetchType = window.location.pathname.startsWith('/read/') ? 'none' : 'active';
    for (const key of ['books', 'book', 'notes', 'statistics', 'cloudStorage', 'cabinets'])
      void this.client.invalidateQueries({ queryKey: [key], refetchType });
  }

  private pump() {
    if (!this.current()) return;
    let available =
      maxParallelParts - this.rows.filter((r) => r.phase === 'uploading' || r.phase === 'checking').length;
    for (const row of this.rows) {
      if (available <= 0) break;
      if (row.phase !== 'queued') continue;
      available--;
      row.phase = 'checking';
      row.controller = new AbortController();
      void this.run(row, row.controller.signal);
    }
    this.emit();
  }

  private async run(row: ImportRow, signal: AbortSignal) {
    const file = row.file!;
    const start = performance.now();
    let sentAt = 0;
    const live = () => this.current() && !signal.aborted;
    // Keep an invalid file in a large selection from recursing into pump.
    await Promise.resolve();
    if (!live()) return;
    const update = (value: Transfer) => {
      if (!live()) return;
      const waiting = row.phase !== 'processing' && value.phase === 'processing';
      if (waiting) sentAt = performance.now();
      const before = row.transferred;
      Object.assign(row, value);
      if (waiting) this.pump();
      else this.emit(row.transferred - before);
    };
    try {
      const invalid = importError(file.name, row.view);
      if (invalid) {
        row.reason = invalid;
        row.phase = 'failed';
        return;
      }
      checkUploadSize(file);
      let result: Awaited<ReturnType<typeof api.importBookFile>>;
      row.task ??= new UploadTask(
        file,
        row.repairKey
          ? { purpose: 'import', repairKey: row.repairKey }
          : { purpose: 'import', groupKey: row.destination, groupCreatedAt: row.groupCreatedAt, cabinetPath: row.cabinetPath },
        row.folder,
      );
      if (
        row.task.record.state ||
        shouldChunk(file.size) ||
        shouldChunk(row.task.record.sizeBytes)
      ) {
        const receipt = await row.task.send(file, signal, update);
        result = receipt.result as typeof result;
      } else {
        result = await row.task.direct(file, signal, update);
      }
      if (!live()) return;
      row.received = row.sent = file.size;
      row.phase = result.isDeleted
        ? 'deleted'
        : result.alreadyExists
          ? 'duplicate'
          : result.repaired || row.missing?.has(result.bookKey)
            ? 'repaired'
            : 'imported';
      row.reason = {
        deleted: '请先在回收站恢复',
        duplicate: '跳过重复原件',
        repaired: '已补齐原件，保留原进度和笔记',
        imported: '已导入',
      }[row.phase];
      const prefix =
        !row.repairKey && ((result.groupKey && result.groupKey !== row.destination) ||
          (row.cabinetPath && row.phase !== 'imported'))
          ? row.name + ' · ' + shelfViews[row.view] + ' · 保留原位置 · '
          : location(row);
      const seconds = (ms: number) => (ms / 1000).toFixed(2) + ' 秒';
      const end = performance.now();
      row.result =
        prefix +
        row.reason +
        ' · ' +
        fileAmount(file.size) +
        (sentAt > start
          ? ' · 上传 ' +
            seconds(sentAt - start) +
            (row.transferred
              ? '（' + (row.transferred / (sentAt - start) / 1000).toFixed(2) + ' MB/s）'
              : '') +
            ' · 等待响应 ' +
            seconds(end - sentAt)
          : ' · 共 ' + seconds(end - start));
      this.release(row);
      this.refresh ??= setTimeout(() => this.invalidate(), 350);
    } catch (e) {
      if (!live()) return;
      if (uploadIdentityChanged(e)) {
        clearShelfImports(this.client);
        return;
      }
      const unconfirmed =
        row.phase === 'processing' &&
        !row.task?.expired &&
        (e instanceof TypeError ||
          e instanceof SyntaxError ||
          (e instanceof ApiError && (e.status === 0 || (e.status >= 500 && e.status !== 507 && e.code !== 'fb2_unavailable'))));
      row.phase = 'failed';
      if (e instanceof ApiError && e.code === 'chunk_conflict') {
        // A wrong file selection must not delete the original cloud task.
        row.file = undefined;
      }
      row.folderChanged = e instanceof ApiError && ['group_changed', 'wrong_shelf'].includes(e.code);
      if (row.folderChanged) {
        void this.client.invalidateQueries({ queryKey: ['groups'] });
        if (row.cabinetPath) void this.client.invalidateQueries({ queryKey: ['cabinets'] });
        void row.task?.discard();
        this.release(row);
      }
      row.reason = row.folderChanged
        ? row.cabinetPath ? '书柜或丛书已变动，请在目标位置重新选择文件导入。'
          : '文件夹已变动，请在目标文件夹重新选择文件导入。'
        : unconfirmed
          ? '暂时无法确认入库结果。重试时会先核对服务器回执。'
          : this.describe(e);
    } finally {
      if (live()) {
        row.controller = undefined;
        this.pump();
      }
    }
  }
}

const queues = new WeakMap<QueryClient, ImportQueue>();

export function shelfImports(
  client: QueryClient,
  finish: (value: Report) => void,
  describe: (error: unknown) => string,
) {
  let queue = queues.get(client);
  if (!queue || queue.scope !== uploadScope()) {
    queue?.stop();
    queues.set(client, (queue = new ImportQueue(client, finish, describe)));
  }
  return queue;
}

export function clearShelfImports(client: QueryClient) {
  stopUploads();
  queues.get(client)?.stop();
  queues.delete(client);
}
