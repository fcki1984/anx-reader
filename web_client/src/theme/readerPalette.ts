/**
 * 1:1 port of `lib/utils/reader_palette.dart` and `lib/utils/color_scheme.dart`
 * so Anx Reader Web matches the exact visual identity of Android/Windows clients.
 */
import { Hct, SchemeTonalSpot, hexFromArgb } from '@material/material-color-utilities';
export type AppPaletteId = PaletteId | `#${string}`;
export type PaletteId = 'pine' | 'indigo' | 'clay' | 'violet' | 'sea' | 'amber';
export type ThemeModePref = 'system' | 'light' | 'dark';

export interface PaletteSpec {
  id: PaletteId;
  label: string;
  seed: string;
  nightPrimary: string;
  nightOnPrimary: string;
  background: string;
  panel: string;
  ink: string;
  muted: string;
  tint: string;
  line: string;
  nightBackground: string;
  nightPanel: string;
  nightInk: string;
  nightMuted: string;
  nightTint: string;
  nightLine: string;
  paperDay: string;
  inkDay: string;
  paperNight: string;
  inkNight: string;
}

export const READER_PALETTES: Record<PaletteId, PaletteSpec> = {
  pine: {
    id: 'pine',
    label: '松绿',
    seed: '#146550',
    nightPrimary: '#98D9BF',
    nightOnPrimary: '#0B3529',
    background: '#FAF9F5',
    panel: '#FFFFFA',
    ink: '#202C28',
    muted: '#606B65',
    tint: '#E2EEE5',
    line: '#DEDFD7',
    nightBackground: '#151C1A',
    nightPanel: '#202A27',
    nightInk: '#E5EBE6',
    nightMuted: '#B3BFB9',
    nightTint: '#253D34',
    nightLine: '#39443F',
    paperDay: '#F1F5ED',
    inkDay: '#203E32',
    paperNight: '#15231E',
    inkNight: '#DCEADF',
  },
  indigo: {
    id: 'indigo',
    label: '靛蓝',
    seed: '#4055A1',
    nightPrimary: '#B7C5FF',
    nightOnPrimary: '#142755',
    background: '#F6F7FC',
    panel: '#FFFFFF',
    ink: '#21283C',
    muted: '#5C647B',
    tint: '#E6EAFB',
    line: '#DCE0ED',
    nightBackground: '#151923',
    nightPanel: '#222736',
    nightInk: '#E8EBFA',
    nightMuted: '#B3BCD5',
    nightTint: '#293553',
    nightLine: '#3B4156',
    paperDay: '#EFF2FB',
    inkDay: '#273957',
    paperNight: '#151E30',
    inkNight: '#DCE6FC',
  },
  clay: {
    id: 'clay',
    label: '陶土',
    seed: '#934330',
    nightPrimary: '#FFB6A4',
    nightOnPrimary: '#4B2115',
    background: '#FBF7F3',
    panel: '#FFFDFA',
    ink: '#382923',
    muted: '#715F55',
    tint: '#F5E6DB',
    line: '#E1D8CE',
    nightBackground: '#211917',
    nightPanel: '#2C2420',
    nightInk: '#F4E7E0',
    nightMuted: '#CEB8AE',
    nightTint: '#493027',
    nightLine: '#58443D',
    paperDay: '#FAEEE5',
    inkDay: '#563126',
    paperNight: '#2B1C19',
    inkNight: '#F4DDD3',
  },
  violet: {
    id: 'violet',
    label: '堇紫',
    seed: '#6D488E',
    nightPrimary: '#DABBF4',
    nightOnPrimary: '#34154D',
    background: '#F9F6FB',
    panel: '#FFFDFF',
    ink: '#302636',
    muted: '#695E72',
    tint: '#EEE5F6',
    line: '#E2DBE6',
    nightBackground: '#1D1923',
    nightPanel: '#272230',
    nightInk: '#F1E7F7',
    nightMuted: '#CABAD4',
    nightTint: '#453052',
    nightLine: '#514257',
    paperDay: '#F4EEF9',
    inkDay: '#44304E',
    paperNight: '#241B2C',
    inkNight: '#EADFF3',
  },
  sea: {
    id: 'sea',
    label: '海青',
    seed: '#126676',
    nightPrimary: '#90D9E5',
    nightOnPrimary: '#003842',
    background: '#F3F9F9',
    panel: '#FCFFFF',
    ink: '#182F33',
    muted: '#52676B',
    tint: '#D8EEF1',
    line: '#D4E3E4',
    nightBackground: '#122022',
    nightPanel: '#1C2A2D',
    nightInk: '#E0F0F1',
    nightMuted: '#AEC7CB',
    nightTint: '#1E4249',
    nightLine: '#354D53',
    paperDay: '#E8F4F3',
    inkDay: '#163E44',
    paperNight: '#10262A',
    inkNight: '#D6EBED',
  },
  amber: {
    id: 'amber',
    label: '琥珀',
    seed: '#81570E',
    nightPrimary: '#ECC37F',
    nightOnPrimary: '#422B00',
    background: '#FBF7ED',
    panel: '#FFFDF7',
    ink: '#352C1D',
    muted: '#6E624F',
    tint: '#F5E8CA',
    line: '#E6DFCD',
    nightBackground: '#211D15',
    nightPanel: '#2D271C',
    nightInk: '#F4EBD5',
    nightMuted: '#CEC0A6',
    nightTint: '#493816',
    nightLine: '#594D36',
    paperDay: '#F9F0D7',
    inkDay: '#523B1B',
    paperNight: '#292114',
    inkNight: '#F0E2C3',
  },
};

