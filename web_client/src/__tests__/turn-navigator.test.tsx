import { act } from 'react';
import { createRoot } from 'react-dom/client';
import { afterEach, beforeEach, expect, it, vi } from 'vitest';
import { resetCloudState } from '../api/cloudState';
import { visibleMessages } from '../api/context';
import type { AiChatMessage } from '../api/types';
import { conversationTurns, matchingTurns } from '../components/TurnNavigator';
import { useChatScroll } from '../components/useChatScroll';

const transcript: AiChatMessage[] = [
  { id: 'hidden', role: 'system', content: '不显示的系统说明' },
  { id: 'q1', role: 'user', content: '读书时如何集中注意力？' },
  { id: 'tools', role: 'assistant', content: '不显示的检索凭据', internal: true },
  { id: 'a1', role: 'assistant', content: '先看' + '第一章。'.repeat(100) + '注意力恢复的方法。' },
  { id: 'q2', role: 'user', content: '下一步呢？' },
  { id: 'a2', role: 'assistant', content: '试试 Read Aloud。' },
  { id: 'a2b', role: 'assistant', parent: 4, content: '笔记和读书卡' },
  { id: 'q3', role: 'user', content: '小结' },
  { id: 'streaming', role: 'assistant', content: '正在整理。' },
];

it('counts visible questions, follows parents and searches long answers on the current path', () => {
  const turns = conversationTurns(visibleMessages(transcript, 5));
  expect(matchingTurns(turns, '').map(({ id }) => id)).toEqual(['q2', 'q1']);
  expect(matchingTurns(turns, ' 01 ')).toEqual([expect.objectContaining({ id: 'q1', index: 1 })]);
  expect(matchingTurns(turns, '第 2 轮')[0].id).toBe('q2');
  expect(matchingTurns(turns, '0')).toEqual([]);
  expect(matchingTurns(turns, '3')).toEqual([]);
  expect(matchingTurns(turns, '不显示')).toEqual([]);
  expect(matchingTurns(turns, '读书卡')).toEqual([]);
  expect(matchingTurns(turns, 'read aloud')[0].id).toBe('a2');
  expect(matchingTurns(turns, '注意力')[0].id).toBe('q1');
  expect(matchingTurns(turns, '恢复')[0].snippet).toMatch(/^答 · ….*恢复/);
  const alternate = conversationTurns(visibleMessages(transcript));
  expect(matchingTurns(alternate, 'read aloud')).toEqual([]);
  expect(matchingTurns(alternate, '笔记')[0].id).toBe('a2b');
  expect(matchingTurns(alternate, '正在')[0].id).toBe('streaming');
  expect(alternate).toHaveLength(3);
});

it('does not make extra turns for duplicate replies or suppress an unanswered question', () => {
  const turns = conversationTurns([
    ...transcript.slice(0, 4),
    { id: 'partial', role: 'assistant', content: '第二条答复', interruption: 'stopped' },
    { id: 'photo', role: 'user', content: '', missingImage: true },
  ]);
  expect(turns).toHaveLength(2);
  expect(matchingTurns(turns, '第二条')[0].index).toBe(1);
  expect(matchingTurns(turns, '2')[0].snippet).toBe('附图');
});

let root: ReturnType<typeof createRoot>;
let host: HTMLElement;
let scroll: ReturnType<typeof useChatScroll>;
beforeEach(() => {
  vi.stubGlobal('IS_REACT_ACT_ENVIRONMENT', true);
  host = document.createElement('main');
  document.body.append(host);
  root = createRoot(host);
});
afterEach(() => {
  act(() => root.unmount());
  host.remove();
  resetCloudState();
  vi.unstubAllGlobals();
  vi.restoreAllMocks();
});

function View({
  session = 'local',
  tip,
  streaming = false,
}: {
  session?: string;
  tip: number;
  streaming?: boolean;
}) {
  scroll = useChatScroll(session, tip, streaming);
  return (
    <div ref={scroll.viewport}>
      <div ref={scroll.content}>
        {transcript.map((m, i) => (
          <div key={m.id} data-chat-row={m.id} data-top={i * 120}>
            {m.content}
          </div>
        ))}
      </div>
    </div>
  );
}

function layout() {
  vi.spyOn(HTMLElement.prototype, 'clientHeight', 'get').mockReturnValue(200);
  vi.spyOn(HTMLElement.prototype, 'clientWidth', 'get').mockReturnValue(400);
  vi.spyOn(HTMLElement.prototype, 'scrollHeight', 'get').mockReturnValue(1080);
  vi.spyOn(HTMLElement.prototype, 'getBoundingClientRect').mockImplementation(function (this: HTMLElement) {
    const top = this.dataset.chatRow
      ? Number(this.dataset.top) - this.parentElement!.parentElement!.scrollTop
      : 0;
    return { top, bottom: top + 120, height: 120 } as DOMRect;
  });
}
it('restores a partial row after a jump, clears return on latest, and resets when a branch changes', () => {
  layout();
  act(() => root.render(<View tip={5} />));
  const el = scroll.viewport.current!;
  act(() => {
    el.scrollTop = 399;
    el.dispatchEvent(new Event('scroll'));
  });
  expect(scroll.row).toBe('a1');
  act(() => {
    scroll.jump('q2');
  });
  expect(el.scrollTop).toBe(480);
  expect(scroll.previous).toBe('a1');
  act(() => {
    scroll.back();
  });
  expect(el.scrollTop).toBe(399);
  expect(scroll.previous).toBeUndefined();
  act(() => {
    scroll.jump('q1');
  });
  act(() => scroll.latest?.());
  expect(el.scrollTop).toBe(1080);
  expect(scroll.previous).toBeUndefined();
  act(() => {
    scroll.jump('q1');
  });
  expect(scroll.previous).toBeNull();
  act(() => root.render(<View tip={6} />));
  expect(scroll.row).toBeUndefined();
  expect(scroll.previous).toBeUndefined();
  expect(scroll.jump('does-not-exist')).toBe(false);
});
it('keeps a jump through a streaming question and its final server tip, but never into another session', () => {
  layout();
  act(() => root.render(<View tip={4} streaming />));
  act(() => {
    scroll.jump('q1');
  });
  for (const tip of [4, 5, 6]) {
    act(() => root.render(<View tip={tip} streaming={tip !== 6} />));
    expect(scroll.row).toBe('q1');
    expect(scroll.viewport.current?.scrollTop).toBe(120);
  }
  act(() => root.render(<View session="other" tip={6} />));
  expect(scroll.row).toBeUndefined();
  expect(scroll.previous).toBeUndefined();
});
