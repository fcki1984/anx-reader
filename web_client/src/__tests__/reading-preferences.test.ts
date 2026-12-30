import { expect, it } from 'vitest';
import { cloudStyle, stylePatch } from '../reader/useEpubStyle';
import { DEFAULT_READER_STYLE as base, toFoliateStylePayload } from '../reader/readerStyle';
import { defaultInfo, epubPageTap, pageTap, readingInfo, tapMap } from '../reader/readingPreferences';
import { markColors } from '../reader/useReadingMarks';

const opts = { ink: '#121212', paper: '#FFFFFF', reduceMotion: false };
it('matches all native tap presets, swaps only simple maps, keeps no-op and menu actions', () => {
  const presets = ['231231231', '221231211', '221231111', '333211211', '131121111'];
  for (const [pageTurningType, pattern] of presets.entries()) {
    expect(tapMap({ pageTurningType }).join('')).toEqual(pattern);
    const swapped = tapMap({ pageTurningType, swapPageTurnArea: true });
    expect(swapped).toEqual(pattern.split('').map((n) => (n === '3' ? 3 : 3 - Number(n))));
  }
  const cfg = {
    ...base,
    pageTurnMode: 'custom' as const,
    customPageTurnConfig: '0,1,2,3,2,1,0,1,2',
    swapPageTurnArea: true,
  };
  expect(pageTap(cfg, 0.329, 0.3)).toBe(0);
  expect(pageTap(cfg, 0.33, 0.32)).toBe(1);
  expect(pageTap(cfg, 0.66, 0.33)).toBe(1);
  expect(pageTap(cfg, 0.1, 0.66)).toBe(0);
  expect(tapMap({ ...cfg, customPageTurnConfig: '3,2' })).toEqual(tapMap({}));
});
it('keeps touch areas and the fallback for layouts without reflowable margins', () => {
  const at = (px: number, width: number, source: 'mouse' | 'touch' | 'text' = 'mouse') =>
    epubPageTap({}, { x: px / width, y: 0.5, width, source });
  expect([56, 57, 300, 800, 1300, 1543, 1544].map(x => at(x, 1600))).toEqual([2, 0, 0, 3, 0, 0, 1]);
  expect([23, 24, 366, 367].map(x => at(x, 390))).toEqual([2, 0, 0, 1]);
  expect([70, 71, 319, 320].map(x => at(x, 390, 'touch'))).toEqual([2, 0, 0, 1]);
  expect(at(15, 390, 'text')).toBe(0);
  expect(at(375, 390, 'text')).toBe(0);
  expect(at(195, 390, 'text')).toBe(3);
});
it('uses the margins of the current pane, protecting two character widths and the spine', () => {
  const tap = { width: 1920, y: 0.6, source: 'mouse' as const, margins: { left: 180, right: 152, em: 22 } };
  const at = (px: number) => epubPageTap({}, { ...tap, x: px / tap.width });
  expect([0, 88, 136, 137, 170, 190, 711, 960, 1180, 1770, 1811, 1812, 1850].map(at))
    .toEqual([2, 2, 2, 0, 0, 0, 3, 3, 3, 0, 0, 1, 1]);
  expect(epubPageTap({}, { ...tap, x: 90 / 1920, source: 'text' })).toBe(0);
  expect(epubPageTap({ swapPageTurnArea: true }, { ...tap, x: 90 / 1920 })).toBe(1);
  expect(epubPageTap({ pageTurningType: 1 }, { ...tap, x: 0.22 })).toBe(2);
  expect(epubPageTap({ pageTurnMode: 'custom' }, { ...tap, x: 0.72 })).toBe(1);
  expect(epubPageTap({}, { ...tap, x: 0.17, source: 'touch' })).toBe(2);
  expect(epubPageTap({}, { ...tap, x: 0.21, source: 'touch' })).toBe(0);
  expect(epubPageTap({}, { ...tap, x: 0, margins: { left: 0, right: 0, em: 20 } })).toBe(0);
  expect(epubPageTap({}, { ...tap, x: 1, margins: { left: 0, right: 0, em: 20 } })).toBe(0);
});
it('uses wide scrolling margins before testing the middle-third menu', () => {
  const at = (px: number, swapPageTurnArea = false) => epubPageTap({ swapPageTurnArea }, {
    width: 3840, y: 0.5, x: px / 3840, source: 'mouse', margins: { left: 1560, right: 1560, em: 22.4 },
  });
  expect([1400, 1538, 1920, 2302, 2440].map(x => at(x))).toEqual([2, 0, 3, 0, 1]);
  expect(at(1400, true)).toEqual(1);
});
it('leaves half of a narrow margin usable without letting taps spill onto text', () => {
  const at = (px: number) => epubPageTap({}, { width: 1280, y: 0.5, x: px / 1280,
    source: 'mouse', margins: { left: 40, right: 12, em: 22.4 } });
  expect([20, 21, 40, 45, 1268, 1273, 1274].map(at)).toEqual([2, 0, 0, 0, 0, 0, 1]);
});
it('recomputes the turn target after a font, margin or pane size change', () => {
  const at = (width: number, left: number, em: number) =>
    epubPageTap({}, { x: 94 / width, y: 0.5, width, source: 'mouse', margins: { left, right: left, em } });
  expect(at(1920, 150, 21)).toBe(2);
  expect(at(1920, 150, 31)).toBe(0);
  expect(at(1920, 210, 31)).toBe(2);
  expect(at(960, 90, 21)).toBe(0);
});
it('preserves swapped directions and explicit grids without turning on mouse text clicks', () => {
  const tap = { x: 0.5, y: 0.1, width: 1280 };
  expect(epubPageTap({ swapPageTurnArea: true }, { ...tap, x: 0.01 })).toBe(1);
  expect(epubPageTap({ pageTurningType: 1 }, tap)).toBe(2);
  const cfg = { pageTurnMode: 'custom' as const, customPageTurnConfig: '0,1,2,3,2,1,0,1,2' };
  expect(epubPageTap(cfg, tap)).toBe(1);
  expect(epubPageTap(cfg, { ...tap, source: 'touch' })).toBe(1);
  expect(epubPageTap(cfg, { ...tap, source: 'text' })).toBe(0);
  expect(epubPageTap(cfg, { ...tap, x: 0.01 })).toBe(0);
});
it('round trips the native two-field curl switch and preserves the user setting for e-ink', async () => {
  for (const turn of ['slide', 'curl', 'scroll', 'noAnimation'] as const) {
    const cfg = { ...base, pageTurnStyle: turn };
    const patch = await stylePatch({}, cfg, { pageTurnStyle: turn }, opts.paper, opts.ink);
    expect(patch).toEqual({
      pageTurnStyle: turn === 'curl' ? 'slide' : turn,
      pageCurlEnabled: turn === 'curl',
    });
    expect(await cloudStyle(patch, [], [])).toEqual({ pageTurnStyle: turn });
    expect(toFoliateStylePayload(cfg, { ...opts, eInk: true }).pageTurnStyle).toBe(
      turn === 'curl' ? 'noAnimation' : turn,
    );
  }
  expect(await cloudStyle({ pageTurnStyle: 'scroll', pageCurlEnabled: true }, [], [])).toEqual({
    pageTurnStyle: 'scroll',
  });
  expect(await cloudStyle({ pageCurlEnabled: true }, [], [])).toEqual({ pageTurnStyle: 'curl' });
});
it('applies header and footer bounds and retains the other native fields', async () => {
  expect(readingInfo({ header: { right: 'time' } })).toEqual({
    header: { ...defaultInfo.header, left: 'none', right: 'time' },
    footer: defaultInfo.footer,
  });
  for (const row of [
    { fontSize: 7 },
    { verticalMargin: 81 },
    { left: 'url' },
    { leftMargin: -5 },
    { newField: true },
  ])
    expect(readingInfo({ header: row })).toBeUndefined();
  const cfg = { ...base, readingInfo: defaultInfo };
  const patch = await stylePatch({}, cfg, { readingInfo: cfg.readingInfo }, opts.paper, opts.ink);
  expect(Object.keys(patch)).toEqual(['readingInfo']);
  expect(await cloudStyle(patch, [], [])).toEqual({ readingInfo: defaultInfo });
});
it('chooses a fixed night image independent of the app and does not erase unavailable files', async () => {
  const cfg = {
    ...base,
    bgimg: 'assets:paper_clay.jpg',
    nightImage: 'assets:paper_clay_night.jpg',
    selectedMode: 'night' as const,
  };
  const url = (autoAdjustReadingTheme: boolean, isDark: boolean) =>
    toFoliateStylePayload({ ...cfg, autoAdjustReadingTheme }, { ...opts, isDark }).backgroundImage;
  expect(url(false, false)).toContain('paper_clay_night.jpg');
  expect(url(true, false)).toContain('paper_clay.jpg');
  expect(url(true, true)).toContain('paper_clay_night.jpg');
  const native = {
    type: 'localFile',
    path: 'x'.repeat(64),
    alignment: 'left',
    selectedMode: 'day',
    blur: 3,
    opacity: 1,
  };
  const patch = await stylePatch(
    { bgimg: JSON.stringify(native) },
    cfg,
    { selectedMode: 'night' },
    opts.paper,
    opts.ink,
  );
  expect(JSON.parse(String(patch.bgimg))).toEqual({ ...native, selectedMode: 'night' });
});
it('keeps native colors absent from the web palette and avoids duplicating a selected swatch', () => {
  expect(markColors('ffd700')[0].hex).toBe('FFD700');
  expect(markColors('66ccff').filter((c) => c.hex === '66CCFF')).toHaveLength(1);
  expect(markColors('not-hex')).toEqual(markColors('66CCFF'));
});

it('a contested layout draft cannot overwrite a chosen version on leaving the book', async () => {
  const { syncableEdits } = await import('../reader/useEpubStyle');
  const edits = { fontSize: 1.5, lineHeight: 1.8, customPaperColor: '#123456',
    pageTurnStyle: 'curl' as const, letterSpacing: 1, useBookStyles: true };
  const clean = syncableEdits(edits, ['readStyle', 'readTheme', 'pageCurlEnabled']);
  expect(clean).toEqual({ useBookStyles: true });
  expect(syncableEdits(clean, [])).toEqual({ useBookStyles: true });
});
