import { act } from 'react';
import { createRoot } from 'react-dom/client';
import { afterEach, beforeEach, expect, it, vi } from 'vitest';
import type { AiChatMessage, ToolReceipt } from '../api/types';
import { ChatBubble } from '../components/ChatBubble';
import { defaultFormat, type ChatFormat } from '../components/chatFormat';
import { replyBlocks } from '../components/replyBlocks';
import { renderedChatText, useChatScroll } from '../components/useChatScroll';

let box: HTMLElement;
let root: ReturnType<typeof createRoot>;
const jump = vi.fn();
const show = (message: Partial<AiChatMessage>, format?: Partial<ChatFormat>) =>
  act(() => root.render(<ChatBubble
    message={{ id: 'm', content: '正文', role: 'assistant', ...message }}
    display={{ ...defaultFormat, ...format }} onJumpCitation={jump} />));
const toggle = (label: string) => act(() => box.querySelector<HTMLButtonElement>('[aria-label="' + label + '"]')!.click());
const usage = () => [...document.querySelectorAll('.anx-reply-usage > div')].map(row => row.textContent);
beforeEach(() => {
  vi.stubGlobal('IS_REACT_ACT_ENVIRONMENT', true);
  box = document.createElement('main');
  document.body.append(box);
  root = createRoot(box);
  jump.mockClear();
});
afterEach(() => {
  act(() => root.unmount());
  box.remove();
  vi.unstubAllGlobals();
});

it('shows only the five aggregate counters with explicit zero, reported totals and reply timing', () => {
  show({ usage: {
    inputTokens: 1800, outputTokens: 75, cacheReadTokens: 0, totalTokens: 1876, reasoningTokens: 31,
    elapsedMs: 20010, firstTokenMs: 0, firstCacheReadTokens: 243, lastInputTokens: 501,
    requestCount: 2, requests: [{ request: 1, inputTokens: 1299 }, { request: 2, inputTokens: 501 }],
    searchRequests: [{ request: 1, task: 'web', model: 'private', inputTokens: 20000 }],
  } });
  expect(box.querySelector('.anx-reply-timing')?.textContent).toBe('首字 0 秒用时 20.01 秒');
  toggle('整条回答用量');
  expect(usage()).toEqual(['input_tokens:1,800', 'output_tokens:75', 'total_tokens:1,876',
    'cached_tokens:0', 'reasoning_tokens:31']);
  expect(document.body.textContent).not.toMatch(/private|首次|命中|请求|243|501/);
  act(() => document.dispatchEvent(new KeyboardEvent('keydown', { key: 'Escape' })));
  expect(usage()).toEqual([]);
});

it('never fills unknown historical or partial counts from individual requests, estimates or zeros', () => {
  show({ usage: { inputTokens: 7, outputTokens: 3, firstInputTokens: 2, lastOutputTokens: 2,
    requests: [{ request: 1, totalTokens: 9, cacheReadTokens: 2, reasoningTokens: 1 }] } });
  toggle('整条回答用量');
  expect(usage()).toEqual(['input_tokens:7', 'output_tokens:3', 'total_tokens:—', 'cached_tokens:—', 'reasoning_tokens:—']);
  expect(box.querySelector('.anx-reply-timing')).toBeNull();
  show({ usage: { inputTokens: 7, outputTokens: 3, cacheReadTokens: 8, reasoningTokens: 4, totalTokens: -1 } });
  expect(usage().slice(2)).toEqual(['total_tokens:—', 'cached_tokens:—', 'reasoning_tokens:—']);
  show({});
  expect(usage().map(line => line?.split(':').at(-1))).toEqual(Array(5).fill('—'));
  toggle('整条回答用量');
  expect(usage()).toEqual([]);
  show({ id: 'streaming' });
  expect(box.querySelector('.anx-reply-actions')).toBeNull();
});

it('keeps question, answer and named or quoted material Markdown choices separate', () => {
  const quote = { index: 1, bookKey: 'book', bookTitle: '笔记', chapter: '例子', locator: 'page:2', excerpt: '**引文**' };
  const formatted = { content: '这是**整理**的结果。\n~~~md filename="文章 草稿.md"\n**正文**\n~~~', citations: [quote] };
  show({ ...formatted, role: 'user' }, { markdownUser: false });
  expect(box.querySelector('.anx-chat-raw')?.textContent).toContain('**整理**');
  expect(box.querySelector('.anx-file-preview strong')?.textContent).toBe('正文');
  show(formatted, { markdownUser: false, markdownPreview: false });
  expect(box.querySelector('strong')?.textContent).toBe('整理');
  expect(box.querySelector('.anx-file-preview')?.textContent).toBe('**正文**');
  toggle('引用预览 [1] 笔记 · 例子');
  expect(box.querySelector('.anx-reply-citation')?.textContent).toBe('**引文**');
  expect(jump).not.toHaveBeenCalled();
  show(formatted, { markdownAnswer: false });
  expect(box.querySelector('.anx-chat-raw')?.textContent).toContain('**整理**');
  expect(box.querySelector('.anx-file-preview strong')?.textContent).toBe('正文');
  expect(box.querySelector('.anx-reply-citation strong')?.textContent).toBe('引文');
  toggle('定位原文 [1] 笔记 · 例子');
  expect(jump).toHaveBeenCalledWith(quote);
});

