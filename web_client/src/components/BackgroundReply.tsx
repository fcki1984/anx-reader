import { running, turnAnswerId, turnFocusId, turnLabel, useAiTurns, useMarkRead } from '../api/aiTurns';
import type { AiChatMessage, AiSession, AiTurn } from '../api/types';
import { confirmRetry, type Resend } from './TurnActions';
import { ToolSteps } from './ToolSteps';

export type ReplyFailure = {
  submissionId: string;
  message: string;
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
  const error = receipt?.error?.message === local.message ? null : local.message;
  return {
    error: [error, local.hint].filter(Boolean).join(' ') || null,
    steps: receipt?.toolSteps?.length ? undefined : local.steps ?? steps,
  };
}

export function ReplyBadge({ turn }: { turn?: AiTurn }) {
  if (!turn) return null;
  const error = turn.status === 'failed' || turn.status === 'interrupted';
  return <span role="img" aria-label={turnLabel(turn)} title={turnLabel(turn)}
    className={'pointer-events-none absolute -right-1 -top-1 grid size-3.5 place-items-center rounded-full text-[10px] font-bold text-white ' +
      (error ? 'bg-red-600' : running(turn) ? 'bg-sky-600' : 'bg-emerald-600')}>
    {error ? '!' : running(turn) ? '…' : '•'}
  </span>;
}

export function TurnStatus({ turn, showSteps, retry, hasFullReply }: {
  turn: AiTurn;
  showSteps?: boolean;
  hasFullReply?: boolean;
  retry?: (readOnly: boolean) => void;
}) {
  const err = turn.error;
  const stage = err && ({
    search: '搜索服务', agent: '检索子代理', model: '主模型', tool: '工具', settings: '设置', session: '会话', server: '云服务',
  } as Record<string, string>)[err.stage];
  return <div className="mt-1 text-xs leading-relaxed text-[var(--anx-on-surface-variant)]">
    {err ? <details>
      <summary className="cursor-pointer">{[turnLabel(turn), stage, err.message].filter(Boolean).join(' · ')}</summary>
      <span>{[err.code, err.traceId && '排查编号 ' + err.traceId].filter(Boolean).join(' · ')}</span>
    </details> : <span>{turnLabel(turn)}</span>}
    {turn.status === 'interrupted' && !turn.messageId && turn.text && (
      <div className="my-1 whitespace-pre-wrap break-words text-sm text-[var(--anx-on-surface)]">
        <small className="block">中断前的部分回复</small>{turn.text}
      </div>
    )}
    {showSteps && <ToolSteps steps={turn.toolSteps} live={running(turn)} />}
    {retry && <span className="inline-flex gap-3 pl-2 text-[var(--anx-primary)]">
      {turn.canRetryReadOnly && <button type="button" className="min-h-8 underline" onClick={() => retry(true)}>
        {turn.toolSteps?.some(s => s.status === 'failed' && ['search_web','web_search'].includes(s.name)) ? '重新搜索' : '重查失败项'}
      </button>}
      {!hasFullReply && (turn.status !== 'done' || !turn.thoughtId) &&
        <button type="button" className="min-h-8 underline" onClick={() => retry(false)}>重新回答</button>}
    </span>}
  </div>;
}

export function useChatTurns(session: AiSession | null | undefined, path: AiChatMessage[], streaming: boolean, visible: boolean, fresh: boolean) {
  const { turns, query } = useAiTurns({ sessionId: session?.id ?? '' }, !!session?.id);
  const live = turns.find(running);
  const byId = new Map(path.map(m => [m.id, m]));
  const onPath = (turn: AiTurn) => {
    const answer = turnAnswerId(turn);
    return !!turn.questionId && byId.has(turn.questionId) && (!answer || byId.has(answer));
  };
  useMarkRead(turns, t => visible && onPath(t));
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
  function status(row: AiChatMessage, submit: (turn: Resend) => void, disabled: boolean) {
    const turn = turnFor(row);
    const question = row.role === 'user' ? row : turn?.questionId && byId.get(turn.questionId);
    if (!question || question.role !== 'user') return null;
    const missing = (question.images?.length ?? 0) > 1 || question.missingImage;
    const retry = (readOnly: boolean) => {
      const image = question.images?.length === 1;
      if (!confirmRetry(question, !!turn?.toolSteps?.length)) return;
      submit({ source: question, content: question.content, image,
        retryMessageId: turn?.messageId ?? turn?.retryMessageId ?? question.id,
        retryReadOnlyOf: readOnly ? turn?.submissionId : undefined });
    };
    const again = !disabled && !missing && ready && (!!turn && !!turnAnswerId(turn) || question.id === unanswered);
    if (!turn) return question.id === unanswered ? <div className="mt-1 text-xs">
      未找到已保存的回复
      {again && <button type="button" className="ml-2 min-h-8 underline" onClick={() => retry(false)}>重新回答</button>}
    </div> : null;
    return <TurnStatus turn={turn} showSteps={!turn.messageId && !running(turn)}
      retry={again && (turn.status !== 'done' || turn.canRetryReadOnly) ? retry : undefined} />;
  }
  return { live, liveHere, recovered, status, feedback, unanswered };
}
