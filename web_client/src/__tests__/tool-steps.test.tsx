import { act } from 'react';
import { createRoot } from 'react-dom/client';
import { afterEach, beforeEach, expect, it, vi } from 'vitest';
import type { AiChatMessage, AiSession, ToolReceipt } from '../api/types';
import { modelContext } from '../api/context';
import { useReplyView } from '../components/useReplyView';
import { ChatBubble } from '../components/ChatBubble';
import { ToolSteps } from '../components/ConversationDetails';

const book: ToolReceipt = {
  name: 'search_book',
  status: 'success',
  executor: 'agent',
  retrieval: 'hybrid',
  indexStatus: 'ready',
  returned: 1,
  details: [{ kind: 'passage', index: 1, bookTitle: '渡口', chapter: '第二章', excerpt: '渡船已经靠岸。' }],
};
const notes: ToolReceipt = {
  name: 'search_notes',
  status: 'success',
  executor: 'main',
  returned: 4,
  details: [
    { kind: 'thought', index: 2, bookTitle: '渡口', chapter: '第二章', excerpt: '读者想法：他想留在这里。' },
    { kind: 'reply', index: 3, bookTitle: '渡口', chapter: '第二章', excerpt: 'AI 回复：也许他想等一个人。' },
    { kind: 'note', index: 4, bookTitle: '文集', chapter: '第 15 页', excerpt: '读者笔记：对照上文。' },
    { kind: 'bookmark', index: 5, bookTitle: '文集', chapter: '第 16 页', excerpt: '摘录：次日。' },
  ],
};
const lookup: ToolReceipt = { name: 'search_notes', status: 'pending' };
let container: HTMLElement;
let root: ReturnType<typeof createRoot>;
const details = () => container.querySelector<HTMLDetailsElement>('details[aria-label="工具过程"]');
const summary = () => details()?.querySelector('summary')?.textContent;

beforeEach(() => {
  vi.stubGlobal('IS_REACT_ACT_ENVIRONMENT', true);
  container = document.createElement('main');
  root = createRoot(container);
});
afterEach(() => {
  act(() => root.unmount());
  vi.useRealTimers();
  vi.unstubAllGlobals();
});

for (const inBook of [false, true]) {
  it(
    'keeps the disclosure above the answer across real updates and a stopped reply, inBook=' + inBook,
    () => {
      const render = (message: AiChatMessage, generating?: boolean) =>
        act(() =>
          root.render(
            <ChatBubble message={message} generating={generating} book={inBook} onJumpCitation={() => {}} />,
          ),
        );
      const start: AiChatMessage = { id: 'streaming', role: 'assistant', content: '' };
      render(start);
      expect(details()).toBeNull();
      render({ ...start, toolSteps: [] });
      expect(details()).toBeNull();
      render({ ...start, toolSteps: [{ name: 'search_book', status: 'pending' }] });
      const first = details()!;
      expect(first.open).toBe(false);
      expect(summary()).toBe('正在查正文…');
      act(() => first.querySelector('summary')!.click());
      render({ ...start, toolSteps: [book, lookup] });
      expect(summary()).toBe('已查正文 · 正在查笔记…');
      expect(details()).toBe(first);
      expect(first.open).toBe(true);
      expect(first.textContent).toContain('渡船已经靠岸。');
      render({ ...start, toolSteps: [book, notes], content: '第一段' });
      expect(summary()).toBe('已查正文和笔记 · 2 次');
      expect(first.nextElementSibling?.textContent).toBe('第一段');
      expect(first.open).toBe(true);
      const text = first.textContent!;
      for (const part of [
        '《渡口》',
        '第二章',
        '子代理 · 混合检索',
        '主模型',
        '我的想法',
        '他想留在这里。',
        'AI 回复',
        '普通笔记',
        '书签',
        '《文集》',
        '第 15 页',
      ])
        expect(text).toContain(part);
      expect(text.indexOf('渡船已经靠岸。')).toBeLessThan(text.indexOf('他想留在这里。'));
      expect(text.indexOf('他想留在这里。')).toBeLessThan(text.indexOf('也许他想等一个人。'));
      const saved: AiChatMessage = {
        id: 'answer',
        role: 'assistant',
        content: '第一段。',
        interruption: 'stopped',
        toolSteps: [book, notes],
      };
      render(saved, false);
      expect(details()).toBe(first);
      expect(first.open).toBe(true);
      expect(container.querySelector('[data-chat-answer]')?.textContent).toBe('第一段。');
      expect(container.textContent).toContain('已停止 · 已保留部分回复');
      expect(modelContext([saved])).toEqual([{ role: 'assistant', content: '第一段。' }]);
      act(() => first.querySelector('summary')!.click());
      render({ ...saved, toolSteps: [...saved.toolSteps!] }, false);
      expect(first.open).toBe(false);
      act(() => root.render(null));
      render(saved, false);
      expect(container.querySelectorAll('details')).toHaveLength(1);
      expect(details()!.open).toBe(false);
      expect(summary()).toBe('已查正文和笔记 · 2 次');
    },
  );
}

