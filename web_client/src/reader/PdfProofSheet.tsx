import { useCallback, useEffect, useLayoutEffect, useMemo, useRef, useState } from 'react';
import type { PDFDocumentProxy, PDFPageProxy } from 'pdfjs-dist';
import type { OcrPage } from './PdfOcr';
import { waitForPdf } from './pdfData';
import './pdfProofSheet.css';

type Props = {
  doc: PDFDocumentProxy;
  page: number;
  source?: OcrPage;
  active: number;
  onSelect: (line: number) => void;
};

type Size = { width: number; height: number };

/** OCR coordinates are normalized page coordinates, with a top-left origin. */
export function reliableLineBox(box: unknown): box is [number, number, number, number] {
  if (!Array.isArray(box) || box.length !== 4 || !box.every((v) => typeof v === 'number' && Number.isFinite(v)))
    return false;
  const [left, top, right, bottom] = box;
  return left >= 0 && top >= 0 && right <= 1 && bottom <= 1 && right - left >= 0.002 && bottom - top >= 0.002;
}

export function PdfProofSheet({ doc, page, source, active, onSelect }: Props) {
  const viewerRef = useRef<HTMLDivElement>(null);
  const canvasRef = useRef<HTMLCanvasElement>(null);
  const [painted, setPainted] = useState<{ page: number; zoom: number; width: number }>();
  const [size, setSize] = useState<Size>({ width: 0, height: 0 });
  const [zoom, setZoom] = useState(1);
  const [error, setError] = useState(false);
  const lines = source?.lines ?? [];
  const selected = Math.max(0, Math.min(active, Math.max(lines.length - 1, 0)));
  const visible = painted?.page === page && painted.zoom === zoom && painted.width === size.width;
  const valid = useMemo(() => lines.map((line) => reliableLineBox(line.box)), [lines]);
  const fitScale = useCallback(
    (baseWidth: number) => {
      const width = viewerRef.current?.clientWidth ?? size.width;
      return width > 0 ? Math.max(0.25, width / baseWidth) : 1;
    },
    [size.width],
  );

  useEffect(() => {
    const el = viewerRef.current;
    if (!el) return;
    const observer = new ResizeObserver(([entry]) => {
      if (entry) setSize({ width: entry.contentRect.width, height: entry.contentRect.height });
    });
    observer.observe(el);
    return () => observer.disconnect();
  }, []);

  useEffect(() => {
    let cancelled = false;
    let task: ReturnType<PDFPageProxy['render']> | undefined;
    setError(false);
    void waitForPdf(doc, doc.getPage(page))
      .then(async (pdfPage) => {
        if (cancelled) return;
        const base = pdfPage.getViewport({ scale: 1 });
        const scale = fitScale(base.width) * zoom;
        const viewport = pdfPage.getViewport({ scale });
        const canvas = canvasRef.current;
        if (!canvas || cancelled) return;
        const dpr = Math.min(
          window.devicePixelRatio || 1,
          3,
          Math.sqrt(16000000 / (viewport.width * viewport.height)),
        );
        canvas.width = Math.max(1, Math.ceil(viewport.width * dpr));
        canvas.height = Math.max(1, Math.ceil(viewport.height * dpr));
        canvas.style.width = `${viewport.width}px`;
        canvas.style.height = `${viewport.height}px`;
        const context = canvas.getContext('2d');
        if (!context) throw new Error('Canvas 2D context unavailable');
        task = pdfPage.render({
          canvas,
          canvasContext: context,
          viewport,
          transform: dpr === 1 ? undefined : [dpr, 0, 0, dpr, 0, 0],
        });
        await waitForPdf(doc, task.promise);
        if (!cancelled) setPainted({ page, zoom, width: size.width });
      })
      .catch((reason: unknown) => {
        if (!cancelled && (reason as { name?: string })?.name !== 'RenderingCancelledException') setError(true);
      });
    return () => {
      cancelled = true;
      task?.cancel();
    };
  }, [doc, page, zoom, fitScale, size.width]);

  // Keep the selected line visible after a row click or a narrow/rotated resize.
  useLayoutEffect(() => {
    if (!visible) return;
    const viewer = viewerRef.current;
    const marker = viewer?.querySelector<HTMLElement>(`[data-proof-line="${selected}"]`);
    if (!viewer || !marker) return;
    const box = marker.getBoundingClientRect();
    const bounds = viewer.getBoundingClientRect();
    if (
      viewer.clientHeight < 220 ||
      box.top < bounds.top + 8 ||
      box.bottom > bounds.bottom - 8 ||
      box.left < bounds.left ||
      box.right > bounds.right
    ) {
      viewer.scrollTo({
        left: Math.max(0, marker.offsetLeft + marker.offsetWidth / 2 - viewer.clientWidth / 2),
        top: Math.max(0, marker.offsetTop + marker.offsetHeight / 2 - viewer.clientHeight / 2),
        behavior: 'instant',
      });
    }
  }, [page, selected, visible, zoom, size.width, size.height, source]);

  const adjustZoom = (value: number) =>
    setZoom((current) => Math.max(0.5, Math.min(5, Math.round(current * value * 100) / 100)));
  const context = lines.slice(Math.max(0, selected - 1), Math.min(lines.length, selected + 2));
  const contextStart = Math.max(0, selected - 1);

  return (
    <section className="pdf-proof-sheet" aria-label={`PDF 第 ${page} 页原页校对`}>
      <header className="pdf-proof-head">
        <div className="pdf-proof-context" aria-live="polite" aria-label="当前行及上下文">
          {context.length ? (
            context.map((line, i) => {
              const index = contextStart + i;
              return (
                <span key={index} className={index === selected ? 'is-active' : ''}>
                  第 {index + 1} 行：{line.text || '（空行）'}
                </span>
              );
            })
          ) : (
            <span>本页没有可用的识别文字</span>
          )}
        </div>
        <div className="pdf-proof-zoom" aria-label="原页缩放控制">
          <button type="button" aria-label="缩小原页" onClick={() => adjustZoom(1 / 1.25)} disabled={zoom <= 0.5}>
            −
          </button>
          <span aria-live="polite">{Math.round(zoom * 100)}%</span>
          <button type="button" aria-label="放大原页" onClick={() => adjustZoom(1.25)} disabled={zoom >= 5}>
            ＋
          </button>
          <button type="button" onClick={() => setZoom(1)}>
            适合宽度
          </button>
        </div>
      </header>
      <div className="pdf-proof-viewport" ref={viewerRef}>
        {error && (
          <div className="pdf-proof-error" role="alert">
            无法显示 PDF 原页。
          </div>
        )}
        <div className="pdf-proof-page">
          <canvas key={page} ref={canvasRef} aria-label={`PDF 原页 ${page}`} />
          {visible &&
            lines.map((line, index) => {
              if (!valid[index]) return null;
              const [left, top, right, bottom] = line.box;
              return (
                <button
                  key={index}
                  type="button"
                  className={`pdf-proof-marker${index === selected ? ' is-active' : ''}`}
                  data-proof-line={index}
                  aria-label={`定位第 ${index + 1} 行：${line.text}`}
                  aria-pressed={index === selected}
                  style={{
                    left: `${left * 100}%`,
                    top: `${top * 100}%`,
                    width: `${(right - left) * 100}%`,
                    height: `${(bottom - top) * 100}%`,
                  }}
                  onClick={() => onSelect(index)}
                />
              );
            })}
        </div>
      </div>
    </section>
  );
}
