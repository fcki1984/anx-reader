import { MemoryRouter } from 'react-router-dom';
import { ReadingRulesPanel } from '../reader/ReadingRulesPanel';
import type { FoliateBridge } from '../reader/foliateBridge';
import { act } from 'react';
import { createRoot } from 'react-dom/client';
import { QueryClient, QueryClientProvider } from '@tanstack/react-query';
import { afterEach, beforeEach, expect, it, vi } from 'vitest';
import { api, ApiError } from '../api/client';
import { ReadingProposals } from '../components/ReadingProposals';

const item = {
  state: 'pending',
  id: 'p123',
  sessionId: 'session',
  bookKey: 'a',
  tool: 'create_book_note',
  title: '保存读书笔记',
  before: '',
  after: '读书笔记草稿',
};
const props = {
  proposals: [item],
  grants: [item.tool],
  sessionId: 'session',
  bookKey: 'a',
  revision: 10,
};
const target = document.createElement('div');
let root: ReturnType<typeof createRoot>, client: QueryClient;
function button(label: string) {
  return Array.from(target.querySelectorAll('button')).find((b) => b.textContent === label)!;
}
function render(p: Parameters<typeof ReadingProposals>[0]) {
  return act(async () =>
    root.render(
      <QueryClientProvider client={client}>
        <ReadingProposals {...p} />
      </QueryClientProvider>,
    ),
  );
}
beforeEach(() => {
  vi.stubGlobal('IS_REACT_ACT_ENVIRONMENT', true);
  root = createRoot(target);
  client = new QueryClient({ defaultOptions: { queries: { retry: false } } });
});
afterEach(async () => {
  await act(async () => root.unmount());
  client.clear();
  vi.restoreAllMocks();
  vi.unstubAllGlobals();
});

it('requires the current grant, original session, matching edition and revision', async () => {
  const send = vi.spyOn(api, 'markProposal').mockResolvedValue({ ok: true });
  for (const delta of [
    { grants: [] },
    { sessionId: 'other' },
    { bookKey: 'b' },
    { revision: undefined },
    { disabled: true },
  ]) {
    await render({ ...props, ...delta });
    expect(button('确认应用').disabled).toBe(true);
    await act(async () => button('确认应用').click());
  }
  expect(send).not.toHaveBeenCalled();
});
it('each draft is reviewed separately, double clicks only send an immutable ID once', async () => {
  const send = vi.spyOn(api, 'markProposal').mockResolvedValue({ ok: true });
  const refresh = vi.fn();
  await render({
    ...props,
    onApplied: refresh,
    proposals: [item, { ...item, id: 'p2' }],
  });
  expect(target.textContent).toContain('读书笔记草稿');
  expect(send).not.toHaveBeenCalled();
  await act(async () => {
    button('确认应用').click();
    button('确认应用').click();
  });
  expect(send).toHaveBeenCalledTimes(1);
  expect(send).toHaveBeenCalledWith('session', 'p123', 'applied', 'create_book_note', 'a', 10);
  expect(refresh).toHaveBeenCalledOnce();
  expect(target.textContent).toContain('已应用');
  await render({
    ...props,
    grants: [],
    revision: 11,
    proposals: [
      { ...item, state: 'applied' },
      { ...item, id: 'p2' },
    ],
  });
  await act(async () => button('取消提议').click());
  expect(send).toHaveBeenLastCalledWith('session', 'p2', 'cancelled', undefined, 'a', 11);
  expect(target.textContent).toContain('已取消');
  expect(target.querySelectorAll('button')).toHaveLength(0);
});
it('never shows success for a stale response or retries automatically', async () => {
  const send = vi
    .spyOn(api, 'markProposal')
    .mockRejectedValue(new ApiError(409, 'proposal_changed', 'stale'));
  await render(props);
  await act(async () => button('确认应用').click());
  expect(send).toHaveBeenCalledOnce();
  expect(target.querySelector('[role=alert]')?.textContent).toContain('刷新');
  expect(target.textContent).not.toContain('已应用');
});
it('explains a cloud revocation and still allows cancellation without granting the tool', async () => {
  const reason = '工具授权已变化，本次没有应用提议。请核对权限后重新提出修改。';
  const send = vi.spyOn(api, 'markProposal')
    .mockRejectedValueOnce(new ApiError(409, 'proposal_permission_changed', reason))
    .mockResolvedValueOnce({ ok: true });
  await render(props);
  await act(async () => button('确认应用').click());
  expect(target.querySelector('[role=alert]')?.textContent).toBe(reason);
  expect(target.textContent).not.toContain('已应用');
  await render({ ...props, grants: [] });
  expect(button('确认应用').disabled).toBe(true);
  await act(async () => button('取消提议').click());
  expect(send).toHaveBeenLastCalledWith('session', 'p123', 'cancelled', undefined, 'a', 10);
  expect(target.textContent).toContain('已取消');
});

