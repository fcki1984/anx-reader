import { expect, it } from 'vitest';
import { cloudStyle, stylePatch } from '../reader/useEpubStyle';
import { DEFAULT_READER_STYLE as base, toFoliateStylePayload } from '../reader/readerStyle';
import { defaultInfo, pageTap, readingInfo, tapMap } from '../reader/readingPreferences';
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
