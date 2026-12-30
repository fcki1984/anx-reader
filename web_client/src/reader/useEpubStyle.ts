import { readingInfo } from './readingPreferences';
import { useEffect, useMemo, useRef, useState } from 'react';
import { useQuery } from '@tanstack/react-query';
import { api } from '../api/client';
import { digest, fontId, useFontAssets } from '../theme/fonts';
export { digest, readerFonts } from '../theme/fonts';
import { useAnxTheme } from '../theme/ThemeContext';
import { useSharedPreferences } from '../theme/sharedPreferences';
import { appearancePaper, resolveThemeTokens } from '../theme/readerPalette';
import {
  DEFAULT_READER_STYLE,
  safeCss,
  type ReaderStyleConfig,
} from './readerStyle';

type Fields = Record<string, unknown>;
function parse(data: unknown): Fields {
  try {
    const obj = JSON.parse(String(data));
    if (obj && !Array.isArray(obj) && typeof obj === 'object') return obj;
  } catch {
    /* Missing or old values do not invalidate other fields. */
  }
  return {};
}
const dimensions = {
  fontSize: [0.5, 3],
  fontWeight: [100, 900],
  lineHeight: [0, 3],
  letterSpacing: [-3, 7],
  paragraphSpacing: [0, 5],
  sideMargin: [0, 20],
  topMargin: [0, 200],
  bottomMargin: [0, 200],
  textIndent: [-0.5, 8],
  maxColumnCount: [0, 2],
  headingFontSize: [0.5, 2],
  columnThreshold: [400, 1200],
};
export const nativeColor = (hex: string) => 'FF' + hex.slice(1).toUpperCase();
export const webColor = (argb: unknown) =>
  typeof argb === 'string' && /^[a-f0-9]{8}$/i.test(argb) ? '#' + argb.slice(2) : null;
const simple = {
  autoAdjustReadingTheme: 'autoAdjustReadingTheme',
  pageTurnMode: 'pageTurnMode',
  pageTurningType: 'pageTurningType',
  swapPageTurnArea: 'swapPageTurnArea',
  customPageTurnConfig: 'customPageTurnConfig',
  writingMode: 'writingMode',
  textAlign: 'textAlignment',
  useBookStyles: 'useBookStyles',
  codeHighlightTheme: 'codeHighlightTheme',
  bgimgFit: 'bgimgFit',
} as const;

export async function cloudStyle(
  values: Fields,
  fonts: string[],
  images: string[],
): Promise<Partial<ReaderStyleConfig>> {
  const part: Fields = {};
  if (typeof values.followReadingAppearance === 'boolean')
    part.followReadingAppearance = values.followReadingAppearance;
  const style = parse(values.readStyle);
  for (const [k, [min, max]] of Object.entries(dimensions)) {
    const raw = style[k === 'textIndent' ? 'indent' : k];
    const value = Number(raw);
    if ((typeof raw === 'number' || (typeof raw === 'string' && raw.trim())) && value >= min && value <= max)
      part[k] = value;
  }
  for (const [k, key] of Object.entries(simple)) {
    if (typeof values[key] === typeof DEFAULT_READER_STYLE[k as keyof typeof simple]) part[k] = values[key];
  }
  const turn = values.pageTurnStyle;
  if (turn === 'curl' || ((turn === 'slide' || turn == null) && values.pageCurlEnabled === true))
    part.pageTurnStyle = 'curl';
  else if (turn === 'scroll' || turn === 'noAnimation' || turn === 'slide') part.pageTurnStyle = turn;
  const info = readingInfo(parse(values.readingInfo));
  if (info) part.readingInfo = info;
  if (typeof values.customCSS === 'string' && safeCss(values.customCSS)) part.customCSS = values.customCSS;
  if (typeof values.customCSSEnabled === 'boolean') part.customCSSEnabled = values.customCSSEnabled;
  const rules = parse(values.readingRules);
  if (typeof rules.bionicReading === 'boolean') part.bionicReading = rules.bionicReading;
  const mode = rules.convertChineseMode;
  if (mode === 's2t' || mode === 't2s' || mode === 'none') part.convertChineseMode = mode;
  const theme = parse(values.readTheme);
  if (webColor(theme.backgroundColor) && webColor(theme.textColor)) {
    part.paper = theme.paper;
    part.customPaperColor = theme.paper === 'app' ? null : webColor(theme.backgroundColor);
    part.customInkColor = theme.paper === 'app' ? null : webColor(theme.textColor);
  }
  const font = parse(values.font).name;
  if (font === 'book' || font === 'system') Object.assign(part, { fontName: font, fontPath: '' });
  else if (font && crypto.subtle) {
    const ids = await Promise.all(fonts.map(fontId));
    const name = fonts[ids.indexOf(String(font))];
    if (name) Object.assign(part, { fontName: name, fontPath: name });
  }
  const bg = parse(values.bgimg);
  if (bg.type) {
    if (typeof bg.enabled === 'boolean') part.bgimgEnabled = bg.enabled;
    if (bg.selectedMode === 'day' || bg.selectedMode === 'night' || bg.selectedMode === null)
      part.selectedMode = bg.selectedMode ?? undefined;
    const hashes =
      bg.type === 'localFile' && crypto.subtle ? await Promise.all(images.map((n) => digest(n))) : [];
    const resolve = (path: unknown) =>
      bg.type === 'assets' && typeof path === 'string'
        ? 'assets:' + path
        : images[hashes.indexOf(String(path))];
    const image = bg.type === 'none' ? '' : resolve(bg.path);
    if (image !== undefined)
      Object.assign(part, {
        bgimg: image,
        nightImage: resolve(bg.nightPath),
        bgimgBlur: bg.blur ?? 0,
        bgimgOpacity: bg.opacity ?? 1,
      });
  }
  return part;
}

