import { defaultInfo, defaultTaps, type PageTaps, type ReadingInfo } from './readingPreferences';
import type { PaletteId } from '../theme/readerPalette';
import { libraryStorageKey, libraryUrl } from '../api/client';
export type PageTurnStyle = 'slide' | 'scroll' | 'noAnimation' | 'curl';
export type WritingMode = 'auto' | 'horizontal-tb' | 'vertical-rl' | 'vertical-lr';
export type TextAlignment = 'auto' | 'justify' | 'left' | 'right' | 'center';

export interface ReaderStyleConfig extends PageTaps {
  readingInfo: ReadingInfo;
  autoAdjustReadingTheme: boolean;
  selectedMode?: 'day' | 'night';
  fontSize: number;
  fontWeight: number;
  lineHeight: number;
  letterSpacing: number;
  paragraphSpacing: number;
  textIndent: number;
  topMargin: number;
  bottomMargin: number;
  sideMargin: number;
  maxColumnCount: number;
  columnThreshold: number;
  pageTurnStyle: PageTurnStyle;
  writingMode: WritingMode;
  textAlign: TextAlignment;
  fontName: string;
  fontPath: string;
  useBookStyles: boolean;
  customPaperColor: string | null;
  customInkColor: string | null;
  customCSS: string;
  customCSSEnabled: boolean;
  headingFontSize: number;
  paper?: PaletteId | 'app';
  bgimg: string;
  nightImage?: string;
  // A null version means this library has no matching asset yet.
  // Never send content versions to preferences on other clients.
  bgimgVersion?: string | null;
  nightImageVersion?: string | null;
  bgimgOpacity: number;
  bgimgBlur: number;
  bgimgFit: 'cover' | 'stretch';
  convertChineseMode: 'none' | 's2t' | 't2s';
  codeHighlightTheme: string;
}

export const DEFAULT_READER_STYLE: ReaderStyleConfig = {
  ...defaultTaps,
  readingInfo: defaultInfo,
  autoAdjustReadingTheme: false,
  fontSize: 1.4,
  fontWeight: 400,
  lineHeight: 1.8,
  letterSpacing: 0,
  paragraphSpacing: 1,
  textIndent: 0,
  topMargin: 90,
  bottomMargin: 50,
  sideMargin: 6,
  maxColumnCount: 0,
  columnThreshold: 720,
  pageTurnStyle: 'slide',
  writingMode: 'auto',
  textAlign: 'justify',
  fontName: 'system',
  fontPath: '',
  useBookStyles: false,
  customPaperColor: null,
  customInkColor: null,
  customCSS: '',
  customCSSEnabled: false,
  headingFontSize: 1.0,
  bgimg: '',
  bgimgOpacity: 1,
  bgimgBlur: 0,
  bgimgFit: 'cover',
  convertChineseMode: 'none',
  codeHighlightTheme: 'off',
};

const READER_STYLE_KEY = 'anx.web.readerStyle.v1';

export function loadReaderStyle(): ReaderStyleConfig {
  try {
    const raw = localStorage.getItem(libraryStorageKey(READER_STYLE_KEY));
    if (!raw) return DEFAULT_READER_STYLE;
    const old = JSON.parse(raw);
    if (!('bgimg' in old) && old.maxColumnCount !== 1) old.maxColumnCount = 0;
    return { ...DEFAULT_READER_STYLE, ...old };
  } catch {
    return DEFAULT_READER_STYLE;
  }
}

export function saveReaderStyle(style: ReaderStyleConfig) {
  try {
    localStorage.setItem(libraryStorageKey(READER_STYLE_KEY), JSON.stringify(style));
  } catch {
    // ignore storage errors
  }
}

export interface PaperPreset {
  id: string;
  label: string;
  bg: string;
  fg: string;
}

export const PAPER_PRESETS: PaperPreset[] = [
  { id: 'theme', label: '跟随主题', bg: '', fg: '' },
  { id: 'warm', label: '羊皮纸', bg: '#FBFBF3', fg: '#343434' },
  { id: 'sepia', label: '护眼米黄', bg: '#F5ECD7', fg: '#433422' },
  { id: 'green', label: '豆沙青', bg: '#E3EDCD', fg: '#1F3A2C' },
  { id: 'night', label: '深夜', bg: '#161A1D', fg: '#D8DEE4' },
  { id: 'oled', label: '纯黑', bg: '#040404', fg: '#FEFFEB' },
];

