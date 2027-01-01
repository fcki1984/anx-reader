import { act, type ReactNode } from 'react';
import { createRoot, type Root } from 'react-dom/client';
import { MemoryRouter } from 'react-router-dom';
import { afterEach, beforeEach, expect, it, vi } from 'vitest';
import { PdfOcrControls, PdfPageRange } from '../reader/PdfOcrControls';
import { QuickExtract } from '../reader/PdfOcrRegion';
import type { OcrBatch } from '../reader/pdfOcrBatch';
import type { PdfRegionAnchor } from '../reader/locators';

const ocr = vi.hoisted(() => ({ request: vi.fn() }));
vi.mock('../reader/pdfOcrEngines', () => ({
  engineOptions: (engines: Array<{ name: string; label: string }>) => engines,
  isRemote: (name: string) => name === 'vision' || name === 'mineru',
  requestOcr: ocr.request,
}));
vi.mock('../api/scenePermissions', () => ({
  sceneOff: () => 'AI OCR closed',
  useSceneEnabled: () => true,
}));
vi.mock('../nativeHost', () => ({ useNativeHost: () => false }));

const host = document.createElement('main');
let root: Root;
const confirm = vi.fn(() => true);
const area: PdfRegionAnchor = { pageNumber: 7, left: 0.1, top: 0.15, right: 0.8, bottom: 0.7 };

beforeEach(() => {
  vi.clearAllMocks();
  vi.stubGlobal('IS_REACT_ACT_ENVIRONMENT', true);
  vi.stubGlobal('confirm', confirm);
  document.body.appendChild(host);
  root = createRoot(host);
});

afterEach(() => {
  act(() => root.unmount());
  host.remove();
  vi.unstubAllGlobals();
});

async function render(node: ReactNode) {
  await act(async () => root.render(<MemoryRouter>{node}</MemoryRouter>));
}
const query = <T extends HTMLElement>(selector: string) => host.querySelector<T>(selector)!;
const click = (node: HTMLElement) => act(async () => node.click());
const change = (node: HTMLInputElement | HTMLSelectElement, value: string) => act(async () => {
  const setter = Object.getOwnPropertyDescriptor(node.constructor.prototype, 'value')?.set;
  setter?.call(node, value);
  node.dispatchEvent(new Event('input', { bubbles: true }));
  node.dispatchEvent(new Event('change', { bubbles: true }));
});

it('exports a narrow friendly page range selector and forwards its values', async () => {
  const setMode = vi.fn();
  const setValue = vi.fn();
  await render(<PdfPageRange page={43} total={300} mode="page" setMode={setMode} value="1,3–5" setValue={setValue} disabled={false} />);
  expect(query('select[aria-label="识别范围"] option:checked').textContent).toBe('本页 · 43');
  await change(query('select[aria-label="识别范围"]'), 'range');
  expect(setMode).toHaveBeenCalledWith('range');
  await render(<PdfPageRange page={43} total={300} mode="range" setMode={setMode} value="1,3–5" setValue={setValue} disabled={false} />);
  await change(query('input[aria-label="指定页码"]'), '1,3–5,12');
  expect(setValue).toHaveBeenCalledWith('1,3–5,12');
});

it('runs a specified range with the batch flag and shows protected pages', async () => {
  const run = vi.fn(async () => undefined);
  const batch = {
    name: 'rapid', engines: [{ name: 'rapid', label: 'RapidOCR', scope: 'local' }],
    checking: false, serviceError: '', progress: '', pending: undefined,
    protectedPages: [3, 5], status: '', run, setName: vi.fn(), stop: vi.fn(),
    resume: vi.fn(), discard: vi.fn(), refresh: vi.fn(), clear: vi.fn(),
  } as unknown as OcrBatch;
  await render(<PdfOcrControls batch={batch} page={2} total={12} bookKey="book" saved={false} machine={false} busy={false} setBusy={vi.fn()} allowCopy jump={vi.fn()} />);
  await change(query('select[aria-label="识别范围"]'), 'range');
  await change(query('input[aria-label="指定页码"]'), '1,3–5,12');
  expect(host.textContent).toContain('已有校正、草稿或待处理建议');
  expect(host.textContent).toContain('第 3, 5 页');
  const runButton = [...host.querySelectorAll('button')].find((button) => button.textContent === '识别指定页码')!;
  await click(runButton);
  expect(run).toHaveBeenCalledWith([1, 3, 4, 5, 12], true);
});

it('does not resume a legacy region job and still keeps the temporary picker available', async () => {
  const resume = vi.fn();
  const discard = vi.fn();
  const batch = {
    name: 'rapid', engines: [{ name: 'rapid', label: 'RapidOCR', scope: 'local' }],
    checking: false, serviceError: '', progress: '',
    pending: { engine: 'rapid', pages: [4], total: 1, area, failed: false },
    protectedPages: [], status: '', run: vi.fn(), setName: vi.fn(), stop: vi.fn(),
    resume, discard, refresh: vi.fn(), clear: vi.fn(),
  } as unknown as OcrBatch;
  await render(<PdfOcrControls batch={batch} page={7} total={12} bookKey="book" saved={true} allowCopy={false} machine={false} busy={false} setBusy={vi.fn()} jump={vi.fn()} />);
  expect([...host.querySelectorAll('button')].some((button) => button.textContent === '继续识别')).toBe(false);
  expect(host.textContent).toContain('旧版框选任务不能继续');
  expect(host.querySelector('img[alt="第 7 页框选原图"]')).toBeNull();
  await act(async () => {
    const details = query<HTMLDetailsElement>('details');
    details.open = true;
    details.dispatchEvent(new Event('toggle'));
  });
  expect(host.querySelector('img[alt="第 7 页框选原图"]')).toBeTruthy();
  expect(resume).not.toHaveBeenCalled();
  await click([...host.querySelectorAll('button')].find((button) => button.textContent === '放弃剩余任务')!);
  expect(discard).toHaveBeenCalledOnce();
});

