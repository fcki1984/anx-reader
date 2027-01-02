import { it, expect, vi } from 'vitest';
import { renderToStaticMarkup } from 'react-dom/server';
import { manualPdfZoom, PdfToolbar, PdfZoomControls } from '../reader/PdfToolbar';
import { paperMatrix } from '../reader/PdfPaper';

const order = ['compare', 'ocr', 'region', 'search', 'ai', 'notes', 'tts', 'display', 'toc'] as const;

it('keeps the ten EPUB positions in DOM order including history, OCR, region mode and more', () => {
  const noop = () => {};
  const actions = { compare: noop, ocr: noop, region: noop, search: noop, ai: noop, notes: noop,
    tts: noop, display: noop, toc: noop };
  const host = document.createElement('div');
  host.innerHTML = renderToStaticMarkup(
    <PdfToolbar actions={actions} title={'Long'.repeat(100)} page={3} total={21}
      panel="ocr" region={false} speech={false}
      history={{ back: true, forward: true, go: vi.fn() }} exit={{ label: '返回', leave: vi.fn() }}
      more={<button title="更多阅读操作" />} />,
  );
  expect([...host.querySelectorAll<HTMLElement>('[data-pdf-tool]')].map(b => b.dataset.pdfTool)).toEqual(order);
  expect([...host.querySelectorAll('button')].map(b => b.title)).toEqual([
    '返回', '书内后退', '书内前进', '并排阅读', '识别与校正', '框选批注', '书内搜索',
    '书内 AI 对话', '笔记与想法', '朗读', '阅读设置', '目录与书签', '更多阅读操作',
  ]);
  expect(host.querySelector('[data-pdf-tool="ocr"]')?.getAttribute('aria-expanded')).toBe('true');
  expect(host.querySelector('[data-pdf-tool="region"]')?.getAttribute('aria-pressed')).toBe('false');
  expect(host.querySelector('[data-pdf-tool="tts"]')?.getAttribute('aria-pressed')).toBe('false');
  expect(host.querySelector('[data-pdf-tool="compare"]')?.hasAttribute('aria-expanded')).toBe(false);
  expect(host.querySelector('[data-pdf-tool="compare"] svg')?.classList.contains('lucide-columns2')).toBe(true);
});

it('keeps the real PDF scale separate from fit mode and changes zoom by ten percentage points', () => {
  const host = document.createElement('div');
  host.innerHTML = renderToStaticMarkup(<PdfZoomControls zoom={0.363} fit="fit-width" change={vi.fn()} />);
  expect([...host.querySelectorAll('button')].map(b => b.title)).toEqual(['缩小', '恢复原始比例', '放大', '适宽', '适页']);
  expect(host.querySelector('[aria-pressed=true]')?.textContent).toBe('适宽');
  expect(host.querySelector('[title="恢复原始比例"]')?.textContent).toBe('36%');
  expect(manualPdfZoom(.363, .1)).toEqual({ zoom: .46, fit: 'manual' });
  expect(manualPdfZoom(.152, -.1).zoom).toBe(.1);
  expect(manualPdfZoom(2.952, .1).zoom).toBe(3);
  host.innerHTML = renderToStaticMarkup(<PdfZoomControls zoom={3} fit="manual" change={vi.fn()} reference />);
  expect(host.querySelector('[title="参考页放大"]')?.hasAttribute('disabled')).toBe(true);
  expect(host.querySelector('[aria-pressed=true]')).toBeNull();
});

it('maps neutral shades from the exact selected ink to the exact paper in sRGB', () => {
  for (const [background, foreground] of [['#f1f5ed','#203e32'],['#151e30','#dce6fc'],['#000000','#f0e2c3'],['#ffffff','#000000']]) {
    const matrix = paperMatrix(background, foreground).split(' ').map(Number);
    const transform = (gray: number) => [0,5,10].map(i =>
      Math.round(matrix.slice(i, i + 3).reduce((sum, value) => sum + value * gray, matrix[i + 4] * 255)));
    const rgb = (value: string) => [1,3,5].map(i => parseInt(value.slice(i, i + 2), 16));
    expect(transform(0)).toEqual(rgb(foreground));
    expect(transform(255)).toEqual(rgb(background));
  }
});
