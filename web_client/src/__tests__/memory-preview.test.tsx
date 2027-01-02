import { act } from 'react';
import { createRoot } from 'react-dom/client';
import { QueryClient, QueryClientProvider } from '@tanstack/react-query';
import { afterEach, beforeEach, expect, it, vi } from 'vitest';
import { AutomaticMemory } from '../components/PersonalMemory';
import { useToolPermissions, type ToolPermissions } from '../components/ToolPermissions';
import { ChatBubble } from '../components/ChatBubble';
import { api, libraryStorageKey } from '../api/client';
import { cloudState, resetCloudState } from '../api/cloudState';
import { memoryDefaults, memoryRequest, memorySettings, saveMemorySettings } from '../api/personalMemory';

const items = Array.from({ length: 14 }, (_, i) => ({ id: String(20 - i), text: '合成偏好 ' + (20 - i) }));
let permissions: ToolPermissions;
let el: HTMLElement;
let root: ReturnType<typeof createRoot>;
let client: QueryClient;
let paths: string[];
const sent: Record<string, unknown>[] = [];
const route = '["p","m","u","responses"]';
const enabled = { ...memoryDefaults, enabled: true, attachAll: true, route: 'default' };
const legacy = () => libraryStorageKey('chat-tools-v1.chat');
function View({ id }: { id: string }) {
  permissions = useToolPermissions(id, {});
  return <>{permissions.controls}</>;
}
async function render(child: React.ReactNode) {
  await act(async () => root.render(<QueryClientProvider client={client}>{child}</QueryClientProvider>));
  await act(async () => { await vi.advanceTimersByTimeAsync(20); });
}
const save = async () => {
  await act(async () => el.querySelector<HTMLButtonElement>('[type="submit"]')!.click());
  await act(async () => { await vi.advanceTimersByTimeAsync(20); });
};
const toggle = async () => act(async () => el.querySelector<HTMLInputElement>('[type="checkbox"]')!.click());

beforeEach(() => {
  vi.stubGlobal('IS_REACT_ACT_ENVIRONMENT', true);
  vi.useFakeTimers();
  resetCloudState();
  el = document.createElement('main');
  document.body.append(el);
  root = createRoot(el);
  client = new QueryClient({ defaultOptions: { queries: { staleTime: Infinity } } });
  client.setQueryData(['servicesConfig'], { ai: { providers: [] } });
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
  el.remove();
  client.clear();
  resetCloudState();
  vi.restoreAllMocks();
  vi.useRealTimers();
  vi.unstubAllGlobals();
});

it('uses only library settings to preview all enabled items and honor older extraction-only consent', async () => {
  saveMemorySettings({ ...enabled, attachAll: false });
  await render(<AutomaticMemory expanded />);
  expect(paths).toEqual([]);
  expect(el.textContent).toContain('旧版只自动保存');
  expect(memoryRequest(route)).not.toHaveProperty('memoryEnabled');
  expect(memoryRequest(route)).toMatchObject({ memoryAgent: '["p","m"]' });
  await toggle();
  expect(memoryRequest(route)).not.toHaveProperty('memoryEnabled');
  await save();
  expect(paths).toContain('/api/ai/memory/preview');
  expect(el.textContent).toContain('查看生效记忆（14 条）');
  expect([...el.querySelectorAll('li')].map((node) => node.textContent)).toEqual(items.map((item) => item.text));
  expect(memorySettings().scope).toBe('global');
});

it('omits empty previews even when the library switch is on', async () => {
  saveMemorySettings(enabled);
  const preview = vi.fn(async (_url: string) => Response.json({ items: [] }));
  vi.stubGlobal('fetch', preview);
  await render(<AutomaticMemory expanded />);
  expect(preview.mock.calls[0]?.[0]).toBe('/api/ai/memory/preview');
  expect(el.textContent).not.toMatch(/本轮将附带|查看生效记忆|0 条记忆|旧版中单独|跟随默认/);
});

