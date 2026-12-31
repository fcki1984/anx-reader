import { expect, it } from 'vitest';
import { renderToStaticMarkup } from 'react-dom/server';
import type { AiCitation, CloudNote } from '../api/types';
import { ChatBubble } from '../components/ChatBubble';
import { ToolSteps } from '../components/ConversationDetails';
import { quotedMark } from '../components/SaveReplyNote';
import { isIndependentNote } from '../reader/locators';
import { toFoliateAnnotations } from '../reader/useEpubAnnotations';

const quote: AiCitation = {
  index: 1,
  bookKey: 'same',
  locator: 'epubcfi(/6/4)',
  excerpt: '选段',
  bookTitle: '书名',
  chapter: '章节',
};
const mark = {
  bookKey: 'same',
  cfi: quote.locator,
  content: quote.excerpt,
  type: 'highlight',
  serverSeq: 7,
  noteKey: 'mark',
  color: 'FFEB3B',
} as CloudNote;

it('offers append only to one live, identical mark in this book', () => {
  expect(quotedMark('same', quote, [mark])).toBe(mark);
  expect(quotedMark('same', quote, [mark, { ...mark, isDeleted: true }])).toBe(mark);
  expect(quotedMark('other', quote, [mark])).toBeUndefined();
  expect(quotedMark('same', undefined, [mark])).toBeUndefined();
  expect(quotedMark('same', quote, [mark, { ...mark, type: 'underline' }])).toBeUndefined();
  for (const patch of [
    { bookKey: 'other' },
    { cfi: 'other' },
    { content: '改过' },
    { isDeleted: true },
    { type: 'bookmark' },
    { isThought: true },
    { hasConflict: true },
    { pendingId: 'waiting' },
    { serverSeq: 0 },
  ])
    expect(quotedMark('same', quote, [{ ...mark, ...patch }])).toBeUndefined();
});

it('does not render a standalone note ID as a location on the page', () => {
  const independent = { ...mark, cfi: 'ai-note:10855235' };
  expect(isIndependentNote(independent.cfi)).toBe(true);
  expect(isIndependentNote(mark.cfi)).toBe(false);
  expect(toFoliateAnnotations([independent, mark]).map((a) => a.value)).toEqual([mark.cfi]);
});

it('read-only summaries distinguish partial coverage, failed and unfinished receipts', () => {
  const html = renderToStaticMarkup(
    <ToolSteps
      steps={[
        {
          name: 'search_notes',
          status: 'success',
          returned: 0,
          total: 3,
          covered: 1,
          complete: false,
          thoughtsDenied: true,
        },
        { name: 'calculator', status: 'failed' },
        { name: 'create_book_note', status: 'pending' },
        { name: 'other', status: 'unknown' },
      ]}
    />,
  );
  for (const part of [
    '工具过程 · 4 步',
    '返回 0 条',
    '仅部分结果',
    '未获准读取想法',
    '计算器 · 失败',
    '写笔记 · 未确认完成',
    '其他工具',
  ])
    expect(html).toContain(part);
  expect(html).not.toContain('<button');
});

it('keeps usage and actions outside the bubble, versions visible, and the stream free of controls', () => {
  const view = document.createElement('main');
  const render = (id: string) =>
    renderToStaticMarkup(
      <ChatBubble
        message={{
          id,
          role: 'assistant',
          content: '正文',
          model: 'Astra',
          usage: { inputTokens: 40, outputTokens: 25, cacheReadTokens: 10 },
        }}
        actions={<button>操作</button>}
        versions={id === 'streaming' ? undefined : <span>2 / 3</span>}
        onJumpCitation={() => {}}
      />,
    );
  view.innerHTML = render('a');
  const bubble = view.querySelector('[data-chat-bubble]')!;
  expect(bubble.textContent).toBe('正文2 / 3');
  expect(bubble.querySelector('details')).toBeNull();
  const menu = view.querySelector<HTMLDetailsElement>('.anx-message-actions')!;
  expect(menu.open).toBe(false);
  expect(menu.querySelector('summary')?.getAttribute('aria-label')).toBe('回答操作');
  const details = menu.querySelector<HTMLDetailsElement>('[aria-label="模型用量"]')!;
  expect(details.open).toBe(false);
  expect(details.textContent).toContain('缓存命中 10 tokens（25.0%）');
  expect(details.textContent).toContain('未命中 30 tokens');
  expect(details.textContent).toContain('模型 · Astra');
  view.innerHTML = render('streaming');
  expect(view.textContent).toBe('正文');
  expect(view.querySelector('button, details')).toBeNull();
});

it('separates first-round cache reuse from later calls and missing provider metrics', () => {
  const usage = {
    requestCount: 3,
    inputTokens: 300,
    cacheReadTokens: 195,
    searchRequests: [
      { task: 'book' as const, model: 'reader', request: 1, inputTokens: 600, cacheReadTokens: 90 },
      { task: 'web' as const, model: 'review', request: 2 },
    ],
    requests: [
      { request: 1, inputTokens: 100, cacheReadTokens: 0 },
      { request: 2, inputTokens: 100, cacheReadTokens: 95 },
      { request: 3, inputTokens: 100 },
    ],
  };
  const container = document.createElement('div');
  container.innerHTML = renderToStaticMarkup(
    <ChatBubble
      message={{ id: 'a', role: 'assistant', content: '回答', usage }}
      actions={<button>操作</button>}
      onJumpCitation={() => {}}
    />,
  );
  const summary = container.querySelector('[aria-label="模型用量"]')!.textContent!;
  for (const label of [
    '首次请求',
    '输入合计 300',
    '0 tokens（0.0%）',
    '95 tokens（95.0%）',
    '第 3 次请求',
    '缓存命中 未提供',
    '未命中 100 tokens',
    '未命中 5 tokens',
    '主模型本轮共 3 次请求',
    '书内检索子代理 · reader',
    '未命中 510 tokens',
    '联网搜索子代理 · review',
    '输入 未提供 · 输出 未提供',
  ])
    expect(summary).toContain(label);
  expect(summary).not.toContain('65.0%');
  expect(summary).not.toContain('未命中 105 tokens');
  expect(summary).not.toContain('输入合计 900');
});

it('weights cache reuse by input tokens across just the main requests of this turn', () => {
  const bubble = (count: number) =>
    renderToStaticMarkup(
      <ChatBubble
        message={{
          id: 'm',
          role: 'assistant',
          content: '回答',
          usage: {
            requestCount: count,
            inputTokens: count === 1 ? 50 : 200,
            requests: [
              { request: 1, inputTokens: 50, cacheReadTokens: 0 },
              { request: 2, inputTokens: 150, cacheReadTokens: 120 },
            ].slice(0, count),
            searchRequests: [{ task: 'book', model: 'reader', request: 1, inputTokens: 120 }],
          },
        }}
        actions={<button>操作</button>}
        onJumpCitation={() => {}}
      />,
    );
  expect(bubble(1)).toContain('主模型本轮共 1 次请求');
  expect(bubble(1)).toContain('缓存命中 0 tokens（0.0%）');
  expect(bubble(2)).toContain('本轮缓存命中 120 tokens（60.0%） · 未命中 80 tokens');
});
