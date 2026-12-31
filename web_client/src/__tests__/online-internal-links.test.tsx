import { act, type ReactNode } from 'react';
import { createRoot, type Root } from 'react-dom/client';
import { MemoryRouter, Route, useLocation, useNavigate } from 'react-router-dom';
import { QueryClient, QueryClientProvider } from '@tanstack/react-query';
import { afterEach, beforeEach, expect, it, vi } from 'vitest';
import { resetCloudState } from '../api/cloudState';
import { recordLastUse, saveLocalMemory } from '../api/personalMemory';
import type { AiChatMessage } from '../api/types';
import { MessageExtras } from '../components/ConversationDetails';
import { PersonalMemory, UsedMemories } from '../components/PersonalMemory';
import { PdfOcrControls } from '../reader/PdfOcrControls';
import type { OcrBatch } from '../reader/pdfOcrBatch';
import { ReaderRoutes } from '../reader/ReaderRoutes';

const host = vi.hoisted(() => ({ active: true }));
vi.mock('../nativeHost', () => ({ useNativeHost: () => host.active }));
vi.mock('../theme/ThemeContext', () => ({
  useAnxTheme: () => ({ reduceMotion: true, prefs: {}, tokens: { isDark: false } }),
}));

const target = document.createElement('main');
const client = new QueryClient({ defaultOptions: { queries: { retry: false, staleTime: Infinity } } });
const originalShow = HTMLDialogElement.prototype.showModal;
const originalClose = HTMLDialogElement.prototype.close;
const open = vi.fn();
const request = vi.fn(() => Promise.reject(new Error('Unexpected request')));
let root: Root;

beforeEach(() => {
  vi.clearAllMocks();
  vi.stubGlobal('IS_REACT_ACT_ENVIRONMENT', true);
  vi.stubGlobal('fetch', request);
  vi.stubGlobal('open', open);
  host.active = true;
  HTMLDialogElement.prototype.showModal = function () { this.open = true; };
  HTMLDialogElement.prototype.close = function () { this.open = false; };
  document.body.appendChild(target);
  root = createRoot(target);
});

afterEach(() => {
  act(() => root.unmount());
  target.remove();
  HTMLDialogElement.prototype.showModal = originalShow;
  HTMLDialogElement.prototype.close = originalClose;
  client.clear();
  resetCloudState();
  vi.unstubAllGlobals();
  expect(request).not.toHaveBeenCalled();
  expect(open).not.toHaveBeenCalled();
});

async function render(child: ReactNode, from = '/ai') {
  await act(async () => root.render(
    <QueryClientProvider client={client}>
      <MemoryRouter initialEntries={[from]}>{child}</MemoryRouter>
    </QueryClientProvider>,
  ));
}
const find = (selector: string) => target.querySelector<HTMLElement>(selector)!;
const click = (node: HTMLElement) => act(async () => node.click());
const dismiss = () => act(async () => {
  find('dialog[open]').dispatchEvent(new Event('cancel', { cancelable: true }));
});

function Destination() {
  const { pathname, search, hash, state } = useLocation();
  const navigate = useNavigate();
  return <button data-location onClick={() => navigate(-1)} aria-label={'返回' + state?.parentTitle}>
    {pathname + search + hash}
  </button>;
}

const missingEngines = [
  { name: 'mineru', path: '/settings?section=ocr' },
  { name: 'rapid', path: '/settings?section=ocr#rapidocr' },
];
function ocr(name: string, ready = false) {
  const batch: Partial<OcrBatch> = {
    name, checking: false, progress: '', checkEngines: vi.fn(),
    engines: ready ? [{ name, label: name, scope: 'test' }] : [],
  };
  return <PdfOcrControls
    batch={batch as OcrBatch} page={2} total={12} bookKey="synthetic" allowCopy
    machine={false} saved={false} busy={false} setBusy={vi.fn()} jump={vi.fn()}
  />;
}

