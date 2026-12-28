import { readingInfo } from './readingPreferences';
import { useEffect, useMemo, useRef, useState } from 'react';
import { useQuery } from '@tanstack/react-query';
import { api, libraryUrl } from '../api/client';
import { useAnxTheme } from '../theme/ThemeContext';
import { useSharedPreferences } from '../theme/sharedPreferences';
import { resolveThemeTokens } from '../theme/readerPalette';
import {
  DEFAULT_READER_STYLE,
  loadReaderStyle,
  saveReaderStyle,
  safeCss,
  type ReaderStyleConfig,
} from './readerStyle';

export async function digest(text: string, algorithm = 'SHA-256') {
  if (!crypto.subtle) throw Error('请使用 HTTPS 或本机地址来匹配资源和书籍。');
  const bytes = await crypto.subtle.digest(algorithm, new TextEncoder().encode(text));
  return Array.from(new Uint8Array(bytes), (b) => b.toString(16).padStart(2, '0')).join('');
}

const sourceHan = 'SourceHanSerifSC-Regular.otf';

// Keep the bundled option local to the reader. Settings uses the original
// asset list so only files actually stored by the library can be removed.
export function readerFonts(items?: readonly { name: string }[]) {
  // Wait for the list before choosing a source for a same-named cloud font.
  if (!items) return [];
  const fonts = items.map(({ name }) => ({
    name,
    label: name,
    url: libraryUrl('/api/assets/font/' + encodeURIComponent(name)),
  }));
  if (!fonts.some((f) => f.name === sourceHan))
    fonts.unshift({
      name: sourceHan,
      label: '思源宋体',
      url: '/excerpt-card/' + sourceHan,
    });
  return fonts;
}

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
  const mode = parse(values.readingRules).convertChineseMode;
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
    const ids = await Promise.all(
      fonts.map(async (n) => 'anxFont_' + (await digest(n, 'SHA-1')).slice(0, 12)),
    );
    const name = fonts[ids.indexOf(String(font))];
    if (name) Object.assign(part, { fontName: name, fontPath: name });
  }
  const bg = parse(values.bgimg);
  if (bg.type) {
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
  if ('convertChineseMode' in edits)
    result.readingRules = JSON.stringify({
      convertChineseMode: cfg.convertChineseMode,
      bionicReading: parse(values.readingRules).bionicReading === true,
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
        ? { name: 'anxFont_' + (await digest(name, 'SHA-1')).slice(0, 12) }
        : { name, label: name, path: name },
    );
  }
  const currentBg = parse(values.bgimg);
  if ('bgimg' in edits || 'bgimgOpacity' in edits || 'bgimgBlur' in edits || 'selectedMode' in edits) {
    const ref = async (n: string) => (n.startsWith('assets:') ? n.slice(7) : digest(n));
    result.bgimg = JSON.stringify({
      type: !cfg.bgimg ? 'none' : cfg.bgimg.startsWith('assets:') ? 'assets' : 'localFile',
      path: cfg.bgimg ? await ref(cfg.bgimg) : 'none',
      nightPath: cfg.nightImage ? await ref(cfg.nightImage) : null,
      alignment: currentBg.alignment ?? 'center',
      selectedMode: cfg.selectedMode ?? null,
      blur: cfg.bgimgBlur,
      opacity: cfg.bgimgOpacity,
    });
    if (!('bgimg' in edits) && currentBg.type) {
      // Changing day/night must not discard a native asset that is unavailable here.
      result.bgimg = JSON.stringify({
        ...currentBg,
        ...('selectedMode' in edits && { selectedMode: cfg.selectedMode ?? null }),
        ...('bgimgBlur' in edits && { blur: cfg.bgimgBlur }),
        ...('bgimgOpacity' in edits && { opacity: cfg.bgimgOpacity }),
      });
    }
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
    convertChineseMode: 'readingRules', fontName: 'font', fontPath: 'font',
    customPaperColor: 'readTheme', customInkColor: 'readTheme', paper: 'readTheme',
    bgimgOpacity: 'bgimg', bgimgBlur: 'bgimg', selectedMode: 'bgimg', nightImage: 'bgimg',
  };
  if (blocked.has('pageCurlEnabled')) blocked.add('pageTurnStyle');
  return Object.fromEntries(Object.entries(edits)
    .filter(([key]) => !blocked.has(fields[key] ?? key))) as Partial<ReaderStyleConfig>;
}

export function useEpubStyle() {
  const { tokens, prefs } = useAnxTheme();
  const { values, ready, failed, save, conflicts } = useSharedPreferences('reading');
  const fonts = useQuery({ queryKey: ['assets', 'font'], queryFn: () => api.listAssets('font') });
  const fontOptions = useMemo(() => readerFonts(fonts.data?.items), [fonts.data]);
  const images = useQuery({ queryKey: ['assets', 'bgimg'], queryFn: () => api.listAssets('bgimg') });
  const [base, setBase] = useState(loadReaderStyle);
  const [error, setError] = useState('');
  const [loaded, setLoaded] = useState(false);
  const pending = useRef<Partial<ReaderStyleConfig>>({});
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
    void cloudStyle(
      JSON.parse(snapshot),
      fontOptions.map((f) => f.name),
      images.data?.items.map((f) => f.name) ?? [],
    ).then((part) => {
      if (!live) return;
      const next = { ...last.current, ...part, ...pending.current };
      if (last.current.customCSS !== next.customCSS) next.customCSSEnabled = false;
      last.current = next;
      setBase(next);
      saveReaderStyle(next);
      setLoaded(true);
    });
    return () => {
      live = false;
    };
  }, [snapshot, ready, fontOptions, images.data]);

  const flush = async () => {
    window.clearTimeout(timer.current);
    const draft = pending.current;
    if (!Object.keys(draft).length) return;
    const { values, save, tokens } = latest.current;
    try {
      const patch = await stylePatch(values, last.current, draft, tokens.paper, tokens.ink);
      if (draft !== pending.current) return;
      if (Object.keys(patch).length) await save(patch);
      if (draft === pending.current) pending.current = {};
      setError('');
    } catch (e) {
      setError('已在本机应用，云端未保存。' + (e as Error).message);
    }
  };
  useEffect(
    () => () => {
      void flush();
    },
    [],
  );
  const change = (patch: Partial<ReaderStyleConfig>) => {
    const next = { ...last.current, ...patch };
    last.current = next;
    setBase(next);
    saveReaderStyle(next);
    pending.current = { ...pending.current, ...syncableEdits(patch, latest.current.conflicts) };
    window.clearTimeout(timer.current);
    timer.current = window.setTimeout(flush, 350);
  };
  const themes = useQuery({
    queryKey: ['themes'],
    queryFn: api.listThemes,
    enabled: base.autoAdjustReadingTheme && !base.paper,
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
  const cfg = useMemo(() => {
    const night = base.autoAdjustReadingTheme ? tokens.isDark : base.selectedMode === 'night';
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
  }, [base, prefs.paletteId, tokens.isDark, factoryPair]);
  return {
    cfg,
    conflicts,
    unknownPair: !base.paper && base.autoAdjustReadingTheme && !factoryPair,
    change,
    fontOptions,
    fontError: fonts.isError,
    images,
    loaded: loaded && ready,
    error: failed ? '读取云端排版失败，已保留本机排版。' : error,
    flush,
  };
}
