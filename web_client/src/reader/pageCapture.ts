import type { PDFDocumentProxy } from 'pdfjs-dist';
import { waitForPdf } from './pdfData';

export type PageSnapshot = { url: string; description: string };
export type CapturePage = (signal: AbortSignal) => Promise<PageSnapshot>;

function sheet(width: number, height: number) {
  if (!(width > 0 && height > 0)) throw new Error();
  const canvas = document.createElement('canvas');
  canvas.width = Math.max(1, Math.round(width));
  canvas.height = Math.max(1, Math.round(height));
  const ctx = canvas.getContext('2d');
  if (!ctx) throw new Error();
  return ctx;
}

function snapshot(canvas: HTMLCanvasElement, description: string): PageSnapshot {
  let url = canvas.toDataURL('image/png');
  if (url.length > 8 * 1024 * 1024) url = canvas.toDataURL('image/jpeg', 0.9);
  if (!url.startsWith('data:image/') || url.length > 8 * 1024 * 1024) throw new Error();
  return { url, description };
}

// Render only the selected physical page, independent of the scroll strip,
// spread, page zoom and reader overlays. Match the native size limit.
export async function capturePdfPage(
  doc: PDFDocumentProxy,
  pageNumber: number,
  rotation: number,
  signal: AbortSignal,
): Promise<PageSnapshot> {
  const page = await waitForPdf(doc, doc.getPage(pageNumber));
  signal.throwIfAborted();
  const turns = (rotation + page.rotate) % 360;
  const base = page.getViewport({ scale: 1, rotation: turns });
  const scale = Math.min(2, 1280 / Math.max(base.width, base.height));
  const viewport = page.getViewport({ scale, rotation: turns });
  const { canvas } = sheet(viewport.width, viewport.height);
  const task = page.render({ canvas, viewport });
  const cancel = () => task.cancel();
  signal.addEventListener('abort', cancel);
  try {
    await waitForPdf(doc, task.promise);
    signal.throwIfAborted();
    return snapshot(canvas, `PDF 第 ${pageNumber} 页整页原图，含屏幕外的页边和正文，不含阅读批注。`);
  } finally {
    signal.removeEventListener('abort', cancel);
  }
}

type ReaderWindow = Window & {
  reader?: {
    view?: {
      lastLocation?: { range?: Range };
      renderer?: { readingBounds?: DOMRect; getContents(): { doc: Document }[] };
    };
  };
};

