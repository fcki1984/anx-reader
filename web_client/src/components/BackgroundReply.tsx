import { running, turnAnswerId, turnFocusId, turnLabel, useAiTurns, useMarkRead } from '../api/aiTurns';
import type { AiChatMessage, AiSession, AiTurn } from '../api/types';
import { confirmRetry, type Resend } from './TurnActions';
import { ToolSteps } from './ToolSteps';
import { ChatUsage } from './ChatUsage';

export type ReplyFailure = {
  submissionId: string;
  message: string;
  stopped?: boolean;
  hint?: string;
  steps?: AiTurn['toolSteps'];
};

// Keep the local SSE error until its own receipt is actually on screen.
// Another attempt can fail with exactly the same message.
export function replyFeedback(
  local: string | ReplyFailure | null,
  turns: AiTurn[],
  shown: (turn: AiTurn) => boolean,
  steps?: AiTurn['toolSteps'],
) {
  if (!local || typeof local === 'string') return { error: local };
  const receipt = turns.find(t => t.submissionId === local.submissionId && !running(t) && shown(t));
  const error = receipt?.error?.message === local.message || (local.stopped && receipt?.status === 'stopped')
    ? null : local.message;
  return {
    error: [error, local.hint].filter(Boolean).join(' ') || null,
    steps: receipt?.toolSteps?.length ? undefined : local.steps ?? steps,
  };
}

// Older servers marked some replies without an answer as done. Their saved
// assistant row now carries the interruption, even on a different device.
export function savedTurn(turn: AiTurn, reply?: Pick<AiChatMessage, 'interruption'>): AiTurn {
  return turn.status === 'done' && reply?.interruption ? { ...turn, status: reply.interruption } : turn;
}

export function failedTools(turn: AiTurn) {
  return turn.retryToolNames ?? turn.toolSteps?.filter(s => s.status === 'failed').map(s => s.name) ?? [];
}

// A retry can fail before the first tool runs (for example after another
// device revokes access). Show that error, but keep the last actionable
// receipt for this exact floor or answer. Never cross a newer result.
export function recheckReceipt(turn: AiTurn, turns: AiTurn[]) {
  const hasResult = (t: AiTurn) => running(t) || t.status === 'done' || t.messageId ||
    t.canRetryReadOnly || t.retryScopeIssue || t.toolSteps?.length;
  if (hasResult(turn)) return turn;
  const prior = turns.filter(t => turn.thoughtId
    ? t.thoughtId === turn.thoughtId && t.operationId === turn.operationId
    : t.sessionId === turn.sessionId && t.questionId === turn.questionId &&
      turnFocusId(t) === turnFocusId(turn) && turnAnswerId(t) === turnAnswerId(turn))
    .sort((a, b) => b.updatedAtMs - a.updatedAtMs).find(hasResult);
  return prior?.canRetryReadOnly || prior?.retryScopeIssue ? prior : turn;
}

export function ReplyBadge({ turn }: { turn?: AiTurn }) {
  if (!turn) return null;
  const error = turn.status === 'failed' || turn.status === 'interrupted';
  if (!error && !running(turn)) return <span role="img" aria-label={turnLabel(turn)} title={turnLabel(turn)}
    className="pointer-events-none absolute right-0 top-0 size-2 rounded-full bg-blue-500" />;
  return <span role="img" aria-label={turnLabel(turn)} title={turnLabel(turn)}
    className={'pointer-events-none absolute -right-1 -top-1 grid size-3.5 place-items-center rounded-full text-[10px] font-bold text-white ' +
      (error ? 'bg-red-600' : 'bg-sky-600')}>
    {error ? '!' : '…'}
  </span>;
}

export function TurnStatus({ turn, recheck = turn, showSteps, retry, retryFailedOnly }: {
  recheck?: AiTurn;
  turn: AiTurn;
  showSteps?: boolean;
  retryFailedOnly?: boolean;
  retry?: (readOnly: boolean) => void;
}) {
  const err = turn.error;
  const retryTools = recheck.canRetryReadOnly ? failedTools(recheck) : [];
  const webOnly = retryTools.length > 0 && retryTools.every(name => name === 'search_web' || name === 'web_search');
  const stage = err && ({
    search: '搜索服务', agent: '检索子代理', model: '主模型', tool: '工具', settings: '设置', session: '会话', server: '云服务',
  } as Record<string, string>)[err.stage];
  return <div className="mt-1 min-w-0 text-xs leading-relaxed text-[var(--anx-on-surface-variant)] [overflow-wrap:anywhere]">
    {showSteps && <ToolSteps steps={turn.toolSteps} live={running(turn)} />}
    {showSteps && !running(turn) && turn.status !== 'done' && !turn.messageId && turn.text && (
      <div className="my-1 whitespace-pre-wrap break-words text-sm text-[var(--anx-on-surface)]">
        <small className="block">中断前的部分回复</small>{turn.text}
      </div>
    )}
    {err ? <details>
      <summary className="cursor-pointer">{[turnLabel(turn), stage, err.message].filter(Boolean).join(' · ')}</summary>
      <span>{[err.code, err.traceId && '排查编号 ' + err.traceId].filter(Boolean).join(' · ')}</span>
    </details> : <span>{turnLabel(turn)}</span>}
    {turn.usage && !turn.messageId && <ChatUsage usage={turn.usage} />}
    {recheck.retryScopeIssue && <p>{recheck.retryScopeIssue === 'unavailable'
      ? '原查询中的书籍已删除、换版或缺少原件，无法按原范围重查。'
      : '无法核对原查询的书籍范围，请重新选书提问。'}</p>}
    {retry && <span className="inline-flex flex-wrap gap-x-3 pl-2 text-[var(--anx-primary)]">
      {recheck.canRetryReadOnly && !recheck.retryScopeIssue && <button type="button" className="min-h-8 underline" onClick={() => retry(true)}>
        {webOnly ? '重新搜索' : '重查失败项'}
      </button>}
      {!retryFailedOnly && (turn.status !== 'done' || !turn.thoughtId) &&
        <button type="button" className="min-h-8 underline" onClick={() => retry(false)}>重新回答</button>}
    </span>}
  </div>;
}

