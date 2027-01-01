import { useLayoutEffect, useMemo } from 'react';
import { ApiError, bookFileUrl, libraryStorageKey, sessionCheckEvent } from '../api/client';
import type { CloudBook } from '../api/types';
import { onResourceClear } from './readerResources';

type Source = {
  scope: string;
  url: string;
  version: string;
  size: number;
  format: string;
};

const MiB = 1024 * 1024;
const readLimit = () => {
  const memory = (navigator as Navigator & { deviceMemory?: number }).deviceMemory;
  return (memory && memory <= 2 ? 4 : 16) * MiB;
};

function source(book: CloudBook): Source {
  return {
    scope: libraryStorageKey(book.bookKey),
    url: bookFileUrl(book),
    version: book.fileSha256 || '',
    size: book.fileSizeBytes ?? 0,
    format: book.format.toLowerCase(),
  };
}

function smallEdition(book: Source) {
  return book.format === 'epub' && !!book.version &&
    Number.isSafeInteger(book.size) && book.size > 0 && book.size <= readLimit();
}

// Only one successful, recent edition is eligible for speculative validation.
// No book bytes, reading positions or persistent keys are stored here.
let recent: { source: Source; opened: number } | undefined;
onResourceClear(() => { recent = undefined; });

export function rememberOpenedBook(book: CloudBook) {
  const file = source(book);
  recent = book.hasFile && !book.isDeleted && smallEdition(file)
    ? { source: file, opened: Date.now() } : undefined;
}

class FileReadError extends Error {}
const changed = '书籍原件已变化，请重新核对版本。';
const unavailable = '未能读取书籍原件，请检查连接后重试。';

async function readFile(file: Source, signal: AbortSignal, active: () => boolean) {
  // StrictMode and an immediate back navigation must not double a request.
  await Promise.resolve();
  signal.throwIfAborted();
  if (!active()) throw new FileReadError(changed);
  const response = await fetch(file.url, { credentials: 'same-origin', cache: 'no-cache', signal });
  if (response.status !== 200) {
    // A proxy can answer 401 or 403 with its own error page. Only act on
    // confirmed application errors from a request that still belongs here.
    const { status } = response;
    if (![401, 404, 409].includes(status)) throw new FileReadError(unavailable);
    const code = (await response.json().catch(() => null))?.error;
    signal.throwIfAborted();
    if (!active()) throw new FileReadError(unavailable);
    if (status === 401 && code === 'unauthorized') {
      window.dispatchEvent(new Event(sessionCheckEvent));
      throw new ApiError(status, code, '登录状态已失效，请重新登录后再试。');
    }
    if (status === 409 && (code === 'library_changed' || code === 'device_changed'))
      throw new ApiError(status, code, '当前书库或登录设备已变化，请重新打开。');
    if (status === 409 && (code === 'source_changed' || code === 'book_changed')) throw new FileReadError(changed);
    if (status === 404 && ['file_not_found', 'blob_not_found', 'book_not_found', 'not_found'].includes(code))
      throw new FileReadError('云库中找不到这本书的原件。');
    throw new FileReadError(unavailable);
  }
  const etag = response.headers.get('etag');
  const encoding = response.headers.get('content-encoding');
  const length = encoding && encoding !== 'identity' ? 0 : Number(response.headers.get('content-length'));
  if ((file.version && etag && etag !== '"' + file.version + '"') ||
      (file.size > 0 && length > 0 && length !== file.size)) {
    await response.body?.cancel().catch(() => {});
    throw new FileReadError(changed);
  }
  // Some browser profiles fail while materializing a disk-backed response
  // as a Blob. Read once as bytes only when BOTH size checks permit it.
  const blob = smallEdition(file) && length === file.size
    ? new Blob([await response.arrayBuffer()]) : await response.blob();
  signal.throwIfAborted();
  if (!blob.size || (file.size > 0 && blob.size !== file.size))
    throw new FileReadError('书籍原件读取不完整，请检查连接后重试。');
  return blob;
}

export type OpeningFont = { fontName: string; fontPath: string };
export type BookFileResult = { file: Blob; font?: OpeningFont; expectedText?: string; initialProgress?: number; pageAnchor?: boolean; error?: never } | { error: string; file?: never };

function request(file: Source, active: () => boolean) {
  const controller = new AbortController();
  const done = readFile(file, controller.signal, active).then<BookFileResult, BookFileResult>(
    (blob) => ({ file: blob }),
    (error) => ({ error: error instanceof FileReadError || error instanceof ApiError ? error.message : unavailable }),
  );
  return { file, done, controller, claimed: false };
}

// The candidate is never sent to Foliate before the current book query has
// confirmed the account, generation, edition, size and availability.
export class BookOpening {
  private pending?: ReturnType<typeof request>;
  private readonly scope: string;
  private active = false;
  constructor(private readonly bookKey: string, private readonly version?: string | null) {
    this.scope = libraryStorageKey(bookKey);
  }

  private current = () => this.active && this.scope === libraryStorageKey(this.bookKey);

  mount = () => {
    this.active = true;
    const stop = onResourceClear((reason) => {
      if (reason === 'session') this.cancel();
      else if (!this.pending?.claimed) this.drop();
    });
    if (this.current() && !this.pending && recent && recent.source.scope === this.scope && smallEdition(recent.source) &&
        (!this.version || this.version === recent.source.version) &&
        Date.now() >= recent.opened && Date.now() - recent.opened < 5 * 60_000) {
      this.pending = request(recent.source, this.current);
    }
    return () => {
      stop();
      this.active = false;
      // React may immediately remount the same effect in development.
      queueMicrotask(() => { if (!this.active) this.drop(); });
    };
  };

  cancel = () => {
    this.active = false;
    this.drop();
  };

  drop() {
    this.pending?.controller.abort();
    this.pending = undefined;
  }

  prepare(book: CloudBook) {
    const current = source(book);
    if (!this.active || !book.hasFile || book.isDeleted || current.scope !== this.scope ||
        (this.version && this.version !== current.version) ||
        current.format === 'pdf' || current.format === 'cbz') {
      this.drop();
      return;
    }
    const prior = this.pending?.file;
    if (prior && prior.url === current.url && prior.size === current.size && prior.format === current.format) return;
    this.drop();
    this.pending = request(current, this.current);
  }

  async take(book: CloudBook, font?: () => OpeningFont): Promise<BookFileResult> {
    this.prepare(book);
    const reading = this.pending;
    if (!reading) return { error: changed };
    reading.claimed = true;
    const result = await reading.done;
    if (!this.current() || reading.controller.signal.aborted) return { error: changed };
    // A replacement rule can remount a frame while its file is still in
    // flight. Both waiters may finish, but only the live frame can receive it.
    if (this.pending === reading) this.pending = undefined;
    // Use only an already decoded face. Late fonts are delivered by changeStyle.
    const ready = font?.();
    if (result.file && ready?.fontPath.startsWith('blob:')) return { ...result, font: ready };
    return result;
  }
}

// Reference and citation readers receive an already checked edition.
export function useKnownBookFile(book: CloudBook) {
  const opening = useMemo(() => new BookOpening(book.bookKey, book.fileSha256),
    [book.bookKey, book.filePath, book.fileSha256]);
  useLayoutEffect(() => {
    const stop = opening.mount();
    opening.prepare(book);
    return stop;
  }, [opening]);
  return opening;
}
