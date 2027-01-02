import { running, savedProgress, sendTurn, useAiTurns, useMarkRead } from '../api/aiTurns';
import { failedTools, recheckReceipt, replyFeedback, savedTurn, TurnStatus, type ReplyFailure } from '../components/BackgroundReply';
import type { AiTurn } from '../api/types';
import { ThoughtUndoHost } from '../components/ReadingSyncStatus';
import { focusMessage } from './focusMessage';
import './thoughts.css';
import { MarkSwatches } from './MarkSwatches';
import { isIndependentNote } from './locators';
import { PassagePicker, ThoughtReference, type OpenReference } from './ThoughtReference';
import { parseReference } from './noteReference';
import { MessageInput } from '../components/MessageInput';
import { ReadingMarkdown } from '../components/ReadingMarkdown';
import { passageMessages } from '../api/threads';
import { api, ApiError, outbox, libraryStorageKey } from '../api/client';
import { conversationTools } from '../api/conversationTools';
import { notifyNoteReceipt, operationId as newId } from '../api/readingOutbox';
import { ToolSteps } from '../components/ToolSteps';
import { cloudAvailable, connectionEpoch } from '../api/cloudConnection';
import { sceneEnabled, sceneOff, useSceneEnabled } from '../api/scenePermissions';
import { useQueryClient } from '@tanstack/react-query';
import { ThoughtTools, useToolPermissions } from '../components/ToolPermissions';
import { useAnnotationDraft } from './AnnotationDrafts';
import { useTextDraft } from '../api/useReadingDraft';
import React, { useLayoutEffect, useMemo, useRef, useState } from 'react';
import { AlertTriangle, ArrowUp, BookOpen, Edit3, Ellipsis, NotebookText, Sparkles, Trash2, UserRound, X } from 'lucide-react';
import type { CloudNote, ToolReceipt } from '../api/types';

interface LiveReply {
  parent: CloudNote;
  submissionId: string;
  text: string;
  steps?: ToolReceipt[];
  requestId?: string;
  stopping?: boolean;
  unconfirmed?: boolean;
  saved?: CloudNote;
  previous?: Set<string>;
}

export const invitesAi = (text: string) => /(^|\s)@ai(?![a-z0-9_.-])/i.test(text);

interface ThoughtThreadPanelProps {
  bookKey: string;
  version: string;
  fileSha256?: string;
  bookTitle?: string;
  onNotes?: () => void;
  onStage?: () => void;
  legacyDraftId?: string;
  focusNoteKey?: string;
  focusThought?: string;
  anchorCfi: string;
  anchorQuote: string;
  chapterTitle: string;
  notes: CloudNote[];
  onClose: () => void;
  onJumpToCfi: (cfi: string) => void;
  onOpenReference?: OpenReference;
  onRecolorMark?: (note: CloudNote, color: string) => Promise<void>;
  onUpdateThought: (noteKey: string, readerNote: string, serverSeq: number, referenceJson?: string | null) => Promise<void>;
  onDeleteThought: (noteKey: string, serverSeq: number) => Promise<void>;
  onResolveConflict: (noteKey: string, text: string | null, serverSeq: number) => Promise<void>;
}

