import { visibleMessages } from '../api/context';
import type { AiChatMessage, AiSession } from '../api/types';
import { renderedChatText, type useChatScroll } from './useChatScroll';

export function linkedLeaf(session: AiSession, message: string) {
  const leaves = session.leaves?.length ? session.leaves : [session.activeTip ?? session.messages.length - 1];
  return leaves.slice().reverse().find(index =>
    visibleMessages(session.messages, index).some(row => row.id === message));
}

export type ChatTarget = { messageId: string; answerId?: string; start?: number; end?: number };

export function chatParams(session: Pick<AiSession, 'id'>, target?: ChatTarget) {
  const params = new URLSearchParams({ session: session.id });
  if (target) {
    params.set('message', target.messageId);
    if (target.answerId) params.set('answer', target.answerId);
    if (target.start !== undefined && target.end !== undefined) {
      params.set('hitStart', String(target.start));
      params.set('hitEnd', String(target.end));
    }
  }
  return params;
}

// Count turns on the ancestor path, never across sibling replies. As in
// ChatBranches, skip hidden envelopes only after resolving parent indices.
export function* chatRows(session: AiSession) {
  const parents: number[] = [];
  const turns: number[] = [];
  const siblings = new Map<number, number>();
  for (const [i, message] of session.messages.entries()) {
    const parent = message.parent ?? i - 1;
    if (parent >= i || parent < -1) return;
    const visible = session.messages[parent]?.internal ? parents[parent] : parent;
    parents.push(visible);
    const turn = (turns[visible] ?? 0) + Number(message.role === 'user');
    turns.push(turn);
    if (message.internal || message.role === 'system') continue;
    const version = (siblings.get(visible) ?? 0) + 1;
    siblings.set(visible, version);
    yield { message, parent: session.messages[visible] as AiChatMessage | undefined, turn, version };
  }
}

export function* chatMatches(session: AiSession, query: string) {
  const term = query.trim();
  if (!term) return;
  const pattern = new RegExp(term.replace(/[.*+?^${}()|[\]\\]/g, '\\$&'), 'giu');
  for (const { message, turn, version } of chatRows(session)) {
    const { id, content, role } = message;
    const answerId = role === 'assistant' ? id : undefined;
    const label = (turn ? `第 ${turn} 轮 · ` : '') + `${answerId ? '回答' : '提问'} v${version}`;
    for (const match of content.matchAll(pattern)) {
      const start = match.index!;
      const end = start + match[0].length;
      yield {
        target: { messageId: id, answerId, start, end }, label,
        pre: content.slice(Math.max(start - 26, 0), start), match: match[0], post: content.slice(end, end + 42),
      };
    }
    for (const citation of message.citations ?? []) {
      if (citation.chapter?.toLowerCase().includes(term.toLowerCase()))
        yield { target: { messageId: id, answerId }, label, pre: '出处 · ', match: citation.chapter, post: '' };
    }
  }
}

// The server and list use source offsets. Markdown can move the same word
// in the rendered transcript. Preserve the occurrence when the counts agree,
// otherwise only focus the row (never guess which duplicate was visible).
export function jumpToHit(scroll: ReturnType<typeof useChatScroll>, rows: AiChatMessage[], target: ChatTarget) {
  const { messageId, start, end } = target;
  const source = rows.find(row => row.id === messageId)?.content;
  if (source && start !== undefined && end !== undefined && Number.isSafeInteger(start) &&
      Number.isSafeInteger(end) && start >= 0 && end > start && end <= source.length) {
    const term = source.slice(start, end);
    const body = renderedChatText(scroll.content.current).get(messageId);
    if (source === body) return scroll.jump(messageId, term, start);
    if (body) {
      const parts = source.split(term);
      const rendered = body.split(term);
      if (parts.length === rendered.length) {
        const index = source.slice(0, start).split(term).length - 1;
        const offset = rendered.slice(0, index + 1).join(term).length;
        if (body.startsWith(term, offset)) return scroll.jump(messageId, term, offset);
      }
    }
  }
  return scroll.jump(messageId);
}
