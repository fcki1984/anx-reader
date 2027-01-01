import { act } from 'react';
import { createRoot } from 'react-dom/client';
import { QueryClient, QueryClientProvider } from '@tanstack/react-query';
import { afterEach, expect, it, vi } from 'vitest';
import type { AiChatMessage, AiTurn } from '../api/types';
import { useTurnAssistance } from '../components/TurnAssistance';

afterEach(() => vi.unstubAllGlobals());

it('restores only the exact reply on each branch and appends to a draft only on click', () => {
  vi.stubGlobal('IS_REACT_ACT_ENVIRONMENT', true);
  const fetch = vi.fn();
  vi.stubGlobal('fetch', fetch);
  const host = document.createElement('main');
  const root = createRoot(host);
  const client = new QueryClient();
  let draft = '已经写好的下一问';
  const base: AiTurn = {
    submissionId: 'original', requestId: 'id', seq: 7, updatedAtMs: 42, unread: false,
    canStop: false, status: 'done', sessionId: 's1', messageId: 'a', questionId: 'q',
    assistance: { suggestions: ['第一版的追问？'] },
  };
  const turns: AiTurn[] = [
    { ...base, status: 'failed', assistance: { suggestions: ['失败'] } },
    { ...base, sessionId: 's2', assistance: { suggestions: ['同编号其他会话'] } },
    { ...base, submissionId: 'retry', messageId: 'b', assistance: { suggestions: ['第二版的追问？'] } },
    { ...base, submissionId: 'missing', messageId: 'c', assistance: { unavailable: ['title', 'followUp'] } },
    { ...base, submissionId: 'unavailable', messageId: 'd', assistance: {
      unavailable: ['title', 'followUp'], reasons: { title: 'model_5xx', followUp: 'model_format' },
    } },
    { ...base, submissionId: 'unknown', messageId: 'e', assistance: {
      unavailable: ['followUp'], reasons: { followUp: 'private upstream text' },
    } },
    base,
  ];
  function Panel({ row }: { row: AiChatMessage }) {
    const assistance = useTurnAssistance();
    return assistance.render('s1', row, turns, q => { draft += '\n' + q; });
  }
  function show(id: string, extra?: Partial<AiChatMessage>) {
    act(() => root.render(<QueryClientProvider client={client}>
      <Panel key={id} row={{ role: 'assistant', id, content: '正文', ...extra }} />
    </QueryClientProvider>));
  }
  try {
    show('a');
    expect(host.textContent).toBe('第一版的追问？');
    show('b');
    expect(host.textContent).toBe('第二版的追问？');
    expect(draft).toBe('已经写好的下一问');
    const button = host.querySelector('button')!;
    expect(button.type).toBe('button');
    act(() => button.click());
    expect(draft).toBe('已经写好的下一问\n第二版的追问？');
    show('c');
    expect(host.textContent).toBe('标题、追问生成未完成，回答已保存。');
    show('d');
    expect(host.textContent).toContain('标题生成未完成。服务暂时不可用。');
    expect(host.textContent).toContain('追问生成未完成。模型返回的格式无法解析。');
    show('e');
    expect(host.textContent).not.toContain('private upstream text');
    expect(host.textContent).toContain('回答已保存。');
    for (const [id, extra] of [
      ['a', { interruption: 'stopped' }],
      ['a', { role: 'user' }],
      ['old', {}],
      ['streaming', {}],
    ] as const) {
      show(id, extra);
      expect(host.textContent).toBe('');
    }
    show('a');
    expect(host.textContent).toBe('第一版的追问？');
    expect(fetch).not.toHaveBeenCalled();
  } finally {
    act(() => root.unmount());
    client.clear();
  }
});
