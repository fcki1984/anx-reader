import * as skillSelection from '../api/skillSelection';
import { TurnSkills } from '../components/SkillChoices';
import { resetCloudState } from '../api/cloudState';
import { act } from 'react';
import { createRoot } from 'react-dom/client';
import { QueryClient, QueryClientProvider } from '@tanstack/react-query';
import { afterEach, beforeEach, expect, it, vi } from 'vitest';
import { api, ApiError } from '../api/client';
import { lastUsed, recordLastUse, mergeReceipt, saveLocalMemory } from '../api/personalMemory';
import type { AiSession } from '../api/types';
import { useSessionRole } from '../components/SessionRole';
import { CompanionCatalog } from '../components/CompanionCatalog';
import { UsedMemories } from '../components/PersonalMemory';

const session: AiSession = {
  id: 'one',
  roleId: 'custom',
  revision: 10,
  bookKey: 'book',
  messages: [
    { role: 'user', id: 'u', content: 'question' },
    { role: 'assistant', id: 'a', content: 'answer' },
  ],
};
const role = { id: 'custom', data: { name: '例子', body: '举例说明' } };
const memories = [
  { id: '1', revision: 'a', data: { text: 'selected-one', tags: [] } },
  { id: '2', revision: 'b', data: { text: 'selected-two', tags: [] } },
  { id: '3', revision: 'c', data: { text: 'private-unrelated', tags: [] } },
];
const client = new QueryClient({ defaultOptions: { queries: { retry: false, staleTime: Infinity } } });
const host = document.createElement('div');
let root: ReturnType<typeof createRoot>;
let state: ReturnType<typeof useSessionRole>;
const updated = vi.fn(),
  conflict = vi.fn();
const show = (content: React.ReactNode) =>
  act(async () => {
    root.render(<QueryClientProvider client={client}>{content}</QueryClientProvider>);
  });
function Role({ active }: { active?: AiSession }) {
  state = useSessionRole(active, updated, conflict);
  return state.picker(false);
}
const picker = () => host.querySelector('select')!;
const choose = (value: string) =>
  act(async () => {
    picker().value = value;
    picker().dispatchEvent(new Event('change', { bubbles: true }));
  });
const originalShow = HTMLDialogElement.prototype.showModal;
const originalClose = HTMLDialogElement.prototype.close;
beforeEach(() => {
  vi.stubGlobal('IS_REACT_ACT_ENVIRONMENT', true);
  HTMLDialogElement.prototype.showModal = function () {
    this.open = true;
  };
  HTMLDialogElement.prototype.close = function () {
    this.open = false;
  };
  root = createRoot(host);
  client.setQueryData(['readingData', 'roles'], { items: [role] });
});
afterEach(() => {
  act(() => root.unmount());
  client.clear();
  resetCloudState();
  HTMLDialogElement.prototype.showModal = originalShow;
  HTMLDialogElement.prototype.close = originalClose;
  vi.restoreAllMocks();
  vi.unstubAllGlobals();
  vi.clearAllMocks();
});
it('shows the resolved default once while the choice continues following changes until pinned', async () => {
  const values: Record<string, string> = { aiReadingPersona: 'scholar' };
  vi.stubGlobal('fetch', async () => Response.json({ values, conflicts: [] }));
  const shown = () => host.querySelector('[data-resolved-choice]')?.textContent;
  await show(<Role />);
  await act(async () => {
    await client.refetchQueries({ queryKey: ['preferences', 'ai'] });
  });
  // A refetch resolves before TanStack Query notifies the React observer.
  // Wait for that render instead of assuming it happened in the same tick.
  await vi.waitFor(async () => {
    await act(async () => { await new Promise(resolve => setTimeout(resolve, 0)); });
    expect(shown()).toBe('学者精读');
  });
  expect(picker().value).toBe('');
  expect(picker().options[0].textContent).toBe('跟随默认');
  expect([...picker().options].filter((o) => o.textContent === shown())).toHaveLength(1);
  await choose('scholar');
  values['localReadingSkill.selectedRole'] = 'custom';
  await act(async () => {
    await client.refetchQueries({ queryKey: ['preferences', 'ai'] });
  });
  expect(shown()).toBe('学者精读');
  expect(picker().value).toBe('scholar');
  await choose('');
  await vi.waitFor(async () => {
    await act(async () => { await new Promise(resolve => setTimeout(resolve, 0)); });
    expect(shown()).toBe('例子');
  });
  expect(state.id).toBe('');
});

