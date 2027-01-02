import {
  api,
  ApiError,
  checkUploadSize,
  currentDeviceId,
  libraryStorageKey,
  requestJson,
  uploadFile,
} from './client';
import { cloudAvailable, connectionEpoch } from './cloudConnection';
import { maxParallelParts, UploadScheduler } from './uploadScheduler';

// Existing tasks and native clients use 8 MiB when no size was recorded.
export const chunkSize = 8 * 1024 ** 2;
export const chunkThreshold = 1_000_000;
const MiB = 1024 ** 2;
const legacyThreshold = 4 * chunkSize;
const controlSlots = 3;
let transfers = new UploadScheduler();

export function partSizeFor(size: number) {
  if (size < chunkThreshold) return chunkSize;
  if (size <= 8_000_000) {
    // Balance the tail too. An 8 MB book should have four useful requests.
    return Math.ceil(size / Math.max(2, Math.ceil(size / 2_000_000)));
  }
  if (size < 16 * MiB) return 2 * MiB;
  if (size < 32 * MiB) return 4 * MiB;
  return size < 512 * MiB ? chunkSize : 16 * MiB;
}

export function shouldChunk(size: number) {
  // Preserve direct uploads previously available on plain LAN HTTP where
  // browsers cannot verify hashes. Never downgrade a pending cloud task.
  return size >= (globalThis.crypto?.subtle ? chunkThreshold : legacyThreshold);
}

type Target =
  | { purpose: 'import'; groupKey?: string; groupCreatedAt?: string; cabinetPath?: string; repairKey?: string }
  | { purpose: 'edition'; bookKey: string; bookVersion: number };
export type UploadRecord = {
  id: string;
  target: Target;
  fileName: string;
  sizeBytes: number;
  chunkSize?: number;
  folder?: string;
  contentKey?: string;
  state?: 'uploading' | 'processing' | 'blocked' | 'preview';
  receivedBytes?: number;
  expiresAtMs?: number;
};
export type Transfer = {
  phase: 'checking' | 'uploading' | 'processing';
  checked?: number;
  sent: number;
  received: number;
  // Bytes transmitted for this attempt, excluding resumed and repeated parts.
  transferred: number;
};
type Receipt = {
  id: string;
  purpose: Target['purpose'];
  fileName: string;
  sizeBytes: number;
  chunkSize: number;
  state: 'uploading' | 'processing' | 'preview' | 'completed' | 'failed';
  received: { index: number; sha256: string }[];
  result?: unknown;
  status?: number;
  retryable?: boolean;
  error?: string;
  message?: string;
};
type Confirmation = { relation: 'new' | 'repair'; copyProgress?: boolean; copyNotes?: boolean };

let session = new AbortController();
export function stopUploads() {
  session.abort();
  session = new AbortController();
  transfers = new UploadScheduler();
}

if (typeof window !== 'undefined') window.addEventListener('anx:cloud-paused', stopUploads);

export function uploadScope() {
  return libraryStorageKey('upload.' + (currentDeviceId() ?? '') + '.' + connectionEpoch()) + ':';
}

// Bound hashing and short control requests separately so a long part cannot
// block a status check, another file's preparation or cancellation.
let busy = 0;
const waiting: (() => void)[] = [];
export async function uploadSlot<T>(signal: AbortSignal, operation: () => Promise<T>): Promise<T> {
  signal.throwIfAborted();
  if (busy === controlSlots) {
    await new Promise<void>((resolve, reject) => {
      const wake = () => {
        signal.removeEventListener('abort', abort);
        resolve();
      };
      const abort = () => {
        waiting.splice(waiting.indexOf(wake), 1);
        reject(signal.reason);
      };
      waiting.push(wake);
      signal.addEventListener('abort', abort, { once: true });
    });
  } else busy++;
  try {
    signal.throwIfAborted();
    return await operation();
  } finally {
    const next = waiting.shift();
    if (next) next();
    else busy--;
  }
}

function delay(ms: number, signal: AbortSignal) {
  return new Promise<void>((resolve, reject) => {
    signal.throwIfAborted();
    const timer = setTimeout(() => {
      signal.removeEventListener('abort', abort);
      resolve();
    }, ms);
    function abort() {
      clearTimeout(timer);
      reject(signal.reason);
    }
    signal.addEventListener('abort', abort, { once: true });
  });
}

