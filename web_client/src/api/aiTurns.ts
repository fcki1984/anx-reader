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

// The rail, reader and history can observe the same query. Track transitions
// once per cloud visit, never in browser storage or across account changes.
type Visit = {
  key: string;
  epoch: number;
  summary?: AiTurn[];
  watching: Map<string, 'attached' | 'detached' | 'observed' | 'finished'>;
  visible: Set<Set<string>>;
  reading: Set<string>;
  opening?: symbol;
};
const visits = new WeakMap<QueryClient, Visit>();
function sameVisit(visit: Visit) {
  return visit.key === visitKey() && visit.epoch === connectionEpoch();
}
function visitFor(client: QueryClient) {
  let visit = visits.get(client);
  if (!visit || !sameVisit(visit)) {
    visit = { key: visitKey(), epoch: connectionEpoch(), watching: new Map(), visible: new Set(), reading: new Set() };
    visits.set(client, visit);
  }
  return visit;
}

function refreshNotes(client: QueryClient, bookKey: string) {
  void client.invalidateQueries({ queryKey: ['bookNotes', bookKey] });
  void client.invalidateQueries({ queryKey: ['notes', 'all'] });
}

function notice(client: QueryClient, submissionId: string, message: string) {
  const visit = visitFor(client);
  notify(message, {
    label: '查看',
    onClick: () => { if (sameVisit(visit)) void viewTurn(client, submissionId); },
  });
}

// A book's quick picker can change the destination without navigating.
export function cancelTurnLookup(client: QueryClient) {
  const visit = visits.get(client);
  if (visit) visit.opening = undefined;
}

// Never use the branch captured while a regeneration was still running.
// A new click, navigation, or cloud visit supersedes a delayed lookup.
export async function viewTurn(client: QueryClient, submissionId: string) {
  const visit = visitFor(client);
  const opening = Symbol();
  visit.opening = opening;
  const url = window.location.href;
  const key = window.history.state?.key;
  const result = await api.listAiTurns({ submissionId }).catch(() => undefined);
  if (!sameVisit(visit) || visit.opening !== opening || url !== window.location.href || key !== window.history.state?.key) return;
  if (!result) {
    notice(client, submissionId, '暂时无法核对回复，请稍后再试。');
    return;
  }
  const turn = result.turns.find(t => t.submissionId === submissionId);
  if (!turn || !(turn.sessionId ? turnFocusId(turn) : turn.bookKey && turn.thoughtId)) {
    void client.invalidateQueries({ queryKey: ['aiTurns'] });
    notify('未找到这条回复，请核对最新记录。');
    return;
  }
  // An existing panel may still have the question or an earlier branch.
  if (turn.sessionId) void client.invalidateQueries({ queryKey: ['aiSessions'] });
  else refreshNotes(client, turn.bookKey!);
  void client.invalidateQueries({ queryKey: ['aiTurns'] });
  openTurn(turn);
}

function settled(client: QueryClient, submissionId: string, status: AiTurn['status']) {
  const visit = visitFor(client);
  const source = visit.watching.get(submissionId);
  if (!source || source === 'finished') return;
  visit.watching.set(submissionId, 'finished');
  if (source === 'attached' || [...visit.visible].some(ids => ids.has(submissionId))) return;
  const message = {
    done: '后台回答已完成', failed: '后台回答失败', interrupted: '后台回答中断', stopped: '后台回答已停止',
    running: '正在后台回答',
  }[status];
  notice(client, submissionId, message);
}

