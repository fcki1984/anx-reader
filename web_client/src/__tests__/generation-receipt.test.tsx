import { renderToStaticMarkup } from 'react-dom/server';
import { expect, it } from 'vitest';
import { ChatBubble } from '../components/ChatBubble';
import { TurnStatus } from '../components/BackgroundReply';
import { ChatUsage } from '../components/ChatUsage';
import type { AiChatMessage, AiTurn, GenerationSettings } from '../api/types';

const generation: GenerationSettings = {
  protocol: 'responses', window: 256000, automatic: true, temperature: 0,
  reportedTemperature: 1, cacheKeySent: true,
};

const usage = {
  requestCount: 1, inputTokens: 110, outputTokens: 15, cacheReadTokens: 0,
  requests: [{ request: 1, inputTokens: 110, outputTokens: 15, cacheReadTokens: 0, generation }],
};
const row: AiChatMessage = { id: 'm', role: 'assistant', content: '可见的回复', model: 'reader', usage };

function render(element: React.ReactNode) {
  const box = document.createElement('main');
  box.innerHTML = renderToStaticMarkup(element);
  return box;
}

it('keeps request/echo and real zero cache separate inside a closed usage row', () => {
  const box = render(<ChatBubble message={row} actions={<button>继续</button>} onJumpCitation={() => {}} />);
  const details = box.querySelector<HTMLDetailsElement>('[aria-label="模型用量"]')!;
  expect(details.open).toBe(false);
  for (const label of ['请求温度 0', '上游回显 1', 'Responses', '窗口 256000', '输出上限 自动',
    '已发送会话缓存键', '缓存命中 0 tokens（0.0%）']) expect(details.textContent).toContain(label);
  expect(box.querySelector('[data-chat-content]')!.textContent).toBe('可见的回复');
});

it('does not imply an accepted parameter or cache hit on a retry with missing counts', () => {
  const requests = [
    { request: 1, generation: { ...generation, temperature: undefined, temperatureRejected: true,
      cacheKeySent: false, cacheKeyRejected: true } },
    { request: 2, generation: { ...generation, protocol: 'anthropic' as const, temperature: undefined,
      cacheKeySent: false, maxOutputTokens: 8192, automatic: false, reportedTemperature: 0 } },
  ];
  const box = render(<ChatUsage usage={{ requestCount: 2, requests }} />);
  for (const label of ['上游不支持温度，已省略后重试', '上游不支持缓存键，已省略后重试',
    '未发送温度', '上游回显 0', '输出上限 8192', '本轮缓存命中 未提供完整计数']) expect(box.textContent).toContain(label);
  expect(box.textContent).not.toContain('已发送会话缓存键');
  expect(box.textContent).not.toContain('%');
});

it('keeps a charged attempt with no assistant body inspectable and retryable', () => {
  const turn: AiTurn = { submissionId: 'original', requestId: 'r', seq: 1, status: 'failed',
    updatedAtMs: 1, unread: false, canStop: false, usage,
    error: { code: 'model_length', stage: 'model', message: '达到输出上限' } };
  const box = render(<TurnStatus turn={turn} showSteps retry={() => {}} />);
  expect(box.textContent).toContain('达到输出上限');
  expect(box.textContent).toContain('输出 15 tokens');
  expect(box.textContent).toContain('重新回答');
  expect(box.textContent).not.toContain('中断前的部分回复');
});

it('labels hard trims and the kind of model interruption without changing the saved text', () => {
  for (const [stop, label] of [['contextLimited', '上下文上限'], ['outputLimited', '输出上限']]) {
    const box = render(<ChatBubble message={{ ...row, interruption: 'interrupted',
      usage: { ...usage, trimmedMessages: 6, [stop]: true } }} onJumpCitation={() => {}} />);
    expect(box.textContent).toContain('跳过最早的 6 条历史消息');
    expect(box.textContent).toContain(label);
    expect(box.textContent).toContain('已保留部分回复');
    expect(box.querySelector('[data-chat-content]')!.textContent).toBe(row.content);
  }
});

it('attaches the background receipt once and lists individual summary calls after a later question', () => {
  const history: AiChatMessage[] = [{ id: 'q', role: 'user', content: '原问题' }, row,
    { id: 'q2', role: 'user', content: '新问题' }];
  const after = { decisions: [{
    stage: 'after' as const, action: 'prepared' as const, reason: 'trigger' as const, throughId: 'm',
    requests: 2, usage: { requestCount: 2, inputTokens: 390, outputTokens: 31, requests: [
      { request: 1, inputTokens: 200, outputTokens: 11 },
      { request: 2, inputTokens: 190, outputTokens: 20, cacheReadTokens: 0 },
    ] },
  }] };
  const box = render(<ChatBubble message={{ ...row, usage: { ...usage, compaction: {
    decisions: [{ stage: 'before', action: 'deferred', reason: 'warm' }, ...after.decisions],
    toolCompaction: { covered: 3, summarized: 3, retained: 1, requests: 3, notShorter: 1 },
  } } }} after={after} messages={history} jump={() => {}} onJumpCitation={() => {}} />);
  expect(box.textContent?.match(/回答结束后/g)).toHaveLength(1);
  for (const label of ['近期有缓存命中', '第 1 次 · 输入 200 · 输出 11 · 缓存命中 未提供',
    '第 2 次 · 输入 190 · 输出 20 · 缓存命中 0', '查看第 1 轮原问题',
    '1 次摘要未缩短输入，当时保留了原文']) expect(box.textContent).toContain(label);
  expect(box.textContent).not.toContain('工具摘要未全部完成');
});

it('does not show an extra control on a normal turn below the compression threshold', () => {
  const box = render(<ChatBubble message={{ ...row, usage: { ...usage, compaction: {
    decisions: [{ stage: 'before', action: 'skipped', reason: 'below' }],
  } } }} after={{ decisions: [{ stage: 'after', action: 'skipped', reason: 'below' }] }} onJumpCitation={() => {}} />);
  expect(box.textContent).toBe(row.content);
});

it('identifies an incomplete or missing automatic chapter without altering the answer', () => {
  for (const [info, text] of [
    [{ chapterCharacters: 28794, attachedCharacters: 11300 }, '正文前 11300 字，共 28794 字'],
    [{ chapterUnavailable: true }, '本轮未能自动附上章节正文'],
  ] as const) {
    const box = render(<ChatBubble message={{ ...row, usage: { ...usage, ...info } }} onJumpCitation={() => {}} />);
    expect(box.textContent).toContain(text);
    expect(box.querySelector('[data-chat-content]')!.textContent).toBe(row.content);
  }
});