it.each(missingEngines)('opens missing $name settings above the same PDF and returns to the selected range', async ({ name, path }) => {
  await render(
    <ReaderRoutes chatSettings={<Destination />}>
      <Route path="/read/:key" element={ocr(name)} />
    </ReaderRoutes>,
    '/read/test?anxClient=1',
  );
  const range = target.querySelector<HTMLSelectElement>('select[aria-label="识别范围"]')!;
  const rangeSetter = Object.getOwnPropertyDescriptor(HTMLSelectElement.prototype, 'value')!.set!;
  await act(async () => {
    rangeSetter.call(range, 'range');
    range.dispatchEvent(new Event('change', { bubbles: true }));
  });
  const input = target.querySelector<HTMLInputElement>('input[aria-label="指定页码"]')!;
  const setter = Object.getOwnPropertyDescriptor(HTMLInputElement.prototype, 'value')!.set!;
  await act(async () => {
    setter.call(input, '3-7');
    input.dispatchEvent(new Event('input', { bubbles: true }));
  });
  expect(target.querySelectorAll('a')).toHaveLength(1);
  const link = find('a[href="' + path + '"]');
  expect(link.textContent).toBe('去配置');
  expect(link.hasAttribute('target')).toBe(false);
  await click(link);
  const back = find('dialog[open] [data-location]');
  expect(back.textContent).toBe(path);
  expect(back.getAttribute('aria-label')).toBe('返回阅读');
  expect(find('input[placeholder]')).toBe(input);
  if (name === 'rapid') await dismiss();
  else await click(back);
  expect(find('dialog')).toBeNull();
  expect(find('input[placeholder]')).toBe(input);
  expect(input.value).toBe('3-7');
});

it.each([true, false])('hides OCR setup and refresh when the engine is ready (native %s)', async native => {
  host.active = native;
  await render(ocr('rapid', true));
  expect(find('select[aria-label="识别服务"]')).toBeTruthy();
  expect(find('a')).toBeNull();
  expect(target.textContent).not.toMatch(/去配置|文字识别设置|刷新服务/);
});

const message: AiChatMessage = {
  id: 'm', role: 'user', content: '',
  images: [{ sessionId: '有空格 & /', revision: 3, position: 4, part: 1 }],
};

it.each([false, true])('previews the image in this document with fit, original and back (draft %s)', async draft => {
  const temporary = draft ? 'data:image/png;base64,AA==' : undefined;
  await render(<MessageExtras message={message} imagePreview={temporary} />);
  expect(find('a')).toBeNull();
  const thumbnail = find('img');
  const src = thumbnail.getAttribute('src')!;
  if (draft) expect(src).toBe(temporary);
  else {
    const url = new URL(src, location.href);
    expect(url.pathname).toBe('/api/ai/attachment');
    expect(url.searchParams.get('sessionId')).toBe(message.images![0].sessionId);
    expect(url.searchParams.get('revision')).toBe('3');
  }
  await click(find('button[aria-haspopup="dialog"]'));
  expect(find('dialog[open] img').getAttribute('src')).toBe(src);
  await click(find('button[aria-label="查看原图"]'));
  expect(find('dialog img').classList.contains('max-w-none')).toBe(true);
  await click(find('button[aria-label="适应窗口"]'));
  expect(find('dialog img').classList.contains('max-w-none')).toBe(false);
  await dismiss();
  expect(find('dialog')).toBeNull();
  expect(find('img')).toBe(thumbnail);
  await click(find('button[aria-haspopup="dialog"]'));
  await click(find('button[aria-label="关闭对话附图"]'));
  expect(find('dialog')).toBeNull();
});

