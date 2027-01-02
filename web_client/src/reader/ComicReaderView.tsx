import { BookCabinetButton } from '../components/CabinetDialogs';
import { ReadingAlert } from '../components/ReadingSyncStatus';
import { PreferenceConflicts } from '../components/PreferenceConflicts';
import { useReaderExit } from './readerReturn';
import { stripBookmark, useComicGestures, type StripFocus } from './useComicGestures';
import { useNavigate } from 'react-router-dom';
import { type ReferenceProps, ReferencePane, useReferencePicker } from './ReferencePane';
import { referencePosition, sameEdition } from './referencePosition';
import type { NoteReference } from './noteReference';
import { isPageWheel, pageWheel } from './pageGestures';
import { useReaderBack } from './useReaderBack';
import { type RefObject, useCallback, useImperativeHandle, useEffect, useLayoutEffect, useMemo, useReducer, useRef, useState } from 'react';
import { useQuery, useQueryClient } from '@tanstack/react-query';
import { Columns2, ChevronDown, ArrowLeft, ChevronLeft, ChevronRight, Grid, Scaling, Pause, RotateCw, Settings2, Timer, X, ZoomIn, ZoomOut } from 'lucide-react';
import { api, ApiError, comicPageUrl, outbox } from '../api/client';
import type { CloudBook } from '../api/types';
import { useSharedPreferences } from '../theme/sharedPreferences';
import { useBookPreferences } from './useBookPreferences';
import { ComicSettings, comicPrefs, type ComicPrefs } from './ComicSettings';
import { ComicPageImage } from './ComicPageImage';
import { pageTurns, rotateScan, scanSize, scanTransform, type Scan } from './comicImage';
import { stripRotationFocus, stripSelection } from './comicStripSelection';
import { ComicLens } from './ComicLens';
import { encodeComicProgress, parseComicProgress } from './locators';
import { comicPosition, stripAtEnd, type ComicLocation } from './comicPosition';
import { useEditionDisplay } from './useEditionDisplay';
import { useResolvedProgress } from './useResolvedProgress';
import { useReadingClock } from './useReadingClock';

interface Props {
  book: CloudBook;
  initialCfiParam: string | null;
  reference?: ReferenceProps;
}
type ComicEdit = Partial<ComicPrefs> & {
  fit?: 'contain' | 'width' | 'height';
  light?: boolean;
};
const button =
  'flex h-9 min-w-9 shrink-0 items-center justify-center rounded-xl hover:bg-[var(--anx-surface)] disabled:opacity-30';
const panel = 'bg-[var(--anx-surface-container)] text-[var(--anx-on-surface)]';
function range(from: number, to: number) {
  return Array.from({ length: Math.max(0, to - from + 1) }, (_, i) => from + i);
}

// Only the primary pane may own the reader's history layer. A secondary
// comic delegates Back to the same parent as PDF and Foliate references.
function ComicBack({ back, layers }: {
  back: RefObject<(() => void) | null>;
  layers: Parameters<typeof useReaderBack>;
}) {
  const dismiss = useReaderBack(...layers);
  useImperativeHandle(back, () => dismiss);
  return null;
}

export function ComicParallelPane(props: ReferenceProps) {
  return (
    <section aria-label="参考阅读" data-comic-reference="" inert={props.inert}
      className="relative flex min-h-0 min-w-0 flex-1 flex-col border-t border-[var(--anx-outline-variant)] min-[640px]:landscape:border-l min-[640px]:landscape:border-t-0 min-[900px]:border-l min-[900px]:border-t-0">
      <ComicReaderView book={props.book} initialCfiParam={null} reference={props} />
    </section>
  );
}

export function ComicReaderView(props: Props) {
  const { book } = props;
  const exit = useReaderExit();
  const manifest = useQuery({
    queryKey: ['comicManifest', book.bookKey, book.fileSha256],
    queryFn: () => api.getComicManifest(book.bookKey),
  });
  const changed = book.fileSha256 && manifest.data?.etag &&
    manifest.data.etag !== `"cbz-manifest-${book.fileSha256}"`;
  const defaults = useSharedPreferences('comicPdf');
  const override = useBookPreferences(book);
  if (!changed && manifest.data?.pageCount && override.ready && (defaults.checked || defaults.failed)) {
    return (
      <Comic key={JSON.stringify([book.bookKey, book.fileSha256])} {...props} count={manifest.data.pageCount} unsupported={manifest.data.unsupportedImages} defaults={defaults.values} override={override} />
    );
  }
  return (
    <div className="flex h-full flex-col items-center justify-center gap-3">
      {changed ? (
        <span>漫画已更换，请重新打开。</span>
      ) : manifest.isError ? (
        <>
          <span>{manifest.error instanceof ApiError && manifest.error.code === 'invalid_cbz'
            ? manifest.error.message : '漫画目录加载失败'}</span>
          <button onClick={() => void manifest.refetch()}>重试</button>
        </>
      ) : (
        '正在打开漫画…'
      )}
      {props.reference ? <>
        <button onClick={props.reference.onChange}>更换参考书</button>
        <button onClick={props.reference.onClose}>结束并排阅读</button>
      </> : <button onClick={exit.leave}>{exit.label}</button>}
    </div>
  );
}

function SkippedScans({ counts }: { counts: Record<string, number> }) {
  const [closed, close] = useState(false);
  if (closed) return null;
  const total = Object.values(counts).reduce((a, n) => a + n, 0);
  if (!total) return null;
  return (
    <div role="status" className={panel + ' flex items-center gap-2 pl-3 pr-1 text-xs'}>
      <span className="min-w-0 flex-1">有 {total} 张图片未显示，暂不支持 {Object.entries(counts)
        .map(([ext, n]) => ext.toUpperCase() + ' × ' + n).join('、')}。页码按可显示的格式排列。</span>
      <button type="button" className={button} aria-label="关闭图片格式提醒" onClick={() => close(true)}><X size={15}/></button>
    </div>
  );
}