// Patch only edited preferences. Keep native fields such as wordSpacing and
// fontFamily when writing a partial typography change from the browser.
export async function stylePatch(
  values: Fields,
  cfg: ReaderStyleConfig,
  edits: Partial<ReaderStyleConfig>,
  paper: string,
  ink: string,
): Promise<Fields> {
  const result: Fields = {};
  if ('followReadingAppearance' in edits) result.followReadingAppearance = cfg.followReadingAppearance;
  const dims = parse(values.readStyle);
  for (const key of Object.keys(dimensions) as (keyof typeof dimensions)[])
    if (key in edits) {
      dims[key === 'textIndent' ? 'indent' : key] = cfg[key];
      result.readStyle = JSON.stringify(dims);
    }
  for (const [key, name] of Object.entries(simple))
    if (key in edits) result[name] = cfg[key as keyof ReaderStyleConfig];
  if ('pageTurnStyle' in edits) {
    result.pageTurnStyle = cfg.pageTurnStyle === 'curl' ? 'slide' : cfg.pageTurnStyle;
    result.pageCurlEnabled = cfg.pageTurnStyle === 'curl';
  }
  if ('readingInfo' in edits) result.readingInfo = JSON.stringify(cfg.readingInfo);
  if ('customCSS' in edits && safeCss(cfg.customCSS)) result.customCSS = cfg.customCSS;
  if ('customCSSEnabled' in edits && safeCss(cfg.customCSS)) result.customCSSEnabled = cfg.customCSSEnabled;
  if ('convertChineseMode' in edits || 'bionicReading' in edits)
    result.readingRules = JSON.stringify({
      convertChineseMode: cfg.convertChineseMode,
      bionicReading: 'bionicReading' in edits ? cfg.bionicReading : parse(values.readingRules).bionicReading === true,
    });
  if ('customPaperColor' in edits || 'customInkColor' in edits || 'paper' in edits)
    result.readTheme = JSON.stringify({
      id: null,
      paper: cfg.paper,
      backgroundColor: nativeColor(cfg.customPaperColor || paper),
      textColor: nativeColor(cfg.customInkColor || ink),
      backgroundImagePath: '',
    });
  if ('fontName' in edits) {
    const name = cfg.fontName;
    result.font = JSON.stringify(
      cfg.fontPath
        ? { name: await fontId(name) }
        : { name, label: name, path: name },
    );
  }
  const currentBg = parse(values.bgimg);
  if ('bgimg' in edits || 'bgimgOpacity' in edits || 'bgimgBlur' in edits || 'selectedMode' in edits ||
      ('bgimgEnabled' in edits && !!currentBg.type)) {
    if (!('bgimg' in edits) && currentBg.type) {
      // Changing visibility or mode must preserve both image references,
      // including files not yet available in this browser.
      result.bgimg = JSON.stringify({
        ...currentBg,
        ...('bgimgEnabled' in edits && { enabled: cfg.bgimgEnabled }),
        ...('selectedMode' in edits && { selectedMode: cfg.selectedMode ?? null }),
        ...('bgimgBlur' in edits && { blur: cfg.bgimgBlur }),
        ...('bgimgOpacity' in edits && { opacity: cfg.bgimgOpacity }),
      });
      return result;
    }
    const ref = async (n: string) => (n.startsWith('assets:') ? n.slice(7) : digest(n));
    result.bgimg = JSON.stringify({
      type: !cfg.bgimg ? 'none' : cfg.bgimg.startsWith('assets:') ? 'assets' : 'localFile',
      path: cfg.bgimg ? await ref(cfg.bgimg) : 'none',
      nightPath: cfg.nightImage ? await ref(cfg.nightImage) : null,
      enabled: cfg.bgimgEnabled,
      alignment: currentBg.alignment ?? 'center',
      selectedMode: cfg.selectedMode ?? null,
      blur: cfg.bgimgBlur,
      opacity: cfg.bgimgOpacity,
    });
  }
  return result;
}

