import { act } from 'react';
import { createRoot } from 'react-dom/client';
import { afterEach, expect, it, vi } from 'vitest';
import { searchEndpoint, sameSearchTarget } from '../api/searchEndpoint';
import { SearchProbe } from '../components/SearchProbe';

afterEach(() => {
  vi.unstubAllGlobals();
});

it('only tests the explicit search draft and hides stale results', async () => {
  vi.stubGlobal('IS_REACT_ACT_ENVIRONMENT', true);
  const fetcher = vi
    .fn()
    .mockResolvedValueOnce(Response.json({ ok: true, credentialSent: true, returned: 0 }))
    .mockResolvedValueOnce(
      Response.json({ error: 'search_429', message: '搜索服务暂时限流，请稍后再试。' }, { status: 502 }),
    )
    .mockResolvedValueOnce(Response.json({ ok: true, credentialSent: false, returned: 1 }));
  vi.stubGlobal('fetch', fetcher);
  const host = document.createElement('main');
  const root = createRoot(host);
  const draft = { baseUrl: 'https://example.invalid/search', apiKey: '', clearApiKey: false };
  const button = () => host.querySelector('button')!;
  const render = (revision: number, disabled = false) =>
    act(() => root.render(<SearchProbe draft={draft} revision={revision} disabled={disabled} />));
  try {
    render(3, true);
    expect(button().disabled).toBe(true);
    render(3);
    expect(fetcher).not.toHaveBeenCalled();
    await act(async () => button().click());
    expect(fetcher.mock.calls[0][0]).toBe('/api/services/test-search');
    expect(JSON.parse(fetcher.mock.calls[0][1].body)).toEqual({ revision: 3, draft });
    expect(host.textContent).toContain('已使用密钥');
    expect(host.textContent).toContain('没有找到结果');
    render(4);
    expect(host.querySelector('[role=status]')).toBeNull();
    await act(async () => button().click());
    expect(host.textContent).toContain('限流');
    expect(host.textContent).toContain('search_429');
    await act(async () => button().click());
    expect(host.textContent).toContain('已读取 1 条结果（未发送密钥）');
    expect(fetcher).toHaveBeenCalledTimes(3);
  } finally {
    act(() => root.unmount());
  }
});

it('only aliases a bare Tavily origin and its own /search destination', () => {
  const root = 'https://proxy.invalid:8443';
  for (const address of [root, root + '/', root + '/search']) {
    expect(searchEndpoint(address)).toBe(root + '/search');
    expect(sameSearchTarget(address, root)).toBe(true);
  }
  for (const other of [
    root + '/search/', root + '/query', root + '/api/search', root + '/search?q=x',
  ]) {
    expect(searchEndpoint(other)).toBe(other);
    expect(sameSearchTarget(other, root)).toBe(false);
  }
  for (const origin of [root.replace('8443', '8444'), root.replace('https:', 'http:'), 'https://another.invalid']) {
    expect(searchEndpoint(origin)).toBe(origin + '/search');
    expect(sameSearchTarget(origin, root)).toBe(false);
  }
});

it('previews /search and distinguishes a rejected endpoint from a lost gateway response', async () => {
  vi.stubGlobal('IS_REACT_ACT_ENVIRONMENT', true);
  const fetcher = vi.fn()
    .mockResolvedValueOnce(Response.json({error: 'search_405', message: '地址不接受 POST（HTTP 405）。'}, {status: 424}))
    .mockResolvedValueOnce(new Response('<html>PRIVATE</html>', {status: 502}))
    .mockResolvedValueOnce(Response.json({error: 'unknown', message: 'PRIVATE'}, {status: 500}))
    .mockResolvedValueOnce(Response.json({error: 'PRIVATE'}))
    .mockResolvedValueOnce(new Response('PRIVATE', {status: 200}));
  vi.stubGlobal('fetch', fetcher);
  const host = document.createElement('main');
  const root = createRoot(host);
  const draft = { baseUrl: 'https://example.invalid/', apiKey: '', clearApiKey: false };
  try {
    act(() => root.render(<SearchProbe draft={draft} revision={1} disabled={false} />));
    expect(host.textContent).toContain('https://example.invalid/search');
    for (const expected of ['HTTP 405', 'HTTP 502', 'HTTP 500', '格式异常', '格式异常']) {
      await act(async () => host.querySelector('button')!.click());
      const status = host.querySelector('[role=status]')!.textContent;
      expect(status).toContain(expected);
      expect(status).not.toMatch(/PRIVATE|搜索成功/);
    }
    expect(fetcher).toHaveBeenCalledTimes(5);
  } finally {
    act(() => root.unmount());
  }
});
