import { ArrowDown, CornerUpLeft } from 'lucide-react';
import { useLayoutEffect, useRef, useState } from 'react';
import type { AiChatMessage } from '../api/types';
import { ChatMenu } from './ChatMenu';
import type { useChatScroll } from './useChatScroll';

type Props = { scroll: ReturnType<typeof useChatScroll>; messages: AiChatMessage[] };
type Turn = { number: number; question: AiChatMessage; replies: AiChatMessage[] };

// A session summary is only a projection for model requests. The caller passes
// the same visible branch (including live rows) used to paint the transcript.
export function conversationTurns(messages: AiChatMessage[]) {
  const turns: Turn[] = [];
  for (const message of messages) {
    if (message.internal) continue;
    if (message.role === 'user') {
      turns.push({ number: turns.length + 1, question: message, replies: [] });
    } else if (message.role === 'assistant') {
      turns.at(-1)?.replies.push(message);
    }
  }
  return turns;
}

function numberAt(messages: AiChatMessage[], row?: string | null) {
  let number = 0;
  for (const message of messages) {
    if (message.role === 'user' && !message.internal) number++;
    if (row && message.id === row) break;
  }
  return number;
}

export function matchingTurns(turns: Turn[], input: string) {
  const text = input.trim().toLowerCase();
  const number = /^(?:第\s*)?(\d+)(?:\s*轮)?$/.exec(text);
  const keyword = number ? '' : text;
  return turns
    .flatMap(({ number: index, question, replies }) => {
      if (number && +number[1] !== index) return [];
      const hit = keyword
        ? [question, ...replies].find((item) => item.content.toLowerCase().includes(keyword))
        : question;
      if (!hit) return [];
      const offset = keyword ? Math.max(0, hit.content.toLowerCase().indexOf(keyword) - 16) : 0;
      const snippet = (offset ? '…' : '') + hit.content.slice(offset, offset + 120);
      return [
        { index, id: hit.id, keyword, snippet: hit === question ? snippet || '附图' : '答 · ' + snippet },
      ];
    })
    .reverse();
}

function JumpList({ messages, scroll, current }: Props & { current: number }) {
  const [query, setQuery] = useState('');
  const input = useRef<HTMLInputElement>(null);
  const hits = matchingTurns(conversationTurns(messages), query);
  useLayoutEffect(() => {
    input.current?.focus({ preventScroll: true });
  }, []);
  const select = ({ id, keyword }: (typeof hits)[number]) => {
    const menu = input.current?.closest('details');
    if (menu) {
      menu.open = false;
      menu.querySelector('summary')?.focus({ preventScroll: true });
    }
    scroll.jump(id, keyword);
  };
  return (
    <>
      <strong>跳转到某一轮</strong>
      <input
        ref={input}
        className="anx-field"
        type="search"
        aria-label="输入轮次或关键词"
        placeholder="输入轮次或关键词"
        value={query}
        onChange={(event) => setQuery(event.target.value)}
        onKeyDown={(event) => {
          if (event.key === 'Enter' && !event.nativeEvent.isComposing && hits[0]) {
            event.preventDefault();
            select(hits[0]);
          }
        }}
      />
      <div className="anx-turn-matches">
        {hits.map((hit) => (
          <button
            type="button"
            key={hit.index}
            onClick={() => select(hit)}
            aria-current={hit.index === current}
          >
            <small>{String(hit.index).padStart(2, '0')}</small>
            <span className="line-clamp-2 min-w-0">{hit.snippet}</span>
          </button>
        ))}
        {!hits.length && <p className="px-2 py-4">当前分支没有匹配的轮次</p>}
      </div>
    </>
  );
}

export function TurnNavigator({ scroll, messages }: Props) {
  const [open, setOpen] = useState(false);
  const total = numberAt(messages);
  const current = scroll.row ? numberAt(messages, scroll.row) : total;
  if (!total) return <span className="anx-turn-nav" />;
  return (
    <ChatMenu
      label="跳转轮次"
      up={false}
      icon={
        <span>
          {current} / {total}
        </span>
      }
      className="anx-turn-nav"
      onOpen={setOpen}
    >
      {open && <JumpList messages={messages} scroll={scroll} current={current} />}
    </ChatMenu>
  );
}

export function TurnReturn({ scroll, messages }: Props) {
  const previous = scroll.previous === undefined ? undefined : numberAt(messages, scroll.previous);
  if (!scroll.latest && !previous) return null;
  return (
    <div className="anx-turn-return">
      {!!previous && (
        <button type="button" onClick={scroll.back} title="返回跳转前的位置">
          <CornerUpLeft size={14} />
          返回第 {previous} 轮
        </button>
      )}
      {scroll.latest && (
        <button type="button" onClick={scroll.latest} aria-label="回到最新消息">
          回到最新 <ArrowDown size={14} />
        </button>
      )}
    </div>
  );
}