it('does not create empty chats and saves only an existing version with its original messages', async () => {
  const save = vi
    .spyOn(api, 'upsertAiSession')
    .mockResolvedValue({ ok: true, seq: 11, session: { ...session, roleId: 'scholar', revision: 11 } });
  await show(<Role />);
  await choose('critical');
  expect(state.id).toBe('critical');
  expect(save).not.toHaveBeenCalled();
  const discussionKey = ['aiSessions', 'passageDiscussions', 'book', 'sha', undefined];
  const bookKey = ['aiSessions', 'book', 'book'];
  const projected = { questions: [{ messageId: 'u' }] };
  client.setQueryData(discussionKey, projected);
  client.setQueryData(bookKey, { sessions: [session] });
  client.setQueryData(['aiSessions'], { sessions: [{ ...session, revision: 12 }] });
  await show(<Role active={session} />);
  await choose('scholar');
  expect(state.issue).toBeFalsy();
  expect(client.getQueryData(discussionKey)).toEqual(projected);
  expect(client.getQueryData(bookKey)).toMatchObject({ sessions: [{ revision: 11, roleId: 'scholar' }] });
  expect(client.getQueryData(['aiSessions'])).toMatchObject({ sessions: [{ revision: 12, roleId: 'custom' }] });
  expect(save).toHaveBeenCalledExactlyOnceWith('one', { ...session, roleId: 'scholar' });
  expect(updated).toHaveBeenCalledExactlyOnceWith(session, 11, {
    ...session,
    roleId: 'scholar',
    revision: 11,
  });
  await show(<Role active={{ ...session, readOnly: true }} />);
  expect(picker().disabled).toBe(true);
  await choose('feynman');
  expect(save).toHaveBeenCalledTimes(1);
});
it('rejects conflicting or missing roles, rechecks custom roles before submission and allows deliberate reset', async () => {
  vi.spyOn(api, 'listReadingData').mockResolvedValue({ kind: 'roles', items: [] });
  const save = vi
    .spyOn(api, 'upsertAiSession')
    .mockResolvedValue({ ok: true, seq: 11, session: { ...session, roleId: '', revision: 11 } });
  await show(<Role active={session} />);
  expect(state.blocked).toBe(false);
  await act(async () => {
    expect(await state.verify()).toBe(false);
  });
  await show(<Role active={session} />);
  expect(state.blocked).toBe(true);
  expect(host.textContent).toContain('原角色不可用，请重选');
  expect(picker().value).toBe('custom');
  await choose('');
  expect(save).toHaveBeenCalledExactlyOnceWith('one', { ...session, roleId: '' });
  client.setQueryData(['readingData', 'roles'], { items: [{ ...role, hasConflict: true }] });
  await show(<Role active={session} />);
  expect(state.blocked).toBe(true);
  expect(picker().selectedOptions[0].disabled).toBe(true);
});
it('leaves the old revision intact after a conflicting save and never uses an unconfirmed choice in another chat', async () => {
  let reject!: (e: Error) => void;
  vi.spyOn(api, 'upsertAiSession').mockImplementation(
    () =>
      new Promise((_, no) => {
        reject = no;
      }),
  );
  await show(<Role active={session} />);
  await choose('critical');
  expect(picker().disabled).toBe(true);
  expect(state.blocked).toBe(true);
  await show(<Role active={{ ...session, id: 'two', roleId: 'scholar' }} />);
  await act(async () => reject(new ApiError(409, 'conversation_changed', 'Conflict')));
  expect(conflict).toHaveBeenCalledExactlyOnceWith(session);
  expect(updated).not.toHaveBeenCalled();
  expect(picker().value).toBe('scholar');
  expect(host.querySelector('[role=alert]')).toBeNull();
});
it('keeps legacy receipts tied to an exact answer and drops the shortcut on a new turn', async () => {
  const turn = { sessionId: 'one', revision: 10, messages: [{ role: 'user', content: 'fixture' }] };
  vi.stubGlobal(
    'fetch',
    vi.fn()
      .mockResolvedValueOnce(new Response('event: done\ndata: {"text":"second","messageId":"b","revision":13}\n\n')),
  );
  recordLastUse('one', ['1'], 'a', 11);
  expect(lastUsed('one', 'a')).toEqual(['1']);
  expect(lastUsed('two', 'a')).toEqual([]);
  expect(lastUsed('one', 'other')).toEqual([]);
  recordLastUse('one', ['2'], 'older', 9);
  expect(lastUsed('one', 'a')).toEqual(['1']);
  await api.streamAiChat({ ...turn, revision: 12 }, {});
  expect(lastUsed('one', 'b')).toEqual([]);
  expect(lastUsed('one')).toEqual([]);
  recordLastUse('one', ['2'], 'older', 9);
  expect(lastUsed('one')).toEqual([]);
  recordLastUse('one', ['2']);
  expect(lastUsed('one', 'a')).toEqual(['1']);
  expect(lastUsed('one')).toEqual(['2']);
});
it('a direct memory view starts filtered, never shows pending unrelated merges, and does not follow another turn or library', async () => {
  client.setQueryData(['readingData', 'memories'], { kind: 'memories', items: memories });
  saveLocalMemory('3', { source: 'private-unrelated-source' });
  mergeReceipt([memories[2]], {});
  recordLastUse('one', ['1', '2'], 'a', 11);
  recordLastUse('two', ['3'], 'a', 11);
  await show(<UsedMemories sessionId="one" messageId="a" />);
  expect(host.textContent).toContain('本轮已附带 2 条个人记忆');
  await act(async () => host.querySelector('button')!.click());
  const dialog = host.querySelector('dialog')!;
  expect(dialog.querySelectorAll('article')).toHaveLength(2);
  expect(dialog.textContent).not.toContain('private-unrelated');
  expect(dialog.textContent).not.toContain('新增记忆');
  expect(dialog.textContent).toContain('暂停');
  await show(<UsedMemories sessionId="two" messageId="a" />);
  expect(host.querySelector('dialog')).toBeNull();
  expect(host.textContent).toContain('本轮已附带 1 条个人记忆');
  await show(<UsedMemories sessionId="one" messageId="b" />);
  expect(host.textContent).toBe('');
  vi.stubGlobal(
    'fetch',
    vi.fn(async () => Response.json({ deviceId: 'web', libraryId: 'second', generation: 'new' })),
  );
  await api.me();
  await show(<UsedMemories sessionId="one" messageId="a" />);
  expect(host.textContent).toBe('');
});