// A slider draft made while a field was disputed is local only. It must
// never flush on unmount over the version just chosen in conflict review.
export function syncableEdits(edits: Partial<ReaderStyleConfig>, conflicts: string[]) {
  if (!conflicts.length) return edits;
  const blocked = new Set(conflicts);
  const fields: Record<string, string> = {
    ...simple,
    ...Object.fromEntries(Object.keys(dimensions).map((key) => [key, 'readStyle'])),
    bionicReading: 'readingRules', convertChineseMode: 'readingRules', fontName: 'font', fontPath: 'font',
    customPaperColor: 'readTheme', customInkColor: 'readTheme', paper: 'readTheme',
    bgimgOpacity: 'bgimg', bgimgBlur: 'bgimg', selectedMode: 'bgimg', nightImage: 'bgimg', bgimgEnabled: 'bgimg',
  };
  if (blocked.has('pageCurlEnabled')) blocked.add('pageTurnStyle');
  return Object.fromEntries(Object.entries(edits)
    .filter(([key]) => !blocked.has(fields[key] ?? key))) as Partial<ReaderStyleConfig>;
}

export function useEpubStyle() {
  const { tokens, prefs } = useAnxTheme();
  const { values, checked: ready, failed, saveSnapshot: save, conflicts, refresh } = useSharedPreferences('reading');
  const fonts = useFontAssets();
  const fontOptions = useMemo(() => fonts.data?.options ?? [], [fonts.data]);
  const images = useQuery({ queryKey: ['assets', 'bgimg'], queryFn: () => api.listAssets('bgimg') });
  const [base, setBase] = useState(DEFAULT_READER_STYLE);
  const [error, setError] = useState('');
  const [loaded, setLoaded] = useState(false);
  const pending = useRef<Partial<ReaderStyleConfig>>({});
  // An upload may outlive the controls and a later paper choice in the same reader.
  const backgroundEdit = useRef(0);
  const timer = useRef<number | undefined>(undefined);
  const last = useRef(base);
  const latest = useRef({ values, save, tokens, conflicts });
  latest.current = { values, save, tokens, conflicts };
  useEffect(() => {
    if (conflicts.length) pending.current = syncableEdits(pending.current, conflicts);
  }, [conflicts]);
  const { annotationColor: _color, annotationType: _type, ...typography } = values;
  const snapshot = JSON.stringify(typography);
  useEffect(() => {
    if (!ready) return;
    let live = true;
    const saved = JSON.parse(snapshot);
    void cloudStyle(
      saved,
      fontOptions.map((f) => f.name),
      images.data?.items.map((f) => f.name) ?? [],
    ).then((part) => {
      if (!live) return;
      // A remote reset must clear the old fields too. Never upload a missing
      // font, a system fallback, or a stale snapshot as a user selection.
      const next = { ...DEFAULT_READER_STYLE, ...part, ...pending.current };
      // In 2.1.6 a visible image or a pinned day/night pair took precedence
      // over the 'app' color source. Check the original reference even while
      // this browser is still loading its asset list. Never migrate on read.
      const bg = parse(saved.bgimg);
      const hasImage = bg.type && bg.type !== 'none' && bg.enabled !== false;
      next.followReadingAppearance ??= !hasImage && (
        next.paper === 'app'
          ? next.autoAdjustReadingTheme || !next.selectedMode
          : !next.paper && !next.customPaperColor && !next.autoAdjustReadingTheme && !next.selectedMode
      );
      last.current = next;
      setBase(next);
      setLoaded(true);
    });
    return () => {
      live = false;
    };
  }, [snapshot, ready, fontOptions, images.data, error]);

  const sending = useRef(false);
  const flush = async () => {
    window.clearTimeout(timer.current);
    const draft = pending.current;
    if (!Object.keys(draft).length || sending.current) return;
    sending.current = true;
    const { values, save, tokens } = latest.current;
    try {
      const patch = await stylePatch(values, last.current, draft, tokens.paper, tokens.ink);
      const before = Object.fromEntries(
        ['readStyle', 'readingInfo', 'readingRules', 'bgimg']
          .filter((key) => key in patch)
          .map((key) => [key, values[key] ?? null]),
      );
      if (Object.keys(before).length) patch._readingBase = before;
      if (Object.keys(patch).length) {
        const confirmed = await save(patch);
        latest.current = { ...latest.current, values: confirmed.values, conflicts: confirmed.conflicts };
      }
      // A newer drag may have arrived while this write was in flight. Drop
      // acknowledged fields only. Build its patch against the new snapshot.
      pending.current = Object.fromEntries(Object.entries(pending.current)
        .filter(([key, value]) => !(key in draft) || draft[key as keyof ReaderStyleConfig] !== value));
      setError('');
    } catch (e) {
      // A stale or uncertain request must not be replayed automatically on
      // unmount. Only fresh edits can create a new outgoing patch.
      pending.current = {};
      setError('排版未保存，请核对云库设置后重试。' + (e as Error).message);
    } finally {
      sending.current = false;
      if (Object.keys(pending.current).length) void flush();
    }
  };
  useEffect(() => {
    const finish = () => {
      if (document.visibilityState === 'hidden') void flush();
    };
    document.addEventListener('visibilitychange', finish);
    return () => {
      document.removeEventListener('visibilitychange', finish);
      backgroundEdit.current++;
      void flush();
    };
  }, []);
  const change = (patch: Partial<ReaderStyleConfig>) => {
    const next = { ...last.current, ...patch };
    last.current = next;
    setBase(next);
    pending.current = { ...pending.current, ...syncableEdits(patch, latest.current.conflicts) };
    window.clearTimeout(timer.current);
    // Coalesce typing and dragging. A discrete switch should already be on
    // its way to the library when the reader immediately closes the panel.
    if ('customCSS' in patch || Object.values(patch).some((value) => typeof value === 'number'))
      timer.current = window.setTimeout(flush, 200);
    else void flush();
  };
  const themes = useQuery({
    queryKey: ['themes'],
    queryFn: api.listThemes,
    enabled: !base.followReadingAppearance && base.autoAdjustReadingTheme && !base.paper,
  });
  // The sync key is a digest of a theme's colors. It does not encode the
  // source device's day/night order. Only the factory pair is unambiguous.
  const list = themes.data?.themes?.filter((t) => !t.isDeleted) ?? [];
  const factoryPair =
    list.length === 2 &&
    list.some(
      (t) => t.backgroundColor.toLowerCase() === 'fffbfbf3' && t.textColor.toLowerCase() === 'ff343434',
    ) &&
    list.some(
      (t) => t.backgroundColor.toLowerCase() === 'ff040404' && t.textColor.toLowerCase() === 'fffeffeb',
    );
  const appearance = appearancePaper(prefs, tokens.isDark);
  const themed = useMemo(() => {
    if (base.followReadingAppearance) {
      return {
        ...base,
        customPaperColor: tokens.paper,
        customInkColor: tokens.ink,
        bgimg: appearance.image,
        nightImage: undefined,
        bgimgEnabled: !!appearance.image,
        bgimgOpacity: 1,
        bgimgBlur: 0,
        bgimgFit: 'cover' as const,
      };
    }
    const night = base.autoAdjustReadingTheme ? tokens.isDark : base.selectedMode === 'night';
    // A user-selected manual day/night pair is separate from the live app
    // theme. Following the app includes pure black and custom seed colors.
    if (base.paper === 'app' && (base.autoAdjustReadingTheme || !base.selectedMode))
      return { ...base, customPaperColor: tokens.paper, customInkColor: tokens.ink };
    const paletteId = base.paper === 'app' ? prefs.paletteId : base.paper;
    if (paletteId) {
      const pair = resolveThemeTokens({ paletteId, isDark: night, trueDark: false, eInk: false });
      return { ...base, customPaperColor: pair.paper, customInkColor: pair.ink };
    }
    if (base.autoAdjustReadingTheme && factoryPair)
      return {
        ...base,
        customPaperColor: night ? '#040404' : '#FBFBF3',
        customInkColor: night ? '#FEFFEB' : '#343434',
      };
    return base;
  }, [base, appearance.image, prefs.paletteId, tokens.isDark, tokens.paper, tokens.ink, factoryPair]);
  // Resolve the version from the library's asset list, never a saved URL.
  const cfg = useMemo(
    () => ({
      ...themed,
      bgimgVersion: images.data?.items.find((image) => image.name === themed.bgimg)?.sha256 ?? null,
      nightImageVersion: images.data?.items.find((image) => image.name === themed.nightImage)?.sha256 ?? null,
    }),
    [themed, images.data],
  );
  return {
    cfg,
    manual: base,
    appearance,
    backgroundEdit,
    conflicts,
    unknownPair: !base.followReadingAppearance && !base.paper && base.autoAdjustReadingTheme && !factoryPair,
    change,
    fontOptions,
    fontError: fonts.isError,
    fontLoading: fonts.isPending,
    reloadFonts: () => { void fonts.refetch(); },
    images,
    loaded: loaded && ready,
    error: error || (failed ? '无法读取云端排版，请检查连接后重试。' : ''),
    flush,
    reloadPreferences: async () => {
      const result = await refresh();
      if (result.isSuccess) setError('');
    },
  };
}
