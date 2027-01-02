import { renderToStaticMarkup } from 'react-dom/server';
import { expect, it } from 'vitest';
import { manualCompressionNotice } from '../components/manualCompressionNotice';
import { ChatBubble } from '../components/ChatBubble';
import { TurnStatus } from '../components/BackgroundReply';
import type { CompressionReceipt } from '../api/compaction';

it('keeps the result of an explicit manual compression action', () => {
  expect(manualCompressionNotice({
    stage: 'manual', action: 'prepared', reason: 'manual', beforeTokens: 8900, afterTokens: 3200,
    usage: { inputTokens: 450, outputTokens: 30, cacheReadTokens: 0 },
  })).toContain('整窗估算由 8900 变为 3200 tokens。摘要用量（tokens） · 输入 450 · 输出 30 · 缓存命中 0');
});

it('does not surface old context diagnostics in replies or failed background attempts', () => {
  const report: CompressionReceipt = {
    decisions: [
      { stage: 'before', action: 'deferred', reason: 'warm' },
      { stage: 'after', action: 'failed', reason: 'model_length', beforeTokens: 73194 },
    ],
    toolCompaction: { covered: 10, retained: 0, summarized: 8, requests: 3, failed: true, prefixRequests: 2 },
    handoff: { throughId: 'a2', used: true, remaining: 0, partial: true },
  };
  const usage = { compaction: report };
  for (const element of [
    <ChatBubble message={{ role: 'assistant', id: 'm', content: '原回答', usage }} onJumpCitation={() => {}} />,
    <TurnStatus turn={{ submissionId: 's', requestId: 'r', seq: 1, updatedAtMs: 1, status: 'failed',
      unread: false, canStop: false, usage, compaction: report }} showSteps retry={() => {}} />,
  ]) {
    const html = renderToStaticMarkup(element);
    expect(html).not.toMatch(/本轮上下文|73194|工具摘要|压缩未完成|近期有缓存命中|短期交接|沿用主请求前缀/);
    expect(html).toContain('整条回答用量');
  }
});
