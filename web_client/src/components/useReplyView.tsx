import { useEffect, useRef, useState } from 'react';
import { libraryStorageKey } from '../api/client';
import { savedProgress } from '../api/aiTurns';
import type { AiChatMessage, AiSession, AiTurn } from '../api/types';
import type { Resend } from './TurnActions';
import { notify } from './Notifications';

// A retry uses the original question once. An edit replaces it only in the
// request path. Both operations preserve all other versions on the server.
export function promptPath(path: AiChatMessage[], next: AiChatMessage, resend?: Resend) {
  if (!resend) return [...path, next];
  const i = path.findIndex((m) => m.id === resend.source.id);
  if (i < 0) throw new Error('原问题已变化，请核对后继续。');
  return resend.retryMessageId ? path.slice(0, i + 1) : [...path.slice(0, i), next];
}

type Pending = {
  session: string;
  submissionId?: string;
  path: AiChatMessage[];
  previous?: Set<string>;
  revision?: number;
  final?: {
    usage?: AiChatMessage['usage'];
    memoryCount?: number;
    messageId?: string;
    text: string;
    revision?: number;
    citations: AiChatMessage['citations'];
    selection?: AiChatMessage['selection'];
    selections?: AiChatMessage['selections'];
    legacySelectionText?: string;
    interruption?: AiChatMessage['interruption'];
    model?: string;
  };
  partial?: string;
};