it.each(['text', 'formula', 'table'] as const)('extracts %s through the visual service without a revision write', async (mode) => {
  ocr.request.mockResolvedValue({ text: 'synthetic result' });
  const setBusy = vi.fn();
  await render(<QuickExtract area={area} url="/page.png" bookKey="book" sha="sha" engine={{ name: 'vision', label: 'Vision', scope: 'scope' }} allowCopy={false} aiEnabled={false} busy={false} setBusy={setBusy} refresh={vi.fn()} />);
  const image = query<HTMLImageElement>('img[alt="将发送的框选区域"]');
  await act(async () => image.dispatchEvent(new Event('load', { bubbles: true })));
  await click([...host.querySelectorAll('button')].find((button) => button.textContent === (mode === 'text' ? '提取文字' : mode === 'formula' ? '提取公式' : '提取表格'))!);
  expect(confirm).toHaveBeenCalledOnce();
  expect(ocr.request).toHaveBeenCalledWith('book', 7, {
    sha: 'sha', scope: 'scope', engine: 'vision', area: [0.1, 0.15, 0.8, 0.7], extract: mode,
  }, expect.objectContaining({ active: expect.any(Function), report: expect.any(Function) }));
  expect(host.querySelector('button')?.textContent).not.toContain('复制提取结果');
  expect([...host.querySelectorAll('button')].some((button) => button.textContent === '带入 AI 对话')).toBe(false);
  const copy = new Event('copy', { cancelable: true, bubbles: true });
  await act(async () => query('pre').dispatchEvent(copy));
  expect(copy.defaultPrevented).toBe(true);
  expect(setBusy).toHaveBeenNthCalledWith(1, true);
  expect(setBusy).toHaveBeenLastCalledWith(false);
});

it.each(['rapid', 'mineru'])('runs a temporary region OCR request through %s without a batch revision', async (engine) => {
  ocr.request.mockResolvedValue({ lines: [{ text: 'region text' }] });
  await render(<QuickExtract area={area} url="/page.png" bookKey="book" engine={{ name: engine, label: engine, scope: 'scope' }} allowCopy={false} aiEnabled={false} busy={false} setBusy={vi.fn()} refresh={vi.fn()} />);
  await act(async () => query<HTMLImageElement>('img[alt="将发送的框选区域"]').dispatchEvent(new Event('load', { bubbles: true })));
  await click([...host.querySelectorAll('button')].find((button) => button.textContent === '识别框选区域')!);
  expect(ocr.request).toHaveBeenCalledWith('book', 7, {
    sha: undefined, scope: 'scope', engine, area: [0.1, 0.15, 0.8, 0.7],
  }, expect.objectContaining({ active: expect.any(Function), report: expect.any(Function) }));
  expect(host.textContent).toContain('region text');
});

it('offers copy and AI handoff only when the caller grants those capabilities', async () => {
  ocr.request.mockResolvedValue({ text: 'picked text' });
  const askAi = vi.fn();
  await render(<QuickExtract area={area} url="/page.png" bookKey="book" engine={{ name: 'vision', label: 'Vision', scope: 'scope' }} allowCopy aiEnabled askAi={askAi} busy={false} setBusy={vi.fn()} refresh={vi.fn()} />);
  await act(async () => query<HTMLImageElement>('img[alt="将发送的框选区域"]').dispatchEvent(new Event('load', { bubbles: true })));
  await click([...host.querySelectorAll('button')].find((button) => button.textContent === '提取文字')!);
  expect(host.textContent).toContain('复制提取结果');
  await click([...host.querySelectorAll('button')].find((button) => button.textContent === '带入 AI 对话')!);
  expect(askAi).toHaveBeenCalledWith('picked text', area);
});

it('distinguishes an empty OCR response from a human-confirmed page and shows the actual pending service', async () => {
  const batch = {
    name: 'rapid',
    engines: [
      { name: 'rapid', label: 'RapidOCR', scope: 'local' },
      { name: 'vision', label: 'Vision', scope: 'remote' },
    ],
    pending: { engine: 'vision', pages: [4], total: 1 },
    confirmedPages: [3],
    pages: [{page: 2, empty: true}, {page: 3, empty: true}],
    checking: false, serviceError: '', progress: '', protectedPages: [],
  } as unknown as OcrBatch;
  await render(<PdfOcrControls batch={batch} page={2} total={12} bookKey="book" saved={false} machine={false} busy={false} setBusy={vi.fn()} allowCopy jump={vi.fn()} />);
  expect(host.textContent).toContain('第 2 页未识别出文字，待对照原页');
  expect(query<HTMLSelectElement>('select[aria-label="识别服务"]').value).toBe('vision');
  expect(host.textContent).toContain('可能产生费用');
  await render(<PdfOcrControls batch={batch} page={3} total={12} bookKey="book" saved={false} machine={false} busy={false} setBusy={vi.fn()} allowCopy jump={vi.fn()} />);
  expect(host.textContent).not.toContain('未识别出文字，待对照原页');
  expect(host.textContent).toContain('本页已人工确认');
});
