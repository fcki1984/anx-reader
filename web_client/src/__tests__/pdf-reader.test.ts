import { describe, expect, it } from 'vitest';
import { emptySearch, pdfPageLayers, pdfPassage, resolvePdfPassage, pdfSearchLines, readPdfPage, scanPdf } from '../reader/pdfSearch';
import { correctPage, type OcrPage } from '../reader/PdfOcr';
import { endpoint, locateQuote, pdfText, rotateBox, type PdfTextContent } from '../reader/pdfText';
import { decodePdfRegionAnchor, encodePdfRegionAnchor } from '../reader/locators';

describe('PDF interoperability', () => {
  it('counts UTF-16 offsets across runs and repeated quotes, including line endings', () => {
    const root = document.createElement('div');
    root.dataset.pdfPage = '5';
    const items = [
      { str: '甲🙂', hasEOL: false },
      { str: '明月', hasEOL: true },
      { str: '明月', hasEOL: false },
    ];
    const spans = items.map(({ str }) => {
      const span = document.createElement('span');
      span.textContent = str;
      root.appendChild(span);
      return span;
    });
    const text = pdfText({ items } as PdfTextContent, spans);
    expect(text).toBe('甲🙂明月\n明月');
    expect(endpoint(spans[2].firstChild!, 1)).toEqual({ page: 5, offset: 7 });
    expect(locateQuote(text, 7, 9, '明月')).toEqual({ start: 6, end: 8 });
  });
  it('maps all viewer rotations back to page coordinates', () => {
    const cfi = 'pdf-rect:v1:p=2&r=0.1500,0.2000,0.5500,0.8000';
    const native = decodePdfRegionAnchor(cfi)!;
    for (const angle of [0, 90, 180, 270]) {
      expect(encodePdfRegionAnchor(rotateBox(rotateBox(native, angle), -angle))).toBe(cfi);
    }
    expect(rotateBox(native, 90).top).toBe(0.15);
  });
  it('preserves geometry for unchanged characters only', () => {
    const source: OcrPage = {
      lines: [
        { text: '甲', box: [0.1, 0.1, 0.3, 0.2], charBoxes: [[0.1, 0.1, 0.3, 0.2]] },
        { text: '乙', box: [0.1, 0.6, 0.3, 0.7], charBoxes: [[0.1, 0.6, 0.3, 0.7]] },
      ],
    };
    const result = correctPage('甲\n丙', source);
    expect(result.lines[0]).toEqual(source.lines[0]);
    expect(result.lines[1].charBoxes).toBeUndefined();
    expect(result.lines[1].box).toEqual(source.lines[1].box);
    expect(correctPage('一\n二\n三', source).lines[2].box).toEqual([0, 0, 0, 0]);
  });
});

import { detectMargins, orderColumns } from '../reader/pdfText';

it('keeps column headers in place, reads columns in the chosen order and skips blank margin noise', () => {
  const row = (text: string, l: number, t: number, r: number) => ({
    text,
    box: [l, t, r, t + 0.04] as [number, number, number, number],
  });
  const rows = [
    row('标题', 0.1, 0.04, 0.9),
    row('左1', 0.1, 0.2, 0.4),
    row('右1', 0.6, 0.2, 0.9),
    row('左2', 0.1, 0.3, 0.4),
    row('右2', 0.6, 0.3, 0.9),
  ];
  expect(orderColumns(rows, 'auto').map((r) => r.text)).toEqual(['标题', '左1', '左2', '右1', '右2']);
  expect(orderColumns(rows, 'rightFirst').map((r) => r.text)).toEqual(['标题', '右1', '右2', '左1', '左2']);
  const pixels = new Uint8ClampedArray(4 * 100 * 60).fill(255);
  pixels.fill(0, 0, 4);
  expect(detectMargins(pixels, 100, 60)).toEqual([0, 0]);
  for (let y = 10; y < 50; y++) pixels.fill(0, (y * 100 + 10) * 4, (y * 100 + 80) * 4);
  const [left, right] = detectMargins(pixels, 100, 60);
  expect(left).toBeCloseTo(0.082);
  expect(right).toBeCloseTo(0.182);
});