function Comic({
  book,
  initialCfiParam, reference,
  count, unsupported,
  defaults, override,
}: Props & { count: number; unsupported?: Record<string, number>; defaults: Record<string, unknown>; override: ReturnType<typeof useBookPreferences> }) {
  const exit = useReaderExit();
  const { bookKey, fileSha256 } = book;
  const [display, setDisplay] = useEditionDisplay('comic', book, !!reference);
  const [cursor] = useState(() => reference && referencePosition(book));
  const [other, setOther] = useState<{ book: CloudBook; passage?: NoteReference }>();
  const otherBack = useRef<() => void>(null);
  const back = useRef<() => void>(null);
  const dismissLayer = useCallback(() => back.current?.(), []);
  const activeSelection = useRef<(() => void) | null>(null);
  const navigate = useNavigate();
  const client = useQueryClient();
  const picker = useReferencePicker(book, !!other, book => setOther({ book }));
  const [checking, setChecking] = useState(false);
  const [failure, setFailure] = useState('');
  const shared = override.values;
  const remotePrefs = {
    comicDefaultMode: shared?.mode ?? defaults.comicDefaultMode,
    comicDefaultLayout: shared?.layout ?? defaults.comicDefaultLayout,
    comicDefaultWidth: shared?.width ?? defaults.comicDefaultWidth,
    comicDefaultTrim: shared?.trim ?? defaults.comicDefaultTrim,
    comicAutoFlipSeconds: shared?.comicAutoFlipSeconds ?? defaults.comicAutoFlipSeconds,
  };
  const prefs = comicPrefs({ ...remotePrefs, ...display.comic });
  const {
    comicDefaultMode: mode,
    comicDefaultLayout: layout,
    comicDefaultTrim: trim,
    comicDefaultWidth: width,
  } = prefs;
  const strip = mode === 'strip',
    rtl = mode === 'rtl';
  // Temporary zoom belongs to this visit. A new layout width starts at 100%.
  const [magnification, setMagnification] = useState({ width, zoom: 1 });
  const zoom = magnification.width === width ? magnification.zoom : 1;
  useLayoutEffect(() => {
    setMagnification({ width, zoom: 1 });
  }, [width]);
  const [loc, setLoc] = useState<ComicLocation>(() => {
    const restored = parseComicProgress(cursor?.read(reference?.fallback ?? '') ?? '');
    const saved = restored.total === count ? restored : parseComicProgress(initialCfiParam || book.lastReadPosition || '');
    const page = Math.min(
      count,
      Math.max(1, saved.total ? saved.page : Math.round(book.readingPercentage * count)),
    );
    return {
      page,
      fraction: saved.fraction,
      second: !strip && layout === 'split' && saved.fraction === 0.5,
    };
  });
  const { page, fraction, second } = loc;
  const [solo, setSolo] = useState<number>();
  const [whole, setWhole] = useState(false);
  // Change slots only after a readable screen. A slow turn reuses the actual
  // decoded image elements, including those recovered from a failed request.
  const [slot, setSlot] = useState(0);
  const [held, setHeld] = useState<ReturnType<typeof spread> | null>(null);
  const [screenReady, setScreenReady] = useState(false);
  const [autoFlip, setAutoFlip] = useState(false);
  const [turnEpoch, setTurnEpoch] = useState(0);
  const [pageVisible, setPageVisible] = useState(() => document.visibilityState !== 'hidden');
  const [toolbar, setToolbar] = useState<'default' | 'open' | 'hidden'>('default');
  const chrome = toolbar !== 'hidden';
  const [drawer, setDrawer] = useState<'settings' | 'thumb' | 'rotate' | 'zoom' | 'lens' | 'original' | null>(null);
  const [picked, setPicked] = useState<number>();
  const lens = drawer === 'lens' || drawer === 'original';
  const [factor, setFactor] = useState(2.5);
  const [diameter, setDiameter] = useState(146);
  const moveLens = useRef<(dx: number, dy: number) => void>(null);
  const choosing = strip && drawer === 'rotate';
  const [slider, setSlider] = useState<number | null>(null);
  const [jump, setJump] = useState('');
  const [rawScans, setScans] = useState<Map<number, Scan>>(() => new Map());
  const rotation = display.rotation;
  const scans = useMemo(() => {
    if (!rotation) return rawScans;
    return new Map([...rawScans].map(([n, info]) => [n, rotateScan(info, pageTurns(rotation, n))]));
  }, [rawScans, rotation]);
  const failedPreloads = useRef(new Set<number>());
  const [, preloadFailed] = useReducer((version) => version + 1, 0);
  const [size, setSize] = useState({ w: 1, h: 1, frameHeight: 1 });
  const frame = useRef<HTMLDivElement>(null);
  const root = useRef<HTMLDivElement>(null);
  const stage = useRef<HTMLDivElement>(null);
  const pane = useRef<HTMLDivElement>(null);
  const header = useRef<HTMLElement>(null);
  const toolbarHeight = () => header.current?.offsetHeight || 48;
  // Dismissing a drawer removes its focused button. Restore the comic's
  // keyboard target unless focus has already moved to another reader.
  useEffect(() => {
    if (reference && !drawer && document.activeElement === document.body) {
      pane.current?.focus({ preventScroll: true });
    }
  }, [!!reference, drawer]);
  const zoomFocus = useRef<StripFocus | undefined>(undefined);
  // For a one-page volume the cover is also the only chance to finish.
  const lastSaved = useRef({
    lastReadPosition: initialCfiParam || count === 1 ? book.lastReadPosition : encodeComicProgress(page, count, fraction),
    readingPercentage: !book.lastReadPosition && count > 1 ? page / count : book.readingPercentage,
  });
  // Accept a remote cursor verbatim. Rendering it (including a different
  // layout or viewport) must not issue a competing progress write.
  const accepted = useRef<ComicLocation | null>(
    !initialCfiParam && fraction > 0 && book.lastReadPosition === encodeComicProgress(page, count, fraction)
      ? loc : null,
  );
  useResolvedProgress(bookKey, (cfi, percentage) => {
    const saved = parseComicProgress(cfi);
    if (saved.total !== count || saved.page > count) return;
    readable.current = null;
    lastSaved.current = { lastReadPosition: cfi, readingPercentage: percentage };
    accepted.current = {
      page: saved.page,
      fraction: saved.fraction,
      second: !strip && layout === 'split' && saved.fraction === 0.5,
    };
    showPosition(accepted.current);
  }, !reference);
  const scan = scans.get(page);
  const split = !strip && layout === 'split' && !!scan && scan.width > scan.height;
  const dismissTool = drawer ? () => setDrawer(drawer === 'original' ? 'lens' : null)
    : split && whole ? () => setWhole(false) : undefined;
  useImperativeHandle(reference?.backRef, () => dismissTool ?? (() => reference?.onClose()));
  function stripHeight(n: number, scale: number) {
    const info = scans.get(n);
    const ratio = info
      ? (info.height - info.top - info.bottom) / (info.width - info.left - info.right)
      : 900 / 650;
    return Math.max(1, Math.round((size.w * width * scale * ratio) / 100));
  }
  // At narrow widths and small zoom levels a fixed four-page buffer can
  // end in the middle of the viewport. Grow only until it is covered.
  function stripPages(n: number) {
    let end = n;
    let filled = 0;
    while (end < count && (end < n + 4 || filled < size.h)) {
      filled += stripHeight(++end, zoom);
    }
    return range(Math.max(1, n - 2), end);
  }
  // The committed page and the drag preview must apply the same layout rules.
  function spread(n: number, back: boolean, full: boolean) {
    const start = n - (n % 2);
    const partner = n === start ? start + 1 : start;
    const maybePair = n !== solo && !strip && layout === 'pair' && n > 1 && partner <= count;
    const first = scans.get(n),
      other = scans.get(partner);
    const paired = !!(
      maybePair &&
      first &&
      first.width <= first.height &&
      // If the size probe failed, mount the other tile for real recovery.
      // Do not silently advance or save just the first half of a spread.
      (other ? other.width <= other.height : failedPreloads.current.has(partner))
    );
    const half = !strip && layout === 'split' && !full && first && first.width > first.height;
    const side = !half ? 'full' : back !== rtl ? 'right' : 'left';
    const pages = strip
      ? stripPages(n)
      : paired
        ? rtl
          ? [start + 1, start]
          : [start, start + 1]
        : [n];
    return { start, partner, maybePair, paired, side, pages };
  }
  const visible = spread(page, second, whole);
  const { start, partner, maybePair, paired, side, pages } = visible;
  const selected = picked && (strip || (paired && pages.includes(picked))) ? picked : page;
  function openTool(tool: 'rotate' | 'lens' | 'zoom' | 'thumb' | 'settings') {
    if (drawer === tool || (tool === 'lens' && lens)) return setDrawer(null);
    if (tool === 'thumb') {
      setThumb(thumbStart);
      setJump('');
    }
    if (tool === 'rotate' || tool === 'lens') {
      const current = strip ? stripSelection(root.current!, picked, choosing, toolbarHeight()).chosen : undefined;
      setPicked((choosing || lens) && picked ? picked : current ?? page);
    }
    setDrawer(tool);
  }
  const degrees = 90 * pageTurns(rotation, selected);
  const [undo, setUndo] = useState<{ before: typeof rotation; after: string | undefined; label: string }>();
  const canUndo = undo && undo.after === JSON.stringify(rotation);
  useEffect(() => {
    if (undo && !canUndo) setUndo(undefined);
  }, [undo, canUndo]);
  function applyRotation(next: typeof rotation) {
    zoomFocus.current = strip ? stripRotationFocus(root.current!, selected, toolbarHeight()) : undefined;
    setDisplay({ rotation: next });
    setWhole(false);
    if (!strip) setLoc({ page: selected, fraction: 0, second: false });
  }
  const undoButton = canUndo && (
    <button className={button + ' px-2'} onClick={() => {
      applyRotation(undo.before);
      setUndo(undefined);
    }}>{undo.label}</button>
  );
  function rotate(turns: number, all = false) {
    const next = { all: rotation?.all ?? 0, pages: { ...rotation?.pages } };
    if (all) {
      if (!window.confirm(`将全书所有原图页设为 ${turns * 90}°？这会覆盖逐页调整，原文件保持不变。`)) return;
      next.all = turns;
      next.pages = {};
    } else if (turns === next.all) delete next.pages[selected];
    else next.pages[selected] = turns;
    const value = next.all || Object.keys(next.pages).length ? next : undefined;
    if (JSON.stringify(value) === JSON.stringify(rotation)) return;
    setUndo({ before: rotation, after: JSON.stringify(value),
      label: all ? '撤销全书旋转' : `撤销第 ${selected} 页旋转` });
    applyRotation(value);
  }
  const finalPair = paired && partner === count;
  // A preload, thumbnail or drag preview can supply a size but never proves
  // that a displayed page loaded. Track the last readable position separately
  // so leaving on a broken page can still flush a pending strip position.
  const readable = useRef<(ReturnType<typeof comicPosition> & { page: number }) | null>(null);
  const [progress, setProgress] = useState(book.readingPercentage);
  const [paint, imageLoaded] = useReducer((version) => version + 1, 0);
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
    const measure = () => {
      if (el.clientWidth > 0 && el.clientHeight > 0) setSize({ w: el.clientWidth, h: el.clientHeight, frameHeight: frame.current!.clientHeight });
    };
    measure();
    const observer = new ResizeObserver(measure);
    // A zoom scrollbar must not look like a device rotation and reset the focal point.
    observer.observe(el, { box: 'border-box' });
    return () => observer.disconnect();
  }, []);

  async function edit(patch: ComicEdit | null) {
    if (reference) {
      if (!patch) {
        setDisplay(null);
        zoomFocus.current = undefined;
        setMagnification({ width, zoom: 1 });
      } else {
        const { fit, light, ...comic } = patch;
        setDisplay({
          comic: { ...display.comic, ...comic },
          ...(light !== undefined && { light }),
          ...(fit !== undefined && { fit }),
          ...(!strip && patch.comicDefaultWidth !== undefined && display.fit === 'height' && { fit: 'width' }),
        });
      }
      setSolo(undefined);
      setWhole(false);
      return;
    }
    if (!override.enabled) return;
    if (!patch) {
      if (!await override.save(null)) return;
      setDisplay(null);
      zoomFocus.current = undefined;
      setMagnification({ width, zoom: 1 });
    } else {
      const changes = {
        ...(patch.comicDefaultMode !== undefined && { mode: patch.comicDefaultMode }),
        ...(patch.comicDefaultLayout !== undefined && { layout: patch.comicDefaultLayout }),
        ...(patch.comicDefaultWidth !== undefined && { width: patch.comicDefaultWidth }),
        ...(patch.comicDefaultTrim !== undefined && { trim: patch.comicDefaultTrim }),
        ...(patch.comicAutoFlipSeconds !== undefined && { comicAutoFlipSeconds: patch.comicAutoFlipSeconds }),
      };
      if (Object.keys(changes).length) void override.save(changes);
      const fit = !strip && patch.comicDefaultWidth !== undefined && display.fit === 'height'
        ? 'width' : patch.fit;
      if (fit !== undefined || patch.light !== undefined) {
        setDisplay({ ...(fit !== undefined && { fit }), ...(patch.light !== undefined && { light: patch.light }) });
      }
    }
    setSolo(undefined);
    setWhole(false);
  }
  useEffect(() => { setScans(new Map()); }, [trim]);
  function showPosition(location: ComicLocation, skipPair = false) {
    if (location.page !== page || location.second !== second) {
      if (!strip && held?.pages.includes(location.page)) {
        setSlot(1 - slot);
        setHeld(null);
      } else if (!strip && screenReady && !visible.pages.includes(location.page)) {
        setSlot(1 - slot);
        setHeld(visible);
      }
      setScreenReady(false);
    }
    zoomFocus.current = undefined;
    setSlider(null);
    setSolo(skipPair ? location.page : undefined);
    setWhole(false);
    setLoc(location);
    setPicked(undefined);
    if (!lens) setDrawer(null);
  }
  function visit(next: number, offset = 0, back = false, skipPair = false) {
    if (next < 1 || next > count) return;
    showPosition({ page: next, fraction: offset, second: back }, skipPair);
  }
  function target(delta: number) {
    if (split && !whole && second === delta < 0) return page;
    return paired ? (delta > 0 ? start + 2 : start - 1) : page + delta;
  }
  const right = rtl ? -1 : 1;
  function step(delta: number) {
    setTurnEpoch((value) => value + 1);
    const next = target(delta);
    if (next === page) showPosition({ page, fraction: second ? 0 : 0.5, second: !second });
    else visit(next, 0, layout === 'split' && delta < 0);
  }
  useEffect(() => {
    const update = () => setPageVisible(document.visibilityState !== 'hidden');
    document.addEventListener('visibilitychange', update);
    return () => document.removeEventListener('visibilitychange', update);
  }, []);
  const { offset, edge, adjustZoom } = useComicGestures({
    root,
    stage,
    strip,
    zoom,
    disabled: (!!drawer && drawer !== 'zoom') || slider !== null,
    scope: JSON.stringify([
      strip ? null : page,
      side,
      mode,
      layout,
      paired,
      width,
      size,
      display.fit,
      pageTurns(rotation, page),
    ]),
    canTurn: (dir) => {
      const next = target(dir * right);
      return next >= 1 && next <= count;
    },
    turn: (dir) => step(dir * right),
    toggle: () => drawer === 'zoom' ? setDrawer(null) : setToolbar(chrome ? 'hidden' : 'open'),
    saveZoom: (zoom, focus) => {
      zoomFocus.current = focus;
      if (focus) setLoc(stripBookmark(focus, (n) => stripHeight(n, zoom)));
      setMagnification({ width, zoom });
    },
  });
  const interval = prefs.comicAutoFlipSeconds;
  useEffect(() => {
    if (strip) setHeld(null);
    if (strip || !interval) setAutoFlip(false);
  }, [strip, interval]);
  useEffect(() => {
    if (reference?.inert || picker.choosing || !autoFlip || strip || !interval || !screenReady || drawer || slider !== null ||
        offset || zoom !== 1 || !pageVisible) return;
    // The logical next page is the same in LTR and RTL. Only manual turns
    // translate the physical edge into the reading direction.
    if (target(1) > count) {
      setAutoFlip(false);
      return;
    }
    const timer = window.setTimeout(() => step(1), interval * 1000);
    return () => window.clearTimeout(timer);
  }, [reference?.inert, picker.choosing, autoFlip, interval, screenReady, drawer, slider, zoom, offset, pageVisible, turnEpoch,
    page, second, whole, split, paired, start, mode, layout, strip, count]);
  const delta = -Math.sign(offset) * right;
  const next = target(delta);
  const preview =
    offset !== 0 && next >= 1 && next <= count
      ? spread(next, next === page ? !second : delta < 0, false)
      : null;
  const wheel = useRef(pageWheel());
  function handle(event: KeyboardEvent) {
    if (event.defaultPrevented || event.isComposing || document.querySelector('dialog[open]')) return;
    if (event.key === 'Escape') {
      if (!chrome) setToolbar('open');
      return;
    }
    if (
      event.ctrlKey ||
      event.metaKey ||
      event.altKey ||
      (event.target instanceof HTMLElement &&
        (event.target.matches('input,textarea,select') ||
          (event.key === ' ' && event.target.matches('button'))))
    )
      return;
    if (drawer === 'lens' && event.key.startsWith('Arrow')) {
      event.preventDefault();
      moveLens.current?.(event.key === 'ArrowRight' ? 13 : event.key === 'ArrowLeft' ? -13 : 0,
        event.key === 'ArrowDown' ? 13 : event.key === 'ArrowUp' ? -13 : 0);
      return;
    }
    if (drawer && drawer !== 'zoom') return;
    if (event.key === 'ArrowRight') step(right);
    else if (event.key === 'ArrowLeft') step(-right);
    else if (event.key === 'PageDown' || event.key === ' ') step(1);
    else if (event.key === 'PageUp') step(-1);
    else if (event.key === '+' || event.key === '=') adjustZoom(zoom + 0.25);
    else if (event.key === '-') adjustZoom(zoom - 0.25);
    else return;
    event.preventDefault();
  }
  useEffect(() => {
    if (reference) return;
    const key = (event: KeyboardEvent) => {
      if (event.target instanceof Element && event.target !== document.body &&
          !event.target.closest('[data-comic-main]')) return;
      handle(event);
    };
    window.addEventListener('keydown', key);
    return () => window.removeEventListener('keydown', key);
  });

  useLayoutEffect(() => {
    zoomFocus.current = undefined;
  }, [width, size, strip]);
  // Preserve the top edge (Flutter's ComicProgress reference point) as
  // nearby estimates acquire dimensions, including when a tile leaves the DOM.
  useLayoutEffect(() => {
    const el = root.current!;
    if (strip) {
      // Refine estimates as previously unseen pages above the focus load.
      if (zoomFocus.current) {
        const top = stripBookmark(zoomFocus.current, (n) => stripHeight(n, zoom));
        if (top.page !== page || top.fraction !== fraction) {
          setLoc(top);
          return;
        }
      }
      const tile = el.querySelector<HTMLElement>('[data-comic-page="' + page + '"]');
      if (tile) {
        const top = tile.offsetTop + tile.offsetHeight * fraction;
        // Rewriting the current offset cancels WebKit's wheel animation.
        if (Math.abs(el.scrollTop - top) > 0.5) el.scrollTop = top;
      }
    }
  }, [strip, page, fraction, size, scans, width, zoom]);
  useLayoutEffect(() => {
    const el = root.current!;
    // A page turn starts a new horizontal view. Windowing the strip must
    // never reset either axis while scrolling from one tile to the next.
    if (!strip) el.scrollTop = zoom > 1 ? (el.scrollHeight - el.clientHeight) / 2 : 0;
    el.scrollLeft = zoom > 1 ? (el.scrollWidth - el.clientWidth) / 2 : rtl ? el.scrollWidth : 0;
  }, [strip, strip ? null : page, size.w, size.frameHeight, width, side, rtl, paired, display.fit, rotation]);

  function scroll() {
    const el = root.current;
    if (!strip || !el) return;
    if (accepted.current === loc) {
      const tile = el.querySelector<HTMLElement>('[data-comic-page="' + page + '"]');
      const target = tile && Math.min(el.scrollHeight - el.clientHeight, tile.offsetTop + tile.offsetHeight * fraction);
      if (target != null && Math.abs(el.scrollTop - target) <= 1) return;
    }
    for (const tile of el.querySelectorAll<HTMLElement>('[data-comic-page]')) {
      const offset = el.scrollTop - tile.offsetTop;
      if (offset < 0 || offset >= tile.offsetHeight) continue;
      const n = Number(tile.dataset.comicPage);
      if (n !== page || Math.abs(offset - tile.offsetHeight * fraction) > 1) {
        if (!drawer) setPicked(undefined);
        zoomFocus.current = undefined;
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
    const next = readable.current;
    if (cursor) {
      if (next) cursor.save(next.lastReadPosition);
      return;
    }
    if (!next || (lastSaved.current.lastReadPosition === next.lastReadPosition &&
        lastSaved.current.readingPercentage === next.readingPercentage)) return;
    lastSaved.current = next;
    void api.updateProgress(bookKey, {
      fileSha256: fileSha256 || undefined,
      lastReadPosition: next.lastReadPosition,
      readingPercentage: next.readingPercentage,
      chapterTitle: '第 ' + next.page + ' / ' + count + ' 页',
    }).catch(() => {
      if (lastSaved.current === next) lastSaved.current = { lastReadPosition: '', readingPercentage: 0 };
    });
  }
  // Wait for the selected page, not a hidden preload. Once the first
  // image is ready, ordinary page turns must not restart the session.
  const [started, setStarted] = useState(false);
  const activity = useReadingClock(bookKey, started && !reference, flush, undefined, fileSha256 || undefined);
  // A strip can be dismissed before its scroll debounce has expired.
  useLayoutEffect(() => () => {
    if (cursor && readable.current) cursor.save(readable.current.lastReadPosition);
  }, [cursor]);
  useLayoutEffect(() => {
    if (!scan || !stage.current) {
      setScreenReady(false);
      return;
    }
    const displayed = (n: number) => {
      const image = stage.current?.querySelector<HTMLImageElement>(`[data-comic-page="${n}"] img`);
      return image?.complete && image.naturalWidth > 0 && image.naturalHeight > 0;
    };
    if (!displayed(page) || (maybePair && scan.width <= scan.height && !scans.has(partner)) ||
        (paired && !displayed(partner))) {
      setScreenReady(false);
      return;
    }
    setScreenReady(true);
    setHeld(null);
    if (finalPair && accepted.current !== loc) {
      setLoc({ page: count, fraction: 0, second: false });
      return;
    }
    const end = strip && page === count && stripAtEnd(
      stage.current.querySelector<HTMLElement>('[data-comic-page="' + page + '"]'), root.current,
    );
    // Opening the lens reserves space for its controls. An already read
    // ending stays read until the reader actually scrolls backwards.
    const retainEnd = lens && strip && readable.current?.readingPercentage === 1 &&
      readable.current.lastReadPosition === encodeComicProgress(page, count, fraction);
    const position = accepted.current === loc ? lastSaved.current : comicPosition(loc, count, split, strip, end || retainEnd);
    setProgress(position.readingPercentage);
    readable.current = { ...position, page };
    if (!reference && !started) {
      outbox.markPosition(bookKey, { ...position, fileSha256 }, { first: true, accepts: (cfi) => {
        const cursor = parseComicProgress(cfi);
        return cursor.total === count && cursor.page <= count;
      } });
      setStarted(true);
    }
    if (!strip) {
      flush();
      return;
    }
    const timer = window.setTimeout(flush, 250);
    return () => window.clearTimeout(timer);
  }, [loc, scan, split, strip, paired, maybePair, partner, scans, finalPair, paint, size, zoom, width]);

  function loaded(n: number, img: HTMLImageElement) {
    failedPreloads.current.delete(n);
    if (scans.has(n)) return;
    const info = scanSize(img, trim);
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
    const turns = pageTurns(rotation, n);
    const h = original.height - original.top - original.bottom;
    // Split at the original centre even after asymmetric trimming. Both halves
    // include the middle pixel on an odd-width scan, like ComicReadingPage.
    const left = side === 'right' ? Math.floor(original.width / 2) : original.left;
    const end = side === 'left' ? Math.ceil(original.width / 2) : original.width - original.right;
    const w = end - left;
    const available = (size.w * width) / 100 / (paired ? 2 : 1);
    const scale =
      strip || display.fit === 'width'
        ? available / w
        : display.fit === 'height'
          ? size.h / h
          : Math.min(size.h / h, available / w);
    const widthPx = Math.max(1, Math.round(w * scale * zoom));
    const heightPx = strip ? stripHeight(n, zoom) : Math.max(1, Math.round(h * scale * zoom));
    return (
      <div
        key={n + ':' + trim}
        data-comic-page={view === visible ? n : undefined}
        data-comic-preview={view === visible ? undefined : n}
        data-comic-split={side}
        className={'relative shrink-0 ' + (choosing ? 'overflow-clip [&:not(:has(img))>button]:hidden' : 'overflow-hidden')}
        style={{ width: widthPx, height: heightPx }}
      >
        <ComicPageImage
          url={pageUrl(n)}
          page={n}
          active={view === visible && (!strip || n === page)}
          preview={view !== visible}
          failed={() => failedPreloads.current.add(n)}
          strip={strip}
          loaded={(img) => {
            loaded(n, img);
            if (view === visible && (n === page || paired)) imageLoaded();
          }}
          skip={n < count ? () => visit(n + 1, 0, false, paired && n === start) : undefined}
          style={{
            width: turns % 2 ? original.height * heightPx / h : (original.width / w) * 100 + '%',
            height: turns % 2 ? original.width * widthPx / w : (original.height / h) * 100 + '%',
            transformOrigin: 'top left',
            transform: scanTransform(turns),
            left: (-left / w) * 100 + '%',
            top: (-original.top / h) * 100 + '%',
            visibility: info && (strip || !held || view !== visible) ? 'visible' : 'hidden',
          }}
        />
        {choosing && view === visible && info && (
          <button
            aria-label={`选择第 ${n} 页原图`}
            aria-pressed={selected === n}
            onClick={(event) => {
              event.stopPropagation();
              setPicked(n);
            }}
            className="absolute inset-0 flex items-start justify-start border-transparent aria-pressed:border-4 aria-pressed:border-amber-400 aria-pressed:shadow-[inset_0_0_0_2px_#432800]"
          >
            <span style={{ top: toolbarHeight() + 8 }} className={'sticky ml-2 mt-2 rounded-full px-2 py-1 text-xs font-semibold ' +
              (selected === n ? 'bg-amber-400 text-black' : 'bg-black/70 text-white')}>
              {selected === n && '✓ '}第 {n} 页
            </span>
          </button>
        )}
      </div>
    );
  }
  const preload = new Set([page + 1, page - 1, ...(maybePair ? [partner, start + 2, start - 1] : [])]);
  if (preview?.maybePair) preload.add(preview.partner);
  const percent = progress >= 1 ? 100 : Math.min(99, Math.round(progress * 100));
  async function promote() {
    if (!reference || checking || !screenReady || !readable.current) return;
    const target = readable.current;
    setChecking(true);
    setFailure('');
    try {
      const current = await api.getBook(bookKey);
      if (!sameEdition(book, current)) throw Error();
      if (root.current) reference.onContinue(current, target.lastReadPosition);
    } catch {
      setFailure('参考漫画已删除、原件有变化或暂时无法访问。请重新选择。');
    } finally {
      setChecking(false);
    }
  }
  function resume(current: CloudBook, cfi: string) {
    setOther(undefined);
    if (sameEdition(book, current)) {
      const saved = parseComicProgress(cfi);
      if (saved.total === count) visit(saved.page, saved.fraction, !strip && layout === 'split' && saved.fraction === .5);
    } else {
      client.setQueryData(['book', current.bookKey], current);
      const params = new URLSearchParams({ cfi, sha: current.fileSha256 || '' });
      navigate('/read/' + encodeURIComponent(current.bookKey) + '?' + params);
    }
  }
  const compact = size.w < 620;
  const thumbStart = Math.floor((page - 1) / 12) * 12 + 1;
  const [thumb, setThumb] = useState(thumbStart);
  return (
    <div className="relative flex h-full min-h-0 min-w-0 flex-1 flex-col overflow-hidden min-[640px]:landscape:flex-row min-[900px]:flex-row">
    {!reference && <ComicBack back={back} layers={[
      picker.choosing && picker.close,
      dismissTool,
      other && (() => otherBack.current ? otherBack.current() : setOther(undefined)),
      toolbar === 'open' && (() => setToolbar('hidden')),
    ]} />}
    <div
      ref={pane}
      data-comic-main={reference ? undefined : ''}
      tabIndex={-1}
      onKeyDown={reference ? e => {
        if (e.key === 'Escape') return;
        e.stopPropagation();
        handle(e.nativeEvent);
      } : undefined}
      onPointerDownCapture={e => {
        if (e.target instanceof Element && e.target.closest('button,input,textarea,select,dialog')) return;
        e.currentTarget.focus({ preventScroll: true });
        (reference?.activeSelection ?? activeSelection).current?.();
      }}
      onWheelCapture={e => {
        if (e.target instanceof Element && e.target.closest('[data-testid="comic-viewport"]')) {
          e.currentTarget.focus({ preventScroll: true });
        }
      }}
      className="relative flex min-h-0 min-w-0 flex-1 flex-col overflow-hidden outline-none"
      style={{
        background: display.light ? '#f5f3ed' : '#111214',
        color: display.light ? '#222' : '#f1f3f5',
      }}
    >
      {reference && (
        <div className={panel + ' flex shrink-0 items-center gap-1 px-2 text-sm'}>
          <button title="更换参考书" className="flex h-10 min-w-0 flex-1 items-center" onClick={reference.onChange}>
            <span className="shrink-0 text-[var(--anx-primary)]">参考</span>
            <span className="ml-1 truncate">{book.title}</span><ChevronDown size={16} className="shrink-0" />
          </button>
          <button className={button + ' px-1 text-xs'} disabled={checking || !screenReady} onClick={promote}>从这里继续读</button>
          <button title="结束并排阅读" className={button} onClick={reference.onClose}><X size={18} /></button>
        </div>
      )}
      {unsupported && <SkippedScans counts={unsupported} />}
      {failure && <div role="alert" className={panel + ' p-2 text-sm'}>{failure}</div>}
      <div ref={frame} className="relative flex min-h-0 flex-1 flex-col">
      {chrome && (
        <header ref={header} className={panel + ' z-10 flex shrink-0 items-center py-1 ' + (lens ? '' : 'absolute inset-x-0 top-0 ') +
            (compact ? 'flex-wrap px-1 [&>button]:min-w-8' : 'gap-1 px-2')}>
          {!reference && <>
            <button className={button} title={exit.label} onClick={exit.leave}>
              <ArrowLeft size={18} />
            </button>
            <button className={button} title="并排阅读" onClick={() => void picker.compare()}>
              <Columns2 size={18} />
            </button>
          </>}
          <div className="min-w-0 flex-1 truncate text-sm font-medium">
            {!reference && book.title}
            {split && (
              <div className="text-xs opacity-70">
                {whole ? '完整跨页' : second ? '后半页' : '前半页'}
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
          {!reference && <ReadingAlert />}
          {!strip && (
            <button
              className={button}
              title={autoFlip ? '停止自动翻页' : interval ? '开始自动翻页' : '设置自动翻页间隔'}
              aria-pressed={autoFlip}
              onClick={() => {
                if (!interval) return setDrawer('settings');
                setTurnEpoch((value) => value + 1);
                setAutoFlip((value) => !value);
              }}
            >
              {autoFlip ? <Pause size={18} /> : <Timer size={18} />}
              {!compact && <span className="ml-1 text-xs">{autoFlip ? '暂停' : '自动翻页'}</span>}
            </button>
          )}
          <div role="group" aria-label="漫画阅读菜单" className={compact ? 'grid w-full grid-cols-5' : 'flex gap-1 [&>button]:min-w-14'}>
            {([
              ['zoom', '缩放', Scaling, '缩放'],
              ['rotate', '旋转漫画', RotateCw, '旋转'],
              ['lens', '放大镜', ZoomIn, '放大镜'],
              ['thumb', '页面缩略图', Grid, compact ? '缩略图' : '页面缩略图'],
              ['settings', '漫画阅读设置', Settings2, compact ? '设置' : '漫画阅读设置'],
            ] as const).map(([tool, title, Icon, text]) => (
              <button key={tool} title={title} aria-label={tool === 'rotate' ? '旋转' : title}
                className="flex min-h-11 min-w-0 flex-col items-center justify-center gap-1 rounded-xl px-1 text-xs leading-tight hover:bg-[var(--anx-surface)] disabled:opacity-30 aria-pressed:bg-[var(--anx-primary-container)] aria-pressed:text-[var(--anx-on-primary-container)]"
                aria-description={tool === 'lens' ? '移动鼠标、拖动镜面或按方向键查看局部原图' : undefined}
                aria-pressed={tool === 'lens' ? lens : drawer === tool}
                disabled={(tool === 'rotate' || (tool === 'lens' && !lens)) && (!screenReady || !fileSha256)}
                onClick={() => openTool(tool)}>
                <Icon size={19} />{text}
              </button>
            ))}
          </div>
        </header>
      )}
      <div className="relative flex min-h-0 flex-1 flex-col">
      <div
        ref={root}
        data-testid="comic-viewport"
        className="relative min-h-0 flex-1 overscroll-contain select-none [scrollbar-width:none]"
        style={{
          overflow: offset ? 'hidden' : 'auto',
          overflowAnchor: 'none',
          cursor: lens ? 'crosshair' : undefined,
          touchAction: lens ? 'none' : choosing ? 'pan-x pan-y' : strip && zoom <= 1 ? 'pan-y' : 'none',
        }}
        inert={drawer === 'original'}
        onClick={drawer && drawer !== 'zoom' && !choosing && !lens ? () => setDrawer(null) : undefined}
        onScroll={strip ? scroll : undefined}
        onWheel={e => {
          const el = e.currentTarget;
          if (!(reference || other) || drawer || strip || !isPageWheel(e.nativeEvent) ||
              el.scrollHeight > el.clientHeight || el.scrollWidth > el.clientWidth) return;
          const delta = wheel.current(e.nativeEvent);
          if (delta) step(delta);
        }}
      >
        {(held && !strip ? [held, visible] : [visible]).map((view) => {
          const active = view === visible;
          return (
            <div
              key={active ? slot : 1 - slot}
              ref={active ? stage : undefined}
              data-comic-held={!active || undefined}
              aria-hidden={active ? undefined : true}
              className={
                'flex min-h-full w-max min-w-full items-center ' +
                (strip ? 'flex-col ' : 'justify-center ') +
                (active ? 'relative z-[2]' : 'pointer-events-none absolute left-0 top-0 z-[1]')
              }
              style={{ transform: active && offset ? 'translateX(' + offset + 'px)' : undefined }}
            >
              {view.pages.map((n) => tile(n, view))}
              {strip && pages.at(-1) === count && (
                <div
                  aria-hidden
                  className="shrink-0"
                  style={{ height: Math.max(0, size.h - stripHeight(count, zoom)) }}
                />
              )}
              {active && preview && (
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
          );
        })}
        {edge !== 0 && (
          <div
            aria-hidden
            className="pointer-events-none absolute inset-y-0 w-1 bg-[var(--anx-primary)]"
            style={edge < 0 ? { left: 0 } : { right: 0 }}
          />
        )}
        {!strip &&
          Array.from(preload)
            .filter((n) => n > 0 && n <= count && !pages.includes(n) && !scans.has(n) && !failedPreloads.current.has(n))
            .map((n) => (
              <img
                key={n + ':' + trim}
                hidden
                alt=""
                src={pageUrl(n)}
                fetchPriority="low"
                onLoad={(e) => loaded(n, e.currentTarget)}
                onError={() => {
                  failedPreloads.current.add(n);
                  preloadFailed();
                }}
              />
            ))}
      </div>
      {lens && <ComicLens viewport={root} move={moveLens} page={selected}
        choose={setPicked} rotation={rotation} url={pageUrl(selected, 'original')}
        ready={screenReady} full={drawer === 'original'} size={size}
        toggleFull={() => setDrawer(drawer === 'original' ? 'lens' : 'original')}
        factor={factor} setFactor={setFactor} diameter={diameter} setDiameter={setDiameter}
        close={() => setDrawer(null)} />}
      </div>
      {choosing && (
        <aside aria-label="旋转选中原图" className={panel + ' z-10 shrink-0 border-t border-[var(--anx-outline-variant)] px-2 py-1'}>
          <div className="mx-auto flex max-w-3xl flex-wrap items-center justify-between gap-x-2">
            <div className="flex flex-1 items-center gap-2 whitespace-nowrap">
              <button
                className="shrink-0 rounded-md bg-black/10"
                title="定位到选中原图"
                onClick={() => {
                  zoomFocus.current = { page: selected, fraction: 0.5, y: (size.h + toolbarHeight()) / 2 };
                  setLoc(stripBookmark(zoomFocus.current, (n) => stripHeight(n, zoom)));
                }}
              >
                <img alt={`第 ${selected} 页缩略图`} className="size-12 object-contain"
                  src={pageUrl(selected, 'thumb')} style={{ transform: `rotate(${degrees}deg)` }}/>
              </button>
              <div>
                <p role="status" className="text-sm font-semibold">第 {selected} 页 · {degrees}°</p>
                <p className="text-xs opacity-75">点图切换，点缩略图定位</p>
              </div>
            </div>
            <button title="关闭" className={button + ' sm:order-last'} onClick={() => setDrawer(null)}><X size={17} /></button>
            <div className="flex w-full flex-wrap items-center justify-between gap-x-1 text-xs sm:w-auto">
              <button className={button + ' gap-1 bg-[var(--anx-primary-container)] px-2 text-[var(--anx-on-primary-container)]'}
                onClick={() => rotate((degrees / 90 + 1) % 4)}>
                <RotateCw size={15}/>顺时针旋转 90°
              </button>
              <button className={button + ' px-1'} disabled={!degrees} onClick={() => rotate(0)}>恢复原图方向</button>
              <button className={button + ' px-1'} onClick={() => rotate(degrees / 90, true)}>应用到全书</button>
              {undoButton}
            </div>
          </div>
        </aside>
      )}
      {chrome && !choosing && (
        <footer className={panel + ' z-10 flex shrink-0 flex-wrap items-center gap-x-2 px-2 py-1.5 max-[410px]:gap-0 max-[410px]:px-1 ' +
            (lens ? '' : 'absolute inset-x-0 bottom-0')}>
          {drawer === 'zoom' && <div role="group" aria-label="整页缩放" className="flex w-full items-center justify-center gap-2 text-sm">
            整页缩放
            <button title="缩小" className={button} disabled={zoom <= 0.25} onClick={() => adjustZoom(zoom - .25)}>
              <ZoomOut size={17} />
            </button>
            <button title="恢复原始大小" className={button + ' px-1 text-xs tabular-nums'} onClick={() => adjustZoom(1)}>
              {Math.round(zoom * 100)}% · 还原
            </button>
            <button title="放大" className={button} disabled={zoom >= 5} onClick={() => adjustZoom(zoom + .25)}>
              <ZoomIn size={17} />
            </button>
            <button title="关闭缩放" className={button} onClick={() => setDrawer(null)}><X size={17}/></button>
          </div>}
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
            className="max-w-[35%] shrink-0 text-xs max-[410px]:pl-1"
            title="跳转到页码"
            onClick={() => openTool('thumb')}
          >
            {slider ?? (paired ? start + '–' + (start + 1) : page)} / {count} ·{' '}
            {slider === null ? percent : Math.round((slider / count) * 100)}%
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
      {drawer && !lens && drawer !== 'zoom' && !choosing && (
        <aside
          className={
            panel +
            ' absolute right-2 top-2 z-20 max-h-[96%] w-[min(94%,360px)] space-y-4 overflow-auto rounded-2xl p-4 shadow-xl'
          }
        >
          <div className="flex items-center justify-between font-semibold">
            {drawer === 'settings' ? (reference ? '漫画阅读 · 参考栏设置' : '漫画阅读 · 本书设置') : drawer === 'rotate' ? '旋转漫画' : '跳转到页码'}
            <button className={button} title="关闭" onClick={() => setDrawer(null)}>
              <X size={17} />
            </button>
          </div>
          {drawer === 'rotate' ? (
            <div className="space-y-3 text-sm">
              {paired && (
                <div className="flex gap-2">
                  {pages.map((n, i) => (
                    <button className={button + ' flex-1 aria-pressed:bg-[var(--anx-primary-container)]'} key={n}
                      aria-pressed={n === selected} onClick={() => setPicked(n)}>
                      {i ? '右页' : '左页'} · 第 {n} 页
                    </button>
                  ))}
                </div>
              )}
              <p role="status">第 {selected} 页 · {degrees}°，仅调整这张原图的显示方向。</p>
              <div className="flex flex-wrap gap-2">
                <button className={button + ' gap-1 px-2 bg-[var(--anx-primary-container)]'}
                  onClick={() => rotate((degrees / 90 + 1) % 4)}>
                  <RotateCw size={16}/>顺时针旋转 90°
                </button>
                <button className={button + ' px-2'} disabled={!degrees} onClick={() => rotate(0)}>恢复原图方向</button>
              </div>
              <button className={button + ' px-2'} onClick={() => rotate(degrees / 90, true)}>
                应用到全书（{degrees}°）
              </button>
              {undoButton}
              <p className="text-xs opacity-75">{reference ? '参考栏的旋转单独保存。' : '方向随本书版本保存。恢复书库默认设置时保留旋转。'}</p>
            </div>
          ) : drawer === 'settings' ? (
            <>
              <BookCabinetButton book={book} />
              {!reference && <PreferenceConflicts group="books" fields={override.conflicts} book={book} />}
              <fieldset disabled={!reference && !override.enabled} className="space-y-3">
              <ComicSettings prefs={prefs} edit={edit} />
              <p className="text-xs opacity-75" role="status">
                {reference ? '参考栏设置单独保存，不改变主阅读设置。' : override.message + ' 适配方式和背景随本书版本保存。'}缩放仅限本次阅读，调整画面宽度后恢复为 100%。
                {!strip && display.fit === 'height' && '当前按高度显示，调整画面宽度后会切换为适宽。'}
              </p>
              {!strip && (
                <label className="flex items-center justify-between text-sm">
                  适配方式
                  <select
                    value={display.fit ?? 'contain'}
                    className="rounded-lg bg-[var(--anx-surface)] p-2"
                    onChange={(e) => edit({ fit: e.target.value as ComicEdit['fit'] })}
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
                  checked={!!display.light}
                  onChange={(e) => edit({ light: e.target.checked })}
                />
              </label>
              <button
                className="w-full rounded-xl bg-[var(--anx-primary-container)] py-2 text-sm text-[var(--anx-on-primary-container)]"
                onClick={() => edit(null)}
              >
                {reference ? '恢复本书设置' : '恢复书库默认设置'}
              </button>
              </fieldset>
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
                      className="mx-auto mb-1 aspect-square w-full rounded-md object-contain"
                      style={{ transform: `rotate(${pageTurns(rotation, n) * 90}deg)` }}
                      src={pageUrl(n, 'thumb')}
                      fetchPriority="low"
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
    </div>
    {picker.picker}
    {other && <ReferencePane
      key={JSON.stringify([other.book.bookKey, other.book.filePath, other.book.fileSha256, other.passage?.cfi])}
      book={other.book} passage={other.passage}
      fallback={sameEdition(book, other.book) ? encodeComicProgress(page, count, fraction) : other.book.lastReadPosition}
      backRef={otherBack} activeSelection={activeSelection}
      onActivity={activity} onBack={dismissLayer}
      onChange={picker.change} onClose={() => setOther(undefined)}
      onOpenReference={(book, passage) => setOther({ book, passage })}
      onContinue={resume}
    />}
    </div>
  );
}