function interrupted(error: unknown) {
  return error instanceof ApiError
    ? error.code === 'upload_interrupted' ||
        error.code === 'upload_processing' ||
        [0, 408, 429, 500, 502, 503, 504, 520, 521, 522, 523, 524].includes(error.status) ||
        (error.status < 300 && error.code === 'request_failed')
    : error instanceof TypeError ||
        error instanceof SyntaxError ||
        (error instanceof DOMException && error.name === 'TimeoutError');
}

export function uploadIdentityChanged(error: unknown) {
  return error instanceof ApiError &&
    ((error.status === 401 && error.code === 'unauthorized') ||
      ['device_changed', 'library_changed'].includes(error.code));
}

function taskLock(id: string) {
  return uploadScope() + id;
}

// Keep the lock across pauses, retries and the edition confirmation dialog.
// A closing document automatically releases its Web Locks. No timeout or
// heartbeat can accidentally grant another tab access to a slow upload.
type Unlock = () => void;
async function lockUpload(key: string): Promise<Unlock | null | undefined> {
  try {
    if (!navigator.locks?.request || !navigator.locks.query) return undefined;
    return await new Promise<Unlock | null>((resolve, reject) => {
      void navigator.locks
        .request(key, { ifAvailable: true }, (lock) => {
          if (!lock) return resolve(null);
          return new Promise<void>((unlock) => resolve(unlock));
        })
        .catch(reject);
    });
  } catch {
    // The server also checks the active writer, target and accepted hashes.
    return undefined;
  }
}

// The cloud manifest is the only source of resumable tasks. A tab lock is
// an optional convenience and never grants another browser authorization.
export async function availableUploads() {
  if (!cloudAvailable()) throw new DOMException('云端连接已中断', 'AbortError');
  const scope = uploadScope();
  const device = currentDeviceId();
  const { records } = await requestJson<{ records: UploadRecord[] }>('/api/uploads', {
    method: 'GET',
    headers: device ? { 'X-Anx-Device': device } : undefined,
    signal: AbortSignal.any([session.signal, AbortSignal.timeout(15000)]),
  });
  if (scope !== uploadScope()) return [];
  if (
    !Array.isArray(records) ||
    records.some(
      (record) =>
        !/^[a-zA-Z0-9_-]{16,96}$/.test(record?.id) ||
        !['import', 'edition'].includes(record.target?.purpose) ||
        !Number.isSafeInteger(record.sizeBytes) ||
        record.sizeBytes <= 0 ||
        (record.chunkSize !== undefined &&
          (!Number.isSafeInteger(record.chunkSize) || record.chunkSize < 500_000 || record.chunkSize > 16 * MiB)) ||
        typeof record.fileName !== 'string' ||
        !Number.isSafeInteger(record.receivedBytes) ||
        record.receivedBytes! < 0 ||
        record.receivedBytes! > record.sizeBytes ||
        !['uploading', 'processing', 'blocked', 'preview'].includes(record.state ?? ''),
    )
  )
    throw new ApiError(502, 'invalid_receipt', '未能核对云端上传清单。');
  if (!records.length || !navigator.locks?.query) return records;
  try {
    const { held } = await navigator.locks.query();
    if (scope !== uploadScope()) return [];
    const active = new Set(held?.map((lock) => lock.name));
    return records.filter((record) => !active.has(taskLock(record.id)));
  } catch {
    return scope === uploadScope() ? records : [];
  }
}

async function sha256(data: BufferSource) {
  const digest = await crypto.subtle.digest('SHA-256', data);
  return Array.from(new Uint8Array(digest), (b) => b.toString(16).padStart(2, '0')).join('');
}

function mismatch() {
  return new ApiError(409, 'chunk_conflict', '文件内容与已接收的部分不一致。');
}

export class UploadTask {
  readonly record: UploadRecord;
  private readonly partSize: number;
  private readonly transfers = transfers;
  private readonly scope = uploadScope();
  private readonly session = session.signal;
  private readonly device = currentDeviceId();
  private started: boolean;
  private restored: boolean;
  private ownership?: Promise<boolean>;
  private unlock?: Unlock;
  private contentLock?: { key: string; file: File; unlock: Unlock };
  private abandoned = false;
  private repairKey?: string;
  private get key() {
    return this.scope + this.record.id;
  }
  private get path() {
    return '/api/uploads/' + this.record.id;
  }
  private readonly headers: Record<string, string>;
  private known = new Map<number, string>();
  private source?: File;
  private committed = false;
  expired = false;

