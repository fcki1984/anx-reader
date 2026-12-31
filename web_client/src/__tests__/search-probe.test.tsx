import { act } from 'react';
import { createRoot } from 'react-dom/client';
import { afterEach, expect, it, vi } from 'vitest';
import { SearchProbe } from '../components/SearchProbe';

afterEach(() => {
  vi.unstubAllGlobals();
});

it('only tests the explicit search draft and hides stale results', async () => {
  vi.stubGlobal('IS_REACT_ACT_ENVIRONMENT', true);
  const fetcher = vi
    .fn()
    .mockResolvedValueOnce(Response.json({ credentialSent: true, returned: 0 }))
    .mockResolvedValueOnce(
      Response.json({ error: 'search_429', message: '搜索服务暂时限流，请稍后再试。' }, { status: 502 }),
    )
    .mockResolvedValueOnce(Response.json({ credentialSent: false, returned: 1 }));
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
    expect(host.textContent).toContain('服务接受了带凭据的请求');
    expect(host.textContent).toContain('没有找到结果');
    render(4);
    expect(host.querySelector('[role=status]')).toBeNull();
    await act(async () => button().click());
    expect(host.textContent).toContain('限流');
    expect(host.textContent).toContain('search_429');
    await act(async () => button().click());
    expect(host.textContent).toContain('未发送凭据，已读出测试结果');
    expect(fetcher).toHaveBeenCalledTimes(3);
  } finally {
    act(() => root.unmount());
  }
});