// Only the six named palettes ship matching artwork. A custom seed has
// its own paper and ink, and true black must stay black under the text.
export function appearancePaper(
  prefs: { paletteId: AppPaletteId; eInk: boolean; trueDark: boolean },
  isDark: boolean,
) {
  const palette = READER_PALETTES[prefs.paletteId as PaletteId];
  const label = palette?.label ?? '自定义';
  if (prefs.eInk) return { image: '', label: '墨水屏 · 黑字白底' };
  if (isDark && prefs.trueDark) return { image: '', label: label + ' · 纯黑' };
  return {
    image: palette ? 'assets:paper_' + palette.id + (isDark ? '_night.jpg' : '.jpg') : '',
    label: label + (isDark ? ' · 深色' : ' · 浅色') + (palette ? '纸纹' : ''),
  };
}

export interface ResolvedThemeTokens {
  isDark: boolean;
  primary: string;
  onPrimary: string;
  primaryContainer: string;
  onPrimaryContainer: string;
  surface: string;
  surfaceContainer: string;
  surfaceContainerHigh: string;
  onSurface: string;
  onSurfaceVariant: string;
  outlineVariant: string;
  paper: string;
  ink: string;
}

export function resolveThemeTokens(opts: {
  paletteId: AppPaletteId;
  isDark: boolean;
  trueDark: boolean;
  eInk: boolean;
}): ResolvedThemeTokens {
  if (opts.eInk) {
    return {
      isDark: false,
      primary: '#000000',
      onPrimary: '#FFFFFF',
      primaryContainer: '#EEEEEE',
      onPrimaryContainer: '#000000',
      surface: '#FFFFFF',
      surfaceContainer: '#FFFFFF',
      surfaceContainerHigh: '#EEEEEE',
      onSurface: '#000000',
      onSurfaceVariant: '#000000',
      outlineVariant: '#000000',
      paper: '#FFFFFF',
      ink: '#000000',
    };
  }

  const dark = opts.isDark;
  const p = READER_PALETTES[opts.paletteId as PaletteId];
  if (!p) {
    // Match Flutter ColorScheme.fromSeed and ReadingPaper. A seed is
    // not a foreground color: even pale yellow needs readable buttons.
    const scheme = new SchemeTonalSpot(Hct.fromInt(parseInt('ff' + opts.paletteId.slice(1), 16)), dark, 0);
    return {
      isDark: dark,
      primary: hexFromArgb(scheme.primary),
      onPrimary: hexFromArgb(scheme.onPrimary),
      primaryContainer: hexFromArgb(scheme.primaryContainer),
      onPrimaryContainer: hexFromArgb(scheme.onPrimaryContainer),
      surface: dark ? (opts.trueDark ? '#000000' : '#1C1C1E') : '#F2F2F7',
      surfaceContainer: dark ? '#2C2C2E' : '#FFFFFF',
      surfaceContainerHigh: hexFromArgb(scheme.surfaceContainerHigh),
      onSurface: hexFromArgb(scheme.onSurface),
      onSurfaceVariant: hexFromArgb(scheme.onSurfaceVariant),
      outlineVariant: hexFromArgb(scheme.outlineVariant),
      paper: dark && opts.trueDark ? '#000000' : hexFromArgb(scheme.surface),
      ink: hexFromArgb(scheme.onSurface),
    };
  }
  const primary = dark ? p.nightPrimary : p.seed;
  const surface = dark && opts.trueDark ? '#000000' : dark ? p.nightBackground : p.background;
  const panel = dark && opts.trueDark ? '#111111' : dark ? p.nightPanel : p.panel;
  const wash = dark ? p.nightTint : p.tint;

  return {
    isDark: dark,
    primary,
    onPrimary: dark ? p.nightOnPrimary : '#FFFFFF',
    primaryContainer: wash,
    onPrimaryContainer: primary,
    surface,
    surfaceContainer: panel,
    surfaceContainerHigh: 'color-mix(in srgb, ' + panel + ' 45%, ' + wash + ')',
    onSurface: dark ? p.nightInk : p.ink,
    onSurfaceVariant: dark ? p.nightMuted : p.muted,
    outlineVariant: dark ? p.nightLine : p.line,
    paper: dark ? (opts.trueDark ? '#000000' : p.paperNight) : p.paperDay,
    ink: dark ? p.inkNight : p.inkDay,
  };
}