it('does not simulate results while a long call runs, and stops its timer on interruption', () => {
  vi.useFakeTimers();
  const view = (steps: ToolReceipt[], live = true) =>
    act(() => root.render(<ToolSteps steps={steps} live={live} />));
  view([lookup]);
  expect(summary()).toBe('正在查笔记…');
  act(() => vi.advanceTimersByTime(6000));
  view([{ ...lookup }]);
  act(() => vi.advanceTimersByTime(4000));
  expect(summary()).toBe('仍在查笔记…');
  expect(details()!.textContent).not.toContain('未找到结果');
  view([notes, lookup]);
  expect(summary()).toBe('已查笔记 · 正在查笔记…');
  view([notes, lookup], false);
  expect(details()!.textContent).toContain('未确认完成');
  expect(details()!.textContent).not.toContain('进行中');
  expect(vi.getTimerCount()).toBe(0);
});

it('separates unavailable indexes, no results and failure without inventing agent work', () => {
  for (const [step, label] of [
    [{ status: 'success', returned: 0, indexStatus: 'ready', retrieval: 'keyword' }, '未找到结果'],
    [{ status: 'success', returned: 0, indexStatus: 'missing', retrieval: 'none' }, '未建索引'],
    [{ status: 'success', returned: 0, indexStatus: 'stale', retrieval: 'none' }, '正文已变更，索引已过期'],
    [{ status: 'success', returned: 0, indexStatus: 'empty' }, '没有可检索的正文'],
    [{ status: 'success', returned: 0, indexStatus: 'unavailable' }, '索引暂不可用'],
    [{ status: 'success', returned: 0, indexStatus: 'failed' }, '索引处理失败'],
    [{ status: 'failed' }, '失败'],
  ] as const) {
    act(() => root.render(<ToolSteps steps={[{ name: 'search_book', ...step }]} />));
    expect(summary()).toContain(label);
    expect(container.textContent).not.toContain('子代理');
    if (label !== '未找到结果') {
      expect(container.textContent).not.toContain('返回 0 条');
      expect(container.textContent).not.toContain('未找到结果');
    } else expect(container.textContent).toContain('关键词检索');
  }
  act(() => root.render(<ToolSteps steps={[{ ...book, executor: 'main', retrieval: 'semantic' }]} />));
  expect(container.textContent).toContain('主模型 · 语义检索');
  expect(container.textContent).not.toContain('子代理');
});

it('shows limited coverage while retaining sources and qualifies empty results', () => {
  act(() => root.render(<ToolSteps steps={[{ ...book, indexStatus: 'limited' }]} />));
  expect(summary()).toContain('仅检索了部分正文');
  expect(container.textContent).toContain('渡船已经靠岸。');
  act(() =>
    root.render(
      <ToolSteps
        steps={[
          {
            name: 'search_book',
            status: 'success',
            returned: 0,
            indexStatus: 'limited',
          },
        ]}
      />,
    ),
  );
  expect(summary()).toContain('可查范围内未找到结果');
  expect(container.textContent).toContain('正文索引覆盖不完整');
});

it('distinguishes ranked web candidates from an agent selection or no results', () => {
  const step: ToolReceipt = {
    name: 'search_web', executor: 'agent', status: 'success', selectionIssue: 'agent_format',
    returned: 1, details: [{ kind: 'web', url: 'https://example.org/ferry', title: '渡口公告' }],
  };
  act(() => root.render(<ToolSteps steps={[step]} />));
  expect(summary()).toContain('已保留候选网页');
  expect(container.textContent).toContain('子代理未能筛选');
  expect(container.textContent).not.toContain('未找到结果');
  expect(container.querySelector('a')?.href).toBe('https://example.org/ferry');
  act(() => root.render(<ToolSteps steps={[{ ...step, selectionIssue: undefined }]} />));
  expect(container.textContent).not.toContain('候选网页');
  expect(container.textContent).toContain('已完成');
});

it('does not present an omitted preview as a failed or empty search', () => {
  act(() => root.render(<ToolSteps steps={[{ name: 'search_web', status: 'success', returned: 1 }]} />));
  expect(container.textContent).toContain('返回 1 条');
  expect(container.textContent).toContain('没有可显示的摘要');
  expect(container.textContent).not.toContain('未找到结果');
  expect(container.querySelector('a')).toBeNull();
});