function syncSummary(client: QueryClient, turns: AiTurn[]) {
  const visit = visitFor(client);
  if (visit.summary === turns) return;
  const before = new Map(visit.summary?.map(t => [t.submissionId, t]));
  const after = new Map(turns.map(t => [t.submissionId, t]));
  const changed: AiTurn[] = [];
  for (const [id, turn] of after) {
    const previous = before.get(id);
    if (running(turn)) {
      if (!visit.watching.has(id)) visit.watching.set(id, 'observed');
    } else if (turn.unread) {
      // A quick reply from another panel can finish between two polls.
      // Initial history is available in the list without replaying notices.
      if (visit.summary && !previous && !visit.watching.has(id) && !unconfirmed.has(id))
        visit.watching.set(id, 'observed');
      settled(client, id, turn.status);
    }
    if (!previous || previous.status !== turn.status) changed.push(turn);
  }
  for (const [id, turn] of before) {
    if (after.has(id)) continue;
    if (running(turn)) changed.push(turn);
    const source = visit.watching.get(id);
    if (source === 'finished' || source === 'observed') visit.watching.delete(id);
  }
  visit.summary = turns;
  // This also covers a missed sync event while the detail panel was closed.
  if (changed.some(t => t.sessionId)) void client.invalidateQueries({ queryKey: ['aiSessions'] });
  const books = new Set(changed.flatMap(t => t.thoughtId && t.bookKey ? [t.bookKey] : []));
  for (const key of books) void client.invalidateQueries({ queryKey: ['bookNotes', key] });
  if (books.size) void client.invalidateQueries({ queryKey: ['notes', 'all'] });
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
  const previous = useRef<{ key: string; turns: AiTurn[] }>(undefined);
  useEffect(() => {
    if (scope || !query.isSuccess) return;
    const epoch = connectionEpoch();
    for (const [submissionId, pending] of unconfirmed) {
      if (pending.scope !== visitKey() || pending.epoch === epoch) continue;
      const previousEpoch = pending.epoch;
      pending.epoch = epoch;
      void api.listAiTurns({ submissionId }).then(data => {
        if (pending.scope !== visitKey() || epoch !== connectionEpoch()) return;
        unconfirmed.delete(submissionId);
        const turn = data.turns?.find(t => t.submissionId === submissionId);
        if (!turn) notify('未找到上次发送的记录，请核对草稿。');
        else notice(client, submissionId, '已找到上次发送的记录，请勿重复发送。');
      }).catch(() => {
        // A temporary lookup failure is not proof the write failed. The
        // next successful list refresh can retry the GET, never the POST.
        if (pending.epoch === epoch) pending.epoch = previousEpoch;
      });
    }
  }, [key, query.isSuccess, query.dataUpdatedAt]);
  const scopeKey = JSON.stringify([key, scope]);
  useEffect(() => {
    if (!query.isSuccess || !query.data?.turns || !enabled) return;
    if (!scope) return syncSummary(client, turns);
    const before = previous.current?.key === scopeKey ? previous.current.turns : [];
    const completed = before.some(t => running(t) &&
      !turns.some(s => s.submissionId === t.submissionId && running(s)));
    if ('bookKey' in scope) {
      // The sync stream excludes note writes from this device. A sibling
      // tab needs the parent question before it can show its live preview.
      const arrived = turns.some(t => (running(t) || t.unread) &&
        !before.some(s => s.submissionId === t.submissionId));
      if (arrived || completed) refreshNotes(client, scope.bookKey);
    } else if (completed && 'sessionId' in scope) {
      void client.invalidateQueries({ queryKey: ['aiSessions'] });
    }
    previous.current = { key: scopeKey, turns };
  }, [scopeKey, query.data, query.isSuccess, enabled]);
  return { turns, query };
}