// Keep one row across the stream → saved transition. A delayed or failed GET
// must never replace received text with an earlier question-only transcript.
export function useReplyView() {
  const [record, setRecord] = useState<Pending>();
  const token = useRef<Pending | undefined>(undefined);
  const [verified, setVerified] = useState<string>();
  const [checking, setChecking] = useState(false);
  const scope = libraryStorageKey('chat');
  function clear() {
    token.current = undefined;
    setRecord(undefined);
    setVerified(undefined);
    setChecking(false);
  }
  useEffect(
    () => () => {
      token.current = undefined;
    },
    [],
  );
  function start(session: string, path: AiChatMessage[], previous: AiChatMessage[]) {
    const next = { session, path, previous: new Set(previous.map((m) => m.id)) };
    token.current = next;
    setRecord(next);
    setVerified(undefined);
    setChecking(false);
  }
  function update(patch: Partial<Pending>) {
    if (!token.current || scope !== libraryStorageKey('chat')) return;
    token.current = { ...token.current, ...patch };
    setRecord(token.current);
  }
  function matches(turn: Pending, saved?: AiSession) {
    return (
      saved?.id === turn.session &&
      !!saved.revision &&
      saved.revision >= (turn.final?.revision ?? turn.revision ?? 0) &&
      saved.messages.some((m) => m.id === (turn.final?.messageId ?? turn.path.at(-1)?.id))
    );
  }
  async function check(read: () => Promise<AiSession | undefined>) {
    const turn = token.current;
    if (!turn) return;
    if (!turn.revision) return clear();
    setChecking(true);
    const saved = await read().catch(() => undefined);
    if (turn !== token.current || scope !== libraryStorageKey('chat')) return;
    setChecking(false);
    if (!matches(turn, saved)) return;
    // Keep the preview until React has also rendered the matching cache entry.
    setVerified(turn.path.at(-1)?.id);
    setRecord({ ...turn });
  }
  // A tab may have been closed after saving the question but before receiving
  // a stream event. Only an explicit fresh read may make this row retryable.
  async function checkUnanswered(
    session: AiSession,
    path: AiChatMessage[],
    read: () => Promise<AiSession | undefined>,
  ) {
    if (checking || !session.revision) return;
    // A previous confirmed turn can still own the streaming row key. It
    // must not suppress verification of a new question from another device.
    setRecord(undefined);
    const turn = { session: session.id, revision: session.revision, path };
    token.current = turn;
    setChecking(true);
    const latest = await read().catch(() => undefined);
    if (turn !== token.current || scope !== libraryStorageKey('chat')) return;
    token.current = undefined;
    setChecking(false);
    if (matches(turn, latest) && !latest?.replying) setVerified(path.at(-1)?.id);
  }
  function render(
    saved: AiSession | undefined | null,
    path: AiChatMessage[],
    generating: boolean,
    stream: AiChatMessage,
    refresh: () => Promise<AiSession | undefined>,
    turns?: AiTurn[],
  ) {
    // A cached question from the PUT alone is never permission to retry.
    const checked = !!record && matches(record, saved ?? undefined);
    const settled = checked && !!verified && !saved?.replying;
    const preview = !record?.final?.messageId && (record?.final?.text || record?.partial)?.trim();
    const receipt = preview && settled && record?.submissionId ? turns?.find(t =>
      t.submissionId === record.submissionId && t.questionId === verified && t.status !== 'running') : undefined;
    const failed = preview && receipt && !receipt.messageId && receipt.status !== 'done' &&
      (!receipt.retryMessageId || path.some(m => m.id === receipt.retryMessageId)) &&
      (receipt.text?.trimStart().startsWith(preview) || savedProgress(preview, stream.toolSteps, receipt.toolSteps));
    // If the final event was lost, a renamed question or the old answer to
    // a regeneration is not proof that the streamed words reached storage.
    const recovered =
      preview && settled && (saved?.revision ?? 0) > (record?.revision ?? 0)
        ? path.find(
            (m, i) =>
              m.role === 'assistant' &&
              path[i - 1]?.id === verified &&
              !record?.previous?.has(m.id) &&
              (m.content.trimStart().startsWith(preview) ||
                (receipt?.messageId === m.id && savedProgress(preview, stream.toolSteps, m.toolSteps))),
          )
        : undefined;
    const confirmed = checked && (record?.final?.messageId || (settled && (!preview || recovered || failed)));
    const pending = record && (generating || checking || !confirmed) ? record : undefined;
    const final = pending?.final;
    const question = pending?.path.at(-1);
    // A provisional path can predate the server's acknowledgement. Only
    // this question in this conversation may supply the live citation.
    const accepted = pending && saved?.id === pending.session && question?.role === 'user'
      ? saved.messages.find((m) => m.id === question.id && m.role === 'user' && m.content === question.content)
      : undefined;
    const message = {
      ...stream,
      content: final?.text || pending?.partial || (final?.interruption ? '' : stream.content),
      citations: final?.citations?.length ? final.citations : stream.citations,
      selection: final?.selection ?? accepted?.selection ?? question?.selection ?? stream.selection,
      selections: final?.selections ?? accepted?.selections ?? question?.selections ?? stream.selections,
      legacySelectionText: final?.legacySelectionText,
      model: final?.model ?? stream.model,
      usage: final?.usage ?? stream.usage,
      memoryCount: final?.memoryCount ?? stream.memoryCount,
      interruption: final?.interruption,
    };
    const last = path.at(-1);
    const unanswered =
      !pending &&
      !generating &&
      !saved?.replying &&
      !saved?.readOnly &&
      saved?.revision &&
      last?.role === 'user' &&
      last.id !== verified;
    const waiting = !generating && (!!pending || !!saved?.replying || checking);
    const answerId = record?.final?.messageId ?? recovered?.id;
    return {
      rows: pending ? [...pending.path, message] : path,
      pendingSubmission: pending?.submissionId,
      // A failed retry can leave an older assistant answer last. Only this
      // turn's live or saved bubble can own the current receipt.
      errorSteps: record && !pending && !answerId ? stream.toolSteps : undefined,
      // Transition the same React row to the saved response, including when
      // the server replaced the provisional Markdown or added citations.
      rowKey: (id: string) => (answerId === id ? 'streaming' : id),
      waiting,
      retry:
        !pending && !saved?.replying && path.at(-1)?.role === 'user' && path.at(-1)?.id === verified
          ? verified
          : undefined,
      status:
        unanswered && saved ? (
          <button
            type="button"
            className="px-3 py-1 text-sm underline"
            disabled={checking}
            onClick={() => void checkUnanswered(saved, path, refresh)}
          >
            核对最后一条问题的回复
          </button>
        ) : waiting && !checking ? (
          <div className="px-3 py-1 text-sm" role="status">
            {saved?.replying
              ? '仍在生成回复。'
              : preview
                ? '这段回复尚未确认保存。返回记录前请先复制要保留的文字。'
                : '等待核对已保存的回复。'}
            <button
              type="button"
              className="ml-1 underline"
              disabled={checking}
              onClick={() => void (pending ? check(refresh) : refresh())}
            >
              重新核对
            </button>
            {preview && pending && (
              <button
                type="button"
                className="ml-1 underline"
                onClick={async () => {
                  try {
                    await navigator.clipboard.writeText(message.content);
                    notify('已复制回复片段。');
                  } catch {
                    notify('复制失败，请选中文字手动复制。');
                  }
                }}
              >
                复制片段
              </button>
            )}
            {preview && settled && (
              <button
                type="button"
                className="ml-1 underline"
                onClick={() => {
                  token.current = undefined;
                  setRecord(undefined);
                }}
              >
                返回已保存记录
              </button>
            )}
          </div>
        ) : null,
    };
  }
  return { start, update, check, clear, render };
}
