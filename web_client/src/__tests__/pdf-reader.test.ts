import { describe, expect, it } from 'vitest';
import { pdfPageLayers } from '../reader/pdfSearch';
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

it('uses one whole page for reading and adds a crop only to the searchable layer', () => {
  const machine = correctPage('机器识别');
  const fixed = correctPage('江上云影清晰可见');
  const crop = { ...fixed, partial: true };
  expect(pdfPageLayers('原文', fixed, machine)).toMatchObject({ text: '江上云影清晰可见', search: '江上云影清晰可见' });
  expect(pdfPageLayers('原文', undefined, machine)).toMatchObject({ text: '原文', search: '原文' });
  expect(pdfPageLayers('原文', crop, machine)).toMatchObject({ text: '原文', search: '原文\n江上云影清晰可见' });
  expect(pdfPageLayers('', undefined, machine).text).toBe('机器识别');
  expect(pdfPageLayers('', crop, machine)).toMatchObject({
    text: '机器识别', search: '机器识别\n江上云影清晰可见', crop, full: machine,
  });
  expect(pdfPageLayers('', crop).text).toBe('');
  expect(pdfPageLayers('', crop).search).toContain('江上云影');
  expect(pdfPageLayers('原文', correctPage(' '), machine).text).toBe('原文');
});

import { pdfPageTap, pdfTapExcluded } from '../reader/pdfPageTap';

it('protects selectable text and limits only default page turns to the narrow edges', () => {
  const tap = (pointer: string, width: number, x: number) => pdfPageTap({}, pointer, width, 800, x, 400);
  expect(tap('mouse', 1500, 56)).toBe(2);
  expect(tap('mouse', 1500, 57)).toBe(0);
  expect(tap('mouse', 1500, 1444)).toBe(1);
  expect(tap('mouse', 1500, 1443)).toBe(0);
  expect(tap('mouse', 500, 30)).toBe(2);
  expect(tap('mouse', 500, 31)).toBe(0);
  expect(tap('touch', 500, 90)).toBe(2);
  expect(tap('touch', 500, 91)).toBe(0);
  expect(tap('touch', 500, 410)).toBe(1);
  expect(tap('touch', 500, 409)).toBe(0);
  expect(tap('touch', 500, 250)).toBe(3);
  expect(pdfPageTap({ pageTurningType: 1 }, 'mouse', 1000, 800, 200, 400)).toBe(2);
  expect(pdfPageTap({ pageTurnMode: 'custom', customPageTurnConfig: '0,0,0,1,1,1,0,0,0' },
    'mouse', 1000, 800, 500, 400)).toBe(1);
  const el = document.createElement('div');
  el.innerHTML = '<div class="anx-pdf-text-layer"><span>正文</span></div><button>识别行</button><a>链接</a><canvas></canvas>';
  for (const selector of ['span', 'button', 'a']) expect(pdfTapExcluded(el.querySelector(selector))).toBe(true);
  expect(pdfTapExcluded(el.querySelector('canvas'))).toBe(false);
});