export function ThoughtThreadPanel({
  bookKey,
  version,
  fileSha256,
  bookTitle,
  onNotes,
  onStage,
  legacyDraftId = '',
  focusNoteKey,
  focusThought,
  anchorCfi,
  anchorQuote: quote,
  chapterTitle: chapter,
  notes,
  onClose,
  onJumpToCfi,
  onOpenReference,
  onRecolorMark,
  onUpdateThought,
  onDeleteThought,
  onResolveConflict,
}: ThoughtThreadPanelProps) {
  const undoHost = React.useContext(ThoughtUndoHost);
  const [draftId, setDraftId] = useState(legacyDraftId);
  const [menu, setMenu] = useState<CloudNote>();
  const [confirming, setConfirming] = useState(false);
  const [highlight, setHighlight] = useState('');
  const inputRef = useRef<HTMLFormElement>(null);
  const scrollAfterSend = useRef('');
  const [fields, changeDraft, clearSubmitted] = useAnnotationDraft(
    bookKey, version, 'thought', anchorCfi, { quote, chapter, text: '' }, draftId,
  );
  const { text: draft, quote: anchorQuote, chapter: chapterTitle } = fields;
  const [picking, setPicking] = useState(false);
  const attached = parseReference(fields.referenceJson);
  const setDraft = (text: string) => changeDraft({ text });
  const [editing, setEditing] = useState<CloudNote | null>(null);
  const [editDraft, setEditDraft] = useTextDraft(
    editing?.readerNote ?? '',
    'edit',
    bookKey,
    editing?.noteKey ?? '',
    String(editing?.serverSeq),
  );
  const [editSource, changeEditSource] = useTextDraft(
    editing?.referenceJson ?? '', 'edit-reference', bookKey, version,
    editing?.noteKey ?? '', String(editing?.serverSeq),
  );
  const [editingSource, setEditingSource] = useState(false);
  const editPassage = parseReference(editSource);
  const queryClient = useQueryClient();
  const permissions = useToolPermissions('', { book: true, thought: true });
  const { options, setOptions } = permissions;
  // A local adjustment belongs to just this invitation, including its passage.
  const inviting = invitesAi(draft);
  useLayoutEffect(() => {
    setOptions({});
  }, [bookKey, version, anchorCfi, draftId, inviting]);
  const [status, setStatus] = useState<string | ReplyFailure>('');
  const [busy, setBusy] = useState(false);
  const [stream, setStream] = useState<LiveReply>();
  const detached = useRef<AbortController | null>(null);
  useLayoutEffect(() => () => detached.current?.abort(), []);
  const { turns, query: turnQuery } = useAiTurns({ bookKey, cfi: anchorCfi });
  const [stopping, setStopping] = useState(new Set<string>());
  const threadNotes = useMemo(() => passageMessages(notes, bookKey, anchorCfi), [notes, anchorCfi, bookKey]);
  // A transient reply only belongs to the exact acknowledged version of
  // its parent. A cloud refresh may already include the final answer.
  const parent = stream?.parent;
  const currentParent = parent && threadNotes.some(
    (n) => n.noteKey === parent.noteKey && n.serverSeq === parent.serverSeq && !n.pendingId,
  );
  const hasReply = parent?.thoughtId && threadNotes.some((n) =>
    n.isAiThought && n.replyTo === parent.thoughtId && (stream?.saved
      ? n.noteKey === stream.saved.noteKey
      : !stream?.previous?.has(n.noteKey)));
  const recoveredFailure = stream?.unconfirmed && turns.some(turn =>
    turn.submissionId === stream.submissionId && !running(turn) && !turn.messageId &&
    turn.status !== 'done' && (!stream.text || turn.text?.startsWith(stream.text) ||
      savedProgress(stream.text, stream.steps, turn.toolSteps)));
  // Query notifications can land on either side of the final SSE packet.
  // Bridge that gap using the confirmed answer, with the same disclosure key.
  useLayoutEffect(() => {
    if (stream && (hasReply || recoveredFailure || (!busy && !currentParent))) {
      if (stream.unconfirmed) setStatus('');
      setStream(undefined);
    }
  }, [busy, stream, hasReply, currentParent, recoveredFailure]);
  // Each question owns its own task, even when two devices are writing
  // replies at the same passage. Keep the local SSE preview until a snapshot
  // has taken over, without hiding any previously saved sibling replies.
  const { rows, previews } = useMemo(() => {
    const previews = new Map<string, LiveReply>();
    for (const turn of turns) {
      if (!running(turn) || !turn.thoughtId) continue;
      const note = threadNotes.find(n => n.thoughtId === turn.thoughtId && !n.pendingId && !n.isAiThought);
      if (!note || (note.noteKey === parent?.noteKey && !stream?.unconfirmed)) continue;
      previews.set('stream:' + note.noteKey, {
        parent: note, submissionId: turn.submissionId, text: turn.text ?? '', steps: turn.toolSteps,
        requestId: turn.canStop ? turn.requestId : undefined, stopping: stopping.has(turn.requestId),
      });
    }
    const notes = [...threadNotes];
    if (stream && parent?.thoughtId && currentParent && !hasReply) {
      const key = 'stream:' + parent.noteKey;
      if (stream.saved) notes.push(stream.saved);
      else if (!previews.has(key)) previews.set(key, stream);
    }
    for (const [pendingId, preview] of previews) {
      notes.push({
        ...preview.parent, noteKey: pendingId, pendingId, thoughtId: null,
        replyTo: preview.parent.thoughtId, isAiThought: true, referenceJson: null, readerNote: '',
      });
    }
    return { rows: notes, previews };
  }, [threadNotes, parent, currentParent, hasReply, stream, turns, stopping]);
  const replyKeys = new Set<string>();
  const list = useRef<HTMLDivElement>(null);
  const inline = useSceneEnabled('inline');
  useMarkRead(turns, t => rows.some(note => note.thoughtId === (t.messageId || t.thoughtId)),
    turnQuery.isSuccess && turnQuery.isFetchedAfterMount && !turnQuery.isFetching);
  const focused = useRef('');
  useLayoutEffect(() => {
    const target = focusNoteKey || focusThought;
    if (!target) { focused.current = ''; return; }
    if (!list.current || focused.current === target) return;
    const match = rows.find(n => focusNoteKey ? n.noteKey === target : n.thoughtId === target);
    if (!match) return;
    focused.current = target;
    setHighlight(match.noteKey);
    focusMessage(list.current, match.noteKey);
  }, [focusNoteKey, focusThought, rows]);
  useLayoutEffect(() => {
    const el = list.current;
    if (!el || !scrollAfterSend.current || !rows.some(n => n.noteKey === scrollAfterSend.current)) return;
    scrollAfterSend.current = '';
    el.scrollTop = el.scrollHeight;
  }, [rows, busy]);
  useLayoutEffect(() => {
    if (editing) list.current?.querySelector<HTMLTextAreaElement>('[data-edit-message] textarea')?.focus();
  }, [editing]);
  function finishEditing(note: CloudNote) {
    // An earlier undo window can expire while editing a different message.
    setEditing(current => current === note ? null : current);
    setMenu(current => current === note ? undefined : current);
  }
  function closeMenu() {
    setMenu(undefined);
    setConfirming(false);
    setEditingSource(false);
    setEditing(null);
  }

  const revealed = useRef<string | null>(null);
  useLayoutEffect(() => {
    const el = list.current;
    const live = el && [...el.querySelectorAll<HTMLElement>('[data-live-reply]')].find(row =>
      row.dataset.threadNote === 'stream:' + parent?.noteKey);
    if (!el || !live || !parent || revealed.current === parent.noteKey) return;
    revealed.current = parent.noteKey;
    const box = el.getBoundingClientRect();
    const row = live.getBoundingClientRect();
    if (row.bottom > box.bottom) el.scrollTop += row.bottom - box.bottom;
    else if (row.top < box.top) el.scrollTop += row.top - box.top;
  }, [rows, parent]);

  async function stopReply(id: string) {
    setStopping(ids => new Set(ids).add(id));
    setStream((s) => s?.requestId === id ? { ...s, stopping: true } : s);
    try {
      // Keep reading until the server confirms the exact saved partial reply.
      await api.stopReply(id);
    } catch (error) {
      if (error instanceof ApiError && error.code === 'reply_finished') return;
      setStream((s) => s?.requestId === id ? { ...s, stopping: false } : s);
      setStopping(ids => { const next = new Set(ids); next.delete(id); return next; });
      if (activeRequest.current === id || turns.some(t => t.requestId === id)) setStatus('未能确认停止，请检查连接后重试。');
    }
  }

  const activeRequest = useRef('');
  const submitting = useRef(false);
  const submit = async (retry?: { turn: AiTurn; note: CloudNote; readOnly: boolean; askAgain?: boolean }) => {
    const text = retry ? retry.note.readerNote ?? '' : draft;
    if (!text.trim() || /^\s*@ai\s*$/i.test(text) || busy || submitting.current) return;
    if (retry && turns.some(t => running(t) && t.thoughtId === retry.note.thoughtId)) return;
    let turnOptions = options;
    if (retry) {
      const prepared = permissions.thoughtRetry(retry.readOnly ? failedTools(retry.turn) : undefined);
      if (!prepared) return setStatus('无法确认失败项所需的工具，或工具已在云库禁用。请核对权限后重试。');
      const names = prepared.labels.join('、');
      const access = retry.readOnly ? '仅本次允许使用' + names + '，重查原问题的失败项。'
        : names ? '按 @AI 常用设置允许使用' + names + '。' : '本次不调用工具。';
      const notice = retry.askAgain ? '将保留原回复，再次请求 AI 服务并追加一条消息，可能产生费用。' : '';
      if (!confirm(notice + 'AI 将重新阅读此处的选文和讨论。' + access + '继续吗？')) return;
      turnOptions = prepared.options;
    }
    const panel = new AbortController();
    detached.current = panel;
    submitting.current = true;
    setBusy(true);
    setStatus('');
    const library = libraryStorageKey('thought');
    const epoch = connectionEpoch();
    const current = () => cloudAvailable() && connectionEpoch() === epoch && libraryStorageKey('thought') === library;
    const invited = invitesAi(text) && inline && sceneEnabled('inline');
    const refresh = () => {
      void queryClient.invalidateQueries({ queryKey: ['bookNotes', bookKey] });
      void queryClient.invalidateQueries({ queryKey: ['notes', 'all'] });
    };
    let posted = false;
    let confirmed: CloudNote | undefined;
    let received = false;
    let finished = false;
    let saved: CloudNote | undefined;
    let latestSteps: ToolReceipt[] | undefined;
    let outcome: string | ReplyFailure = '想法已保存。暂未收到回复，可再次 @AI。';
    try {
      const body = {
        fileSha256, type: 'thought', color: '66CCFF', cfi: anchorCfi, content: anchorQuote,
        chapter: chapterTitle, readerNote: text, referenceJson: fields.referenceJson,
      };
      const savedQuestion = () => {
        posted = true;
        if (retry) return;
        clearSubmitted();
        setDraftId('');
        setHighlight('');
        if (confirmed) scrollAfterSend.current = confirmed.noteKey;
      };
      if (!invited) {
        if (retry) return setStatus(sceneOff('inline'));
        await outbox.saveWithId({ kind: 'notes', key: bookKey, body }, note => { confirmed = note; });
        if (!current()) return;
        savedQuestion();
        if (invitesAi(text)) setStatus('已记录想法。' + sceneOff('inline'));
        return;
      }
      setStatus('正在发送…');
      const operationId = retry?.turn.operationId ?? newId();
      const thoughtWrite = retry ? undefined : { ...body, clientThoughtId: newId() };
      const config = turnOptions.searchBook
        ? await queryClient.fetchQuery({
            queryKey: ['servicesConfig'], queryFn: () => api.getServicesConfig(),
          })
        : undefined;
      if (!current()) return;
      const tools = conversationTools(turnOptions, config, { bookKey, scope: 'thought' });
      if (typeof tools === 'string') throw Error(tools);
      try {
        await outbox.flushThoughts(bookKey, anchorCfi);
      } catch {
        if (current()) setStatus('有消息尚未确认保存，本次未邀请 AI。请核对后重试。');
        return;
      }
      if (!current() || panel.signal.aborted) return;
      const submissionId = newId();
      const recovered = await sendTurn(queryClient, panel.signal,
        {
          submissionId,
          thoughtWrite,
          retryReadOnlyOf: retry?.readOnly ? retry.turn.submissionId : undefined,
          bookKey,
          scope: 'thought',
          thought: { operationId, cfi: anchorCfi, askAgainOf: retry?.askAgain ? retry.turn.submissionId : undefined },
          messages: [{ role: 'user', content: text }],
          ...tools,
          fileSha256,
          utcOffsetMinutes: -new Date().getTimezoneOffset(),
        },
        {
          onAccepted: ({ thoughtNote }) => {
            if (!current()) return;
            confirmed = thoughtNote ?? retry?.note;
            savedQuestion();
            if (!retry) setOptions({});
            setStatus('');
            if (confirmed) setStream({
              parent: confirmed, submissionId, text: '', previous: new Set(threadNotes.map(n => n.noteKey)),
            });
            refresh();
          },
          onStarted: (requestId) => {
            if (!current()) return;
            activeRequest.current = requestId;
            setStream((s) => s && { ...s, requestId });
          },
          onToolSteps: (steps, resetText) => {
            if (!current()) return;
            latestSteps = steps;
            if (resetText) received = false;
            setStream((s) => s && { ...s, steps, text: resetText ? '' : s.text });
          },
          onDelta: (chunk) => {
            if (!current() || !chunk) return;
            received ||= !!chunk.trim();
            setStream((s) => s && { ...s, text: s.text + chunk });
          },
          onDone: ({ thoughtReply, text, interruption }) => {
            if (!current()) return;
            finished = true;
            if (
              thoughtReply?.isAiThought && thoughtReply.noteKey && !thoughtReply.isDeleted &&
              Number.isFinite(thoughtReply.serverSeq) && thoughtReply.readerNote === text &&
              thoughtReply.bookKey === bookKey && thoughtReply.cfi === anchorCfi &&
              confirmed?.thoughtId && thoughtReply.replyTo === confirmed.thoughtId
            ) {
              // A newer cloud snapshot may have already edited or deleted
              // the reply before this last packet reached the browser.
              const newer = [['notes', 'all'], ['bookNotes', bookKey]].some(
                (key) => (queryClient.getQueryData<{ latestSeq: number }>(key)?.latestSeq ?? 0) > thoughtReply.serverSeq,
              );
              if (!newer) {
                saved = thoughtReply;
                notifyNoteReceipt({ kind: 'notes', key: bookKey }, saved);
              }
            }
            if (text) outcome = '';
            else if (interruption === 'stopped') outcome = {
              submissionId, message: '已停止，尚未生成回复正文。', stopped: true, steps: latestSteps,
            };
          },
          onError: (message) => {
            if (!current()) return;
            finished = true;
            outcome = { submissionId, message, steps: latestSteps };
          },
        },
      );
      if (!current()) return;
      if (recovered) finished = true;
      setStatus(recovered && !recovered.error ? '' : outcome);
    } catch (e) {
      if (!current()) return;
      setStatus(
        posted
          ? '已记录想法。' + (e instanceof Error ? e.message : '请检查模型配置。')
          : e instanceof Error ? e.message + (retry ? '' : ' 文字留在输入框。') : '未能保存，文字留在输入框。',
      );
    } finally {
      activeRequest.current = '';
      if (current() && saved) {
        setStream((s) => s && { ...s, requestId: undefined, saved });
      } else if (current() && (received || latestSteps?.length) && !finished) {
        // A broken browser connection is not a second write. Preserve the
        // visible text until the authoritative cloud row replaces it.
        setStream((s) => s && { ...s, requestId: undefined, unconfirmed: true });
        setStatus('回复连接中断，请核对云端记录。');
      } else {
        setStream(undefined);
      }
      if (posted && current()) refresh();
      submitting.current = false;
      setBusy(false);
    }
  };

  function turnFor(note: CloudNote) {
    if (!note.thoughtId || note.isAiThought || editing?.noteKey === note.noteKey) return;
    const attempts = turns.filter(t => t.thoughtId === note.thoughtId).sort((a, b) => b.updatedAtMs - a.updatedAtMs);
    return attempts.find(running) ?? attempts[0];
  }
  function canAskAgain(turn: AiTurn) {
    if (turn.canRetryReadOnly) return false;
    // A previous attempt may have failed before it produced another reply.
    const completed = turn.status === 'done' ? turn : turns
      .filter(t => t.thoughtId === turn.thoughtId && t.status === 'done')
      .sort((a, b) => b.updatedAtMs - a.updatedAtMs)[0];
    if (!completed?.messageId || completed.operationId !== turn.operationId || completed.canRetryReadOnly) return false;
    const saved = threadNotes.find(n => n.isAiThought && n.replyTo === turn.thoughtId &&
      n.thoughtId === completed.messageId && !n.interruption && !n.pendingId && !n.hasConflict);
    return saved?.toolSteps?.some(step => step.status === 'skipped' || step.status === 'failed');
  }
  const feedback = replyFeedback(status, turns, turn => rows.some(note =>
    note.thoughtId === turn.thoughtId && turnFor(note) === turn));

  return (
    <div className="anx-thought-panel flex h-full min-h-0 flex-col" onKeyDown={event => {
      if (event.nativeEvent.isComposing || event.keyCode === 229) return;
      if (event.key === 'Escape' && (menu || editing) && !editingSource && !picking) {
        event.preventDefault();
        event.stopPropagation();
        closeMenu();
      }
      if (event.key === 'Enter' && (event.ctrlKey || event.metaKey) && event.target instanceof HTMLTextAreaElement) {
        event.preventDefault();
        if (event.repeat) return;
        const editor = event.target.closest('[data-edit-message]');
        if (editor) editor.querySelector<HTMLButtonElement>('[data-save-message]')?.click();
        else if (event.target.form === inputRef.current) inputRef.current?.requestSubmit();
      }
    }}>
      <div
        data-reader-grip
        className="anx-thought-heading flex items-center justify-between border-b px-4 py-3"
        style={{ borderColor: 'var(--anx-outline-variant)' }}
      >
        <span className="mr-auto text-base font-semibold">想法与批注 ({threadNotes.length})</span>
        {onStage && <button type="button" className="min-h-9 px-1 text-[13px] text-[var(--anx-primary)]"
          onClick={onStage}>暂存为出处</button>}
        {onNotes && <button className="flex min-h-9 items-center gap-1 px-2 text-sm text-[var(--anx-primary)]"
          type="button" onClick={onNotes}><NotebookText size={16}/>笔记</button>}
        <button
          onClick={onClose}
          className="flex h-9 w-9 items-center justify-center rounded-full hover:opacity-80"
          aria-label="关闭想法面板"
        >
          <X size={18} />
        </button>
      </div>

      {/* Original quoted passage */}
      {anchorQuote && (
        <button
          type="button"
          disabled={isIndependentNote(anchorCfi)}
          onClick={() => onJumpToCfi(anchorCfi)}
          className="anx-thought-quote flex max-h-[20dvh] shrink-0 flex-col-reverse border-b border-[var(--anx-outline-variant)] px-4 py-3 text-left"
        >
          <span className="block overflow-y-auto whitespace-pre-wrap border-l-2 border-[var(--anx-primary)] pl-3 leading-relaxed">{anchorQuote}</span>
          <span className="mb-1.5 flex max-w-full shrink-0 items-center gap-1 text-[13px] text-[var(--anx-primary)]">
            <BookOpen size={15} className="shrink-0" />
            <span className="truncate">{[bookTitle && '《' + bookTitle + '》', chapterTitle,
              isIndependentNote(anchorCfi) ? '独立读书笔记' : !chapterTitle && '点击回看原文'].filter(Boolean).join(' · ')}</span>
          </span>
        </button>
      )}

      {/* Thread list */}
      <div
        ref={list}
        className="anx-thought-flow min-h-0 flex-1 overflow-y-auto overscroll-contain [overflow-anchor:none]"
      >
        {onOpenReference &&
          notes
            .filter(
              (n) =>
                n.bookKey === bookKey &&
                n.cfi === anchorCfi &&
                !n.isDeleted &&
                (n.type === 'highlight' || n.type === 'underline'),
            )
            .map((n) => (
              <div className="flex shrink-0 items-center overflow-x-auto text-sm" key={n.noteKey}>
                <button
                  type="button"
                  className="min-h-12 shrink-0 px-1"
                  onClick={() =>
                    void onDeleteThought(n.noteKey, n.serverSeq).catch(() => setStatus('未能确认移除标注，请核对云端笔记。'))
                  }
                >
                  移除{n.type === 'highlight' ? '高亮' : '划线'}{n.readerNote?.trim() ? '，保留手记为想法' : ''}
                </button>
                {onRecolorMark && (
                  <MarkSwatches
                    label={n.type === 'highlight' ? '高亮改色' : '划线改色'}
                    color={n.color}
                    onPick={(color) =>
                      void onRecolorMark(n, color).catch(() => setStatus('修改标注颜色失败。'))
                    }
                  />
                )}
              </div>
            ))}

        {threadNotes.length === 0 ? (
          <div
            className="rounded-xl border border-dashed p-6 text-center text-[14px]"
            style={{
              borderColor: 'var(--anx-outline-variant)',
              color: 'var(--anx-on-surface-variant)',
            }}
          >
            这段还没有想法，写下第一条思考吧。
          </div>
        ) : (
          rows.map((note, index) => {
            const active = menu?.noteKey === note.noteKey;
            const created = note.createTimeIso || note.updateTimeIso;
            const time = new Date(created);
            const attempt = turnFor(note);
            const answer = attempt?.messageId ? threadNotes.find(n =>
              n.isAiThought && n.replyTo === note.thoughtId && n.thoughtId === attempt.messageId) : undefined;
            const turn = attempt && savedTurn(attempt, answer);
            const recheck = turn && recheckReceipt(turn, turns);
            const reference = parseReference(note.referenceJson);
            const isEditing = editing?.noteKey === note.noteKey && !note.pendingId;
            const preview = previews.get(note.noteKey);
            // Keep disclosure state through the transition from preview to
            // cloud row. Imported discussions may have several AI siblings.
            const slot = note.isAiThought && note.replyTo && !replyKeys.has(note.replyTo) ? note.replyTo : '';
            if (slot) replyKeys.add(slot);
            return (
              <div
                key={slot ? 'ai:' + slot : note.noteKey}
                data-live-reply={preview ? '' : undefined}
                tabIndex={-1}
                data-thread-note={note.noteKey}
                data-ai={note.isAiThought || undefined}
                data-selected={highlight === note.noteKey || undefined}
                className="anx-thought-message"
              >
                <div className="anx-thought-mark" aria-hidden="true">
                  {note.isAiThought ? <Sparkles size={16}/> : <UserRound size={16}/>}
                </div>
                <div className="min-w-0">
                  <div className="flex min-h-9 flex-wrap items-center gap-x-2 text-[13px]">
                    <span className="font-semibold">{note.isAiThought ? 'AI' : '我'}</span>
                    {!preview && Number.isFinite(time.getTime()) && (
                      <time className="text-xs text-[var(--anx-on-surface-variant)]" dateTime={created}
                        title={time.toLocaleString()}>
                        {time.toLocaleTimeString([], { hour: '2-digit', minute: '2-digit', hour12: false })}
                        {Date.parse(note.updateTimeIso) > time.getTime() && ' · 已编辑'}
                      </time>
                    )}
                    {!note.pendingId && !note.hasConflict && (
                      <button className="anx-thought-more ml-auto" type="button"
                        aria-label={`第 ${index + 1} 条消息的更多操作`} aria-expanded={active}
                        onClick={() => {
                          closeMenu();
                          setHighlight('');
                          if (!active) setMenu(note);
                        }}>
                        <Ellipsis size={18}/>
                      </button>
                    )}
                  </div>
                  {active && !isEditing && !note.pendingId && (
                    <div className="anx-thought-actions">
                      {confirming ? <>
                        <span className="mr-auto">只删除这条消息？</span>
                        <button type="button" onClick={closeMenu}>取消</button>
                        <button type="button" className="text-[var(--anx-error)]" onClick={() => {
                          closeMenu();
                          void onDeleteThought(menu.noteKey, menu.serverSeq).catch((error) => {
                            if (error?.message !== '已取消') setStatus('未能删除想法，请核对最新消息。');
                          });
                        }}>删除</button>
                      </> : <>
                        <button type="button" title="编辑" onClick={() => setEditing(menu)}>
                          <Edit3 size={15}/>编辑
                        </button>
                        <button type="button" title="删除" className="text-[var(--anx-error)]"
                          onClick={() => setConfirming(true)}><Trash2 size={15}/>删除</button>
                      </>}
                    </div>
                  )}

                  {note.isAiThought && (note.memoryCount ?? 0) > 0 && (
                    <small>已附带 {note.memoryCount} 条记忆</small>
                  )}
                  {note.isAiThought && (
                    <ToolSteps steps={preview ? preview.steps : note.toolSteps} live={!!preview && !preview.unconfirmed} />
                  )}
                  {isEditing ? (
                    <div className="space-y-2" data-edit-message>
                      <MessageInput editing value={editDraft} onChange={setEditDraft} placeholder="编辑想法…" />
                      {onOpenReference && (
                        <div className="text-xs">
                          {editPassage && <ThoughtReference passage={editPassage} />}
                          <button type="button" className="p-2" onClick={() => setEditingSource(true)}>
                            {editPassage ? '更换出处' : '添加出处'}
                          </button>
                          {editPassage && (
                            <button type="button" className="p-2" onClick={() => changeEditSource('')}>
                              移除出处
                            </button>
                          )}
                          {editingSource && (
                            <PassagePicker
                              bookKey={bookKey}
                              cfi={anchorCfi}
                              onClose={() => setEditingSource(false)}
                              onChoose={(p) => {
                                changeEditSource(JSON.stringify(p));
                                setEditingSource(false);
                              }}
                            />
                          )}
                        </div>
                      )}
                      <div className="flex justify-end gap-2">
                        <button
                          type="button"
                          onClick={() => {
                            changeEditSource(editing.referenceJson ?? '');
                            setEditDraft(editing.readerNote ?? '');
                            closeMenu();
                          }}
                          className="rounded-lg px-3 py-1 text-[13px]"
                        >
                          取消
                        </button>
                        <button
                          type="button"
                          disabled={!!note.pendingId || !editDraft.trim()}
                          data-save-message
                          onClick={async () => {
                            try {
                              const nextSource =
                                editSource === (editing.referenceJson ?? '') ? undefined : editSource || null;
                              if (editDraft !== (editing.readerNote ?? '') || nextSource !== undefined)
                                await onUpdateThought(note.noteKey, editDraft, editing.serverSeq, nextSource);
                            } catch (error) {
                              if (!(error instanceof Error && error.message === '已取消')) {
                                setStatus('未能保存，文字和出处仍留在编辑框。');
                                return;
                              }
                            }
                            changeEditSource(editing.referenceJson ?? '');
                            setEditDraft(editing.readerNote ?? '');
                            finishEditing(editing);
                          }}
                          className="rounded-lg px-3 py-1 text-[13px] font-medium"
                          style={{
                            backgroundColor: 'var(--anx-primary)',
                            color: 'var(--anx-on-primary)',
                          }}
                        >
                          保存
                        </button>
                      </div>
                    </div>
                  ) : preview && !preview.text ? (
                    !preview.steps?.length && <small role="status">AI 正在回复…</small>
                  ) : (
                    <ReadingMarkdown text={preview?.text || note.readerNote || '（仅高亮）'} />
                  )}
                  {!isEditing && (preview?.unconfirmed || note.interruption) && (
                    <small className="block text-[var(--anx-on-surface-variant)]">
                      {preview?.unconfirmed ? '连接中断，保存待确认' :
                        note.interruption === 'stopped' ? '已停止生成' : '回复中断，已保留部分内容'}
                    </small>
                  )}

                  {preview && preview !== stream && preview.requestId && (
                    <button type="button" className="min-h-8 text-xs text-[var(--anx-primary)]"
                      disabled={preview.stopping} onClick={() => void stopReply(preview.requestId!)}>
                      {preview.stopping ? '正在停止…' : '停止生成'}
                    </button>
                  )}
                  {!isEditing && turn && <TurnStatus turn={turn} recheck={recheck}
                    retryFailedOnly={threadNotes.some(n => n.isAiThought && n.replyTo === note.thoughtId && !n.interruption)}
                    showSteps={!running(turn) && !answer && turn.submissionId !== stream?.submissionId}
                    retry={inline && !busy && !running(turn) && turn.operationId && !note.pendingId && !note.hasConflict &&
                      (turn.status !== 'done' || turn.canRetryReadOnly)
                        ? (readOnly) => void submit({ turn: readOnly && recheck ? recheck : turn, note, readOnly }) : undefined} />}
                  {!isEditing && reference && <ThoughtReference passage={reference} onOpen={onOpenReference} />}

                  <div className="mt-1 flex flex-wrap items-center gap-1 text-xs text-[var(--anx-primary)]">
                    {turn && inline && !busy && !running(turn) && turn.operationId &&
                      !note.pendingId && !note.hasConflict && !recheck?.canRetryReadOnly && canAskAgain(turn) && (
                      <button type="button" className="min-h-8 rounded-md px-1.5 hover:underline"
                        onClick={() => void submit({ turn, note, readOnly: false, askAgain: true })}>
                        再问一次
                      </button>
                    )}
                  </div>

                  {/* Offline multi-version conflict resolver */}
                  {note.hasConflict && note.conflictHeads && note.conflictHeads.length > 1 && (
                    <div className="mt-3 rounded-xl border border-amber-500/60 bg-amber-500/10 p-2.5 text-[12px]">
                      <div className="mb-2 flex items-center gap-1.5 font-semibold text-amber-700 dark:text-amber-300">
                        <AlertTriangle size={14} />
                        这条想法有多个版本，请选择要保留的内容。
                      </div>
                      <div className="space-y-1.5">
                        {note.conflictHeads.map((head) => (
                          <div
                            key={head.hlc}
                            className="flex items-start justify-between gap-2 rounded-lg border p-2"
                            style={{
                              borderColor: 'var(--anx-outline-variant)',
                              backgroundColor: 'var(--anx-surface-container)',
                            }}
                          >
                            <div className="min-w-0 flex-1">
                              <div className="text-[11px]" style={{ color: 'var(--anx-on-surface-variant)' }}>
                                设备 {head.nodeId} · {new Date(head.wallTimeMs).toLocaleString()}
                              </div>
                              <div className="mt-0.5 whitespace-pre-wrap text-[13px]">
                                {head.text === null ? '（该端删除了此条想法）' : head.text}
                              </div>
                            </div>
                            <button
                              type="button"
                              onClick={() => {
                                setStatus('');
                                void onResolveConflict(note.noteKey, head.text, note.serverSeq).catch(() =>
                                  setStatus('未能处理冲突，请检查网络和最新消息。'),
                                );
                              }}
                              className="shrink-0 rounded-lg px-2.5 py-1 text-[12px] font-medium"
                              style={{
                                backgroundColor: 'var(--anx-primary)',
                                color: 'var(--anx-on-primary)',
                              }}
                            >
                              采用此版
                            </button>
                          </div>
                        ))}
                      </div>
                    </div>
                  )}
                </div>
              </div>
            );
          })
        )}
      </div>

      <div ref={undoHost} className="shrink-0" />
      {/* Composer pinned at bottom */}
      <form
        ref={inputRef}
        onSubmit={(event) => {
          event.preventDefault();
          inputRef.current?.querySelector<HTMLTextAreaElement>('[data-testid=thought-input]')?.focus({ preventScroll: true });
          void submit();
        }}
        className="anx-thought-form max-h-[55dvh] shrink-0 overflow-auto border-t p-3"
        style={{ borderColor: 'var(--anx-outline-variant)' }}
      >
        <div className="anx-thought-tools contents">
          {(feedback.error || !!feedback.steps?.length) && (
            <div className="mb-2 text-sm">
              <ToolSteps steps={feedback.steps} />
              {feedback.error && <p role="status">{feedback.error}</p>}
            </div>
          )}
          {onOpenReference && (
            <div className="mb-1 text-xs">
              {attached && <ThoughtReference passage={attached} />}
              <button
                type="button"
                className="mr-3 min-h-8 text-[var(--anx-primary)]"
                disabled={busy}
                onClick={() => setPicking(true)}
              >
                {attached ? '更换出处' : '添加出处'}
              </button>
              {attached && (
                <button
                  type="button"
                  disabled={busy}
                  onClick={() => changeDraft({ referenceJson: undefined })}
                >
                  移除出处
                </button>
              )}
              {picking && (
                <PassagePicker
                  bookKey={bookKey}
                  cfi={anchorCfi}
                  onClose={() => setPicking(false)}
                  onChoose={(p) => {
                    changeDraft({ referenceJson: JSON.stringify(p) });
                    setPicking(false);
                  }}
                />
              )}
            </div>
          )}
          {(draft || attached) && (
            <button
              type="button"
              disabled={busy}
              className="mb-1 text-xs opacity-75"
              onClick={() => {
                if (window.confirm('丢弃这份想法草稿？')) clearSubmitted();
              }}
            >
              丢弃草稿
            </button>
          )}
          {!inline && <small>{sceneOff('inline')} 仍可保存想法。</small>}
          {inline && inviting && (
            <div className="mb-2">
              <small>AI 将看到这段原文和这里的全部有效消息。</small>
              {outbox.pending().some(({ original, notBefore }) =>
                notBefore && notBefore > Date.now() && original?.bookKey === bookKey && original.cfi === anchorCfi,
              ) && <small className="block">发送时会立即提交这段的修改，之后无法撤销。</small>}
              <ThoughtTools permissions={permissions} disabled={busy} />
            </div>
          )}
        </div>
        <div className="anx-thought-composer flex items-end gap-1">
          <button
            type="button"
            className="min-h-11 text-sm font-medium"
            disabled={busy || !inline || invitesAi(draft)}
            onClick={(e) => {
              setDraft('@AI ' + draft);
              e.currentTarget.form?.querySelector('textarea')?.focus();
            }}
            style={{ color: 'var(--anx-primary)' }}
            aria-label="邀请 AI 讨论"
          >
            @AI
          </button>
          <MessageInput
            scope={JSON.stringify([bookKey, anchorCfi, draftId])}
            data-testid="thought-input"
            value={draft}
            onChange={setDraft}
            placeholder={inviting && inline ? '想和 AI 讨论什么？' : '写下你的想法…'}
          />
          {stream?.requestId ? (
            <button
              type="button"
              disabled={stream.stopping}
              className="min-h-11 shrink-0 rounded-xl px-2 text-sm text-[var(--anx-primary)]"
              onClick={() => void stopReply(stream.requestId!)}
            >
              {stream.stopping ? '正在停止…' : '停止生成'}
            </button>
          ) : (
            <button
              type="submit"
              disabled={!draft.trim() || /^\s*@ai\s*$/i.test(draft) || busy}
              className="flex h-11 w-11 shrink-0 items-center justify-center rounded-full disabled:opacity-40"
              style={{
                backgroundColor: 'var(--anx-primary)',
                color: 'var(--anx-on-primary)',
              }}
              aria-label="发送想法"
              title={inviting && inline ? '发送并邀请 AI' : '保存想法'}
            >
              <ArrowUp size={20} />
            </button>
          )}
        </div>
      </form>
    </div>
  );
}
