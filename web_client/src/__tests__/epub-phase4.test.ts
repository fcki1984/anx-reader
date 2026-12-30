import { restoredTranslation } from '../reader/useBookTranslation';
import { describe, expect, it, vi, afterEach } from 'vitest';
import { webcrypto } from 'node:crypto';
import { cloudStyle, readerFonts, stylePatch } from '../reader/useEpubStyle';
import {
  buildReaderFrameUrl,
  DEFAULT_READER_STYLE,
  paneColumnCount,
  safeCss,
  toFoliateStylePayload,
} from '../reader/readerStyle';
import { outlineTree, presets } from '../reader/epubOutline';
import { FoliateBridge } from '../reader/foliateBridge';

afterEach(() => {
  vi.unstubAllGlobals();
});
describe('EPUB browser preferences', () => {
  it.each([[0, 1], [1, 1], [2, 2]])('maps %i to %i columns only while paired', (maxColumnCount, expected) => {
    expect(paneColumnCount(maxColumnCount, true)).toBe(expected);
    expect(paneColumnCount(maxColumnCount, false)).toBe(maxColumnCount);
  });

  it('distinguishes auto columns and forced spreads, uses absolute images in blob documents', () => {
    const opts = { ink: '#121212', paper: '#ffffff', reduceMotion: true };
    for (const count of [0, 1, 2]) {
      const payload = toFoliateStylePayload(
        { ...DEFAULT_READER_STYLE, maxColumnCount: count, bgimg: '页 (1).jpg', writingMode: 'vertical-rl' },
        opts,
      );
      expect(payload.maxColumnCount).toBe(count);
      expect(payload.writingMode).toBe('vertical-rl');
      expect(payload.backgroundImage).toContain(
        location.origin + '/api/assets/bgimg/%E9%A1%B5%20%281%29.jpg',
      );
      expect(payload.reduceMotion).toBe(true);
    }
    const ink = toFoliateStylePayload(
      { ...DEFAULT_READER_STYLE, bgimg: 'a.jpg', customInkColor: '#fcfcfc' },
      { ...opts, eInk: true },
    );
    expect(ink.backgroundImage).toBe('none');
    expect(ink.fontColor).toBe(opts.ink);
  });
  it('keeps authenticated font URLs out of section CSS and starts with a fallback until the font arrives', () => {
    const config = { ...DEFAULT_READER_STYLE, fontPath: 'paper.otf', fontName: 'paper.otf' };
    const opts = { ink: '#111111', paper: '#ffffff', reduceMotion: false };
    expect(toFoliateStylePayload(config, opts)).toMatchObject({ fontName: 'system', fontPath: '' });
    const fontUrl = 'blob:http://localhost/font';
    expect(toFoliateStylePayload(config, { ...opts, fontUrl })).toMatchObject({
      fontName: 'paper.otf',
      fontPath: fontUrl,
    });
  });
  it('resolves the native Source Han choice without a cloud file or a deletable asset', async () => {
    vi.stubGlobal('crypto', webcrypto);
    const name = 'SourceHanSerifSC-Regular.otf';
    const native = { font: JSON.stringify({ name: 'anxFont_431a23c09480' }) };
    const empty = Object.freeze([]);
    expect(readerFonts(undefined)).toEqual([]);
    const options = readerFonts(empty);
    expect(options).toEqual([{ name, label: '思源宋体', url: '/excerpt-card/' + name }]);
    expect(empty).toHaveLength(0);
    const style = await cloudStyle(native, options.map((f) => f.name), []);
    expect(style).toEqual({ fontName: name, fontPath: name });
    const cfg = { ...DEFAULT_READER_STYLE, ...style };
    expect(await stylePatch({}, cfg, { fontName: name }, '#fff', '#111')).toEqual(native);
    expect(await stylePatch(native, cfg, {}, '#fff', '#111')).toEqual({});
  });
  it('uses the cloud copy exactly once when its name matches the bundled face', () => {
    const name = 'SourceHanSerifSC-Regular.otf';
    const options = readerFonts([{ name }, { name: '自用.ttf' }]);
    expect(options.map((f) => f.name)).toEqual([name, '自用.ttf']);
    expect(options[0].url).toMatch(/^\/api\/assets\/font\/SourceHanSerifSC-Regular\.otf\?/);
    expect(options[1].url).toContain('/api/assets/font/' + encodeURIComponent('自用.ttf'));
    expect(readerFonts([]).some((f) => f.name === '自用.ttf')).toBe(false);
  });
  it('patches typography without erasing unedited native values or echoing initial defaults', async () => {
    const values = { readStyle: JSON.stringify({ wordSpacing: 3, fontFamily: 'test', fontSize: 1.55 }) };
    const cfg = { ...DEFAULT_READER_STYLE, textIndent: 2 };
    const patch = await stylePatch(values, cfg, { textIndent: 2 }, '#ffffff', '#121212');
    expect(Object.keys(patch)).toEqual(['readStyle']);
    expect(JSON.parse(String(patch.readStyle))).toEqual({
      wordSpacing: 3,
      fontFamily: 'test',
      fontSize: 1.55,
      indent: 2,
    });
    expect(await cloudStyle(patch, [], [])).toEqual({ textIndent: 2, fontSize: 1.55 });
    expect(await stylePatch(values, cfg, {}, '#ffffff', '#121212')).toEqual({});
  });
  it('maps font and background references using native filename identities, no path disclosure', async () => {
    vi.stubGlobal('crypto', webcrypto);
    const cfg = {
      ...DEFAULT_READER_STYLE,
      fontName: '书体.otf',
      fontPath: 'file.ttf',
      bgimg: '纸.jpg',
      bgimgOpacity: 0.65,
      bgimgBlur: 2,
    };
    const patch = await stylePatch({}, cfg, { fontName: cfg.fontName, bgimg: cfg.bgimg }, '#fff', '#333');
    expect(String(patch.font)).toMatch(/"anxFont_[a-f0-9]{12}"/);
    expect(String(patch.bgimg)).toMatch(/"[a-f0-9]{64}"/);
    expect(await cloudStyle(patch, ['other.ttf', '书体.otf'], ['纸.jpg'])).toMatchObject({
      fontName: '书体.otf',
      bgimg: '纸.jpg',
      bgimgOpacity: 0.65,
      bgimgBlur: 2,
    });
    expect(await cloudStyle(patch, ['other.ttf'], [])).toEqual({});
  });
  it('preserves the server reading rule when only changing Chinese conversion or CSS', async () => {
    const values = {
      readingRules: JSON.stringify({ convertChineseMode: 'none', bionicReading: true }),
      customCSSEnabled: true, customCSS: 'p {color: teal}',
    };
    const cfg = { ...DEFAULT_READER_STYLE, ...await cloudStyle(values, [], []) };
    const patch = await stylePatch(values, { ...cfg, convertChineseMode: 's2t' },
      { convertChineseMode: 's2t' }, '#ffffff', '#111111');
    expect(JSON.parse(String(patch.readingRules))).toEqual({ convertChineseMode: 's2t', bionicReading: true });
    const url = new URL(buildReaderFrameUrl({
      bookUrl: '/book', initialCfi: '', frameToken: 'frame', bionicReading: cfg.bionicReading, stylePayload: {},
    }), location.origin);
    expect(JSON.parse(url.searchParams.get('readingRules')!)).toMatchObject({ bionicReadingMode: true });
    expect(await stylePatch(values, { ...cfg, customCSSEnabled: false },
      { customCSSEnabled: false }, '#ffffff', '#111111')).toEqual({ customCSSEnabled: false });
    expect(await stylePatch(values, cfg, {}, '#ffffff', '#111111')).toEqual({});
  });

  it('shares explicit safe CSS activation without allowing remote resources', async () => {
    for (const css of [
      'p{background:url(https://example.test/a)}',
      '@import "x"',
      'p{background:image-set("x" 1x)}',
      'p{background:u/**/rl(foo)}',
      'p{color:\\72 ed}',
    ]) {
      expect(safeCss(css)).toBe(false);
      expect(await cloudStyle({ customCSS: css }, [], [])).toEqual({});
    }
    expect(await cloudStyle({ customCSS: 'p {color: red}', customCSSEnabled: true }, [], [])).toEqual({
      customCSS: 'p {color: red}',
      customCSSEnabled: true,
    });
  });
});
it('keeps duplicate headings separate and closes nested outlines on rank change', () => {
  const tree = outlineTree(
    [1, 2, 3, 2, 1].map((rank, index) => ({ rank, label: '重复', href: String(index), fraction: index / 5 })),
  );
  expect(tree.map((x) => x.href)).toEqual(['0', '4']);
  expect(tree[0].subitems?.map((x) => x.href)).toEqual(['1', '3']);
  expect(tree[0].subitems?.[0].subitems?.[0].level).toBe(3);
  const rule = new RegExp(presets[0].pattern, 'im');
  for (const sample of ['第１２節：歸途', '楔子', 'Chap. IV — The Journey', '제2장 출발', 'Chapitre XII'])
    expect(rule.test(sample)).toBe(true);
  expect(rule.test('写在第一章之后')).toBe(false);
});
it('unpacks actual Foliate selection pos and resets focus on an in-frame close', () => {
  const onSelectionEnd = vi.fn(),
    onReadingFocusClosed = vi.fn();
  const bridge = new FoliateBridge(() => window, 'frame', { onSelectionEnd, onReadingFocusClosed });
  function send(name: string, data?: unknown) {
    window.dispatchEvent(
      new MessageEvent('message', {
        source: window,
        origin: location.origin,
        data: { __anxFoliate: true, type: 'event', name, data, frameToken: 'frame' },
      }),
    );
  }
  send('onSelectionEnd', { text: '词', cfi: 'example', pos: { left: 0.1, bottom: 0.4 } });
  send('onReadingFocusClosed');
  expect(onSelectionEnd).toHaveBeenCalledWith(
    expect.objectContaining({ left: 0.1, bottom: 0.4, text: '词' }),
  );
  expect(onReadingFocusClosed).toHaveBeenCalledOnce();
  bridge.dispose();
});

