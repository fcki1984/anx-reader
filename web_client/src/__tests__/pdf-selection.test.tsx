import React, { act, type ComponentProps } from 'react';
import { createRoot } from 'react-dom/client';
import { afterEach, beforeEach, expect, it, vi } from 'vitest';
import { PdfSelectionMenu, pdfMenuPosition } from '../reader/PdfSelectionMenu';
import { encodePdfSelectionAnchor } from '../reader/locators';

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
it('keeps eight pages inclusive and declines unsupported note anchors', () => {
  menu(span(9));
  expect(button('标记')).toBeTruthy();
  expect(button('写想法')).toBeTruthy();
  menu(span(10));
  expect(button('标记')).toBeNull();
  expect(button('写想法')).toBeNull();
  expect(host.textContent).toContain('超过 8 页');
  act(() => button('更多')!.click());
  expect(button('暂存为出处')).toBeNull();
  expect(button('摘录分享卡')).toBeTruthy();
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
