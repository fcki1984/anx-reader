import React, { act, type ComponentProps } from 'react';
import { selectedPdfText, type PdfTextContent } from '../reader/pdfText';
import { adjustPdfSelection, nativePdfRange, pdfParagraphs, pdfScopeOffsets, registerPdfTextLayer } from '../reader/pdfSelectionRange';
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
  expect(button('从选中处朗读')).toBeNull();
  act(() => button('更多')!.click());
  expect(button('从选中处朗读')?.title).toBe('从选中处朗读');
  act(() => button('从选中处朗读')!.click());
  expect(text.narrate).toHaveBeenCalledWith(4);
  const ocr = menu('pdf-rect:v1:p=2&r=0.1,0.2,0.5,0.7');
  expect(button('复制')).toBeTruthy();
  expect(button('从选中处朗读')).toBeNull();
  expect(button('整句')).toBeNull();
  expect(host.textContent).toContain('拖动选区边缘调整范围');
  act(() => button('更多')!.click());
  expect(button('从选中处朗读')).toBeNull();
  await act(async () => button('标记')!.click());
  expect(ocr.mark).toHaveBeenCalledWith(ocr.selection, '143556');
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
  expect(button('摘录卡')).toBeTruthy();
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

it('keeps the EPUB order, limits secondary-pane actions and returns through more from search and colour', () => {
  const titles = (label: string) => [...host.querySelectorAll<HTMLButtonElement>('[aria-label="' + label + '"] > button')].map(b => b.title);
  const ref = React.createRef<() => boolean>();
  menu(span(2), { backRef: ref });
  expect(titles('首行操作')).toEqual(['复制', '写想法', '翻译', '解释', '问 AI', '标记', '更多']);
  act(() => button('更多')!.click());
  const extra = ['网页搜索', '摘录卡', '暂存为出处', '标记样式', '从选中处朗读'];
  expect(titles('更多操作')).toEqual(extra);
  for (const action of ['网页搜索', '标记样式']) {
    act(() => button(action)!.click());
    expect(button('返回更多')).toBeTruthy();
    act(() => { expect(ref.current!()).toBe(true); });
    expect(titles('更多操作')).toEqual(extra);
  }
  act(() => { expect(ref.current!()).toBe(true); });
  expect(ref.current!()).toBe(false);
  menu(span(3), { ask: undefined, narrate: undefined });
  expect(titles('首行操作')).toEqual(['复制', '写想法', '翻译', '解释', '标记', '更多']);
  act(() => button('更多')!.click());
  expect(titles('更多操作')).toEqual(extra.slice(0, -1));
  act(() => button('标记样式')!.click());
  expect(button('切换参考标注方式')).toBeTruthy();
});

it('uses PDF baselines to keep wrapped lines together, not arbitrary line breaks', () => {
  const item = (str: string, x: number, y: number, hasEOL = true) => ({
    str, height: 12, width: 110, transform: [12, 0, 0, 12, x, y], hasEOL,
  });
  const items = [item('第一段。', 20, 750), item('林间传来', 20, 716), item('隐约的潮声。起雾了。', 20, 700), item('长长的路。', 44, 684)];
  const text = items.map(i => i.str + '\n').join('');
  const paragraphs = pdfParagraphs({ items } as unknown as PdfTextContent);
  expect(paragraphs).toEqual([0, text.indexOf('林'), text.indexOf('长')]);
  const start = text.indexOf('潮');
  const scope = (kind: 'word' | 'sentence' | 'paragraph' | 'previous') => {
    const range = pdfScopeOffsets(text, paragraphs, start, start + 1, kind)!;
    return text.slice(range.start, range.end);
  };
  expect(scope('word')).toBe('潮声');
  expect(scope('sentence')).toBe('林间传来\n隐约的潮声。');
  expect(scope('paragraph')).toBe('林间传来\n隐约的潮声。起雾了。');
  expect(scope('previous')).toBe('第一段。\n林间传来\n隐约的潮声。起雾了。');
  expect(pdfScopeOffsets(text, paragraphs, 0, 1, 'previous')).toBeUndefined();
  expect(pdfScopeOffsets(text, paragraphs, 2, 500, 'paragraph')).toBeUndefined();
});

