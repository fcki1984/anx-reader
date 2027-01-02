import { renderToStaticMarkup } from 'react-dom/server';
import { expect, it } from 'vitest';
import { ChatBubble } from '../components/ChatBubble';
import { TurnStatus } from '../components/BackgroundReply';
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

it('renders the model name but no request diagnostics, even for an old reply', () => {
  const box = render(<ChatBubble message={row} actions={<button>继续</button>} onJumpCitation={() => {}} />);
  expect(box.querySelector('.anx-reply-name')?.textContent).toBe('reader');
  expect(box.textContent).not.toMatch(/窗口|温度|请求|缓存键|缓存命中|回显|Responses/);
  expect(box.querySelector('[data-chat-content]')!.textContent).toBe('可见的回复');
});

it('keeps a charged attempt with no assistant body inspectable and retryable', () => {
  const turn: AiTurn = { submissionId: 'original', requestId: 'r', seq: 1, status: 'failed',
    updatedAtMs: 1, unread: false, canStop: false, usage,
    error: { code: 'model_length', stage: 'model', message: '达到输出上限' } };
  const box = render(<TurnStatus turn={turn} showSteps retry={() => {}} />);
  expect(box.textContent).toContain('达到输出上限');
  expect(box.querySelector('[aria-label="整条回答用量"]')).toBeTruthy();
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
