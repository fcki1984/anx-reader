import { act } from 'react';
import { createRoot } from 'react-dom/client';
import { afterEach, beforeEach, expect, it, vi } from 'vitest';
import type { AiChatMessage, AiSession, ToolReceipt } from '../api/types';
import { modelContext } from '../api/context';
import { useReplyView } from '../components/useReplyView';
import { ChatBubble } from '../components/ChatBubble';
import { ToolSteps } from '../components/ConversationDetails';
import { confirmRetry } from '../components/TurnActions';
import { TurnStatus } from '../components/BackgroundReply';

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
      expect(first.open).toBe(true);
      expect(summary()).toBe('正在查正文…');
      render({ ...start, toolSteps: [book, lookup] });
      const receipt = first.querySelector<HTMLDetailsElement>('.anx-step')!;
      expect(receipt.open).toBe(false);
      act(() => receipt.querySelector('summary')!.click());
      expect(summary()).toBe('已查正文 · 正在查笔记…');
      expect(details()).toBe(first);
      expect(first.open).toBe(true);
      expect(first.textContent).toContain('渡船已经靠岸。');
      render({ ...start, toolSteps: [book, notes], content: '第一段' });
      expect(summary()).toBe('已查正文和笔记 · 2 次');
      expect(receipt.open).toBe(true);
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
      expect(container.querySelectorAll('.anx-tool-group')).toHaveLength(1);
      expect(details()!.open).toBe(true);
      expect(details()!.querySelector<HTMLDetailsElement>('.anx-step')?.open).toBe(false);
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

it('preserves long public links and checks the entire URL before displaying them', () => {
  const url = 'https://news.example/read?sections=' + 'part-23,'.repeat(1050) + '#last';
  const step: ToolReceipt = { name: 'search_web', status: 'success', details: [
    { kind: 'web', url, title: '长链接' },
    { kind: 'web', url: url + '&access%5ftoken=private', title: '隐藏凭据' },
    { kind: 'web', url: url + '%GG', title: '无效编码' },
    { kind: 'web', url: 'file://' + url, title: '本地文件' },
  ] };
  act(() => root.render(<ToolSteps steps={[step]} />));
  expect([...container.querySelectorAll('a')].map(link => link.href)).toEqual([url]);
  expect(container.textContent).not.toMatch(/隐藏凭据|无效编码|本地文件/);
});