it('reselects actual PDF runs, updates every action and restores the original UTF-16 range', async () => {
  const layer = document.createElement('div');
  layer.dataset.pdfPage = '2';
  document.body.append(layer);
  const parts = ['Old.', 'Moon.', 'Sea ', 'breeze. A wave.'];
  const offsets = [0, 5, 11, 15];
  const full = 'Old.\nMoon.\nSea breeze. A wave.';
  const spans = parts.map((text, index) => {
    const span = document.createElement('span');
    span.dataset.pdfOffset = String(offsets[index]);
    span.textContent = text;
    layer.append(span);
    return span;
  });
  const rect = Object.getOwnPropertyDescriptor(Range.prototype, 'getBoundingClientRect');
  Object.defineProperty(Range.prototype, 'getBoundingClientRect', { configurable: true, value: () => new DOMRect(10,20,30,40) });
  const cfi = encodePdfSelectionAnchor({ startPage: 2, startOffset: 17, endOffset: 19 });
  const textPage = { spans, full, paragraphs: [0, 5, 11] };
  const original = { text: 'ee', cfi, pageNumber: 2, x: 40, y: 80, nativePage: full, nativeRange: { first: textPage, last: textPage } };
  const writeText = vi.fn(async () => {});
  vi.stubGlobal('navigator', { clipboard: { writeText } });
  try {
    const props = menu(cfi, { selection: original });
    const click = async (label: string) => { await act(async () => button(label)!.click()); };
    expect(button('撤销')!.disabled).toBe(true);
    await click('选词');
    expect(window.getSelection()?.toString()).toBe('breeze');
    await click('整句');
    expect(window.getSelection()?.toString()).toBe('Sea breeze.');
    await click('整段');
    expect(window.getSelection()?.toString()).toBe('Sea breeze. A wave.');
    await click('加上段');
    await click('加上段');
    await click('复制');
    expect(writeText).toHaveBeenCalledWith(full);
    await click('撤销');
    const quote = { text: 'Moon.\nSea breeze. A wave.', cfi: encodePdfSelectionAnchor({ startPage: 2, startOffset: 5, endOffset: full.length }) };
    await click('标记');
    await click('问 AI');
    await click('写想法');
    await click('更多');
    await click('摘录卡');
    await click('暂存为出处');
    await click('从选中处朗读');
    expect(props.mark).toHaveBeenCalledWith(expect.objectContaining(quote), '143556');
    for (const callback of [props.ask, props.thought, props.share, props.stage])
      expect(callback).toHaveBeenCalledWith(expect.objectContaining(quote));
    expect(props.narrate).toHaveBeenCalledWith(5);
    await click('更多');
    for (let i = 0; i < 4; i++) await click('撤销');
    expect(button('撤销')!.disabled).toBe(true);
    expect(window.getSelection()?.toString()).toBe('ee');
    await click('复制');
    expect(writeText).toHaveBeenLastCalledWith('ee');
    layer.remove();
    await click('整句');
    expect(host.querySelector('[role=alert]')?.textContent).toContain('重新选择');
  } finally {
    layer.remove();
    if (rect) Object.defineProperty(Range.prototype, 'getBoundingClientRect', rect);
    else Reflect.deleteProperty(Range.prototype, 'getBoundingClientRect');
  }
});

it('restores cross-page selections including unmounted middle pages and rejects other panes', () => {
  const pane = document.createElement('div');
  pane.dataset.pdfViewport = '';
  document.body.append(pane);
  const page = (number: number, full: string, paragraphs: number[]) => {
    const layer = document.createElement('div');
    layer.className = 'anx-pdf-text-layer';
    layer.dataset.pdfPage = String(number);
    const span = document.createElement('span');
    span.dataset.pdfOffset = '0';
    span.textContent = full;
    layer.append(span);
    pane.append(layer);
    return { layer, node: span.firstChild!, release: registerPdfTextLayer(layer, { full, spans: [span], paragraphs }) };
  };
  const first = page(1, 'The coast.\nSun and moon.', [0, 11]);
  const last = page(3, 'Still here.\nNew line.', [0, 12]);
  const rect = Object.getOwnPropertyDescriptor(Range.prototype, 'getBoundingClientRect');
  Object.defineProperty(Range.prototype, 'getBoundingClientRect', { configurable: true, value: () => new DOMRect(10,20,30,40) });
  try {
    const range = document.createRange();
    range.setStart(first.node, 12);
    range.setEnd(last.node, 5);
    const original = {
      text: 'un and moon.\nThe missing middle.\nStill', pageNumber: 1, x: 50, y: 100,
      nativeRange: nativePdfRange(range),
      cfi: encodePdfSelectionAnchor({ startPage: 1, startOffset: 12, endPage: 3, endOffset: 5 }),
    };
    expect(adjustPdfSelection(original, 'word')?.text).toBe('Sun');
    expect(adjustPdfSelection(original, 'paragraph')?.text).toBe('Sun and moon.');
    expect(adjustPdfSelection(original, 'previous')?.text).toBe('The coast.\nSun and moon.\nThe missing middle.\nStill here.');
    expect(adjustPdfSelection(original, 'restore')).toMatchObject({ text: original.text, cfi: original.cfi });
    expect(window.getSelection()?.getRangeAt(0).endContainer).toBe(last.node);
    last.layer.dataset.pdfViewport = '';
    expect(adjustPdfSelection(original, 'restore')).toBeUndefined();
    first.release();
    expect(nativePdfRange(range)).toBeUndefined();
  } finally {
    first.release();
    last.release();
    pane.remove();
    if (rect) Object.defineProperty(Range.prototype, 'getBoundingClientRect', rect);
    else Reflect.deleteProperty(Range.prototype, 'getBoundingClientRect');
  }
});