it('opens long roles and skills in full, warns about old readers and allows long trials', async () => {
  const name = '角色名'.repeat(50) + '尾';
  const body = '阅读方法'.repeat(3000) + '指令尾';
  const record = { id: 'editor', revision: 'r', data: { name, body } };
  client.setQueryData(['servicesConfig'], {});
  Object.defineProperty(Element.prototype, 'scrollIntoView', { configurable: true, value: vi.fn() });
  try {
    for (const kind of ['roles', 'skills'] as const) {
      client.setQueryData(['readingData', kind], { items: [record] });
      await show(<CompanionCatalog key={kind} knowledgeTab={kind} />);
      expect(host.textContent).toContain('旧版原生客户端无法同步');
      const edit = [...host.querySelectorAll('button')].find((item) => item.textContent === '编辑')!;
      await act(async () => edit.click());
      const input = host.querySelector<HTMLInputElement>('input[placeholder="名称 / 标题"]')!;
      const instructions = host.querySelector<HTMLTextAreaElement>('textarea[placeholder="详细指令…"]')!;
      expect(input.value).toBe(name);
      expect(instructions.value).toBe(body);
      expect(input.hasAttribute('maxlength')).toBe(false);
      expect(instructions.hasAttribute('maxlength')).toBe(false);
      if (kind === 'skills') {
        expect(host.querySelector('textarea[aria-label="试用样例"]')!.hasAttribute('maxlength')).toBe(false);
      }
    }
  } finally { Reflect.deleteProperty(Element.prototype, 'scrollIntoView'); }
});

it('distinguishes a same-name custom role when picking and reopening it', async () => {
  const name = '通用伴读';
  client.setQueryData(['readingData', 'roles'], {
    items: [
      { ...role, data: { ...role.data, name } },
      { ...role, id: 'named', data: { ...role.data, name: name + '（自定义）' } },
    ],
  });
  await show(<Role active={session} />);
  const choices = [...picker().options].map((o) => o.textContent);
  expect(new Set(choices).size).toBe(choices.length);
  expect(choices).toContain('通用伴读（自定义）');
  expect(host.querySelector('[data-resolved-choice]')?.textContent).toBe('通用伴读（自定义）');
});

it('selects by ID even when two methods have the same visible name', async () => {
  const revision = 'a'.repeat(64);
  vi.spyOn(skillSelection, 'enabledSkills').mockReturnValue({ custom: revision, named: revision });
  client.setQueryData(['readingData', 'skills'], {
    items: [
      { id: 'custom', revision, data: { name: '术语辨析', body: '用例' } },
      { id: 'named', revision, data: { name: '术语辨析（自定义）', body: '用例' } },
    ],
  });
  const change = vi.fn();
  await show(<TurnSkills ids={['terms']} change={change} />);
  const choices = [...host.querySelectorAll('label')].map((item) => item.textContent);
  expect(new Set(choices).size).toBe(choices.length);
  const label = [...host.querySelectorAll('label')].find((item) => item.textContent?.includes('术语辨析（自定义）'));
  act(() => label!.querySelector('input')!.click());
  expect(change).toHaveBeenCalledWith(['terms', 'custom']);
});
