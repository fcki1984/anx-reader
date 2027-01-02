import type { DraftQuote } from '../api/chatDraftParts';
import { useReaderTurns } from '../reader/useReaderTurns';
import { nativeExternalLink } from '../nativeHost';
import { notify } from '../components/Notifications';
import { useThoughtActions } from './useThoughtActions';
import { outbox } from '../api/client';
import { useReadingAlert } from '../components/ReadingSyncStatus';
import { PreferenceConflicts } from '../components/PreferenceConflicts';
import { highlightedExcerpt } from '../components/SearchSource';
import { PdfOriginalPages } from './PdfOriginalPages';
import { SemanticBookSearch } from '../components/SemanticBookSearch';
import { BookmarkDeleteButton, BookNotesPanel, useBookNotesView } from './BookNotesPanel';
import { useReaderExit } from './readerReturn';
import { useReaderOverlay, useSpeechBar } from './useReaderOverlay';
import { FilteredChapters, SearchPreview } from './BookNavigation';
import { ReferenceDialog } from './ReferenceDialog';
import { notePassage, stagePassage, type NoteReference } from './noteReference';
import { bookmarkLabel, recoverPdfBookmark } from './bookmarkProgress';
import { EpubSourcePreview } from './EpubSourcePreview';
import { ReferencePane, useReferencePicker } from './ReferencePane';
import { usePaneSelection } from './usePaneSelection';
import { useReaderBack } from './useReaderBack';
import { useNativeReader } from './nativeReader';
import { useReaderBookMenu } from './ReaderBookMenu';
import { pdfChapterRange, readPdfChapter, readPdfOutline, resolveOutlineDestPage, type PdfOutline } from './pdfChapterText';
import { usePendingThoughts } from '../reader/usePendingThoughts';
import { useResolvedProgress } from './useResolvedProgress';
import { useReadingClock } from '../reader/useReadingClock';
import { cloudState } from '../api/cloudState';
import { useEditionDisplay } from './useEditionDisplay';
import { clearPdfSelection, hasPdfSelection, pdfShortcutBlocked, pdfStep, usePdfArrows, usePdfWheel } from './pdfPageTap';
import { PageArrows, useReaderChrome } from './readerChrome';
import { manualPdfZoom, PdfToolbar, PdfZoomControls, type PdfFitMode } from './PdfToolbar';
import { usePdfPaper } from './PdfPaper';
import React, { useCallback, useEffect, useMemo, useRef, useState } from 'react';
import { useQuery, useQueryClient } from '@tanstack/react-query';
import { ChevronLeft, ChevronRight, RotateCw, X } from 'lucide-react';
import * as pdfjsLib from 'pdfjs-dist/legacy/build/pdf.mjs';
import { glyphs, PdfOcrSelection } from './PdfOcrSelection';
import { PdfTtsControl } from './PdfTtsControl';
import { PdfRegionThumbnail } from './PdfRegionThumbnail';
import { endpoint, selectPdfWord, selectedPdfText, pdfText, locateQuote, rotateBox, type PdfSpeechRange } from './pdfText';
import { PdfOcr, usePdfCorrections, type OcrPage } from './PdfOcr';
import { scanPdf, pdfPassage, resolvePdfPassage, pdfSearchLines, emptySearch, pdfMatches, locatePdfHit, pdfSearchTarget, type PdfSearchTarget, pdfPageLayers, readPdfPage, wholeOcr } from './pdfSearch';
import { formatPages, useOcrBatch } from './pdfOcrBatch';
import { useSharedPreferences } from '../theme/sharedPreferences';
import { useBookPreferences } from './useBookPreferences';
import type { PDFDocumentProxy, PDFPageProxy } from 'pdfjs-dist';
import pdfWorkerUrl from 'pdfjs-dist/legacy/build/pdf.worker.min.mjs?url';
import { useLocation, useNavigate, useSearchParams } from 'react-router-dom';
import { nativePdfRange, pdfParagraphs, registerPdfTextLayer, type NativePdfPage } from './pdfSelectionRange';
import { PdfSelectionMenu, type PdfTextSelectionPopup } from './PdfSelectionMenu';
import { pageMargins, orderColumns, reflowPage, type ColumnOrder } from './pdfText';
import { useAnxTheme } from '../theme/ThemeContext';
import { api } from '../api/client';
import { openPdfFile } from './pdfBlocks';
import { readPdfText, waitForPdf } from './pdfData';
export { openPdfFile } from './pdfBlocks';
import type { CloudBook, CloudNote } from '../api/types';
import { ExcerptShareModal } from '../components/ExcerptShareModal';
import { useReaderChatLayout } from '../components/ChatDisplay';
import { InBookAiPanel } from './InBookAiPanel';
import { capturePdfPage } from './pageCapture';
import {
  decodePdfPageCfi,
  decodePdfRegionAnchor,
  decodePdfSelectionAnchor,
  encodePdfPageCfi,
  encodePdfRegionAnchor,
  encodePdfSelectionAnchor,
  extractPdfPageNumber,
  pdfSourcePage,
  type PdfRegionAnchor,
} from './locators';
import { useReadingMarks, markColors } from './useReadingMarks';
import { AnnotationDrafts, draftVersion, useAnnotationDraft, type ThoughtAnchor } from './AnnotationDrafts';
import { ThoughtThreadPanel } from './ThoughtThreadPanel';

pdfjsLib.GlobalWorkerOptions.workerSrc = pdfWorkerUrl;

const matchBatch = 40;

type PdfSidePanel = 'none' | 'toc' | 'notes' | 'search' | 'thought' | 'ai' | 'ocr' | 'display';
type PdfLayoutMode = 'single' | 'double' | 'scroll';
type PdfToneFilter = 'normal' | 'sepia' | 'dark' | 'theme';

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
}

interface PdfPrefs {
  layout: PdfLayoutMode;
  fit: PdfFitMode;
  zoom: number;
  rotation: number;
  tone: PdfToneFilter;
  coverSingle: boolean;
  rtl: boolean;
  lock: boolean;
  crop: 'off' | 'auto' | 'manual';
  left: number;
  right: number;
  textSize: number;
  columnOrder: ColumnOrder;
  oddEven: boolean;
}

function pdfDefaults(): PdfPrefs {
  return {
    layout: 'single',
    fit: 'fit-width',
    zoom: 1.25,
    rotation: 0,
    tone: 'normal',
    coverSingle: true,
    rtl: false,
    lock: false,
    crop: 'off',
    left: 0.08,
    right: 0.08,
    textSize: 18,
    columnOrder: 'auto',
    oddEven: true,
  };
}

function nativeConfig(raw: unknown) {
  try {
    return typeof raw === 'string' ? (JSON.parse(raw) ?? {}) : raw ?? {};
  } catch {
    return {};
  }
}

function prefsFromCloud(raw: unknown, base: PdfPrefs): PdfPrefs {
  const values = nativeConfig(raw);
  if (!Object.keys(values).length) return base;
  return {
    ...base,
    layout:
      values.viewMode === 'facingPages'
        ? 'double'
        : values.viewMode === 'verticalScroll'
          ? 'scroll'
          : 'single',
    rotation: (values.rotationQuarterTurns ?? 0) * 90,
    columnOrder: values.columnOrder ?? 'auto',
    oddEven: values.useOddEvenCrop !== false,
    crop: values.marginCropMode ?? 'off',
    left: values.manualCropPercent ?? 0.08,
    right: values.rightCropPercent ?? values.manualCropPercent ?? 0.08,
    textSize: values.reflowFontSize ?? 18,
    tone:
      values.colorMode === 'followTheme'
        ? 'theme'
        : values.colorMode === 'darkInvert'
          ? 'dark'
          : values.colorMode === 'sepia'
            ? 'sepia'
            : 'normal',
    rtl: values.readingDirection === 'rtl',
    lock: values.horizontalScrollLock === true,
    coverSingle: values.coverPageSeparate !== false,
  };
}

const pdfFields = {
  layout: 'viewMode', rotation: 'rotationQuarterTurns', columnOrder: 'columnOrder',
  oddEven: 'useOddEvenCrop', crop: 'marginCropMode', left: 'manualCropPercent',
  right: 'rightCropPercent', textSize: 'reflowFontSize', tone: 'colorMode',
  rtl: 'readingDirection', lock: 'horizontalScrollLock', coverSingle: 'coverPageSeparate',
} as const;

function prefsToCloud(raw: unknown, prefs: PdfPrefs) {
  return JSON.stringify({
    ...nativeConfig(raw),
    viewMode:
      prefs.layout === 'double'
        ? 'facingPages'
        : prefs.layout === 'scroll'
          ? 'verticalScroll'
          : 'horizontalScroll',
    rotationQuarterTurns: prefs.rotation / 90,
    columnOrder: prefs.columnOrder,
    useOddEvenCrop: prefs.oddEven,
    marginCropMode: prefs.crop,
    manualCropPercent: prefs.left,
    rightCropPercent: prefs.right,
    reflowFontSize: prefs.textSize,
    colorMode:
      prefs.tone === 'theme'
        ? 'followTheme'
        : prefs.tone === 'dark'
          ? 'darkInvert'
          : prefs.tone === 'sepia'
            ? 'sepia'
            : 'original',
    readingDirection: prefs.rtl ? 'rtl' : 'ltr',
    horizontalScrollLock: prefs.lock,
    coverPageSeparate: prefs.coverSingle,
  });
}

type PdfFind = { page: number; text: string; offset?: number; source?: PdfSearchTarget };
type PdfStop = { page: number; match: PdfFind | null };
type PdfLink = { url?: string; dest?: unknown; left: number; top: number; width: number; height: number };

interface PdfPageCanvasProps {
  initialSlotHeight?: number;
  onPaint?: (page: number, ready: boolean, scale?: number) => void;
  doc: PDFDocumentProxy;
  pageNumber: number;
  containerWidth: number;
  containerHeight: number;
  fit: PdfFitMode;
  zoom: number;
  rotation: number;
  tone: PdfToneFilter;
  themeFilter?: string;
  crop: Pick<PdfPrefs, 'crop' | 'oddEven' | 'left' | 'right'>;
  preview?: NoteReference;
  edit?: OcrPage;
  machine?: OcrPage;
  pendingOcr?: boolean;
  sourceRevision?: string;
  ocrSelection?: string;
  parityMargins: Map<string, number[]>;
  regionMode: boolean;
  pageRegionNotes: Array<{ note: CloudNote; rect: PdfRegionAnchor }>;
  pageTextNotes: CloudNote[];
  highlightedCfi: string | null;
  searchHighlightQuery: string;
  focusedMatch?: PdfFind;
  onLink?: (link: PdfLink) => void;
  speech: PdfSpeechRange | null;
  onTextSelected: (sel: PdfTextSelectionPopup) => void;
  onRegionDrawn: (box: DraftRegionBox) => void;
  onRegionClick: (note: CloudNote) => void;
}

