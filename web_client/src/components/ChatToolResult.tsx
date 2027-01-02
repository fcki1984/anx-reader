import { useQuery } from '@tanstack/react-query';
import { useLayoutEffect } from 'react';
import { useLocation, useNavigate } from 'react-router-dom';
import { api } from '../api/client';
import { visibleMessages } from '../api/context';
import type { AiChatMessage, AiSession, ChatToolSource } from '../api/types';
import { chatParams, chatRows, jumpToHit, linkedLeaf } from './conversationSearch';
import { ChatFormatContext } from './chatFormat';
import { useChatDisplay } from './ChatDisplay';
import { ReadingMarkdown } from './ReadingMarkdown';
import { useChatScroll } from './useChatScroll';

type Target = Omit<ChatToolSource, 'kind' | 'title' | 'archived'>;

function branch(session: AiSession, target: Target) {
  // A later rename or a new answer can advance the revision. The original
  // ID, book and position in the visible message tree still have to agree.
  if ((session.revision ?? 0) < (target.revision ?? 0) || (session.bookKey || '') !== (target.bookKey || '')) return;
  let row;
  for (const candidate of chatRows(session)) {
    if (candidate.message.id === target.messageId) { row = candidate; break; }
  }
  if (!row || row.message.role !== target.role ||
      (target.turn != null && row.turn !== target.turn) ||
      (target.version != null && row.version !== target.version)) return;
  const tip = linkedLeaf(session, target.messageId);
  if (tip === undefined) return;
  return visibleMessages(session.messages, tip).filter(m => m.role !== 'system');
}

// Inspect the linked history without changing either chat's saved branch,
// draft, scroll position or streaming turn. A direct URL uses the normal AI page.
export function ChatToolResult({ target }: { target: Target }) {
  const navigate = useNavigate();
  const location = useLocation();
  const valid = !!target.sessionId && !!target.messageId &&
    (!target.answerId || target.answerId === target.messageId) &&
    location.search === '?' + chatParams({ id: target.sessionId }, target);
  const history = useQuery({
    queryKey: ['aiSessions', 'toolHit', location.key],
    // Role changes and compression update all ['aiSessions'] caches.
    // Keep the shared cache shape even when only one branch is displayed.
    queryFn: () => api.listAiSessions({ bookKey: target.bookKey, archived: true }),
    select: result => {
      const session = result.sessions.find(s => s.id === target.sessionId);
      const rows = session && branch(session, target);
      return session && rows ? { title: session.customTitle || session.title, archived: session.archived, rows } : null;
    },
    enabled: valid, retry: false, gcTime: 0,
  });
  const result = valid && !history.isError && history.data;
  return <section className="mx-auto flex h-full max-w-3xl flex-col [overflow-wrap:anywhere]">
    <header className="flex shrink-0 items-center gap-3 border-b border-[var(--anx-outline-variant)] p-3">
      <button type="button" className="min-h-10 shrink-0 px-1 text-[var(--anx-primary)] underline"
        onClick={() => navigate(-1)}>返回对话</button>
      {result && <div className="min-w-0">
        <h1 className="truncate font-semibold">{result.title || '未命名会话'}</h1>
        <small>{result.archived && '已归档 · '}{target.turn ? '第 ' + target.turn + ' 轮 · ' : ''}
          {target.role === 'assistant' ? '回答' : '提问'}{target.version && ' v' + target.version}</small>
      </div>}
    </header>
    {result ? <Transcript rows={result.rows} target={target} /> : <p className="p-4" role="status">
      {valid && history.isLoading ? '正在核对原消息…' : history.isError ? '无法读取历史对话，请返回后重试。'
        : '未能核对这条消息的位置。原对话可能已删除或链接已变化。'}
    </p>}
  </section>;
}

function Transcript({ rows, target }: { rows: AiChatMessage[]; target: Target }) {
  const scroll = useChatScroll('', undefined, false);
  const { values } = useChatDisplay();
  useLayoutEffect(() => {
    const start = target.textOffset;
    const source = rows.find(row => row.id === target.messageId)?.content;
    const next = start && source?.codePointAt(start);
    jumpToHit(scroll, rows, start && next != null
      ? { ...target, start, end: start + (next > 0xffff ? 2 : 1) } : target);
  }, [target, scroll.jump]);
  return <div ref={scroll.viewport} className="min-h-0 flex-1 overflow-y-auto overscroll-contain px-4">
    <div ref={scroll.content} className="space-y-4 py-4" style={{ fontSize: values.font }}>
      <ChatFormatContext.Provider value={values}>
      {rows.map(m => <article key={m.id} data-chat-row={m.id} aria-current={m.id === target.messageId || undefined}
        className="rounded-xl p-3 aria-[current=true]:bg-[var(--anx-primary-container)]">
        <h2 className="mb-1 text-xs font-semibold">{m.role === 'assistant' ? '回答' : '提问'}</h2>
        <div data-chat-content=""><ReadingMarkdown text={m.content} preview /></div>
      </article>)}
      </ChatFormatContext.Provider>
    </div>
  </div>;
}
