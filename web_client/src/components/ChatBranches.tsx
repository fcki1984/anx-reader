import { useMemo, useRef, useState } from 'react';
import { ChevronLeft, ChevronRight, CopyPlus } from 'lucide-react';
import { useQueryClient } from '@tanstack/react-query';
import { api, libraryStorageKey } from '../api/client';
import type { AiChatMessage, AiSession } from '../api/types';

type Version = { position: number; tips: number[] };

// Parent indices refer to the unfiltered transcript. An assistant's hidden
// tool envelope belongs to its answer, not to an extra question or version.
export function messageVersions(messages: AiChatMessage[], leaves: number[] = []) {
  const versions = new Map<string, Version>();
  if (leaves.length < 2) return versions;
  const parents: number[] = [];
  const visibleParents: number[] = [];
  const children = new Map<number, number[]>();
  const tips = new Map<number, number>();
  for (const leaf of leaves) tips.set(leaf, leaf);
  for (const [i, message] of messages.entries()) {
    const parent = message.parent ?? i - 1;
    if (parent < -1 || parent >= i) return versions;
    parents[i] = parent;
    const visible = messages[parent]?.internal ? visibleParents[parent] : parent;
    visibleParents[i] = visible;
    if (message.internal) continue;
    if (!children.has(visible)) children.set(visible, []);
    children.get(visible)!.push(i);
  }
  // Resume the most recently appended continuation under each version.
  for (let i = messages.length - 1; i >= 0; i--) {
    const tip = tips.get(i);
    if (tip !== undefined && tip > (tips.get(parents[i]) ?? -1)) tips.set(parents[i], tip);
  }
  for (const siblings of children.values()) {
    if (siblings.length < 2) continue;
    if (!siblings.every((i) => tips.has(i))) continue;
    const paths = siblings.map((i) => tips.get(i)!);
    siblings.forEach((i, position) => versions.set(messages[i].id, { position, tips: paths }));
  }
  return versions;
}

type History = { sessions: AiSession[] };
export function useChatBranches(
  session: AiSession | undefined | null,
  tip: number | undefined,
  disabled: boolean,
  onSelect: (saved: AiSession, tip: number) => void,
  onClone: (saved: AiSession) => void,
  fail: (message: string) => void,
) {
  const client = useQueryClient();
  const [saving, setSaving] = useState(false);
  const scope = libraryStorageKey('chat');
  const current = useRef(session?.id);
  current.current = session?.id;
  const versions = useMemo(() => messageVersions(session?.messages ?? [], session?.leaves), [session]);
  const locked = disabled || saving || !!session?.replying;
  async function change(index: number, clone: boolean) {
    if (!session?.revision || locked || current.current !== session.id || scope !== libraryStorageKey('chat'))
      return;
    if (session.readOnly) {
      if (!clone) onSelect(session, index);
      return;
    }
    setSaving(true);
    try {
      const result = clone
        ? await api.cloneAiSession(session.id, session.revision, index)
        : await api.upsertAiSession(session.id, { ...session, activeTip: index });
      if (scope !== libraryStorageKey('chat')) return;
      const saved = result.session;
      if (clone ? saved.id === session.id : saved.id !== session.id) throw new Error();
      if (saved.bookKey !== session.bookKey && (saved.bookKey || session.bookKey)) throw new Error();
      const next = {
        ...saved,
        ...('seq' in result && { revision: result.seq }),
        activeTip: 'tip' in result ? result.tip : index,
      };
      const update = (history?: History) => {
        if (!history) return;
        const previous = history.sessions.find((s) => s.id === next.id);
        if ((previous?.revision ?? 0) > (next.revision ?? 0)) return history;
        return { sessions: [next, ...history.sessions.filter((s) => s.id !== next.id)] };
      };
      if (client.getQueryData(['aiSessions']))
        await client.cancelQueries({ queryKey: ['aiSessions'], exact: true });
      if (next.bookKey && client.getQueryData(['aiSessions', 'book', next.bookKey]))
        await client.cancelQueries({ queryKey: ['aiSessions', 'book', next.bookKey], exact: true });
      if (scope !== libraryStorageKey('chat')) return;
      client.setQueryData<History>(['aiSessions'], update);
      if (next.bookKey) client.setQueryData<History>(['aiSessions', 'book', next.bookKey], update);
      if (current.current !== session.id) return;
      const cachedRevision = (key: string[]) =>
        client.getQueryData<History>(key)?.sessions.find((s) => s.id === next.id)?.revision ?? 0;
      const newest = Math.max(
        cachedRevision(['aiSessions']),
        next.bookKey ? cachedRevision(['aiSessions', 'book', next.bookKey]) : 0,
      );
      if (newest > (next.revision ?? 0)) return;
      if (clone) onClone(next);
      else onSelect(next, index);
    } catch {
      if (scope !== libraryStorageKey('chat') || current.current !== session.id) return;
      fail(clone ? '未能确认副本，请先核对会话列表。' : '未能保存分支选择，请核对最新会话。');
      void client.invalidateQueries({ queryKey: ['aiSessions'] });
    } finally {
      setSaving(false);
    }
  }
  const select = (i: number) => void change(i, false);
  return {
    select,
    saving,
    clone: session && (
      <button
        type="button"
        className="anx-chat-menu-row"
        disabled={locked || session.readOnly || !session.messages.length}
        onClick={() => void change(tip ?? session.messages.length - 1, true)}
      >
        <CopyPlus size={16} />
        复制对话
      </button>
    ),
    picker(message: AiChatMessage) {
      const group = versions.get(message.id);
      if (!group) return null;
      const { position, tips } = group;
      return (
        <span className="inline-flex items-center gap-1 text-xs tabular-nums" aria-label="消息版本">
          <button
            type="button"
            aria-label="上一版本"
            className="grid size-8 place-items-center disabled:opacity-30"
            disabled={locked || !position}
            onClick={() => select(tips[position - 1])}
          >
            <ChevronLeft size={16} />
          </button>
          {position + 1} / {tips.length}
          <button
            type="button"
            aria-label="下一版本"
            className="grid size-8 place-items-center disabled:opacity-30"
            disabled={locked || position === tips.length - 1}
            onClick={() => select(tips[position + 1])}
          >
            <ChevronRight size={16} />
          </button>
        </span>
      );
    },
  };
}