  constructor(file: Pick<File, 'name' | 'size'>, target: Target, folder?: string, resume?: UploadRecord) {
    const id =
      resume?.id ??
      Array.from(crypto.getRandomValues(new Uint8Array(16)), (n) => n.toString(16).padStart(2, '0')).join('');
    this.partSize = resume ? resume.chunkSize ?? chunkSize : shouldChunk(file.size) ? partSizeFor(file.size) : chunkSize;
    this.record = { ...resume, id, fileName: file.name, sizeBytes: file.size, target, folder, chunkSize: this.partSize };
    this.headers = this.device ? { 'X-Anx-Device': this.device } : {};
    this.restored = this.started = !!resume;
    if (target.purpose === 'import') this.repairKey = target.repairKey;
  }

  private assertCurrent(signal: AbortSignal) {
    signal.throwIfAborted();
    this.session.throwIfAborted();
    if (!cloudAvailable() || this.scope !== uploadScope()) throw new DOMException('书库已切换', 'AbortError');
  }

  private claim() {
    return (this.ownership ??= this.acquire());
  }

  private inUse(message = '任务已在其他标签页处理，请在原页面查看。'): never {
    // Drop this failed claim, never the owner's stored record. A later
    // retry must check the currently available IDs and locks again.
    this.expired = true;
    this.abandon();
    throw new ApiError(409, 'upload_in_use', message);
  }

  private async acquire() {
    const unlock = await lockUpload(this.key);
    if (unlock === null) return false;
    this.unlock = unlock;
    this.session.addEventListener('abort', this.abandon, { once: true });
    try {
      this.assertCurrent(this.session);
      if (this.abandoned) throw new Error('Already closed');
      return true;
    } catch {
      this.abandon();
      return false;
    }
  }

  abandon = () => {
    this.abandoned = true;
    this.session.removeEventListener('abort', this.abandon);
    this.contentLock?.unlock();
    this.contentLock = undefined;
    this.unlock?.();
    this.unlock = undefined;
    this.ownership = Promise.resolve(false);
  };

  private checked(value: Receipt): Receipt {
    const { id, target, fileName, sizeBytes } = this.record;
    if (
      value?.id !== id ||
      value.purpose !== target.purpose ||
      value.fileName !== fileName ||
      value.sizeBytes !== sizeBytes ||
      value.chunkSize !== this.partSize ||
      !Array.isArray(value.received) ||
      !['uploading', 'processing', 'completed', 'preview', 'failed'].includes(value.state)
    ) {
      throw new ApiError(502, 'invalid_receipt', '未能核对上传回执。');
    }
    return value;
  }

  private async request(signal: AbortSignal, method = 'GET', suffix = '', data?: object) {
    return uploadSlot(signal, async () => {
      this.assertCurrent(signal);
      const value = await requestJson<Receipt>(this.path + suffix, {
        method,
        headers: {
          ...this.headers,
          ...(method === 'PUT' &&
            this.contentLock && {
              'X-Anx-Upload-Content': this.contentLock.key,
              ...(this.restored && { 'If-Match': '*' }),
            }),
        },
        body: data && JSON.stringify(data),
        signal: AbortSignal.any([signal, AbortSignal.timeout(30000)]),
      });
      this.assertCurrent(signal);
      return this.checked(value);
    });
  }

  private async read(signal: AbortSignal) {
    for (let attempt = 0; ; attempt++) {
      try {
        return await this.request(signal);
      } catch (e) {
        this.assertCurrent(signal);
        if (!interrupted(e) || attempt >= 2) throw e;
        await delay(350 * (attempt + 1), signal);
      }
    }
  }