it('permits only safe web links and renders a text excerpt without interpreting its markup', () => {
  const links: ToolReceipt = {
    name: 'search_web',
    status: 'success',
    executor: 'main',
    details: [
      { kind: 'web', url: 'https://news.example/article?id=12#text', title: '公开标题' },
      ...[
        'data:text/html,test',
        'javascript:alert(1)',
        '//news.example',
        'https://user:pw@news.example',
        'https://news.example/?access%5ftoken=secret',
        'https://news.example/%GG',
        'https://news.example/\\bad',
      ].map((url) => ({ kind: 'web' as const, url, title: 'PRIVATE' })),
    ],
  };
  act(() =>
    root.render(
      <ToolSteps
        steps={[
          links,
          {
            ...book,
            details: [{ kind: 'passage', excerpt: '<img src="https://unused.invalid/">' }],
          },
        ]}
      />,
    ),
  );
  expect(container.querySelectorAll('a')).toHaveLength(1);
  const anchor = container.querySelector('a')!;
  expect(anchor.href).toBe('https://news.example/article?id=12#text');
  expect(anchor.textContent).toBe('公开标题 · news.example');
  expect(anchor.target).toBe('_blank');
  expect(anchor.rel).toBe('noopener noreferrer');
  expect(container.textContent).not.toContain('PRIVATE');
  expect(container.querySelector('img, iframe, script')).toBeNull();
});

it('keeps proposals read-only and omits the disclosure on other roles', () => {
  const proposal: ToolReceipt = { name: 'create_book_note', status: 'success', requiresConfirmation: true };
  act(() => root.render(<ToolSteps steps={[proposal]} />));
  expect(summary()).toBe('写笔记 · 等待确认');
  expect(container.textContent).toContain('待确认提议');
  expect(container.querySelector('button, form')).toBeNull();
  act(() =>
    root.render(
      <ChatBubble
        message={{
          id: 'q',
          role: 'user',
          content: '问题',
          toolSteps: [proposal],
        }}
        onJumpCitation={() => {}}
      />,
    ),
  );
  expect(details()).toBeNull();
});

it('marks a stopped stream before history returns and never treats the placeholder as a partial answer', async () => {
  const saved: AiSession = {
    id: 'one',
    title: '旧对话',
    updatedAtMs: 1,
    revision: 2,
    messages: [{ role: 'user', id: 'question', content: '问题' }],
  };
  let reply!: ReturnType<typeof useReplyView>;
  function Panel() {
    reply = useReplyView();
    const view = reply.render(
      saved,
      saved.messages,
      false,
      { id: 'streaming', role: 'assistant', content: '正在生成回复…', toolSteps: [lookup] },
      async () => saved,
    );
    return (
      <>
        {view.rows.map((row) => (
          <ChatBubble key={view.rowKey(row.id)} message={row} onJumpCitation={() => {}} />
        ))}
        <ToolSteps steps={view.errorSteps} />
      </>
    );
  }
  act(() => root.render(<Panel />));
  act(() => {
    reply.start(saved.id, saved.messages, []);
    reply.update({ revision: 2, final: { interruption: 'stopped', text: '', citations: [] } });
  });
  expect(container.textContent).toContain('已停止');
  expect(container.textContent).not.toContain('已保留部分回复');
  expect(container.textContent).not.toContain('正在生成回复');
  expect(container.textContent).not.toContain('进行中');
  expect(details()?.textContent).toContain('未确认完成');
  expect(container.querySelectorAll('details')).toHaveLength(1);
  await act(async () => reply.check(async () => saved));
  expect(container.querySelector('[data-chat-row="streaming"]')).toBeNull();
  expect(container.querySelectorAll('details')).toHaveLength(1);
});

it('separates authorization, failed calls, skipped work and zero results', () => {
  act(() => root.render(<ToolSteps steps={[
    { name: 'discover_tools', status: 'success', added: ['calculator'] },
    { name: 'search_web', status: 'failed', code: 'search_429', message: '服务暂时限流，请稍后再试。' },
    { name: 'search_book', status: 'failed', code: 'agent_401', message: '请检查凭据。' },
    { name: 'calculator', status: 'skipped', code: 'tool_budget', message: '已达调用上限。' },
    { name: 'search_notes', status: 'success', returned: 0 },
  ]} />));
  expect(summary()).toBe('工具过程 · 5 步 · 2 次失败 · 1 次未执行');
  for (const text of ['找到授权', '搜索服务 · 服务暂时限流', '检索子代理 · 请检查凭据', '未执行', '未找到结果'])
    expect(details()?.textContent).toContain(text);
});
