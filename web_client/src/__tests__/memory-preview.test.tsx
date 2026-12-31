import { act } from 'react';
import { createRoot } from 'react-dom/client';
import { QueryClient, QueryClientProvider } from '@tanstack/react-query';
import { afterEach, beforeEach, expect, it, vi } from 'vitest';
import { ChatMemory } from '../components/MemoryPreview';
import { useToolPermissions, type ToolPermissions } from '../components/ToolPermissions';
import { ChatBubble } from '../components/ChatBubble';
import { api, libraryStorageKey } from '../api/client';
import { cloudState, resetCloudState } from '../api/cloudState';
import { memoryDefaults, memoryRequest, saveMemorySettings } from '../api/personalMemory';

const items = Array.from({ length: 14 }, (_, i) => ({ id: String(20 - i), text: '合成偏好 ' + (20 - i) }));
let permissions: ToolPermissions;
let el: HTMLElement;
let root: ReturnType<typeof createRoot>;
let client: QueryClient;
let paths: string[];
const sent: Record<string, unknown>[] = [];
function View({ id }: { id: string }) {
  permissions = useToolPermissions(id, {});
  return <ChatMemory permissions={permissions} sessionId={id} tip={2} revision={4} disabled={false} />;
}
async function render(id = 'chat') {
  await act(async () => root.render(<QueryClientProvider client={client}><View id={id} /></QueryClientProvider>));
  await act(async () => { await vi.advanceTimersByTimeAsync(20); });
}
const toggle = () => el.querySelector<HTMLInputElement>('[aria-label="记忆"]')!;
const click = async () => {
  await act(async () => toggle().click());
  await act(async () => { await vi.advanceTimersByTimeAsync(20); });
};

beforeEach(() => {
  vi.stubGlobal('IS_REACT_ACT_ENVIRONMENT', true);
  vi.useFakeTimers();
  resetCloudState();
  el = document.createElement('main');
  root = createRoot(el);
  client = new QueryClient();
  paths = [];
  sent.length = 0;
  vi.stubGlobal('fetch', async (path: string, init?: RequestInit) => {
    if (path === '/api/ai/chat/stream') {
      sent.push(JSON.parse(String(init?.body)));
      return new Response('event: done\ndata: {"text":"saved","memoryCount":14}\n\n');
    }
    paths.push(path);
    return Response.json({ items });
  });
});
afterEach(() => {
  act(() => root.unmount());
  client.clear();
  resetCloudState();
  vi.useRealTimers();
  vi.unstubAllGlobals();
});

it('keeps legacy extraction separate until the user opts in and preserves server order beyond ten items', async () => {
  saveMemorySettings({ ...memoryDefaults, enabled: true, route: 'default' });
  await render();
  expect(paths).toEqual([]);
  expect(toggle().checked).toBe(false);
  expect(el.textContent).toContain('旧设置仅自动提取');
  await click();
  expect(toggle().checked).toBe(true);
  expect(paths).toEqual(['/api/ai/memory/preview?sessionId=chat&tip=2']);
  expect(el.textContent).toContain('本轮将附带全部 14 条记忆');
  expect([...el.querySelectorAll('li')].map((node) => node.textContent)).toEqual(items.map((item) => item.text));
  expect(el.textContent).not.toMatch(/相关记忆|本轮附带一条|管理个人记忆/);
  expect(el.querySelector('a')?.getAttribute('href')).toContain('item=memory');
  expect(permissions.options.grants).toEqual([]);
  await act(async () => {
    window.dispatchEvent(new CustomEvent('anx:cloud-state', { detail: [libraryStorageKey('personal-memory-v1.12')] }));
    await vi.advanceTimersByTimeAsync(20);
  });
  expect(paths).toHaveLength(2);
  const done = vi.fn();
  await api.streamAiChat({ ...permissions.options, sessionId: 'chat', revision: 4, messages: [] }, { onDone: done });
  expect(done.mock.calls[0][0].memoryCount).toBe(14);
  expect(sent[0].memoryEnabled).toBe(true);
  expect(JSON.stringify(sent)).not.toContain('合成偏好');
  await render('other');
  expect(toggle().checked).toBe(false);
  await render();
  expect(toggle().checked).toBe(true);
  await click();
  expect(toggle().checked).toBe(false);
  expect(el.querySelector('ol')).toBeNull();
  expect(memoryRequest(permissions.options.memoryAgent).memoryAgent).toBeUndefined();
});

it('keeps attachment independent from tool grants and rejects a pending turn after memory settings change', async () => {
  saveMemorySettings({ ...memoryDefaults, enabled: true, attachAll: true });
  cloudState.setItem(libraryStorageKey('tool-defaults-v1'), JSON.stringify({ allOff: true }));
  await render('');
  expect(toggle().checked).toBe(true);
  expect(paths).toEqual(['/api/ai/memory/preview']);
  expect(permissions.options.grants).toEqual([]);
  const pending = permissions.options;
  await act(async () => saveMemorySettings(memoryDefaults));
  expect(toggle().checked).toBe(false);
  expect(pending.verifyTools?.('')).toBe(false);
  await click();
  expect(JSON.parse(permissions.initialSettings!)).toEqual({ memoryAgent: 'all' });
  expect(memoryRequest('all').memoryAgent).toBeUndefined();
  expect(memoryRequest('all', undefined, '["p","m","u","responses"]')).toMatchObject({
    memoryAgent: '["p","m"]', memoryDefault: true,
  });
});

it('shows only what was attached on a historical answer without claiming use', async () => {
  await act(async () => root.render(
    <QueryClientProvider client={client}>
      <ChatBubble memorySession="chat" onJumpCitation={() => {}} actions={<span>重试</span>}
        message={{ role: 'assistant', id: 'old', content: '回答', memoryCount: 14 }} />
    </QueryClientProvider>,
  ));
  expect(el.textContent).toContain('已附带 14 条记忆');
  expect(paths).toEqual([]);
  await act(async () => {
    el.querySelector('summary')!.click();
    await vi.advanceTimersByTimeAsync(10);
  });
  expect(paths).toEqual(['/api/ai/memory/preview?sessionId=chat&retryMessageId=old']);
});