  private async open(signal: AbortSignal) {
    if (this.started) {
      try {
        const receipt = await this.read(signal);
        if (receipt.state !== 'uploading') return receipt;
        // A pre-upgrade task may have no whole-file fingerprint. Verify
        // every accepted chunk before claiming it under the current login.
        for (const { index, sha256 } of receipt.received)
          if (this.known.get(index) !== sha256) throw mismatch();
        this.restored = true;
      } catch (e) {
        if (!(e instanceof ApiError && e.code === 'upload_not_found')) throw e;
        if (this.restored) {
          this.expired = true;
          this.abandon();
          throw e;
        }
      }
    }
    this.started = true;
    const { fileName, sizeBytes, target } = this.record;
    try {
      const receipt = await this.request(signal, 'PUT', '', {
        ...target, fileName, sizeBytes,
        ...(this.partSize !== chunkSize && { chunkSize: this.partSize }),
      });
      this.restored = true;
      return receipt;
    } catch (e) {
      this.assertCurrent(signal);
      if (!interrupted(e)) throw e;
      // A missing acknowledgement permits a status check, never a new write.
      return this.read(signal);
    }
  }

  private async partHash(index: number, part: Blob, signal: AbortSignal) {
    this.assertCurrent(signal);
    const cached = this.known.get(index);
    if (cached) return cached;
    if (!crypto.subtle)
      throw new ApiError(400, 'no_web_crypto', '当前浏览器无法校验分块，请使用 HTTPS 或本机地址。');
    const data = await part.arrayBuffer();
    this.assertCurrent(signal);
    const hash = await sha256(data);
    this.assertCurrent(signal);
    this.known.set(index, hash);
    return hash;
  }

  // The main file picker can start a fresh random ID even when another tab
  // holds the original ID. Lock the ordered part hashes before creating a
  // server task. Reuse them for PUT and resume, never buffer the whole file.
  private async claimContents(file: File, signal: AbortSignal, checked: (bytes: number) => void) {
    if (this.contentLock?.file === file && this.known.size === Math.ceil(file.size / this.partSize)) return;
    const { target } = this.record;
    const destination =
      target.purpose === 'edition'
        ? ['edition', target.bookKey, target.bookVersion]
        : target.repairKey
          ? ['repair', target.repairKey]
          : ['import', target.groupKey, target.groupCreatedAt, ...(target.cabinetPath ? [target.cabinetPath] : [])];
    const hashes = [];
    for (let start = 0; start < file.size; start += this.partSize) {
      const part = file.slice(start, start + this.partSize);
      hashes.push(await uploadSlot(signal, () => this.partHash(start / this.partSize, part, signal)));
      this.assertCurrent(signal);
      checked(start + part.size);
    }
    const identity = JSON.stringify([file.name, file.size, hashes]);
    const key = await sha256(new TextEncoder().encode(identity));
    this.assertCurrent(signal);
    if (this.record.contentKey && this.record.contentKey !== key) {
      throw mismatch();
    }
    if (this.contentLock?.key === key) {
      this.contentLock.file = file;
      return;
    }
    const unlock = await lockUpload(libraryStorageKey(JSON.stringify(['upload', destination, key])));
    try {
      this.assertCurrent(signal);
      if (this.abandoned) throw new DOMException('任务已关闭', 'AbortError');
      if (unlock === null) this.inUse('同一原件已在上传队列中，请回到原页面继续。');
    } catch (error) {
      unlock?.();
      throw error;
    }
    this.contentLock?.unlock();
    this.contentLock = { key, file, unlock: unlock ?? (() => {}) };
  }

  private transfer<T>(signal: AbortSignal, operation: (report: (loaded: number) => void) => Promise<T>) {
    return this.transfers.send(this, signal, async (report) => {
      try {
        this.assertCurrent(signal);
        return await operation(report);
      } catch (error) {
        if (uploadIdentityChanged(error)) this.transfers.rejectWaiting(error);
        throw error;
      }
    });
  }

  private async put(index: number, file: File, signal: AbortSignal, progress: (n: number) => void) {
    let receipt: Receipt;
    try {
      receipt = await this.transfer(signal, async (report) => {
        const part = file.slice(index * this.partSize, (index + 1) * this.partSize);
        const hash = await this.partHash(index, part, signal);
        this.assertCurrent(signal);
        return this.checked(
          await uploadFile<Receipt>(
            this.path + '/parts/' + index,
            part,
            {
              ...this.headers,
              'X-Anx-Chunk-Sha256': hash,
              'Content-Type': 'application/octet-stream',
            },
            (p) => {
              report(p.loaded);
              progress(p.loaded);
            },
            signal,
            'PUT',
          ),
        );
      });
    } catch (e) {
      this.assertCurrent(signal);
      if (!interrupted(e)) throw e;
      // A dropped HTTP/2 response does not imply a missing part.
      receipt = await this.read(signal);
    }
    this.assertCurrent(signal);
    const entry = receipt.received.find((p) => p.index === index);
    if (entry) {
      if (entry.sha256 !== this.known.get(index)) throw mismatch();
      return;
    }
    throw new ApiError(0, 'upload_interrupted', '未能确认分块，请手动继续。');
  }

