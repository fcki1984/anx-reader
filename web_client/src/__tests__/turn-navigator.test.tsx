import { act } from 'react';
import { createRoot } from 'react-dom/client';
import { afterEach, beforeEach, expect, it, vi } from 'vitest';
import { resetCloudState } from '../api/cloudState';
import { visibleMessages } from '../api/context';
import type { AiChatMessage } from '../api/types';
import { conversationTurns, matchingTurns, TurnNavigator } from '../components/TurnNavigator';
import { renderedChatText, useChatScroll } from '../components/useChatScroll';
import { InteractiveReply } from '../components/InteractiveReply';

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
  expect(matchingTurns(turns, '1', { scope: 'assistant' }).map((item) => item.id)).toEqual(['a1', 'partial']);
  expect(matchingTurns(turns, '2')[0].snippet).toBe('附图');
});

it('matches multiple terms across a turn, keeps phrases together and can find a literal number', () => {
  const turns = conversationTurns(visibleMessages(transcript, 5));
  const result = matchingTurns(turns, '注意力 恢复');
  expect(result.map((hit) => [hit.id, hit.keyword])).toEqual([
    ['q1', '注意力'],
    ['a1', '注意力'],
    ['a1', '恢复'],
  ]);
  expect(matchingTurns(turns, '集中 恢复', { scope: 'assistant' })).toEqual([]);
  expect(matchingTurns(turns, '注意力', { scope: 'user' }).map((hit) => hit.id)).toEqual(['q1']);
  expect(matchingTurns(turns, '注意力', { scope: 'assistant' }).map((hit) => hit.id)).toEqual(['a1']);
  expect(matchingTurns(turns, '"read aloud"')[0].keyword).toBe('Read Aloud');
  expect(matchingTurns(turns, '"read aloud" 注意力')).toEqual([]);
  expect(matchingTurns(turns, '1', { scope: 'assistant' })[0].id).toBe('a1');
  expect(matchingTurns(turns, '2026', { literal: true, text: new Map([['q2', '2026 年']]) })[0].id).toBe(
    'q2',
  );
});

it('can enumerate every occurrence beyond the old preview size and select the final one', () => {
  const turns = conversationTurns([
    ...transcript.slice(0, 3),
    { id: 'a', role: 'assistant', content: '回声。'.repeat(709) },
  ]);
  const hits = matchingTurns(turns, '回声');
  expect(hits.length).toBe(709);
  expect(hits.at(-1)).toMatchObject({ id: 'a', start: 708 * 3, keyword: '回声' });
  expect(matchingTurns(turns, '回声', { limit: 70 })).toEqual(hits.slice(0, 70));
});

it('keeps the original UTF-16 ranges for repeated hits after expanding lower-case letters', () => {
  const body = 'İstanbul 城市历史。' + '资料'.repeat(200) + '重点一。' + '另一段'.repeat(150) + '重点二。';
  const turns = conversationTurns([transcript[1], { id: 'a', role: 'assistant', content: body }]);
  const hits = matchingTurns(turns, '重点');
  expect(hits.map((hit) => [hit.keyword, hit.start])).toEqual([
    ['重点', body.indexOf('重点')],
    ['重点', body.lastIndexOf('重点')],
  ]);
  for (const hit of hits) {
    expect(hit.snippet.slice(hit.mark!, hit.mark! + hit.keyword.length)).toBe('重点');
  }
});

