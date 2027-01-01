import { it, expect, vi } from 'vitest';
import { renderToStaticMarkup } from 'react-dom/server';
import { PdfExtraTools, PdfToolbar, pdfToolbarPlan } from '../reader/PdfToolbar';
import { paperMatrix } from '../reader/PdfPaper';

const order = ['zoomOut', 'fit', 'zoomIn', 'layout', 'filter', 'region', 'rotate', 'tts',
  'ocr', 'ai', 'notes', 'search', 'display', 'thumbs', 'compare', 'toc'] as const;

it('reserves readable targets for the actual pane width including history, warning and more', () => {
  for (const width of [280, 300, 320, 357, 390, 416, 480, 569, 720, 780, 1023, 1024, 1100, 1440]) {
    for (const history of [true, false]) for (const warning of [true, false]) {
      const plan = pdfToolbarPlan(width, history, warning);
      const visible = [...plan.top, ...plan.bottom];
      const leading = history ? 3 : 1;
      const trailing = warning ? 2 : 1;
      expect((plan.top.length + leading + (plan.twoRows ? 0 : trailing)) * 44 + 8).toBeLessThanOrEqual(width);
      if (plan.twoRows) expect((plan.bottom.length + trailing) * 44 + 8).toBeLessThanOrEqual(width);
      expect(visible).toEqual(order.filter((id) => !plan.extra.includes(id)));
      expect(visible).toEqual(expect.arrayContaining(['zoomOut', 'fit', 'zoomIn', 'ocr', 'search', 'toc']));
      if (width >= 520) expect(visible).toEqual(order);
    }
  }
});

it('renders toolbar buttons in focus order and moves only overflow tools into more', () => {
  for (const width of [320, 1360]) {
    const plan = pdfToolbarPlan(width, true, false);
    const props = { plan, actions: Object.fromEntries(order.map(id => [id, () => undefined])) as Record<typeof order[number], () => void>,
      panel: 'ocr', region: false, speech: false, prefs: { fit: 'fit-page', zoom: 1.2, layout: 'double', tone: 'theme' } };
    const host = document.createElement('div');
    host.innerHTML = renderToStaticMarkup(
      <>
        <PdfToolbar {...props} title={'Long'.repeat(100)} page={3} total={21}
          history={{ back: true, forward: true, go: vi.fn() }} exit={{ label: '返回', leave: vi.fn() }}
          more={<button title="更多阅读操作" />} />
        <PdfExtraTools {...props} close={vi.fn()} />
      </>,
    );
    const keys = (selector: string) => [...host.querySelectorAll<HTMLElement>(selector + ' [data-pdf-tool]')].map(b => b.dataset.pdfTool);
    expect(keys('header')).toEqual([...plan.top, ...plan.bottom]);
    expect(keys('.anx-pdf-extra')).toEqual(plan.extra);
    expect(host.querySelector('header [data-pdf-tool="ocr"]')?.getAttribute('aria-expanded')).toBe('true');
    expect(host.querySelector('header [title*="书签"]')).toBeNull();
    expect([...host.querySelectorAll<HTMLButtonElement>('header button')].at(-1)?.title).toBe('更多阅读操作');
  }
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
