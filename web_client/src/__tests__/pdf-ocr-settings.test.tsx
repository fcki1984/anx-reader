import { QueryClient, QueryClientProvider } from '@tanstack/react-query';
import { act } from 'react';
import { createRoot } from 'react-dom/client';
import { afterEach, expect, it, vi } from 'vitest';
import { OcrSettings } from '../reader/OcrSettings';
import { defaultKey } from '../reader/pdfOcrEngines';

vi.mock('../reader/pdfOcrCache', () => ({ cacheInventory: async () => [] }));

afterEach(() => {
  localStorage.clear();
  vi.unstubAllGlobals();
});

it('keeps RapidOCR selected across installation when only remote providers were ready', async () => {
  vi.stubGlobal('IS_REACT_ACT_ENVIRONMENT', true);
  localStorage.setItem(defaultKey(), 'local');
  const ask = vi.fn().mockReturnValueOnce(false).mockReturnValue(true);
  vi.stubGlobal('confirm', ask);
  const changes: [string, string, unknown][] = [];
  let installed = false;
  vi.stubGlobal('fetch', async (url: string, init: RequestInit) => {
    if (init.method !== 'GET') {
      changes.push([url, init.method!, JSON.parse(String(init.body))]);
      installed = init.method === 'POST';
      return Response.json({ ok: true });
    }
    if (url === '/api/pdf/rapid') {
      return Response.json({
        version: '1.4.4',
        size: 14915192,
        installed,
        valid: installed,
        available: true,
      });
    }
    if (url !== '/api/pdf/engines') throw Error('Unexpected request ' + url);
    return Response.json({
      engines: [
        { name: 'local', label: '旧服务', scope: '' },
        ...(installed ? [{ name: 'rapid', label: 'RapidOCR · 云库本机', scope: 'hash' }] : []),
        { name: 'vision', label: '测试模型', scope: 'vision' },
        { name: 'mineru', label: 'MinerU', scope: 'mineru' },
      ],
    });
  });
  const client = new QueryClient();
  const host = document.createElement('div');
  const root = createRoot(host);
  const button = (label: string) => [...host.querySelectorAll('button')].find((b) => b.textContent === label);
  const loaded = async (label: string) => {
    await vi.waitFor(async () => {
      await act(async () => {
        await new Promise((resolve) => setTimeout(resolve, 5));
      });
      expect(button(label)).toBeDefined();
    });
  };
  try {
    await act(async () =>
      root.render(
        <QueryClientProvider client={client}>
          <OcrSettings configure={vi.fn()} />
        </QueryClientProvider>,
      ),
    );
    await loaded('下载并校验模型');
    const select = host.querySelector('select')!;
    expect(select.value).toBe('rapid');
    expect([...select.options].map((e) => e.value)).toEqual(['rapid', 'vision', 'mineru']);
    expect(select.selectedOptions[0].textContent).toContain('未就绪');
    expect(host.querySelector('a[href="#rapidocr"]')).toBeTruthy();
    await act(async () => button('下载并校验模型')!.click());
    expect(changes).toEqual([]);
    await act(async () => button('下载并校验模型')!.click());
    await loaded('删除模型');
    expect(select.value).toBe('rapid');
    expect(select.selectedOptions[0].textContent).toContain('云库本机');
    await act(async () => button('删除模型')!.click());
    await loaded('下载并校验模型');
    expect(select.value).toBe('rapid');
    expect(select.selectedOptions[0].textContent).toContain('未就绪');
    expect(changes).toEqual([
      ['/api/pdf/rapid', 'POST', { confirm: true }],
      ['/api/pdf/rapid', 'DELETE', { confirm: true }],
    ]);
  } finally {
    act(() => root.unmount());
    client.clear();
  }
});