it('maps through an expansion inside the term and keeps later emoji and plain hits intact', () => {
  const body = '🌊İSTANBUL İ🌊İSTANBUL 重点';
  const turns = conversationTurns([transcript[1], { id: 'a', role: 'assistant', content: body }]);
  const hits = matchingTurns(turns, 'İstanbul 🌊 重点');
  expect(hits.map((hit) => [hit.keyword, hit.start])).toEqual([
    ['🌊', 0],
    ['İSTANBUL', 2],
    ['🌊', body.lastIndexOf('🌊')],
    ['İSTANBUL', body.lastIndexOf('İ')],
    ['重点', body.indexOf('重点')],
  ]);
  expect(matchingTurns(turns, 'i').map((hit) => hit.keyword)).toEqual(['İ', 'İ', 'İ']);
  expect(matchingTurns(turns, 'i \u0307').map((hit) => hit.keyword)).toEqual(['İ', 'İ', 'İ']);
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

it('updates an open search from committed streaming text while keeping the same answer id', () => {
  const content = { current: null as HTMLDivElement | null };
  const jump = vi.fn(() => true);
  const render = (text: string) => {
    const messages = [transcript[1], { id: 'streaming', role: 'assistant' as const, content: text }];
    act(() =>
      root.render(
        <>
          <TurnNavigator
            messages={messages}
            scroll={{
              content,
              viewport: { current: null },
              row: 'q1',
              previous: undefined,
              latest: undefined,
              back: () => false,
              jump,
            }}
          />
          <div ref={content}>
            <div data-chat-row="streaming">
              <div data-chat-content>{text}</div>
            </div>
          </div>
        </>,
      ),
    );
  };
  render('还在整理');
  const menu = host.querySelector('details')!;
  act(() => {
    menu.open = true;
    menu.dispatchEvent(new Event('toggle'));
  });
  const input = host.querySelector('input')!;
  act(() => {
    Object.getOwnPropertyDescriptor(HTMLInputElement.prototype, 'value')!.set!.call(input, '结束');
    input.dispatchEvent(new Event('input', { bubbles: true }));
  });
  expect(host.textContent).toContain('当前分支没有匹配的轮次');
  render('还在整理，快结束了');
  expect(host.querySelector('mark')?.textContent).toBe('结束');
  act(() => host.querySelector<HTMLButtonElement>('.anx-turn-matches button')!.click());
  expect(jump).toHaveBeenLastCalledWith('streaming', '结束', 6);
});

it('jumps to the second rendered occurrence across markup, leaving tool receipts out of the offset', () => {
  layout();
  act(() => root.render(<View tip={5} />));
  const answer = host.querySelector<HTMLElement>('[data-chat-row="a1"]')!;
  answer.innerHTML =
    '<div data-chat-bubble><div>蓝宝石工具</div><div data-chat-content>蓝宝石<button>蓝宝石菜单</button>后文<em>蓝</em>宝石。</div></div>';
  const text = renderedChatText(scroll.content.current);
  expect(text.get('a1')).toBe('蓝宝石后文蓝宝石。');
  const terms = matchingTurns(conversationTurns(visibleMessages(transcript, 5)), '蓝宝石', { text });
  expect(terms.map((item) => item.start)).toEqual([0, 5]);
  const { id, keyword, start } = terms[1];
  const selected: string[] = [];
  const original = Object.getOwnPropertyDescriptor(Range.prototype, 'getBoundingClientRect');
  Object.defineProperty(Range.prototype, 'getBoundingClientRect', {
    configurable: true,
    value: function (this: Range) {
      selected.push(this.toString());
      expect(this.startContainer.parentElement?.tagName).toBe('EM');
      return { top: answer.getBoundingClientRect().top + 72, height: 14 };
    },
  });
  try {
    act(() => {
      scroll.jump(id, keyword, start);
    });
    expect(selected).toEqual(['蓝宝石']);
    expect(scroll.viewport.current!.scrollTop).toBe(3 * 120 + 72 - 14);
  } finally {
    if (original) Object.defineProperty(Range.prototype, 'getBoundingClientRect', original);
    else Reflect.deleteProperty(Range.prototype, 'getBoundingClientRect');
  }
});

it('shows only the current branch summary span and jumps to each original question or answer', () => {
  const jump = vi.fn(() => true);
  const messages = visibleMessages(transcript, 5);
  const render = (throughId: string) => {
    act(() =>
      root.render(
        <TurnNavigator
          messages={messages}
          summary={{ throughId, text: '不显示的摘要正文' }}
          scroll={{
            content: { current: null },
            viewport: { current: null },
            row: 'a1',
            previous: undefined,
            latest: undefined,
            back: () => false,
            jump,
          }}
        />,
      ),
    );
    const menu = host.querySelector('details')!;
    act(() => {
      menu.open = true;
      menu.dispatchEvent(new Event('toggle'));
    });
  };
  const click = (selector: string) => act(() => host.querySelector<HTMLButtonElement>(selector)!.click());
  render('a2b');
  expect(host.textContent).not.toContain('已摘要');
  render('a1');
  expect(host.textContent).toContain('前 1 轮已摘要');
  expect(host.textContent).not.toContain('不显示的摘要正文');
  click('[aria-label="跳到第 1 轮回答"]');
  expect(jump).toHaveBeenLastCalledWith('a1', undefined, undefined);
  render('a1');
  click('.anx-turn-pages button:first-child');
  expect(jump).toHaveBeenLastCalledWith('q1', undefined, undefined);
  render('a1');
  click('.anx-turn-pages button:last-child');
  expect(jump).toHaveBeenLastCalledWith('q2', undefined, undefined);
});

it('finds a collapsed tree, inactive cards and links without taking actions, and restores previews on Back or a new chat', () => {
  layout();
  const content = [
    'İstanbul 📚',
    '```cards',
    '- 甲题 => 甲答案',
    '- 乙题 => 隐藏乙答案',
    '```',
    '```mindmap',
    '- 根部',
    '  - 深层节点',
    '```',
    '```compare',
    '- 可点击的正文 [1]',
    '```',
    '```pick',
    '- 自选项',
    '```',
    '```text',
    '代码正文',
    '```',
  ].join('\n');
  const answer: AiChatMessage = {
    role: 'assistant',
    id: 'a',
    content,
    citations: [
      { index: 1, bookKey: 'book', bookTitle: '测试', chapter: '章节', excerpt: '原文', locator: 'a' },
    ],
  };
  const onCite = vi.fn();
  const onPick = vi.fn();
  function Conversation({ session }: { session: string }) {
    scroll = useChatScroll(session, 1, false);
    return (
      <div ref={scroll.viewport}>
        <div ref={scroll.content}>
          <div data-chat-row="a" data-top="100">
            <div data-chat-content>
              <InteractiveReply message={answer} book onCite={onCite} onPick={onPick} />
            </div>
          </div>
        </div>
      </div>
    );
  }
  const render = (session: string) => act(() => root.render(<Conversation session={session} />));
  render('one');
  const map = host.querySelector('[data-reply="mindmap"]')!;
  const cards = host.querySelector('[data-reply="cards"]')!;
  const pick = host.querySelector<HTMLInputElement>('[data-reply="pick"] input')!;
  act(() => map.querySelector('button')!.click());
  expect(map.textContent).not.toContain('深层节点');
  const text = renderedChatText(scroll.content.current);
  const hits = (word: string) => matchingTurns(conversationTurns([transcript[1], answer]), word, { text });
  const go = (word: string) => {
    const [hit] = hits(word);
    expect(hit.keyword).toBe(word);
    act(() => {
      scroll.jump(hit.id, hit.keyword, hit.start);
    });
  };
  for (const word of ['显示答案', '复制大纲', '加入输入框', '代码或字符图']) expect(hits(word)).toEqual([]);
  expect(hits('乙题')[0].snippet).not.toContain('隐藏乙答案');
  go('深层节点');
  expect(map.textContent).toContain('深层节点');
  act(() => {
    scroll.back();
  });
  expect(map.textContent).not.toContain('深层节点');
  go('隐藏乙答案');
  expect(cards.textContent).toContain('乙题');
  expect(cards.textContent).toContain('关键词在这张卡片的答案中');
  expect(cards.textContent).not.toContain('隐藏乙答案');
  expect(cards.textContent).toContain('已掌握 0/2');
  go('乙题');
  expect(cards.textContent).toContain('乙题');
  expect(cards.textContent).not.toContain('关键词在这张卡片的答案中');
  act(() => {
    scroll.back();
  });
  expect(cards.textContent).toContain('甲题');
  go('可点击的正文');
  go('自选项');
  expect(pick.checked).toBe(false);
  expect(onCite).not.toHaveBeenCalled();
  expect(onPick).not.toHaveBeenCalled();
  go('深层节点');
  render('two');
  expect(map.textContent).not.toContain('深层节点');
  expect(scroll.previous).toBeUndefined();
  go('乙题');
  render('one');
  expect(cards.textContent).toContain('甲题');
});