  private async submit(signal: AbortSignal, confirmation?: Confirmation) {
    this.committed = true;
    const before = confirmation ? 'preview' : 'uploading';
    try {
      return await this.request(signal, 'POST', confirmation ? '/confirm' : '/commit', confirmation);
    } catch (e) {
      this.assertCurrent(signal);
      if (!interrupted(e)) throw e;
      const receipt = await this.read(signal);
      if (receipt.state !== before) return receipt;
      this.committed = false;
      throw e;
    }
  }

  private checkBook(value: unknown) {
    const key = (value as { bookKey?: unknown } | null)?.bookKey;
    if (typeof key !== 'string' || !key.trim() || (this.repairKey && key !== this.repairKey)) {
      throw new ApiError(502, 'invalid_receipt', '未能核对入库书目。');
    }
  }

  private async result(receipt: Receipt, signal: AbortSignal) {
    let ms = 250;
    while (receipt.state === 'processing') {
      await delay(ms, signal);
      receipt = await this.read(signal);
      ms = Math.min(2500, ms * 1.5);
    }
    this.assertCurrent(signal);
    if (receipt.state === 'failed') {
      this.committed = false;
      if (!receipt.retryable) {
        this.expired = true;
        this.abandon();
      }
      throw new ApiError(
        receipt.status ?? 400,
        receipt.error ?? 'invalid_book',
        receipt.message ?? '导入未完成。',
      );
    }
    if (!['completed', 'preview'].includes(receipt.state) || !receipt.result)
      throw new ApiError(502, 'invalid_receipt', '未能核对导入结果。');
    if (receipt.state === 'preview' && this.record.target.purpose !== 'edition')
      throw new ApiError(502, 'invalid_receipt', '未能核对入库结果。');
    if (receipt.state === 'completed') this.checkBook(receipt.result);
    this.committed = false;
    if (receipt.state === 'completed') {
      this.abandon();
    }
    return receipt;
  }

  // The legacy endpoint returns the book directly. Its optional operation
  // ID lets us check a lost acknowledgement without sending the book again.
  // Never reuse this ID for another File, even one of identical size and name.
  async direct(file: File, cancel: AbortSignal, update: (value: Transfer) => void) {
    checkUploadSize(file);
    const signal = AbortSignal.any([cancel, this.session]);
    this.assertCurrent(signal);
    const { target, id } = this.record;
    if (target.purpose !== 'import' || (this.source && this.source !== file)) throw mismatch();
    this.source = file;
    const check = async () => {
      try {
        const receipt = await this.read(signal);
        this.committed = true;
        update({ phase: 'processing', received: 0, sent: file.size, transferred: file.size });
        return (await this.result(receipt, signal)).result as Awaited<ReturnType<typeof api.importBookFile>>;
      } catch (e) {
        // An interrupted stream may still be unwinding on the first GET.
        if (e instanceof ApiError && e.code === 'upload_not_found') {
          this.committed = false;
          return;
        }
        throw e;
      }
    };
    if (this.started) {
      const result = await check();
      if (result) return result;
    }
    this.started = true;
    try {
      const response = await this.transfer(signal, (report) => {
        return api.importBookFile(
          file,
          target.groupKey,
          target.repairKey,
          (p) => {
            if (signal.aborted) return;
            report(p.loaded);
            update({
              phase: p.complete ? 'processing' : 'uploading',
              received: 0,
              sent: p.loaded,
              transferred: p.loaded,
            });
          },
          signal,
          id,
          target.groupCreatedAt,
          ...(target.cabinetPath ? [target.cabinetPath] : []),
        );
      });
      this.checkBook(response);
      return response;
    } catch (e) {
      this.assertCurrent(signal);
      if (!interrupted(e)) throw e;
      const result = await check();
      if (result) return result;
      throw e;
    }
  }