// Foliate lays out the chapter in a very wide (or tall) nested frame. Only
// sample the current book document at visible coordinates. Never serialize
// arbitrary HTML, take a screen share or load a URL from a book.
export async function captureReadingPage(frame: HTMLIFrameElement | null, signal?: AbortSignal): Promise<PageSnapshot> {
  signal?.throwIfAborted();
  const view = (frame?.contentWindow as ReaderWindow | null)?.reader?.view;
  const range = view?.lastLocation?.range;
  const bounds = view?.renderer?.readingBounds;
  const doc = range?.startContainer.ownerDocument;
  const win = doc?.defaultView;
  const inner = win?.frameElement?.getBoundingClientRect();
  if (
    !range ||
    !bounds ||
    !doc ||
    !win ||
    !inner ||
    !view?.renderer?.getContents().some((c) => c.doc === doc)
  )
    throw new Error();
  const scale = Math.min(2, 1600 / Math.max(bounds.width, bounds.height));
  const ctx = sheet(bounds.width * scale, bounds.height * scale);
  ctx.scale(scale, scale);
  ctx.fillStyle = '#fff';
  ctx.fillRect(0, 0, bounds.width, bounds.height);
  const left = bounds.left - inner.left;
  const top = bounds.top - inner.top;
  ctx.translate(-left, -top);
  const visible = (r: DOMRect) =>
    r.width > 0 &&
    r.height > 0 &&
    r.right > left &&
    r.bottom > top &&
    r.left < left + bounds.width &&
    r.top < top + bounds.height;
  const displayed = (el: Element) => {
    if (el.closest('script,style,textarea,select,button,[data-anx-translation-position]')) return false;
    for (let p: Element | null = el; p; p = p.parentElement) {
      const css = win.getComputedStyle(p);
      if (css.visibility !== 'visible' || css.opacity === '0' || css.display === 'none') return false;
    }
    return true;
  };
  const onTop = (rect: DOMRect, el: Element) => {
    const x = (Math.max(left, rect.left) + Math.min(left + bounds.width, rect.right)) / 2;
    const y = (Math.max(top, rect.top) + Math.min(top + bounds.height, rect.bottom)) / 2;
    return doc.elementFromPoint(x, y) === el;
  };
  // A dense page can require many layout queries. Share the main thread,
  // but never put glyphs from two different viewports into one attachment.
  let resumeAt = performance.now() + 16;
  const resume = async () => {
    await new Promise<void>(resolve => setTimeout(resolve, 0));
    signal?.throwIfAborted();
    const area = view.renderer?.readingBounds;
    const rect = win.frameElement?.getBoundingClientRect();
    if (!area || !rect || view.lastLocation?.range !== range ||
        area.width !== bounds.width || area.height !== bounds.height ||
        area.left - rect.left !== left || area.top - rect.top !== top) throw new Error();
    resumeAt = performance.now() + 16;
  };
  let drawn = false;
  for (const img of doc.images) {
    if (performance.now() >= resumeAt) await resume();
    if (!img.complete || !img.naturalWidth || !/^(blob:|data:image\/)/i.test(img.currentSrc)) continue;
    const rect = img.getBoundingClientRect();
    if (!visible(rect) || !displayed(img) || !onTop(rect, img)) continue;
    if (!['contain', 'fill'].includes(win.getComputedStyle(img).objectFit)) continue;
    ctx.drawImage(img, rect.x, rect.y, rect.width, rect.height);
    drawn = true;
  }
  ctx.fillStyle = '#181818';
  ctx.textBaseline = 'middle';
  const cursor = doc.createRange();
  // The progress range may still describe the previous viewport during
  // a scroll. Bisect long paragraphs using their real layout instead.
  const paint = async (node: Text, start: number, end: number): Promise<void> => {
    if (performance.now() >= resumeAt) await resume();
    cursor.setStart(node, start);
    cursor.setEnd(node, end);
    if (!visible(cursor.getBoundingClientRect())) return;
    if (end - start > 64) {
      let middle = (start + end) >>> 1;
      if (/[\uDC00-\uDFFF]/.test(node.data[middle])) middle++;
      await paint(node, start, middle);
      await paint(node, middle, end);
      return;
    }
    for (const ch of node.data.slice(start, end)) {
      const from = start;
      start += ch.length;
      if (!ch.trim()) continue;
      cursor.setStart(node, from);
      cursor.setEnd(node, start);
      const rect = cursor.getBoundingClientRect();
      if (!visible(rect) || !onTop(rect, node.parentElement!)) continue;
      ctx.fillText(ch, rect.left, rect.top + rect.height / 2);
      drawn = true;
    }
  };
  const walker = doc.createTreeWalker(doc.body, NodeFilter.SHOW_ELEMENT | NodeFilter.SHOW_TEXT, {
    acceptNode(node) {
      if (node.nodeType === Node.TEXT_NODE) return NodeFilter.FILTER_ACCEPT;
      const el = node as Element;
      return visible(el.getBoundingClientRect()) || win.getComputedStyle(el).display === 'contents'
        ? NodeFilter.FILTER_SKIP
        : NodeFilter.FILTER_REJECT;
    },
  });
  for (let node = walker.nextNode(); node; node = walker.nextNode()) {
    if (performance.now() >= resumeAt) await resume();
    const el = node.parentElement;
    if (!el || !displayed(el)) continue;
    const style = win.getComputedStyle(el);
    if (style.color === 'rgba(0, 0, 0, 0)' || style.webkitTextFillColor === 'rgba(0, 0, 0, 0)') continue;
    ctx.font = `${style.fontStyle} ${style.fontWeight} ${style.fontSize} ${style.fontFamily}`;
    await paint(node as Text, 0, (node as Text).length);
  }
  signal?.throwIfAborted();
  if (!drawn) throw new Error();
  return snapshot(
    ctx.canvas,
    '按当前阅读区重绘原文和已加载的本书插图。字体、复杂排版和插图可能有差异，不含批注和对照译文。',
  );
}
