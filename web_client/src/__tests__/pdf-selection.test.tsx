import React, { act, type ComponentProps } from 'react';
import { selectedPdfText } from '../reader/pdfText';
import { createRoot } from 'react-dom/client';
import { afterEach, beforeEach, expect, it, vi } from 'vitest';
import { PdfSelectionMenu, pdfMenuPosition } from '../reader/PdfSelectionMenu';
import { encodePdfSelectionAnchor, decodePdfSelectionAnchor, pdfSourcePage } from '../reader/locators';

const host = document.createElement('div');
let root: ReturnType<typeof createRoot>;
beforeEach(() => {
  vi.stubGlobal('IS_REACT_ACT_ENVIRONMENT', true);
  root = createRoot(host);
});
afterEach(() => {
  act(() => root.unmount());
  vi.restoreAllMocks();
  vi.unstubAllGlobals();
});

const span = (endPage: number) =>
  encodePdfSelectionAnchor({ startPage: 2, startOffset: 4, endPage, endOffset: 8 });
function menu(cfi: string, patch: Partial<ComponentProps<typeof PdfSelectionMenu>> = {}) {
  const props: ComponentProps<typeof PdfSelectionMenu> = {
    bookKey: 'book',
    selection: { text: '海上明月', cfi, x: 40, y: 80, pageNumber: 2 },
    marks: {
      markType: 'underline',
      color: '143556',
      values: {},
      error: '',
      rememberColor: vi.fn(),
      setMarkType: vi.fn(),
    },
    allowCopy: true,
    backRef: null,
    close: vi.fn(),
    mark: vi.fn(),
    ask: vi.fn(),
    thought: vi.fn(),
    share: vi.fn(),
    stage: vi.fn(),
    narrate: vi.fn(),
    ...patch,
  };
  act(() => root.render(<PdfSelectionMenu key={cfi} {...props} />));
  return props;
}
const button = (label: string) => host.querySelector<HTMLButtonElement>('button[aria-label="' + label + '"]');
it('uses the PDF offset, respects COPY, and hides read-from-here for OCR only', async () => {
  const text = menu(span(2), { allowCopy: false, labels: false });
  expect(button('复制')).toBeNull();
  expect(button('写想法')?.textContent).toBe('');
  expect(button('从选中处朗读')?.title).toBe('从选中处朗读');
  act(() => button('从选中处朗读')!.click());
  expect(text.narrate).toHaveBeenCalledWith(4);
  const ocr = menu('pdf-rect:v1:p=2&r=0.1,0.2,0.5,0.7');
  expect(button('复制')).toBeTruthy();
  expect(button('从选中处朗读')).toBeNull();
  await act(async () => button('标记')!.click());
  expect(ocr.mark).toHaveBeenCalledWith('143556');
});
it('copies the complete long selection', async () => {
  const writeText = vi.fn(async (_: string) => {});
  vi.stubGlobal('navigator', { clipboard: { writeText } });
  const chosen = '正文'.repeat(8000) + '最后一页🧭';
  const cfi = span(25);
  const props = menu(cfi, { selection: { text: chosen, cfi, pageNumber: 2, x: 40, y: 80 } });
  await act(async () => button('复制')!.click());
  expect(writeText).toHaveBeenCalledWith(chosen);
  expect(props.close).toHaveBeenCalledOnce();
});
it('saves one long annotation or thought, and keeps the full source available to stage', async () => {
  menu(span(9));
  expect(button('标记')).toBeTruthy();
  expect(host.textContent).not.toContain('旧版客户端');
  const props = menu(span(350));
  expect(host.textContent).toContain('旧版客户端');
  await act(async () => button('标记')!.click());
  act(() => button('写想法')!.click());
  expect(props.mark).toHaveBeenCalledOnce();
  expect(props.thought).toHaveBeenCalledOnce();
  act(() => button('更多')!.click());
  act(() => button('暂存为出处')!.click());
  expect(props.stage).toHaveBeenCalledOnce();
  expect(button('摘录分享卡')).toBeTruthy();
});

