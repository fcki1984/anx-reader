import { act } from 'react';
import { createRoot, type Root } from 'react-dom/client';
import { MemoryRouter } from 'react-router-dom';
import { QueryClient, QueryClientProvider } from '@tanstack/react-query';
import { afterEach, beforeEach, expect, it, vi } from 'vitest';
import { PersonalMemory } from '../components/PersonalMemory';
import { cloudState, resetCloudState } from '../api/cloudState';
import { libraryStorageKey } from '../api/client';
import { localMemory, saveLocalMemory, type MemoryItem, type Write } from '../api/personalMemory';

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
  vi.restoreAllMocks();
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

async function show(items: MemoryItem[]) {
  client.setQueryData(['readingData', 'memories'], { kind: 'memories', items });
  client.setDefaultOptions({ queries: { staleTime: Infinity, retry: false } });
  await act(async () => root.render(
    <QueryClientProvider client={client}>
      <MemoryRouter><PersonalMemory /></MemoryRouter>
    </QueryClientProvider>,
  ));
}
const button = (text: string) => {
  const b = [...target.querySelectorAll('button')].find(el => el.textContent === text);
  expect(b, 'missing ' + text).toBeDefined();
  return b!;
};
const click = (text: string) => act(async () => button(text).click());
const type = async (input: HTMLInputElement | HTMLTextAreaElement, value: string) => {
  await act(async () => {
    Object.getOwnPropertyDescriptor(Object.getPrototypeOf(input), 'value')!.set!.call(input, value);
    input.dispatchEvent(new Event('input', { bubbles: true }));
  });
};
const memory = (id: string, text: string): MemoryItem => ({ id, data: { text, tags: [] }, revision: 'r' + id });

it('keeps new input after a 409 and compares the exact cloud version before continuing an edit', async () => {
  const old = memory('42', '旧记录');
  const current = { ...old, revision: 'new-version', data: { text: '另一设备的更正', tags: ['新标签'] } };
  const writes: Write[] = [];
  vi.stubGlobal('fetch', vi.fn(async (_: string, init: RequestInit) => {
    if (init.method === 'GET') return Response.json({ items: [current] });
    writes.push(JSON.parse(String(init.body)).writes[0]);
    if (writes.length === 1) return Response.json({ error: 'memory_changed' }, { status: 409 });
    const local = structuredClone(writes.at(-1)!.local!);
    local.originals![0].revision = 'saved';
    return Response.json({ revisions: { '42': 'saved' }, locals: { '42': local } });
  }));
  await show([old]);
  await click('编辑');
  const input = target.querySelector('textarea')!;
  const source = target.querySelector<HTMLInputElement>('form input:not([type])')!;
  expect(input.hasAttribute('maxlength')).toBe(false);
  expect(source.hasAttribute('maxlength')).toBe(false);
  const next = '新的表达'.repeat(410) + '末字';
  await type(input, next);
  await click('保存记忆');
  await act(async () => { await new Promise(resolve => setTimeout(resolve, 10)); });
  expect(input.value).toBe(next);
  expect(target.querySelector('[role=alert]')?.textContent).toContain(current.data.text);
  expect(button('保存记忆').disabled).toBe(true);
  expect(writes).toHaveLength(1);
  await click('保留输入，按最新版本继续编辑');
  expect(input.value).toBe(next);
  expect(button('保存记忆').disabled).toBe(false);
  await click('保存记忆');
  expect(writes).toHaveLength(2);
  expect(target.querySelector('textarea')).toBeNull();
  expect(writes[1]).toMatchObject({
    revision: current.revision, data: { text: next, tags: current.data.tags },
    local: { edited: true, originals: [{ data: current.data }] },
  });
});

it('keeps the active, paused and conflicting sets distinct and identifies protected items from the last check', async () => {
  const active = memory('1', '第一条生效');
  const paused = memory('2', '第二条暂停');
  const conflict = { ...memory('3', '第三条冲突'), hasConflict: true, conflictVersions: [
    { stamp: 'a', data: { text: '设备甲原文', tags: [] } }, { stamp: 'b', data: null },
  ] };
  saveLocalMemory('2', { paused: true });
  cloudState.setItem(libraryStorageKey('personal-memory-report-v1'), JSON.stringify({
    calls: 4, time: Date.now(), protected: 1, protectedIds: ['2'],
  }));
  await show([active, paused, conflict]);
  expect(target.querySelectorAll('article')).toHaveLength(3);
  await click('已启用');
  expect(target.querySelectorAll('article')).toHaveLength(1);
  expect(target.textContent).toContain(active.data.text);
  await click('已暂停');
  expect(target.querySelectorAll('article')).toHaveLength(1);
  expect(target.textContent).toContain(paused.data.text);
  await click('待核对版本（1）');
  expect(target.querySelectorAll('article')).toHaveLength(1);
  expect(target.textContent).toContain('设备甲原文');
  expect(target.querySelector('article input')?.hasAttribute('disabled')).toBe(true);
  await click('上次保留的记忆');
  expect(target.querySelectorAll('article')).toHaveLength(1);
  expect(target.textContent).toContain(paused.data.text);
  expect(target.textContent).toContain('上次自动检查保留了这条记忆');
});

it('exposes every distinct source, allows searching the original question, and leaves stale correction history read-only', async () => {
  const current = memory('71', '当前版本');
  const sources = Array.from({ length: 28 }, (_, i) => ({ sessionId: 'session / ' + i, messageId: 'which ?' + i }));
  current.data.sources = sources;
  saveLocalMemory('71', {
    corrected: true, automatic: true, session: sources[0].sessionId,
    originals: [{ id: '71', revision: 'prior', data: { text: '最初版本', tags: [], sources: [sources[0]] }, local: {} }],
  });
  await show([current, memory('72', '另一条')]);
  const links = [...target.querySelectorAll<HTMLAnchorElement>('article a')];
  expect(links).toHaveLength(29);
  expect(links[27].getAttribute('href')).toBe('/ai?session=session%20%2F%2027&message=which%20%3F27');
  expect(target.textContent).toContain('查看自动更正前的原文');
  expect(target.textContent).toContain('最初版本');
  expect(target.textContent).toContain('当前版本已变化');
  expect(target.textContent).not.toContain('撤回自动更正');
  await type(target.querySelector('input[type=search]')!, 'which ?27');
  expect(target.querySelectorAll('article')).toHaveLength(1);
  expect(target.textContent).toContain('当前版本');
});

it('surfaces all further matches and never merges a suggested pair without an explicit confirmation', async () => {
  const automatic = memory('800', '始终给出三个简洁的示例并解释内容');
  automatic.data.sources = [{ sessionId: 's', messageId: 'q' }];
  const matches = Array.from({ length: 19 }, (_, i) => memory(String(i), automatic.data.text + ' ' + i));
  await show([automatic, ...matches]);
  expect(target.querySelectorAll('aside')).toHaveLength(12);
  await click('显示更多相近记忆');
  expect(target.querySelectorAll('aside')).toHaveLength(19);
  await click('选择两条以核对');
  await click('合并记忆');
  expect(target.textContent).toContain('确认合并');
  await click('取消编辑');
  expect(localMemory('800')).toEqual({});
});