it('keeps proposals pending while another device is generating an answer', async () => {
  const reason = '相关会话正在生成回复，请等回复结束后刷新再试。';
  const send = vi.spyOn(api, 'markProposal')
    .mockRejectedValueOnce(new ApiError(409, 'proposal_busy', reason))
    .mockResolvedValueOnce({ ok: true });
  await render(props);
  await act(async () => button('确认应用').click());
  expect(send).toHaveBeenCalledOnce();
  expect(target.querySelector('[role=alert]')?.textContent).toBe(reason);
  expect(button('确认应用').disabled).toBe(false);
  await act(async () => button('确认应用').click());
  expect(target.textContent).toContain('已应用');
});
it('requires review of exact private versions, fetching originals only on request', async () => {
  const load = vi.spyOn(api, 'listReadingData').mockResolvedValue({
    kind: 'memories',
    items: [{ id: 'one', revision: 'r1', data: { text: '旧记忆' } }],
  });
  const memory = {
    ...item,
    id: 'memory',
    tool: 'personal_memory',
    before: '涉及 1 条记忆',
    originals: { kind: 'memories', items: { one: 'r1' } },
  };
  await render({ ...props, grants: ['personal_memory'], proposals: [memory] });
  expect(load).not.toHaveBeenCalled();
  expect(button('确认应用').disabled).toBe(true);
  await act(async () => button('核对原内容').click());
  await act(async () => {
    await new Promise((r) => setTimeout(r, 20));
  });
  expect(target.textContent).toContain('旧记忆');
  expect(button('确认应用').disabled).toBe(false);
  await act(async () => {
    client.setQueryData(['readingData', 'memories'], {
      kind: 'memories',
      items: [{ id: 'one', revision: 'r2', data: { text: '改过' } }],
    });
    await new Promise((r) => setTimeout(r, 20));
  });
  expect(button('确认应用').disabled).toBe(true);
  expect(target.textContent).not.toContain('旧记忆');
});

it('links a confirmed chapter rule to this exact edition and requires explicit preview and activation', async () => {
  const sha = 'a'.repeat(64);
  const rule = { id: 'exact', kind: 'chapters', sha };
  const draft = { ...item, tool: 'chapter_rule', state: 'applied', rule };
  await act(async () =>
    root.render(
      <QueryClientProvider client={client}>
        <MemoryRouter>
          <ReadingProposals {...props} proposals={[draft]} />
        </MemoryRouter>
      </QueryClientProvider>,
    ),
  );
  expect(target.querySelector('a')?.getAttribute('href')).toBe(
    '/read/a?sha=' + sha + '&rule=exact&rules=chapters',
  );
  const chapter = {
    id: 'exact',
    name: '目录',
    caseSensitive: false,
    multiLine: true,
    isBuiltin: false,
    pattern: '^第.+章',
    samples: [],
  };
  vi.spyOn(api, 'listReadingData').mockResolvedValue({
    kind: 'chapters',
    items: [{ id: 'exact', data: chapter }],
  });
  const call = vi
    .fn()
    .mockResolvedValue(JSON.stringify([{ label: '第一章', href: 'chapter.xhtml', rank: 1, fraction: 0 }]));
  const onOutline = vi.fn();
  await act(async () =>
    root.render(
      <QueryClientProvider client={client}>
        <ReadingRulesPanel
          start="chapters"
          targetId="exact"
          bridge={{ call } as unknown as FoliateBridge}
          onOutline={onOutline}
        />
      </QueryClientProvider>,
    ),
  );
  await act(async () => {
    await new Promise((r) => setTimeout(r, 20));
  });
  expect(target.querySelector<HTMLSelectElement>('select[aria-label="目录来源"]')?.value).toBe('exact');
  expect(call).not.toHaveBeenCalled();
  await act(async () => button('预览目录').click());
  expect(call).toHaveBeenCalledWith('scanEpubOutline', chapter);
  expect(onOutline).not.toHaveBeenCalled();
  await act(async () => button('应用到本书').click());
  expect(onOutline).toHaveBeenCalledOnce();
});

it('reviews one complete shelf batch and sends only the stored proposal ID after explicit approval', async () => {
  const invalidate = vi.spyOn(client, 'invalidateQueries');
  const send = vi.spyOn(api, 'markProposal').mockResolvedValue({ ok: true });
  const move = {
    ...item, tool: 'bookshelf_organize', bookKey: undefined, shelfBatch: true,
    title: '整批整理书架（4 项）', after: '新建文件夹 春日\n移动 <山居> 到春日\n删除移空后的文件夹 待整理\n加入书柜 待读',
  };
  const draft = { ...props, bookKey: undefined, proposals: [move], grants: ['bookshelf_lookup'] };
  await render(draft);
  expect(target.querySelectorAll('ol li')).toHaveLength(4);
  expect(target.textContent).toContain('加入书柜 待读');
  expect(target.textContent).toContain('<山居>');
  expect(button('确认整批应用').disabled).toBe(true);
  expect(button('取消整批').disabled).toBe(false);
  await render({ ...draft, grants: [move.tool] });
  expect(send).not.toHaveBeenCalled();
  await act(async () => button('确认整批应用').click());
  expect(send).toHaveBeenCalledOnce();
  expect(send).toHaveBeenCalledWith('session', move.id, 'applied', move.tool, undefined, 10);
  expect(invalidate).toHaveBeenCalledWith({ queryKey: ['cabinets'] });
  expect(invalidate).toHaveBeenCalledWith({ queryKey: ['groups'] });
  expect(target.textContent).toContain('已应用');
  expect(target.querySelector('article details')?.hasAttribute('open')).toBe(false);
  expect(target.querySelectorAll('article details li')).toHaveLength(4);
  expect(target.querySelectorAll('article button')).toHaveLength(0);
});

it('can cancel a tag batch after revocation and cannot apply it later', async () => {
  const send = vi.spyOn(api, 'markProposal').mockResolvedValue({ ok: true });
  const edit = {
    ...item, tool: 'apply_book_tags', bookKey: undefined, shelfBatch: true,
    title: '整理标签', after: '全库合并标签 春天 → 春日\n设置《山居》标签',
  };
  await render({ ...props, bookKey: undefined, proposals: [edit], grants: [] });
  await act(async () => button('取消整批').click());
  expect(send).toHaveBeenCalledWith('session', edit.id, 'cancelled', undefined, undefined, 10);
  expect(target.textContent).toContain('已取消');
  expect(target.querySelectorAll('article details li')).toHaveLength(2);
  expect(target.querySelectorAll('button')).toHaveLength(0);
});
