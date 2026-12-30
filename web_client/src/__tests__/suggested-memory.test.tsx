import { act, useState } from 'react';
import { createRoot } from 'react-dom/client';
import { QueryClient, QueryClientProvider } from '@tanstack/react-query';
import { expect, it, vi } from 'vitest';
import { SuggestedMemory } from '../components/SuggestedMemory';
import type { TurnOptions } from '../components/ReadingTools';
import { api } from '../api/client';
import { resetCloudState } from '../api/cloudState';
import { saveLocalMemory } from '../api/personalMemory';

it('suggests a relevant personal preference only, never attaches it until asked', async () => {
  vi.stubGlobal('IS_REACT_ACT_ENVIRONMENT', true);
  vi.useFakeTimers();
  resetCloudState();
  const client = new QueryClient();
  const el = document.createElement('main'),
    root = createRoot(el);
  const data = (id: string, text: string, hasConflict = false) => ({
    id,
    data: { text, tags: ['概念'] },
    revision: 'v1',
    hasConflict,
  });
  const fetch = vi
    .spyOn(api, 'listReadingData')
    .mockResolvedValue({
      items: [
        data('paused', '先解释概念，已停用'),
        data('conflict', '先解释概念，冲突中', true),
        data('personal', '讲解概念时我喜欢先用日常例子。'),
      ],
    } as Awaited<ReturnType<typeof api.listReadingData>>);
  saveLocalMemory('paused', { paused: true });
  const changed = vi.fn();
  function Message({ q }: { q: string }) {
    const [option, set] = useState<TurnOptions>({});
    return (
      <SuggestedMemory
        sessionId="same"
        text={q}
        options={option}
        change={(fn) => {
          changed();
          set(fn);
        }}
      />
    );
  }
  const render = async (q: string) => {
    await act(async () =>
      root.render(
        <QueryClientProvider client={client}>
          <Message q={q} />
        </QueryClientProvider>,
      ),
    );
    await act(async () => {
      await vi.advanceTimersByTimeAsync(20);
    });
  };
  try {
    await render('');
    expect(fetch).not.toHaveBeenCalled();
    await render('今天会下雨吗？');
    expect(el.textContent).toBe('');
    await render('怎么理解哲学中的这个概念？');
    expect(el.textContent).toContain('先用日常例子');
    expect(el.textContent).not.toMatch(/已停用|冲突中/);
    expect(changed).not.toHaveBeenCalled();
    await act(async () => el.querySelector('button')!.click());
    expect(changed).toHaveBeenCalledOnce();
    expect(el.textContent).toContain('本轮已附带');
    await act(async () => el.querySelector<HTMLButtonElement>('[aria-label="移除本轮记忆"]')!.click());
    expect(el.textContent).toBe('');
    await render('');
    await render('请解释一下这个概念');
    expect(el.textContent).toContain('相关记忆');
    await act(async () => saveLocalMemory('personal', { paused: true }));
    expect(el.textContent).toBe('');
    expect(fetch).toHaveBeenCalledOnce();
  } finally {
    act(() => root.unmount());
    client.clear();
    resetCloudState();
    vi.useRealTimers();
    vi.restoreAllMocks();
    vi.unstubAllGlobals();
  }
});
