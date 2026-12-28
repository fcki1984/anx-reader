import type { PDFDocumentProxy } from 'pdfjs-dist';

// PDF.js has no error channel for individual range requests. Worker shutdown
// alone can leave a render or text stream waiting forever after a failed read.
const signals = new WeakMap<PDFDocumentProxy, AbortSignal>();

export function trackPdfReads(doc: PDFDocumentProxy, signal: AbortSignal) {
  signals.set(doc, signal);
  return doc;
}

export async function waitForPdf<T>(doc: PDFDocumentProxy, request: Promise<T>) {
  const signal = signals.get(doc);
  if (!signal) return request;
  let stop!: () => void;
  const cancelled = new Promise<never>((_, reject) => {
    stop = () => reject(signal.reason);
    if (signal.aborted) stop();
    else signal.addEventListener('abort', stop, { once: true });
  });
  try {
    return await Promise.race([request, cancelled]);
  } finally {
    signal.removeEventListener('abort', stop);
  }
}

export function readPdfText(doc: PDFDocumentProxy, page: number) {
  return waitForPdf(doc, doc.getPage(page).then((value) => value.getTextContent()));
}