it('does not turn a plain Markdown sample, a path, language metadata or incomplete content into a file', () => {
  for (const info of ['markdown', 'md', 'bash README.md', '../story.md', 'https://host/story.md', 'js title="story.md"']) {
    const text = '~~~' + info + '\n# 例子\n~~~';
    expect(replyBlocks(text)).toEqual([{ kind: 'markdown', text }]);
  }
  for (const text of ['~~~story.md\n**草稿**', '~~~~text\n~~~story.md\n草稿\n~~~\n~~~~'])
    expect(replyBlocks(text)).toEqual([{ kind: 'markdown', text }]);
  expect(replyBlocks('~~~story.md\n内容\n~~~')).toEqual([{ kind: 'file', name: 'story.md', text: '内容' }]);
});

it('separates adjacent calls at public progress notes and keeps failures and the final text visible', () => {
  const steps: ToolReceipt[] = [
    { name: 'search_book', status: 'success', returned: 1 },
    { name: 'search_notes', status: 'success', returned: 0 },
    { name: 'assistant_progress', status: 'success', text: '接着计算。' },
    { name: 'calculator', status: 'failed', message: '表达式无效' },
  ];
  show({ toolSteps: steps });
  const groups = () => [...box.querySelectorAll<HTMLDetailsElement>('.anx-tool-group')];
  expect(groups()).toHaveLength(2);
  expect(groups()[0].querySelectorAll('li')).toHaveLength(2);
  expect(groups()[0].nextElementSibling?.textContent).toBe('接着计算。');
  expect(groups()[1].querySelector('summary')?.textContent).toContain('失败');
  show({ toolSteps: steps }, { foldSteps: true, expandDetails: true });
  expect(groups()).toHaveLength(1);
  const group = groups()[0];
  expect(group.open).toBe(false);
  expect(group.querySelector('summary')?.textContent).toContain('1 次失败');
  expect(group.querySelector('[data-assistant-progress]')?.textContent).toBe('接着计算。');
  expect(group.querySelectorAll('.anx-step[open]')).toHaveLength(3);
  expect(box.querySelector('[data-chat-answer]')?.textContent).toBe('正文');
});

it('retains the selected code state during streaming, honors preference changes, and copies original whitespace', async () => {
  const sample = '  hello  \n\tworld\n';
  const content = '~~~text\n' + sample + '\n~~~';
  const clipboard = { writeText: vi.fn().mockResolvedValue(undefined) };
  vi.stubGlobal('navigator', { clipboard });
  show({ id: 'streaming', content }, { foldCode: true });
  expect(box.querySelector('pre')?.hidden).toBe(true);
  toggle('展开代码块');
  show({ id: 'streaming', content: content + '\n新内容' }, { foldCode: true, wrapCode: false });
  expect(box.querySelector('pre')?.textContent).toBe(sample);
  expect(box.querySelector('pre')?.dataset.wrap).toBe('false');
  show({ content }, { foldCode: false });
  expect(box.querySelector('pre')?.dataset.wrap).toBe('true');
  show({ content }, { foldCode: true });
  expect(box.querySelector('pre')?.hidden).toBe(true);
  await act(async () => box.querySelector<HTMLButtonElement>('[aria-label="复制代码"]')!.click());
  expect(clipboard.writeText).toHaveBeenCalledWith(sample);
  clipboard.writeText.mockRejectedValueOnce(Error('unavailable'));
  await act(async () => box.querySelector<HTMLButtonElement>('[aria-label="复制回答"]')!.click());
  const fallback = box.querySelector<HTMLTextAreaElement>('[aria-label="可复制的回答"]')!;
  expect(fallback.value.slice(fallback.selectionStart, fallback.selectionEnd)).toBe(content);
});