export const HIGHLIGHT_COLORS = [
  { hex: '66CCFF', label: '晴空蓝' },
  { hex: 'FFEB3B', label: '暖阳黄' },
  { hex: '81C784', label: '嫩芽绿' },
  { hex: 'FF8A80', label: '珊瑚红' },
  { hex: 'CE93D8', label: '丁香紫' },
];

export function toFoliateStylePayload(
  cfg: ReaderStyleConfig,
  opts: {
    paper: string;
    ink: string;
    reduceMotion: boolean;
    isDark?: boolean;
    eInk?: boolean;
    fontUrl?: string;
  },
): Record<string, unknown> {
  const night = cfg.autoAdjustReadingTheme ? opts.isDark : cfg.selectedMode === 'night';
  const image = night && cfg.nightImage ? cfg.nightImage : cfg.bgimg;
  const version = night && cfg.nightImage ? cfg.nightImageVersion : cfg.bgimgVersion;
  const builtIn = image?.startsWith('assets:');
  const background = builtIn
    ? '/reader-paper/' + encodeURIComponent(image.slice(7))
    : libraryUrl('/api/assets/bgimg/' + encodeURIComponent(image) + (version ? '?v=' + version : ''));
  return {
    reduceMotion: opts.reduceMotion,
    fontSize: cfg.fontSize,
    fontName: cfg.fontPath && !opts.fontUrl ? 'system' : cfg.fontName,
    fontPath: opts.fontUrl || '',
    fontWeight: cfg.fontWeight,
    letterSpacing: cfg.letterSpacing,
    spacing: cfg.lineHeight,
    paragraphSpacing: cfg.paragraphSpacing,
    textIndent: cfg.textIndent,
    fontColor: opts.eInk ? opts.ink : cfg.customInkColor || opts.ink,
    backgroundColor: opts.eInk ? opts.paper : cfg.customPaperColor || opts.paper,
    topMargin: cfg.topMargin,
    bottomMargin: cfg.bottomMargin,
    sideMargin: cfg.sideMargin,
    justify: cfg.textAlign === 'justify',
    hyphenate: false,
    pageTurnStyle: opts.eInk && cfg.pageTurnStyle === 'curl' ? 'noAnimation' : cfg.pageTurnStyle,
    // Foliate interprets 2 as a forced spread, 0 as responsive up to two.
    maxColumnCount: cfg.maxColumnCount,
    columnThreshold: cfg.columnThreshold,
    writingMode: cfg.writingMode,
    textAlign: cfg.textAlign,
    backgroundImage:
      image && !opts.eInk && (builtIn || version !== null)
        ? new URL(background, location.origin).href.replaceAll('(', '%28').replaceAll(')', '%29')
        : 'none',
    bgimgBlur: cfg.bgimgBlur,
    bgimgOpacity: cfg.bgimgOpacity,
    bgimgFit: cfg.bgimgFit,
    allowScript: false,
    customCSS: safeCss(cfg.customCSS) ? cfg.customCSS : '',
    customCSSEnabled: cfg.customCSSEnabled,
    useBookStyles: cfg.useBookStyles,
    headingFontSize: cfg.headingFontSize,
    codeHighlightTheme: cfg.codeHighlightTheme,
  };
}

// Same exclusions as WorkPreferencesCodec. Never fetch resources from shared CSS.
export function safeCss(css: string) {
  return !/[@\\]|\/\*|url\s*\(|image(-set)?\s*\(|src\s*\(|:\/\/|file:|data:/i.test(css);
}

export function buildReaderFrameUrl(opts: {
  bookUrl: string;
  replaceText?: boolean;
  hostFile?: boolean;
  initialCfi: string;
  frameToken: string;
  stylePayload: Record<string, unknown>;
}): string {
  const params: Record<string, unknown> = {
    importing: false,
    url: opts.bookUrl,
    initialCfi: opts.initialCfi,
    initialTargetText: null,
    style: opts.stylePayload,
    readingRules: {
      replaceText: !!opts.replaceText,
      convertChineseMode: 'none',
      bionicReadingMode: false,
    },
  };
  const sp = new URLSearchParams();
  sp.set('frameToken', opts.frameToken);
  if (opts.hostFile) sp.set('hostFile', '1');
  for (const [k, v] of Object.entries(params)) {
    sp.set(k, JSON.stringify(v));
  }
  return `/reader-frame.html?${sp.toString()}`;
}
