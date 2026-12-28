import { getDocument, PDFDataRangeTransport, PDFWorker } from 'pdfjs-dist/legacy/build/pdf.mjs';
import { bookFileUrl, libraryUrl } from '../api/client';
import type { CloudBook } from '../api/types';
import { trackPdfReads } from './pdfData';

const blockSize = 64 * 1024;
const options = {
  cMapUrl: '/pdfjs/cmaps/',
  cMapPacked: true,
  standardFontDataUrl: '/pdfjs/standard_fonts/',
  wasmUrl: '/pdfjs/wasm/',
  withCredentials: true,
  disableAutoFetch: true,
  disableStream: true,
  disableRange: false,
  rangeChunkSize: blockSize,
};

// PDF.js may combine consecutive chunks into one request. Keep browser
// cache keys independent of that grouping and only read the requested bytes.
class PdfBlocks extends PDFDataRangeTransport {
  private readonly controller = new AbortController();
  readonly signal = this.controller.signal;
  private readonly prefix: string;
  private readonly query: string;
  readonly failure = new Promise<never>((_, reject) => {
    this.fail = reject;
  });
  declare private fail: (reason: unknown) => void;

  constructor(
    key: string,
    private readonly version: string,
    length: number,
  ) {
    super(length, null, true);
    this.prefix = '/api/pdf/' + encodeURIComponent(key) + '/block/';
    this.query = libraryUrl('?v=' + encodeURIComponent(version));
  }

  private async block(start: number) {
    const stop = Math.min(start + blockSize, this.length);
    const url = this.prefix + start / blockSize + this.query;
    const response = await fetch(url, { credentials: 'same-origin', signal: this.controller.signal });
    if (response.status === 409) throw Error('PDF 原件或书库已更新，请重新打开。');
    if (response.status !== 200 || response.headers.get('etag') !== `"${this.version}-${start}-${stop}"`) {
      throw Error('无法核对 PDF 原件，请重新打开。');
    }
    const bytes = new Uint8Array(await response.arrayBuffer());
    if (bytes.length !== stop - start) throw Error('PDF 文件块不完整，请重试。');
    return bytes;
  }

  async open() {
    // A view can unmount in the same tick. Cancelling an in-flight cache
    // validation can force a second view to download the whole block again.
    await Promise.resolve();
    this.controller.signal.throwIfAborted();
    // Check access to this edition before starting a worker or asking for
    // a PDF password. Pass the first block directly to avoid fetching it twice.
    this.initialData = await this.block(0);
    this.controller.signal.throwIfAborted();
    const worker = new PDFWorker();
    try {
      return { task: getDocument({ ...options, worker, range: this }), worker };
    } catch (error) {
      worker.destroy();
      throw error;
    }
  }

  override requestDataRange(begin: number, end: number) {
    const { signal } = this.controller;
    const read = async () => {
      const result = new Uint8Array(end - begin);
      let next = begin;
      const worker = async () => {
        while (next < end) {
          const start = next;
          next += blockSize;
          result.set(await this.block(start), start - begin);
        }
      };
      const count = Math.min(4, Math.ceil((end - begin) / blockSize));
      await Promise.all(Array.from({ length: count }, worker));
      if (!signal.aborted) this.onDataRange(begin, result);
    };
    void read().catch((error) => {
      if (!signal.aborted) {
        this.controller.abort(error);
        this.fail(error);
      }
    });
  }

  cancel() {
    this.abort();
    this.fail(this.controller.signal.reason);
  }

  override abort() {
    this.controller.abort();
  }
}

export function openPdfFile(book: CloudBook) {
  // Older book records may lack the length required by PDFDataRangeTransport.
  if (!book.fileSizeBytes || !book.fileSha256) {
    return getDocument({ ...options, url: bookFileUrl(book) });
  }
  const range = new PdfBlocks(book.bookKey, book.fileSha256, book.fileSizeBytes);
  const opening = range.open();
  let settled = false;
  const document = opening
    .then(({ task }) => task.promise)
    .then((doc) => trackPdfReads(doc, range.signal))
    .finally(() => {
      settled = true;
    });
  let closing: Promise<void> | undefined;
  const destroy = () => {
    range.cancel();
    // A worker still waiting for a range cannot finish its PDF.js teardown
    // handshake. Terminate our own worker directly until the document opens.
    return (closing ??= opening.then(
      async ({ task, worker }) => {
        try {
          if (settled) await task.destroy();
        } finally {
          worker.destroy();
        }
      },
      () => {},
    ));
  };
  // PDFDataRangeTransport has no error callback. Reject a pending open and
  // stop any worker waiting on a failed page, including after the first page.
  void range.failure.catch(destroy).catch(() => {});
  return {
    promise: Promise.race([document, range.failure]),
    set onPassword(handler: ReturnType<typeof getDocument>['onPassword']) {
      void opening.then(
        ({ task }) => {
          task.onPassword = handler;
        },
        () => {},
      );
    },
    destroy,
  };
}