import { parsePages, formatPages } from '../reader/pdfOcrBatch';
import { glyphs } from '../reader/PdfOcrSelection';
it('matches native OCR ranges, de-duplicates and rejects invalid pages', () => {
  expect(parsePages('3-5，2,5,8–9', 10)).toEqual([2, 3, 4, 5, 8, 9]);
  expect(formatPages([2, 3, 4, 5, 8, 9])).toBe('2–5, 8–9');
  for (const s of ['0', '5-3', '1,', '1-20', '1-2,999', '-1']) expect(parsePages(s, 10)).toEqual([]);
});
it('uses provider character boxes and counts Unicode scalars for rotated selections', () => {
  const text = glyphs(1, {
    lines: [
      {
        text: 'A🙂',
        box: [0, 0, 1, 0.1],
        charBoxes: [
          [0, 0, 0.2, 0.1],
          [0.2, 0, 1, 0.1],
        ],
      },
      { text: '直书', box: [0.1, 0.2, 0.2, 0.8] },
      { text: '无定位', box: [0, 0, 0, 0] },
    ],
  });
  expect(text.map((g) => g.text)).toEqual(['A', '🙂', '直', '书']);
  expect(text[1].box.left).toBe(0.2);
  expect(text[3].box.top).toBeCloseTo(0.5);
});

it('resolves a single whole page for rendering, reading, copying and searching with no crop offsets', async () => {
  const machine = correctPage('机器识别');
  const fixed = correctPage('江上云影清晰可见');
  const crop = { ...fixed, partial: true };
  const blank = correctPage('  \n ');
  const sources = [undefined, crop, blank];
  for (const edit of [...sources, fixed]) {
    for (const recognized of [...sources, machine]) {
      for (const native of ['原文', '']) {
        const selected = edit === fixed ? fixed : recognized === machine ? machine : undefined;
        const expected = {
          full: selected,
          native: !selected && !!native,
          text: selected === fixed ? '江上云影清晰可见' : selected === machine ? '机器识别' : native,
        };
        const reads: string[] = [];
        const result = await readPdfPage(edit,
          async () => { reads.push('pdf'); return native; },
          async () => { reads.push('ocr'); return recognized; });
        expect(result).toEqual({ ...expected, search: expected.text });
        expect(pdfPageLayers(native, edit, recognized)).toEqual(result);
        expect(reads).toEqual(selected === fixed ? [] : selected === machine ? ['ocr'] : ['ocr', 'pdf']);
      }
    }
  }
});

it('matches only effective text after undo and clearing recognition, preserving UTF-16 hit geometry', async () => {
  const fixed = correctPage('😀校正命中');
  const machine = correctPage('识别命中');
  const crop = { ...correctPage('局部命中'), partial: true };
  const scan = async (edit?: OcrPage, recognized?: OcrPage) => {
    let output = emptySearch;
    await scanPdf('命中', 3, async page => (await readPdfPage(
      page === 1 ? edit : crop,
      async () => page <= 2 ? '隐藏层命中' : '',
      async () => page === 1 ? recognized : crop,
    )).text, () => true, value => { output = value; });
    return output.hits.map(hit => [hit.pageNumber, hit.matchIndex, hit.snippet]);
  };
  expect(await scan(fixed, machine)).toEqual([[1, 4, '😀校正命中'], [2, 3, '隐藏层命中']]);
  expect(await scan(undefined, machine)).toEqual([[1, 2, '识别命中'], [2, 3, '隐藏层命中']]);
  expect(await scan()).toEqual([[1, 3, '隐藏层命中'], [2, 3, '隐藏层命中']]);
  const located = glyphs(1, { lines: [
    { text: '😀', box: [0, 0, 1, 0.1] },
    { text: '无定位', box: [0, 0, 0, 0] },
    { text: '命中', box: [0, 0.8, 1, 1] },
  ] });
  expect(located.map(g => g.start)).toEqual([0, 7, 8]);
});

it('reports a failed recognition read without silently using the superseded native layer', async () => {
  const failed = async () => { throw Error('failed to fetch'); };
  await expect(readPdfPage(undefined, async () => '旧原文', failed)).rejects.toThrow('failed to fetch');
  expect((await readPdfPage(undefined, async () => '原文', async () => undefined)).text).toBe('原文');
});

import { pdfStep, pdfShortcutBlocked, pdfArrowPosition } from '../reader/pdfPageTap';

