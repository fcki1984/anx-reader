import { ArrowDown, CornerUpLeft } from 'lucide-react';
import { Fragment, useLayoutEffect, useMemo, useRef, useState } from 'react';
import type { AiChatMessage, AiSession } from '../api/types';
import { summaryBoundary } from '../api/context';
import { ChatMenu } from './ChatMenu';
import { renderedChatText, type useChatScroll } from './useChatScroll';
import './turn-navigator.css';

type Props = {
  scroll: ReturnType<typeof useChatScroll>;
  messages: AiChatMessage[];
  summary?: AiSession['contextSummary'];
};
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

type Scope = 'all' | 'user' | 'assistant';
type Hit = {
  index: number;
  id: string;
  keyword: string;
  snippet: string;
  start?: number;
  mark?: number;
  answer?: string;
};
const turnNumber = /^(?:第\s*)?(\d+)(?:\s*轮)?$/;
const pageSize = 60;

// Search literal terms without interpreting the query as a regular expression.
// The rendered Range and result preview both need original UTF-16 offsets.
function* literalRanges(body: string, folded: string, terms: string[]) {
  let cursor = 0;
  let original = 0;
  while (cursor < folded.length) {
    let at = -1;
    let length = 0;
    for (const term of terms) {
      const next = folded.indexOf(term, cursor);
      if (next >= 0 && (at === -1 || next < at || (next === at && term.length > length))) {
        at = next;
        length = term.length;
      }
    }
    if (at < 0) return;
    if (folded.length === body.length) {
      cursor = at + length;
      yield { start: at, end: cursor };
      continue;
    }
    // Lowercasing can expand a single character (İ → i + combining dot).
    // Walk the source once, taking the entire character on a partial match.
    let start = original;
    while (cursor < at + length) {
      if (cursor <= at) start = original;
      const character = String.fromCodePoint(body.codePointAt(original)!);
      original += character.length;
      cursor += character.toLowerCase().length;
    }
    yield { start, end: original };
  }
}

// Within a turn, every term must appear, but terms may be split between
// the question and its replies. Quoted phrases are a single literal term.
export function matchingTurns(
  turns: Turn[],
  input: string,
  options: {
    scope?: Scope;
    text?: Map<string, string>;
    literal?: boolean;
    limit?: number;
  } = {},
) {
  const query = input.trim();
  const number = !options.literal && turnNumber.exec(query);
  const terms = number
    ? []
    : Array.from(
        new Set(
          Array.from(query.matchAll(/"([^"]+)"|(\S+)/g), (m) => (m[1] ?? m[2]).trim().toLowerCase()).filter(
            Boolean,
          ),
        ),
      );
  const scope = options.scope ?? 'all';
  const hits: Hit[] = [];
  const textOf = (item: AiChatMessage) => options.text?.get(item.id) ?? item.content;
  const max = options.limit ?? Infinity;
  for (let i = turns.length - 1; i >= 0; i--) {
    const { number: index, question, replies } = turns[i];
    if (number && +number[1] !== index) continue;
    if (!terms.length) {
      for (const target of scope === 'assistant' ? replies : [question]) {
        hits.push({
          index,
          id: target.id,
          keyword: '',
          answer: scope === 'all' ? replies[0]?.id : undefined,
          snippet:
            (target === question ? '' : '答 · ') +
            (textOf(target).trimStart().slice(0, 120).split('\n', 1)[0] || '附图'),
        });
        if (hits.length >= max) return hits;
      }
      continue;
    }
    const rows = [question, ...replies].filter((m) => scope === 'all' || m.role === scope);
    const bodies = rows.map((row) => textOf(row).toLowerCase());
    if (!terms.every((term) => bodies.some((body) => body.includes(term)))) continue;
    for (const [position, row] of rows.entries()) {
      const body = textOf(row);
      for (const { start, end } of literalRanges(body, bodies[position], terms)) {
        // Keep the preview on this line. In a deck, the next passage may
        // be an answer the reader has deliberately left hidden.
        const head = body.slice(Math.max(0, start - 24), start);
        const from = start - head.length + head.lastIndexOf('\n') + 1;
        const to = end + body.slice(end, end + 52).split('\n', 1)[0].length;
        const prefix = (row === question ? '' : '答 · ') + (from ? '…' : '');
        hits.push({
          index,
          id: row.id,
          start,
          keyword: body.slice(start, end),
          snippet: prefix + body.slice(from, to) + (to < body.length ? '…' : ''),
          mark: prefix.length + start - from,
        });
        if (hits.length >= max) return hits;
      }
    }
    if (hits.length >= max) break;
  }
  return hits;
}