export function applyThemeTokensToDom(
  tokens: ResolvedThemeTokens,
  opts: { eInk: boolean; reduceMotion: boolean },
) {
  const root = document.documentElement;
  root.style.setProperty('--anx-primary', tokens.primary);
  root.style.setProperty('--anx-error', opts.eInk ? '#000000' : tokens.isDark ? '#FFB4AB' : '#BA1A1A');
  root.style.setProperty('--anx-on-primary', tokens.onPrimary);
  root.style.setProperty('--anx-primary-container', tokens.primaryContainer);
  root.style.setProperty('--anx-on-primary-container', tokens.onPrimaryContainer);
  root.style.setProperty('--anx-surface', tokens.surface);
  root.style.setProperty('--anx-surface-container', tokens.surfaceContainer);
  root.style.setProperty('--anx-surface-container-high', tokens.surfaceContainerHigh);
  root.style.setProperty('--anx-on-surface', tokens.onSurface);
  root.style.setProperty('--anx-on-surface-variant', tokens.onSurfaceVariant);
  root.style.setProperty('--anx-outline-variant', tokens.outlineVariant);
  root.style.setProperty('--anx-paper', tokens.paper);
  root.style.setProperty('--anx-ink', tokens.ink);
  root.style.colorScheme = tokens.isDark ? 'dark' : 'light';
  root.dataset.theme = tokens.isDark ? 'dark' : 'light';
  root.dataset.eink = opts.eInk ? 'true' : 'false';
  root.dataset.reduceMotion = opts.reduceMotion ? 'true' : 'false';
  const metaTheme = document.querySelector('meta[name="theme-color"]');
  if (metaTheme) metaTheme.setAttribute('content', tokens.surface);
}