it('uses independent margins outside clipped pages, never the gutter or paper', () => {
  expect(pdfArrowPosition(1440, 360, 1080)).toEqual({ left: 360, right: 360 });
  expect(pdfArrowPosition(1440, 110, 1354)).toEqual({ left: 110, right: 86 });
  expect(pdfArrowPosition(440, 48, 393)).toEqual({ left: 48, right: 47 });
  expect(pdfArrowPosition(320, 16, 304)).toEqual({ left: 16, right: 16 });
  expect(pdfArrowPosition(320, -200, 604)).toEqual({ left: 0, right: 0 });
});

it('steps from either member to the next spread, clamping at the first and last groups', () => {
  for (const [cover, groups] of [
    [true, [[1], [2, 3], [4, 5], [6]]],
    [false, [[1, 2], [3, 4], [5, 6]]],
  ] as const) {
    groups.forEach((group, i) => {
      for (const page of group) {
        expect(pdfStep(page, 6, 1, true, cover)).toBe(groups[i + 1]?.[0] ?? page);
        expect(pdfStep(page, 6, -1, true, cover)).toBe(groups[i - 1]?.[0] ?? page);
      }
    });
  }
  expect(pdfStep(4, 5, 1, true, true)).toBe(4);
  expect(pdfStep(3, 5, 1, false, false)).toBe(4);
});

it('defers PDF shortcuts to dialogs, editors, panel controls and already handled keys', () => {
  const target = document.createElement('div');
  target.innerHTML = '<div class="anx-pdf-panel"><button>工具</button></div><div contenteditable="true"><span>输入</span></div><input type="range"><canvas></canvas>';
  for (const selector of ['button', 'span', 'input', 'canvas']) {
    const event = new KeyboardEvent('keydown', { key: 'PageDown', cancelable: true });
    target.querySelector(selector)!.dispatchEvent(event);
    expect(pdfShortcutBlocked(event)).toBe(selector !== 'canvas');
    event.preventDefault();
    expect(pdfShortcutBlocked(event)).toBe(true);
  }
  const dialog = document.createElement('dialog');
  dialog.open = true;
  document.body.append(dialog);
  try { expect(pdfShortcutBlocked(new KeyboardEvent('keydown'))).toBe(true); }
  finally { dialog.remove(); }
});

it('checks PDF search selections against the current text and never invents offsets for repeated or OCR text', () => {
  const page = pdfPageLayers('🌙\n明月\n  明月  \n下一行');
  const hit = { pageNumber: 4, snippet: '…明月', snippetOffset: 1, matchIndex: 8 };
  const line = pdfSearchLines(page.search, hit, 2)!;
  expect(line).toEqual({ text: '明月', start: 8, end: 10 });
  expect(pdfPassage(4, page, line.text, line)?.cfi).toBe('pdf-sel:v1:p=4&s=8&e=10');
  expect(pdfPassage(4, page, line.text)).toMatchObject({ cfi: 'epubcfi(/6/8)', chapter: '第 4 页（仅定位到页）' });
  expect(pdfPassage(4, { ...page, native: false }, '下一行')?.cfi).toBe('epubcfi(/6/8)');
  expect(pdfPassage(4, page, '不存在的段落')).toBeUndefined();
  expect(pdfSearchLines(page.search.replaceAll('明月', '星空'), hit, 2)).toBeUndefined();
});

it('never attaches a matching last page in place of a stale semantic result', async () => {
  const pages: number[] = [];
  const read = async (page: number) => {
    pages.push(page);
    return pdfPageLayers('章节结尾');
  };
  const hit = { locator: 'epubcfi(/6/26)', preview: '章节结尾' };
  expect(await resolvePdfPassage(hit, 12, read)).toBeUndefined();
  expect(await resolvePdfPassage({ ...hit, locator: 'pdf-page:13' }, 12, read)).toBeUndefined();
  expect(await resolvePdfPassage({ ...hit, locator: 'pdf-sel:v1:p=12&s=1&ep=13&e=3' }, 12, read)).toBeUndefined();
  expect(pages).toEqual([]);
  expect(await resolvePdfPassage({ ...hit, locator: 'epubcfi(/6/24)' }, 12, read))
    .toMatchObject({ cfi: 'pdf-sel:v1:p=12&s=0&e=4', text: hit.preview, fromSearch: true });
  expect(pages).toEqual([12]);
});
