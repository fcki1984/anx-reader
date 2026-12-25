export type PageTurnStyle = 'slide' | 'scroll' | 'noAnimation' | 'curl';
export type WritingMode = 'auto' | 'horizontal' | 'vertical';
export type TextAlignment = 'auto' | 'justify' | 'left' | 'right' | 'center';

export interface ReaderStyleConfig {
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
}

export const DEFAULT_READER_STYLE: ReaderStyleConfig = {
  fontSize: 1.4,
  fontWeight: 400,
  lineHeight: 1.75,
  letterSpacing: 0,
  paragraphSpacing: 0.8,
  textIndent: 0,
  topMargin: 56,
  bottomMargin: 56,
  sideMargin: 7,
  maxColumnCount: 2,
  columnThreshold: 680,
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
};

const READER_STYLE_KEY = 'anx.web.readerStyle.v1';

export function loadReaderStyle(): ReaderStyleConfig {
  try {
    const raw = localStorage.getItem(READER_STYLE_KEY);
    if (!raw) return DEFAULT_READER_STYLE;
    return { ...DEFAULT_READER_STYLE, ...(JSON.parse(raw) as Partial<ReaderStyleConfig>) };
  } catch {
    return DEFAULT_READER_STYLE;
  }
}

export function saveReaderStyle(style: ReaderStyleConfig) {
  try {
    localStorage.setItem(READER_STYLE_KEY, JSON.stringify(style));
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
  opts: { paper: string; ink: string; reduceMotion: boolean },
): Record<string, unknown> {
  return {
    reduceMotion: opts.reduceMotion,
    fontSize: cfg.fontSize,
    fontName: cfg.fontName,
    fontPath: cfg.fontPath,
    fontWeight: cfg.fontWeight,
    letterSpacing: cfg.letterSpacing,
    spacing: cfg.lineHeight,
    paragraphSpacing: cfg.paragraphSpacing,
    textIndent: cfg.textIndent,
    fontColor: cfg.customInkColor || opts.ink,
    backgroundColor: cfg.customPaperColor || opts.paper,
    topMargin: cfg.topMargin,
    bottomMargin: cfg.bottomMargin,
    sideMargin: cfg.sideMargin,
    justify: cfg.textAlign === 'justify',
    hyphenate: false,
    pageTurnStyle: cfg.pageTurnStyle,
    maxColumnCount: cfg.maxColumnCount,
    columnThreshold: cfg.columnThreshold,
    writingMode: cfg.writingMode,
    textAlign: cfg.textAlign,
    backgroundImage: '',
    bgimgBlur: 0,
    bgimgOpacity: 1,
    bgimgFit: 'cover',
    allowScript: false,
    customCSS: cfg.customCSS,
    customCSSEnabled: cfg.customCSSEnabled,
    useBookStyles: cfg.useBookStyles,
    headingFontSize: cfg.headingFontSize,
    codeHighlightTheme: 'off',
  };
}

export function buildReaderFrameUrl(opts: {
  bookUrl: string;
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
      convertChineseMode: 'none',
      bionicReadingMode: false,
    },
  };
  const sp = new URLSearchParams();
  sp.set('frameToken', opts.frameToken);
  for (const [k, v] of Object.entries(params)) {
    sp.set(k, JSON.stringify(v));
  }
  return `/reader-frame.html?${sp.toString()}`;
}
