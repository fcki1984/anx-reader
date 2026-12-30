import { QueryClient, QueryClientProvider } from '@tanstack/react-query';
import { act } from 'react';
import { createRoot } from 'react-dom/client';
import { afterEach, expect, it, vi } from 'vitest';
import { OcrSettings } from '../reader/OcrSettings';
import { cloudState, resetCloudState } from '../api/cloudState';
import { defaultKey } from '../reader/pdfOcrEngines';

afterEach(() => {
  resetCloudState();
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
    if (url === '/api/pdf/recognition') return Response.json({ books: [] });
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
    await act(async () => {
      select.value = 'vision';
      select.dispatchEvent(new Event('change', { bubbles: true }));
    });
    expect(cloudState.getItem(defaultKey())).toBe('vision');
    expect(localStorage.getItem(defaultKey())).toBe('local');
    act(() => {
      cloudState.setItem(defaultKey(), 'rapid');
      window.dispatchEvent(new CustomEvent('anx:cloud-state', { detail: [defaultKey()] }));
    });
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

it('offers only RapidOCR thread counts and saves each explicit choice once', async () => {
  vi.stubGlobal('IS_REACT_ACT_ENVIRONMENT', true);
  const fetcher = vi.fn(async (url: string) => {
    if (url === '/api/pdf/rapid') return Response.json({
      version: '1.4.4', size: 14915192, installed: true, valid: true, available: true,
    });
    if (url === '/api/pdf/engines') return Response.json({ engines: [] });
    if (url === '/api/pdf/recognition') return Response.json({ books: [] });
    throw Error('Unexpected request ' + url);
  });
  vi.stubGlobal('fetch', fetcher);
  const save = vi.fn(async (_threads: 1 | 2 | 4) => {});
  const client = new QueryClient();
  const host = document.createElement('div');
  const root = createRoot(host);
  try {
    await act(async () => root.render(
      <QueryClientProvider client={client}>
        <OcrSettings configure={vi.fn()} threads={1} saveThreads={save} />
      </QueryClientProvider>,
    ));
    const select = host.querySelector<HTMLSelectElement>('select[aria-label="RapidOCR 识别线程"]')!;
    await vi.waitFor(() => expect(select.disabled).toBe(false));
    expect([...select.options].map((option) => option.value)).toEqual(['1', '2', '4']);
    expect(select.value).toBe('1');
    await act(async () => {
      select.value = '4';
      select.dispatchEvent(new Event('change', { bubbles: true }));
      await Promise.resolve();
    });
    expect(save).toHaveBeenCalledExactlyOnceWith(4);
    expect(fetcher.mock.calls.map(([url]) => url)).not.toContain('/api/services/test-ai');
    expect(fetcher.mock.calls.filter(([url]) => url === '/api/pdf/rapid')).toHaveLength(1);
    expect(fetcher.mock.calls.filter(([url]) => url === '/api/pdf/engines')).toHaveLength(1);
  } finally {
    act(() => root.unmount());
    client.clear();
  }
});

it('loads only the summary and clears a single edition after a cross-device warning', async () => {
  vi.stubGlobal('IS_REACT_ACT_ENVIRONMENT', true);
  const ask = vi.fn().mockReturnValueOnce(false).mockReturnValue(true);
  vi.stubGlobal('confirm', ask);
  const deletions: unknown[] = [];
  let books = [{ bookKey: 'md5:sample', sha: 'original', title: '样书', pages: 2, bytes: 1900, revision: 'r1' }];
  const fetcher = vi.fn(async (url: string, init: RequestInit) => {
    if (url === '/api/pdf/recognition') return Response.json({ books });
    if (url === '/api/pdf/md5%3Asample/recognition?sha=original' && init.method === 'DELETE') {
      deletions.push(JSON.parse(String(init.body)));
      books = [];
      return Response.json({ revision: 'r2' });
    }
    if (url === '/api/pdf/rapid') return Response.json({ installed: false });
    if (url === '/api/pdf/engines') return Response.json({ engines: [] });
    throw Error('Unexpected request ' + url);
  });
  vi.stubGlobal('fetch', fetcher);
  const client = new QueryClient();
  const host = document.createElement('div');
  const root = createRoot(host);
  const button = () => [...host.querySelectorAll('button')].find((b) => b.textContent === '清除本书识别结果');
  const loaded = async (label: string) => {
    await vi.waitFor(async () => {
      await act(async () => { await new Promise((resolve) => setTimeout(resolve, 5)); });
      expect(host.textContent).toContain(label);
    });
  };
  try {
    await act(async () => root.render(
      <QueryClientProvider client={client}><OcrSettings configure={vi.fn()} /></QueryClientProvider>,
    ));
    await loaded('样书 · 2 页');
    await act(async () => button()!.click());
    expect(ask.mock.calls[0][0]).toContain('所有设备');
    expect(deletions).toHaveLength(0);
    await act(async () => button()!.click());
    await loaded('还没有机器识别结果');
    expect(deletions).toEqual([{ revision: 'r1', confirm: true }]);
    expect(fetcher.mock.calls.every(([url]) => !url.includes('/ocr/') && !url.includes('/recognition/'))).toBe(true);
  } finally {
    act(() => root.unmount());
    client.clear();
  }
});
