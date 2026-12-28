import { PreferenceConflicts } from '../components/PreferenceConflicts';
import { useReaderExit } from './readerReturn';
import { comicZoom, useComicGestures } from './useComicGestures';
import { useReaderBack } from './useReaderBack';
import { useEffect, useLayoutEffect, useRef, useState } from 'react';
import { useQuery } from '@tanstack/react-query';
import { ArrowLeft, ChevronLeft, ChevronRight, Grid, Settings2, X, ZoomIn, ZoomOut } from 'lucide-react';
import { api, comicPageUrl, libraryStorageKey } from '../api/client';
import type { CloudBook, CloudSyncEvent } from '../api/types';
import { useSharedPreferences } from '../theme/sharedPreferences';
import { useBookPreferences } from './useBookPreferences';
import { ComicSettings, comicPrefs, type ComicPrefs } from './ComicSettings';
import { scanSize, type Scan } from './comicImage';
import { encodeComicProgress, parseComicProgress } from './locators';
import { useResolvedProgress } from './useResolvedProgress';
import { useReadingClock } from './useReadingClock';

interface Props {
  book: CloudBook;
  initialCfiParam: string | null;
  latestRemoteEvent: CloudSyncEvent | null;
}
type Location = { page: number; fraction: number; second: boolean };
type LocalPrefs = Partial<ComicPrefs> & {
  fit?: 'contain' | 'width' | 'height';
  light?: boolean;
  zoom?: number;
};
const button =
  'flex h-9 min-w-9 shrink-0 items-center justify-center rounded-xl hover:bg-[var(--anx-surface)] disabled:opacity-30';
const panel = 'bg-[var(--anx-surface-container)] text-[var(--anx-on-surface)]';
function read(key: string) {
  try {
    return JSON.parse(localStorage.getItem(key) ?? 'null');
  } catch {
    return null;
  }
}
function write(key: string, value: unknown) {
  try {
    localStorage.setItem(key, JSON.stringify(value));
  } catch {
    /* private browsing */
  }
}
function range(from: number, to: number) {
  return Array.from({ length: Math.max(0, to - from + 1) }, (_, i) => from + i);
}

export function ComicReaderView(props: Props) {
  const { book } = props;
  const exit = useReaderExit();
  const manifest = useQuery({
    queryKey: ['comicManifest', book.bookKey, book.fileSha256],
    queryFn: () => api.getComicManifest(book.bookKey),
  });
  const defaults = useSharedPreferences('comicPdf');
  const override = useBookPreferences(book);
  if (manifest.data?.pageCount && override.ready && (defaults.ready || defaults.failed)) {
    return (
      <Comic key={book.fileSha256} {...props} count={manifest.data.pageCount} defaults={defaults.values} override={override} />
    );
  }
  return (
    <div className="flex h-full flex-col items-center justify-center gap-3">
      {manifest.isError ? (
        <>
          <span>漫画目录加载失败</span>
          <button onClick={() => void manifest.refetch()}>重试</button>
        </>
      ) : (
        '正在打开漫画…'
      )}
      <button onClick={exit.leave}>{exit.label}</button>
    </div>
  );
}

