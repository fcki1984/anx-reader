import { api } from './client';
import {
  cancelSessionCompression,
  compressionGuard,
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
  if (!oldPath.every((m, i) => {
    const next = nextPath[i];
    return next && m.id === next.id && m.role === next.role && m.content === next.content;
  })) return 'branch';
  return oldPath.length === nextPath.length ? 'metadata' : 'continued';
}

// A compression is a view over the transcript. A missing boundary means that
// the transcript has changed, so fall back to all messages.
export function summaryBoundary(messages: AiChatMessage[], summary?: AiSession['contextSummary']) {
  return typeof summary?.text === 'string' && summary.text.trim()
    ? messages.findIndex((m) => m.role === 'assistant' && m.id === summary.throughId)
    : -1;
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
  const res = await api.compressAiContext(
    session.id,
    session.revision ?? 0,
    tip ?? session.messages.length - 1,
    undefined,
    model,
  );
  if (!valid()) throw new Error('压缩已取消。');
  const contextSummary = { throughId: res.throughId, text: res.summary };
  if (summaryBoundary(visibleMessages(session.messages, tip), contextSummary) < 0)
    throw new Error('未生成此分支的有效摘要，保留原文。');
  return api.upsertAiSession(session.id, {
    ...session,
    contextSummary,
  });
}

export async function clearBranchSummary(session: AiSession, tip?: number) {
  const saved = summaryBoundary(visibleMessages(session.messages, tip), session.contextSummary) >= 0;
  try {
    resetSessionCompression(session.id);
    if (!saved) return;
  } catch {
    // Without storage events, advancing the server revision also invalidates
    // a pending checkpoint in another tab. Never clear a sibling's boundary.
    cancelSessionCompression(session.id);
  }
  return api.upsertAiSession(session.id, saved ? { ...session, contextSummary: null } : session);
}