  async send(file: File, cancel: AbortSignal, update: (value: Transfer) => void) {
    checkUploadSize(file);
    const internal = new AbortController();
    const signal = AbortSignal.any([cancel, this.session, internal.signal]);
    this.assertCurrent(signal);
    if (file.name !== this.record.fileName || file.size !== this.record.sizeBytes) throw mismatch();
    if (!(await this.claim())) this.inUse();
    this.assertCurrent(signal);
    if (this.source !== file) this.known.clear();
    this.source = file;
    const count = Math.ceil(file.size / this.partSize);
    const progress: Transfer = { phase: 'checking', sent: 0, received: 0, transferred: 0 };
    update({ ...progress });
    try {
      await this.claimContents(file, signal, (checked) => {
        progress.checked = checked;
        update({ ...progress });
      });
      this.assertCurrent(signal);
      let receipt = await this.open(signal);
      const verified = new Set<number>();
      // Validate every previously acknowledged slice before sending any new
      // bytes. A new selection may have the same name, length and timestamps.
      for (const { index, sha256 } of receipt.received) {
        if (!Number.isInteger(index) || index < 0 || index >= count || verified.has(index)) throw mismatch();
        const part = file.slice(index * this.partSize, (index + 1) * this.partSize);
        if ((await uploadSlot(signal, () => this.partHash(index, part, signal))) !== sha256) throw mismatch();
        verified.add(index);
        progress.received += part.size;
        progress.sent += part.size;
        update({ ...progress });
      }
      this.assertCurrent(signal);
      if (!this.record.contentKey && this.contentLock) {
        this.record.contentKey = this.contentLock.key;
      }
      if (receipt.state === 'uploading') {
        progress.phase = 'uploading';
        update({ ...progress });
        let next = 0;
        const worker = async () => {
          while (next < count) {
            const index = next++;
            if (verified.has(index)) continue;
            const length = Math.min(file.size - index * this.partSize, this.partSize);
            let sent = 0;
            const advance = (n: number) => {
              if (signal.aborted || n <= sent) return;
              progress.sent += n - sent;
              progress.transferred += n - sent;
              sent = n;
              update({ ...progress });
            };
            await this.put(index, file, signal, advance);
            this.assertCurrent(signal);
            advance(length);
            progress.received += length;
            update({ ...progress });
          }
        };
        await Promise.all(Array.from({ length: Math.min(count - verified.size, maxParallelParts) }, worker));
      } else if ((receipt.state !== 'failed' || receipt.retryable) && verified.size !== count)
        throw mismatch();
      this.assertCurrent(signal);
      progress.phase = 'processing';
      update({ ...progress });
      if (receipt.state === 'uploading' || (receipt.state === 'failed' && receipt.retryable))
        receipt = await this.submit(signal);
      return await this.result(receipt, signal);
    } finally {
      // A failed worker must also stop the other workers before a retry.
      internal.abort();
    }
  }

  async confirm(body: Confirmation, cancel: AbortSignal) {
    const signal = AbortSignal.any([cancel, this.session]);
    this.assertCurrent(signal);
    if (!this.ownership || !(await this.claim()))
      throw new ApiError(409, 'upload_in_use', '请回到原页面确认预览。');
    if (this.record.target.purpose === 'edition' && body.relation === 'repair')
      this.repairKey = this.record.target.bookKey;
    const receipt = this.committed ? await this.read(signal) : undefined;
    const result = await this.result(
      receipt && receipt.state !== 'preview' ? receipt : await this.submit(signal, body),
      signal,
    );
    if (result.state !== 'completed') throw new ApiError(409, 'expired_edition', '预览已失效。');
  }

  async discard() {
    this.source = undefined;
    if (this.session.aborted || this.scope !== uploadScope()) return false;
    // A held same-browser lock blocks cancellation from a stale tab.
    if ((this.restored || this.ownership) && !(await this.claim())) return false;
    try {
      this.assertCurrent(this.session);
      if (!this.started || this.expired || this.committed) return false;
      await uploadSlot(this.session, async () => {
        this.assertCurrent(this.session);
        await requestJson(this.path, {
          method: 'DELETE',
          headers: this.headers,
          keepalive: true,
          signal: AbortSignal.any([this.session, AbortSignal.timeout(15000)]),
        });
      });
      return true;
    } catch (error) {
      // A stale row may already have expired. Other failures need a recheck.
      return error instanceof ApiError && error.code === 'upload_not_found';
    } finally {
      this.abandon();
    }
  }
}