it('preserves an earlier refusal across unrelated tool and rule changes until the library switch changes', async () => {
  saveMemorySettings({ ...enabled, rules: 'old rules' });
  cloudState.setItem(legacy(), JSON.stringify({ memoryAgent: 'off', memoryEffort: 'high' }));
  await render(<View id="chat" />);
  expect(permissions.options).not.toHaveProperty('memoryAgent');
  expect(el.textContent).not.toContain('记忆');
  act(() => permissions.change({ ...permissions.options, grants: ['calculator'] }));
  expect(JSON.parse(cloudState.getItem(legacy())!)).toMatchObject({ memoryAgent: 'off', calculator: true });
  await render(<AutomaticMemory expanded />);
  expect(el.textContent).toContain('旧版中单独关闭记忆的会话仍停用记忆');
  await act(async () => [...el.querySelectorAll('button')].find((b) => b.textContent === '恢复默认规则')!.click());
  await save();
  expect(memorySettings()).toMatchObject({ scope: '', rules: '' });
  expect(memoryRequest(route, 'chat')).toEqual({});
  expect(memoryRequest(route, 'other')).toMatchObject({ memoryEnabled: true, memoryDefault: true });
  await toggle();
  await save();
  expect(memoryRequest(route, 'chat')).toEqual({});
  expect(memorySettings().scope).toBe('global');
  await toggle();
  await save();
  expect(memoryRequest(route, 'chat')).toMatchObject({ memoryEnabled: true, memoryDefault: true });
  expect(el.textContent).not.toContain('旧版中单独');
});

it.each(['all', 'default', route])('ignores a prior %s grant with library memory disabled', async (memoryAgent) => {
  cloudState.setItem(legacy(), JSON.stringify({ memoryAgent, memoryEffort: 'high' }));
  await render(<View id="chat" />);
  await api.streamAiChat({ ...permissions.options, sessionId: 'chat', revision: 4, messages: [], memoryDefaultRoute: route }, {});
  expect(JSON.stringify(sent[0])).not.toContain('memory');
  expect(paths).toEqual([]);
});

it('applies one cloud switch to chat, retries and invitations, and rejects a pending turn after revocation', async () => {
  saveMemorySettings(enabled);
  cloudState.setItem(libraryStorageKey('tool-defaults-v1'), JSON.stringify({ allOff: true }));
  await render(<View id="chat" />);
  expect(permissions.options.grants).toEqual([]);
  const pending = permissions.options;
  const chat = { ...pending, sessionId: 'chat', revision: 4, messages: [], memoryDefaultRoute: route };
  const invitation = { messages: [], thought: { operationId: 'id', cfi: 'anchor' }, memoryDefaultRoute: route };
  await api.streamAiChat(chat, {});
  await api.streamAiChat({ ...chat, retryMessageId: 'id' }, {});
  await api.streamAiChat(invitation, {});
  expect(sent[0]).toMatchObject({ memoryAgent: '["p","m"]', memoryEnabled: true });
  for (const body of sent.slice(1)) {
    expect(body.memoryEnabled).toBe(true);
    expect(body).not.toHaveProperty('memoryAgent');
  }
  expect(paths).toEqual([]);
  await act(async () => saveMemorySettings(memoryDefaults));
  expect(pending.verifyTools?.('chat')).toBe(false);
  await api.streamAiChat(invitation, {});
  expect(JSON.stringify(sent.at(-1))).not.toContain('memory');
  await render(<View id="" />);
  expect(permissions.initialSettings).toBeUndefined();
});

it('only shows a positive count on replies and never re-queries memories in the retry menu', async () => {
  const answer = (memoryCount: number) => (
    <ChatBubble onJumpCitation={() => {}} actions={<span>重试</span>}
      message={{ role: 'assistant', id: 'old', content: '回答', memoryCount }} />
  );
  await render(answer(0));
  expect(el.textContent).not.toContain('记忆');
  await render(answer(14));
  expect(el.textContent).toContain('已附带 14 条记忆');
  await act(async () => {
    el.querySelector('summary')!.click();
    await vi.advanceTimersByTimeAsync(10);
  });
  expect(paths).toEqual([]);
});

