import { cloudState } from './cloudState';
import { api } from './client';
import {
  compressionGuard,
  consumePreparedSummary,
  resetSessionCompression,
  type CompressionModel,
} from './compaction';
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

// A title, tag or pin update advances the server revision without changing
// what the reader is replying to. A regenerated reply can keep the same length.
export function conversationChange(before: AiChatMessage[], after: AiChatMessage[]) {
  if (before === after) return 'metadata';
  const oldPath = visibleMessages(before);
  const nextPath = visibleMessages(after);
  if (
    !oldPath.every((m, i) => {
      const next = nextPath[i];
      return next && m.id === next.id && m.role === next.role && m.content === next.content;
    })
  )
    return 'branch';
  return oldPath.length === nextPath.length ? 'metadata' : 'continued';
}

// A compression is a view over the transcript. A missing boundary means that
// the transcript has changed, so fall back to all messages.
function completeAnswer(row: AiChatMessage) {
  return row.role === 'assistant' && !row.internal && !row.interruption && !!row.content.trim();
}

export function summaryBoundary(messages: AiChatMessage[], summary?: AiSession['contextSummary']) {
  return typeof summary?.text === 'string' && summary.text.trim()
    ? messages.findIndex((m) => m.id === summary.throughId && completeAnswer(m))
    : -1;
}

// A historical link can show a different branch without changing the saved
// active tip. Match summary boundaries to that exact visible path.
export function branchSummary(session: AiSession | null | undefined, messages: AiChatMessage[]) {
  if (!session) return;
  const summaries = new Map<string, NonNullable<AiSession['contextSummary']>>();
  const history = Array.isArray(session.contextSummaries) ? session.contextSummaries : [];
  for (const summary of [...history, session.contextSummary]) {
    if (summary?.throughId && typeof summary.text === 'string' && summary.text.trim())
      summaries.set(summary.throughId, summary);
  }
  if (!summaries.size) return;
  for (let i = messages.length - 1; i >= 0; i--) {
    const row = messages[i];
    if (summaries.has(row.id) && completeAnswer(row)) return summaries.get(row.id);
  }
}

export function modelContext(messages: AiChatMessage[], summary?: AiSession['contextSummary']) {
  const end = summaryBoundary(messages, summary);
  const recent = messages.slice(end + 1).map(({ role, content }) => ({ role, content }));
  if (end < 0 || !summary) return messages.map(({ role, content }) => ({ role, content }));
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
export async function compressBranch(session: AiSession, tip?: number, model?: CompressionModel) {
  const valid = compressionGuard(session.id);
  const activeTip = tip ?? session.activeTip ?? session.messages.length - 1;
  const res = await api.compressAiContext(session.id, session.revision ?? 0, activeTip, undefined, model);
  if (!valid()) throw new Error('压缩已取消。');
  const contextSummary = { throughId: res.throughId, text: res.summary };
  if (summaryBoundary(visibleMessages(session.messages, activeTip), contextSummary) < 0)
    throw new Error('未生成此分支的有效摘要，保留原文。');
  const saved = await api.upsertAiSession(session.id, { ...session, activeTip, contextSummary });
  if (valid()) consumePreparedSummary(session.id, session.revision);
  return { ...saved, decision: res.decision };
}

export async function clearBranchSummary(session: AiSession, tip?: number) {
  const activeTip = tip ?? session.activeTip ?? session.messages.length - 1;
  const saved = branchSummary(session, visibleMessages(session.messages, activeTip));
  resetSessionCompression(session.id);
  await cloudState.flush();
  if (saved) return api.upsertAiSession(session.id, { ...session, activeTip, contextSummary: null });
}
