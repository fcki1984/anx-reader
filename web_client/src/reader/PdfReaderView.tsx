import React, { useCallback, useEffect, useMemo, useRef, useState } from 'react';
import { useQuery, useQueryClient } from '@tanstack/react-query';
import {
  ArrowLeft,
  Bookmark,
  BookmarkCheck,
  BookOpen,
  ChevronLeft,
  ChevronRight,
  Columns2,
  Copy,
  Grid,
  Highlighter,
  List,
  MessageSquare,
  RotateCw,
  Scan,
  Search,
  Share2,
  Sparkles,
  Square,
  SunMoon,
  Trash2,
  Undo2,
  X,
  ZoomIn,
  ZoomOut,
} from 'lucide-react';
import * as pdfjsLib from 'pdfjs-dist';
import type { PDFDocumentProxy, PDFPageProxy } from 'pdfjs-dist';
import pdfWorkerUrl from 'pdfjs-dist/build/pdf.worker.min.mjs?url';
import { useNavigate } from 'react-router-dom';
import { api, bookFileUrl } from '../api/client';
import type { CloudBook, CloudNote, CloudSyncEvent } from '../api/types';
import { ExcerptShareModal } from '../components/ExcerptShareModal';
import { InBookAiPanel } from './InBookAiPanel';
import {
  decodePdfPageCfi,
  decodePdfRegionAnchor,
  decodePdfSelectionAnchor,
  encodePdfPageCfi,
  encodePdfRegionAnchor,
  encodePdfSelectionAnchor,
  extractPdfPageNumber,
  formatLocalDateIso,
  type PdfRegionAnchor,
} from './locators';
import { HIGHLIGHT_COLORS } from './readerStyle';
import { ThoughtThreadPanel } from './ThoughtThreadPanel';

pdfjsLib.GlobalWorkerOptions.workerSrc = pdfWorkerUrl;

type PdfSidePanel = 'none' | 'toc' | 'thumbs' | 'notes' | 'search' | 'thought' | 'ai';
type PdfLayoutMode = 'single' | 'double' | 'scroll';
type PdfFitMode = 'fit-width' | 'fit-page' | 'manual';
type PdfToneFilter = 'normal' | 'sepia' | 'dark';

interface PdfOutlineNode {
  title: string;
  pageNumber: number | null;
  children: PdfOutlineNode[];
}

interface PdfSearchHit {
  pageNumber: number;
  snippet: string;
  matchIndex: number;
}

interface PdfTextSelectionPopup {
  pageNumber: number;
  text: string;
  cfi: string;
  x: number;
  y: number;
}

interface DraftRegionBox {
  pageNumber: number;
  left: number;
  top: number;
  right: number;
  bottom: number;
}

interface PdfReaderViewProps {
  book: CloudBook;
  initialCfiParam: string | null;
  latestRemoteEvent: CloudSyncEvent | null;
}

const PDF_PREFS_KEY = 'anx_web_pdf_prefs_v1';

interface PdfPrefs {
  layout: PdfLayoutMode;
  fit: PdfFitMode;
  zoom: number;
  rotation: number;
  tone: PdfToneFilter;
  coverSingle: boolean;
}

function loadPdfPrefs(): PdfPrefs {
  try {
    const raw = localStorage.getItem(PDF_PREFS_KEY);
    if (raw) {
      const p = JSON.parse(raw) as Partial<PdfPrefs>;
      return {
        layout: p.layout === 'double' || p.layout === 'scroll' ? p.layout : 'single',
        fit: p.fit === 'fit-page' || p.fit === 'manual' ? p.fit : 'fit-width',
        zoom: typeof p.zoom === 'number' && p.zoom >= 0.5 && p.zoom <= 3 ? p.zoom : 1.25,
        rotation: typeof p.rotation === 'number' ? ((p.rotation % 360) + 360) % 360 : 0,
        tone: p.tone === 'sepia' || p.tone === 'dark' ? p.tone : 'normal',
        coverSingle: p.coverSingle !== false,
      };
    }
  } catch {
    // ignore
  }
  return {
    layout: 'single',
    fit: 'fit-width',
    zoom: 1.25,
    rotation: 0,
    tone: 'normal',
    coverSingle: true,
  };
}

function savePdfPrefs(prefs: PdfPrefs) {
  try {
    localStorage.setItem(PDF_PREFS_KEY, JSON.stringify(prefs));
  } catch {
    // ignore
  }
}

async function resolveOutlineDestPage(
  doc: PDFDocumentProxy,
  dest: unknown,
): Promise<number | null> {
  try {
    let resolved: unknown = dest;
    if (typeof dest === 'string') {
      resolved = await doc.getDestination(dest);
    }
    if (!Array.isArray(resolved) || resolved.length === 0) return null;
    const ref = resolved[0];
    if (typeof ref === 'number') return ref + 1;
    if (ref && typeof ref === 'object') {
      const idx = await doc.getPageIndex(ref as Parameters<PDFDocumentProxy['getPageIndex']>[0]);
      return idx + 1;
    }
  } catch {
    // ignore broken outline links
  }
  return null;
}

async function parseOutlineTree(
  doc: PDFDocumentProxy,
  items: Awaited<ReturnType<PDFDocumentProxy['getOutline']>>,
): Promise<PdfOutlineNode[]> {
  if (!items || items.length === 0) return [];
  const out: PdfOutlineNode[] = [];
  for (const item of items) {
    const pageNumber = await resolveOutlineDestPage(doc, item.dest);
    const children = item.items?.length ? await parseOutlineTree(doc, item.items) : [];
    out.push({ title: item.title || '(无标题)', pageNumber, children });
  }
  return out;
}

interface PdfPageCanvasProps {
  doc: PDFDocumentProxy;
  pageNumber: number;
  containerWidth: number;
  containerHeight: number;
  fit: PdfFitMode;
  zoom: number;
  rotation: number;
  tone: PdfToneFilter;
  regionMode: boolean;
  pageRegionNotes: Array<{ note: CloudNote; rect: PdfRegionAnchor }>;
  pageTextNotes: CloudNote[];
  highlightedCfi: string | null;
  searchHighlightQuery: string;
  onTextSelected: (sel: PdfTextSelectionPopup) => void;
  onRegionDrawn: (box: DraftRegionBox) => void;
  onRegionClick: (note: CloudNote) => void;
}

