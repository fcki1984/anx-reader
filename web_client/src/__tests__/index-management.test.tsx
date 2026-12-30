import { act } from 'react';
import { createRoot } from 'react-dom/client';
import { QueryClient, QueryClientProvider } from '@tanstack/react-query';
import { afterEach, expect, it, vi } from 'vitest';
import { IndexManagement } from '../components/IndexManagement';
import { api, ApiError } from '../api/client';
import type { IndexSchedule } from '../api/types';

const manual: IndexSchedule = {
  revision: 0,
  enabled: false,
  mode: 'keywords',
  time: '03:00',
  utcOffsetMinutes: 0,
};
const update = { bookKey: 'key', fileSha256: 'sha', title: '山下', state: 'stale' as const };
const status = {
  totalBooks: 4,
  indexedBooks: 1,
  totalPassages: 10,
  lastIndexedAtMs: 10,
  pendingBooks: 2,
  staleBooks: 1,
  unindexedBooks: 1,
  unavailableBooks: 1,
};
afterEach(() => {
  vi.restoreAllMocks();
  vi.unstubAllGlobals();
  vi.useRealTimers();
});
async function fixture(initial = manual) {
  vi.stubGlobal('IS_REACT_ACT_ENVIRONMENT', true);
  vi.useFakeTimers();
  const client = new QueryClient({ defaultOptions: { queries: { retry: false } } });
  const el = document.createElement('main');
  const root = createRoot(el);
  document.body.append(el);
  vi.spyOn(api, 'semanticStatus').mockResolvedValue({
    selected: 'off',
    books: 1,
    models: [],
    runtime: true,
    running: false,
    paused: false,
    failed: 0,
  });
  const read = vi.spyOn(api, 'getIndexSchedule').mockResolvedValue(initial);
  vi.spyOn(api, 'getSearchStatus').mockResolvedValue(status);
  vi.spyOn(api, 'getPendingBooks').mockResolvedValue({ books: [update] });
  const start = vi.spyOn(api, 'startKeywordIndex').mockResolvedValue(status);
  const save = vi
    .spyOn(api, 'saveIndexSchedule')
    .mockImplementation(async (plan) => ({ ...plan, revision: plan.revision + 1 }));
  const advance = () =>
    act(async () => {
      await vi.advanceTimersByTimeAsync(30);
    });
  const click = async (button: HTMLElement) => {
    await act(async () => button.click());
    await advance();
  };
  const button = (name: string) =>
    Array.from(el.querySelectorAll('button')).find((b) => b.textContent === name)!;
  await act(async () =>
    root.render(
      <QueryClientProvider client={client}>
        <IndexManagement />
      </QueryClientProvider>,
    ),
  );
  await advance();
  const close = () => {
    act(() => root.unmount());
    el.remove();
    client.clear();
  };
  return { el, read, save, start, click, button, advance, close };
}

it('requires explicit actions for all updates and queries pending titles on demand', async () => {
  const { el, start, click, button, advance, close } = await fixture();
  try {
    expect(start).not.toHaveBeenCalled();
    expect(api.getPendingBooks).not.toHaveBeenCalled();
    expect(el.textContent).toContain('未建 1 本 · 已过期 1 本 · 缺原件 1 本');
    const pending = el.querySelector('details')!;
    await act(async () => {
      pending.open = true;
      pending.dispatchEvent(new Event('toggle'));
    });
    await advance();
    expect(el.textContent).toContain('山下');
    await click(button('仅更新这本'));
    expect(start).toHaveBeenLastCalledWith(undefined, update);
    await click(button('更新待处理'));
    expect(start).toHaveBeenLastCalledWith(undefined, undefined);
    const confirm = vi.spyOn(window, 'confirm').mockReturnValueOnce(false).mockReturnValueOnce(true);
    await click(button('重建全部'));
    expect(start).toHaveBeenCalledTimes(2);
    await click(button('重建全部'));
    expect(confirm).toHaveBeenCalledTimes(2);
    expect(start).toHaveBeenCalledWith(true, undefined);
  } finally {
    close();
  }
});

it('remains manual until saved, persists a location-independent time, and can disable daily builds', async () => {
  const { el, save, start, click, button, advance, close } = await fixture();
  try {
    const toggle = el.querySelector<HTMLInputElement>('[aria-label="定时索引"] input')!;
    expect(toggle.checked).toBe(false);
    await click(toggle);
    const mode = el.querySelector<HTMLSelectElement>('[aria-label="定时索引类型"]')!;
    await act(async () => {
      mode.value = 'both';
      mode.dispatchEvent(new Event('change', { bubbles: true }));
    });
    await advance();
    expect(el.textContent).toContain('语义索引将跳过');
    expect(save).not.toHaveBeenCalled();
    await click(button('保存计划'));
    expect(save.mock.calls[0][0]).toEqual({
      ...manual,
      enabled: true,
      mode: 'both',
      utcOffsetMinutes: -new Date().getTimezoneOffset(),
    });
    expect(start).not.toHaveBeenCalled();
    await click(toggle);
    await click(button('保存计划'));
    expect(save.mock.calls[1][0]).toMatchObject({ revision: 1, enabled: false, mode: 'both' });
    expect(el.textContent).toContain('仅手动更新');
  } finally {
    close();
  }
});

it('does not rebase a stale edit on another browser’s updated plan', async () => {
  const { el, read, save, click, button, close } = await fixture({
    ...manual,
    revision: 2,
    enabled: true,
    utcOffsetMinutes: 480,
  });
  try {
    expect(el.textContent).toContain('UTC+08:00');
    await click(el.querySelector('[aria-label="定时索引"] input')!);
    read.mockResolvedValue({ ...manual, time: '12:34', enabled: true, revision: 3 });
    save.mockRejectedValueOnce(new ApiError(409, 'schedule_changed', 'stale'));
    await click(button('保存计划'));
    expect(button('保存计划').disabled).toBe(true);
    expect(el.textContent).toContain('另一处已修改计划');
    await click(button('取消'));
    expect(el.querySelector<HTMLInputElement>('input[type=time]')!.value).toBe('12:34');
    expect(save).toHaveBeenCalledTimes(1);
  } finally {
    close();
  }
});