function JumpList({ messages, scroll, current, summary }: Props & { current: number }) {
  const [query, setQuery] = useState('');
  const [scope, setScope] = useState<Scope>('all');
  const [literal, setLiteral] = useState(false);
  const [limit, setLimit] = useState(pageSize);
  const input = useRef<HTMLInputElement>(null);
  const results = useRef<HTMLDivElement>(null);
  const turns = useMemo(() => conversationTurns(messages), [messages]);
  // Capture the committed Markdown, including the newest streaming chunk.
  // Jumping by number needs no walk over a potentially long transcript.
  const [body, setBody] = useState<Map<string, string>>();
  const numeric = turnNumber.test(query.trim());
  const searchText = scope === 'assistant' || (!!query.trim() && (!numeric || literal));
  useLayoutEffect(() => {
    setBody(searchText ? renderedChatText(scroll.content.current) : undefined);
  }, [messages, scroll.content, searchText]);
  const hits = useMemo(
    () => matchingTurns(turns, query, { scope, literal, text: body, limit: limit + 1 }),
    [turns, query, scope, literal, body, limit],
  );
  const boundary = summaryBoundary(messages, summary);
  const covered = boundary < 0 ? 0 : numberAt(messages, messages[boundary].id);
  const more = hits.length > limit;
  const visible = more ? hits.slice(0, limit) : hits;
  const count = new Set(visible.map((item) => item.index)).size;
  useLayoutEffect(() => {
    input.current?.focus({ preventScroll: true });
  }, []);
  useLayoutEffect(() => {
    if (results.current) results.current.scrollTop = 0;
    setLimit(pageSize);
  }, [query, scope, literal]);
  const select = ({ id, keyword, start }: Pick<Hit, 'id'> & Partial<Hit>) => {
    const menu = input.current?.closest('details');
    if (menu) {
      menu.open = false;
      menu.querySelector('summary')?.focus({ preventScroll: true });
    }
    scroll.jump(id, keyword, start);
  };
  return (
    <>
      <div className="anx-turn-controls">
        <div className="anx-turn-pages">
          {[
            [1, '首轮'],
            [current - 1, '上一轮'],
            [current + 1, '下一轮'],
            [turns.length, '末轮'],
          ].map(([n, label]) => {
            const turn = turns[Number(n) - 1];
            return (
              <button
                type="button"
                key={label}
                disabled={!turn}
                onClick={() => turn && select(turn.question)}
              >
                {label}
              </button>
            );
          })}
        </div>
        <div className="flex min-w-0 items-center gap-2">
          <input
            ref={input}
            className="anx-field min-w-0 flex-1"
            type="search"
            aria-label="输入轮次或关键词"
            placeholder="输入轮次或关键词"
            value={query}
            onChange={(event) => {
              setLiteral(false);
              setQuery(event.target.value);
            }}
            onKeyDown={(event) => {
              if (event.key === 'Enter' && !event.nativeEvent.isComposing && hits[0]) {
                event.preventDefault();
                select(hits[0]);
              }
            }}
          />
          <select
            className="rounded-lg border p-1.5"
            aria-label="查找范围"
            value={scope}
            onChange={(event) => setScope(event.target.value as Scope)}
          >
            <option value="all">问和答</option>
            <option value="user">只看问题</option>
            <option value="assistant">只看回答</option>
          </select>
        </div>
      </div>
      <div className="anx-turn-overview">
        {query.trim() ? (
          <span role="status">
            {more && '已列出 '}
            {count} 轮 · {visible.length} 处
          </span>
        ) : (
          <span>
            第 {current} / {turns.length} 轮{covered > 0 && <> · 前 {covered} 轮已摘要</>}
          </span>
        )}
        {numeric ? (
          <button type="button" onClick={() => setLiteral(!literal)}>
            {literal ? '按轮次跳转' : '作为文字查找'}
          </button>
        ) : (
          <span>空格分词，双引号查短语</span>
        )}
      </div>
      <div className="anx-turn-matches" ref={results}>
        {visible.map((hit) => (
          <Fragment key={JSON.stringify([hit.id, hit.start])}>
            <button
              type="button"
              onClick={() => select(hit)}
              aria-current={hit.index === current}
              className={hit.answer ? 'anx-turn-question' : 'anx-turn-wide'}
            >
              <small>{String(hit.index).padStart(2, '0')}</small>
              <span className="line-clamp-2 min-w-0">
                {hit.mark == null ? (
                  hit.snippet
                ) : (
                  <>
                    {hit.snippet.slice(0, hit.mark)}
                    <mark>{hit.keyword}</mark>
                    {hit.snippet.slice(hit.mark + hit.keyword.length)}
                  </>
                )}
              </span>
            </button>
            {hit.answer && (
              <div>
                <button
                  type="button"
                  aria-label={'跳到第 ' + hit.index + ' 轮回答'}
                  onClick={() => select({ id: hit.answer! })}
                >
                  回答
                </button>
              </div>
            )}
          </Fragment>
        ))}
        {more && (
          <button type="button" className="anx-turn-wide" onClick={() => setLimit((n) => n + pageSize)}>
            显示更多
          </button>
        )}
        {!hits.length && <p className="anx-turn-wide px-2 py-4">当前分支没有匹配的轮次</p>}
      </div>
    </>
  );
}

export function TurnNavigator({ scroll, messages, summary }: Props) {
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
      {open && <JumpList messages={messages} scroll={scroll} current={current} summary={summary} />}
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