function PdfPageCanvas({
  doc,
  pageNumber,
  containerWidth,
  containerHeight,
  fit,
  zoom,
  rotation,
  tone,
  regionMode,
  pageRegionNotes,
  pageTextNotes,
  highlightedCfi,
  searchHighlightQuery,
  onTextSelected,
  onRegionDrawn,
  onRegionClick,
}: PdfPageCanvasProps) {
  const wrapperRef = useRef<HTMLDivElement>(null);
  const canvasRef = useRef<HTMLCanvasElement>(null);
  const textLayerRef = useRef<HTMLDivElement>(null);
  const pageTextRef = useRef<string>('');
  const [dims, setDims] = useState<{ width: number; height: number }>({ width: 640, height: 880 });
  const [dragStart, setDragStart] = useState<{ x: number; y: number } | null>(null);
  const [dragCurrent, setDragCurrent] = useState<{ x: number; y: number } | null>(null);

  useEffect(() => {
    let cancelled = false;
    let renderTask: ReturnType<PDFPageProxy['render']> | null = null;
    let textLayer: pdfjsLib.TextLayer | null = null;

    async function renderPage() {
      try {
        const page = await doc.getPage(pageNumber);
        if (cancelled) return;

        const baseVp = page.getViewport({ scale: 1, rotation });
        let scale = zoom;
        if (fit === 'fit-width') {
          scale = Math.max(0.4, Math.min(3, (containerWidth - 32) / baseVp.width));
        } else if (fit === 'fit-page') {
          const sw = (containerWidth - 32) / baseVp.width;
          const sh = (containerHeight - 32) / baseVp.height;
          scale = Math.max(0.4, Math.min(3, Math.min(sw, sh)));
        }

        const viewport = page.getViewport({ scale, rotation });
        if (cancelled) return;
        setDims({ width: Math.round(viewport.width), height: Math.round(viewport.height) });

        const canvas = canvasRef.current;
        if (!canvas) return;
        const dpr = Math.min(window.devicePixelRatio || 1, 2.5);
        canvas.width = Math.max(1, Math.floor(viewport.width * dpr));
        canvas.height = Math.max(1, Math.floor(viewport.height * dpr));
        canvas.style.width = `${viewport.width}px`;
        canvas.style.height = `${viewport.height}px`;

        const ctx = canvas.getContext('2d');
        if (!ctx) return;
        ctx.setTransform(1, 0, 0, 1, 0, 0);
        ctx.clearRect(0, 0, canvas.width, canvas.height);

        renderTask = page.render({
          canvas,
          viewport,
          transform: dpr !== 1 ? [dpr, 0, 0, dpr, 0, 0] : undefined,
        });
        await renderTask.promise;
        if (cancelled) return;

        // Render selectable TextLayer
        const textDiv = textLayerRef.current;
        if (textDiv) {
          textDiv.innerHTML = '';
          textDiv.style.setProperty('--scale-factor', `${viewport.scale}`);
          const textContent = await page.getTextContent();
          if (cancelled) return;
          pageTextRef.current = textContent.items
            .map((item) => ('str' in item ? item.str : ''))
            .join('');

          textLayer = new pdfjsLib.TextLayer({
            textContentSource: textContent,
            container: textDiv,
            viewport,
          });
          await textLayer.render();

          // Visually tint search hits and text highlights on matching spans
          if (!cancelled && textDiv) {
            const spans = Array.from(textDiv.querySelectorAll('span'));
            const q = searchHighlightQuery.trim().toLowerCase();
            for (const sp of spans) {
              const txt = sp.textContent ?? '';
              if (q && txt.toLowerCase().includes(q)) {
                sp.style.backgroundColor = 'rgba(250, 204, 21, 0.45)';
                sp.style.borderRadius = '2px';
              } else {
                const matchedNote = pageTextNotes.find(
                  (n) => n.content && txt.trim().length >= 3 && n.content.includes(txt.trim()),
                );
                if (matchedNote) {
                  const hex = matchedNote.color.replace(/^#/, '') || '66CCFF';
                  sp.style.backgroundColor = `#${hex}44`;
                  sp.style.borderRadius = '2px';
                }
              }
            }
          }
        }
      } catch (err) {
        if (!cancelled && (err as { name?: string })?.name !== 'RenderingCancelledException') {
          // Non-fatal render interruption
        }
      }
    }

    void renderPage();

    return () => {
      cancelled = true;
      try {
        renderTask?.cancel();
      } catch {
        // ignore
      }
      try {
        textLayer?.cancel();
      } catch {
        // ignore
      }
    };
  }, [doc, pageNumber, containerWidth, containerHeight, fit, zoom, rotation, searchHighlightQuery, pageTextNotes]);

  const handleMouseUp = () => {
    if (regionMode) return;
    const sel = window.getSelection();
    if (!sel || sel.isCollapsed) return;
    const text = sel.toString().trim();
    if (!text) return;
    const textDiv = textLayerRef.current;
    if (!textDiv || !sel.anchorNode || !textDiv.contains(sel.anchorNode)) return;

    const range = sel.getRangeAt(0);
    const rect = range.getBoundingClientRect();
    const full = pageTextRef.current;
    const idx = full.indexOf(text);
    const startOffset = idx >= 0 ? idx : 0;
    const endOffset = startOffset + text.length;
    const cfi = encodePdfSelectionAnchor({
      startPage: pageNumber,
      startOffset,
      endPage: pageNumber,
      endOffset,
    });
    onTextSelected({
      pageNumber,
      text,
      cfi,
      x: rect.left + rect.width / 2,
      y: Math.max(64, rect.top - 10),
    });
  };

  const toNormalizedCoords = (e: React.PointerEvent<HTMLDivElement>) => {
    const el = wrapperRef.current;
    if (!el) return { x: 0, y: 0 };
    const r = el.getBoundingClientRect();
    return {
      x: Math.max(0, Math.min(1, (e.clientX - r.left) / Math.max(1, r.width))),
      y: Math.max(0, Math.min(1, (e.clientY - r.top) / Math.max(1, r.height))),
    };
  };

  const handlePointerDown = (e: React.PointerEvent<HTMLDivElement>) => {
    if (!regionMode) return;
    e.preventDefault();
    (e.currentTarget as HTMLElement).setPointerCapture(e.pointerId);
    const pt = toNormalizedCoords(e);
    setDragStart(pt);
    setDragCurrent(pt);
  };

  const handlePointerMove = (e: React.PointerEvent<HTMLDivElement>) => {
    if (!regionMode || !dragStart) return;
    setDragCurrent(toNormalizedCoords(e));
  };

  const handlePointerUp = (e: React.PointerEvent<HTMLDivElement>) => {
    if (!regionMode || !dragStart || !dragCurrent) return;
    try {
      (e.currentTarget as HTMLElement).releasePointerCapture(e.pointerId);
    } catch {
      // ignore
    }
    const left = Math.min(dragStart.x, dragCurrent.x);
    const right = Math.max(dragStart.x, dragCurrent.x);
    const top = Math.min(dragStart.y, dragCurrent.y);
    const bottom = Math.max(dragStart.y, dragCurrent.y);
    setDragStart(null);
    setDragCurrent(null);
    if (right - left >= 0.02 && bottom - top >= 0.015) {
      onRegionDrawn({ pageNumber, left, top, right, bottom });
    }
  };

  const filterCss =
    tone === 'dark'
      ? 'invert(0.88) hue-rotate(180deg) contrast(0.95)'
      : tone === 'sepia'
        ? 'sepia(0.28) brightness(0.96)'
        : 'none';

  return (
    <div
      ref={wrapperRef}
      data-pdf-page={pageNumber}
      onMouseUp={handleMouseUp}
      className="relative mx-auto shrink-0 overflow-hidden rounded-md shadow-md"
      style={{
        width: dims.width,
        height: dims.height,
        backgroundColor: '#ffffff',
        border: '1px solid var(--anx-outline-variant)',
      }}
    >
      <canvas
        ref={canvasRef}
        className="block"
        style={{ filter: filterCss }}
      />
      <div
        ref={textLayerRef}
        className="anx-pdf-text-layer"
        style={{ pointerEvents: regionMode ? 'none' : 'auto' }}
      />

      {/* Persistent Region Box Overlays (pdf-rect:v1:...) */}
      <div className="pointer-events-none absolute inset-0 z-10">
        {pageRegionNotes.map(({ note, rect }) => {
          const colorHex = `#${note.color.replace(/^#/, '') || '66CCFF'}`;
          const isFocused = highlightedCfi === note.cfi;
          return (
            <button
              key={note.noteKey}
              type="button"
              data-pdf-region-note={note.noteKey}
              onClick={(e) => {
                e.stopPropagation();
                onRegionClick(note);
              }}
              title={note.readerNote || note.content}
              className="pointer-events-auto absolute rounded-sm transition-all hover:opacity-95"
              style={{
                left: `${rect.left * 100}%`,
                top: `${rect.top * 100}%`,
                width: `${(rect.right - rect.left) * 100}%`,
                height: `${(rect.bottom - rect.top) * 100}%`,
                backgroundColor: `${colorHex}33`,
                border: `${isFocused ? 3 : 2}px solid ${colorHex}`,
                boxShadow: isFocused ? `0 0 0 3px ${colorHex}55` : undefined,
              }}
            />
          );
        })}
      </div>

      {/* Region Draw Capture Layer */}
      {regionMode && (
        <div
          data-testid={`pdf-region-layer-${pageNumber}`}
          onPointerDown={handlePointerDown}
          onPointerMove={handlePointerMove}
          onPointerUp={handlePointerUp}
          className="absolute inset-0 z-20 cursor-crosshair"
        >
          {dragStart && dragCurrent && (
            <div
              className="pointer-events-none absolute border-2 border-dashed"
              style={{
                left: `${Math.min(dragStart.x, dragCurrent.x) * 100}%`,
                top: `${Math.min(dragStart.y, dragCurrent.y) * 100}%`,
                width: `${Math.abs(dragCurrent.x - dragStart.x) * 100}%`,
                height: `${Math.abs(dragCurrent.y - dragStart.y) * 100}%`,
                borderColor: 'var(--anx-primary)',
                backgroundColor: 'rgba(20, 101, 80, 0.16)',
              }}
            />
          )}
        </div>
      )}
    </div>
  );
}

function PdfThumbnailItem({
  doc,
  pageNumber,
  active,
  onSelect,
}: {
  doc: PDFDocumentProxy;
  pageNumber: number;
  active: boolean;
  onSelect: () => void;
}) {
  const canvasRef = useRef<HTMLCanvasElement>(null);

  useEffect(() => {
    let cancelled = false;
    let task: ReturnType<PDFPageProxy['render']> | null = null;
    void (async () => {
      try {
        const page = await doc.getPage(pageNumber);
        if (cancelled) return;
        const base = page.getViewport({ scale: 1 });
        const scale = 120 / base.width;
        const vp = page.getViewport({ scale });
        const canvas = canvasRef.current;
        if (!canvas) return;
        canvas.width = Math.max(1, Math.floor(vp.width));
        canvas.height = Math.max(1, Math.floor(vp.height));
        task = page.render({ canvas, viewport: vp });
        await task.promise;
      } catch {
        // ignore thumbnail cancel
      }
    })();
    return () => {
      cancelled = true;
      try {
        task?.cancel();
      } catch {
        // ignore
      }
    };
  }, [doc, pageNumber]);

  return (
    <button
      type="button"
      onClick={onSelect}
      className="flex flex-col items-center gap-1 rounded-xl p-1.5 transition-colors"
      style={{
        backgroundColor: active ? 'var(--anx-primary-container)' : 'transparent',
        border: `1.5px solid ${active ? 'var(--anx-primary)' : 'var(--anx-outline-variant)'}`,
      }}
    >
      <canvas ref={canvasRef} className="max-w-full rounded bg-white shadow-xs" />
      <span className="text-[11px] font-medium">第 {pageNumber} 页</span>
    </button>
  );
}

export function PdfReaderView({
  book,
  initialCfiParam,
  latestRemoteEvent,
}: PdfReaderViewProps) {
  const navigate = useNavigate();
  const queryClient = useQueryClient();
  const bookKey = book.bookKey;

  const viewportRef = useRef<HTMLDivElement>(null);
  const [viewportSize, setViewportSize] = useState({ width: 960, height: 720 });
  const [pdfDoc, setPdfDoc] = useState<PDFDocumentProxy | null>(null);
  const [numPages, setNumPages] = useState(0);
  const [currentPage, setCurrentPage] = useState(1);
  const [pageInput, setPageInput] = useState('1');
  const [loading, setLoading] = useState(true);
  const [loadError, setLoadError] = useState<string | null>(null);

  const [prefs, setPrefs] = useState<PdfPrefs>(loadPdfPrefs);
  const [sidePanel, setSidePanel] = useState<PdfSidePanel>('none');
  const [outline, setOutline] = useState<PdfOutlineNode[]>([]);

  // Annotation states
  const [regionMode, setRegionMode] = useState(false);
  const [textSelection, setTextSelection] = useState<PdfTextSelectionPopup | null>(null);
  const [draftRegion, setDraftRegion] = useState<DraftRegionBox | null>(null);
  const [draftRegionCaption, setDraftRegionCaption] = useState('');
  const [draftRegionNote, setDraftRegionNote] = useState('');
  const [draftRegionColor, setDraftRegionColor] = useState(HIGHLIGHT_COLORS[0].hex);
  const [highlightedCfi, setHighlightedCfi] = useState<string | null>(initialCfiParam);
  const [thoughtAnchor, setThoughtAnchor] = useState<{
    cfi: string;
    quote: string;
    chapter: string;
  } | null>(null);
  const [shareQuote, setShareQuote] = useState<string | null>(null);

  // Search states
  const [searchQuery, setSearchQuery] = useState('');
  const [searchHits, setSearchHits] = useState<PdfSearchHit[]>([]);
  const [searching, setSearching] = useState(false);
  const [searchScanned, setSearchScanned] = useState(0);
  const searchAbortRef = useRef(0);

  // Remote SSE banner & undo
  const [remoteBanner, setRemoteBanner] = useState<{
    sourceName: string;
    page: number;
    cfi: string;
    percentage: number;
  } | null>(null);
  const [undoPage, setUndoPage] = useState<number | null>(null);

  const notesQuery = useQuery({
    queryKey: ['bookNotes', bookKey],
    queryFn: () => api.listBookNotes(bookKey),
  });
  const notes = notesQuery.data?.notes ?? [];

  // Persist prefs
  const updatePrefs = useCallback((patch: Partial<PdfPrefs>) => {
    setPrefs((prev) => {
      const next = { ...prev, ...patch };
      savePdfPrefs(next);
      return next;
    });
  }, []);

  // Observe viewport size for Fit Width / Fit Page
  useEffect(() => {
    const el = viewportRef.current;
    if (!el) return;
    const update = () => setViewportSize({ width: el.clientWidth, height: el.clientHeight });
    update();
    const ro = new ResizeObserver(update);
    ro.observe(el);
    return () => ro.disconnect();
  }, [sidePanel]);

  // Load PDF document via HTTP Range streaming
  useEffect(() => {
    let cancelled = false;
    setLoading(true);
    setLoadError(null);

    const loadingTask = pdfjsLib.getDocument({
      url: bookFileUrl(book),
      withCredentials: true,
      disableAutoFetch: true,
      disableStream: true,
      disableRange: false,
      rangeChunkSize: 65536,
    });

    void loadingTask.promise
      .then(async (doc) => {
        if (cancelled) {
          void loadingTask.destroy();
          return;
        }
        setPdfDoc(doc);
        setNumPages(doc.numPages);
        const startPage =
          (initialCfiParam ? extractPdfPageNumber(initialCfiParam, doc.numPages) : null) ??
          extractPdfPageNumber(book.lastReadPosition || '', doc.numPages) ??
          (book.readingPercentage > 0
            ? Math.max(1, Math.min(doc.numPages, Math.round(book.readingPercentage * doc.numPages)))
            : 1);
        setCurrentPage(startPage);
        setPageInput(String(startPage));
        setLoading(false);

        try {
          const rawOutline = await doc.getOutline();
          if (!cancelled) {
            setOutline(await parseOutlineTree(doc, rawOutline));
          }
        } catch {
          // ignore PDF without outline
        }
      })
      .catch((err) => {
        if (!cancelled) {
          setLoadError(String(err));
          setLoading(false);
        }
      });

    return () => {
      cancelled = true;
      void loadingTask.destroy();
    };
  }, [book.bookKey, book.fileSha256]);

  // Progress & reading-time persistence
  const lastSavedPageRef = useRef<number>(0);
  const currentPageRef = useRef<number>(1);
  const numPagesRef = useRef<number>(0);
  currentPageRef.current = currentPage;
  numPagesRef.current = numPages;

  const pendingSecondsRef = useRef(0);
  const lastActivityRef = useRef(Date.now());

  const flushReadingTime = useCallback(
    (keepalive = false) => {
      const delta = pendingSecondsRef.current;
      if (!bookKey || delta <= 0) return;
      pendingSecondsRef.current = 0;
      const today = formatLocalDateIso();
      const idempotencyKey = `web-pdf-rt-${bookKey}-${Date.now()}-${Math.random().toString(36).slice(2, 8)}`;
      void api
        .addReadingTime(bookKey, { deltaSeconds: delta, date: today, idempotencyKey }, { keepalive })
        .catch(() => {
          pendingSecondsRef.current += delta;
        });
    },
    [bookKey],
  );

  const flushProgress = useCallback(
    (page: number, total: number, keepalive = false) => {
      if (!bookKey || total <= 0 || page < 1 || page === lastSavedPageRef.current) return;
      lastSavedPageRef.current = page;
      const cfi = encodePdfPageCfi(page);
      const pct = Math.max(0, Math.min(1, page / total));
      void api
        .updateProgress(
          bookKey,
          { lastReadPosition: cfi, readingPercentage: pct, chapterTitle: `第 ${page} 页` },
          { keepalive },
        )
        .catch(() => {
          lastSavedPageRef.current = 0;
        });
    },
    [bookKey],
  );

  // Debounced progress save on page change
  useEffect(() => {
    if (numPages <= 0 || loading) return;
    setPageInput(String(currentPage));
    const timer = window.setTimeout(() => {
      flushProgress(currentPage, numPages, false);
    }, 600);
    return () => window.clearTimeout(timer);
  }, [currentPage, numPages, loading, flushProgress]);

  // Active reading time ticker + pagehide/visibilitychange keepalive
  useEffect(() => {
    const bump = () => {
      lastActivityRef.current = Date.now();
    };
    window.addEventListener('pointerdown', bump);
    window.addEventListener('keydown', bump);
    window.addEventListener('wheel', bump);

    const tick = window.setInterval(() => {
      if (document.visibilityState !== 'visible') return;
      if (Date.now() - lastActivityRef.current > 180_000) return;
      pendingSecondsRef.current += 5;
      if (pendingSecondsRef.current >= 30) {
        flushReadingTime(false);
      }
    }, 5000);

    const onVisibility = () => {
      if (document.visibilityState === 'hidden') {
        flushProgress(currentPageRef.current, numPagesRef.current, true);
        flushReadingTime(true);
      }
    };
    const onPageHide = () => {
      flushProgress(currentPageRef.current, numPagesRef.current, true);
      flushReadingTime(true);
    };
    document.addEventListener('visibilitychange', onVisibility);
    window.addEventListener('pagehide', onPageHide);

    return () => {
      window.removeEventListener('pointerdown', bump);
      window.removeEventListener('keydown', bump);
      window.removeEventListener('wheel', bump);
      window.clearInterval(tick);
      document.removeEventListener('visibilitychange', onVisibility);
      window.removeEventListener('pagehide', onPageHide);
      flushProgress(currentPageRef.current, numPagesRef.current, true);
      flushReadingTime(true);
    };
  }, [flushProgress, flushReadingTime]);

  // Listen to SSE remote progress updates for this PDF
  useEffect(() => {
    if (!latestRemoteEvent || !bookKey || numPages <= 0) return;
    for (const ch of latestRemoteEvent.changes) {
      if (ch.type === 'book.progress' && ch.bookKey === bookKey && ch.lastReadPosition) {
        const remotePage = extractPdfPageNumber(ch.lastReadPosition, numPages);
        if (remotePage && remotePage !== currentPageRef.current) {
          setRemoteBanner({
            sourceName: latestRemoteEvent.sourceName || '其他设备',
            page: remotePage,
            cfi: ch.lastReadPosition,
            percentage: ch.readingPercentage ?? remotePage / numPages,
          });
        }
      }
      if (ch.type?.startsWith('note.') && ch.bookKey === bookKey) {
        void queryClient.invalidateQueries({ queryKey: ['bookNotes', bookKey] });
      }
    }
  }, [latestRemoteEvent, bookKey, numPages, queryClient]);

  const goToPage = useCallback(
    (target: number) => {
      if (numPages <= 0) return;
      const clamped = Math.max(1, Math.min(numPages, Math.floor(target)));
      setCurrentPage(clamped);
      setTextSelection(null);
      if (prefs.layout === 'scroll') {
        const el = viewportRef.current?.querySelector(`[data-pdf-page="${clamped}"]`);
        el?.scrollIntoView({ behavior: 'auto', block: 'start' });
      }
    },
    [numPages, prefs.layout],
  );

  const stepPage = useCallback(
    (delta: number) => {
      const step = prefs.layout === 'double' ? delta * 2 : delta;
      goToPage(currentPage + step);
    },
    [currentPage, goToPage, prefs.layout],
  );

  // Keyboard shortcuts
  useEffect(() => {
    const onKey = (e: KeyboardEvent) => {
      if (
        e.target instanceof HTMLInputElement ||
        e.target instanceof HTMLTextAreaElement
      ) {
        return;
      }
      if (e.key === 'ArrowRight' || e.key === 'PageDown') {
        e.preventDefault();
        stepPage(1);
      } else if (e.key === 'ArrowLeft' || e.key === 'PageUp') {
        e.preventDefault();
        stepPage(-1);
      } else if (e.key === '+' || e.key === '=') {
        e.preventDefault();
        updatePrefs({ fit: 'manual', zoom: Math.min(3, Number((prefs.zoom + 0.2).toFixed(2))) });
      } else if (e.key === '-') {
        e.preventDefault();
        updatePrefs({ fit: 'manual', zoom: Math.max(0.5, Number((prefs.zoom - 0.2).toFixed(2))) });
      } else if (e.key === 'Escape') {
        setRegionMode(false);
        setDraftRegion(null);
        setTextSelection(null);
      }
    };
    window.addEventListener('keydown', onKey);
    return () => window.removeEventListener('keydown', onKey);
  }, [stepPage, prefs.zoom, updatePrefs]);

  // Continuous scroll visible-page tracker
  useEffect(() => {
    if (prefs.layout !== 'scroll' || !viewportRef.current || numPages <= 0) return;
    const root = viewportRef.current;
    const observer = new IntersectionObserver(
      (entries) => {
        let bestPage = currentPageRef.current;
        let bestRatio = 0;
        for (const entry of entries) {
          if (entry.isIntersecting && entry.intersectionRatio > bestRatio) {
            const num = Number((entry.target as HTMLElement).dataset.pdfPage);
            if (Number.isFinite(num) && num >= 1) {
              bestRatio = entry.intersectionRatio;
              bestPage = num;
            }
          }
        }
        if (bestRatio > 0 && bestPage !== currentPageRef.current) {
          setCurrentPage(bestPage);
        }
      },
      { root, threshold: [0.25, 0.5, 0.75] },
    );
    root.querySelectorAll('[data-pdf-page]').forEach((el) => observer.observe(el));
    return () => observer.disconnect();
  }, [prefs.layout, numPages, pdfDoc]);

  // Determine which page(s) to render
  const visiblePages = useMemo(() => {
    if (numPages <= 0) return [];
    if (prefs.layout === 'scroll') {
      // Virtualized window around current page (±8 pages) plus all pages for small docs (<= 40)
      if (numPages <= 40) {
        return Array.from({ length: numPages }, (_, i) => i + 1);
      }
      const start = Math.max(1, currentPage - 6);
      const end = Math.min(numPages, currentPage + 8);
      return Array.from({ length: end - start + 1 }, (_, i) => start + i);
    }
    if (prefs.layout === 'double') {
      if (prefs.coverSingle && currentPage === 1) return [1];
      const left = prefs.coverSingle
        ? currentPage % 2 === 0
          ? currentPage
          : currentPage - 1
        : currentPage % 2 === 1
          ? currentPage
          : currentPage - 1;
      const safeLeft = Math.max(1, left);
      return safeLeft + 1 <= numPages ? [safeLeft, safeLeft + 1] : [safeLeft];
    }
    return [currentPage];
  }, [numPages, currentPage, prefs.layout, prefs.coverSingle]);

  // Group notes by page for overlays
  const notesByPage = useMemo(() => {
    const regions = new Map<number, Array<{ note: CloudNote; rect: PdfRegionAnchor }>>();
    const texts = new Map<number, CloudNote[]>();
    for (const n of notes) {
      if (n.type === 'bookmark') continue;
      const rect = decodePdfRegionAnchor(n.cfi);
      if (rect) {
        const list = regions.get(rect.pageNumber) ?? [];
        list.push({ note: n, rect });
        regions.set(rect.pageNumber, list);
        continue;
      }
      const sel = decodePdfSelectionAnchor(n.cfi);
      if (sel) {
        const list = texts.get(sel.startPage) ?? [];
        list.push(n);
        texts.set(sel.startPage, list);
      }
    }
    return { regions, texts };
  }, [notes]);

  const currentPageBookmark = useMemo(() => {
    const targetCfi = encodePdfPageCfi(currentPage);
    return notes.find(
      (n) =>
        n.type === 'bookmark' &&
        (n.cfi === targetCfi || decodePdfPageCfi(n.cfi) === currentPage),
    );
  }, [notes, currentPage]);

  const toggleBookmark = async () => {
    if (currentPageBookmark) {
      await api.deleteNote(currentPageBookmark.noteKey);
    } else {
      await api.createNote(bookKey, {
        type: 'bookmark',
        cfi: encodePdfPageCfi(currentPage),
        content: `第 ${currentPage} 页`,
        chapter: `第 ${currentPage} 页`,
        color: '66CCFF',
      });
    }
    void queryClient.invalidateQueries({ queryKey: ['bookNotes', bookKey] });
  };

  const handleCreateTextHighlight = async (color: string) => {
    if (!textSelection) return;
    await api.createNote(bookKey, {
      type: 'highlight',
      cfi: textSelection.cfi,
      content: textSelection.text,
      chapter: `第 ${textSelection.pageNumber} 页`,
      color,
    });
    setTextSelection(null);
    window.getSelection()?.removeAllRanges();
    void queryClient.invalidateQueries({ queryKey: ['bookNotes', bookKey] });
  };

  const handleSaveDraftRegion = async () => {
    if (!draftRegion) return;
    const cfi = encodePdfRegionAnchor(draftRegion);
    const caption = draftRegionCaption.trim() || `区域批注 · 第 ${draftRegion.pageNumber} 页`;
    await api.createNote(bookKey, {
      type: draftRegionNote.trim() ? 'thought' : 'highlight',
      cfi,
      content: caption,
      chapter: `第 ${draftRegion.pageNumber} 页`,
      color: draftRegionColor,
      readerNote: draftRegionNote.trim() || undefined,
    });
    setDraftRegion(null);
    setDraftRegionCaption('');
    setDraftRegionNote('');
    setHighlightedCfi(cfi);
    void queryClient.invalidateQueries({ queryKey: ['bookNotes', bookKey] });
  };

  // In-PDF text search
  const runSearch = async () => {
    const q = searchQuery.trim();
    if (!q || !pdfDoc) return;
    const runId = ++searchAbortRef.current;
    setSearching(true);
    setSearchHits([]);
    setSearchScanned(0);
    const lowerQ = q.toLowerCase();
    const hits: PdfSearchHit[] = [];

    for (let p = 1; p <= pdfDoc.numPages; p++) {
      if (searchAbortRef.current !== runId) return;
      try {
        const page = await pdfDoc.getPage(p);
        const content = await page.getTextContent();
        const fullText = content.items
          .map((item) => ('str' in item ? item.str : ''))
          .join(' ');
        const lower = fullText.toLowerCase();
        let idx = lower.indexOf(lowerQ);
        while (idx !== -1 && hits.length < 200) {
          const start = Math.max(0, idx - 28);
          const end = Math.min(fullText.length, idx + q.length + 40);
          hits.push({
            pageNumber: p,
            snippet: `${start > 0 ? '…' : ''}${fullText.slice(start, end)}${end < fullText.length ? '…' : ''}`,
            matchIndex: idx,
          });
          idx = lower.indexOf(lowerQ, idx + q.length);
        }
      } catch {
        // ignore page errors
      }
      setSearchScanned(p);
      if (p % 5 === 0 || p === pdfDoc.numPages) {
        setSearchHits([...hits]);
      }
    }
    if (searchAbortRef.current === runId) {
      setSearchHits(hits);
      setSearching(false);
    }
  };

  const renderOutlineItems = (items: PdfOutlineNode[], depth = 0) => (
    <div className="space-y-0.5">
      {items.map((item, i) => (
        <div key={`${depth}-${i}-${item.title}`}>
          <button
            type="button"
            disabled={item.pageNumber == null}
            onClick={() => item.pageNumber && goToPage(item.pageNumber)}
            className="flex w-full items-center justify-between rounded-lg px-2 py-1.5 text-left text-[13px] transition-colors hover:opacity-80 disabled:opacity-45"
            style={{
              paddingLeft: `${8 + depth * 14}px`,
              backgroundColor:
                item.pageNumber === currentPage
                  ? 'var(--anx-primary-container)'
                  : 'transparent',
            }}
          >
            <span className="truncate">{item.title}</span>
            {item.pageNumber != null && (
              <span className="ml-2 shrink-0 text-[11px] opacity-65">P.{item.pageNumber}</span>
            )}
          </button>
          {item.children.length > 0 && renderOutlineItems(item.children, depth + 1)}
        </div>
      ))}
    </div>
  );

  const pageWidthForLayout =
    prefs.layout === 'double'
      ? Math.max(320, Math.floor((viewportSize.width - 48) / 2))
      : viewportSize.width;

  return (
    <div
      className="flex h-screen flex-col overflow-hidden"
      style={{
        backgroundColor: 'var(--anx-surface)',
        color: 'var(--anx-on-surface)',
      }}
    >
      {/* Top Toolbar */}
      <header
        className="flex shrink-0 flex-wrap items-center justify-between gap-2 border-b px-3 py-2"
        style={{
          backgroundColor: 'var(--anx-surface-container)',
          borderColor: 'var(--anx-outline-variant)',
        }}
      >
        <div className="flex min-w-0 items-center gap-2">
          <button
            type="button"
            onClick={() => navigate('/')}
            className="flex h-9 w-9 items-center justify-center rounded-xl hover:opacity-80"
            title="返回书架"
          >
            <ArrowLeft size={19} />
          </button>
          <div className="min-w-0">
            <div className="truncate font-semibold text-[15px]">{book.title}</div>
            <div
              className="text-[11.5px]"
              style={{ color: 'var(--anx-on-surface-variant)' }}
            >
              PDF · 第 {currentPage} / {numPages || '…'} 页
              {numPages > 0 ? ` (${Math.round((currentPage / numPages) * 100)}%)` : ''}
            </div>
          </div>
        </div>

        {/* Center Zoom & Layout Controls */}
        <div className="flex flex-wrap items-center gap-1">
          <button
            type="button"
            onClick={() =>
              updatePrefs({
                fit: 'manual',
                zoom: Math.max(0.5, Number((prefs.zoom - 0.15).toFixed(2))),
              })
            }
            className="flex h-8 w-8 items-center justify-center rounded-lg hover:opacity-80"
            title="缩小"
          >
            <ZoomOut size={16} />
          </button>
          <button
            type="button"
            onClick={() =>
              updatePrefs({
                fit: prefs.fit === 'fit-width' ? 'fit-page' : 'fit-width',
              })
            }
            className="rounded-lg border px-2 py-1 text-[12px] font-medium"
            style={{ borderColor: 'var(--anx-outline-variant)' }}
            title="切换适宽/适页"
          >
            {prefs.fit === 'fit-width'
              ? '适宽'
              : prefs.fit === 'fit-page'
                ? '适页'
                : `${Math.round(prefs.zoom * 100)}%`}
          </button>
          <button
            type="button"
            onClick={() =>
              updatePrefs({
                fit: 'manual',
                zoom: Math.min(3, Number((prefs.zoom + 0.15).toFixed(2))),
              })
            }
            className="flex h-8 w-8 items-center justify-center rounded-lg hover:opacity-80"
            title="放大"
          >
            <ZoomIn size={16} />
          </button>

          <div
            className="mx-1 h-5 w-px"
            style={{ backgroundColor: 'var(--anx-outline-variant)' }}
          />

          <button
            type="button"
            onClick={() =>
              updatePrefs({
                layout:
                  prefs.layout === 'single'
                    ? 'double'
                    : prefs.layout === 'double'
                      ? 'scroll'
                      : 'single',
              })
            }
            className="flex h-8 items-center gap-1 rounded-lg border px-2 text-[12px] font-medium"
            style={{ borderColor: 'var(--anx-outline-variant)' }}
            title="切换单页/双页/连续滚动"
          >
            {prefs.layout === 'double' ? (
              <Columns2 size={14} />
            ) : prefs.layout === 'scroll' ? (
              <BookOpen size={14} />
            ) : (
              <Square size={14} />
            )}
            {prefs.layout === 'single'
              ? '单页'
              : prefs.layout === 'double'
                ? '双页'
                : '滚动'}
          </button>

          <button
            type="button"
            onClick={() => updatePrefs({ rotation: (prefs.rotation + 90) % 360 })}
            className="flex h-8 w-8 items-center justify-center rounded-lg hover:opacity-80"
            title="顺时针旋转 90°"
          >
            <RotateCw size={16} />
          </button>

          <button
            type="button"
            onClick={() =>
              updatePrefs({
                tone:
                  prefs.tone === 'normal'
                    ? 'sepia'
                    : prefs.tone === 'sepia'
                      ? 'dark'
                      : 'normal',
              })
            }
            className="flex h-8 items-center gap-1 rounded-lg border px-2 text-[12px]"
            style={{ borderColor: 'var(--anx-outline-variant)' }}
            title="切换护眼/深色滤镜"
          >
            <SunMoon size={14} />
            {prefs.tone === 'normal' ? '原色' : prefs.tone === 'sepia' ? '护眼' : '深色'}
          </button>

          <button
            type="button"
            data-testid="pdf-region-mode-btn"
            onClick={() => {
              setRegionMode((v) => !v);
              setTextSelection(null);
            }}
            className="flex h-8 items-center gap-1 rounded-lg border px-2.5 text-[12px] font-medium"
            style={{
              backgroundColor: regionMode
                ? 'var(--anx-primary)'
                : 'transparent',
              color: regionMode ? 'var(--anx-on-primary)' : 'var(--anx-on-surface)',
              borderColor: regionMode
                ? 'var(--anx-primary)'
                : 'var(--anx-outline-variant)',
            }}
            title="框选区域批注（适配扫描版 PDF，与设备端坐标互认）"
          >
            <Scan size={14} />
            框选批注
          </button>
        </div>

        {/* Right Panel Toggles */}
        <div className="flex items-center gap-1">
          <button
            type="button"
            onClick={toggleBookmark}
            className="flex h-9 w-9 items-center justify-center rounded-xl hover:opacity-80"
            style={{
              color: currentPageBookmark ? 'var(--anx-primary)' : 'inherit',
            }}
            title={currentPageBookmark ? '取消本页书签' : '添加本页书签'}
          >
            {currentPageBookmark ? <BookmarkCheck size={18} /> : <Bookmark size={18} />}
          </button>
          {(
            [
              ['ai', Sparkles, 'AI 伴读'],
              ['toc', List, '目录'],
              ['thumbs', Grid, '缩略图'],
              ['search', Search, '搜索'],
              ['notes', Highlighter, '笔记与批注'],
            ] as const
          ).map(([id, Icon, label]) => (
            <button
              key={id}
              type="button"
              onClick={() => setSidePanel((p) => (p === id ? 'none' : id))}
              className="flex h-9 w-9 items-center justify-center rounded-xl transition-colors"
              style={{
                backgroundColor:
                  sidePanel === id ? 'var(--anx-primary-container)' : 'transparent',
                color:
                  sidePanel === id
                    ? 'var(--anx-on-primary-container)'
                    : 'var(--anx-on-surface)',
              }}
              title={label}
            >
              <Icon size={18} />
            </button>
          ))}
        </div>
      </header>

      {/* Remote SSE Progress Banner / Undo Bar */}
      {remoteBanner && (
        <div
          className="flex items-center justify-between gap-3 px-4 py-2 text-[13px]"
          style={{
            backgroundColor: 'var(--anx-primary-container)',
            color: 'var(--anx-on-primary-container)',
          }}
        >
          <span>
            收到来自 <strong>{remoteBanner.sourceName}</strong> 的最新阅读进度：第{' '}
            <strong>{remoteBanner.page}</strong> 页（
            {Math.round(remoteBanner.percentage * 100)}%）
          </span>
          <div className="flex items-center gap-2">
            <button
              type="button"
              onClick={() => {
                setUndoPage(currentPage);
                goToPage(remoteBanner.page);
                setRemoteBanner(null);
              }}
              className="rounded-lg px-3 py-1 font-medium"
              style={{
                backgroundColor: 'var(--anx-primary)',
                color: 'var(--anx-on-primary)',
              }}
            >
              立即跳转
            </button>
            <button
              type="button"
              onClick={() => setRemoteBanner(null)}
              className="opacity-70 hover:opacity-100"
            >
              <X size={16} />
            </button>
          </div>
        </div>
      )}

      {undoPage != null && (
        <div
          className="flex items-center justify-between px-4 py-1.5 text-[12.5px]"
          style={{
            backgroundColor: 'var(--anx-surface-container-high)',
            borderBottom: '1px solid var(--anx-outline-variant)',
          }}
        >
          <span>已同步跳转到远程进度</span>
          <div className="flex items-center gap-2">
            <button
              type="button"
              onClick={() => {
                goToPage(undoPage);
                setUndoPage(null);
              }}
              className="flex items-center gap-1 font-medium"
              style={{ color: 'var(--anx-primary)' }}
            >
              <Undo2 size={14} />
              撤销回到第 {undoPage} 页
            </button>
            <button type="button" onClick={() => setUndoPage(null)}>
              <X size={14} />
            </button>
          </div>
        </div>
      )}

      {/* Main Reader Body + Optional Side Drawer */}
      <div className="relative flex min-h-0 flex-1 overflow-hidden">
        <div
          ref={viewportRef}
          className="relative flex-1 overflow-auto px-4 py-5"
          style={{ backgroundColor: 'var(--anx-surface)' }}
        >
          {loading ? (
            <div className="flex h-full items-center justify-center text-[14px] opacity-70">
              正在流式加载 PDF（HTTP Range）…
            </div>
          ) : loadError ? (
            <div className="flex h-full flex-col items-center justify-center gap-3 text-center">
              <div className="font-semibold text-red-600">PDF 加载失败</div>
              <div className="max-w-md text-[13px] opacity-75">{loadError}</div>
            </div>
          ) : pdfDoc ? (
            <div
              className={
                prefs.layout === 'double'
                  ? 'mx-auto flex flex-wrap items-start justify-center gap-4'
                  : 'mx-auto flex flex-col items-center gap-5'
              }
            >
              {regionMode && (
                <div
                  className="sticky top-0 z-30 rounded-full px-3.5 py-1 text-[12px] font-medium shadow-sm"
                  style={{
                    backgroundColor: 'var(--anx-primary)',
                    color: 'var(--anx-on-primary)',
                  }}
                >
                  框选模式已开启：在页面任意区域拖拽画框，按 Esc 退出
                </div>
              )}
              {visiblePages.map((pNum) => (
                <PdfPageCanvas
                  key={`${pNum}-${prefs.rotation}`}
                  doc={pdfDoc}
                  pageNumber={pNum}
                  containerWidth={pageWidthForLayout}
                  containerHeight={viewportSize.height - 20}
                  fit={prefs.fit}
                  zoom={prefs.zoom}
                  rotation={prefs.rotation}
                  tone={prefs.tone}
                  regionMode={regionMode}
                  pageRegionNotes={notesByPage.regions.get(pNum) ?? []}
                  pageTextNotes={notesByPage.texts.get(pNum) ?? []}
                  highlightedCfi={highlightedCfi}
                  searchHighlightQuery={sidePanel === 'search' ? searchQuery : ''}
                  onTextSelected={setTextSelection}
                  onRegionDrawn={(box) => {
                    setDraftRegion(box);
                    setDraftRegionCaption(`区域批注 · 第 ${box.pageNumber} 页`);
                    setDraftRegionNote('');
                  }}
                  onRegionClick={(note) => {
                    setHighlightedCfi(note.cfi);
                    setThoughtAnchor({
                      cfi: note.cfi,
                      quote: note.content,
                      chapter: note.chapter || `第 ${pNum} 页`,
                    });
                    setSidePanel('thought');
                  }}
                />
              ))}
            </div>
          ) : null}

          {/* Floating Text Selection Popup */}
          {textSelection && (
            <div
              className="anx-panel fixed z-40 flex items-center gap-1.5 px-2.5 py-1.5 shadow-xl"
              style={{
                left: Math.max(16, Math.min(window.innerWidth - 320, textSelection.x - 140)),
                top: Math.max(60, textSelection.y - 44),
              }}
            >
              {HIGHLIGHT_COLORS.map((c) => (
                <button
                  key={c.hex}
                  type="button"
                  onClick={() => void handleCreateTextHighlight(c.hex)}
                  className="h-5 w-5 rounded-full border border-black/15 transition-transform hover:scale-110"
                  style={{ backgroundColor: `#${c.hex}` }}
                  title={`高亮：${c.label}`}
                />
              ))}
              <button
                type="button"
                onClick={() => {
                  setThoughtAnchor({
                    cfi: textSelection.cfi,
                    quote: textSelection.text,
                    chapter: `第 ${textSelection.pageNumber} 页`,
                  });
                  setSidePanel('thought');
                  setTextSelection(null);
                }}
                className="flex h-7 items-center gap-1 rounded-lg px-2 text-[12px] hover:opacity-80"
                title="写想法"
              >
                <MessageSquare size={14} />
                想法
              </button>
              <button
                type="button"
                onClick={() => {
                  void navigator.clipboard?.writeText(textSelection.text);
                  setTextSelection(null);
                }}
                className="flex h-7 w-7 items-center justify-center rounded-lg hover:opacity-80"
                title="复制"
              >
                <Copy size={14} />
              </button>
              <button
                type="button"
                onClick={() => {
                  setShareQuote(textSelection.text);
                  setTextSelection(null);
                }}
                className="flex h-7 w-7 items-center justify-center rounded-lg hover:opacity-80"
                title="摘录分享卡"
              >
                <Share2 size={14} />
              </button>
              <button
                type="button"
                onClick={() => setTextSelection(null)}
                className="flex h-7 w-7 items-center justify-center rounded-lg opacity-60 hover:opacity-100"
              >
                <X size={14} />
              </button>
            </div>
          )}
        </div>

        {/* Right Side Panel */}
        {sidePanel !== 'none' && (
          <aside
            className="flex w-80 shrink-0 flex-col border-l sm:w-96"
            style={{
              backgroundColor: 'var(--anx-surface-container)',
              borderColor: 'var(--anx-outline-variant)',
            }}
          >
            {sidePanel === 'ai' ? (
              <InBookAiPanel
                bookKey={bookKey}
                bookTitle={book.title}
                chapterTitle={`第 ${currentPage} 页`}
                currentCfi={encodePdfPageCfi(currentPage)}
                getChapterText={async () => {
                  if (!pdfDoc) return '';
                  try {
                    const p = await pdfDoc.getPage(currentPage);
                    const tc = await p.getTextContent();
                    return tc.items
                      .map((it) => ('str' in it ? String(it.str) : ''))
                      .join(' ')
                      .trim();
                  } catch {
                    return '';
                  }
                }}
                onJumpToLocator={(locator) => {
                  const target = extractPdfPageNumber(locator, numPages || undefined);
                  if (target) goToPage(target);
                }}
                onSaveAsThought={async (p) => {
                  await api.createNote(bookKey, {
                    type: 'thought',
                    cfi: p.cfi || encodePdfPageCfi(currentPage),
                    content: p.content,
                    chapter: `第 ${currentPage} 页`,
                    color: '66CCFF',
                    readerNote: p.readerNote,
                  });
                  void queryClient.invalidateQueries({ queryKey: ['bookNotes', bookKey] });
                }}
                onClose={() => setSidePanel('none')}
              />
            ) : sidePanel === 'thought' && thoughtAnchor ? (
              <ThoughtThreadPanel
                bookKey={bookKey}
                anchorCfi={thoughtAnchor.cfi}
                anchorQuote={thoughtAnchor.quote}
                chapterTitle={thoughtAnchor.chapter}
                notes={notes}
                onClose={() => setSidePanel('none')}
                onJumpToCfi={(cfi) => {
                  const targetPage = extractPdfPageNumber(cfi, numPages || undefined);
                  if (targetPage) goToPage(targetPage);
                }}
                onCreateThought={async (p) => {
                  await api.createNote(bookKey, {
                    type: 'thought',
                    cfi: p.cfi,
                    content: p.content,
                    chapter: p.chapter,
                    color: '66CCFF',
                    readerNote: p.readerNote,
                    replyTo: p.replyTo,
                  });
                  void queryClient.invalidateQueries({ queryKey: ['bookNotes', bookKey] });
                }}
                onUpdateThought={async (noteKey, readerNote) => {
                  await api.updateNote(noteKey, { bookKey, readerNote });
                  void queryClient.invalidateQueries({ queryKey: ['bookNotes', bookKey] });
                }}
                onDeleteThought={async (noteKey) => {
                  await api.deleteNote(noteKey);
                  void queryClient.invalidateQueries({ queryKey: ['bookNotes', bookKey] });
                }}
                onResolveConflict={async (noteKey, text) => {
                  await api.resolveNoteConflict(
                    noteKey,
                    text === null ? { delete: true } : { readerNote: text },
                  );
                  void queryClient.invalidateQueries({ queryKey: ['bookNotes', bookKey] });
                  void queryClient.invalidateQueries({ queryKey: ['books'] });
                }}
              />
            ) : (
              <>
                <div
                  className="flex items-center justify-between border-b px-4 py-3"
                  style={{ borderColor: 'var(--anx-outline-variant)' }}
                >
                  <span className="font-semibold text-[15px]">
                    {sidePanel === 'toc'
                      ? 'PDF 目录'
                      : sidePanel === 'thumbs'
                        ? '页面缩略图'
                        : sidePanel === 'search'
                          ? 'PDF 全文搜索'
                          : '笔记与区域批注'}
                  </span>
                  <button
                    type="button"
                    onClick={() => setSidePanel('none')}
                    className="rounded-lg p-1 opacity-70 hover:opacity-100"
                  >
                    <X size={17} />
                  </button>
                </div>

                <div className="flex-1 overflow-y-auto p-3">
                  {sidePanel === 'toc' &&
                    (outline.length === 0 ? (
                      <div className="py-10 text-center text-[13px] opacity-65">
                        此 PDF 未包含内置目录，可切换至「缩略图」浏览页面。
                      </div>
                    ) : (
                      renderOutlineItems(outline)
                    ))}

                  {sidePanel === 'thumbs' && pdfDoc && (
                    <div className="grid grid-cols-2 gap-2.5">
                      {Array.from(
                        { length: Math.min(numPages, 120) },
                        (_, i) => i + 1,
                      ).map((pNum) => (
                        <PdfThumbnailItem
                          key={pNum}
                          doc={pdfDoc}
                          pageNumber={pNum}
                          active={pNum === currentPage}
                          onSelect={() => goToPage(pNum)}
                        />
                      ))}
                    </div>
                  )}

                  {sidePanel === 'search' && (
                    <div className="space-y-3">
                      <form
                        onSubmit={(e) => {
                          e.preventDefault();
                          void runSearch();
                        }}
                        className="flex gap-2"
                      >
                        <input
                          value={searchQuery}
                          onChange={(e) => setSearchQuery(e.target.value)}
                          placeholder="输入页内关键词…"
                          className="min-w-0 flex-1 rounded-xl border px-3 py-1.5 text-[13.5px] outline-none"
                          style={{
                            backgroundColor: 'var(--anx-surface)',
                            borderColor: 'var(--anx-outline-variant)',
                          }}
                        />
                        <button
                          type="submit"
                          className="rounded-xl px-3 py-1.5 text-[13px] font-medium"
                          style={{
                            backgroundColor: 'var(--anx-primary)',
                            color: 'var(--anx-on-primary)',
                          }}
                        >
                          搜索
                        </button>
                      </form>
                      {searching && (
                        <div className="text-[12px] opacity-70">
                          正在扫描第 {searchScanned} / {numPages} 页…
                        </div>
                      )}
                      {!searching && searchHits.length === 0 && searchQuery.trim() && (
                        <div className="py-6 text-center text-[13px] opacity-65">
                          未找到匹配文本（扫描版 PDF 可使用「框选批注」）
                        </div>
                      )}
                      <div className="space-y-2">
                        {searchHits.map((hit, idx) => (
                          <button
                            key={`${hit.pageNumber}-${hit.matchIndex}-${idx}`}
                            type="button"
                            onClick={() => goToPage(hit.pageNumber)}
                            className="block w-full rounded-xl border p-2.5 text-left text-[13px] hover:opacity-85"
                            style={{
                              backgroundColor: 'var(--anx-surface)',
                              borderColor: 'var(--anx-outline-variant)',
                            }}
                          >
                            <div
                              className="mb-1 text-[11.5px] font-semibold"
                              style={{ color: 'var(--anx-primary)' }}
                            >
                              第 {hit.pageNumber} 页
                            </div>
                            <div className="leading-relaxed opacity-90">{hit.snippet}</div>
                          </button>
                        ))}
                      </div>
                    </div>
                  )}

                  {sidePanel === 'notes' && (
                    <div className="space-y-2.5">
                      {notes.length === 0 ? (
                        <div className="py-10 text-center text-[13px] opacity-65">
                          暂无笔记。划选文本或开启「框选批注」即可添加高亮与想法。
                        </div>
                      ) : (
                        notes.map((n) => {
                          const pNum = extractPdfPageNumber(n.cfi, numPages);
                          const isRegion = Boolean(decodePdfRegionAnchor(n.cfi));
                          return (
                            <div
                              key={n.noteKey}
                              className="rounded-xl border p-3"
                              style={{
                                backgroundColor: 'var(--anx-surface)',
                                borderColor: 'var(--anx-outline-variant)',
                              }}
                            >
                              <div className="mb-1 flex items-center justify-between text-[11.5px]">
                                <button
                                  type="button"
                                  onClick={() => {
                                    if (pNum) goToPage(pNum);
                                    setHighlightedCfi(n.cfi);
                                  }}
                                  className="font-semibold hover:underline"
                                  style={{ color: 'var(--anx-primary)' }}
                                >
                                  {n.type === 'bookmark'
                                    ? '书签'
                                    : isRegion
                                      ? '区域批注'
                                      : '文本高亮'}{' '}
                                  {pNum ? `· 第 ${pNum} 页` : ''}
                                </button>
                                <div className="flex items-center gap-1">
                                  {n.type !== 'bookmark' && (
                                    <button
                                      type="button"
                                      onClick={() => {
                                        setThoughtAnchor({
                                          cfi: n.cfi,
                                          quote: n.content,
                                          chapter: n.chapter || (pNum ? `第 ${pNum} 页` : ''),
                                        });
                                        setSidePanel('thought');
                                      }}
                                      className="rounded p-1 opacity-70 hover:opacity-100"
                                      title="查看/编辑想法"
                                    >
                                      <MessageSquare size={13} />
                                    </button>
                                  )}
                                  <button
                                    type="button"
                                    onClick={async () => {
                                      await api.deleteNote(n.noteKey);
                                      void queryClient.invalidateQueries({
                                        queryKey: ['bookNotes', bookKey],
                                      });
                                    }}
                                    className="rounded p-1 opacity-60 hover:text-red-600 hover:opacity-100"
                                    title="删除"
                                  >
                                    <Trash2 size={13} />
                                  </button>
                                </div>
                              </div>
                              <div
                                className="border-l-3 pl-2.5 text-[13px] leading-relaxed"
                                style={{
                                  borderLeftColor: `#${n.color.replace(/^#/, '') || '66CCFF'}`,
                                }}
                              >
                                {n.content}
                              </div>
                              {n.readerNote && (
                                <div className="mt-1.5 whitespace-pre-wrap text-[13px] font-medium">
                                  {n.readerNote}
                                </div>
                              )}
                            </div>
                          );
                        })
                      )}
                    </div>
                  )}
                </div>
              </>
            )}
          </aside>
        )}
      </div>

      {/* Bottom Page Navigation Bar */}
      <footer
        className="flex shrink-0 items-center gap-3 border-t px-4 py-2"
        style={{
          backgroundColor: 'var(--anx-surface-container)',
          borderColor: 'var(--anx-outline-variant)',
        }}
      >
        <button
          type="button"
          disabled={currentPage <= 1}
          onClick={() => stepPage(-1)}
          className="flex h-8 w-8 items-center justify-center rounded-lg hover:opacity-80 disabled:opacity-35"
          title="上一页"
        >
          <ChevronLeft size={18} />
        </button>

        <input
          type="range"
          min={1}
          max={Math.max(1, numPages)}
          value={currentPage}
          onChange={(e) => goToPage(Number(e.target.value))}
          className="flex-1 accent-[var(--anx-primary)]"
          aria-label="PDF 页码进度条"
        />

        <form
          onSubmit={(e) => {
            e.preventDefault();
            const parsed = Number.parseInt(pageInput, 10);
            if (Number.isFinite(parsed)) goToPage(parsed);
          }}
          className="flex items-center gap-1 text-[13px]"
        >
          <input
            value={pageInput}
            onChange={(e) => setPageInput(e.target.value)}
            className="w-12 rounded-lg border px-1.5 py-0.5 text-center text-[13px] outline-none"
            style={{
              backgroundColor: 'var(--anx-surface)',
              borderColor: 'var(--anx-outline-variant)',
            }}
            aria-label="跳转页码"
          />
          <span className="opacity-70">/ {numPages || '…'}</span>
        </form>

        <button
          type="button"
          disabled={numPages <= 0 || currentPage >= numPages}
          onClick={() => stepPage(1)}
          className="flex h-8 w-8 items-center justify-center rounded-lg hover:opacity-80 disabled:opacity-35"
          title="下一页"
        >
          <ChevronRight size={18} />
        </button>
      </footer>

      {/* Draft Region Annotation Save Modal */}
      {draftRegion && (
        <div
          className="fixed inset-0 z-50 flex items-center justify-center bg-black/45 p-4"
          onClick={() => setDraftRegion(null)}
        >
          <div
            className="anx-panel w-full max-w-md space-y-3 p-5 shadow-2xl"
            onClick={(e) => e.stopPropagation()}
          >
            <div className="flex items-center justify-between">
              <div className="font-semibold text-[16px]">
                保存 PDF 区域批注（第 {draftRegion.pageNumber} 页）
              </div>
              <button type="button" onClick={() => setDraftRegion(null)}>
                <X size={18} />
              </button>
            </div>
            <div className="flex items-center gap-2">
              <span className="text-[12.5px] opacity-75">标注颜色：</span>
              {HIGHLIGHT_COLORS.map((c) => (
                <button
                  key={c.hex}
                  type="button"
                  onClick={() => setDraftRegionColor(c.hex)}
                  className="h-6 w-6 rounded-full border-2"
                  style={{
                    backgroundColor: `#${c.hex}`,
                    borderColor:
                      draftRegionColor === c.hex ? 'var(--anx-on-surface)' : 'transparent',
                  }}
                />
              ))}
            </div>
            <input
              value={draftRegionCaption}
              onChange={(e) => setDraftRegionCaption(e.target.value)}
              placeholder="区域标题/摘录摘要"
              className="w-full rounded-xl border px-3 py-2 text-[13.5px] outline-none"
              style={{
                backgroundColor: 'var(--anx-surface)',
                borderColor: 'var(--anx-outline-variant)',
              }}
            />
            <textarea
              value={draftRegionNote}
              onChange={(e) => setDraftRegionNote(e.target.value)}
              rows={3}
              placeholder="写下你的想法（可选，支持与 Android/Windows 同步）…"
              className="w-full rounded-xl border px-3 py-2 text-[13.5px] outline-none"
              style={{
                backgroundColor: 'var(--anx-surface)',
                borderColor: 'var(--anx-outline-variant)',
              }}
            />
            <div className="flex justify-end gap-2">
              <button
                type="button"
                onClick={() => setDraftRegion(null)}
                className="rounded-xl border px-3.5 py-1.5 text-[13px]"
                style={{ borderColor: 'var(--anx-outline-variant)' }}
              >
                取消
              </button>
              <button
                type="button"
                data-testid="pdf-region-save-btn"
                onClick={() => void handleSaveDraftRegion()}
                className="rounded-xl px-4 py-1.5 text-[13px] font-medium"
                style={{
                  backgroundColor: 'var(--anx-primary)',
                  color: 'var(--anx-on-primary)',
                }}
              >
                保存区域批注
              </button>
            </div>
          </div>
        </div>
      )}

      {shareQuote && (
        <ExcerptShareModal
          quote={shareQuote}
          bookTitle={book.title}
          author={book.author}
          chapter={`第 ${currentPage} 页`}
          onClose={() => setShareQuote(null)}
        />
      )}
    </div>
  );
}