it('shows old receipts and adopts a cloud update while settings stay open without adding chat controls', async () => {
  const key = libraryStorageKey('personal-memory-report-v1');
  const previous = { time: Date.now(), calls: 3, status: '新增 2 条' };
  cloudState.setItem(key, JSON.stringify(previous));
  await render(<AutomaticMemory expanded />);
  expect(el.textContent).toContain('新增 2 条');
  expect(el.querySelectorAll('input[type="checkbox"]')).toHaveLength(1);
  expect(el.querySelector('textarea')?.placeholder).toContain('回答风格和语言偏好');
  expect(el.textContent).toContain('无关条目也会发送并占用上下文');
  expect(el.textContent).toContain('即使附了图片或选文，你另写的偏好仍可记住');
  expect(el.textContent).toContain('选文、图片、引用、代码和 AI 回复不作为记忆来源');
  expect(el.textContent).toContain('提取模型看不到整库记忆');
  expect(el.textContent).toContain('可能再调用本轮对话模型核对');
  expect(el.textContent).not.toContain('最多选三条');
  act(() => {
    cloudState.setItem(key, JSON.stringify({
      time: Date.now() + 1000, calls: 4, updated: 1, duplicates: 1, protected: 1,
    }));
    window.dispatchEvent(new CustomEvent('anx:cloud-state', { detail: [key] }));
  });
  expect(el.textContent).toContain('更新 1 条、跳过 1 条重复记忆、有 1 条可能冲突，保留原记忆');
  expect(el.textContent).toContain('当前云库记录的调用 4');
  expect(el.textContent).not.toMatch(/新增 2 条|没有新记忆/);
  expect(paths).toEqual([]);
});

it('waits for the cloud to confirm the new switch before asking which memories take effect', async () => {
  let release!: () => void;
  vi.spyOn(cloudState, 'flush').mockImplementationOnce(() => new Promise<void>(resolve => { release = resolve; }));
  await render(<AutomaticMemory expanded />);
  await toggle();
  await save();
  expect(paths).not.toContain('/api/ai/memory/preview');
  await act(async () => release());
  await act(async () => { await vi.advanceTimersByTimeAsync(30); });
  expect(paths.filter(path => path === '/api/ai/memory/preview')).toHaveLength(1);
  expect(el.textContent).toContain('查看生效记忆（14 条）');
  await save();
  expect(paths.filter(path => path === '/api/ai/memory/stop')).toHaveLength(1);
});

it('links the last attempted question without exposing its contents and keeps one model picker', async () => {
  const key = libraryStorageKey('personal-memory-report-v1');
  cloudState.setItem(key, JSON.stringify({
    time: Date.now(), calls: 2, status: '已停止', sessionId: '一 /a', messageId: '问&b?',
  }));
  await render(<AutomaticMemory expanded />);
  expect(el.querySelector('a')?.getAttribute('href')).toBe(
    '/ai?session=' + encodeURIComponent('一 /a') + '&message=' + encodeURIComponent('问&b?'),
  );
  expect(el.textContent).not.toContain('按场景指定模型');
  expect(el.textContent).not.toContain('提取模型 ·');
  expect(el.querySelectorAll('select')).toHaveLength(0);
  expect(el.textContent).toContain('已停止');
});

it('cancels the in-flight cloud preview on revocation and cannot reuse it after re-enabling', async () => {
  saveMemorySettings(enabled);
  let release!: () => void;
  let previous: AbortSignal | undefined;
  let requests = 0;
  vi.stubGlobal('fetch', async (path: string, init?: RequestInit) => {
    if (path !== '/api/ai/memory/preview') return Response.json({ ok: true });
    if (++requests > 1) return Response.json({ items: [{ id: '2', text: '重新授权后的生效记录' }] });
    previous = init?.signal ?? undefined;
    await new Promise<void>(resolve => { release = resolve; });
    return Response.json({ items: [{ id: '1', text: '之前读取的过期记录' }] });
  });
  await render(<AutomaticMemory expanded />);
  expect(requests).toBe(1);
  await toggle();
  await save();
  expect(previous?.aborted).toBe(true);
  await toggle();
  await save();
  await act(async () => release());
  await act(async () => { await vi.advanceTimersByTimeAsync(30); });
  expect(requests).toBe(2);
  expect(el.textContent).toContain('重新授权后的生效记录');
  expect(el.textContent).not.toContain('之前读取的过期记录');
});
