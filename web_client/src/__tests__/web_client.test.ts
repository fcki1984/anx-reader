import { describe, expect, it, vi } from 'vitest';
import type { CloudBook, CloudNote } from '../api/types';
import { FoliateBridge } from '../reader/foliateBridge';
import {
  decodePdfPageCfi,
  decodePdfRegionAnchor,
  decodePdfSelectionAnchor,
  encodeComicProgress,
  encodePdfPageCfi,
  encodePdfRegionAnchor,
  encodePdfSelectionAnchor,
  extractPdfPageNumber,
  isPdfRegionAnchor,
  parseComicProgress,
} from '../reader/locators';
import {
  buildReaderFrameUrl,
  DEFAULT_READER_STYLE,
  toFoliateStylePayload,
} from '../reader/readerStyle';
import { READER_PALETTES, resolveThemeTokens } from '../theme/readerPalette';
import {
  describeNoteLocation,
  exportNotesAsCsv,
  exportNotesAsJson,
  exportNotesAsMarkdown,
} from '../utils/notesExport';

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

describe('Flutter-compatible PDF & CBZ locators (M3)', () => {
  it('round-trips PDF page CFI, text selection anchors, and region rect anchors', () => {
    expect(encodePdfPageCfi(1)).toBe('epubcfi(/6/2)');
    expect(encodePdfPageCfi(7)).toBe('epubcfi(/6/14)');
    expect(decodePdfPageCfi('epubcfi(/6/14)')).toBe(7);
    expect(decodePdfPageCfi('epubcfi(/6/14)', 5)).toBe(5);
    expect(decodePdfPageCfi('epubcfi(/6/3)')).toBeNull();

    const singleSel = encodePdfSelectionAnchor({
      startPage: 3,
      startOffset: 12,
      endOffset: 48,
    });
    expect(singleSel).toBe('pdf-sel:v1:p=3&s=12&e=48');
    expect(decodePdfSelectionAnchor(singleSel)).toEqual({
      startPage: 3,
      startOffset: 12,
      endPage: 3,
      endOffset: 48,
    });

    const crossSel = encodePdfSelectionAnchor({
      startPage: 4,
      startOffset: 90,
      endPage: 2,
      endOffset: 10,
    });
    expect(crossSel).toBe('pdf-sel:v1:p=2&s=10&ep=4&e=90');
    expect(decodePdfSelectionAnchor(crossSel)).toEqual({
      startPage: 2,
      startOffset: 10,
      endPage: 4,
      endOffset: 90,
    });

    const rect = encodePdfRegionAnchor({
      pageNumber: 2,
      left: 0.75,
      top: 0.6,
      right: 0.15,
      bottom: 0.2,
    });
    expect(rect).toBe('pdf-rect:v1:p=2&r=0.1500,0.2000,0.7500,0.6000');
    expect(isPdfRegionAnchor(rect)).toBe(true);
    expect(decodePdfRegionAnchor(rect)).toEqual({
      pageNumber: 2,
      left: 0.15,
      top: 0.2,
      right: 0.75,
      bottom: 0.6,
    });
    expect(decodePdfRegionAnchor('pdf-rect:v1:p=2&r=0.8,0.2,0.2,0.5')).toBeNull();

    expect(extractPdfPageNumber(singleSel)).toBe(3);
    expect(extractPdfPageNumber(rect)).toBe(2);
    expect(extractPdfPageNumber('epubcfi(/6/10)')).toBe(5);
    expect(extractPdfPageNumber('pdf-dest:p=9')).toBe(9);
    expect(extractPdfPageNumber('pdf-page:4')).toBe(4);
  });

  it('round-trips CBZ progress matching Flutter ComicProgress format', () => {
    const encoded = encodeComicProgress(12, 24, 0.25);
    expect(encoded).toBe('cbz:1:12:24:250000');
    expect(parseComicProgress(encoded)).toEqual({
      page: 12,
      total: 24,
      fraction: 0.25,
      percentage: 0.5,
    });
    expect(parseComicProgress('invalid')).toEqual({
      page: 1,
      total: 0,
      fraction: 0,
      percentage: 0,
    });
  });
});