it('restores the verified book layout only for explicit same-scope cloud grants', () => {
  const target = {
    scope: 'one', provider: 'ai', model: 'model', host: 'test', sourceLang: 'en', targetLang: 'zh-CN',
  };
  const cached = JSON.stringify({ scope: 'one', resume: 'cached', active: true });
  const layout = { mode: 'sentence', stacked: true };
  expect(restoredTranslation(cached, target, layout)).toMatchObject({
    mode: 'sentence', cachedOnly: true, stacked: true,
  });
  expect(restoredTranslation(cached, target, null)).toMatchObject({
    mode: 'bilingual', cachedOnly: true, stacked: false,
  });
  expect(restoredTranslation(cached, { ...target, scope: 'changed' }, layout)).toMatchObject({
    mode: 'off', resume: 'manual', stacked: true,
  });
  expect(restoredTranslation(cached.replace('cached', 'automatic'), target, layout)).toMatchObject({
    mode: 'sentence', cachedOnly: false,
  });
  for (const value of [
    null, '{}', 'bad', cached.replace('cached', 'manual'), cached.replace('true', 'false'),
    JSON.stringify({ scope: 'one', resume: 'automatic', mode: 'sentence', stacked: true }),
  ]) expect(restoredTranslation(value, target, layout).mode).toBe('off');
  expect(restoredTranslation(cached, target, { mode: 'undefined' }).mode).toBe('off');
});
