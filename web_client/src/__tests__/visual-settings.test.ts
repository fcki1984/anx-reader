import { describe, expect, it } from 'vitest';
import { appearancePrefs, paletteSeed } from '../theme/ThemeContext';
import { applyThemeTokensToDom, READER_PALETTES, resolveThemeTokens } from '../theme/readerPalette';
import { exactDuration } from '../components/ReadingTimeEditor';
import { lastInProgress, nearCompletion } from '../components/StatisticsDashboard';
import type { CloudBook } from '../api/types';
import { modelList } from '../api/optionalModels';

describe('native display settings', () => {
  it('distinguishes connection errors across light, dark and monochrome themes', () => {
    const root = document.documentElement;
    const attrs = ['style', 'data-theme', 'data-eink', 'data-reduce-motion'];
    const previous = attrs.map((name) => root.getAttribute(name));
    try {
      const prefs = appearancePrefs({}, {}, {});
      for (const [isDark, eInk, expected] of [
        [false, false, '#BA1A1A'],
        [true, false, '#FFB4AB'],
        [true, true, '#000000'],
      ] as const) {
        const theme = resolveThemeTokens({ ...prefs, isDark, eInk });
        applyThemeTokensToDom(theme, { eInk, reduceMotion: false });
        expect(root.style.getPropertyValue('--anx-error')).toBe(expected);
      }
    } finally {
      attrs.forEach((name, i) => {
        const value = previous[i];
        if (value === null) root.removeAttribute(name);
        else root.setAttribute(name, value);
      });
    }
  });
  it('resumes the latest readable in-progress book regardless of shelf sorting', () => {
    const item = (day: number, patch: Partial<CloudBook> = {}) => ({
      bookKey: String(day), format: 'epub', readingPercentage: 0.001, hasFile: true,
      lastReadAtIso: '2026-01-0' + day, ...patch,
    }) as CloudBook;
    const hidden = [
      item(9, { hasFile: false }), item(8, { isDeleted: true }), item(7, { readingPercentage: 1 }),
      item(6, { readingPercentage: 0, lastReadPosition: '' }), item(5, { format: 'unknown' }),
    ];
    expect(lastInProgress(hidden)).toBeUndefined();
    expect(lastInProgress([...hidden, item(1), item(3), item(2)])?.bookKey).toBe('3');
  });
  it('keeps only the five near-finished books, respecting the comic last page', () => {
    const books = [60, 92, 93, 95, 98, 59.99, 97.99].map((n) => ({
      bookKey: String(n),
      format: 'epub',
      readingPercentage: n / 100,
    })) as CloudBook[];
    books.push({
      ...books[0],
      format: 'cbz',
      readingPercentage: 0.98,
      bookKey: 'comic',
      lastReadPosition: 'cbz:1:98:100:0',
    });
    expect(nearCompletion(books).map((b) => b.bookKey)).toEqual(['98', 'comic', '97.99', '95', '93']);
  });
  it('maps all native ARGB palette seeds, both paper modes and OLED', () => {
    for (const p of Object.values(READER_PALETTES)) {
      const prefs = appearancePrefs({}, { themeColor: parseInt('ff' + p.seed.slice(1), 16) }, {});
      expect(prefs.paletteId).toBe(p.id);
      for (const isDark of [false, true]) {
        const theme = resolveThemeTokens({ ...prefs, isDark });
        expect(theme.surface).toBe(isDark ? p.nightBackground : p.background);
        expect(theme.paper).toBe(isDark ? p.paperNight : p.paperDay);
        expect(theme.ink).toBe(isDark ? p.inkNight : p.inkDay);
        expect(resolveThemeTokens({ ...prefs, isDark, trueDark: true }).surface).toBe(
          isDark ? '#000000' : p.background,
        );
        expect(resolveThemeTokens({ ...prefs, isDark, eInk: true })).toMatchObject({
          surface: '#FFFFFF',
          onSurface: '#000000',
          onSurfaceVariant: '#000000',
          outlineVariant: '#000000',
        });
      }
    }
  });
  it('matches Flutter tonal colors while reading Web controls from the library', () => {
    const prefs = appearancePrefs(
      { showActionLabels: true },
      { themeColor: 4280369765, themeMode: 'ThemeMode.system', showActionLabels: false },
      { openBookAnimation: false },
    );
    expect(prefs).toMatchObject({
      paletteId: '#214265',
      themeMode: 'system',
      showActionLabels: false,
      openBookAnimation: false,
    });
    expect(paletteSeed(prefs.paletteId)).toBe(4280369765);
    expect(resolveThemeTokens({ ...prefs, isDark: false })).toMatchObject({
      primary: '#37618e',
      onPrimary: '#ffffff',
      paper: '#f8f9ff',
      ink: '#191c20',
      primaryContainer: '#d2e4ff',
    });
    expect(resolveThemeTokens({ ...prefs, isDark: true })).toMatchObject({
      primary: '#a1c9fd',
      onPrimary: '#003259',
      paper: '#111418',
      ink: '#e1e2e8',
      primaryContainer: '#1b4975',
    });
    expect(resolveThemeTokens({ ...prefs, isDark: true, trueDark: true }).surface).toBe('#000000');
    for (const bad of ['#fb', 0x100000000, -1, 0.3, {}, 'constructor']) {
      expect(appearancePrefs({}, { themeColor: bad, showActionLabels: false }, {}).paletteId).toBe('pine');
      expect(appearancePrefs({}, { themeColor: bad, showActionLabels: false }, {}).showActionLabels).toBe(false);
    }
  });
  it('keeps the saved motion choice independent of enforced e-ink rendering', () => {
    const prefs = appearancePrefs({ reduceMotion: true }, { reduceMotion: false, eInkMode: true }, {});
    expect(prefs.eInk).toBe(true);
    expect(prefs.reduceMotion).toBe(false);
  });
  it('reads legacy settings but prioritises individual shared keys and excludes grants', () => {
    const result = appearancePrefs(
      { themeMode: 'light', showNotesTab: false, showAiTab: true, reduceMotion: true },
      { themeMode: 'dark', ttsVolume: 0.3, enableJsForEpub: true },
      {
        bottomNavigatorShowAI: false,
        bottomNavigatorShowNote: true,
        autoHideBottomBar: true,
        enabledAiTools: ['demo'],
      },
    );
    expect(result).toMatchObject({
      themeMode: 'dark',
      showAiTab: false,
      showNotesTab: true,
      showStatisticsTab: true,
      autoHideBottomBar: true,
      reduceMotion: true,
    });
    expect(result).not.toHaveProperty('enabledAiTools');
    expect(result).not.toHaveProperty('enableJsForEpub');
    expect(result).not.toHaveProperty('ttsVolume');
  });
  it('preserves seconds and model ids without duplicating the active model', () => {
    expect(exactDuration(3661)).toBe('01:01:01');
    expect(exactDuration(86400)).toBe('24:00:00');
    expect(
      modelList({
        id: 's',
        name: 'X',
        protocol: 'openai',
        baseUrl: '',
        model: 'base',
        models: ['second', ' base ', '', 'second'],
      }),
    ).toEqual(['base', 'second']);
  });
});