describe('Notes Center export utilities (M3)', () => {
  const sampleBook: CloudBook = {
    bookKey: 'md5:pdf1',
    title: 'Design Patterns, Vol. 1',
    author: 'GoF',
    format: 'pdf',
    coverPath: '',
    filePath: 'design_patterns.pdf',
    rating: 5,
    groupKey: '0',
    createTimeIso: '2026-12-25T10:00:00.000Z',
    metaHlc: '1766656800000:0000:web',
    lastReadPosition: 'epubcfi(/6/4)',
    readingPercentage: 0.5,
    progressUpdateTimeIso: '2026-12-25T10:00:00.000Z',
    progressHlc: '1766656800000:0000:web',
    isDeleted: false,
    serverSeq: 1,
    totalReadingSeconds: 120,
    noteCount: 2,
    conflictNoteCount: 0,
    tagKeys: [],
    hasFile: true,
    hasCover: false,
  };

  const sampleNotes: CloudNote[] = [
    {
      noteKey: 'n1',
      bookKey: 'md5:pdf1',
      content: 'Figure 2, "Architecture"\nLine 2',
      cfi: 'pdf-rect:v1:p=2&r=0.1000,0.2000,0.8000,0.5000',
      chapter: '第 2 页',
      type: 'highlight',
      color: 'FFCC00',
      styleHlc: '1766656800000:0000:web',
      readerNote: 'Scan diagram note',
      readerNoteHlc: '1766656800000:0000:web',
      isThought: true,
      isAiThought: false,
      hasConflict: false,
      isDeleted: false,
      serverSeq: 2,
      updateTimeIso: '2026-12-25T10:05:00.000Z',
    },
  ];

  it('describes PDF/CBZ locations and exports Markdown, JSON, and BOM-prefixed CSV', () => {
    const bookMap = new Map([[sampleBook.bookKey, sampleBook]]);
    expect(describeNoteLocation(sampleNotes[0], sampleBook)).toBe('第 2 页 · 区域批注');

    const md = exportNotesAsMarkdown(sampleNotes, bookMap);
    expect(md).toContain('# Anx Reader 笔记导出');
    expect(md).toContain('## Design Patterns, Vol. 1 — GoF');
    expect(md).toContain('区域批注 · 第 2 页 · 区域批注');
    expect(md).toContain('Scan diagram note');

    const parsedJson = JSON.parse(exportNotesAsJson(sampleNotes, bookMap));
    expect(parsedJson.count).toBe(1);
    expect(parsedJson.notes[0].bookTitle).toBe('Design Patterns, Vol. 1');
    expect(parsedJson.notes[0].cfi).toBe('pdf-rect:v1:p=2&r=0.1000,0.2000,0.8000,0.5000');

    const csv = exportNotesAsCsv(sampleNotes, bookMap);
    expect(csv.startsWith('\uFEFFBook Title,Author,Type')).toBe(true);
    expect(csv).toContain('"Design Patterns, Vol. 1"');
    expect(csv).toContain('"Figure 2, ""Architecture""\nLine 2"');
  });
});

describe('FoliateBridge M4 bilingual translation & TTS hooks', () => {
  it('handles async translateParallel & translateText hostCalls, parallelMenu events, and TTS/translation commands', async () => {
    const posted: Array<{ data: Record<string, unknown>; origin: string }> = [];
    const fakeIframeWin = {
      postMessage: (data: Record<string, unknown>, origin: string) => {
        posted.push({ data, origin });
        if (data.type === 'call') {
          window.dispatchEvent(
            new MessageEvent('message', {
              origin: window.location.origin,
              data: {
                __anxFoliate: true,
                frameToken: 'tok-m4',
                type: 'reply',
                id: data.id,
                ok: true,
                result: data.method === 'ttsHere' ? '第一句朗读正文。' : 'ok',
              },
            }),
          );
        }
      },
    } as unknown as Window;

    const onTranslateParallel = vi.fn(async (texts: string[]) => texts.map((t) => `[译]${t}`));
    const onTranslateText = vi.fn(async (text: string, sentences?: string[]) =>
      sentences ? sentences.map((s) => `T:${s}`) : `T:${text}`,
    );
    const onParallelMenu = vi.fn();

    const bridge = new FoliateBridge(() => fakeIframeWin, 'tok-m4', {
      onTranslateParallel,
      onTranslateText,
      onParallelMenu,
    });

    // 1. translateParallel hostCall
    window.dispatchEvent(
      new MessageEvent('message', {
        origin: window.location.origin,
        data: {
          __anxFoliate: true,
          frameToken: 'tok-m4',
          type: 'hostCall',
          reqId: 101,
          name: 'translateParallel',
          data: ['Hello', 'World'],
        },
      }),
    );

    // 2. translateText hostCall with sentence array
    window.dispatchEvent(
      new MessageEvent('message', {
        origin: window.location.origin,
        data: {
          __anxFoliate: true,
          frameToken: 'tok-m4',
          type: 'hostCall',
          reqId: 102,
          name: 'translateText',
          data: ['Full paragraph', ['Sentence 1', 'Sentence 2']],
        },
      }),
    );

    // 3. parallelMenu event
    window.dispatchEvent(
      new MessageEvent('message', {
        origin: window.location.origin,
        data: {
          __anxFoliate: true,
          frameToken: 'tok-m4',
          type: 'event',
          name: 'parallelMenu',
          data: null,
        },
      }),
    );

    await new Promise((r) => setTimeout(r, 15));
    expect(onTranslateParallel).toHaveBeenCalledWith(['Hello', 'World']);
    expect(onTranslateText).toHaveBeenCalledWith('Full paragraph', ['Sentence 1', 'Sentence 2']);
    expect(onParallelMenu).toHaveBeenCalledTimes(1);
    expect(posted).toContainEqual({
      origin: window.location.origin,
      data: {
        __anxFoliate: true,
        frameToken: 'tok-m4',
        type: 'hostReply',
        reqId: 101,
        result: ['[译]Hello', '[译]World'],
      },
    });
    expect(posted).toContainEqual({
      origin: window.location.origin,
      data: {
        __anxFoliate: true,
        frameToken: 'tok-m4',
        type: 'hostReply',
        reqId: 102,
        result: ['T:Sentence 1', 'T:Sentence 2'],
      },
    });

    // 4. Outbound M4 method calls
    await bridge.setTranslationMode('parallel', false, { title: '平行双语' });
    const ttsLine = await bridge.ttsHere();
    expect(ttsLine).toBe('第一句朗读正文。');
    expect(posted.some((p) => p.data.method === '__anxSetTranslationMode')).toBe(true);

    bridge.dispose();
  });
});


