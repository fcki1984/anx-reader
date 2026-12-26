import React, { useCallback, useEffect, useMemo, useRef, useState } from 'react';
import { useQuery } from '@tanstack/react-query';
import {
  ArrowLeft,
  ArrowLeftRight,
  ChevronLeft,
  ChevronRight,
  Columns2,
  Grid,
  Maximize2,
  Rows3,
  Scissors,
  Square,
  Undo2,
  X,
  ZoomIn,
  ZoomOut,
} from 'lucide-react';
import { useNavigate } from 'react-router-dom';
import { api, comicPageUrl } from '../api/client';
import type { CloudBook, CloudSyncEvent } from '../api/types';
import {
  encodeComicProgress,
  formatLocalDateIso,
  parseComicProgress,
} from './locators';

type ComicViewMode = 'single' | 'double' | 'webtoon';
type ComicDirection = 'rtl' | 'ltr';
type ComicFitMode = 'contain' | 'fit-width' | 'fit-height';

interface ComicPrefs {
  mode: ComicViewMode;
  direction: ComicDirection;
  fit: ComicFitMode;
  zoom: number;
  coverSingle: boolean;
  splitWide: boolean;
  darkBg: boolean;
}

const COMIC_PREFS_KEY = 'anx_web_comic_prefs_v1';

function loadComicPrefs(): ComicPrefs {
  try {
    const raw = localStorage.getItem(COMIC_PREFS_KEY);
    if (raw) {
      const p = JSON.parse(raw) as Partial<ComicPrefs>;
      return {
        mode: p.mode === 'double' || p.mode === 'webtoon' ? p.mode : 'single',
        direction: p.direction === 'ltr' ? 'ltr' : 'rtl',
        fit: p.fit === 'fit-width' || p.fit === 'fit-height' ? p.fit : 'contain',
        zoom: typeof p.zoom === 'number' && p.zoom >= 1 && p.zoom <= 3 ? p.zoom : 1,
        coverSingle: p.coverSingle !== false,
        splitWide: Boolean(p.splitWide),
        darkBg: p.darkBg !== false,
      };
    }
  } catch {
    // ignore
  }
  return {
    mode: 'single',
    direction: 'rtl',
    fit: 'contain',
    zoom: 1,
    coverSingle: true,
    splitWide: false,
    darkBg: true,
  };
}

function saveComicPrefs(prefs: ComicPrefs) {
  try {
    localStorage.setItem(COMIC_PREFS_KEY, JSON.stringify(prefs));
  } catch {
    // ignore
  }
}

interface ComicReaderViewProps {
  book: CloudBook;
  initialCfiParam: string | null;
  latestRemoteEvent: CloudSyncEvent | null;
}

/**
 * Renders either a full comic page image or one cropped half (`'left'` | `'right'`)
 * when `splitWide` is active on a landscape 2-page spread scan.
 */
function ComicPageImage({
  src,
  alt,
  pageIndex,
  fit,
  zoom,
  splitSide,
  onDimensions,
}: {
  src: string;
  alt: string;
  pageIndex: number;
  fit: ComicFitMode;
  zoom: number;
  splitSide: 'full' | 'left' | 'right';
  onDimensions?: (pageIndex: number, w: number, h: number) => void;
}) {
  const [natural, setNatural] = useState<{ w: number; h: number } | null>(null);

  const handleLoad = (e: React.SyntheticEvent<HTMLImageElement>) => {
    const img = e.currentTarget;
    if (img.naturalWidth > 0 && img.naturalHeight > 0) {
      setNatural({ w: img.naturalWidth, h: img.naturalHeight });
      onDimensions?.(pageIndex, img.naturalWidth, img.naturalHeight);
    }
  };

  if (splitSide !== 'full') {
    const halfRatio = natural ? (natural.w / 2) / natural.h : 0.72;
    return (
      <div
        data-comic-split={splitSide}
        className="relative overflow-hidden"
        style={{
          height: fit === 'fit-width' ? 'auto' : `calc((100vh - 124px) * ${zoom})`,
          width:
            fit === 'fit-width'
              ? `${Math.round(92 * zoom)}%`
              : `calc((100vh - 124px) * ${zoom} * ${halfRatio.toFixed(4)})`,
          maxWidth: fit === 'fit-width' ? `${Math.round(1000 * zoom)}px` : '100%',
          aspectRatio: `${halfRatio}`,
        }}
      >
        <img
          src={src}
          alt={alt}
          onLoad={handleLoad}
          draggable={false}
          className="h-full max-w-none select-none object-cover"
          style={{
            width: '200%',
            transform: splitSide === 'right' ? 'translateX(-50%)' : 'translateX(0)',
          }}
        />
      </div>
    );
  }

  const style: React.CSSProperties =
    fit === 'fit-width'
      ? { width: `${Math.round(96 * zoom)}%`, maxWidth: `${Math.round(1100 * zoom)}px`, height: 'auto' }
      : fit === 'fit-height'
        ? { height: `calc((100vh - 124px) * ${zoom})`, width: 'auto', maxWidth: 'none' }
        : {
            maxHeight: `calc((100vh - 124px) * ${zoom})`,
            maxWidth: `${Math.round(96 * zoom)}%`,
            width: zoom > 1 ? `${Math.round(90 * zoom)}%` : 'auto',
            height: 'auto',
            objectFit: 'contain',
          };

  return (
    <img
      src={src}
      alt={alt}
      onLoad={handleLoad}
      draggable={false}
      className="block select-none"
      style={style}
    />
  );
}

