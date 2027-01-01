import { useEffect, useRef } from 'react';
import { useQuery, useQueryClient, type QueryClient } from '@tanstack/react-query';
import { api, ApiError, currentDeviceId, libraryStorageKey } from './client';
import { connectionEpoch } from './cloudConnection';
import { notify } from '../components/Notifications';
import type { AiAccepted, AiTurn } from './types';

type Scope = { sessionId: string } | { bookKey: string; cfi: string } | { submissionId: string };

// Keep only opaque IDs across a transient connection pause. A new device,
// library or restored generation must never read another visit's submission.
const unconfirmed = new Map<string, { scope: string; epoch: number }>();
const visitKey = () => libraryStorageKey('aiTurns.' + currentDeviceId());

// A regeneration with no new answer still belongs to the branch of
// the original reply. A successful generation owns its new branch.
export function turnAnswerId(turn: AiTurn) {
  return turn.messageId || (turn.retryMessageId !== turn.questionId ? turn.retryMessageId : undefined);
}

export function turnFocusId(turn: AiTurn) {
  return !turn.messageId && !running(turn) ? turn.retryMessageId || turn.questionId : turn.questionId;
}

export function turnLink(turn: AiTurn) {
  const answer = turnAnswerId(turn);
  return turn.sessionId
    ? '/ai?' + new URLSearchParams({ session: turn.sessionId, message: turnFocusId(turn)!,
        ...(answer ? { answer } : {}) })
    : '/notes?' + new URLSearchParams({ book: turn.bookKey!, thought: turn.thoughtId! });
}

export function running(turn: AiTurn) {
  return turn.status === 'running';
}

// The connection can drop after a delta but before resetText. Only a new
// public entry in the same submission can take over the provisional text.
export function savedProgress(text: string, seen: AiTurn['toolSteps'], saved: AiTurn['toolSteps']) {
  const prefix = text.trim();
  return !!prefix && !!saved?.some((step, index) => index >= (seen?.length ?? 0) &&
    step.name === 'assistant_progress' && step.status === 'success' &&
    typeof step.text === 'string' && step.text.trimStart().startsWith(prefix));
}

export function turnLabel(turn: AiTurn) {
  if (running(turn)) return '正在回答';
  if (turn.status === 'failed') return '回答失败';
  if (turn.status === 'interrupted') return '回答中断';
  if (turn.status === 'stopped') return '已停止';
  return turn.unread ? '新回复' : '已回答';
}

export function firstAlert(turns: AiTurn[]) {
  return turns.find(t => t.unread && !running(t)) ?? turns.find(running);
}

// A list query contains only outstanding work. Scoped queries also contain
// past attempts so a failed generation stays attached to its own question.
export function useAiTurns(scope?: Scope, enabled = true) {
  const client = useQueryClient();
  const key = libraryStorageKey('aiTurns');
  const query = useQuery({
    queryKey: ['aiTurns', key, scope],
    queryFn: () => api.listAiTurns(scope),
    enabled,
    retry: false,
    // Session retries require an authoritative read in this panel. The ID
    // may arrive after mount while the other panel's cache is still fresh.
    ...(scope && 'sessionId' in scope && { staleTime: 0 }),
    refetchOnMount: 'always',
    refetchInterval: q => q.state.data?.turns?.some(running) ? 1600 : scope ? false : 30000,
  });
  const turns = query.data?.turns ?? [];
  const previous = useRef<AiTurn[]>([]);
  useEffect(() => {
    if (scope || !query.isSuccess) return;
    const epoch = connectionEpoch();
    for (const [submissionId, pending] of unconfirmed) {
      if (pending.scope !== visitKey() || pending.epoch === epoch) continue;
      pending.epoch = epoch;
      void api.listAiTurns({ submissionId }).then(data => {
        if (pending.scope !== visitKey() || epoch !== connectionEpoch()) return;
        unconfirmed.delete(submissionId);
        const turn = data.turns?.find(t => t.submissionId === submissionId);
        if (!turn) notify('未找到上次发送的记录，请核对草稿。');
        else notify('已找到上次发送的记录，请勿重复发送。', {
          label: '查看', onClick: () => { if (pending.scope === visitKey() && epoch === connectionEpoch()) openTurn(turn); },
        });
      }).catch(() => {});
    }
  }, [key, query.isSuccess]);
  useEffect(() => {
    if (!query.isSuccess) return;
    const settled = previous.current.some(t => running(t) &&
      !turns.some(s => s.submissionId === t.submissionId && running(s)));
    if (scope && 'bookKey' in scope) {
      // The sync stream excludes note writes from this device. A sibling
      // tab needs the parent question before it can show its live preview.
      const arrived = turns.some(t => (running(t) || t.unread) &&
        !previous.current.some(s => s.submissionId === t.submissionId));
      if (arrived || settled) {
        void client.invalidateQueries({ queryKey: ['bookNotes', scope.bookKey] });
        void client.invalidateQueries({ queryKey: ['notes', 'all'] });
      }
    } else if (settled && scope && 'sessionId' in scope) {
      void client.invalidateQueries({ queryKey: ['aiSessions'] });
    }
    previous.current = turns;
  }, [query.data]);
  return { turns, query };
}