export function useMarkRead(turns: AiTurn[], visible: (turn: AiTurn) => boolean, ready = true) {
  const client = useQueryClient();
  useEffect(() => {
    const visit = visitFor(client);
    const shown = new Set(turns.filter(t => (t.unread || running(t)) && visible(t)).map(t => t.submissionId));
    visit.visible.add(shown);
    const read = () => {
      if (!ready || !sameVisit(visit) || document.visibilityState === 'hidden') return;
      for (const turn of turns) {
        const id = turn.submissionId;
        const receipt = id + '/' + turn.seq;
        if (!turn.unread || running(turn) || !shown.has(id) || visit.reading.has(receipt)) continue;
        visit.reading.add(receipt);
        void api.readAiTurn(id, turn.seq).then(result => {
          if (!sameVisit(visit)) return;
          if (!result?.ok) {
            visit.reading.delete(receipt);
            return;
          }
          const prefix = ['aiTurns', libraryStorageKey('aiTurns')];
          for (const [key, data] of client.getQueriesData<{ turns: AiTurn[] }>({ queryKey: prefix })) {
            if (!data?.turns) continue;
            const matches = (t: AiTurn) => t.submissionId === id && t.seq === turn.seq && t.unread && !running(t);
            if (!data.turns.some(matches)) continue;
            client.setQueryData(key, { turns: key[2] === undefined
              ? data.turns.filter(t => !matches(t))
              : data.turns.map(t => matches(t) ? { ...t, unread: false } : t) });
          }
          void client.invalidateQueries({ queryKey: prefix });
        }).catch((error) => {
          if (sameVisit(visit) && error instanceof ApiError && error.code === 'turn_changed') {
            // The rejected sequence is obsolete. Do not retry the same POST
            // while a stale refresh is still delivering that receipt.
            void client.invalidateQueries({ queryKey: ['aiTurns'] });
          } else visit.reading.delete(receipt);
        });
      }
    };
    read();
    document.addEventListener('visibilitychange', read);
    return () => {
      visit.visible.delete(shown);
      document.removeEventListener('visibilitychange', read);
    };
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
  const visit = visitFor(client);
  const { epoch, key: scope } = visit;
  const current = () => sameVisit(visit);
  const submissionId = payload.submissionId;
  let receipt: AiAccepted | undefined;
  let finished = false;
  const refresh = () => {
    if (!current()) return;
    void client.invalidateQueries({ queryKey: ['aiTurns'] });
    if (payload.sessionId) void client.invalidateQueries({ queryKey: ['aiSessions'] });
    else if (payload.bookKey) refreshNotes(client, payload.bookKey);
  };
  const announce = () => {
    if (!current() || !receipt || finished || visit.watching.get(submissionId) === 'finished') return;
    visit.watching.set(submissionId, 'detached');
    // Leaving can race the last SSE packet. Consult the saved receipt, then
    // let the destination page mount its transient notification host.
    void api.listAiTurns({ submissionId }).catch(() => undefined).then(result => {
      if (!current() || finished || visit.watching.get(submissionId) !== 'detached') return;
      const snapshot = result?.turns?.find(t => t.submissionId === submissionId);
      if (snapshot && !running(snapshot)) {
        settled(client, submissionId, snapshot.status);
        refresh();
        return;
      }
      window.setTimeout(() => {
        if (current() && !finished && visit.watching.get(submissionId) === 'detached')
          notice(client, submissionId, '正在后台回答');
      }, 0);
    });
  };
  detached.addEventListener('abort', announce, { once: true });
  const accept = (ack: AiAccepted) => {
    if (!current() || receipt || ack.submissionId !== payload.submissionId) return;
    receipt = ack;
    visit.watching.set(submissionId, detached.aborted ? 'detached' : 'attached');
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
          if (current()) {
            settled(client, submissionId, answer.interruption ?? 'done');
            handlers.onDone?.(answer);
          }
        },
        onError: message => {
          finished = true;
          if (current()) {
            settled(client, submissionId, 'failed');
            handlers.onError?.(message);
          }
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
      if (finished) settled(client, submissionId, turn.status);
      if (turn.error) handlers.onError?.(turn.error.message);
      return turn;
    }
    if (snapshot?.turns) unconfirmed.delete(submissionId);
    if (failure && !(failure instanceof TypeError)) throw failure;
    throw new Error('暂未确认发送结果，请重新连接后核对记录。');
  } finally {
    detached.removeEventListener('abort', announce);
    if (current() && receipt) {
      if (!finished && visit.watching.get(submissionId) === 'attached') visit.watching.set(submissionId, 'observed');
      refresh();
    }
  }
}

export function openTurn(turn: AiTurn) {
  // Archived chats are intentionally absent from the in-book picker.
  if (turn.session?.archived || window.dispatchEvent(new CustomEvent('anx:reader-turn', { detail: turn, cancelable: true })))
    window.dispatchEvent(new CustomEvent('anx:view-turn', { detail: turnLink(turn) }));
}
