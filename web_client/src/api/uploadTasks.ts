import {
  api,
  ApiError,
  checkUploadSize,
  currentDeviceId,
  libraryStorageKey,
  requestJson,
  uploadFile,
} from './client';

export const chunkSize = 8 * 1024 ** 2;
export const chunkThreshold = 4 * chunkSize;
export const concurrency = 3;

type Target =
  | { purpose: 'import'; groupKey?: string; groupCreatedAt?: string; repairKey?: string }
  | { purpose: 'edition'; bookKey: string; bookVersion: number };
export type UploadRecord = {
  id: string;
  target: Target;
  fileName: string;
  sizeBytes: number;
  folder?: string;
  contentKey?: string;
  updated: number;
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
}

export function uploadScope() {
  return libraryStorageKey('upload.v1.' + (currentDeviceId() ?? '')) + ':';
}

// Use the same three slots for shelf imports, repairs and previews. Queue
// individual requests instead of holding a slot while waiting to poll or retry.
let busy = 0;
const waiting: (() => void)[] = [];
export async function uploadSlot<T>(signal: AbortSignal, operation: () => Promise<T>): Promise<T> {
  signal.throwIfAborted();
  if (busy === concurrency) {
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

function localKey(id: string) {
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
    // Without cross-tab exclusion, only fresh, non-persisted tasks are safe.
    return undefined;
  }
}

async function pruneRecord(key: string, value: string | null) {
  const unlock = await lockUpload(key);
  if (!unlock) return;
  try {
    if (localStorage.getItem(key) === value) localStorage.removeItem(key);
  } catch {
    /* Local storage may have been disabled since the scan. */
  } finally {
    unlock();
  }
}

// This snapshot only controls visibility. A resume or deletion must also
// claim the ID again, since another tab may have acted since we read it.
export async function availableUploads() {
  const scope = uploadScope();
  const records = unfinishedUploads();
  if (!records.length) return records;
  try {
    const { held } = await navigator.locks.query();
    if (scope !== uploadScope()) return [];
    const active = new Set(held?.map((lock) => lock.name));
    return records.filter((record) => !active.has(localKey(record.id)));
  } catch {
    return [];
  }
}

// Only the server's receipt is authoritative. Never store file contents,
// credentials, or infer a matching file from name and size.
export function unfinishedUploads(): UploadRecord[] {
  const found: UploadRecord[] = [];
  const prefix = uploadScope();
  try {
    for (let i = localStorage.length - 1; i >= 0; i--) {
      const key = localStorage.key(i);
      if (!key?.startsWith(prefix)) continue;
      const raw = localStorage.getItem(key);
      try {
        const saved: UploadRecord = JSON.parse(raw ?? '');
        const target = saved.target;
        if (
          key !== prefix + saved.id ||
          !/^[a-zA-Z0-9_-]{16,96}$/.test(saved.id) ||
          typeof saved.fileName !== 'string' ||
          !Number.isSafeInteger(saved.sizeBytes) ||
          saved.sizeBytes <= 0 ||
          saved.sizeBytes > 2 ** 31 ||
          !Number.isFinite(saved.updated) ||
          Date.now() - saved.updated >= 86400000 ||
          (saved.folder != null && typeof saved.folder !== 'string') ||
          !(target.purpose === 'import'
            ? typeof target.repairKey === 'string' || typeof target.groupKey === 'string'
            : target.purpose === 'edition' &&
              typeof target.bookKey === 'string' &&
              Number.isSafeInteger(target.bookVersion))
        ) {
          void pruneRecord(key, raw);
          continue;
        }
        found.push(saved);
      } catch {
        void pruneRecord(key, raw);
      }
    }
  } catch {
    // Private mode can disable local storage. In-tab pause and retry still work.
  }
  return found;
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
  persisted?: boolean;

  constructor(file: Pick<File, 'name' | 'size'>, target: Target, folder?: string, resume?: UploadRecord) {
    const id =
      resume?.id ??
      Array.from(crypto.getRandomValues(new Uint8Array(16)), (n) => n.toString(16).padStart(2, '0')).join('');
    this.record = { id, fileName: file.name, sizeBytes: file.size, target, folder, updated: Date.now() };
    if (resume?.contentKey) this.record.contentKey = resume.contentKey;
    this.headers = this.device ? { 'X-Anx-Device': this.device } : {};
    this.restored = this.started = !!resume;
    if (target.purpose === 'import') this.repairKey = target.repairKey;
  }

  private assertCurrent(signal: AbortSignal) {
    signal.throwIfAborted();
    this.session.throwIfAborted();
    if (this.scope !== uploadScope()) throw new DOMException('书库已切换', 'AbortError');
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
    if (!unlock) {
      this.persisted = false;
      return unlock === undefined && !this.restored;
    }
    this.unlock = unlock;
    this.session.addEventListener('abort', this.abandon, { once: true });
    try {
      this.assertCurrent(this.session);
      // A stale row may be left in another tab after completion or cancel.
      if (this.abandoned || (this.restored && !localStorage.getItem(this.key)))
        throw new Error('Already closed');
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

  private remember() {
    if (!this.unlock) return;
    this.record.updated = Date.now();
    try {
      localStorage.setItem(this.key, JSON.stringify(this.record));
      this.persisted = true;
    } catch {
      this.persisted = false;
    }
  }

  private forget() {
    if (!this.unlock) return;
    try {
      localStorage.removeItem(this.key);
    } catch {
      /* The server also expires unused tasks. */
    }
  }

  private checked(value: Receipt): Receipt {
    const { id, target, fileName, sizeBytes } = this.record;
    if (
      value?.id !== id ||
      value.purpose !== target.purpose ||
      value.fileName !== fileName ||
      value.sizeBytes !== sizeBytes ||
      value.chunkSize !== chunkSize ||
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
        headers: this.headers,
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
        // Reconfirm the original folder, repair key or edition version,
        // which aren't necessarily echoed in the public receipt.
      } catch (e) {
        if (!(e instanceof ApiError && e.code === 'upload_not_found')) throw e;
      }
    }
    this.started = true;
    this.remember();
    const { fileName, sizeBytes, target } = this.record;
    for (let attempt = 0; ; attempt++) {
      try {
        return await this.request(signal, 'PUT', '', { ...target, fileName, sizeBytes });
      } catch (e) {
        this.assertCurrent(signal);
        if (!interrupted(e) || attempt >= 2) throw e;
        try {
          return await this.read(signal);
        } catch (missing) {
          if (!(missing instanceof ApiError && missing.code === 'upload_not_found')) throw missing;
        }
      }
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
    if (!this.unlock || this.contentLock?.file === file) return;
    const { target } = this.record;
    const destination =
      target.purpose === 'edition'
        ? ['edition', target.bookKey, target.bookVersion]
        : target.repairKey
          ? ['repair', target.repairKey]
          : ['import', target.groupKey, target.groupCreatedAt];
    const hashes = [];
    for (let start = 0; start < file.size; start += chunkSize) {
      const part = file.slice(start, start + chunkSize);
      hashes.push(await uploadSlot(signal, () => this.partHash(start / chunkSize, part, signal)));
      this.assertCurrent(signal);
      checked(start + part.size);
    }
    const identity = JSON.stringify([this.scope, destination, file.name, file.size, hashes]);
    const key = 'anx.upload.content.' + (await sha256(new TextEncoder().encode(identity)));
    this.assertCurrent(signal);
    if (this.record.contentKey && this.record.contentKey !== key) {
      // A same-name selection must never replace or cancel the saved owner's data.
      this.expired = true;
      this.abandon();
      throw mismatch();
    }
    if (this.contentLock?.key === key) {
      this.contentLock.file = file;
      return;
    }
    const unlock = await lockUpload(key);
    try {
      this.assertCurrent(signal);
      if (this.abandoned) throw new DOMException('任务已关闭', 'AbortError');
      if (!unlock) this.inUse('同一原件已在上传队列中，请回到原页面继续。');
    } catch (error) {
      unlock?.();
      throw error;
    }
    this.contentLock?.unlock();
    this.contentLock = { key, file, unlock };
    if (!this.started) {
      // Another tab may have closed since this queue was mounted. A retry in
      // the still-open tab can now take over its ID without a page refresh.
      const saved = unfinishedUploads().find((record) => record.contentKey === key);
      if (saved) {
        this.unlock();
        this.unlock = undefined;
        this.record.id = saved.id;
        this.started = this.restored = true;
        this.ownership = this.acquire();
        if (!(await this.ownership)) this.inUse();
        this.assertCurrent(signal);
      }
      this.record.contentKey = key;
    }
  }

  private async put(index: number, part: Blob, signal: AbortSignal, progress: (n: number) => void) {
    for (let attempt = 0; ; attempt++) {
      let receipt: Receipt;
      try {
        receipt = await uploadSlot(signal, async () => {
          this.assertCurrent(signal);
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
              (p) => progress(p.loaded),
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
        this.remember();
        return;
      }
      if (attempt >= 2) throw new ApiError(0, 'upload_interrupted', '未能确认分块。');
      await delay(350 * (attempt + 1), signal);
    }
  }

  private async submit(signal: AbortSignal, confirmation?: Confirmation) {
    this.committed = true;
    const before = confirmation ? 'preview' : 'uploading';
    for (let attempt = 0; ; attempt++) {
      try {
        return await this.request(signal, 'POST', confirmation ? '/confirm' : '/commit', confirmation);
      } catch (e) {
        this.assertCurrent(signal);
        if (!interrupted(e)) throw e;
        const receipt = await this.read(signal);
        if (receipt.state !== before) return receipt;
        if (attempt >= 2) throw e;
        await delay(350 * (attempt + 1), signal);
      }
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
    const until = Date.now() + 120000;
    while (receipt.state === 'processing') {
      if (Date.now() >= until) throw new ApiError(504, 'upload_pending', '服务器还在整理，请稍后重试核对。');
      await delay(ms, signal);
      receipt = await this.read(signal);
      ms = Math.min(2500, ms * 1.5);
    }
    this.assertCurrent(signal);
    if (receipt.state === 'failed') {
      this.committed = false;
      if (!receipt.retryable) {
        this.expired = true;
        this.forget();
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
      this.forget();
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
    for (let attempt = 0; ; attempt++) {
      try {
        const response = await uploadSlot(signal, () => {
          this.assertCurrent(signal);
          return api.importBookFile(
            file,
            target.groupKey,
            target.repairKey,
            (p) => {
              if (signal.aborted) return;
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
          );
        });
        this.checkBook(response);
        return response;
      } catch (e) {
        this.assertCurrent(signal);
        if (!interrupted(e)) throw e;
        const result = await check();
        if (result) return result;
        if (attempt >= 2) throw e;
        await delay(350 * (attempt + 1), signal);
      }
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
    const count = Math.ceil(file.size / chunkSize);
    const slice = (index: number) => file.slice(index * chunkSize, (index + 1) * chunkSize);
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
        const part = slice(index);
        if ((await uploadSlot(signal, () => this.partHash(index, part, signal))) !== sha256) throw mismatch();
        verified.add(index);
        progress.received += part.size;
        progress.sent += part.size;
        update({ ...progress });
      }
      this.assertCurrent(signal);
      if (!this.record.contentKey && this.contentLock) {
        this.record.contentKey = this.contentLock.key;
        this.remember();
      }
      if (receipt.state === 'uploading') {
        progress.phase = 'uploading';
        update({ ...progress });
        let next = 0;
        const worker = async () => {
          while (next < count) {
            const index = next++;
            if (verified.has(index)) continue;
            const part = slice(index);
            let sent = 0;
            const advance = (n: number) => {
              if (signal.aborted || n <= sent) return;
              progress.sent += n - sent;
              progress.transferred += n - sent;
              sent = n;
              update({ ...progress });
            };
            await this.put(index, part, signal, advance);
            this.assertCurrent(signal);
            advance(part.size);
            progress.received += part.size;
            update({ ...progress });
          }
        };
        await Promise.all(Array.from({ length: Math.min(count, concurrency) }, worker));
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
    if (this.session.aborted || this.scope !== uploadScope()) return;
    // Even an untouched row from a previous page needs an exclusive claim
    // before removing the shared record or issuing DELETE.
    if ((this.restored || this.ownership) && !(await this.claim())) return;
    try {
      this.assertCurrent(this.session);
      this.forget();
      if (!this.started || this.expired || this.committed) return;
      await uploadSlot(this.session, async () => {
        this.assertCurrent(this.session);
        await requestJson(this.path, {
          method: 'DELETE',
          headers: this.headers,
          keepalive: true,
          signal: AbortSignal.any([this.session, AbortSignal.timeout(15000)]),
        });
      });
    } catch {
      // Interrupted cleanup is covered by server expiry. Never delete a book.
    } finally {
      this.abandon();
    }
  }
}