export function useSessionTurns(session?: AiSession | null) {
  return { session, ...useAiTurns({ sessionId: session?.id ?? '' }, !!session?.id) };
}

export function useChatTurns(
  { session, turns, query }: ReturnType<typeof useSessionTurns>,
  path: AiChatMessage[],
  streaming: boolean,
  visible: boolean,
  fresh: boolean,
  pendingSubmission?: string,
) {
  const live = turns.find(running);
  const byId = new Map(path.map(m => [m.id, m]));
  const onPath = (turn: AiTurn) => {
    const answer = turnAnswerId(turn);
    return !!turn.questionId && byId.has(turn.questionId) && (!answer || byId.has(answer));
  };
  // A cached branch or the streaming placeholder can precede the saved
  // answer. Only acknowledge the branch actually displayed after refresh.
  useMarkRead(turns, t => visible && onPath(t),
    fresh && !streaming && !pendingSubmission && query.isSuccess && query.isFetchedAfterMount && !query.isFetching);
  const liveHere = live && onPath(live);
  const liveIndex = live && path.findIndex(m => m.id === live.questionId);
  const recovering = live && liveHere && !streaming && liveIndex != null && liveIndex >= 0;
  const recovered: AiChatMessage[] | undefined = recovering ? [
    ...path.slice(0, liveIndex + 1),
    { id: 'streaming', role: 'assistant', content: live.text || (live.toolSteps?.length ? '' : '正在生成回复…'),
      toolSteps: live.toolSteps, citations: live.citations },
  ] : undefined;
  const last = path.at(-1);
  const ready = fresh && query.isSuccess && query.isFetchedAfterMount && !query.isFetching && !session?.replying &&
    !streaming && !live && !!session?.revision && !session.readOnly;
  const unanswered = ready && last?.role === 'user' && last.id;
  function turnFor(row: AiChatMessage) {
    const attempts = turns.filter(t => turnFocusId(t) === row.id && onPath(t));
    return attempts.find(running) ?? attempts.sort((a, b) => b.updatedAtMs - a.updatedAtMs)[0];
  }
  function feedback(local: string | ReplyFailure | null, rows: AiChatMessage[], steps?: AiTurn['toolSteps']) {
    return replyFeedback(local, turns, turn => {
      const row = rows.find(m => m.id !== 'streaming' && m.id === turnFocusId(turn));
      return !!row && turnFor(row) === turn;
    }, steps);
  }
  function status(row: AiChatMessage, submit: (turn: Resend) => void, {
    disabled, bookTitle, scopeIssue,
  }: { disabled: boolean; bookTitle?: string; scopeIssue: boolean }) {
    const attempt = turnFor(row);
    const turn = attempt && savedTurn(attempt, attempt.messageId ? byId.get(attempt.messageId) : undefined);
    const question = row.role === 'user' ? row : turn?.questionId && byId.get(turn.questionId);
    if (!question || question.role !== 'user') return null;
    const recheck = turn && recheckReceipt(turn, turns);
    const missing = (question.images?.length ?? 0) > 1 || question.missingImage;
    const retry = (readOnly: boolean) => {
      const image = question.images?.length === 1;
      const source = readOnly ? recheck : turn;
      const retryScope = readOnly ? source?.retryScope : undefined;
      const originalRange = retryScope && (retryScope.library ? '整个书库' : [
        session?.bookKey && (bookTitle ? '《' + bookTitle + '》' : '本书'),
        ...retryScope.otherBooks.map(book => '《' + book.title + '》'),
      ].filter(Boolean).join('、'));
      const steps = source?.toolSteps?.length ? source.toolSteps : source?.messageId ? byId.get(source.messageId)?.toolSteps : undefined;
      if (!confirmRetry(question, steps, originalRange)) return;
      submit({ source: question, content: question.content, image,
        retryMessageId: source?.messageId ?? source?.retryMessageId ?? question.id,
        retryScope,
        retryToolNames: readOnly ? source?.retryToolNames : undefined,
        retryReadOnlyOf: readOnly ? source?.submissionId : undefined });
    };
    // A book panel may open a library chat, and the AI page may open a
    // current-chapter chat. Only an exact saved retry can supply its own range.
    const hasRange = !scopeIssue || (recheck?.canRetryReadOnly && recheck.retryScope && !recheck.retryScopeIssue);
    const again = hasRange && !disabled && !missing && ready && (!!turn && !!turnAnswerId(turn) || question.id === unanswered);
    if (!turn) return question.id === unanswered ? <div className="mt-1 text-xs">
      未找到已保存的回复
      {again && <button type="button" className="ml-2 min-h-8 underline" onClick={() => retry(false)}>重新回答</button>}
    </div> : null;
    if (turn.status === 'done' && turn.messageId && byId.get(turn.messageId)?.role === 'assistant' &&
        !turn.unread && !turn.error && !recheck?.canRetryReadOnly && !recheck?.retryScopeIssue &&
        !failedTools(turn).length) return null;
    return <TurnStatus turn={turn} recheck={recheck} retryFailedOnly={scopeIssue}
      showSteps={!turn.messageId && !running(turn) && turn.submissionId !== pendingSubmission}
      retry={again && (turn.status !== 'done' || recheck?.canRetryReadOnly) ? retry : undefined} />;
  }
  return { live, liveHere, recovered, status, feedback, unanswered };
}