export function ComicReaderView({
  book,
  initialCfiParam,
  latestRemoteEvent,
}: ComicReaderViewProps) {
  const navigate = useNavigate();
  const bookKey = book.bookKey;

  const manifestQuery = useQuery({
    queryKey: ['comicManifest', bookKey],
    queryFn: () => api.getComicManifest(bookKey),
  });
  const manifest = manifestQuery.data;
  const pageCount = manifest?.pageCount ?? 0;

  const [prefs, setPrefs] = useState<ComicPrefs>(loadComicPrefs);
  const [currentPage, setCurrentPage] = useState(1); // 1-based matching Flutter ComicProgress
  const [splitHalf, setSplitHalf] = useState<0 | 1>(0); // 0 = first half in reading direction, 1 = second half
  const [fraction, setFraction] = useState(0);
  const [chromeVisible, setChromeVisible] = useState(true);
  const [showThumbs, setShowThumbs] = useState(false);
  const [initialized, setInitialized] = useState(false);

  const dimsRef = useRef<Map<number, { w: number; h: number }>>(new Map());
  const [, setDimsVersion] = useState(0);
  const webtoonRef = useRef<HTMLDivElement>(null);

  const [remoteBanner, setRemoteBanner] = useState<{
    sourceName: string;
    page: number;
    percentage: number;
  } | null>(null);
  const [undoPage, setUndoPage] = useState<number | null>(null);

  const updatePrefs = useCallback((patch: Partial<ComicPrefs>) => {
    setPrefs((prev) => {
      const next = { ...prev, ...patch };
      saveComicPrefs(next);
      return next;
    });
  }, []);

  // Initialize starting page from URL ?cfi= or book.lastReadPosition
  useEffect(() => {
    if (!manifest || initialized) return;
    const raw = initialCfiParam || book.lastReadPosition || '';
    const parsed = parseComicProgress(raw);
    let startPage = 1;
    let startFrac = 0;
    if (parsed.total > 0 && parsed.page >= 1) {
      startPage = Math.max(1, Math.min(manifest.pageCount, parsed.page));
      startFrac = parsed.fraction;
    } else if (book.readingPercentage > 0 && manifest.pageCount > 0) {
      startPage = Math.max(
        1,
        Math.min(manifest.pageCount, Math.round(book.readingPercentage * manifest.pageCount)),
      );
    }
    setCurrentPage(startPage);
    setFraction(startFrac);
    setInitialized(true);
  }, [manifest, initialized, initialCfiParam, book.lastReadPosition, book.readingPercentage]);

  // Prefetch adjacent pages (±2) so single/double page flipping is instantaneous
  useEffect(() => {
    if (!manifest || pageCount <= 0) return;
    const prefetchIndices = [
      currentPage - 2,
      currentPage - 1,
      currentPage,
      currentPage + 1,
      currentPage + 2,
    ].filter((idx) => idx >= 0 && idx < pageCount);
    for (const idx of prefetchIndices) {
      const img = new Image();
      img.src = comicPageUrl(bookKey, idx);
    }
  }, [manifest, bookKey, currentPage, pageCount]);

  // Progress & reading-time persistence
  const lastSavedRef = useRef<string>('');
  const latestStateRef = useRef({ page: 1, total: 0, fraction: 0 });
  latestStateRef.current = { page: currentPage, total: pageCount, fraction };

  const pendingSecondsRef = useRef(0);
  const lastActivityRef = useRef(Date.now());

  const flushReadingTime = useCallback(
    (keepalive = false) => {
      const delta = pendingSecondsRef.current;
      if (!bookKey || delta <= 0) return;
      pendingSecondsRef.current = 0;
      const today = formatLocalDateIso();
      const idempotencyKey = `web-cbz-rt-${bookKey}-${Date.now()}-${Math.random().toString(36).slice(2, 8)}`;
      void api
        .addReadingTime(bookKey, { deltaSeconds: delta, date: today, idempotencyKey }, { keepalive })
        .catch(() => {
          pendingSecondsRef.current += delta;
        });
    },
    [bookKey],
  );

  const flushProgress = useCallback(
    (page: number, total: number, frac: number, keepalive = false) => {
      if (!bookKey || total <= 0 || page < 1) return;
      const encoded = encodeComicProgress(page, total, frac);
      if (encoded === lastSavedRef.current) return;
      lastSavedRef.current = encoded;
      void api
        .updateProgress(
          bookKey,
          {
            lastReadPosition: encoded,
            readingPercentage: Math.max(0, Math.min(1, page / total)),
            chapterTitle: `第 ${page} / ${total} 页`,
          },
          { keepalive },
        )
        .catch(() => {
          lastSavedRef.current = '';
        });
    },
    [bookKey],
  );

  useEffect(() => {
    if (!initialized || pageCount <= 0) return;
    const timer = window.setTimeout(() => {
      flushProgress(currentPage, pageCount, fraction, false);
    }, 500);
    return () => window.clearTimeout(timer);
  }, [initialized, currentPage, pageCount, fraction, flushProgress]);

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

    const flushAll = () => {
      const s = latestStateRef.current;
      flushProgress(s.page, s.total, s.fraction, true);
      flushReadingTime(true);
    };
    const onVis = () => {
      if (document.visibilityState === 'hidden') flushAll();
    };
    document.addEventListener('visibilitychange', onVis);
    window.addEventListener('pagehide', flushAll);

    return () => {
      window.removeEventListener('pointerdown', bump);
      window.removeEventListener('keydown', bump);
      window.removeEventListener('wheel', bump);
      window.clearInterval(tick);
      document.removeEventListener('visibilitychange', onVis);
      window.removeEventListener('pagehide', flushAll);
      flushAll();
    };
  }, [flushProgress, flushReadingTime]);

  // Listen to SSE remote progress updates
  useEffect(() => {
    if (!latestRemoteEvent || !bookKey || pageCount <= 0) return;
    for (const ch of latestRemoteEvent.changes) {
      if (ch.type === 'book.progress' && ch.bookKey === bookKey && ch.lastReadPosition) {
        const parsed = parseComicProgress(ch.lastReadPosition);
        const remotePage = parsed.total > 0 ? Math.min(pageCount, parsed.page) : 0;
        if (remotePage > 0 && remotePage !== latestStateRef.current.page) {
          setRemoteBanner({
            sourceName: latestRemoteEvent.sourceName || '其他设备',
            page: remotePage,
            percentage: ch.readingPercentage ?? remotePage / pageCount,
          });
        }
      }
    }
  }, [latestRemoteEvent, bookKey, pageCount]);

  const isWidePage = useCallback((pageNum: number): boolean => {
    const dim = dimsRef.current.get(pageNum - 1);
    return Boolean(dim && dim.w > dim.h * 1.15);
  }, []);

  const goToPage = useCallback(
    (target: number) => {
      if (pageCount <= 0) return;
      const clamped = Math.max(1, Math.min(pageCount, Math.floor(target)));
      setCurrentPage(clamped);
      setSplitHalf(0);
      setFraction(0);
      if (prefs.mode === 'webtoon') {
        const el = webtoonRef.current?.querySelector(`[data-comic-page="${clamped}"]`);
        el?.scrollIntoView({ behavior: 'auto', block: 'start' });
      }
    },
    [pageCount, prefs.mode],
  );

  const stepForward = useCallback(() => {
    if (pageCount <= 0) return;
    if (prefs.mode === 'single' && prefs.splitWide && isWidePage(currentPage) && splitHalf === 0) {
      setSplitHalf(1);
      return;
    }
    const delta =
      prefs.mode === 'double'
        ? prefs.coverSingle && currentPage === 1
          ? 1
          : 2
        : 1;
    if (currentPage < pageCount) {
      setCurrentPage(Math.min(pageCount, currentPage + delta));
      setSplitHalf(0);
    }
  }, [pageCount, prefs.mode, prefs.splitWide, prefs.coverSingle, isWidePage, currentPage, splitHalf]);

  const stepBackward = useCallback(() => {
    if (pageCount <= 0) return;
    if (prefs.mode === 'single' && prefs.splitWide && isWidePage(currentPage) && splitHalf === 1) {
      setSplitHalf(0);
      return;
    }
    const delta = prefs.mode === 'double' ? 2 : 1;
    if (currentPage > 1) {
      const prev = Math.max(1, currentPage - delta);
      setCurrentPage(prev);
      setSplitHalf(prefs.mode === 'single' && prefs.splitWide && isWidePage(prev) ? 1 : 0);
    }
  }, [pageCount, prefs.mode, prefs.splitWide, isWidePage, currentPage, splitHalf]);

  // Keyboard navigation obeying RTL vs LTR
  useEffect(() => {
    const onKey = (e: KeyboardEvent) => {
      if (e.target instanceof HTMLInputElement || e.target instanceof HTMLTextAreaElement) return;
      if (e.key === 'ArrowRight') {
        e.preventDefault();
        if (prefs.direction === 'rtl') stepBackward();
        else stepForward();
      } else if (e.key === 'ArrowLeft') {
        e.preventDefault();
        if (prefs.direction === 'rtl') stepForward();
        else stepBackward();
      } else if (e.key === ' ' || e.key === 'PageDown') {
        e.preventDefault();
        stepForward();
      } else if (e.key === 'PageUp') {
        e.preventDefault();
        stepBackward();
      } else if (e.key === '+' || e.key === '=') {
        e.preventDefault();
        updatePrefs({ zoom: Math.min(3, Number((prefs.zoom + 0.25).toFixed(2))) });
      } else if (e.key === '-') {
        e.preventDefault();
        updatePrefs({ zoom: Math.max(1, Number((prefs.zoom - 0.25).toFixed(2))) });
      }
    };
    window.addEventListener('keydown', onKey);
    return () => window.removeEventListener('keydown', onKey);
  }, [prefs.direction, prefs.zoom, stepForward, stepBackward, updatePrefs]);

  // Webtoon vertical scroll page & viewport fraction tracker
  const handleWebtoonScroll = () => {
    const root = webtoonRef.current;
    if (!root || pageCount <= 0) return;
    const rootRect = root.getBoundingClientRect();
    const midY = rootRect.top + rootRect.height * 0.35;
    const nodes = root.querySelectorAll<HTMLElement>('[data-comic-page]');
    for (const node of nodes) {
      const r = node.getBoundingClientRect();
      if (r.top <= midY && r.bottom >= midY) {
        const p = Number(node.dataset.comicPage);
        if (Number.isFinite(p) && p >= 1) {
          const frac = Math.max(0, Math.min(1, (midY - r.top) / Math.max(1, r.height)));
          if (p !== currentPage) setCurrentPage(p);
          setFraction(Number(frac.toFixed(4)));
        }
        break;
      }
    }
  };

  // Determine spread pages for double mode
  const spreadPages = useMemo(() => {
    if (pageCount <= 0) return [];
    if (prefs.mode !== 'double') return [currentPage];
    if (prefs.coverSingle && currentPage === 1) return [1];
    const first = prefs.coverSingle
      ? currentPage % 2 === 0
        ? currentPage
        : currentPage - 1
      : currentPage % 2 === 1
        ? currentPage
        : currentPage - 1;
    const safeFirst = Math.max(1, first);
    const pair = safeFirst + 1 <= pageCount ? [safeFirst, safeFirst + 1] : [safeFirst];
    return prefs.direction === 'rtl' ? [...pair].reverse() : pair;
  }, [pageCount, currentPage, prefs.mode, prefs.coverSingle, prefs.direction]);

  const activeSplitSide: 'full' | 'left' | 'right' = useMemo(() => {
    if (prefs.mode !== 'single' || !prefs.splitWide || !isWidePage(currentPage)) {
      return 'full';
    }
    if (prefs.direction === 'rtl') {
      return splitHalf === 0 ? 'right' : 'left';
    }
    return splitHalf === 0 ? 'left' : 'right';
  }, [prefs.mode, prefs.splitWide, prefs.direction, isWidePage, currentPage, splitHalf]);

  const handleDimensions = useCallback((pageIdx: number, w: number, h: number) => {
    const prev = dimsRef.current.get(pageIdx);
    if (!prev || prev.w !== w || prev.h !== h) {
      dimsRef.current.set(pageIdx, { w, h });
      setDimsVersion((v) => v + 1);
    }
  }, []);

  const handleCanvasClick = (e: React.MouseEvent<HTMLDivElement>) => {
    if (prefs.mode === 'webtoon') {
      setChromeVisible((v) => !v);
      return;
    }
    const r = e.currentTarget.getBoundingClientRect();
    const relX = (e.clientX - r.left) / Math.max(1, r.width);
    if (relX < 0.3) {
      if (prefs.direction === 'rtl') stepForward();
      else stepBackward();
    } else if (relX > 0.7) {
      if (prefs.direction === 'rtl') stepBackward();
      else stepForward();
    } else {
      setChromeVisible((v) => !v);
    }
  };

  return (
    <div
      className="flex h-screen flex-col overflow-hidden"
      style={{
        backgroundColor: prefs.darkBg ? '#111214' : 'var(--anx-surface)',
        color: prefs.darkBg ? '#f1f3f5' : 'var(--anx-on-surface)',
      }}
    >
      {/* Top Toolbar */}
      {chromeVisible && (
        <header
          className="flex shrink-0 flex-wrap items-center justify-between gap-2 border-b px-3 py-2"
          style={{
            backgroundColor: 'var(--anx-surface-container)',
            color: 'var(--anx-on-surface)',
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
                CBZ 漫画 · 第 {currentPage} / {pageCount || '…'} 页
                {activeSplitSide !== 'full'
                  ? `（${activeSplitSide === 'right' ? '右半页' : '左半页'}）`
                  : ''}
              </div>
            </div>
          </div>

          <div className="flex flex-wrap items-center gap-1.5">
            {/* Mode Switch */}
            <div
              className="flex rounded-xl p-0.5 text-[12px]"
              style={{ backgroundColor: 'var(--anx-surface)' }}
            >
              {(
                [
                  ['single', Square, '单页'],
                  ['double', Columns2, '双页'],
                  ['webtoon', Rows3, '长条漫'],
                ] as const
              ).map(([m, Icon, label]) => (
                <button
                  key={m}
                  type="button"
                  data-testid={`comic-mode-${m}`}
                  onClick={() => updatePrefs({ mode: m })}
                  className="flex items-center gap-1 rounded-lg px-2.5 py-1 font-medium"
                  style={{
                    backgroundColor:
                      prefs.mode === m ? 'var(--anx-primary-container)' : 'transparent',
                    color:
                      prefs.mode === m
                        ? 'var(--anx-on-primary-container)'
                        : 'var(--anx-on-surface-variant)',
                  }}
                >
                  <Icon size={13} />
                  {label}
                </button>
              ))}
            </div>

            {/* Direction RTL/LTR */}
            <button
              type="button"
              data-testid="comic-dir-btn"
              onClick={() =>
                updatePrefs({ direction: prefs.direction === 'rtl' ? 'ltr' : 'rtl' })
              }
              className="flex h-8 items-center gap-1 rounded-lg border px-2.5 text-[12px] font-medium"
              style={{ borderColor: 'var(--anx-outline-variant)' }}
              title="切换阅读方向（日漫右→左 / 左→右）"
            >
              <ArrowLeftRight size={13} />
              {prefs.direction === 'rtl' ? '日漫 右→左' : '左→右'}
            </button>

            {/* Half-page Split */}
            {prefs.mode === 'single' && (
              <button
                type="button"
                data-testid="comic-split-btn"
                onClick={() => {
                  updatePrefs({ splitWide: !prefs.splitWide });
                  setSplitHalf(0);
                }}
                className="flex h-8 items-center gap-1 rounded-lg border px-2.5 text-[12px] font-medium"
                style={{
                  backgroundColor: prefs.splitWide
                    ? 'var(--anx-primary)'
                    : 'transparent',
                  color: prefs.splitWide
                    ? 'var(--anx-on-primary)'
                    : 'var(--anx-on-surface)',
                  borderColor: prefs.splitWide
                    ? 'var(--anx-primary)'
                    : 'var(--anx-outline-variant)',
                }}
                title="自动将横向双页跨页图裁分为左右半页阅读"
              >
                <Scissors size={13} />
                裁分半页
              </button>
            )}

            {/* Fit & Zoom */}
            <button
              type="button"
              onClick={() =>
                updatePrefs({
                  fit:
                    prefs.fit === 'contain'
                      ? 'fit-width'
                      : prefs.fit === 'fit-width'
                        ? 'fit-height'
                        : 'contain',
                })
              }
              className="flex h-8 items-center gap-1 rounded-lg border px-2 text-[12px]"
              style={{ borderColor: 'var(--anx-outline-variant)' }}
              title="适配模式"
            >
              <Maximize2 size={13} />
              {prefs.fit === 'contain' ? '适屏' : prefs.fit === 'fit-width' ? '适宽' : '适高'}
            </button>

            <button
              type="button"
              onClick={() =>
                updatePrefs({ zoom: Math.max(1, Number((prefs.zoom - 0.25).toFixed(2))) })
              }
              className="flex h-8 w-8 items-center justify-center rounded-lg hover:opacity-80"
              title="缩小"
            >
              <ZoomOut size={15} />
            </button>
            <span className="w-10 text-center text-[12px] font-medium">
              {Math.round(prefs.zoom * 100)}%
            </span>
            <button
              type="button"
              onClick={() =>
                updatePrefs({ zoom: Math.min(3, Number((prefs.zoom + 0.25).toFixed(2))) })
              }
              className="flex h-8 w-8 items-center justify-center rounded-lg hover:opacity-80"
              title="放大"
            >
              <ZoomIn size={15} />
            </button>

            <button
              type="button"
              onClick={() => setShowThumbs((v) => !v)}
              className="flex h-8 w-8 items-center justify-center rounded-lg"
              style={{
                backgroundColor: showThumbs ? 'var(--anx-primary-container)' : 'transparent',
              }}
              title="页面缩略图"
            >
              <Grid size={16} />
            </button>
          </div>
        </header>
      )}

      {/* Remote SSE Progress Banner */}
      {remoteBanner && (
        <div
          className="flex items-center justify-between gap-3 px-4 py-2 text-[13px]"
          style={{
            backgroundColor: 'var(--anx-primary-container)',
            color: 'var(--anx-on-primary-container)',
          }}
        >
          <span>
            收到来自 <strong>{remoteBanner.sourceName}</strong> 的最新漫画进度：第{' '}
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
            <button type="button" onClick={() => setRemoteBanner(null)}>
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
            color: 'var(--anx-on-surface)',
          }}
        >
          <span>已同步跳转到远程进度</span>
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
        </div>
      )}

      {/* Main Comic Viewport */}
      <div className="relative flex min-h-0 flex-1 overflow-hidden">
        {manifestQuery.isLoading ? (
          <div className="flex flex-1 items-center justify-center text-[14px] opacity-70">
            正在解析漫画目录…
          </div>
        ) : manifestQuery.isError || !manifest ? (
          <div className="flex flex-1 flex-col items-center justify-center gap-2 text-center">
            <div className="font-semibold text-red-500">漫画加载失败</div>
            <div className="text-[13px] opacity-75">
              {String(manifestQuery.error ?? '无法读取 CBZ 目录')}
            </div>
          </div>
        ) : prefs.mode === 'webtoon' ? (
          <div
            ref={webtoonRef}
            onScroll={handleWebtoonScroll}
            onClick={() => setChromeVisible((v) => !v)}
            className="flex-1 overflow-y-auto px-2 py-4"
          >
            <div className="mx-auto flex max-w-4xl flex-col items-center gap-1">
              {manifest.pages.map((p) => (
                <div
                  key={p.index}
                  data-comic-page={p.index + 1}
                  className="flex w-full justify-center"
                >
                  <img
                    src={comicPageUrl(bookKey, p.index)}
                    alt={`第 ${p.index + 1} 页`}
                    loading="lazy"
                    draggable={false}
                    className="block select-none"
                    style={{
                      width: `${Math.round(100 * prefs.zoom)}%`,
                      maxWidth: `${Math.round(920 * prefs.zoom)}px`,
                    }}
                  />
                </div>
              ))}
            </div>
          </div>
        ) : (
          <div
            onClick={handleCanvasClick}
            className="flex flex-1 cursor-pointer items-center justify-center overflow-auto p-3"
          >
            <div
              className={
                prefs.mode === 'double'
                  ? 'flex items-center justify-center gap-1'
                  : 'flex items-center justify-center'
              }
            >
              {spreadPages.map((pNum) => (
                <ComicPageImage
                  key={`${pNum}-${activeSplitSide}`}
                  src={comicPageUrl(bookKey, pNum - 1)}
                  alt={`第 ${pNum} 页`}
                  pageIndex={pNum - 1}
                  fit={prefs.fit}
                  zoom={prefs.zoom}
                  splitSide={prefs.mode === 'single' ? activeSplitSide : 'full'}
                  onDimensions={handleDimensions}
                />
              ))}
            </div>
          </div>
        )}

        {/* Thumbnail Drawer */}
        {showThumbs && manifest && (
          <aside
            className="flex w-72 shrink-0 flex-col border-l"
            style={{
              backgroundColor: 'var(--anx-surface-container)',
              color: 'var(--anx-on-surface)',
              borderColor: 'var(--anx-outline-variant)',
            }}
          >
            <div
              className="flex items-center justify-between border-b px-4 py-3"
              style={{ borderColor: 'var(--anx-outline-variant)' }}
            >
              <span className="font-semibold text-[14.5px]">全部页面（{pageCount}）</span>
              <button type="button" onClick={() => setShowThumbs(false)}>
                <X size={16} />
              </button>
            </div>
            <div className="grid flex-1 grid-cols-2 gap-2 overflow-y-auto p-3">
              {manifest.pages.map((p) => {
                const pNum = p.index + 1;
                const active = pNum === currentPage;
                return (
                  <button
                    key={p.index}
                    type="button"
                    onClick={() => goToPage(pNum)}
                    className="flex flex-col items-center gap-1 rounded-xl p-1.5"
                    style={{
                      backgroundColor: active
                        ? 'var(--anx-primary-container)'
                        : 'var(--anx-surface)',
                      border: `1.5px solid ${active ? 'var(--anx-primary)' : 'var(--anx-outline-variant)'}`,
                    }}
                  >
                    <img
                      src={comicPageUrl(bookKey, p.index)}
                      alt={`P.${pNum}`}
                      loading="lazy"
                      className="h-28 w-full rounded object-contain"
                    />
                    <span className="text-[11px] font-medium">第 {pNum} 页</span>
                  </button>
                );
              })}
            </div>
          </aside>
        )}
      </div>

      {/* Bottom Scrubber */}
      {chromeVisible && pageCount > 0 && (
        <footer
          className="flex shrink-0 items-center gap-3 border-t px-4 py-2"
          style={{
            backgroundColor: 'var(--anx-surface-container)',
            color: 'var(--anx-on-surface)',
            borderColor: 'var(--anx-outline-variant)',
          }}
        >
          <button
            type="button"
            onClick={prefs.direction === 'rtl' ? stepForward : stepBackward}
            className="flex h-8 w-8 items-center justify-center rounded-lg hover:opacity-80"
            title={prefs.direction === 'rtl' ? '下一页（左翻）' : '上一页'}
          >
            <ChevronLeft size={18} />
          </button>

          <input
            type="range"
            min={1}
            max={pageCount}
            value={currentPage}
            onChange={(e) => goToPage(Number(e.target.value))}
            dir={prefs.direction}
            className="flex-1 accent-[var(--anx-primary)]"
            aria-label="漫画页码进度条"
          />

          <span className="shrink-0 text-[12.5px] font-medium">
            {currentPage} / {pageCount}（{Math.round((currentPage / pageCount) * 100)}%）
          </span>

          <button
            type="button"
            onClick={prefs.direction === 'rtl' ? stepBackward : stepForward}
            className="flex h-8 w-8 items-center justify-center rounded-lg hover:opacity-80"
            title={prefs.direction === 'rtl' ? '上一页（右翻）' : '下一页'}
          >
            <ChevronRight size={18} />
          </button>
        </footer>
      )}
    </div>
  );
}
