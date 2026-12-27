import { api } from './client';
import type { AiChatMessage, AiSession } from './types';

// Follow parents in the original order, before removing hidden tool messages.
export function visibleMessages(messages: AiChatMessage[], tip?: number) {
  const branch: AiChatMessage[] = [];
  let i = tip ?? messages.length - 1;
  while (i >= 0 && i < messages.length) {
    const m = messages[i];
    if (!m.internal) branch.push(m);
    const parent = m.parent ?? i - 1;
    if (parent >= i || parent < -1) return [];
    i = parent;
  }
  return branch.reverse();
}

// A compression is a view over the transcript. A missing boundary means that
// the transcript has changed, so fall back to all messages.
export function modelContext(messages: AiChatMessage[], summary?: AiSession['contextSummary']) {
  const end = summary ? messages.findIndex((m) => m.id === summary.throughId) : -1;
  const recent = messages.slice(end + 1).map(({ role, content }) => ({ role, content }));
  if (end < 0 || !summary?.text.trim()) return messages.map(({ role, content }) => ({ role, content }));
  const context = '上文摘要\n' + summary.text;
  if (recent[0]?.role === 'user') {
    return [
      { role: 'user' as const, content: context + '\n\n当前问题\n' + recent[0].content },
      ...recent.slice(1),
    ];
  }
  return [{ role: 'user' as const, content: context }, ...recent];
}

// Both composers use the same revision for the summary request and the
// conditional write. A concurrent reply must never be overwritten.
type ChatModel = { providerId?: string; model?: string };
export async function compressBranch(session: AiSession, tip?: number, model?: ChatModel) {
  const res = await api.compressAiContext(
    session.id,
    session.revision ?? 0,
    tip ?? session.messages.length - 1,
    undefined,
    model,
  );
  if (!res.summary.trim()) throw new Error('未生成摘要，保留原文。');
  return api.upsertAiSession(session.id, {
    ...session,
    contextSummary: { throughId: res.throughId, text: res.summary },
  });
}
