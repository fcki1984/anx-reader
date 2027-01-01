import { locatePdfHit, pdfSearchTarget, type PdfSearchTarget } from '../reader/pdfSearch';
import { act } from 'react';
import { createRoot } from 'react-dom/client';
import type { PDFDocumentProxy } from 'pdfjs-dist';
import { expect, it, vi } from 'vitest';
import { PdfPageCanvas } from '../reader/PdfReaderView';

vi.mock('pdfjs-dist/legacy/build/pdf.mjs', () => ({
  GlobalWorkerOptions: {},
  PDFDataRangeTransport: class {},
  TextLayer: class {
    textDivs = [document.createElement('span')];
    constructor({ container, textContentSource }: { container: HTMLElement; textContentSource: { items: { str: string }[] } }) {
      this.textDivs[0].textContent = textContentSource.items[0].str;
      container.append(this.textDivs[0]);
    }
    render() {}
    cancel() {}
  },
}));

it('keeps the continuous PDF slot in place while the page size is pending', async () => {
  vi.stubGlobal('IS_REACT_ACT_ENVIRONMENT', true);
  const host = document.createElement('main');
  const root = createRoot(host);
  const doc = { getPage: () => new Promise(() => {}) } as unknown as PDFDocumentProxy;
  try {
    await act(async () => root.render(
      <PdfPageCanvas doc={doc} pageNumber={6} containerWidth={384} containerHeight={796}
        initialSlotHeight={469} fit="fit-width" zoom={1} rotation={0} tone="normal" parityMargins={new Map()}
        crop={{ crop: 'off', left: 0, right: 0, oddEven: false }} regionMode={false}
        pageRegionNotes={[]} pageTextNotes={[]} highlightedCfi={null} searchHighlightQuery=""
        speech={null} onTextSelected={vi.fn()} onRegionDrawn={vi.fn()} onRegionClick={vi.fn()} />,
    ));
    const paper = host.querySelector<HTMLElement>('[data-pdf-page="6"]')!;
    expect(paper.style.height).toBe('469px');
    expect(paper.parentElement!.style.width).toBe('352px');
  } finally {
    await act(async () => root.unmount());
    vi.unstubAllGlobals();
  }
});

it('locates the selected occurrence or OCR region without requiring a saved note', async () => {
  vi.stubGlobal('IS_REACT_ACT_ENVIRONMENT', true);
  const oldRange = Range.prototype.getBoundingClientRect;
  const oldScroll = Element.prototype.scrollIntoView;
  Range.prototype.getBoundingClientRect = function () {
    return new DOMRect(this.startOffset * 10, 0, (this.endOffset - this.startOffset) * 10, 12);
  };
  Element.prototype.scrollIntoView = vi.fn();
  const context = { setTransform() {}, clearRect() {} } as unknown as CanvasRenderingContext2D;
  vi.spyOn(HTMLCanvasElement.prototype, 'getContext').mockReturnValue(context);
  let pageText = 'same same';
  const doc = { getPage: async () => ({
    getViewport: () => ({ width: 100, height: 200, scale: 1 }),
    render: () => ({ promise: Promise.resolve(), cancel() {} }),
    getTextContent: async () => ({ items: [{ str: pageText }] }),
    userUnit: 1, rotate: 0,
  }) } as unknown as PDFDocumentProxy;
  const host = document.createElement('main');
  const root = createRoot(host);
  const parityMargins = new Map<string, number[]>();
  const render = (cfi: string | null, source?: PdfSearchTarget) => act(async () => root.render(
    <PdfPageCanvas key={pageText} doc={doc} pageNumber={2} containerWidth={400} containerHeight={600}
      fit="fit-page" zoom={1} rotation={0} tone="normal" parityMargins={parityMargins}
      crop={{ crop: 'off', left: 0, right: 0, oddEven: false }} regionMode={false}
      pageRegionNotes={[]} pageTextNotes={[]} highlightedCfi={cfi}
      searchHighlightQuery={source?.text ?? ''} focusedMatch={source && { page: 2, text: source.text, source }}
      speech={null} onTextSelected={vi.fn()} onRegionDrawn={vi.fn()} onRegionClick={vi.fn()} />,
  ));
  const mark = () => host.querySelector<HTMLElement>('.anx-pdf-mark');
  try {
    await render('pdf-sel:v1:p=2&s=5&e=9');
    expect(mark()?.style.left).toBe('50px');
    expect(mark()?.style.width).toBe('40px');
    await render('pdf-rect:v1:p=2&r=0.25,0.5,0.75,1');
    expect(mark()?.style.left).toBe('25%');
    expect(mark()?.style.top).toBe('50%');
    await render('pdf-sel:v1:p=4&s=0&e=4');
    expect(mark()).toBeNull();
    expect(Element.prototype.scrollIntoView).toHaveBeenCalledTimes(2);
    const second = pdfSearchTarget({
      preview: 'same same', matchOffset: 5, snippet: { pre: 'same ', match: 'same', post: '' },
    });
    await render(null, second);
    const selected = host.querySelector<HTMLElement>('[data-pdf-match]');
    expect(selected?.dataset.pdfMatch).toBe('5');
    expect(selected?.style.left).toBe('50px');
    expect(Element.prototype.scrollIntoView).toHaveBeenCalledTimes(3);
    await render(null, { text: 'same', before: '', after: '' });
    expect(host.querySelector('[data-pdf-match]')).toBeNull();
    expect(host.querySelector('[role=alert]')?.textContent).toContain('未能核对');
    expect(Element.prototype.scrollIntoView).toHaveBeenCalledTimes(3);
    await render(null);
    expect(mark()).toBeNull();
    pageText = 'same '.repeat(240) + 'last same';
    await render(null, { text: 'same', before: 'last ', after: '' });
    expect(host.querySelectorAll('.anx-pdf-mark')).toHaveLength(242);
    expect(host.querySelector<HTMLElement>('[data-pdf-match]')?.dataset.pdfMatch).toBe('1205');
  } finally {
    await act(async () => root.unmount());
    Range.prototype.getBoundingClientRect = oldRange;
    Element.prototype.scrollIntoView = oldScroll;
    vi.restoreAllMocks();
    vi.unstubAllGlobals();
  }
});

it('rechecks split PDF chunks against the current text layer, including OCR spacing and stale previews', () => {
  const target = pdfSearchTarget({
    preview: '同名跨\n行', matchOffset: 2,
    snippet: { pre: '…🧭同名', match: '跨\n行', post: '结束…' },
  })!;
  const page = '同名跨行结束 🧭同名跨  行结束';
  expect(locatePdfHit(page, target)).toEqual({ start: page.lastIndexOf('跨'), end: page.lastIndexOf('行') + 1 });
  expect(locatePdfHit('同名跨行结束 🧭其他段落', target)).toBeUndefined();
  expect(locatePdfHit(page + page, target)).toBeUndefined();
  const semantic = pdfSearchTarget({ preview: '整段', snippet: { pre: '', match: '', post: '整段' } })!;
  expect(locatePdfHit('全文 整\n段', semantic)).toEqual({ start: 3, end: 6 });
});