it('closes the in-place draft preview before another message reuses this part of the chat', async () => {
  await render(<MessageExtras message={message} imagePreview="data:image/png;base64,AA==" />);
  await click(find('button[aria-haspopup="dialog"]'));
  expect(find('dialog[open]')).toBeTruthy();
  await render(<MessageExtras message={{ ...message, id: 'next' }} imagePreview="data:image/png;base64,AQ==" />);
  expect(find('dialog')).toBeNull();
  expect(find('img').getAttribute('src')).toBe('data:image/png;base64,AQ==');
});

it('detaches an outdated attachment preview when the current message changes or its image fails', async () => {
  await render(<MessageExtras message={message} />);
  await click(find('button[aria-haspopup="dialog"]'));
  const other = { ...message, images: [{ ...message.images![0], revision: 4 }] };
  await render(<MessageExtras message={other} />);
  expect(find('dialog')).toBeNull();
  expect(find('img').getAttribute('src')).toContain('revision=4');
  await click(find('button[aria-haspopup="dialog"]'));
  await act(async () => {
    find('dialog img').dispatchEvent(new Event('error'));
  });
  expect(find('dialog')).toBeNull();
  expect(target.textContent).toContain('附图暂时不可用');
});

const session = '来源 / ?& #';
const source = '/ai?session=' + encodeURIComponent(session);
function memories() {
  client.setQueryData(['readingData', 'memories'], {
    items: [{ id: '1', revision: 'r', data: { text: '合成记忆', tags: [] } }],
  });
  saveLocalMemory('1', { session });
  recordLastUse('active', ['1'], 'answer', 1);
}

it('opens a source session in the router, including from the review dialog on the same AI route', async () => {
  memories();
  await render(
    <><UsedMemories sessionId="active" messageId="answer" /><Destination /></>,
    '/ai?session=active',
  );
  await click(find('button'));
  const link = find('dialog[open] a');
  expect(link.getAttribute('href')).toBe(source);
  await click(link);
  expect(find('dialog')).toBeNull();
  expect(find('[data-location]').textContent).toBe(source);
  await click(find('[data-location]'));
  expect(find('[data-location]').textContent).toBe('/ai?session=active');
});

it('returns from a source session to the same memory settings route inside the app', async () => {
  memories();
  const from = '/settings?section=ai&item=memory';
  await render(<><PersonalMemory /><Destination /></>, from);
  await click(find('article a'));
  expect(find('[data-location]').textContent).toBe(source);
  await click(find('[data-location]'));
  expect(find('[data-location]').textContent).toBe(from);
});

it.each(missingEngines)('keeps the $name browser tab, authenticated image link, inline draft and source URL', async ({ name, path }) => {
  host.active = false;
  memories();
  await render(
    <>
      {ocr(name)}
      <MessageExtras message={message} />
      <MessageExtras message={message} imagePreview="data:image/png;base64,AA==" />
      <PersonalMemory />
    </>,
  );
  const tabs = Array.from(target.querySelectorAll<HTMLAnchorElement>('a[target="_blank"]'));
  expect(target.querySelectorAll('section[aria-label="识别范围和方式"] a')).toHaveLength(1);
  expect(tabs).toHaveLength(2);
  expect(tabs[0].textContent).toBe('去配置');
  expect(tabs.map(a => a.getAttribute('href'))).toEqual([
    path, expect.stringContaining('/api/ai/attachment?'),
  ]);
  expect(tabs.every(a => a.rel.includes('noopener') && a.rel.includes('noreferrer'))).toBe(true);
  expect(target.querySelector('img[alt="第 2 页框选原图"]')).toBeNull();
  await act(async () => {
    const details = target.querySelector<HTMLDetailsElement>('details')!;
    details.open = true;
    details.dispatchEvent(new Event('toggle'));
  });
  expect(target.querySelectorAll('img')).toHaveLength(3);
  expect(target.querySelector('img[alt="第 2 页框选原图"]')).toBeTruthy();
  expect(find('img[src^="data:"]').closest('a,button')).toBeNull();
  expect(find('article a').getAttribute('href')).toBe(source);
  expect(find('dialog')).toBeNull();
});