export function useMarkRead(turns: AiTurn[], visible: (turn: AiTurn) => boolean) {
  const client = useQueryClient();
  const pending = useRef(new Set<string>());
  useEffect(() => {
    const read = () => {
      if (document.visibilityState === 'hidden') return;
      for (const turn of turns) {
        const id = turn.submissionId;
        const receipt = id + '/' + turn.seq;
        if (!turn.unread || running(turn) || !visible(turn) || pending.current.has(receipt)) continue;
        pending.current.add(receipt);
        void api.readAiTurn(id, turn.seq).then(() => client.invalidateQueries({ queryKey: ['aiTurns'] }))
          .catch(() => pending.current.delete(receipt));
      }
    };
    read();
    document.addEventListener('visibilitychange', read);
    return () => document.removeEventListener('visibilitychange', read);
  });
}

// A panel owns only the preview. Neither switching panels nor navigating
// away may abort the write while cloud settings are being flushed.
export async function sendTurn(
  client: QueryClient,
  detached: AbortSignal,
  payload: Parameters<typeof api.streamAiChat>[0] & { submissionId: string },
  handlers: Parameters<typeof api.streamAiChat>[1],
) {
  const library = libraryStorageKey('aiTurns');
  const epoch = connectionEpoch();
  const current = () => libraryStorageKey('aiTurns') === library && epoch === connectionEpoch();
  const submissionId = payload.submissionId;
  const scope = visitKey();
  let receipt: AiAccepted | undefined;
  let finished = false;
  const refresh = () => {
    if (!current()) return;
    void client.invalidateQueries({ queryKey: ['aiTurns'] });
    if (payload.sessionId) void client.invalidateQueries({ queryKey: ['aiSessions'] });
    else {
      void client.invalidateQueries({ queryKey: ['bookNotes', payload.bookKey] });
      void client.invalidateQueries({ queryKey: ['notes', 'all'] });
    }
  };
  const announce = () => {
    if (!current() || !receipt || finished) return;
    // On leaving a panel, the matching server record is authoritative
    // even if the last visible SSE packet still said it was running.
    const accepted = receipt;
    void api.listAiTurns({ submissionId }).catch(() => undefined).then(result => {
      if (!current() || finished) return;
      const snapshot = result?.turns?.find(t => t.submissionId === submissionId);
      if (snapshot && !running(snapshot)) {
        refresh();
        return;
      }
      const questionId = payload.sessionWrite?.messages?.at(-1)?.id ?? payload.retryMessageId;
      const thoughtId = accepted.thoughtNote?.thoughtId ?? payload.thoughtWrite?.clientThoughtId;
      const link = payload.sessionId ? '/ai?' + new URLSearchParams({ session: payload.sessionId, message: questionId ?? '' })
        : '/notes?' + new URLSearchParams({ book: payload.bookKey!, thought: String(thoughtId ?? '') });
      window.setTimeout(() => {
        if (current() && !finished) notify('正在后台回答', {
          label: '查看', onClick: () => {
            if (!current()) return;
            if (snapshot) openTurn(snapshot);
            else window.dispatchEvent(new CustomEvent('anx:view-turn', { detail: link }));
          },
        });
      }, 0);
    });
  };
  detached.addEventListener('abort', announce, { once: true });
  const accept = (ack: AiAccepted) => {
    if (!current() || receipt || ack.submissionId !== payload.submissionId) return;
    receipt = ack;
    unconfirmed.delete(submissionId);
    handlers.onAccepted?.(ack);
    if (!detached.aborted) handlers.onStarted?.(ack.requestId);
    else announce();
    refresh();
  };
  try {
    let failure: unknown;
    try {
      await api.streamAiChat(payload, {
        ...handlers,
        onDispatch: () => {
          unconfirmed.set(submissionId, { scope, epoch });
          handlers.onDispatch?.();
        },
        onAccepted: accept,
        onStarted: undefined,
        onDone: answer => {
          finished = true;
          if (current()) handlers.onDone?.(answer);
        },
        onError: message => {
          finished = true;
          if (current()) handlers.onError?.(message);
        },
      });
    } catch (error) {
      if (error instanceof ApiError && error.status < 500) {
        unconfirmed.delete(submissionId);
        throw error;
      }
      if (!current() || (!receipt && !unconfirmed.has(submissionId))) throw error;
      failure = error;
    }
    if (!current() || finished && !failure) return;
    // A lost response is ambiguous even before the first event. Only read
    // by the original submission ID. Never reissue a generation POST.
    const snapshot = await api.listAiTurns({ submissionId: payload.submissionId }).catch(() => undefined);
    const turn = snapshot?.turns?.find(t => t.submissionId === payload.submissionId);
    if (!current()) return;
    if (turn) {
      finished = !running(turn);
      accept(turn);
      if (turn.error) handlers.onError?.(turn.error.message);
      return turn;
    }
    if (snapshot?.turns) unconfirmed.delete(submissionId);
    if (failure && !(failure instanceof TypeError)) throw failure;
    throw new Error('暂未确认发送结果，请重新连接后核对记录。');
  } finally {
    detached.removeEventListener('abort', announce);
    if (current() && receipt) refresh();
  }
}

export function openTurn(turn: AiTurn) {
  if (window.dispatchEvent(new CustomEvent('anx:reader-turn', { detail: turn, cancelable: true })))
    window.dispatchEvent(new CustomEvent('anx:view-turn', { detail: turnLink(turn) }));
}
