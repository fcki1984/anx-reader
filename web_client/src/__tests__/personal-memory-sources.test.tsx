import { act } from 'react';
import { createRoot, type Root } from 'react-dom/client';
import { MemoryRouter } from 'react-router-dom';
import { QueryClient, QueryClientProvider } from '@tanstack/react-query';
import { afterEach, beforeEach, expect, it, vi } from 'vitest';
import { PersonalMemory } from '../components/PersonalMemory';
import { resetCloudState } from '../api/cloudState';

const target = document.createElement('main');
const client = new QueryClient({ defaultOptions: { queries: { retry: false } } });
let root: Root;
const fetcher = vi.fn(async () => Response.json({
  kind: 'memories',
  items: [
    {
      id: '20', revision: 'r20',
      data: {
        text: '我偏好清晰简短的解释，附一个例子。', tags: [],
        sources: [{ sessionId: 'session / one', messageId: 'question & id' }],
      },
    },
    { id: '10', revision: 'r10', data: { text: '我喜欢清晰简短的解释。', tags: [] } },
  ],
}));

beforeEach(() => {
  vi.stubGlobal('IS_REACT_ACT_ENVIRONMENT', true);
  vi.stubGlobal('fetch', fetcher);
  document.body.appendChild(target);
  root = createRoot(target);
});

afterEach(() => {
  act(() => root.unmount());
  target.remove();
  client.clear();
  resetCloudState();
  vi.unstubAllGlobals();
});

it('shows a cloud-persisted source question and leaves similar memories for explicit review', async () => {
  await act(async () => root.render(
    <QueryClientProvider client={client}>
      <MemoryRouter><PersonalMemory /></MemoryRouter>
    </QueryClientProvider>,
  ));
  await act(async () => {
    await new Promise((resolve) => setTimeout(resolve, 0));
  });
  const source = target.querySelector<HTMLAnchorElement>('a[href="/ai?session=session%20%2F%20one&message=question%20%26%20id"]');
  expect(source?.textContent).toBe('来源提问');
  expect(target.textContent).toContain('自动候选与现有记忆可能表达相近偏好');
  const choose = [...target.querySelectorAll('button')].find((button) => button.textContent === '选择两条以核对')!;
  await act(async () => choose.click());
  expect(target.textContent).toContain('已选 2 条');
  expect([...target.querySelectorAll('button')].some((button) => button.textContent === '合并记忆')).toBe(true);
  expect(fetcher).toHaveBeenCalledTimes(1);
});