it('includes unmounted middle pages and slices the ends in UTF-16 order', async () => {
  const anchor = decodePdfSelectionAnchor(span(50))!;
  const read = vi.fn(async (page: number) => ({
    text: page === 2 ? '甲🧭乙起点' : page === 50 ? '12345678未选' : page === 12 ? '' : '文字' + page,
    native: page !== 12 && page !== 25,
  }));
  const result = await selectedPdfText(anchor, read, () => true);
  expect(read).toHaveBeenCalledTimes(49);
  const pages = result!.split('\n');
  expect(pages).toHaveLength(49);
  expect(pages[0]).toBe('起点');
  expect(pages[10]).toBe('');
  expect(pages[23]).toBe('文字25');
  expect(pages.at(-1)).toBe('12345678');
});

it('never saves a partial passage on stale selection, missing pages or changed endpoints', async () => {
  const anchor = decodePdfSelectionAnchor(span(25))!;
  const read = vi.fn(async (page: number) => {
    if (page === 13) throw Error('temporary read error');
    return { text: '123456789', native: true };
  });
  await expect(selectedPdfText(anchor, read, () => true)).rejects.toThrow('temporary');
  read.mockClear();
  expect(await selectedPdfText(anchor, read, () => read.mock.calls.length < 3)).toBeUndefined();
  expect(read).toHaveBeenCalledTimes(3);
  await expect(selectedPdfText(anchor, async () => ({ text: '1', native: true }), () => true)).rejects.toThrow();
});

it('requires a valid physical page and the full range in this document', () => {
  expect(pdfSourcePage(span(200), 200)).toBe(2);
  expect(pdfSourcePage('pdf-sel:v1:p=2&s=4&e=8&ep=200', 200)).toBe(2);
  expect(pdfSourcePage(span(200), 199)).toBeNull();
  expect(pdfSourcePage('pdf-page:8', 7)).toBeNull();
  expect(pdfSourcePage('epubcfi(/6/60)', 12)).toBeNull();
  expect(pdfSourcePage('pdf-page:1', 0)).toBeNull();
  expect(pdfSourcePage('pdf-page:1', NaN)).toBeNull();
  for (const bad of ['pdf-sel:v1:p=2junk&s=0&e=7', 'pdf-sel:v1:p=2&s=0&ep=9x&e=7',
    'pdf-sel:v1:p=2&s=0&e=7&p=3', 'pdf-sel:v1:p=2&s=0&e=9007199254740993',
    'pdf-rect:v1:p=2&r=0.1,0.2,0.4,0.5x', 'pdf-rect:v1:p=2x&r=0.1,0.2,0.4,0.5']) {
    expect(pdfSourcePage(bad, 12), bad).toBeNull();
    menu(bad);
    expect(button('标记')).toBeNull();
  }
  menu('pdf-sel:v1:p=3&s=0&e=7');
  expect(button('写想法')).toBeNull();
});

it('keeps screen edges and the OCR end handle clear on narrow, wide and rotated screens', () => {
  for (const [width, height] of [
    [320, 640],
    [390, 844],
    [844, 390],
    [1280, 800],
  ]) {
    for (const x of [0, width / 2, width]) {
      for (const y of [20, height / 2, height - 72]) {
        const box = pdfMenuPosition(
          { x, y, bottom: y + 40, cfi: span(2), pageNumber: 2, text: 'ref' },
          width,
          height,
        );
        expect(box.left).toBeGreaterThanOrEqual(8);
        expect(box.left + box.width).toBeLessThanOrEqual(width - 8);
        expect(box.maxHeight).toBeGreaterThanOrEqual(120);
        if ('bottom' in box && typeof box.bottom === 'number')
          expect(height - box.bottom).toBeLessThanOrEqual(y - 16);
        else if (typeof box.top === 'number') expect(box.top).toBeGreaterThanOrEqual(y + 56);
      }
    }
  }
});