function Comic({
  book,
  initialCfiParam,
  latestRemoteEvent,
  count,
  defaults, override,
}: Props & { count: number; defaults: Record<string, unknown>; override: ReturnType<typeof useBookPreferences> }) {
  const exit = useReaderExit();
  const { bookKey, fileSha256 } = book;
  const key = libraryStorageKey('comic.' + bookKey + '.' + fileSha256);
  const [local, setLocal] = useState<LocalPrefs>(() => read(key) ?? {});
  const shared = override.values;
  const remotePrefs = {
    comicDefaultMode: shared?.mode ?? defaults.comicDefaultMode,
    comicDefaultLayout: shared?.layout ?? defaults.comicDefaultLayout,
    comicDefaultWidth: shared?.width ?? defaults.comicDefaultWidth,
    comicDefaultTrim: shared?.trim ?? defaults.comicDefaultTrim,
  };
  const prefs = override.enabled && override.revision && !override.saving
    ? comicPrefs(remotePrefs) : comicPrefs({ ...defaults, ...local });
  const {
    comicDefaultMode: mode,
    comicDefaultLayout: layout,
    comicDefaultTrim: trim,
    comicDefaultWidth: width,
  } = prefs;
  const strip = mode === 'strip',
    rtl = mode === 'rtl';
  const zoom = comicZoom(local.zoom ?? 1);
  const [loc, setLoc] = useState<Location>(() => {
    const saved = parseComicProgress(initialCfiParam || book.lastReadPosition || '');
    const page = Math.min(
      count,
      Math.max(1, saved.total ? saved.page : Math.round(book.readingPercentage * count)),
    );
    return {
      page,
      fraction: saved.fraction,
      second: read(key + '.second') === page,
    };
  });
  const { page, fraction, second } = loc;
  const [whole, setWhole] = useState(false);
  const [toolbar, setToolbar] = useState<'default' | 'open' | 'hidden'>('default');
  const chrome = toolbar !== 'hidden';
  const [drawer, setDrawer] = useState<'settings' | 'thumb' | null>(null);
  const [slider, setSlider] = useState<number | null>(null);
  const [jump, setJump] = useState('');
  const [remote, setRemote] = useState<(Location & { name: string }) | null>(null);
  const [undo, setUndo] = useState<Location | null>(null);
  const [scans, setScans] = useState<Map<number, Scan | null>>(() => new Map());
  const [size, setSize] = useState({ w: 1, h: 1 });
  const root = useRef<HTMLDivElement>(null);
  const stage = useRef<HTMLDivElement>(null);
  // For a one-page volume the cover is also the only chance to finish.
  const lastSaved = useRef(
    initialCfiParam || count === 1 ? book.lastReadPosition : encodeComicProgress(page, count, fraction),
  );
  const lastEvent = useRef(latestRemoteEvent?.seq ?? 0);
  const conflict = useResolvedProgress(bookKey, (cfi) => {
    const saved = parseComicProgress(cfi);
    if (!saved.total || saved.page > count) return;
    lastSaved.current = encodeComicProgress(saved.page, count, saved.fraction);
    setRemote(null);
    visit(saved.page, saved.fraction);
  });
  const current = useRef(loc);
  current.current = loc;
  const scan = scans.get(page);
  const split = !strip && layout === 'split' && !!scan && scan.width > scan.height;
  useReaderBack(
    drawer && (() => setDrawer(null)),
    split && whole && (() => setWhole(false)),
    toolbar === 'open' && (() => setToolbar('hidden')),
  );
  // The committed page and the drag preview must apply the same layout rules.
  function spread(n: number, back: boolean, full: boolean) {
    const start = n - (n % 2);
    const partner = n === start ? start + 1 : start;
    const maybePair = !strip && layout === 'pair' && n > 1 && partner <= count;
    const first = scans.get(n),
      other = scans.get(partner);
    const paired = !!(
      maybePair &&
      first &&
      other &&
      first.width <= first.height &&
      other.width <= other.height
    );
    const half = !strip && layout === 'split' && !full && first && first.width > first.height;
    const side = !half ? 'full' : back !== rtl ? 'right' : 'left';
    const pages = strip
      ? range(Math.max(1, n - 2), Math.min(count, n + 4))
      : paired
        ? rtl
          ? [start + 1, start]
          : [start, start + 1]
        : [n];
    return { start, partner, maybePair, paired, side, pages };
  }
  const visible = spread(page, second, whole);
  const { start, partner, maybePair, paired, side, pages } = visible;
  // A pair keeps the same layout when anchored at either page. At the end,
  // use the last page as the bookmark, but only after both *visible* images
  // have loaded. Dimensions in scans can come from a preload or a drag preview.
  const finalPair = paired && partner === count;
  useLayoutEffect(() => {
    if (!finalPair) return;
    const images = Array.from(stage.current!.querySelectorAll<HTMLImageElement>('[data-comic-page] img'));
    const finish = () => {
      if (images.length === 2 && images.every((img) => img.complete && img.naturalWidth > 0)) {
        setLoc({ page: count, fraction: 0, second: false });
      }
    };
    images.forEach((img) => img.addEventListener('load', finish));
    finish();
    return () => images.forEach((img) => img.removeEventListener('load', finish));
  }, [finalPair, count, trim]);

  function pageUrl(n: number, variant = 'display') {
    return (
      comicPageUrl(bookKey, n - 1) +
      '&variant=' +
      variant +
      (fileSha256 ? '&v=' + encodeURIComponent(fileSha256) : '')
    );
  }

  useLayoutEffect(() => {
    const el = root.current!;
    const observer = new ResizeObserver(() => setSize({ w: el.clientWidth, h: el.clientHeight }));
    // A zoom scrollbar must not look like a device rotation and reset the focal point.
    observer.observe(el, { box: 'border-box' });
    return () => observer.disconnect();
  }, []);

  function edit(patch: LocalPrefs | null) {
    const next: LocalPrefs = patch ? { ...local, ...(override.enabled && override.revision ? prefs : {}), ...patch } : {};
    if (!patch) override.save(null);
    else {
      const changes = {
        ...(patch.comicDefaultMode !== undefined && {mode:patch.comicDefaultMode}),
        ...(patch.comicDefaultLayout !== undefined && {layout:patch.comicDefaultLayout}),
        ...(patch.comicDefaultWidth !== undefined && {width:patch.comicDefaultWidth}),
        ...(patch.comicDefaultTrim !== undefined && {trim:patch.comicDefaultTrim}),
      };
      if (Object.keys(changes).length) override.save(changes);
    }
    if (Boolean(next.comicDefaultTrim ?? defaults.comicDefaultTrim) !== trim) setScans(new Map());
    setLocal(next);
    write(key, next);
    if (!patch || !('zoom' in patch)) setWhole(false);
  }
  useEffect(() => { setScans(new Map()); }, [trim]);
  function adjustZoom(value: number) {
    const next = comicZoom(value);
    const el = root.current!;
    const x = (el.scrollLeft + el.clientWidth / 2) * (next / zoom);
    const y = (el.scrollTop + el.clientHeight / 2) * (next / zoom);
    stage.current!.style.scale = String(next);
    el.scrollLeft = x - el.clientWidth / 2;
    el.scrollTop = y - el.clientHeight / 2;
    edit({ zoom: next });
  }
  function visit(next: number, offset = 0, back = false) {
    if (next < 1 || next > count) return;
    setSlider(null);
    setWhole(false);
    setLoc({ page: next, fraction: offset, second: back });
    setDrawer(null);
  }
  function target(delta: number) {
    if (split && !whole && second === delta < 0) return page;
    return paired ? (delta > 0 ? start + 2 : start - 1) : page + delta;
  }
  function step(delta: number) {
    const next = target(delta);
    if (next === page) setLoc({ ...loc, second: !second });
    else visit(next, 0, layout === 'split' && delta < 0);
  }
  const right = rtl ? -1 : 1;
  const { offset, edge } = useComicGestures({
    root,
    stage,
    strip,
    zoom,
    disabled: !!drawer || slider !== null,
    scope: JSON.stringify([
      strip ? null : page,
      side,
      mode,
      layout,
      paired,
      width,
      size,
      local.fit,
      remote,
      conflict,
    ]),
    canTurn: (dir) => {
      const next = target(dir * right);
      return next >= 1 && next <= count;
    },
    turn: (dir) => step(dir * right),
    toggle: () => setToolbar(chrome ? 'hidden' : 'open'),
    saveZoom: (zoom) => edit({ zoom }),
  });
  const delta = -Math.sign(offset) * right;
  const next = target(delta);
  const preview =
    offset !== 0 && next >= 1 && next <= count
      ? spread(next, next === page ? !second : delta < 0, false)
      : null;
  useEffect(() => {
    const handle = (event: KeyboardEvent) => {
      if (event.defaultPrevented) return;
      if (event.key === 'Escape') {
        if (!chrome) setToolbar('open');
        return;
      }
      if (
        drawer ||
        event.ctrlKey ||
        event.metaKey ||
        event.altKey ||
        (event.target instanceof HTMLElement &&
          (event.target.matches('input,textarea,select') ||
            (event.key === ' ' && event.target.matches('button'))))
      )
        return;
      if (event.key === 'ArrowRight') step(right);
      else if (event.key === 'ArrowLeft') step(-right);
      else if (event.key === 'PageDown' || event.key === ' ') step(1);
      else if (event.key === 'PageUp') step(-1);
      else if (event.key === '+' || event.key === '=') adjustZoom(zoom + 0.25);
      else if (event.key === '-') adjustZoom(zoom - 0.25);
      else return;
      event.preventDefault();
    };
    window.addEventListener('keydown', handle);
    return () => window.removeEventListener('keydown', handle);
  });

  // Preserve the top edge (Flutter's ComicProgress reference point) as
  // nearby estimates acquire dimensions, including when a tile leaves the DOM.
  useLayoutEffect(() => {
    const el = stage.current!;
    if (strip) {
      const tile = el.querySelector<HTMLElement>('[data-comic-page="' + page + '"]');
      if (tile) el.scrollTop = tile.offsetTop + tile.offsetHeight * fraction;
    }
  }, [strip, page, fraction, size, scans, width]);
  useLayoutEffect(() => {
    const el = root.current!;
    // A saved high zoom can otherwise reopen entirely inside a letterbox margin.
    el.scrollTop = zoom > 1 ? (el.scrollHeight - el.clientHeight) / 2 : 0;
    el.scrollLeft = zoom > 1 ? (el.scrollWidth - el.clientWidth) / 2 : rtl ? el.scrollWidth : 0;
  }, [strip, page, size, width, side, rtl, paired, local.fit]);

  function scroll() {
    const el = stage.current;
    if (!strip || !el) return;
    for (const tile of el.querySelectorAll<HTMLElement>('[data-comic-page]')) {
      const offset = el.scrollTop - tile.offsetTop;
      if (offset < 0 || offset >= tile.offsetHeight) continue;
      const n = Number(tile.dataset.comicPage);
      if (n !== page || Math.abs(offset - tile.offsetHeight * fraction) > 1) {
        setLoc({
          page: n,
          fraction: offset / tile.offsetHeight,
          second: false,
        });
      }
      break;
    }
  }
  function flush() {
    if (!scan || finalPair || remote || conflict) return;
    const cfi = encodeComicProgress(page, count, fraction);
    if (lastSaved.current === cfi) return;
    lastSaved.current = cfi;
    void api
      .updateProgress(bookKey, {
        lastReadPosition: cfi,
        readingPercentage: page / count,
        chapterTitle: '第 ' + page + ' / ' + count + ' 页',
      })
      .catch(() => {
        if (lastSaved.current === cfi) lastSaved.current = '';
      });
  }
  // Wait for the selected page, not a hidden preload. Once the first
  // image is ready, ordinary page turns must not restart the session.
  const [started, setStarted] = useState(false);
  useEffect(() => {
    if (scan) setStarted(true);
  }, [scan]);
  useReadingClock(bookKey, started, flush);
  useEffect(() => {
    if (!scan) return;
    if (split || read(key + '.second') !== page) write(key + '.second', split && second ? page : null);
    if (!strip || !navigator.onLine) {
      flush();
      return;
    }
    const timer = window.setTimeout(flush, 250);
    return () => window.clearTimeout(timer);
  }, [loc, scan, split, strip, finalPair, remote, conflict]);
  useEffect(() => {
    if (!latestRemoteEvent || latestRemoteEvent.seq <= lastEvent.current) return;
    lastEvent.current = latestRemoteEvent.seq;
    for (const ch of latestRemoteEvent.changes) {
      if (ch.type !== 'book.progress' || ch.bookKey !== bookKey || !ch.lastReadPosition) continue;
      const parsed = parseComicProgress(ch.lastReadPosition);
      if (!parsed.total || parsed.page > count) continue;
      if (
        parsed.page === current.current.page &&
        Math.abs(parsed.fraction - current.current.fraction) <= 0.000001
      ) {
        lastSaved.current = encodeComicProgress(parsed.page, count, parsed.fraction);
        setRemote(null);
      } else {
        setRemote({
          page: parsed.page,
          fraction: parsed.fraction,
          second: false,
          name: latestRemoteEvent.sourceName || '其他设备',
        });
      }
    }
  }, [latestRemoteEvent, bookKey, count]);

  function loaded(n: number, img: HTMLImageElement | null) {
    if (scans.has(n) && !!img === !!scans.get(n)) return;
    const info = img ? scanSize(img, trim) : null;
    setScans((prev) => new Map(prev).set(n, info));
  }
  function tile(n: number, view = visible) {
    const { paired, side } = view;
    const info = scans.get(n);
    const original = info ?? {
      width: 650,
      height: 900,
      left: 0,
      right: 0,
      top: 0,
      bottom: 0,
    };
    const h = original.height - original.top - original.bottom;
    // Split at the original centre even after asymmetric trimming. Both halves
    // include the middle pixel on an odd-width scan, like ComicReadingPage.
    const left = side === 'right' ? Math.floor(original.width / 2) : original.left;
    const end = side === 'left' ? Math.ceil(original.width / 2) : original.width - original.right;
    const w = end - left;
    const available = (size.w * width) / 100 / (paired ? 2 : 1);
    const scale =
      strip || local.fit === 'width'
        ? available / w
        : local.fit === 'height'
          ? size.h / h
          : Math.min(size.h / h, available / w);
    const widthPx = Math.max(1, Math.round(w * scale));
    const heightPx = Math.max(1, Math.round(h * scale));
    return (
      <div
        key={n + ':' + trim}
        data-comic-page={view === visible ? n : undefined}
        data-comic-preview={view === visible ? undefined : n}
        data-comic-split={side}
        className="relative shrink-0 overflow-hidden"
        style={{ width: widthPx, height: heightPx }}
      >
        {info === null ? (
          <div
            className="sticky top-0 flex min-h-40 flex-wrap items-center justify-center gap-3 text-sm"
            onClick={(e) => e.stopPropagation()}
          >
            第 {n} 页加载失败
            <button
              className="underline"
              onClick={() =>
                setScans((prev) => {
                  const next = new Map(prev);
                  next.delete(n);
                  return next;
                })
              }
            >
              重试
            </button>
            {n < count && (
              <button className="underline" onClick={() => visit(n + 1)}>
                跳过此页
              </button>
            )}
          </div>
        ) : (
          <img
            src={pageUrl(n)}
            draggable={false}
            alt={'第 ' + n + ' 页'}
            onLoad={(e) => loaded(n, e.currentTarget)}
            onError={() => {
              if (view === visible) loaded(n, null);
            }}
            className="absolute max-w-none select-none"
            style={{
              width: (original.width / w) * 100 + '%',
              height: (original.height / h) * 100 + '%',
              left: (-left / w) * 100 + '%',
              top: (-original.top / h) * 100 + '%',
              visibility: info ? 'visible' : 'hidden',
            }}
          />
        )}
      </div>
    );
  }
  const preload = new Set([page + 1, page - 1, ...(maybePair ? [partner, start + 2, start - 1] : [])]);
  if (preview?.maybePair) preload.add(preview.partner);
  const thumbStart = Math.floor((page - 1) / 12) * 12 + 1;
  const [thumb, setThumb] = useState(thumbStart);
  return (
    <div
      className="relative flex h-full flex-col overflow-hidden"
      style={{
        background: local.light ? '#f5f3ed' : '#111214',
        color: local.light ? '#222' : '#f1f3f5',
      }}
    >
      {chrome && (
        <header className={panel + ' absolute inset-x-0 top-0 z-10 flex items-center gap-1 px-2 py-1.5'}>
          <button className={button} title={exit.label} onClick={exit.leave}>
            <ArrowLeft size={18} />
          </button>
          <div className="min-w-0 flex-1 truncate text-sm font-medium">
            {book.title}
            {split && (
              <div className="text-xs opacity-70">
                {whole ? '完整跨页' : second ? '后半页 · 仅本机' : '前半页 · 仅本机'}
              </div>
            )}
          </div>
          {split && (
            <button
              className={button + ' text-xs'}
              title={whole ? '恢复裁分' : '看整页'}
              onClick={() => setWhole(!whole)}
            >
              {whole ? '恢复裁分' : '看整页'}
            </button>
          )}
          <button
            title="缩小"
            className={button}
            disabled={zoom <= 1}
            onClick={() => adjustZoom(zoom - 0.25)}
          >
            <ZoomOut size={17} />
          </button>
          <button title="恢复原始大小" className="text-xs" onClick={() => adjustZoom(1)}>
            {Math.round(zoom * 100)}%
          </button>
          <button
            title="放大"
            className={button}
            disabled={zoom >= 5}
            onClick={() => adjustZoom(zoom + 0.25)}
          >
            <ZoomIn size={17} />
          </button>
          <button
            className={button}
            title="页面缩略图"
            onClick={() => {
              setThumb(thumbStart);
              setJump('');
              setDrawer('thumb');
            }}
          >
            <Grid size={17} />
          </button>
          <button className={button} title="漫画阅读设置" onClick={() => setDrawer('settings')}>
            <Settings2 size={18} />
          </button>
        </header>
      )}
      <div className={'absolute inset-x-0 z-10 ' + (chrome ? 'top-12' : 'top-0')}>
        {remote && !conflict && (
          <div className={panel + ' flex items-center justify-center gap-3 p-2 text-sm'}>
            <span>
              {remote.name} 读到第 {remote.page} 页
              {remote.fraction ? ' · 页内 ' + Math.round(remote.fraction * 100) + '%' : ''}
            </span>
            <button
              onClick={() => {
                setUndo(loc);
                lastSaved.current = encodeComicProgress(remote.page, count, remote.fraction);
                visit(remote.page, remote.fraction);
                setRemote(null);
              }}
            >
              立即跳转
            </button>
            <button
              className="shrink-0"
              onClick={() => {
                lastSaved.current = '';
                setRemote(null);
              }}
            >
              留在这里
            </button>
          </div>
        )}
        {undo && (
          <div className={panel + ' flex items-center justify-center gap-3 p-2 text-sm'}>
            <button
              onClick={() => {
                visit(undo.page, undo.fraction, undo.second);
                setUndo(null);
              }}
            >
              撤销回到第 {undo.page} 页
            </button>
            <button title="关闭撤销" onClick={() => setUndo(null)}>
              <X size={15} />
            </button>
          </div>
        )}
      </div>
      <div
        ref={root}
        data-testid={strip ? undefined : 'comic-viewport'}
        className="relative min-h-0 flex-1 overscroll-contain select-none [scrollbar-width:none]"
        style={{
          overflow: strip || offset ? 'hidden' : 'auto',
          touchAction: strip && zoom === 1 ? 'pan-y' : 'none',
        }}
        onClick={drawer ? () => setDrawer(null) : undefined}
      >
        <div
          ref={stage}
          data-testid={strip ? 'comic-viewport' : undefined}
          className={
            'relative flex min-h-full min-w-full origin-top-left items-center ' +
            (strip ? 'h-full flex-col overscroll-contain [scrollbar-width:none]' : 'w-max justify-center')
          }
          onScroll={strip ? scroll : undefined}
          style={{
            scale: zoom,
            transform: offset ? 'translateX(' + offset + 'px)' : undefined,
            overflow: strip ? (zoom === 1 ? 'auto' : 'hidden') : undefined,
            overflowAnchor: 'none',
            touchAction: strip && zoom === 1 ? 'pan-y' : 'none',
          }}
        >
          {pages.map((n) => tile(n))}
          {strip && <div aria-hidden className="shrink-0" style={{ height: Math.max(0, size.h - 1) }} />}
          {preview && (
            <div
              aria-hidden
              inert
              className="pointer-events-none absolute top-0 flex h-full w-full items-center justify-center"
              style={{ left: offset > 0 ? '-100%' : '100%' }}
            >
              {preview.pages.map((n) => tile(n, preview))}
            </div>
          )}
        </div>
        {edge !== 0 && (
          <div
            aria-hidden
            className="pointer-events-none absolute inset-y-0 w-1 bg-[var(--anx-primary)]"
            style={edge < 0 ? { left: 0 } : { right: 0 }}
          />
        )}
        {!strip &&
          Array.from(preload)
            .filter((n) => n > 0 && n <= count && !pages.includes(n) && !scans.has(n))
            .map((n) => (
              <img
                key={n + ':' + trim}
                hidden
                alt=""
                src={pageUrl(n)}
                fetchPriority="low"
                onLoad={(e) => loaded(n, e.currentTarget)}
                onError={() => {
                  /* Retry when the reader reaches this page. */
                }}
              />
            ))}
      </div>
      {chrome && (
        <footer className={panel + ' absolute inset-x-0 bottom-0 z-10 flex items-center gap-2 px-2 py-1.5'}>
          <button
            className={button}
            title={rtl ? '下一页' : '上一页'}
            disabled={target(-right) < 1 || target(-right) > count}
            onClick={() => step(-right)}
          >
            <ChevronLeft size={19} />
          </button>
          <input
            type="range"
            min={1}
            max={count}
            value={slider ?? page}
            disabled={count === 1}
            className="min-w-0 flex-1 accent-[var(--anx-primary)]"
            dir={rtl ? 'rtl' : 'ltr'}
            aria-label="漫画页码进度条"
            onPointerDown={(e) => {
              if (e.button !== 0) return;
              setSlider(page);
            }}
            onChange={(e) => {
              const next = Number(e.target.value);
              if (slider === null) visit(next);
              else setSlider(next);
            }}
            onPointerUp={(e) => {
              const next = Number(e.currentTarget.value);
              if (slider !== null && next !== page) visit(next);
              setSlider(null);
            }}
            onPointerCancel={() => setSlider(null)}
            onBlur={() => setSlider(null)}
          />
          <button
            className="shrink-0 text-xs"
            title="跳转到页码"
            onClick={() => {
              setThumb(thumbStart);
              setJump('');
              setDrawer('thumb');
            }}
          >
            {slider ?? (paired ? start + '–' + (start + 1) : page)} / {count} ·{' '}
            {Math.round(((slider ?? page) / count) * 100)}%
          </button>
          <button
            className={button}
            title={rtl ? '上一页' : '下一页'}
            disabled={target(right) < 1 || target(right) > count}
            onClick={() => step(right)}
          >
            <ChevronRight size={19} />
          </button>
        </footer>
      )}
      {drawer && (
        <aside
          className={
            panel +
            ' absolute right-2 top-2 z-20 max-h-[96%] w-[min(94%,360px)] space-y-4 overflow-auto rounded-2xl p-4 shadow-xl'
          }
        >
          <div className="flex items-center justify-between font-semibold">
            {drawer === 'settings' ? '本册阅读设置' : '跳转到页码'}
            <button className={button} title="关闭" onClick={() => setDrawer(null)}>
              <X size={17} />
            </button>
          </div>
          {drawer === 'settings' ? (
            <>
              <ComicSettings prefs={prefs} edit={edit} />
              <PreferenceConflicts group="books" fields={override.conflicts} book={book} />
              <p className="text-xs opacity-75" role="status">{override.message} 适配方式、缩放和背景仅在此浏览器生效。</p>
              {!strip && (
                <label className="flex items-center justify-between text-sm">
                  适配方式
                  <select
                    value={local.fit ?? 'contain'}
                    className="rounded-lg bg-[var(--anx-surface)] p-2"
                    onChange={(e) => edit({ fit: e.target.value as LocalPrefs['fit'] })}
                  >
                    <option value="contain">适屏</option>
                    <option value="width">适宽</option>
                    <option value="height">适高</option>
                  </select>
                </label>
              )}
              <label className="flex items-center justify-between text-sm">
                浅色背景
                <input
                  type="checkbox"
                  checked={!!local.light}
                  onChange={(e) => edit({ light: e.target.checked })}
                />
              </label>
              <button
                className="w-full rounded-xl bg-[var(--anx-primary-container)] py-2 text-sm text-[var(--anx-on-primary-container)]"
                onClick={() => edit(null)}
              >
                恢复书库默认设置
              </button>
            </>
          ) : (
            <>
              <form
                className="flex gap-2 text-sm"
                onSubmit={(e) => {
                  e.preventDefault();
                  visit(Number(jump));
                }}
              >
                <input
                  type="number"
                  aria-label="输入页码"
                  min={1}
                  max={count}
                  required
                  className="min-w-0 flex-1 rounded-xl bg-[var(--anx-surface)] p-2"
                  placeholder={'1–' + count}
                  value={jump}
                  onChange={(e) => setJump(e.target.value)}
                />
                <button className={button}>跳转</button>
              </form>
              <div className="grid grid-cols-3 gap-2">
                {range(thumb, Math.min(count, thumb + 11)).map((n) => (
                  <button
                    key={n}
                    aria-current={page === n ? 'page' : undefined}
                    className="rounded-lg p-1 text-xs aria-[current=page]:bg-[var(--anx-primary-container)]"
                    onClick={() => visit(n)}
                  >
                    <img
                      className="mb-1 h-24 w-full rounded-md object-contain"
                      src={pageUrl(n, 'thumb')}
                      alt=""
                    />
                    {n}
                  </button>
                ))}
              </div>
              <div className="flex justify-between text-sm">
                <button disabled={thumb <= 1} onClick={() => setThumb(thumb - 12)}>
                  上一组
                </button>
                {thumb}–{Math.min(count, thumb + 11)} / {count}
                <button disabled={thumb + 12 > count} onClick={() => setThumb(thumb + 12)}>
                  下一组
                </button>
              </div>
            </>
          )}
        </aside>
      )}
    </div>
  );
}