it('keeps proposals read-only and omits the disclosure on other roles', () => {
  const proposal: ToolReceipt = { name: 'create_book_note', status: 'success', requiresConfirmation: true };
  act(() => root.render(<ToolSteps steps={[proposal]} />));
  expect(summary()).toBe('写笔记 · 已生成提议');
  expect(container.textContent).toContain('生成 1 条提议');
  expect(container.textContent).not.toContain('等待确认');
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

it('distinguishes unchanged entries from proposals still requiring confirmation', () => {
  const tool: ToolReceipt = { name: 'apply_book_tags', status: 'success', unchangedCount: 3 };
  act(() => root.render(<ToolSteps steps={[{ ...tool, unchanged: true, count: 0 }]} />));
  expect(summary()).toBe('调整标签 · 无需修改');
  expect(details()?.textContent).toContain('3 项已是目标状态');
  expect(details()?.textContent).not.toContain('待确认');
  act(() => root.render(<ToolSteps steps={[{ ...tool, requiresConfirmation: true, count: 2 }]} />));
  expect(summary()).toBe('调整标签 · 已生成提议');
  expect(details()?.textContent).toContain('2 条提议');
  expect(details()?.textContent).toContain('3 项已是目标状态');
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
  expect(container.querySelector('[aria-label="工具过程"]')?.textContent).toContain('未确认完成');
  expect(container.querySelectorAll('details')).toHaveLength(0);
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
  for (const text of ['旧版工具查询 · 已完成', '计算器', '搜索服务 · 服务暂时限流', '检索子代理 · 请检查凭据', '未执行', '未找到结果'])
    expect(details()?.textContent).toContain(text);
});

const progress = (text: string): ToolReceipt => ({ name: 'assistant_progress', status: 'success', text });

it('labels only unresolved failures for a targeted retry while retaining every attempt in order', () => {
  const render = (retryToolNames?: string[]) => act(() => root.render(
    <TurnStatus
      turn={{
        submissionId: 's', requestId: 'r', status: 'interrupted', seq: 9, updatedAtMs: 1,
        unread: false, canStop: false, canRetryReadOnly: true, retryToolNames,
        text: '部分正文', toolSteps: [
          { name: 'search_web', status: 'failed' },
          progress('改用其他查询。'),
          { name: 'search_web', status: 'success', returned: 1 },
          { name: 'search_book', status: 'failed' },
        ],
      }}
      showSteps retry={() => {}}
    />,
  ));
  render(['search_book']);
  expect(container.querySelector('button')?.textContent).toBe('重查失败项');
  const text = container.textContent!;
  expect(text.indexOf('联网搜索 · 失败')).toBeLessThan(text.indexOf('改用其他查询。'));
  expect(text.indexOf('改用其他查询。')).toBeLessThan(text.indexOf('联网搜索 · 已完成'));
  expect(text.indexOf('书内搜索 · 失败')).toBeLessThan(text.indexOf('部分正文'));
  expect(text.indexOf('部分正文')).toBeLessThan(text.indexOf('回答中断'));
  render(['search_book', 'search_web']);
  expect(container.querySelector('button')?.textContent).toBe('重查失败项');
  render(['search_web']);
  expect(container.querySelector('button')?.textContent).toBe('重新搜索');
});

it('keeps public updates between independently expandable groups, preserving repeats and final answer boundaries', () => {
  const render = (steps: ToolReceipt[], content = '', saved = false) => act(() => root.render(
    <ChatBubble
      message={{ id: saved ? 'answer' : 'streaming', role: 'assistant', content, toolSteps: steps }}
      onJumpCitation={() => {}}
    />,
  ));
  const groups = () => [...container.querySelectorAll<HTMLDetailsElement>('details[aria-label="工具过程"]')];
  const intro = progress('先对照两个版本。');
  const update = progress('再查我的笔记。');
  render([intro, book, book]);
  const first = groups()[0];
  expect(summary()).toBe('已查正文 · 2 次');
  expect(first.open).toBe(true);
  render([intro, book, book, update, lookup]);
  const second = groups()[1];
  expect(second.querySelector('summary')!.textContent).toBe('正在查笔记…');
  expect(groups()[0]).toBe(first);
  expect(first.open).toBe(true);
  expect(second.open).toBe(true);
  const steps = [intro, book, book, update, notes, update, progress('证据已齐。')];
  render(steps, '回答正文。', true);
  const bubble = container.querySelector('[data-chat-bubble]')!;
  expect([...bubble.children].map(c => c.tagName)).toEqual(['P', 'DETAILS', 'P', 'DETAILS', 'P', 'P', 'DIV']);
  expect(groups()).toEqual([first, second]);
  expect([...bubble.querySelectorAll('[data-assistant-progress]')].map(e => e.textContent))
    .toEqual([intro.text, update.text, update.text, '证据已齐。']);
  expect([...bubble.querySelectorAll('.anx-tool-group > summary')].map(e => e.textContent)).toEqual(['已查正文 · 2 次', '已查笔记 · 1 次']);
  expect(second.open).toBe(false);
  expect(second.querySelector('details')).toBeNull();
  act(() => second.querySelector('summary')!.click());
  expect(second.textContent).toContain('他想留在这里。');
  act(() => first.querySelector('summary')!.click());
  expect(first.open).toBe(false);
  expect(second.open).toBe(true);
  expect(bubble.querySelector('[data-chat-answer]')?.textContent).toBe('回答正文。');
  expect(modelContext([{ id: 'a', role: 'assistant', content: '回答正文。', toolSteps: steps }]))
    .toEqual([{ role: 'assistant', content: '回答正文。' }]);
});

it('does not count public text as tool access, or display text attached to an unrelated or invalid receipt', () => {
  const text = '<img src="https://unused.invalid">\n' + '很长'.repeat(3000);
  const steps: ToolReceipt[] = [
    progress(text),
    progress('  '),
    { ...progress('无效说明'), status: 'failed' },
  ];
  act(() => root.render(<ToolSteps steps={steps} />));
  expect(container.textContent).toBe(text);
  expect(container.querySelector('details, img, a, script')).toBeNull();
  const question = { role: 'user' as const, id: 'q', content: '继续' };
  const ask = vi.spyOn(window, 'confirm').mockReturnValue(false);
  try {
    expect(confirmRetry(question, steps)).toBe(true);
    expect(ask).not.toHaveBeenCalled();
    expect(confirmRetry(question, [...steps, book])).toBe(false);
    expect(ask).toHaveBeenCalledOnce();
  } finally { ask.mockRestore(); }
  const calls = Array.from({ length: 230 }, (_, i): ToolReceipt => ({
    name: 'calculator', status: 'success', expression: String(i), result: i, text: '不显示的字段',
  }));
  act(() => root.render(<ToolSteps steps={[...steps, ...calls]} />));
  expect(summary()).toBe('工具过程 · 230 步');
  expect(details()?.querySelectorAll('li')).toHaveLength(230);
  expect(details()?.textContent).toContain('229 = 229');
  expect(details()?.textContent).not.toContain('不显示的字段');
});

it('distinguishes message searches from title lookups and reports incomplete history', () => {
  act(() => root.render(<ToolSteps live steps={[{ name: 'search_chat_messages', status: 'pending' }]} />));
  expect(summary()).toBe('正在查对话正文…');
  act(() => root.render(<ToolSteps steps={[
    { name: 'search_chat_messages', status: 'success', returned: 0, unreadableSessions: 2 },
  ]} />));
  expect(summary()).toContain('部分对话无法读取');
  expect(container.textContent).toContain('跳过 2 个无法读取的会话');
  expect(container.textContent).not.toContain('未找到结果');
  act(() => root.render(<ToolSteps steps={[book, notes, { name: 'search_chat_messages', status: 'success', returned: 1 }]} />));
  expect(summary()).toContain('正文、笔记和对话正文');
  expect(summary()).not.toContain('网页');
  act(() => root.render(<ToolSteps steps={[{ name: 'search_chat_metadata', status: 'success', returned: 2 }]} />));
  expect(summary()).toContain('对话标题和标签');
  expect(summary()).not.toContain('对话正文');
});

it('separates the returned text from uncertain PDF chapter boundaries and missing pages', () => {
  const step = { name: 'read_chapter', status: 'success', firstPage: 3, lastPage: 7, totalPages: 12,
    sharedPage: true, textComplete: true, unreadablePages: [4, 6], complete: false } satisfies ToolReceipt;
  act(() => root.render(<ToolSteps steps={[step]} />));
  expect(summary()).toContain('仅部分内容');
  expect(container.textContent).toContain('PDF 第 3–7 页（共 12 页）');
  expect(container.textContent).toContain('第 4、6 页未能读取文字');
  expect(container.textContent).toContain('同页有多个章节起点');
  expect(container.textContent).toContain('范围内全部可提取文字');
  act(() => root.render(<ToolSteps steps={[{ name: 'read_chapter', status: 'success', firstPage: 2,
    lastPage: 2, totalPages: 8, pageFallback: true, textComplete: false, truncated: true }]} />));
  expect(summary()).toContain('仅当前页');
  expect(container.textContent).toContain('PDF 第 2 页（共 8 页）');
  expect(container.textContent).toContain('可提取文字未全部返回');
  expect(container.textContent).toContain('已截短');
  act(() => root.render(<ToolSteps steps={[{ name: 'read_chapter', status: 'success',
    firstSpine: 4, lastSpine: 6, textComplete: true }]} />));
  expect(container.textContent).toContain('正文文件第 4–6 个');
  expect(container.textContent).not.toContain('PDF');
});

it('distinguishes the built-in method from a custom namesake on saved receipts', () => {
  act(() => root.render(<ToolSteps steps={[
    { name: 'load_reading_skill', status: 'success', skill: 'terms' },
    { name: 'load_reading_skill', status: 'success', skill: 'custom', skillName: '术语辨析' },
  ]} />));
  expect(details()?.textContent).toContain('术语辨析（自定义）');
});
