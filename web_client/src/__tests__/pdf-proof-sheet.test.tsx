import React, { act } from 'react';
import { createRoot } from 'react-dom/client';
import { afterEach, beforeEach, expect, it, vi } from 'vitest';
import type { PDFDocumentProxy, PDFPageProxy } from 'pdfjs-dist';
import { PdfProofSheet, reliableLineBox } from '../reader/PdfProofSheet';

const host = document.createElement('div');
let root: ReturnType<typeof createRoot>;
let renderPage: ReturnType<typeof vi.fn>;
let viewportScale: number[];

function fixture() {
  viewportScale = [];
  renderPage = vi.fn(() => ({ promise: Promise.resolve(), cancel: vi.fn() }));
  const page = {
    rotate: 0,
    getViewport: ({ scale }: { scale: number }) => {
      viewportScale.push(scale);
      return { width: 600 * scale, height: 800 * scale, scale };
    },
    render: renderPage,
  } as unknown as PDFPageProxy;
  return { getPage: vi.fn(async () => page) } as unknown as PDFDocumentProxy;
}

const source = { lines: [
  { text: '第一行', box: [0.1, 0.1, 0.9, 0.15] as [number, number, number, number] },
  { text: '无坐标', box: [0, 0, 0, 0] as [number, number, number, number] },
  { text: '越界', box: [-0.1, 0.2, 0.5, 0.25] as [number, number, number, number] },
  { text: '第二行', box: [0.1, 0.3, 0.9, 0.36] as [number, number, number, number] },
] };

beforeEach(() => {
  vi.stubGlobal('IS_REACT_ACT_ENVIRONMENT', true);
  vi.stubGlobal('ResizeObserver', class {
    callback: ResizeObserverCallback;
    constructor(callback: ResizeObserverCallback) { this.callback = callback; }
    observe(target: Element) {
      // jsdom has neither a scrollable viewport nor Element.scrollTo. Model a
      // short screen where the selected line needs to be brought into view.
      Object.defineProperties(target, {
        scrollTo: { configurable: true, value: vi.fn() },
        clientWidth: { configurable: true, value: 500 },
        clientHeight: { configurable: true, value: 170 },
      });
      this.callback([{ target, contentRect: { width: 500, height: 170 } } as ResizeObserverEntry], this as unknown as ResizeObserver);
    }
    disconnect() {}
    unobserve() {}
  });
  vi.spyOn(HTMLCanvasElement.prototype, 'getContext').mockReturnValue({} as CanvasRenderingContext2D);
  root = createRoot(host);
});

afterEach(() => {
  act(() => root.unmount());
  host.replaceChildren();
  vi.restoreAllMocks();
  vi.unstubAllGlobals();
});

it('accepts only reliable normalized boxes', () => {
  expect(reliableLineBox([0, 0, 1, 1])).toBe(true);
  expect(reliableLineBox([0.3, 0.2, 0.3, 0.4])).toBe(false);
  expect(reliableLineBox([0, 0, 1.01, 1])).toBe(false);
  expect(reliableLineBox([0, NaN, 1, 1])).toBe(false);
});

it('renders original page at zoom, shows context, and maps page markers back to lines', async () => {
  const doc = fixture();
  const onSelect = vi.fn();
  await act(async () => root.render(<PdfProofSheet doc={doc} page={8} source={source} active={3} onSelect={onSelect} />));
  expect(host.querySelectorAll('.pdf-proof-marker')).toHaveLength(2);
  expect(host.querySelector('[data-proof-line="3"]')?.getAttribute('aria-pressed')).toBe('true');
  expect(host.textContent).toContain('第 4 行：第二行');
  expect(renderPage).toHaveBeenCalled();
  expect(host.querySelector('.pdf-proof-viewport')?.scrollTo).toHaveBeenCalledWith(
    expect.objectContaining({ behavior: 'instant' }),
  );
  const zoomIn = host.querySelector<HTMLButtonElement>('[aria-label="放大原页"]')!;
  await act(async () => zoomIn.click());
  expect(viewportScale.at(-1)).toBeGreaterThan(viewportScale[0]);
  await act(async () => host.querySelector<HTMLButtonElement>('[data-proof-line="0"]')!.click());
  expect(onSelect).toHaveBeenCalledWith(0);
});
