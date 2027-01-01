import { act } from 'react';
import { createRoot } from 'react-dom/client';
import { afterEach, beforeEach, expect, it, vi } from 'vitest';
import { CompressionFacts, manualCompressionNotice } from '../components/CompressionFacts';
import type { CompressionReceipt } from '../api/compaction';
import type { AiChatMessage } from '../api/types';

let host: HTMLElement;
let root: ReturnType<typeof createRoot>;
const jump = vi.fn();
const messages: AiChatMessage[] = [
  { role: 'user', id: 'q1', content: 'first question' },
  { role: 'assistant', id: 'hidden', content: 'hidden receipt', internal: true },
  { role: 'assistant', id: 'a1', content: 'first answer' },
  { role: 'user', id: 'q2', content: 'second question' },
  { role: 'assistant', id: 'a2', content: 'second answer' },
];
beforeEach(() => {
  vi.stubGlobal('IS_REACT_ACT_ENVIRONMENT', true);
  host = document.createElement('main');
  document.body.append(host);
  root = createRoot(host);
  jump.mockReset();
});
afterEach(() => {
  act(() => root.unmount());
  host.remove();
  vi.unstubAllGlobals();
});
function show(report?: CompressionReceipt, expanded = true) {
  act(() =>
    root.render(<CompressionFacts report={report} messages={messages} jump={jump} expanded={expanded} />),
  );
  return host.textContent!;
}

it('distinguishes estimated size, measured cache and stage-specific costs, including true zeroes', () => {
  const text = show({
    decisions: [
      {
        stage: 'before',
        action: 'applied',
        reason: 'idle',
        idleMinutes: 33,
        windowTokens: 4096,
        reservedTokens: 370,
        triggerTokens: 1844,
        targetTokens: 1536,
        inputTokens: 1997,
        beforeTokens: 2400,
        afterTokens: 1300,
        throughId: 'a1',
        requests: 2,
        usage: { inputTokens: 700, outputTokens: 80, cacheReadTokens: 0 },
      },
      { stage: 'after', action: 'deferred', reason: 'warm', inputTokens: 2100, cacheReadTokens: 514 },
    ],
  });
  expect(text).toContain('闲置 33 分钟');
  expect(text).toContain('压缩前 2400 · 压缩后 1300 / 4096 tokens');
  expect(text).toContain('含输出预留 370 tokens');
  expect(text).toContain('参考请求输入 1997 tokens · 缓存命中 未提供');
  expect(text).toContain('摘要用量（tokens） · 输入 700 · 输出 80 · 缓存命中 0');
  expect(text).toContain('参考请求输入 2100 tokens · 缓存命中 514 tokens');
  expect(text).not.toContain('未命中');
  host.querySelector('button')!.click();
  expect(jump).toHaveBeenLastCalledWith('q1');
  expect(
    manualCompressionNotice({
      stage: 'manual',
      action: 'prepared',
      reason: 'manual',
      beforeTokens: 8900,
      afterTokens: 3200,
      usage: { inputTokens: 450, outputTokens: 30 },
    }),
  ).toContain('整窗估算由 8900 变为 3200 tokens。摘要用量（tokens） · 输入 450 · 输出 30 · 缓存命中 未提供');
});

it('keeps handoffs on their branch and never treats a tool preview as a complete summary', () => {
  const report: CompressionReceipt = {
    toolCompaction: {
      covered: 10,
      retained: 0,
      summarized: 8,
      requests: 3,
      failed: true,
      prefixRequests: 2,
      usage: { inputTokens: 1500, outputTokens: 123 },
    },
    handoff: { throughId: 'a2', used: true, remaining: 0, partial: true },
  };
  const text = show(report);
  expect(text).toContain('摘要覆盖 8 步');
  expect(text).toContain('2 步只保留了公开结果预览');
  expect(text).toContain('沿用主请求前缀 2 次');
  expect(text).toContain('缓存命中 未提供');
  expect(text).toContain('本轮已使用，已到期');
  expect(text).toContain('只覆盖了部分工具结果');
  host.querySelector('button')!.click();
  expect(jump).toHaveBeenLastCalledWith('q2');
  for (const throughId of ['sibling', 'q1', 'hidden']) {
    expect(show({ ...report, handoff: { throughId, used: true, remaining: 2 } })).not.toContain('短期交接');
    expect(host.querySelector('button')).toBeNull();
  }
  expect(show({ toolCompaction: { covered: 6, retained: 2 } })).toContain('在本地归纳了 6 个');
  expect(
    show({ toolCompaction: { covered: 0, retained: 1, summarized: 0, requests: 1, failed: true } }),
  ).toContain('未归纳的步骤仍使用原文');
  const missing = show({ toolCompaction: { ...report.toolCompaction!, evidenceOutsideWindow: true } });
  expect(missing).toContain('模型没有收到全部工具依据');
  expect(missing).not.toContain('只保留了公开结果预览');
  expect(show({ toolCompaction: { covered: 0, retained: 1, evidenceOutsideWindow: true } }, false)).toContain(
    '在本轮工具过程中核对完整结果',
  );
});

it('hides the normal no-op on old bubbles but keeps the explanation in session details', () => {
  expect(show()).toBe('');
  const below: CompressionReceipt = { decisions: [{ stage: 'before', action: 'skipped', reason: 'below' }] };
  expect(show(below, false)).toBe('');
  expect(show(below)).toContain('低于触发线');
  expect(
    show({ decisions: [{ stage: 'before', action: 'failed', reason: 'model_length' }] }, false),
  ).toContain('模型达到输出上限');
  expect(host.querySelector('details')?.open).toBe(false);
  expect(show({ toolCompaction: { covered: -1, retained: 3 } })).toBe('');
});
