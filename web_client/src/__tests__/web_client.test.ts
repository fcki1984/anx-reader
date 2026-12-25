import { describe, expect, it, vi } from 'vitest';
import { FoliateBridge } from '../reader/foliateBridge';
import {
  buildReaderFrameUrl,
  DEFAULT_READER_STYLE,
  toFoliateStylePayload,
} from '../reader/readerStyle';
import { READER_PALETTES, resolveThemeTokens } from '../theme/readerPalette';

describe('ReaderPalette 1:1 theme system', () => {
  it('resolves all 6 palettes for day, night, OLED, and E-Ink modes', () => {
    expect(Object.keys(READER_PALETTES)).toEqual([
      'pine',
      'indigo',
      'clay',
      'violet',
      'sea',
      'amber',
    ]);

    const pineDay = resolveThemeTokens({
      paletteId: 'pine',
      isDark: false,
      trueDark: false,
      eInk: false,
    });
    expect(pineDay.primary).toBe('#146550');
    expect(pineDay.paper).toBe('#F1F5ED');

    const oled = resolveThemeTokens({
      paletteId: 'indigo',
      isDark: true,
      trueDark: true,
      eInk: false,
    });
    expect(oled.surface).toBe('#000000');
    expect(oled.paper).toBe('#000000');

    const eink = resolveThemeTokens({
      paletteId: 'clay',
      isDark: true,
      trueDark: true,
      eInk: true,
    });
    expect(eink.isDark).toBe(false);
    expect(eink.surface).toBe('#FFFFFF');
    expect(eink.onSurface).toBe('#000000');
  });
});

describe('FoliateBridge & reader URL', () => {
  it('builds reader-frame URL preserving book filename extension and JSON query params', () => {
    const style = toFoliateStylePayload(DEFAULT_READER_STYLE, {
      paper: '#F1F5ED',
      ink: '#203E32',
      reduceMotion: false,
    });
    const url = buildReaderFrameUrl({
      bookUrl: '/api/books/md5%3Aabc/file/sample.epub',
      initialCfi: 'epubcfi(/6/4)',
      frameToken: 'tok-123',
      stylePayload: style,
    });
    expect(url).toContain('/reader-frame.html?');
    const parsed = new URL(url, 'http://localhost');
    expect(parsed.searchParams.get('frameToken')).toBe('tok-123');
    expect(JSON.parse(parsed.searchParams.get('url')!)).toBe(
      '/api/books/md5%3Aabc/file/sample.epub',
    );
    expect(JSON.parse(parsed.searchParams.get('initialCfi')!)).toBe('epubcfi(/6/4)');
  });

  it('handles same-origin events, ignores wrong frameToken, and replies to async hostCall', async () => {
    const posted: Array<{ data: unknown; origin: string }> = [];
    const fakeIframeWin = {
      postMessage: (data: unknown, origin: string) => {
        posted.push({ data, origin });
      },
    } as unknown as Window;

    const onRelocated = vi.fn();
    const onReplaceChapterText = vi.fn(async (input: unknown) => `replaced:${String(input)}`);

    const bridge = new FoliateBridge(() => fakeIframeWin, 'tok-ok', {
      onRelocated,
      onReplaceChapterText,
    });

    // Wrong token should be ignored
    window.dispatchEvent(
      new MessageEvent('message', {
        origin: window.location.origin,
        data: {
          __anxFoliate: true,
          frameToken: 'tok-bad',
          type: 'event',
          name: 'onRelocated',
          data: { cfi: 'epubcfi(/6/2)', percentage: 0.1 },
        },
      }),
    );
    expect(onRelocated).not.toHaveBeenCalled();

    // Valid event dispatched
    window.dispatchEvent(
      new MessageEvent('message', {
        origin: window.location.origin,
        data: {
          __anxFoliate: true,
          frameToken: 'tok-ok',
          type: 'event',
          name: 'onRelocated',
          data: { cfi: 'epubcfi(/6/4)', percentage: 0.35 },
        },
      }),
    );
    expect(onRelocated).toHaveBeenCalledWith({ cfi: 'epubcfi(/6/4)', percentage: 0.35 });

    // Async hostCall (replaceChapterText) sends back hostReply with matching reqId
    window.dispatchEvent(
      new MessageEvent('message', {
        origin: window.location.origin,
        data: {
          __anxFoliate: true,
          frameToken: 'tok-ok',
          type: 'hostCall',
          reqId: 42,
          name: 'replaceChapterText',
          data: 'raw-text',
        },
      }),
    );
    await new Promise((r) => setTimeout(r, 10));
    expect(onReplaceChapterText).toHaveBeenCalledWith('raw-text');
    expect(posted).toContainEqual({
      origin: window.location.origin,
      data: {
        __anxFoliate: true,
        frameToken: 'tok-ok',
        type: 'hostReply',
        reqId: 42,
        result: 'replaced:raw-text',
      },
    });

    bridge.dispose();
  });
});