export function PdfPageCanvas({
  initialSlotHeight,
  onPaint,
  preview,
  doc,
  pageNumber,
  containerWidth,
  containerHeight,
  fit,
  zoom,
  rotation,
  tone,
  themeFilter,
  crop,
  edit,
  machine,
  pendingOcr,
  sourceRevision,
  ocrSelection,
  parityMargins,
  regionMode,
  pageRegionNotes,
  pageTextNotes,
  highlightedCfi,
  speech,
  searchHighlightQuery,
  focusedMatch,
  onLink,
  onTextSelected,
  onRegionDrawn,
  onRegionClick,
}: PdfPageCanvasProps) {
  const wrapperRef = useRef<HTMLDivElement>(null);
  const canvasRef = useRef<HTMLCanvasElement>(null);
  const textLayerRef = useRef<HTMLDivElement>(null);
  const [links, setLinks] = useState<PdfLink[]>([]);
  const lastFocused = useRef<PdfFind | undefined>(undefined);
  const lastAnchor = useRef<string | null>(null);
  const [missingQuote, setMissingQuote] = useState(false);
  const [pageText, setPageText] = useState<NativePdfPage>();
  const [error, setError] = useState(false);
  const [auto, setAuto] = useState([0, 0]);
  const sampled = useRef('');
  const [trimLeft, trimRight] =
    fit === 'fit-width'
      ? crop.crop === 'auto'
        ? auto
        : crop.crop === 'manual'
          ? [crop.left, crop.right]
          : [0, 0]
      : [0, 0];
  const visibleWidth = 1 - trimLeft - trimRight;
  const markerRef = useRef<HTMLDivElement>(null);
  // Keep the continuous slot stable until PDF.js measures the page. A larger
  // placeholder can scroll the paper and briefly add a horizontal scrollbar,
  // making the resize handler interrupt an in-flight wheel or touch gesture.
  const [dims, setDims] = useState(() => initialSlotHeight === undefined
    ? { width: 640, height: 880 }
    : { width: Math.max(1, containerWidth - 32), height: initialSlotHeight });
  const [dragStart, setDragStart] = useState<{ x: number; y: number } | null>(null);
  const [dragCurrent, setDragCurrent] = useState<{ x: number; y: number } | null>(null);

  useEffect(() => {
    let cancelled = false;
    let renderTask: ReturnType<PDFPageProxy['render']> | null = null;
    let textLayer: pdfjsLib.TextLayer | null = null;

    async function renderPage() {
      try {
        const page = await waitForPdf(doc, doc.getPage(pageNumber));
        if (cancelled) return;

        const turns = (rotation + page.rotate) % 360;
        const baseVp = page.getViewport({ scale: 1, rotation: turns });
        let scale = zoom;
        if (fit === 'fit-width') {
          scale = Math.max(0.01, Math.min(3, (containerWidth - 32) / baseVp.width / visibleWidth));
        } else if (fit === 'fit-page') {
          const sw = (containerWidth - 32) / baseVp.width;
          const sh = containerHeight / baseVp.height;
          scale = Math.max(0.01, Math.min(3, Math.min(sw, sh)));
        }

        const viewport = page.getViewport({ scale, rotation: turns });
        if (cancelled) return;
        setDims({ width: Math.round(viewport.width), height: Math.round(viewport.height) });

        const canvas = canvasRef.current;
        if (!canvas) return;
        const dpr = Math.min(
          window.devicePixelRatio || 1,
          2.5,
          Math.sqrt(12000000 / (viewport.width * viewport.height)),
        );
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
        await waitForPdf(doc, renderTask.promise);
        if (cancelled) return;
        onPaint?.(pageNumber, true, scale);

        if (
          crop.crop === 'auto' &&
          fit === 'fit-width' &&
          sampled.current !== pageNumber + ':' + turns + ':' + crop.oddEven
        ) {
          sampled.current = pageNumber + ':' + turns + ':' + crop.oddEven;
          const measured = pageMargins(canvas).map((n) => Math.round(n * 100) / 100);
          const key = turns + ':' + (pageNumber % 2);
          const prior = parityMargins.get(key);
          const combined = prior && crop.oddEven ? measured.map((n, i) => Math.min(n, prior[i])) : measured;
          if (crop.oddEven && measured[0] + measured[1] > 0.04) parityMargins.set(key, combined);
          setAuto(combined);
        }
        // Accept only local destinations and HTTP(S) links from PDF.js.
        // Never run document actions or expose links in read-only previews.
        if (onLink) {
          void page.getAnnotations({ intent: 'display' }).then((annotations) => {
            if (cancelled) return;
            const found: PdfLink[] = [];
            for (const { subtype, rect, dest, url } of annotations) {
              if (subtype !== 'Link' || !Array.isArray(rect) || rect.length !== 4) continue;
              if (url ? !/^https?:\/\//i.test(url) : !dest) continue;
              const [x, y] = viewport.convertToViewportPoint(rect[0], rect[1]);
              const [x2, y2] = viewport.convertToViewportPoint(rect[2], rect[3]);
              if (![x, y, x2, y2].every(Number.isFinite)) continue;
              found.push({ url, dest, left: Math.min(x, x2), top: Math.min(y, y2),
                width: Math.abs(x2 - x), height: Math.abs(y2 - y) });
            }
            setLinks(found);
          }).catch(() => { if (!cancelled) setLinks([]); });
        }
        // Render selectable TextLayer
        const textDiv = textLayerRef.current;
        if (textDiv) {
          textDiv.innerHTML = '';
          textDiv.style.setProperty('--total-scale-factor', String(viewport.scale * page.userUnit));
          const textContent = await waitForPdf(doc, page.getTextContent());
          if (cancelled) return;

          textLayer = new pdfjsLib.TextLayer({
            textContentSource: textContent,
            container: textDiv,
            viewport,
          });
          await textLayer.render();

          if (!cancelled) {
            setPageText({
              full: pdfText(textContent, textLayer.textDivs), spans: textLayer.textDivs,
              paragraphs: pdfParagraphs(textContent),
            });
            setError(false);
          }
        }
      } catch (err) {
        if (!cancelled && (err as { name?: string })?.name !== 'RenderingCancelledException') {
          setError(true);
        }
      }
    }

    void renderPage();

    return () => {
      cancelled = true;
      onPaint?.(pageNumber, false);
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
  }, [
    doc,
    pageNumber,
    containerWidth,
    containerHeight,
    fit,
    zoom,
    rotation,
    crop.crop,
    crop.oddEven,
    visibleWidth,
    parityMargins,
  ]);

  const layers = useMemo(
    () => pdfPageLayers(pageText?.full ?? '', edit, machine),
    [pageText, edit, machine],
  );
  // Old text-offset annotations still need the PDF.js spans for geometry.
  // Never allow the obsolete native layer to leak into a selection or copy.
  const nativeSelection = !regionMode && !layers.full && !pendingOcr;
  React.useLayoutEffect(() => {
    const layer = textLayerRef.current;
    if (layer && pageText && nativeSelection) return registerPdfTextLayer(layer, pageText);
  }, [pageText, nativeSelection]);

  // Painting ranges is independent of page rendering. Changing search or
  // receiving a note shouldn't rerender canvases or destroy a live selection.
  useEffect(() => {
    const layer = markerRef.current;
    if (!layer || !pageText) return;
    layer.replaceChildren();
    const { full, spans } = pageText;
    const bounds = layer.getBoundingClientRect();
    const offsets = spans.map(span => Number(span.dataset.pdfOffset));
    const paint = (start: number, end: number, color: string, focus = false, underline = false,
      parent: ParentNode = layer) => {
      // Text runs are ordered by UTF-16 offset. Avoid rescanning every earlier
      // run for each occurrence on a densely printed page.
      let from = 0, to = offsets.length;
      while (from < to) {
        const mid = Math.floor((from + to) / 2);
        if (offsets[mid] <= start) from = mid + 1;
        else to = mid;
      }
      for (let i = Math.max(0, from - 1); i < spans.length; i++) {
        const span = spans[i];
        const pos = offsets[i];
        if (pos >= end) break;
        const node = span.firstChild;
        const length = node?.textContent?.length ?? 0;
        if (!node || start >= pos + length || end <= start) continue;
        const range = document.createRange();
        range.setStart(node, Math.max(0, start - pos));
        range.setEnd(node, Math.min(length, end - pos));
        const r = range.getBoundingClientRect();
        const mark = document.createElement('div');
        mark.className = 'anx-pdf-mark';
        Object.assign(mark.style, {
          background: underline ? 'transparent' : color,
          [(['borderBottom', 'borderLeft', 'borderTop', 'borderRight'][rotation / 90] ?? 'borderBottom')]:
            underline ? '2px solid ' + color : '',
          left: r.left - bounds.left + 'px',
          top: r.top - bounds.top + 'px',
          width: r.width + 'px',
          height: r.height + 'px',
          outline: focus ? '2px solid var(--anx-primary)' : '',
        });
        parent.append(mark);
      }
    };
    for (const note of pageTextNotes) {
      const anchor = decodePdfSelectionAnchor(note.cfi);
      if (!anchor) continue;
      const start = anchor.startPage === pageNumber ? anchor.startOffset : 0;
      const end = anchor.endPage === pageNumber ? anchor.endOffset : full.length;
      const loc = locateQuote(full, start, end, anchor.startPage === anchor.endPage ? note.content : '');
      paint(
        loc.start,
        loc.end,
        '#' + (note.color.replace(/^#/, '') || '66CCFF') + (note.type === 'underline' ? '' : '70'),
        note.cfi === highlightedCfi,
        note.type === 'underline',
      );
    }
    // Draft passages and chat citations have a real PDF range or rectangle
    // even when the reader never made a permanent annotation there.
    if (!highlightedCfi) lastAnchor.current = null;
    if (highlightedCfi && !preview && !focusedMatch) {
      const first = layer.childElementCount;
      const selection = decodePdfSelectionAnchor(highlightedCfi);
      const region = decodePdfRegionAnchor(highlightedCfi);
      if (selection && pageNumber >= selection.startPage && pageNumber <= selection.endPage) {
        const start = pageNumber === selection.startPage ? selection.startOffset : 0;
        const end = pageNumber === selection.endPage ? selection.endOffset : full.length;
        paint(start, end, '#facc1570', true);
      } else if (region?.pageNumber === pageNumber) {
        const rect = rotateBox(region, rotation);
        const mark = document.createElement('div');
        mark.className = 'anx-pdf-mark';
        Object.assign(mark.style, {
          left: rect.left * 100 + '%', top: rect.top * 100 + '%',
          width: (rect.right - rect.left) * 100 + '%', height: (rect.bottom - rect.top) * 100 + '%',
          outline: '2px solid var(--anx-primary)', background: '#facc1570',
        });
        layer.append(mark);
      }
      const target = layer.children[first];
      if (target && lastAnchor.current !== highlightedCfi && pageNumber === (selection?.startPage ?? region?.pageNumber)) {
        lastAnchor.current = highlightedCfi;
        target.scrollIntoView({ block: 'center', inline: 'nearest' });
      }
    }
    const anchor = preview && decodePdfSelectionAnchor(preview.cfi);
    if (preview && anchor && pageNumber >= anchor.startPage && pageNumber <= anchor.endPage) {
      const start = pageNumber === anchor.startPage ? anchor.startOffset : 0;
      const end = pageNumber === anchor.endPage ? anchor.endOffset : full.length;
      const single = anchor.startPage === anchor.endPage;
      const loc = locateQuote(full, start, end, single ? preview.content : '');
      const text = full.slice(loc.start, loc.end).trim();
      const found = text && (single ? text === preview.content.trim() : preview.content.includes(text));
      setMissingQuote(!found);
      if (found) paint(loc.start, loc.end, '#facc1570', true);
    }
    const query = searchHighlightQuery.trim();
    const verified = focusedMatch?.source && locatePdfHit(layers.text, focusedMatch.source);
    const offset = focusedMatch?.source ? verified?.start : focusedMatch?.offset ??
      (focusedMatch ? pdfMatches(layers.text, query).next().value : undefined);
    const highlights = document.createDocumentFragment();
    for (const pos of pdfMatches(layers.full || pendingOcr ? '' : full, query)) {
      paint(pos, pos + query.length, '#facc1570', false, false, highlights);
    }
    layer.append(highlights);
    if (focusedMatch && offset != null && query) {
      const start = offset;
      const end = verified?.end ?? start + focusedMatch.text.length;
      const first = layer.childElementCount;
      if (!pendingOcr && (verified || pdfMatches(layers.text.slice(start, end), query).next().value === 0)) {
        if (layers.full) {
          for (const glyph of glyphs(pageNumber, layers.full)) {
            if (glyph.start >= end) break;
            if (glyph.start + glyph.text.length <= start) continue;
            const r = rotateBox(glyph.box, rotation);
            const mark = document.createElement('div');
            mark.className = 'anx-pdf-mark';
            Object.assign(mark.style, { top: r.top * 100 + '%', left: r.left * 100 + '%',
              width: (r.right - r.left) * 100 + '%', height: (r.bottom - r.top) * 100 + '%',
              background: '#f59e0bad', outline: '1px solid var(--anx-primary)' });
            layer.append(mark);
          }
        } else paint(start, end, '#f59e0bad', true);
      }
      const target = layer.children[first] as HTMLElement | undefined;
      setMissingQuote(!target);
      if (target) {
        target.dataset.pdfMatch = String(offset);
        if (lastFocused.current !== focusedMatch && !document.querySelector('dialog[data-pdf-review][open]')) {
          lastFocused.current = focusedMatch;
          target.scrollIntoView({ block: 'center', inline: 'nearest' });
        }
      }
    } else {
      lastFocused.current = undefined;
      if (!preview) setMissingQuote(!!focusedMatch?.source && !pendingOcr);
    }
    if (nativeSelection && speech?.page === pageNumber) paint(speech.start, speech.end, '#60a5fa77', true);
  }, [pageText, pageNumber, pageTextNotes, highlightedCfi, searchHighlightQuery, speech, preview, focusedMatch, layers, pendingOcr, nativeSelection, rotation]);

  const selectionStart = useRef<number | undefined>(undefined);
  const touchStart = useRef<React.Touch | undefined>(undefined);
  const beginSelection = (event: React.MouseEvent | React.TouchEvent) => {
    const textLayer = textLayerRef.current;
    selectionStart.current = nativeSelection && event.isTrusted && textLayer?.contains(event.target as Node) &&
      ('touches' in event ? event.touches.length === 1 : event.button === 0) &&
      window.getSelection()?.isCollapsed ? event.timeStamp : undefined;
  };
  const handleMouseUp = (gesture?: number) => {
    if (!nativeSelection || textLayerRef.current?.inert) return;
    const sel = window.getSelection();
    if (!sel || sel.isCollapsed) return;
    const text = sel.toString().trim();
    if (!text) return;
    const textDiv = textLayerRef.current;
    if (!textDiv || (!textDiv.contains(sel.focusNode) && !textDiv.contains(sel.anchorNode))) return;

    const range = sel.getRangeAt(0);
    const { startContainer, startOffset, endContainer, endOffset } = range;
    // A native range may cross distinct PDF readers in the same window.
    const viewport = textDiv.closest('[data-pdf-viewport]');
    if (viewport && !viewport.contains(range.commonAncestorContainer)) {
      sel.removeAllRanges();
      return;
    }
    const rect = range.getBoundingClientRect();
    const start = endpoint(range.startContainer, range.startOffset);
    const end = endpoint(range.endContainer, range.endOffset);
    if (!start || !end || (start.page === end.page && start.offset >= end.offset)) return;
    const cfi = encodePdfSelectionAnchor({
      startPage: start.page,
      startOffset: start.offset,
      endPage: end.page,
      endOffset: end.offset,
    });
    onTextSelected({
      gesture,
      stillSelected: () => {
        const live = window.getSelection();
        if (!live || live.isCollapsed || !live.rangeCount || !textDiv.isConnected) return false;
        const current = live.getRangeAt(0);
        return current.startContainer === startContainer && current.endContainer === endContainer &&
          current.startOffset === startOffset && current.endOffset === endOffset &&
          (start.page !== end.page || live.toString().trim() === text) && selectionStart.current === gesture;
      },
      pageNumber: start.page,
      text,
      cfi,
      x: rect.left + rect.width / 2,
      y: rect.top,
      bottom: rect.bottom,
      nativePage: start.page === end.page && pageNumber === start.page ? pageText?.full : undefined,
      nativeRange: nativePdfRange(range),
      contextText: start.page === end.page && pageText
        ? {
            before: pageText.full.slice(Math.max(0, start.offset - 120), start.offset),
            after: pageText.full.slice(end.offset, end.offset + 120),
          }
        : undefined,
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
      onRegionDrawn(rotateBox({ pageNumber, left, top, right, bottom }, -rotation));
    }
  };

  const filterCss =
    tone === 'dark'
      ? 'invert(0.88) hue-rotate(180deg) contrast(0.95)'
      : tone === 'sepia'
        ? 'sepia(0.28) brightness(0.96)'
        : tone === 'theme' && themeFilter ? themeFilter : 'none';

  return (
    <div
      className="overflow-hidden rounded-md shadow-md"
      style={{ width: Math.round(dims.width * visibleWidth) }}
    >
      <div
        ref={wrapperRef}
        data-pdf-page={pageNumber}
        onMouseDown={beginSelection}
        onMouseUp={(e) => {
          // Do not reopen an existing range on a context click, or turn a
          // browser word/paragraph selection into an automatic action.
          if (e.button === 0 && e.detail < 2) handleMouseUp(e.isTrusted ? selectionStart.current : undefined);
        }}
        onTouchStart={(e) => {
          beginSelection(e);
          touchStart.current = e.touches[0];
        }}
        onTouchMove={(e) => {
          const start = touchStart.current;
          const point = e.touches[0];
          if (start && (e.touches.length !== 1 ||
              Math.hypot(start.clientX - point.clientX, start.clientY - point.clientY) > 8))
            touchStart.current = undefined;
        }}
        onTouchCancel={() => { selectionStart.current = undefined; }}
        onTouchEnd={(e) => {
          const gesture = e.isTrusted && !e.touches.length ? selectionStart.current : undefined;
          if (gesture === undefined) return;
          const start = touchStart.current;
          if (start && e.timeStamp - gesture >= 450) {
            if (e.cancelable) e.preventDefault();
            selectPdfWord(e.target, start.clientX, start.clientY);
          }
          window.setTimeout(() => {
            if (gesture === selectionStart.current) handleMouseUp(gesture);
          }, 120);
        }}
        className="relative mx-auto shrink-0 overflow-hidden rounded-md shadow-md"
        style={{
          width: dims.width,
          marginLeft: -Math.round(dims.width * trimLeft),
          height: dims.height,
          backgroundColor: tone === 'theme' ? 'var(--anx-paper)' : '#ffffff',
          outline: '1px solid var(--anx-outline-variant)',
        }}
      >
        <canvas ref={canvasRef} className="block" style={{ filter: filterCss }} />
        <div
          ref={textLayerRef}
          className="anx-pdf-text-layer"
          inert={!nativeSelection}
          style={{ pointerEvents: nativeSelection ? 'auto' : 'none', visibility: nativeSelection ? undefined : 'hidden' }}
        />

        {missingQuote && <p role="alert" className="absolute inset-x-0 top-0 bg-white text-red-700">
          未能核对这段文字，请对照原页和选文。
        </p>}
        {error && (
          <p className="absolute inset-x-0 top-1 bg-white text-center text-red-700">
            此页显示不完整，请检查文件或重新打开。
          </p>
        )}
        {onLink && !regionMode && links.map(({ left, top, width, height, ...link }, index) => (
          <button key={index} type="button" className="absolute z-[4] hover:bg-sky-400/20"
            title={link.url || '转到 PDF 链接位置'} style={{ left, top, width, height }}
            onClick={(event) => {
              event.stopPropagation();
              onLink(links[index]);
            }} />
        ))}
        <div ref={markerRef} className="pointer-events-none absolute inset-0" />
        {!regionMode && layers.full && (
          <PdfOcrSelection
            key={sourceRevision}
            pageNumber={pageNumber}
            ocr={layers.full}
            rotation={rotation}
            onSelect={onTextSelected}
            query={searchHighlightQuery ?? ''}
            selection={ocrSelection}
          />
        )}
        {/* Persistent Region Box Overlays (pdf-rect:v1:...) */}
        <div className="pointer-events-none absolute inset-0 z-10">
          {pageRegionNotes.map(({ note, rect: original }) => {
            const rect = rotateBox(original, rotation);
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
                  backgroundColor: note.type === 'underline' ? 'transparent' : `${colorHex}33`,
                  border: note.type === 'underline' ? 'none' : `${isFocused ? 3 : 2}px solid ${colorHex}`,
                  ...(note.type === 'underline' && { borderBottom: `2px solid ${colorHex}` }),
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
            onPointerCancel={() => {
              setDragStart(null);
              setDragCurrent(null);
            }}
            className="absolute inset-0 z-10 cursor-crosshair touch-none"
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
  const [near, setNear] = useState(false);
  useEffect(() => {
    const canvas = canvasRef.current;
    if (!canvas) return;
    const observer = new IntersectionObserver(([entry]) => setNear(entry.isIntersecting), {
      rootMargin: '250px',
    });
    observer.observe(canvas);
    return () => observer.disconnect();
  }, []);
  useEffect(() => {
    if (!near) return;
    let cancelled = false;
    let task: ReturnType<PDFPageProxy['render']> | null = null;
    void (async () => {
      try {
        const page = await waitForPdf(doc, doc.getPage(pageNumber));
        if (cancelled) return;
        const base = page.getViewport({ scale: 1 });
        const scale = 120 / base.width;
        const vp = page.getViewport({ scale });
        const canvas = canvasRef.current;
        if (!canvas) return;
        canvas.width = Math.max(1, Math.floor(vp.width));
        canvas.height = Math.max(1, Math.floor(vp.height));
        task = page.render({ canvas, viewport: vp });
        await waitForPdf(doc, task.promise);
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
  }, [doc, pageNumber, near]);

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
      <canvas ref={canvasRef} width={120} height={160} className="max-w-full rounded bg-white shadow-xs" />
      <span className="text-[11px] font-medium">第 {pageNumber} 页</span>
    </button>
  );
}

function PdfBookmarks({ book, pages, current, notes, ready, failed, retry, jump, recover }: {
  book: CloudBook; pages: number; current: number; notes: CloudNote[];
  ready: boolean; failed: boolean; retry: () => void;
  jump: (page: number) => void; recover: (note: CloudNote, fraction: number) => void;
}) {
  if (failed) return <button type="button" className="p-3" onClick={retry}>无法读取书签，点此重试</button>;
  if (!ready) return <p className="p-3 text-center text-sm">正在读取书签…</p>;
  const rows = notes.filter(n => n.bookKey === book.bookKey && !n.isDeleted && n.type === 'bookmark')
    .map(note => ({ note, page: pdfSourcePage(note.cfi, pages) }))
    .sort((a, b) => (a.page ?? Infinity) - (b.page ?? Infinity));
  if (!rows.length) return <p className="p-3 text-center text-sm">还没有书签，可在「更多」中添加。</p>;
  return <div className="min-h-0 overflow-y-auto text-sm">
    {rows.map(({ note, page }) => {
      const fraction = recoverPdfBookmark(book, note, pages);
      return <div className="border-b border-[var(--anx-outline-variant)] py-1" key={note.noteKey}>
        <div className="flex items-center">
          <button type="button" className="min-h-11 min-w-0 flex-1 rounded-xl p-2 text-left disabled:opacity-60 aria-[current=page]:bg-[var(--anx-primary-container)]"
            disabled={!page} aria-current={page === current ? 'page' : undefined} onClick={() => page && jump(page)}>
            <span className="flex items-center justify-between gap-2">
              <span>{page ? '第 ' + page + ' 页' : '未能核对原页'}</span>
              <span className="tabular-nums">{bookmarkLabel(note.color)}</span>
            </span>
            {note.content && note.content !== '第 ' + page + ' 页' &&
              <span className="line-clamp-2 break-words opacity-75">{note.content}</span>}
          </button>
          {!note.pendingId && <BookmarkDeleteButton note={note} />}
        </div>
        {fraction !== undefined && <button className="min-h-11 px-2 text-[var(--anx-primary)]" type="button"
          onClick={() => recover(note, fraction)}>按原页恢复书签进度为 {bookmarkLabel(String(fraction))}</button>}
      </div>;
    })}
  </div>;
}

function selectionChapter(selection: Pick<PdfTextSelectionPopup, 'pageNumber' | 'cfi'>) {
  const anchor = decodePdfSelectionAnchor(selection.cfi);
  return anchor && anchor.endPage !== anchor.startPage
    ? `第 ${anchor.startPage}–${anchor.endPage} 页` : `第 ${selection.pageNumber} 页`;
}

export function PdfReaderView({ book, initialCfiParam }: PdfReaderViewProps) {
  const exit = useReaderExit();
  const [params] = useSearchParams();
  const { tokens, prefs: appearance } = useAnxTheme();
  const [searchQuotes, setSearchQuotes] = useState<DraftQuote[]>();
  const [aiQuote, setAiQuote] = useState<Pick<PdfTextSelectionPopup, 'text' | 'cfi' | 'pageNumber'> | null>(null);
  const selectionBack = useRef<() => boolean>(null);
  const [reflow, setReflow] = useState(false);
  const routeQuote = useLocation().state?.pdfSearchQuote;
  const [find, setFind] = useState<PdfFind | null>(() => {
    const page = initialCfiParam && extractPdfPageNumber(initialCfiParam);
    if (!page) return null;
    if (typeof routeQuote?.text === 'string' && typeof routeQuote.before === 'string' &&
        typeof routeQuote.after === 'string') {
      return { page, text: routeQuote.text, source: routeQuote };
    }
    const quote = params.get('quote') || (typeof routeQuote === 'string' ? routeQuote : '');
    return quote ? { page, text: quote } : null;
  });
  const queryClient = useQueryClient();
  const bookKey = book.bookKey;
  const fileSha256 = book.fileSha256 || undefined;

  const bookPaneRef = useRef<HTMLDivElement>(null);
  const viewportRef = useRef<HTMLDivElement>(null);
  const [viewportSize, setViewportSize] = useState({ width: 960, height: 720 });
  const [pdfDoc, setPdfDoc] = useState<PDFDocumentProxy | null>(null);
  const [numPages, setNumPages] = useState(0);
  const [currentPage, setCurrentPage] = useState(1);
  const [back, setBack] = useState<PdfStop[]>([]);
  const [forward, setForward] = useState<PdfStop[]>([]);
  const [external, setExternal] = useState<string>();
  const [pageInput, setPageInput] = useState('1');
  const [loading, setLoading] = useState(true);
  const [unlock, setUnlock] = useState<{ submit: (value: string) => void; wrong: boolean }>();
  const [allowCopy, setAllowCopy] = useState(false);
  const [loadError, setLoadError] = useState<string | null>(null);

  const shared = useSharedPreferences('comicPdf');
  const override = useBookPreferences(book);
  const [display, setDisplay] = useEditionDisplay('pdf', book);
  const [prefMessage, setPrefMessage] = useState('');
  // A sparse edition override only pins fields that were deliberately edited.
  const prefs = prefsFromCloud({
    ...nativeConfig(shared.values.pdfConfig),
    ...override.values,
  }, pdfDefaults());
  if (display.fit === 'manual' || display.fit === 'fit-page' || display.fit === 'fit-width') prefs.fit = display.fit;
  if (typeof display.zoom === 'number' && display.zoom >= 0.1 && display.zoom <= 3) prefs.zoom = display.zoom;
  const [requestedPanel, setSidePanel] = useState<PdfSidePanel>('none');
  const [contentsTab, setContentsTab] = useState<'toc' | 'bookmarks' | 'thumbs'>('toc');
  const [reviewOnOpen, setReviewOnOpen] = useState<number>();
  const reviewPosition = useRef<number | null>(null);
  const [reference, setReference] = useState<CloudBook>();
  const chatPanel = useReaderChatLayout(requestedPanel === 'ai', !!reference);
  const overlay = useReaderOverlay(requestedPanel, 721, chatPanel.layout === 'popup', closePanel);
  const { panel: sidePanel } = overlay;
  // The compact PDF tools also cover the page, including panels that don't
  // use the shared animated drawer, such as OCR and the search form.
  const covered = overlay.active || (innerWidth <= 720 && sidePanel !== 'none' && sidePanel !== 'ai');
  const noteView = useBookNotesView();
  const [outline, setOutline] = useState<PdfOutline | null>();
  const outlineRead = useRef<{ pending: Promise<PdfOutline | null>; signal: AbortSignal } | null>(null);

  // Annotation states
  const [staged, setStaged] = useState(false);
  const [regionMode, setRegionMode] = useState(false);
  const [source, setSource] = useState<{ book: CloudBook; passage: NoteReference }>();
  const referenceBack = useRef<() => void>(null);
  const parallelBack = useRef<() => void>(null);
  const navigate = useNavigate();
  const activeSelection = useRef<(() => void) | null>(null);
  const picker = useReferencePicker(book, !!reference, selected => {
    setSidePanel('none');
    setRegionMode(false);
    setReference(selected);
  });
  const marks = useReadingMarks();
  const { markType } = marks;
  const [textSelection, setTextSelection] = useState<PdfTextSelectionPopup | null>(null);
  const closeSelection = () => {
    setTextSelection(null);
    clearPdfSelection(viewportRef.current);
  };
  usePaneSelection(activeSelection, textSelection ? closeSelection : undefined);
  const [draftRegion, setDraftRegion] = useState<DraftRegionBox | null>(null);
  const [failedRegion, setFailedRegion] = useState<DraftRegionBox>();
  const chapter = draftRegion ? `第 ${draftRegion.pageNumber} 页` : '';
  const [regionFields, changeRegion, clearRegionNote, hasRegionDraft] = useAnnotationDraft(
    bookKey,
    draftVersion(book),
    'pdf-region',
    draftRegion ? encodePdfRegionAnchor(draftRegion) : '',
    { text: '', chapter, quote: `区域批注 · ${chapter}`, color: marks.color },
  );
  const { text: draftRegionNote, quote: draftRegionCaption, color: draftRegionColor } = regionFields;
  const [highlightedCfi, setHighlightedCfi] = useState<string | null>(initialCfiParam);
  useEffect(() => {
    if (!highlightedCfi || loading) return;
    const timer = window.setTimeout(() => setHighlightedCfi(null), 6000);
    return () => window.clearTimeout(timer);
  }, [highlightedCfi, loading]);
  const [thoughtAnchor, setThoughtAnchor] = useState<(ThoughtAnchor & { fromNotes?: boolean }) | null>(null);
  function closePanel() {
    setReviewOnOpen(undefined);
    setSidePanel(requestedPanel === 'thought' && thoughtAnchor?.fromNotes ? 'notes' : 'none');
  }
  const [shareQuote, setShareQuote] = useState<PdfTextSelectionPopup | null>(null);

  // Search states
  const [searchQuery, setSearchQuery] = useState('');
  const [search, setSearch] = useState(emptySearch);
  const [shownMatches, setShownMatches] = useState(matchBatch);
  const { hits: searchHits, failed, attempted } = search;
  const [previewHit, setPreviewHit] = useState<(typeof searchHits)[number]>();
  const scanned = attempted - failed.length;
  const [searching, setSearching] = useState(false);
  const searchAbortRef = useRef(0);
  const submittedQuery = useRef('');
  const refreshSearch = useRef(false);

  useEffect(() => {
    if (sidePanel !== 'search') {
      searchAbortRef.current++;
      setSearching(false);
    }
  }, [sidePanel]);

  const [nearPages, setNearPages] = useState<Set<number>>(new Set());
  // Keep the drag origin mounted as the pointer scrolls beyond the viewport.
  // Middle pages can still be virtualized, even for a book-length selection.
  const [dragPage, setDragPage] = useState<number>();
  useEffect(() => {
    if (prefs.layout !== 'scroll' || !pdfDoc) return;
    const track = () => {
      const selection = window.getSelection();
      const node = selection?.anchorNode;
      const origin = node && viewportRef.current?.contains(node) &&
        node.parentElement?.closest<HTMLElement>('[data-pdf-page]');
      setDragPage(origin && !selection?.isCollapsed ? Number(origin.dataset.pdfPage) : undefined);
    };
    document.addEventListener('selectionchange', track);
    return () => document.removeEventListener('selectionchange', track);
  }, [prefs.layout, pdfDoc]);
  // Determine which page(s) to render
  const visiblePages = useMemo(() => {
    if (numPages <= 0) return [];
    if (prefs.layout === 'scroll') {
      return Array.from({ length: numPages }, (_, i) => i + 1);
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
      return safeLeft + 1 <= numPages
        ? prefs.rtl
          ? [safeLeft + 1, safeLeft]
          : [safeLeft, safeLeft + 1]
        : [safeLeft];
    }
    return [currentPage];
  }, [numPages, currentPage, prefs.layout, prefs.coverSingle, prefs.rtl]);

  const renderedPages = useMemo(
    () => reflow ? [currentPage] : prefs.layout === 'scroll' ? [...nearPages] : visiblePages,
    [currentPage, nearPages, prefs.layout, reflow, visiblePages],
  );
  const corrections = usePdfCorrections(bookKey, book.fileSha256);
  const edits = useMemo(
    () => new Map(corrections.data?.items.map((item) => [Number(item.id.split('/')[1]), item])),
    [corrections.data?.items],
  );
  const batch = useOcrBatch(book, numPages, currentPage, edits, sidePanel === 'ocr', {
    manifest: corrections.data?.recognition,
    renderedPages,
    refresh: async () => (await corrections.refetch({ throwOnError: true })).data?.recognition,
  });
  const { machine, read: readOcr } = batch;
  const recognized = useMemo(() => new Map(batch.pages?.map((row) => [row.page, row])), [batch.pages]);
  const effectiveMachine = (page: number) => {
    const row = recognized.get(page);
    return row?.partial || row?.empty ? undefined : machine[page];
  };
  const waitingForMachine = (page: number) => {
    const row = recognized.get(page);
    return corrections.isPending || !!(row && !row.partial && !row.empty && !machine[page] && !wholeOcr(edits.get(page)?.data));
  };
  // Only supersede speech and a live selection on the affected page. A batch
  // can finish hundreds of other pages while this one is still being read.
  const pageRevision = (page: number) => {
    const edit = edits.get(page);
    if (wholeOcr(edit?.data)) return JSON.stringify(['edit', edit?.revision ?? edit?.data]);
    const row = recognized.get(page);
    return row && !row.empty && !row.partial ? 'ocr:' + row.revision : 'native';
  };
  const selectionRevision = textSelection && pageRevision(textSelection.pageNumber);
  const oldSelectionRevision = useRef(selectionRevision);
  useEffect(() => {
    if (oldSelectionRevision.current && selectionRevision && oldSelectionRevision.current !== selectionRevision)
      closeSelection();
    oldSelectionRevision.current = selectionRevision;
  }, [selectionRevision]);
  const textRevision = useMemo(() => JSON.stringify([
    batch.textRevision || batch.pages, [...edits].map(([page, item]) => [page, item.revision ?? item.data]),
  ]), [edits, batch.textRevision, batch.pages]);
  useEffect(() => {
    // Drop offsets and previews from a superseded source, including remote
    // edits and deletions. Re-run only a previously submitted query.
    searchAbortRef.current++;
    refreshSearch.current = !!submittedQuery.current;
    setPreviewHit(undefined);
    setSearch(emptySearch);
    setSearching(false);
    setFind((old) => old?.offset == null ? old : null);
  }, [textRevision]);
  const parityMargins = useRef(new Map<string, number[]>());
  const [pageText, setPageText] = useState<{ page: number; text: string; reflow?: string }>();
  const [nativeError, setNativeError] = useState(false);
  const original = pageText?.page === currentPage ? pageText.text : '';
  const ttsBack = useRef<() => void>(null);
  const narrating = useRef(false);
  const [showTts, setShowTts] = useState(false);
  const renderSpeechBar = useSpeechBar(showTts, 721);
  const [speech, setSpeech] = useState<PdfSpeechRange | null>(null);
  const [speechStart, setSpeechStart] = useState<number>();
  useEffect(
    () => () => {
      searchAbortRef.current++;
    },
    [],
  );
  const nativeText = useCallback(
    async (page: number) => {
      if (!pdfDoc) return '';
      return pdfText(await readPdfText(pdfDoc, page));
    },
    [pdfDoc],
  );
  const readPage = useCallback(
    async (page: number, readNative = nativeText) => {
      const latest = corrections.isPending
        ? (await corrections.refetch({ throwOnError: true })).data
        : undefined;
      const edit = latest
        ? latest.items.find((item) => item.id.endsWith('/' + page))?.data
        : edits.get(page)?.data;
      const entry = latest ? latest.recognition?.pages.find((row) => row.page === page) : recognized.get(page);
      return readPdfPage(
        edit,
        () => readNative(page),
        async () => entry?.partial || entry?.empty ? undefined : readOcr(page, latest?.recognition),
      );
    },
    [nativeText, edits, readOcr, recognized, corrections.isPending, corrections.refetch],
  );
  const selectText = async (selection: PdfTextSelectionPopup) => {
    const anchor = decodePdfSelectionAnchor(selection.cfi, numPages);
    if (!anchor || anchor.startPage === anchor.endPage || prefs.layout !== 'scroll') {
      setTextSelection(selection);
      return;
    }
    const active = () => selection.stillSelected?.() === true;
    try {
      const text = await selectedPdfText(anchor, readPage, active);
      if (text && active()) setTextSelection({ ...selection, text });
    } catch {
      if (active()) notify('未能完整读取跨页选文，请核对原页后重试。');
    }
  };
  useEffect(() => {
    let active = true;
    setPageText(undefined);
    setNativeError(false);
    if (pdfDoc && (sidePanel === 'ocr' || reflow))
      void (async () => {
        const page = await waitForPdf(pdfDoc, pdfDoc.getPage(currentPage));
        const content = await waitForPdf(pdfDoc, page.getTextContent());
        const bounds = page.getViewport({ scale: 1, rotation: 0 });
        if (active)
          setPageText({
            page: currentPage,
            text: pdfText(content),
            reflow: reflow ? reflowPage(content, bounds.width, bounds.height, prefs.columnOrder) : undefined,
          });
      })().catch(() => { if (active) setNativeError(true); });
    return () => {
      active = false;
    };
  }, [currentPage, pdfDoc, prefs.columnOrder, sidePanel, reflow]);
  const currentMachine = effectiveMachine(currentPage);
  const reflowText = useMemo(() => {
    const ready = pageText?.page === currentPage;
    const { full: source } = pdfPageLayers(original, edits.get(currentPage)?.data, currentMachine);
    if (!source && !ready) return nativeError ? '无法读取本页文字，请重新打开。' : '正在读取本页文字…';
    if (!source) return pageText?.reflow ?? original;
    return orderColumns(source.lines, prefs.columnOrder)
      .map((line) => line.text)
      .join('\n');
  }, [edits, currentMachine, currentPage, pageText, original, nativeError, prefs.columnOrder]);

  const notesQuery = useQuery({
    queryKey: ['bookNotes', bookKey],
    queryFn: () => api.listBookNotes(bookKey),
  });
  const notes = usePendingThoughts(notesQuery.data?.notes ?? [], bookKey);
  const { onUpdateThought, onDeleteThought, onResolveConflict } = useThoughtActions(bookKey, notes, fileSha256);

  const activePrefs = useRef(prefs);
  activePrefs.current = prefs;
  const updatePrefs = useCallback(
    (patch: Partial<PdfPrefs>) => {
      if (!shared.ready || !override.enabled) {
        notify('暂时无法核对本书设置，请刷新后重试。');
        return;
      }
      const next = { ...activePrefs.current, ...patch };
      activePrefs.current = next;
      const { fit, zoom, ...portable } = patch;
      if (fit !== undefined || zoom !== undefined) {
        setDisplay({ ...(fit !== undefined && { fit }), ...(zoom !== undefined && { zoom }) });
      }
      const keys = Object.keys(portable) as (keyof typeof pdfFields)[];
      if (keys.length) {
        const values = JSON.parse(prefsToCloud(null, next));
        const changed = keys.map((key) => pdfFields[key]);
        void override.save(Object.fromEntries(changed.map((key) => [key, values[key]])));
      }
    },
    [shared.ready, override.enabled, override.save, setDisplay],
  );

  // Resizing either pane changes the heights of unloaded slots before the
  // new canvases arrive. Hold the same page and the point under the reading
  // line through both changes. Release on deliberate navigation or scrolling.
  const resizeAnchor = useRef<{ page: number; fraction: number } | null>(null);
  const releaseAnchor = useCallback(() => { resizeAnchor.current = null; }, []);
  // Observe viewport size for Fit Width / Fit Page
  useEffect(() => {
    const el = viewportRef.current;
    if (!el) return;
    let previousWidth = el.clientWidth, previousHeight = el.clientHeight;
    const update = () => {
      if (previousWidth !== el.clientWidth || previousHeight !== el.clientHeight) {
        const page = currentPageRef.current;
        const slot = el.querySelector<HTMLElement>(`[data-pdf-slot="${page}"]`);
        if (prefs.layout === 'scroll' && !reflow && slot && !resizeAnchor.current) {
          const box = slot.getBoundingClientRect();
          const delta = el.getBoundingClientRect().top + previousHeight * .3 - box.top;
          resizeAnchor.current = { page, fraction: Math.min(1, Math.max(0, delta / Math.max(1, box.height))) };
        }
        previousWidth = el.clientWidth;
        previousHeight = el.clientHeight;
      }
      // The scroller has the same end margins with or without the floating
      // controls. Fit-page uses its content box, so both edges are reachable.
      const css = getComputedStyle(el);
      setViewportSize({
        width: el.clientWidth,
        height: el.clientHeight - parseFloat(css.paddingTop) - parseFloat(css.paddingBottom),
      });
    };
    update();
    const ro = new ResizeObserver(update);
    ro.observe(el);
    return () => ro.disconnect();
  }, [sidePanel, prefs.layout, reflow]);

  // Open the requested edition without prefetching unread pages.
  useEffect(() => {
    let cancelled = false;
    setLoading(true);
    setLoadError(null);

    const lifetime = new AbortController();
    setOutline(undefined);
    outlineRead.current = null;
    const loadingTask = openPdfFile(book);
    loadingTask.onPassword = (submit: (value: string) => void, reason: number) => {
      if (!cancelled) setUnlock({ submit, wrong: reason === pdfjsLib.PasswordResponses.INCORRECT_PASSWORD });
    };
    void loadingTask.promise
      .then(async (doc) => {
        if (cancelled) {
          void loadingTask.destroy();
          return;
        }
        // A null permissions dictionary is unrestricted. A failed check is
        // not permission to copy, including when attaching chapter text.
        const permissions = await doc.getPermissions().catch(() => undefined);
        if (cancelled) return;
        setAllowCopy(permissions === null || permissions?.has(pdfjsLib.PermissionFlag.COPY) === true);
        setPdfDoc(doc);
        setNumPages(doc.numPages);
        const validTarget = initialCfiParam ? pdfSourcePage(initialCfiParam, doc.numPages) : null;
        if (initialCfiParam && !validTarget) {
          setHighlightedCfi(null);
          setFind(null);
          notify('未能核对原页，已按阅读进度打开。');
        }
        const startPage =
          validTarget ??
          extractPdfPageNumber(book.lastReadPosition || '', doc.numPages) ??
          (book.readingPercentage > 0
            ? Math.max(1, Math.min(doc.numPages, Math.round(book.readingPercentage * doc.numPages)))
            : 1);
        // A clamped or percentage-based fallback is not a new reading position.
        // Only a valid, explicit "continue reading" link may save on opening.
        const review = params.get('review') === '1' && !!validTarget;
        if (!validTarget || review) lastSavedPageRef.current = startPage;
        if (review) {
          reviewPosition.current = startPage;
          setReviewOnOpen(startPage);
          setSidePanel('ocr');
        }
        setCurrentPage(startPage);
        setPageInput(String(startPage));
        setLoading(false);

        const pending = readPdfOutline(doc);
        outlineRead.current = { pending, signal: lifetime.signal };
        const parsed = await pending;
        if (!cancelled) setOutline(parsed);
      })
      .catch((err) => {
        if (!cancelled) {
          setLoadError(String(err));
          setLoading(false);
        }
      });

    return () => {
      cancelled = true;
      lifetime.abort();
      void loadingTask.destroy();
    };
  }, [book.bookKey, book.fileSha256]);

  // Only a primary canvas can report a painted page. In scroll mode a
  // nearby canvas may finish first, or disappear before it becomes current.
  const [painted, setPainted] = useState<Map<number, number>>(() => new Map());
  const onPaint = useCallback((page: number, ready: boolean, scale = 1) => {
    setPainted((old) => {
      if (ready ? old.get(page) === scale : !old.has(page)) return old;
      const next = new Map(old);
      if (ready) next.set(page, scale);
      else next.delete(page);
      return next;
    });
  }, []);
  const [readingStarted, setReadingStarted] = useState(false);
  const readablePage = !loading && numPages > 0 && (reflow ? !!reflowText : painted.has(currentPage));
  const lastReadable = useRef(0);
  const lastSavedPageRef = useRef<number>(0);
  const currentPageRef = useRef<number>(1);
  const numPagesRef = useRef<number>(0);
  currentPageRef.current = currentPage;
  numPagesRef.current = numPages;

  useResolvedProgress(bookKey, (cfi) => {
    const page = extractPdfPageNumber(cfi);
    if (!page || page > numPages) return;
    // A pagehide can land between choosing the cloud location and PDF.js
    // finishing its paint. The old canvas no longer represents a pending edit.
    lastReadable.current = 0;
    lastSavedPageRef.current = page;
    goToPage(page);
  }, !loading && numPages > 0);

  const flushProgress = useCallback(
    (page: number, total: number) => {
      if (!bookKey || total <= 0 || page < 1 || page === lastSavedPageRef.current) return;
      lastSavedPageRef.current = page;
      const cfi = encodePdfPageCfi(page);
      const pct = Math.max(0, Math.min(1, page / total));
      void api
        .updateProgress(bookKey, {
          fileSha256,
          lastReadPosition: cfi,
          readingPercentage: pct,
          chapterTitle: `第 ${page} 页`,
        })
        .catch(() => {
          if (lastSavedPageRef.current === page) lastSavedPageRef.current = 0;
        });
    },
    [bookKey, fileSha256],
  );

  // A late canvas render must not replace a page number being typed.
  useEffect(() => { setPageInput(String(currentPage)); }, [currentPage]);

  // Debounced progress save on page change
  useEffect(() => {
    if (numPages <= 0 || loading) return;
    if (!readablePage) return;
    // Visiting a flagged page from settings must not replace the reading
    // position. Resume normal progress updates after a real page change.
    if (reviewOnOpen || currentPage === reviewPosition.current) return;
    reviewPosition.current = null;
    lastReadable.current = currentPage;
    setReadingStarted(true);
    outbox.markPosition(bookKey, {
      fileSha256, lastReadPosition: encodePdfPageCfi(currentPage), readingPercentage: currentPage / numPages,
    }, { accepts: (cfi) => (extractPdfPageNumber(cfi) ?? Infinity) <= numPages });
    if (!navigator.onLine) {
      flushProgress(currentPage, numPages);
      return;
    }
    const timer = window.setTimeout(() => {
      flushProgress(currentPage, numPages);
    }, 600);
    return () => window.clearTimeout(timer);
  }, [currentPage, numPages, loading, readablePage, flushProgress, reviewOnOpen]);

  const recordActivity = useReadingClock(
    bookKey,
    readingStarted,
    () => flushProgress(lastReadable.current, numPagesRef.current),
    narrating,
    fileSha256,
  );

  const goToPage = useCallback(
    (target: number) => {
      if (numPages <= 0 || document.querySelector('dialog[data-pdf-review][open]')) return;
      releaseAnchor();
      const clamped = Math.max(1, Math.min(numPages, Math.floor(target)));
      setCurrentPage(clamped);
      if (viewportRef.current && prefs.layout !== 'scroll') viewportRef.current.scrollTo(0, 0);
      if (
        innerWidth <= 720 &&
        ['toc', 'search', 'notes'].includes(sidePanel)
      )
        setSidePanel('none');
      setTextSelection(null);
      if (prefs.layout === 'scroll') {
        const el = viewportRef.current?.querySelector(`[data-pdf-slot="${clamped}"]`);
        el?.scrollIntoView({ behavior: 'auto', block: 'start' });
      }
    },
    [numPages, prefs.layout, sidePanel, releaseAnchor],
  );

  // Only deliberate jumps enter the book's history. Paging, scrolling and
  // a remote restore leave the browser stack and the return target alone.
  const here = { page: currentPage, match: find?.page === currentPage ? find : null };
  function jumpToPage(page: number, match: PdfFind | null = null) {
    if (page < 1 || page > numPages) return;
    if (page !== currentPage || match?.offset !== here.match?.offset || match?.text !== here.match?.text) {
      setBack((stops) => [...stops.slice(-99), here]);
      setForward([]);
    }
    setFind(match);
    goToPage(page);
  }
  function openThoughtReference(target: CloudBook, passage: NoteReference) {
    if (target.format.toLowerCase() !== 'pdf') return setSource({ book: target, passage });
    // The main PDF is already open. Changing only its route would leave the
    // old page visible; use the same jump history as a book note.
    const page = pdfSourcePage(passage.cfi, numPages);
    if (target.bookKey !== bookKey || target.fileSha256 !== fileSha256 || !page) {
      notify('原件版本或页码已变化，请重新打开本书。');
      return;
    }
    setReflow(false);
    setReference(undefined);
    setSidePanel('none');
    setHighlightedCfi(passage.cfi);
    jumpToPage(page);
  }
  function traverse(direction: 'back' | 'forward') {
    const backwards = direction === 'back';
    const target = (backwards ? back : forward).at(-1);
    if (!target) return;
    (backwards ? setBack : setForward)((stops) => stops.slice(0, -1));
    (backwards ? setForward : setBack)((stops) => [...stops, here]);
    setFind(target.match);
    goToPage(target.page);
  }

  const spread = !reflow && prefs.layout === 'double';
  const previous = pdfStep(currentPage, numPages, -1, spread, prefs.coverSingle);
  const next = pdfStep(currentPage, numPages, 1, spread, prefs.coverSingle);
  const stepPage = useCallback((delta: number) => {
    const target = delta < 0 ? previous : next;
    if (target !== currentPage) goToPage(target);
  }, [currentPage, previous, next, goToPage]);

  const chapters = outline ?? [];
  const chapterHint = useMemo(() => {
    if (sidePanel !== 'ai' || !numPages || currentPage > numPages) return '';
    if (!allowCopy) return '此 PDF 未授予复制权限，无法附上章节文字。';
    if (outline === undefined) return '正在读取 PDF 目录…';
    return '「本章」 · ' + pdfChapterRange(outline, currentPage, numPages).description;
  }, [sidePanel, numPages, allowCopy, outline, currentPage]);

  async function chapterText(origin?: { currentCfi?: string }) {
    const source = outlineRead.current;
    const page = origin ? extractPdfPageNumber(origin.currentCfi ?? '') : currentPage;
    if (!allowCopy || !source || !page || page > numPages) return '';
    const range = pdfChapterRange(await source.pending, page, numPages);
    const result = await readPdfChapter(range, readPage, source.signal);
    if (result.issue) notify(result.issue);
    return result.text;
  }

  const zoom = prefs.fit === 'manual' ? prefs.zoom : painted.get(currentPage) ?? 1;
  // Keyboard shortcuts
  useEffect(() => {
    const onKey = (e: KeyboardEvent) => {
      if (covered || draftRegion || unlock || source || regionMode || textSelection || shareQuote ||
          pdfShortcutBlocked(e) || hasPdfSelection(viewportRef.current)) return;
      if (e.key === 'ArrowRight' || e.key === 'PageDown') {
        e.preventDefault();
        stepPage(e.key === 'ArrowRight' && prefs.rtl ? -1 : 1);
      } else if (e.key === 'ArrowLeft' || e.key === 'PageUp') {
        e.preventDefault();
        stepPage(e.key === 'ArrowLeft' && prefs.rtl ? 1 : -1);
      } else if (e.key === '+' || e.key === '=') {
        e.preventDefault();
        if (zoom < 3) updatePrefs(manualPdfZoom(zoom, 0.1));
      } else if (e.key === '-') {
        e.preventDefault();
        if (zoom > 0.1) updatePrefs(manualPdfZoom(zoom, -0.1));
      }
    };
    window.addEventListener('keydown', onKey);
    return () => window.removeEventListener('keydown', onKey);
  }, [stepPage, zoom, prefs.rtl, updatePrefs, source, covered, draftRegion, unlock, regionMode, textSelection, shareQuote]);

  // The slot remains mounted when its canvas is released so a distant page
  // can be reached directly from a bookmark without loading every page.
  const slotHeights = useRef(new Map<number, number>());
  // Continuous scroll visible-page tracker
  React.useLayoutEffect(() => {
    if (reflow || prefs.layout !== 'scroll' || !viewportRef.current || numPages <= 0) {
      releaseAnchor();
      return;
    }
    const root = viewportRef.current;
    const slots = root.querySelectorAll<HTMLElement>('[data-pdf-slot]');
    const near = new IntersectionObserver(
      (entries) => {
        setNearPages((previous) => {
          const next = new Set(previous);
          for (const entry of entries) {
            const n = Number((entry.target as HTMLElement).dataset.pdfSlot);
            if (entry.isIntersecting) next.add(n);
            else next.delete(n);
          }
          return next;
        });
      },
      { root, rootMargin: '450px 0px' },
    );
    const active = new IntersectionObserver(
      (entries) => {
        if (resizeAnchor.current || document.querySelector('dialog[data-pdf-review][open]')) return;
        for (const entry of entries)
          if (entry.isIntersecting) setCurrentPage(Number((entry.target as HTMLElement).dataset.pdfSlot));
      },
      {
        root,
        rootMargin: `-${Math.floor(root.clientHeight * 0.25)}px 0px -${Math.floor(root.clientHeight * 0.68)}px`,
      },
    );
    const restore = () => {
      const anchor = resizeAnchor.current;
      if (!anchor) return;
      const box = slots[anchor.page - 1]?.getBoundingClientRect();
      if (box) root.scrollTop += box.top + box.height * anchor.fraction -
        (root.getBoundingClientRect().top + root.clientHeight * .3);
    };
    const resize = new ResizeObserver((entries) => {
      for (const entry of entries)
        if (entry.target.firstChild)
          slotHeights.current.set(
            Number((entry.target as HTMLElement).dataset.pdfSlot),
            entry.contentRect.height,
          );
      restore();
    });
    slots.forEach((el) => {
      near.observe(el);
      active.observe(el);
      resize.observe(el);
    });
    if (resizeAnchor.current) restore();
    else slots[currentPageRef.current - 1]?.scrollIntoView({ block: 'start' });
    const inputs = ['wheel', 'pointerdown', 'touchstart', 'keydown'];
    for (const event of inputs) root.addEventListener(event, releaseAnchor, { passive: true });
    return () => {
      for (const event of inputs) root.removeEventListener(event, releaseAnchor);
      near.disconnect();
      active.disconnect();
      resize.disconnect();
    };
  }, [prefs.layout, numPages, pdfDoc, reflow, viewportSize.width, viewportSize.height, releaseAnchor]);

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
      const sel = decodePdfSelectionAnchor(n.cfi, numPages);
      if (sel) {
        for (let p = sel.startPage; p <= Math.min(sel.endPage, numPages); p++) {
          const list = texts.get(p) ?? [];
          list.push(n);
          texts.set(p, list);
        }
      }
    }
    return { regions, texts };
  }, [notes, numPages]);

  const findBookmark = useCallback((rows: CloudNote[]) => {
    const targetCfi = encodePdfPageCfi(currentPage);
    return rows.find(
      (n) => n.type === 'bookmark' && !n.isDeleted && (n.cfi === targetCfi || decodePdfPageCfi(n.cfi) === currentPage),
    );
  }, [currentPage]);
  const currentPageBookmark = useMemo(() => findBookmark(notes), [findBookmark, notes]);
  const [savingBookmark, setSavingBookmark] = useState(false);
  const locateBookmark = useCallback(async () => {
    if (notesQuery.isSuccess) return currentPageBookmark;
    const verified = await notesQuery.refetch({ throwOnError: true });
    if (!verified.data) throw Error('尚未核对书签');
    return findBookmark(verified.data.notes);
  }, [findBookmark, currentPageBookmark, notesQuery.isSuccess, notesQuery.refetch]);
  const recoverBookmark = async (n: CloudNote, recovered: number) => {
    try {
      const current = await api.getBook(bookKey);
      if (current.fileSha256 !== book.fileSha256 ||
          recoverPdfBookmark(current, n, numPages) !== recovered) throw Error();
      await api.updateNote(n.noteKey, { bookKey, color: String(recovered), fileSha256 }, n.serverSeq, notes);
      void queryClient.invalidateQueries({ queryKey: ['bookNotes', bookKey] });
    } catch {
      notify('暂时无法核对原件和页数，请重新打开本书。');
    }
  };
  const toggleBookmark = async () => {
    if (loading || savingBookmark || !pdfDoc || !notesQuery.isSuccess || currentPage < 1 || currentPage > numPages) return;
    setSavingBookmark(true);
    try {
      if (currentPageBookmark) {
        await api.deleteNote(currentPageBookmark.noteKey, currentPageBookmark.serverSeq, notes);
      } else {
        await api.createNote(bookKey, {
          fileSha256,
          type: 'bookmark',
          cfi: encodePdfPageCfi(currentPage),
          content: `第 ${currentPage} 页`,
          chapter: `第 ${currentPage} 页`,
          color: String(currentPage / numPages),
        });
      }
      bookMenu.showReceipt(currentPageBookmark ? '已移除书签' : '已添加书签');
      await queryClient.invalidateQueries({ queryKey: ['bookNotes', bookKey] });
    } catch {
      notify('未能确认书签变更，请核对云端书签后重试。');
    } finally {
      setSavingBookmark(false);
    }
  };

  const handleCreateTextHighlight = async (textSelection: PdfTextSelectionPopup, color: string, automatic = false) => {
    if (automatic && !notesQuery.isSuccess) throw Error('尚未核对已有笔记');
    if (automatic && notes.some((n) => !n.isDeleted && n.type !== 'bookmark' && n.cfi === textSelection.cfi)) return;
    await api.createNote(
      bookKey,
      {
        fileSha256,
        type: markType,
        cfi: textSelection.cfi,
        content: textSelection.text,
        chapter: selectionChapter(textSelection),
        color,
      },
      notes,
    );
    marks.rememberColor(color);
    if (!automatic) closeSelection();
    void queryClient.invalidateQueries({ queryKey: ['bookNotes', bookKey] });
  };

  const handleSaveDraftRegion = async () => {
    if (!draftRegion) return;
    const cfi = encodePdfRegionAnchor(draftRegion);
    const caption = draftRegionCaption.trim() || `区域批注 · 第 ${draftRegion.pageNumber} 页`;
    try {
      await api.createNote(bookKey, {
        fileSha256,
        type: draftRegionNote.trim() ? 'thought' : 'highlight',
        cfi,
        content: caption,
        chapter,
        color: draftRegionColor ?? marks.color,
        readerNote: draftRegionNote.trim() || undefined,
      });
    } catch {
      setFailedRegion(draftRegion);
      return;
    }
    if (draftRegionColor) marks.rememberColor(draftRegionColor);
    setDraftRegion(null);
    clearRegionNote();
    setHighlightedCfi(cfi);
    void queryClient.invalidateQueries({ queryKey: ['bookNotes', bookKey] });
  };

  // In-PDF text search
  const runSearch = async (retry = false) => {
    const q = searchQuery.trim();
    if (!q || !pdfDoc || corrections.isPending) return;
    submittedQuery.current = q;
    refreshSearch.current = false;
    const runId = ++searchAbortRef.current;
    const active = () => searchAbortRef.current === runId;
    setSearching(true);
    // Drafts and previews do not replace the current reading target.
    if (!retry) {
      setSearch(emptySearch);
      setShownMatches(matchBatch);
      setPreviewHit(undefined);
    }
    // PDF.js caches rejected getPage promises. If a failed page still
    // rejects, reopen the same edition once without moving the reader.
    let fresh: ReturnType<typeof openPdfFile> | undefined;
    const sourceText = async (page: number) => {
      try {
        return await nativeText(page);
      } catch (error) {
        if (!retry || !active()) throw error;
        fresh ??= openPdfFile(book);
        const doc = await fresh.promise;
        return pdfText(await readPdfText(doc, page));
      }
    };
    const read = async (page: number) => (await readPage(page, sourceText)).search;
    try {
      await scanPdf(q, pdfDoc.numPages, read, active, setSearch, retry ? search : undefined);
    } finally {
      if (fresh) void fresh.destroy();
      if (active()) setSearching(false);
    }
  };
  useEffect(() => {
    // A long run invalidates the search each page. Wait for a pause or the
    // end instead of rescanning the entire book after every single page.
    if (refreshSearch.current && sidePanel === 'search' && !batch.progress &&
        submittedQuery.current === searchQuery.trim()) void runSearch();
  }, [textRevision, sidePanel, batch.progress, corrections.isPending, pdfDoc]);

  const activeChapter = useMemo(() => sidePanel !== 'toc' ? undefined : chapters.reduce<(typeof chapters)[number] | undefined>(
    (current, row) => row.item.pageNumber && row.item.pageNumber <= currentPage &&
        row.item.pageNumber > (current?.item.pageNumber ?? 0) ? row : current,
    undefined,
  ), [chapters, currentPage, sidePanel]);

  const panelTool = (id: PdfSidePanel) => () => {
    setRegionMode(false);
    setAiQuote(null);
    setSidePanel((p) => (p === id ? 'none' : id));
  };
  const zoomBy = (delta: number) => updatePrefs(manualPdfZoom(zoom, delta));
  const openContents = (tab: 'toc' | 'thumbs') => {
    if (sidePanel === 'toc' && (tab === 'toc' || tab === contentsTab)) return setSidePanel('none');
    setContentsTab(tab);
    if (sidePanel !== 'toc') panelTool('toc')();
  };
  const tools = {
    compare: picker.compare,
    zoomOut: () => zoomBy(-0.1),
    fit: () => updatePrefs({ fit: prefs.fit === 'fit-width' ? 'fit-page' : 'fit-width' }),
    zoomIn: () => zoomBy(0.1),
    layout: () => updatePrefs({
      layout: prefs.layout === 'single' ? 'double' : prefs.layout === 'double' ? 'scroll' : 'single',
    }),
    rotate: () => updatePrefs({ rotation: (prefs.rotation + 90) % 360 }),
    filter: () => updatePrefs({
      tone: prefs.tone === 'normal' ? 'sepia' : prefs.tone === 'sepia' ? 'dark' : prefs.tone === 'dark' ? 'theme' : 'normal',
    }),
    region: () => {
      setReflow(false);
      setRegionMode((v) => !v);
      setTextSelection(null);
    },
    bookmark: toggleBookmark,
    tts: () => {
      setRegionMode(false);
      setShowTts(!showTts);
      setSpeechStart(undefined);
      setSpeech(null);
    },
    ocr: panelTool('ocr'),
    display: panelTool('display'),
    ai: panelTool('ai'),
    toc: () => openContents('toc'),
    thumbs: () => openContents('thumbs'),
    search: panelTool('search'),
    notes: panelTool('notes'),
  };
  const alert = useReadingAlert();
  const { alert: replyAlert, focus: replyFocus, initialSession, readingVisit } = useReaderTurns(bookKey, sidePanel, notes,
    () => { setAiQuote(null); setSidePanel('ai'); },
    note => {
      setThoughtAnchor({ cfi: note.cfi, quote: note.content, chapter: note.chapter });
      setSidePanel('thought');
    }, readingStarted ? exit.chat : undefined, fileSha256);
  const toolbar = { replyAlert, actions: tools, region: regionMode, speech: showTts, panel: sidePanel };
  const bookMenu = useReaderBookMenu(
    numPages ? { ...book, lastReadPosition: encodePdfPageCfi(currentPage), readingPercentage: currentPage / numPages } : book,
    () => setSidePanel('notes'),
    pdfDoc && !loading && numPages ? {
      locate: locateBookmark,
      change: toggleBookmark,
      busy: savingBookmark,
    } : undefined,
  );
  const closeLayer = useReaderBack(
    bookMenu.dismiss,
    picker.choosing && picker.close,
    external && (() => setExternal(undefined)),
    source && (() => referenceBack.current?.()),
    shareQuote && (() => setShareQuote(null)),
    draftRegion && (() => setDraftRegion(null)),
    textSelection && (() => {
      if (!selectionBack.current?.()) closeSelection();
    }),
    regionMode && (() => setRegionMode(false)),
    requestedPanel !== 'none' && closePanel,
    showTts && (() => ttsBack.current?.()),
    reference && (() => parallelBack.current ? parallelBack.current() : setReference(undefined)),
    reflow && (() => setReflow(false)),
  );

  const chrome = useReaderChrome({
    blocked: !!(bookMenu.dismiss || alert.open || sidePanel !== 'none' || regionMode || draftRegion ||
      source || shareQuote || external || unlock || textSelection || loading),
  });
  const hideBars = !chrome.visible;
  const theme = usePdfPaper(prefs.tone === 'theme', tokens.paper, tokens.ink);
  const { native, onDrafts } = useNativeReader({
    format: 'pdf', title: book.title,
    subtitle: `PDF · 第 ${currentPage} / ${numPages} 页 (${Math.round(currentPage / Math.max(1, numPages) * 100)}%)`,
    visible: !hideBars, busy: loading,
    progress: numPages > 1 ? (currentPage - 1) / (numPages - 1) : 0,
    page: currentPage, pages: numPages, canBack: !!back.length, canForward: !!forward.length,
    active: [
      !!currentPageBookmark && 'bookmark', prefs.layout !== 'single' && 'layout',
      prefs.fit === 'fit-page' && 'fit', !!prefs.rotation && 'rotate', prefs.tone !== 'normal' && 'filter',
    ].filter((id) => id !== false),
    webLayer: !!reference || picker.choosing || !pdfDoc || !readingStarted || !!unlock || !!loadError || sidePanel !== 'none' ||
      !!(bookMenu.layer || external || source || shareQuote || textSelection || draftRegion ||
         regionMode || renderSpeechBar || reflow || previewHit || staged),
    activity: recordActivity, leave: exit.leave, history: traverse,
    prev: () => stepPage(-1), next: () => stepPage(1),
    seek: (value) => jumpToPage(1 + Math.round(value * (numPages - 1))), tools: { ...tools, more: bookMenu.open },
  });

  const showArrows = !!pdfDoc && !native && !reflow && prefs.layout !== 'scroll' &&
    !regionMode && !draftRegion && !covered && !unlock && !loadError && !source;
  const arrows = usePdfArrows(viewportRef, visiblePages, showArrows);
  const turn = (delta: number) => {
    if (textSelection || hasPdfSelection(viewportRef.current)) return closeSelection();
    if (activeSelection.current) return activeSelection.current();
    if (!bookMenu.dismiss && !alert.open && !document.querySelector('dialog[open]')) stepPage(delta);
  };
  usePdfWheel(viewportRef, showArrows && !textSelection && !bookMenu.dismiss && !alert.open && !external && !shareQuote, spread, stepPage, !!reference);
  const pageWidthForLayout =
    prefs.layout === 'double' && visiblePages.length > 1
      ? Math.floor((viewportSize.width - 48) / 2) + 32
      : viewportSize.width;

  return (
    <div className="relative flex h-full flex-col overflow-hidden min-[640px]:landscape:flex-row min-[900px]:flex-row">
    <div
      className="anx-pdf relative flex min-h-0 min-w-0 flex-1 flex-col overflow-hidden"
      data-reader-paper={prefs.tone === 'theme' ? tokens.paper : !reflow && prefs.tone === 'dark' ? '#232323' : undefined}
      style={{
        backgroundColor: 'var(--anx-surface)',
        color: 'var(--anx-on-surface)',
      }}
    >
      {theme.definition}
      {bookMenu.layer}
      {external && (
        <ReferenceDialog title="打开外部链接？" onClose={() => setExternal(undefined)} guardReaderTouch>
          <p className="my-3 break-all">{external}</p>
          <a className="rounded-xl border p-3 text-center" href={external} rel="noopener noreferrer"
            target="_blank" onClick={event => { nativeExternalLink(event); setExternal(undefined); }}>在新标签页打开</a>
        </ReferenceDialog>
      )}
      <div
        className={'anx-pdf-body relative flex min-h-0 flex-1 overflow-hidden' + (chatPanel.vertical ? ' flex-col' : '')}
        inert={!!draftRegion}
      >
        <div
          ref={bookPaneRef}
          className="anx-pdf-book relative flex min-h-0 min-w-0 flex-1 flex-col"
          {...chrome.rootProps}
          style={{ backgroundColor: theme.filter ? tokens.paper : undefined }}
          data-region-mode={regionMode || undefined}
          inert={covered}
        >
          {!native && !unlock && chrome.reveal}
          <div className="anx-pdf-top absolute inset-x-0 top-0 z-20" hidden={native || hideBars || !!unlock}
            {...chrome.toolbarProps} onClickCapture={textSelection ? closeSelection : undefined}>
            <PdfToolbar {...toolbar} title={book.title} page={currentPage} total={numPages} exit={exit}
              history={{ back: !!back.length, forward: !!forward.length, go: traverse }} more={bookMenu.button} />
          </div>
          {showArrows && (
            <PageArrows sizes={arrows} label="页边 · " rtl={prefs.rtl}
              previousDisabled={previous === currentPage} nextDisabled={next === currentPage}
              onPrevious={() => turn(-1)} onNext={() => turn(1)} />
          )}
          {!hideBars && !regionMode && !draftRegion && sidePanel !== 'thought' && !loading && !loadError && (
            <div className="anx-pdf-notices">
              <AnnotationDrafts
                book={book}
                onPresenceChange={onDrafts}
                onRegion={(cfi) => {
                  const region = decodePdfRegionAnchor(cfi, numPages);
                  if (!region) return;
                  setRegionMode(false);
                  setTextSelection(null);
                  setDraftRegion(region);
                }}
                onThought={(anchor) => {
                  setRegionMode(false);
                  setTextSelection(null);
                  setThoughtAnchor(anchor);
                  setSidePanel('thought');
                }}
              />
              {staged && (
                <button type="button" className="w-full bg-[var(--anx-surface)] p-1 text-xs" onClick={() => setStaged(false)}>
                  已暂存选文，可在对话中添加引用。刷新页面后清空。 ×
                </button>
              )}
            </div>
          )}
          <div
            ref={viewportRef}
            data-pdf-viewport=""
            tabIndex={reference ? -1 : undefined}
            data-unlock={unlock ? 'true' : undefined}
            onCopy={(e) => {
              if (!allowCopy) return e.preventDefault();
              // OCR selections use PDF rectangles and have no browser Range.
              // Keep keyboard copy consistent with the menu's copy action.
              if (textSelection && decodePdfRegionAnchor(textSelection.cfi) &&
                  window.getSelection()?.isCollapsed && e.target instanceof Element &&
                  !e.target.closest('input,textarea,[contenteditable="true"]')) {
                e.preventDefault();
                e.clipboardData.setData('text/plain', textSelection.text);
              }
            }}
            onPointerDown={(e) => {
              if (e.target instanceof Element && !e.target.closest('button, [data-pdf-selection]'))
                activeSelection.current?.();
            }}
            className="anx-pdf-viewport relative min-h-0 min-w-0 flex-1 overflow-auto px-4"
            style={{
              backgroundColor: theme.filter ? tokens.paper : 'var(--anx-surface)',
              color: theme.filter ? tokens.ink : undefined,
              overflowX: prefs.layout === 'scroll' && prefs.lock ? 'hidden' : 'auto',
            }}
          >
            {unlock ? (
              <form
                className="anx-panel mx-auto max-w-sm p-5 space-y-3"
                onSubmit={(e) => {
                  e.preventDefault();
                  const input = e.currentTarget.elements.namedItem('password') as HTMLInputElement;
                  const value = input.value;
                  input.value = '';
                  setUnlock(undefined);
                  unlock.submit(value);
                }}
              >
                <label className="block">
                  PDF 密码
                  <input
                    className="mt-2 block w-full rounded border p-2"
                    autoFocus
                    autoComplete="off"
                    name="password"
                    type="password"
                    required
                  />
                </label>
                {unlock.wrong && <p role="alert">密码不正确，请重试。</p>}
                <p className="text-sm opacity-70">
                  密码仅用于本次在浏览器打开文件。服务器无法为加密页面生成预览或识别文字。
                </p>
                <div className="flex justify-end gap-3">
                  <button type="button" onClick={exit.leave}>
                    取消
                  </button>
                  <button className="rounded border px-3 py-2" type="submit">
                    打开 PDF
                  </button>
                </div>
              </form>
            ) : loading ? (
              <div className="flex h-full items-center justify-center text-[14px] opacity-70">
                正在打开 PDF…
              </div>
            ) : loadError ? (
              <div className="flex h-full flex-col items-center justify-center gap-3 text-center">
                <div className="font-semibold text-red-600">PDF 加载失败</div>
                <div className="max-w-md text-[13px] opacity-75">{loadError}</div>
              </div>
            ) : reflow ? (
              <article className="mx-auto max-w-2xl space-y-3">
                <button onClick={() => setReflow(false)} className="rounded border p-2 text-sm">
                  返回原页
                </button>
                <p
                  className="whitespace-pre-wrap break-words leading-loose"
                  style={{ fontSize: prefs.textSize }}
                >
                  {waitingForMachine(currentPage) ? '正在读取识别文字…' : reflowText || '此页暂无完整文字，请先识别整页。'}
                </p>
              </article>
            ) : pdfDoc ? (
              <div
                className={
                  prefs.layout === 'double'
                    ? 'mx-auto flex w-max min-w-full items-start justify-center gap-4'
                    : 'mx-auto flex w-max min-w-full flex-col items-center gap-5'
                }
              >
                {visiblePages.map((pNum) => {
                  const slotHeight = slotHeights.current.get(pNum) ?? Math.max(100, viewportSize.width * 1.35);
                  const visible = prefs.layout !== 'scroll' || nearPages.has(pNum) || currentPage === pNum || dragPage === pNum;
                  return (
                    <div
                      key={pNum}
                      data-pdf-slot={pNum}
                      className="shrink-0"
                      style={visible ? undefined : { width: '100%', height: slotHeight }}
                    >
                      {visible && (
                        <PdfPageCanvas
                          initialSlotHeight={prefs.layout === 'scroll' ? slotHeight : undefined}
                          onPaint={onPaint}
                          key={`${pNum}-${prefs.rotation}`}
                          doc={pdfDoc}
                          pageNumber={pNum}
                          containerWidth={pageWidthForLayout}
                          containerHeight={viewportSize.height}
                          fit={prefs.fit}
                          zoom={prefs.zoom}
                          rotation={prefs.rotation}
                          tone={prefs.tone}
                          themeFilter={theme.filter}
                          crop={prefs}
                          edit={edits.get(pNum)?.data}
                          machine={effectiveMachine(pNum)}
                          pendingOcr={waitingForMachine(pNum)}
                          sourceRevision={pageRevision(pNum)}
                          ocrSelection={textSelection?.cfi}
                          parityMargins={parityMargins.current}
                          regionMode={regionMode}
                          pageRegionNotes={notesByPage.regions.get(pNum) ?? []}
                          pageTextNotes={notesByPage.texts.get(pNum) ?? []}
                          speech={speech}
                          highlightedCfi={highlightedCfi}
                          focusedMatch={find?.page === pNum ? find : undefined}
                          onLink={async ({ dest, url }) => {
                            if (url) return setExternal(url);
                            const page = await resolveOutlineDestPage(pdfDoc, dest);
                            if (page && currentPageRef.current === currentPage) jumpToPage(page);
                          }}
                          searchHighlightQuery={
                            find?.page === pNum ? find.text : sidePanel === 'search' ? searchQuery : ''
                          }
                          onTextSelected={selectText}
                          onRegionDrawn={(box) => {
                            setRegionMode(false);
                            setDraftRegion(box);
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
                      )}
                    </div>
                  );
                })}
              </div>
            ) : null}

            {textSelection && (
              <PdfSelectionMenu
                key={JSON.stringify([textSelection.cfi, textSelection.text, textSelection.gesture])}
                fileSha256={book.fileSha256}
                bookKey={bookKey}
                pane={bookPaneRef}
                selection={textSelection}
                marks={marks}
                labels={appearance.showActionLabels}
                allowCopy={allowCopy}
                backRef={selectionBack}
                close={closeSelection}
                mark={handleCreateTextHighlight}
                thought={(textSelection) => {
                  setThoughtAnchor({
                    cfi: textSelection.cfi,
                    quote: textSelection.text,
                    chapter: selectionChapter(textSelection),
                  });
                  setSidePanel('thought');
                  closeSelection();
                }}
                ask={({ text, cfi, pageNumber }) => {
                  setAiQuote({ text, cfi, pageNumber });
                  setSidePanel('ai');
                  closeSelection();
                }}
                stage={(textSelection) => {
                  stagePassage(notePassage(book, {
                    cfi: textSelection.cfi,
                    content: textSelection.text,
                    chapter: selectionChapter(textSelection),
                  }));
                  setStaged(true);
                  closeSelection();
                }}
                narrate={(offset) => {
                  setSpeechStart(offset);
                  closeSelection();
                  goToPage(textSelection.pageNumber);
                  setShowTts(true);
                }}
                share={(textSelection) => {
                  setShareQuote(textSelection);
                  closeSelection();
                }}
              />
            )}
          </div>

          {/* Bottom Page Navigation Bar */}
          <footer
            {...chrome.toolbarProps}
            hidden={native || (hideBars && !regionMode) || !pdfDoc}
            className="anx-pdf-footer absolute inset-x-0 bottom-0 z-20 flex items-center gap-3 border-t px-4"
            style={{
              backgroundColor: 'var(--anx-surface-container)',
              borderColor: 'var(--anx-outline-variant)',
            }}
          >
            <button
              type="button"
              disabled={regionMode || (prefs.rtl ? next : previous) === currentPage}
              onClick={() => turn(prefs.rtl ? 1 : -1)}
              className="flex h-8 w-8 items-center justify-center rounded-lg hover:opacity-80 disabled:opacity-35"
              title={prefs.rtl ? '下一页' : '上一页'}
            >
              <ChevronLeft size={18} />
            </button>

            {regionMode ? (
              <div className="flex min-w-0 flex-1 items-center justify-center gap-3 text-xs">
                <span role="status">拖动框选批注区域</span>
                <button className="rounded-lg border px-3 py-2" onClick={() => setRegionMode(false)}>
                  取消框选
                </button>
              </div>
            ) : (
              <>
                <input
                  type="range"
                  min={1}
                  max={Math.max(1, numPages)}
                  value={currentPage}
                  onChange={(e) => goToPage(Number(e.target.value))}
                  className="min-w-0 flex-1 accent-[var(--anx-primary)]"
                  aria-label="PDF 页码进度条"
                />

                <form
                  onSubmit={(e) => {
                    e.preventDefault();
                    const parsed = Number(pageInput);
                    if (Number.isSafeInteger(parsed) && parsed >= 1 && parsed <= numPages) jumpToPage(parsed);
                    else notify(`请输入 1 至 ${numPages} 之间的整数页码。`);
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
                    inputMode="numeric"
                  />
                  <span className="whitespace-nowrap opacity-70">/ {numPages || '…'}</span>
                </form>
              </>
            )}

            <button
              type="button"
              disabled={regionMode || (prefs.rtl ? previous : next) === currentPage}
              onClick={() => turn(prefs.rtl ? -1 : 1)}
              className="flex h-8 w-8 items-center justify-center rounded-lg hover:opacity-80 disabled:opacity-35"
              title={prefs.rtl ? '上一页' : '下一页'}
            >
              <ChevronRight size={18} />
            </button>
            {!regionMode && !reflow && (
              <PdfZoomControls fit={prefs.fit} zoom={zoom} change={updatePrefs} />
            )}
          </footer>
          {renderSpeechBar && (
            <PdfTtsControl
              bookKey={bookKey}
              closing={!showTts}
              key={speechStart ?? -1}
              backRef={ttsBack}
              narrating={narrating}
              page={currentPage}
              total={numPages}
              goToPage={goToPage}
              readPage={readPage}
              onHighlight={setSpeech}
              initialOffset={speechStart}
              textRevision={corrections.isPending ? undefined : pageRevision(currentPage)}
              onClose={() => {
                setShowTts(false);
                setSpeech(null);
              }}
            />
          )}
        </div>

        {/* Right Side Panel */}
        {overlay.backdrop}
        {sidePanel !== 'none' && (
          <aside
            {...overlay.props}
            data-chat-layout={sidePanel === 'ai' ? chatPanel.layout : undefined}
            className={'anx-pdf-panel ' + (sidePanel === 'ai' ? chatPanel.className : 'flex min-h-0 min-w-0 w-80 shrink-0 flex-col overflow-hidden border-l sm:w-96')}
            style={{
              ...(sidePanel === 'ai' && !overlay.sheet ? chatPanel.style : {}),
              backgroundColor: 'var(--anx-surface-container)',
              borderColor: 'var(--anx-outline-variant)',
            }}
          >
            {sidePanel === 'ai' && chapterHint && (
              <p className="max-h-[20%] shrink-0 overflow-auto px-3 py-1 text-xs [overflow-wrap:anywhere]">
                {chapterHint}
              </p>
            )}
            {sidePanel === 'ai' ? (
              <InBookAiPanel
                focusTurn={replyFocus}
                readingVisit={readingVisit}
                initialSession={initialSession}
                pdfPageCount={pdfDoc?.numPages}
                capturePage={allowCopy && pdfDoc
                  ? (signal) => capturePdfPage(pdfDoc, currentPage, prefs.rotation, signal)
                  : undefined}
                format={book.format}
                fileSha256={book.fileSha256}
                key={bookKey}
                bookKey={bookKey}
                bookTitle={book.title}
                chapterTitle={`第 ${currentPage} 页`}
                currentCfi={encodePdfPageCfi(currentPage)}
                initialQuotes={searchQuotes}
                initialQuote={aiQuote?.text}
                initialQuoteCfi={aiQuote?.cfi}
                initialQuoteChapter={aiQuote ? selectionChapter(aiQuote) : undefined}
                initialQuotePosition={aiQuote ? encodePdfPageCfi(aiQuote.pageNumber) : undefined}
                onQuoteReady={() => { setAiQuote(null); setSearchQuotes(undefined); }}
                getChapterText={(_, origin) => chapterText(origin)}
                onJumpToLocator={(locator) => {
                  const target = pdfSourcePage(locator, numPages);
                  if (target) {
                    setHighlightedCfi(locator);
                    jumpToPage(target);
                  } else notify('原件版本或页码已变化，请重新打开本书。');
                }}
                onSaveAsThought={async (p) => {
                  await api.createNote(bookKey, {
                    fileSha256,
                    type: 'thought',
                    isAi: true,
                    cfi: p.cfi || encodePdfPageCfi(currentPage),
                    content: p.content,
                    chapter: p.chapter ?? `第 ${currentPage} 页`,
                    color: '66CCFF',
                    readerNote: p.readerNote,
                  });
                  void queryClient.invalidateQueries({ queryKey: ['bookNotes', bookKey] });
                }}
                onClose={() => setSidePanel('none')}
              />
            ) : sidePanel === 'thought' && thoughtAnchor ? (
              <ThoughtThreadPanel
                key={JSON.stringify([bookKey, thoughtAnchor.cfi, thoughtAnchor.legacyDraftId])}
                bookKey={bookKey}
                version={draftVersion(book)}
                fileSha256={fileSha256}
                bookTitle={book.title}
                onNotes={() => setSidePanel('notes')}
                legacyDraftId={thoughtAnchor.legacyDraftId}
                focusNoteKey={thoughtAnchor.focusNoteKey}
                focusThought={replyFocus?.thoughtId}
                anchorCfi={thoughtAnchor.cfi}
                anchorQuote={thoughtAnchor.quote}
                chapterTitle={thoughtAnchor.chapter}
                notes={notes}
                onClose={closePanel}
                onJumpToCfi={(cfi) => {
                  const targetPage = pdfSourcePage(cfi, numPages);
                  if (targetPage) {
                    if (overlay.active) setSidePanel('none');
                    setHighlightedCfi(cfi);
                    jumpToPage(targetPage);
                  }
                }}
                onOpenReference={openThoughtReference}
                onUpdateThought={onUpdateThought}
                onDeleteThought={onDeleteThought}
                onResolveConflict={onResolveConflict}
              />
            ) : (
              <>
                <div
                  className="flex shrink-0 items-center justify-between border-b px-4 py-2"
                  style={{ borderColor: 'var(--anx-outline-variant)' }}
                >
                  <span className="font-semibold text-[15px]">
                    {sidePanel === 'ocr'
                      ? '识别与校正'
                      : sidePanel === 'display'
                        ? '阅读设置'
                        : sidePanel === 'toc'
                          ? '目录与书签'
                          : sidePanel === 'search'
                            ? '书内搜索'
                            : '笔记与想法'}
                  </span>
                  <button
                    type="button"
                    aria-label="关闭 PDF 面板"
                    onClick={() => setSidePanel('none')}
                    className="grid size-9 place-items-center rounded-lg opacity-70 hover:opacity-100"
                  >
                    <X size={17} />
                  </button>
                </div>

                <div
                  className={sidePanel === 'notes' || sidePanel === 'search' ? 'flex min-h-0 flex-1 flex-col' :
                    sidePanel === 'toc' ? 'flex min-h-0 flex-1 flex-col p-3' : 'flex-1 overflow-y-auto p-3'}
                >
                  {sidePanel === 'display' && (
                    <div className="flex flex-col gap-4 text-sm">
                      <label className="flex items-center justify-between gap-2">
                        <span className="shrink-0">页面布局</span>
                        <select className="anx-field min-h-11" data-pdf-tool="layout" value={prefs.layout}
                          onChange={(e) => updatePrefs({ layout: e.target.value as PdfLayoutMode })}>
                          <option value="single">单页</option>
                          <option value="double">双页</option>
                          <option value="scroll">连续滚动</option>
                        </select>
                      </label>
                      <label className="flex items-center justify-between gap-2">
                        <span className="shrink-0">背景</span>
                        <select className="anx-field min-h-11" data-pdf-tool="filter" value={prefs.tone}
                          onChange={(e) => updatePrefs({ tone: e.target.value as PdfToneFilter })}>
                          <option value="normal">原色</option>
                          <option value="sepia">护眼</option>
                          <option value="dark">深色</option>
                          <option value="theme">随主题</option>
                        </select>
                      </label>
                      <button type="button" className="flex min-h-11 items-center justify-center gap-2 rounded border p-2"
                        data-pdf-tool="rotate" title="顺时针旋转 90°" onClick={tools.rotate}>
                        <RotateCw aria-hidden size={17} />顺时针旋转 90° · 当前 {prefs.rotation}°
                      </button>
                      <button
                        className="rounded border p-2"
                        onClick={() => {
                          setRegionMode(false);
                          setReflow(!reflow);
                          setSidePanel('none');
                        }}
                      >
                        {reflow ? '返回原页' : '重排本页文字'}
                      </button>
                      <label>
                        重排顺序{' '}
                        <select
                          value={prefs.columnOrder}
                          onChange={(e) => updatePrefs({ columnOrder: e.target.value as ColumnOrder })}
                        >
                          <option value="auto">自动识别双栏</option>
                          <option value="original">原文顺序</option>
                          <option value="leftFirst">先左栏</option>
                          <option value="rightFirst">先右栏</option>
                        </select>
                      </label>
                      <label>
                        重排字号 · {prefs.textSize}
                        <input
                          className="w-full"
                          type="range"
                          min="12"
                          max="32"
                          value={prefs.textSize}
                          onChange={(e) => updatePrefs({ textSize: +e.target.value })}
                        />
                      </label>
                      <label>
                        适宽时裁边{' '}
                        <select
                          value={prefs.crop}
                          onChange={(e) =>
                            updatePrefs({ fit: 'fit-width', crop: e.target.value as PdfPrefs['crop'] })
                          }
                        >
                          <option value="off">关闭</option>
                          <option value="auto">自动</option>
                          <option value="manual">手动</option>
                        </select>
                      </label>
                      {prefs.crop === 'auto' && (
                        <label>
                          <input
                            type="checkbox"
                            checked={prefs.oddEven}
                            onChange={(e) => updatePrefs({ oddEven: e.target.checked })}
                          />{' '}
                          奇偶页分别计算页边距
                        </label>
                      )}
                      {prefs.crop === 'manual' &&
                        (['left', 'right'] as const).map((side) => (
                          <label key={side}>
                            {side === 'left' ? '左' : '右'}侧 · {Math.round(prefs[side] * 100)}%
                            <input
                              className="w-full"
                              type="range"
                              min="0"
                              max="22"
                              value={Math.round(prefs[side] * 100)}
                              onChange={(e) => updatePrefs({ [side]: +e.target.value / 100 })}
                            />
                          </label>
                        ))}
                      <label>
                        <input
                          type="checkbox"
                          checked={prefs.coverSingle}
                          onChange={(e) => updatePrefs({ coverSingle: e.target.checked })}
                        />{' '}
                        双页时封面单独显示
                      </label>
                      <label>
                        <input
                          type="checkbox"
                          checked={prefs.rtl}
                          onChange={(e) => updatePrefs({ rtl: e.target.checked })}
                        />{' '}
                        双页从右向左阅读
                      </label>
                      <label>
                        <input
                          type="checkbox"
                          checked={prefs.lock}
                          onChange={(e) => updatePrefs({ lock: e.target.checked })}
                        />{' '}
                        连续阅读时锁定横向移动
                      </label>
                      <p className="text-xs opacity-70">
                        {override.message} 缩放和适配方式随本书版本保存。设为默认只调整其他书可沿用的版式。
                      </p>
                      <PreferenceConflicts group="books" fields={override.conflicts} book={book} />
                      <PreferenceConflicts group="comicPdf" fields={shared.conflicts} />
                      <button
                        className="rounded border p-2"
                        disabled={!shared.ready || shared.saving || !override.enabled || override.saving}
                        onClick={async () => {
                          try {
                            await shared.save({ pdfConfig: prefsToCloud(shared.values.pdfConfig, prefs) });
                            setPrefMessage('');
                            notify('已设为默认');
                          } catch {
                            setPrefMessage('未能保存默认设置，请联网后重试。');
                          }
                        }}
                      >
                        设为默认
                      </button>
                      <button
                        className="rounded border p-2"
                        disabled={!shared.ready || !override.enabled || override.saving}
                        onClick={async () => {
                          if (!await override.save(null)) return;
                          try {
                            setDisplay(null);
                            await cloudState.flush();
                            setPrefMessage('');
                            notify('已恢复默认');
                          } catch {
                            setPrefMessage('未能恢复本书缩放和适配方式，请刷新核对。');
                          }
                        }}
                      >
                        恢复默认
                      </button>
                      {prefMessage && <p role="status">{prefMessage}</p>}
                    </div>
                  )}
                  {sidePanel === 'ocr' && (
                    <>
                      {corrections.data && pdfDoc ? (
                        <PdfOcr
                          key={JSON.stringify([bookKey, fileSha256])}
                          reviewOnOpen={reviewOnOpen}
                          onReviewClosed={() => setReviewOnOpen(undefined)}
                          doc={pdfDoc}
                          edits={edits}
                          readingViewport={viewportRef}
                          visiblePages={spread ? visiblePages : [currentPage]}
                          askAi={(text: string, area: PdfRegionAnchor) => {
                            setAiQuote({ text, cfi: encodePdfRegionAnchor(area), pageNumber: area.pageNumber });
                            setSidePanel('ai');
                          }}
                          id={corrections.data.id}
                          page={currentPage}
                          total={numPages}
                          bookKey={bookKey}
                          original={original}
                          saved={edits.get(currentPage)}
                          machine={machine[currentPage]}
                          refresh={corrections.refetch}
                          batch={batch}
                          sha={book.fileSha256}
                          allowCopy={allowCopy}
                          jump={goToPage}
                        />
                      ) : corrections.isError ? (
                        <button onClick={() => void corrections.refetch()}>无法读取校正，点此重试</button>
                      ) : (
                        '正在读取校正…'
                      )}
                    </>
                  )}
                  {sidePanel === 'toc' && (
                    <div className="mb-2 flex shrink-0 gap-1" role="group" aria-label="PDF 导航">
                      {([['toc', '目录'], ['bookmarks', '书签'], ['thumbs', '页面缩略图']] as const).map(([id, title]) => (
                        <button key={id} type="button" aria-pressed={contentsTab === id}
                          className="min-h-11 flex-1 rounded-xl text-sm aria-pressed:bg-[var(--anx-primary-container)] aria-pressed:text-[var(--anx-on-primary-container)]"
                          onClick={() => setContentsTab(id)}>{title}</button>
                      ))}
                    </div>
                  )}
                  {sidePanel === 'toc' && contentsTab === 'bookmarks' && (
                    <PdfBookmarks book={book} pages={numPages} current={currentPage} notes={notes}
                      ready={notesQuery.isSuccess} failed={notesQuery.isError}
                      retry={() => void notesQuery.refetch()} jump={jumpToPage} recover={recoverBookmark} />
                  )}
                  {sidePanel === 'toc' && contentsTab === 'toc' &&
                    (!outline?.length ? (
                      <div className="py-10 text-center text-[13px] opacity-65">
                        {outline === undefined ? '正在读取 PDF 目录…' : outline === null
                          ? '目录读取失败，可切换至「页面缩略图」浏览页面。'
                          : '此 PDF 未包含内置目录，可切换至「页面缩略图」浏览页面。'}
                      </div>
                    ) : (
                      <FilteredChapters
                        label={({ item }) => item.title}
                        items={chapters}
                        current={activeChapter}
                        render={({ item, depth }, index) => (
                          <button
                            key={index}
                            type="button"
                            disabled={item.pageNumber == null}
                            aria-current={item === activeChapter?.item ? 'location' : undefined}
                            onClick={() => item.pageNumber && jumpToPage(item.pageNumber)}
                            className="flex min-h-11 w-full items-center justify-between rounded-lg px-2 py-1.5 text-left text-[13px] hover:opacity-80 disabled:opacity-45"
                            style={{
                              paddingLeft: 8 + Math.min(depth, 5) * 14,
                              backgroundColor: item === activeChapter?.item ? 'var(--anx-primary-container)' : undefined,
                            }}
                          >
                            <span className="min-w-0 break-words">{item.title}</span>
                            {item.pageNumber != null && (
                              <span className="ml-2 shrink-0 text-[11px] opacity-65">P.{item.pageNumber}</span>
                            )}
                          </button>
                        )}
                      />
                    ))}

                  {sidePanel === 'toc' && contentsTab === 'thumbs' && pdfDoc && (
                    <div className="grid min-h-0 grid-cols-2 gap-2.5 overflow-y-auto">
                      {Array.from({ length: numPages }, (_, i) => i + 1).map((pNum) => (
                        <PdfThumbnailItem
                          key={pNum}
                          doc={pdfDoc}
                          pageNumber={pNum}
                          active={pNum === currentPage}
                          onSelect={() => jumpToPage(pNum)}
                        />
                      ))}
                    </div>
                  )}

                  {sidePanel === 'search' && (
                    <SemanticBookSearch
                      key={JSON.stringify([bookKey, book.fileSha256])}
                      bookKey={bookKey}
                      sha={book.fileSha256}
                      query={searchQuery}
                      placeholder="输入书内关键词…"
                      change={(text) => {
                        searchAbortRef.current++;
                        submittedQuery.current = '';
                        refreshSearch.current = false;
                        setSearching(false);
                        setSearch(emptySearch);
                        setPreviewHit(undefined);
                        setSearchQuery(text);
                      }}
                      search={() => void runSearch()}
                      ask={allowCopy ? (quotes) => {
                        setAiQuote(null);
                        setSearchQuotes(quotes);
                        setSidePanel('ai');
                      } : undefined}
                      resolve={allowCopy ? (hit) => resolvePdfPassage(hit, numPages, readPage) : undefined}
                      matchCount={searchHits.length}
                      disabled={corrections.isPending}
                      open={(hit, locator = hit.locator) => {
                        const page = pdfSourcePage(locator, numPages);
                        if (!page) return notify('未能核对原页，请检查位置和版本。');
                        const source = locator === hit.locator ? pdfSearchTarget(hit) : undefined;
                        setReflow(false);
                        jumpToPage(page, source ? { page, text: source.text, source } : null);
                      }}
                    >
                      {(compact, checkbox) => <>
                        {searching && (
                          <div className="text-[12px] opacity-70">
                            正在搜索，已查 {scanned} / {numPages} 页…
                          </div>
                        )}
                        {!searching && failed.length > 0 && (
                          <div role="alert" className="space-y-2 break-words text-sm">
                            <p>结果不完整，已查 {scanned} / {numPages} 页。第 {formatPages(failed)} 页读取失败。</p>
                            <button
                              type="button"
                              className="rounded-lg border px-3 py-2"
                              onClick={() => void runSearch(true)}
                              disabled={corrections.isPending}
                            >
                              重试失败页
                            </button>
                          </div>
                        )}
                        {!searching && attempted > 0 && attempted < numPages && (
                          <p className="text-xs">第 {attempted + 1}–{numPages} 页尚未搜索。</p>
                        )}
                        {!searching &&
                          scanned === numPages &&
                          numPages > 0 &&
                          searchHits.length === 0 &&
                          searchQuery.trim() && (
                            <div className="py-6 text-center text-[13px] opacity-65">
                              未找到匹配文字。扫描件可先用「识别与校正」。
                            </div>
                          )}
                        {!compact && searchHits.length > 0 && (
                          <p className="text-xs">已找到 {searchHits.length} 处匹配</p>
                        )}
                        <div className="space-y-2">
                          {searchHits.slice(0, compact ? 2 : shownMatches).map((hit, idx) => (
                            <div key={`${hit.pageNumber}-${hit.matchIndex}-${idx}`} className="flex min-w-0 items-stretch">
                            {allowCopy && fileSha256 && checkbox({
                              id: JSON.stringify([hit.pageNumber, hit.matchIndex, hit.snippet]),
                              label: '第 ' + hit.pageNumber + ' 页',
                              read: async () => {
                                const page = hit.pageNumber;
                                const layer = await readPage(page);
                                const line = pdfSearchLines(layer.search, hit, searchQuery.trim().length);
                                return line && pdfPassage(page, layer, line.text, line);
                              },
                            })}
                            <button
                              type="button"
                              onClick={() => setPreviewHit(hit)}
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
                              <div className="leading-relaxed opacity-90">
                                {highlightedExcerpt(hit.snippet,
                                  hit.snippet.slice(hit.snippetOffset, hit.snippetOffset + searchQuery.trim().length),
                                  hit.snippetOffset)}
                              </div>
                            </button>
                            </div>
                          ))}
                        </div>
                        {!compact && shownMatches < searchHits.length && (
                          <button type="button" className="w-full py-3 text-sm underline"
                            onClick={() => setShownMatches(n => n + matchBatch)}>
                            加载更多匹配（已显示 {shownMatches} / {searchHits.length}）
                          </button>
                        )}
                        {previewHit && (
                          <SearchPreview
                            title={`第 ${previewHit.pageNumber} 页`}
                            onClose={() => setPreviewHit(undefined)}
                            onRead={() => {
                              setReflow(false);
                              jumpToPage(previewHit.pageNumber, { page: previewHit.pageNumber,
                                text: searchQuery.trim(), offset: previewHit.matchIndex });
                            }}
                          >
                            {previewHit.snippet.slice(0, previewHit.snippetOffset)}
                            <mark>{previewHit.snippet.slice(previewHit.snippetOffset, previewHit.snippetOffset + searchQuery.trim().length)}</mark>
                            {previewHit.snippet.slice(previewHit.snippetOffset + searchQuery.trim().length)}
                            <PdfOriginalPages bookKey={bookKey} sha={book.fileSha256}
                              locator={encodePdfPageCfi(previewHit.pageNumber)}
                              match={{ text: searchQuery.trim(), offset: previewHit.matchIndex }}
                              onRead={(cfi) => {
                                const page = extractPdfPageNumber(cfi)!;
                                setPreviewHit(undefined);
                                setReflow(false);
                                jumpToPage(page, page === previewHit.pageNumber
                                  ? { page, text: searchQuery.trim(), offset: previewHit.matchIndex } : null);
                              }} />
                          </SearchPreview>
                        )}
                      </>}
                    </SemanticBookSearch>
                  )}

                  {sidePanel === 'notes' && (
                    <BookNotesPanel
                      book={book}
                      notes={notes}
                      view={noteView}
                      onRead={(n) => {
                        const page = pdfSourcePage(n.cfi, numPages);
                        if (!page) return notify('未能核对原页，请检查位置和版本。');
                        setHighlightedCfi(n.cfi);
                        jumpToPage(page);
                      }}
                      onDiscuss={(n) => {
                        const page = extractPdfPageNumber(n.cfi);
                        setThoughtAnchor({
                          cfi: n.cfi,
                          quote: n.content,
                          chapter: n.chapter || (page ? `第 ${page} 页` : ''),
                          focusNoteKey: n.noteKey,
                          fromNotes: true,
                        });
                        setSidePanel('thought');
                      }}
                      pdf={{
                        pages: numPages,
                        remove: async (n) => {
                          await api.deleteNote(n.noteKey, n.serverSeq, notes);
                          void queryClient.invalidateQueries({ queryKey: ['bookNotes', bookKey] });
                        },
                        recover: recoverBookmark,
                      }}
                    />
                  )}
                </div>
              </>
            )}
          </aside>
        )}
      </div>

      {/* Draft Region Annotation Save Modal */}
      {draftRegion && (
        <div
          className="fixed inset-0 z-50 flex items-center justify-center bg-black/45 p-4"
          onClick={() => setDraftRegion(null)}
        >
          <div
            role="dialog"
            aria-modal="true"
            aria-label="保存 PDF 区域批注"
            className="anx-panel max-h-full w-full max-w-md space-y-3 overflow-auto p-5 shadow-2xl"
            onClick={(e) => e.stopPropagation()}
          >
            <div className="flex items-center justify-between">
              <div className="font-semibold text-[16px]">
                保存 PDF 区域批注（第 {draftRegion.pageNumber} 页）
              </div>
              <button type="button" autoFocus aria-label="关闭区域批注" onClick={() => setDraftRegion(null)}>
                <X size={18} />
              </button>
            </div>
            <div className="flex items-center gap-2">
              <span className="text-[12.5px] opacity-75">标注颜色：</span>
              {markColors(draftRegionColor ?? marks.color).map((c) => (
                <button
                  key={c.hex}
                  type="button"
                  aria-label={c.label}
                  aria-pressed={draftRegionColor === c.hex}
                  onClick={() => changeRegion({ color: c.hex })}
                  className="h-6 w-6 rounded-full border-2"
                  style={{
                    backgroundColor: `#${c.hex}`,
                    borderColor: draftRegionColor === c.hex ? 'var(--anx-on-surface)' : 'transparent',
                  }}
                />
              ))}
            </div>
            <input
              value={draftRegionCaption}
              onChange={(e) => changeRegion({ quote: e.target.value })}
              placeholder="区域标题/摘录摘要"
              className="w-full rounded-xl border px-3 py-2 text-[13.5px] outline-none"
              style={{
                backgroundColor: 'var(--anx-surface)',
                borderColor: 'var(--anx-outline-variant)',
              }}
            />
            <textarea
              value={draftRegionNote}
              onChange={(e) => changeRegion({ text: e.target.value })}
              rows={3}
              placeholder="写下你的想法（可选，支持与 Android/Windows 同步）…"
              className="w-full rounded-xl border px-3 py-2 text-[13.5px] outline-none"
              style={{
                backgroundColor: 'var(--anx-surface)',
                borderColor: 'var(--anx-outline-variant)',
              }}
            />
            {failedRegion === draftRegion && <p role="alert">未能保存，批注留在输入框。请重试。</p>}
            <PdfRegionThumbnail bookKey={bookKey} cfi={encodePdfRegionAnchor(draftRegion)} />
            <div className="flex flex-wrap justify-end gap-2">
              <button
                type="button"
                onClick={() => setDraftRegion(null)}
                className="rounded-xl border px-3.5 py-1.5 text-[13px]"
                style={{ borderColor: 'var(--anx-outline-variant)' }}
              >
                {hasRegionDraft ? '稍后继续' : '取消'}
              </button>
              {hasRegionDraft && (
                <button
                  type="button"
                  className="text-sm"
                  onClick={() => {
                    if (!window.confirm('丢弃这份区域批注草稿？')) return;
                    clearRegionNote();
                    setDraftRegion(null);
                  }}
                >
                  丢弃草稿
                </button>
              )}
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

      {source && <EpubSourcePreview {...source} backRef={referenceBack} onBack={closeLayer}
        onActivity={recordActivity} onClose={() => setSource(undefined)} />}
      {shareQuote && (
        <ExcerptShareModal
          quote={shareQuote.text}
          allowCopy={allowCopy}
          bookTitle={book.title}
          author={book.author}
          chapter={selectionChapter(shareQuote)}
          onClose={() => setShareQuote(null)}
        />
      )}
    </div>
    {picker.picker}
    {reference && (
      <ReferencePane
        key={JSON.stringify([reference.bookKey, reference.filePath, reference.fileSha256])}
        inert={covered || !!(draftRegion || source)}
        book={reference}
        fallback={reference.bookKey === bookKey ? encodePdfPageCfi(currentPage) : reference.lastReadPosition}
        backRef={parallelBack}
        activeSelection={activeSelection}
        onActivity={recordActivity}
        onBack={closeLayer}
        onChange={picker.change}
        onClose={() => setReference(undefined)}
        onOpenReference={openThoughtReference}
        onContinue={(current, cfi) => {
          setReference(undefined);
          setSidePanel('none');
          if (current.bookKey === bookKey) {
            const page = extractPdfPageNumber(cfi);
            if (page && page <= numPages) jumpToPage(page);
          } else {
            queryClient.setQueryData(['book', current.bookKey], current);
            const params = new URLSearchParams({ cfi, sha: current.fileSha256 || '' });
            navigate('/read/' + encodeURIComponent(current.bookKey) + '?' + params);
          }
        }}
      />
    )}
    </div>
  );
}