it('locates code inside a collapsed file, then restores both folds on return', () => {
  let scroll!: ReturnType<typeof useChatScroll>;
  const message: AiChatMessage = {
    id: 'm', role: 'assistant',
    content: '~~~~手册.md\n引言\n~~~text\n术语例子\n~~~\n~~~~',
  };
  function View() {
    scroll = useChatScroll('', undefined, false);
    return <div ref={scroll.viewport}><div ref={scroll.content}>
      <ChatBubble message={message} display={{ ...defaultFormat, foldCode: true }} onJumpCitation={jump} />
    </div></div>;
  }
  act(() => root.render(<View />));
  act(() => box.querySelector<HTMLButtonElement>('[title="手册.md"]')!.click());
  const file = box.querySelector<HTMLElement>('.anx-file-preview')!;
  const code = box.querySelector('pre')!;
  expect(file.hidden && code.hidden).toBe(true);
  const indexed = renderedChatText(box).get('m');
  expect(indexed).toContain('术语例子');
  expect(indexed).not.toMatch(/text|展开|复制/);
  act(() => { scroll.jump('m', '术语例子'); });
  expect(file.hidden || code.hidden).toBe(false);
  expect(file.dataset.expanded).toBe('true');
  act(() => { scroll.back(); });
  expect(file.hidden && code.hidden).toBe(true);
});

it('highlights a whole long sample off-thread without losing a search, a copy or a newer streaming version', async () => {
  // Drive the real worker handler manually to exercise a hit while the lexer
  // is busy, plus cancellation when the next streaming revision arrives.
  const dispatched: { text: string; language: string }[] = [];
  let worker!: { onmessage: (event: MessageEvent) => void; onerror: () => void };
  const thread = {
    location: window.location,
    onmessage: (_event: MessageEvent) => {},
    postMessage: (data: unknown) => worker.onmessage(new MessageEvent('message', { data })),
  };
  vi.stubGlobal('self', thread);
  await import('../components/codeColors.worker');
  vi.stubGlobal('Worker', class {
    onmessage = (_event: MessageEvent) => {};
    onerror = () => {};
    constructor() { worker = this; }
    postMessage(sample: typeof dispatched[number]) { dispatched.push(sample); }
    terminate() {}
  });
  const finish = () => act(() => thread.onmessage(new MessageEvent('message', { data: dispatched.shift() })));
  const clipboard = { writeText: vi.fn().mockResolvedValue(undefined) };
  vi.stubGlobal('navigator', { clipboard });
  const sample = '/*\n' + ' 跨行 const 不应染成关键字。\n'.repeat(4300) + '*/\nconst marker = "末尾标记"';
  expect(sample.length).toBeGreaterThan(64000);
  const code = (text: string, language = 'js') => show({ content: '~~~' + language + '\n' + text + '\n~~~' });
  code(sample);
  await Promise.resolve();
  const pre = box.querySelector('pre')!;
  expect(pre.textContent).toBe(sample);
  const hit = document.createRange();
  const raw = pre.querySelector('code span')!.firstChild!;
  hit.setStart(raw, sample.lastIndexOf('const'));
  hit.setEnd(raw, sample.length);
  const highlights = new Map<string, Set<AbstractRange>>([['anx-turn-hit', new Set([hit])]]);
  vi.stubGlobal('CSS', { highlights });
  vi.stubGlobal('Highlight', class extends Set<AbstractRange> { priority = 0; });
  const marked = (name: string) => [...highlights.get('anx-code-' + name) ?? []]
    .map(r => r.startContainer.nodeValue!.slice(r.startOffset, r.endOffset));
  finish();
  expect(marked('comment')).toEqual([sample.split('*/')[0] + '*/']);
  expect(marked('keyword')).toEqual(['const']);
  expect(marked('string')).toEqual(['"末尾标记"']);
  expect(hit.toString()).toBe('const marker = "末尾标记"');
  expect(renderedChatText(box).get('m')).toBe(sample);
  await act(async () => box.querySelector<HTMLButtonElement>('[aria-label="复制代码"]')!.click());
  expect(clipboard.writeText).toHaveBeenCalledWith(sample);
  highlights.delete('anx-turn-hit');
  expect(marked('keyword')).toEqual(['const']);
  show({ content: '~~~js\nconst other = 1\n~~~\n~~~js\nlet next = 2\n~~~' });
  await Promise.resolve();
  finish();
  finish();
  expect(marked('keyword')).toEqual(['const', 'let']);
  toggle('折叠代码块');
  expect(marked('keyword')).toEqual(['let']);
  toggle('展开代码块');
  code('const first = 1');
  expect(highlights.size).toBe(0);
  vi.stubGlobal('Highlight', undefined);
  await Promise.resolve();
  code('const second = 2');
  code('const current = 3');
  finish();
  expect(dispatched.map(s => s.text)).toEqual(['const current = 3']);
  expect(pre.textContent).toBe('const current = 3');
  finish();
  expect(pre.querySelector('.hljs-number')?.textContent).toBe('3');
  code(sample, 'unknown-language');
  await Promise.resolve();
  finish();
  expect(pre.textContent).toBe(sample);
  expect(pre.querySelector('.hljs-keyword')).toBeNull();
  code('const intact = 4');
  await Promise.resolve();
  act(() => worker.onerror());
  expect(pre.textContent).toBe('const intact = 4');
});
