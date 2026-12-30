import { focusReply, ReplyTarget } from './ReplyTarget';
import { MarkSwatches } from './MarkSwatches';
import { isIndependentNote } from './locators';
import { PassagePicker, ThoughtReference, type OpenReference } from './ThoughtReference';
import { parseReference } from './noteReference';
import { MessageInput } from '../components/MessageInput';
import { ReadingMarkdown } from '../components/ReadingMarkdown';
import { threadRows } from '../api/threads';
import { api, outbox, libraryStorageKey } from '../api/client';
import { cloudAvailable, connectionEpoch } from '../api/cloudConnection';
import { sceneEnabled, sceneOff, useSceneEnabled } from '../api/scenePermissions';
import { useQueryClient } from '@tanstack/react-query';
import { ReadingTools } from '../components/ReadingTools';
import { useToolPermissions } from '../components/ToolPermissions';
import { useAnnotationDraft } from './AnnotationDrafts';
import { useTextDraft } from '../api/useReadingDraft';
import React, { useLayoutEffect, useMemo, useRef, useState } from 'react';
import { AlertTriangle, Edit3, MessageSquarePlus, Send, Trash2, X } from 'lucide-react';
import type { CloudNote } from '../api/types';

export const invitesAi = (text: string) => /(^|\s)@ai(?![a-z0-9_.-])/i.test(text);

interface ThoughtThreadPanelProps {
  bookKey: string;
  version: string;
  fileSha256?: string;
  initialReplyTo?: string;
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

/**
 * Keep paragraph discussions together across devices (two display levels +
 * multi-version offline conflict review & resolution).
 */
export function ThoughtThreadPanel({
  bookKey,
  version,
  fileSha256,
  initialReplyTo,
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
  const [replyTo, setReplyTo] = useState(initialReplyTo ?? '');
  const [fields, changeDraft, clearSubmitted] = useAnnotationDraft(
    bookKey, version, 'thought', anchorCfi, { quote, chapter, text: '' }, replyTo,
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
  const [status, setStatus] = useState('');
  const [busy, setBusy] = useState(false);
  const threadNotes = useMemo(() => {
    return notes
      .filter((n) => n.isThought && n.bookKey === bookKey && n.cfi === anchorCfi && !n.isDeleted)
      .sort((a, b) => (a.createTimeIso ?? a.updateTimeIso).localeCompare(b.createTimeIso ?? b.updateTimeIso));
  }, [notes, anchorCfi, bookKey]);
  const rows = useMemo(() => threadRows(threadNotes), [threadNotes]);
  const replyTarget = rows.find(({ note }) => note.thoughtId && note.thoughtId === replyTo);
  const list = useRef<HTMLDivElement>(null);
  const [collapsed, setCollapsed] = useState(new Set<string>());
  const trigger = useRef<{ button: HTMLButtonElement; top: number }>(null);
  const inline = useSceneEnabled('inline');
  const reveal = useRef<string>(null);
  useLayoutEffect(() => {
    const el = list.current!;
    const anchor = trigger.current;
    if (anchor?.button.isConnected) {
      el.style.paddingBottom = '';
      const shift = anchor.button.getBoundingClientRect().top - anchor.top;
      const missing = shift - (el.scrollHeight - el.clientHeight - el.scrollTop);
      if (missing > 0) el.style.paddingBottom = parseFloat(getComputedStyle(el).paddingBottom) + missing + 'px';
      el.scrollTop += shift;
    }
    if (reveal.current) focusReply(el, reveal.current);
    trigger.current = reveal.current = null;
  }, [collapsed]);
  function toggleFloor(rootKey: string, button?: HTMLButtonElement) {
    if (button) trigger.current = { button, top: button.getBoundingClientRect().top };
    const next = new Set(collapsed);
    if (!next.delete(rootKey)) next.add(rootKey);
    setCollapsed(next);
  }

  const submitting = useRef(false);
  const handleSubmit = async (e: React.FormEvent) => {
    e.preventDefault();
    const text = draft;
    if (!text.trim() || busy || submitting.current) return;
    submitting.current = true;
    setBusy(true);
    setStatus('');
    const library = libraryStorageKey('thought');
    const epoch = connectionEpoch();
    const current = () => cloudAvailable() && connectionEpoch() === epoch && libraryStorageKey('thought') === library;
    const invited = invitesAi(text) && inline && sceneEnabled('inline');
    const refresh = () => queryClient.invalidateQueries({ queryKey: ['bookNotes', bookKey] });
    let posted = false;
    try {
      const operationId = await outbox.saveWithId({
        kind: 'notes',
        key: bookKey,
        body: {
          fileSha256,
          type: 'thought',
          color: '66CCFF',
          cfi: anchorCfi,
          content: anchorQuote,
          chapter: chapterTitle,
          readerNote: text,
          referenceJson: fields.referenceJson,
          replyTo: replyTo || undefined,
        },
      });
      if (!current()) return;
      posted = true;
      clearSubmitted();
      if (replyTarget && collapsed.has(replyTarget.rootKey)) toggleFloor(replyTarget.rootKey);
      setReplyTo('');
      void refresh();
      // Only this submission may invite AI, after its exact floor was acknowledged.
      if (!invitesAi(text)) return;
      setOptions((prev) => ({ ...prev, memory: undefined, discussionGrant: undefined, replyGrant: undefined }));
      if (!invited || !sceneEnabled('inline')) {
        setStatus('已记录想法。' + sceneOff('inline'));
        return;
      }
      if (!current()) return;
      setStatus('AI 正在回复…');
      let outcome = '想法已保存。暂未收到回复，可再次 @AI。';
      await api.streamAiChat(
        {
          bookKey,
          scope: 'thought',
          thought: { operationId, cfi: anchorCfi },
          messages: [{ role: 'user', content: text }],
          ...options,
          fileSha256,
          utcOffsetMinutes: -new Date().getTimezoneOffset(),
        },
        {
          onDone: (result) => {
            if (result.text && !result.interruption) outcome = '';
          },
          onError: (message) => {
            outcome = message;
          },
        },
      );
      if (!current()) return;
      setStatus(outcome);
      void refresh();
    } catch (e) {
      if (!current()) return;
      setStatus(
        posted
          ? '已记录想法。' + (e instanceof Error ? e.message : '请检查模型配置。')
          : '未能保存，文字留在输入框。',
      );
    } finally {
      submitting.current = false;
      setBusy(false);
    }
  };

  return (
    <div className="flex h-full flex-col">
      <div
        data-reader-grip
        className="anx-thought-heading flex items-center justify-between border-b px-4 py-3"
        style={{ borderColor: 'var(--anx-outline-variant)' }}
      >
        <div className="flex items-center gap-2">
          <MessageSquarePlus size={18} style={{ color: 'var(--anx-primary)' }} />
          <span className="font-semibold text-[16px]">想法与批注 ({threadNotes.length})</span>
        </div>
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
          className="anx-thought-quote mx-4 mt-3 max-h-[20dvh] overflow-auto rounded-xl border-l-4 px-3 py-2 text-left text-[13px] leading-relaxed"
          style={{
            borderLeftColor: 'var(--anx-primary)',
            backgroundColor: 'var(--anx-primary-container)',
            color: 'var(--anx-on-surface)',
          }}
        >
          <div className="line-clamp-4">{anchorQuote}</div>
          {chapterTitle && (
            <div className="mt-1 text-[11px]" style={{ color: 'var(--anx-on-surface-variant)' }}>
              {chapterTitle} · {isIndependentNote(anchorCfi) ? '独立读书笔记' : '点击回看原文'}
            </div>
          )}
        </button>
      )}

      {/* Thread list */}
      <div
        ref={list}
        className="min-h-0 flex-1 space-y-3 overflow-y-auto overscroll-contain px-4 py-3 [overflow-anchor:none]"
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
          rows.map(({ note, child, floor, number, target, rootKey, replyCount }) => {
            if (child && collapsed.has(rootKey)) return null;
            const reference = parseReference(note.referenceJson);
            const isEditing = editing?.noteKey === note.noteKey;
            return (
              <div
                key={note.noteKey}
                tabIndex={-1}
                data-thread-note={note.noteKey}
                className={child ? 'ml-5 rounded-xl border-l-2 p-3' : 'rounded-2xl border p-3'}
                style={{
                  backgroundColor: child ? 'var(--anx-surface-container)' : 'var(--anx-surface)',
                  borderColor: note.hasConflict ? '#d97706' : 'var(--anx-outline-variant)',
                }}
              >
                <div className="mb-1.5 flex items-center justify-between text-[12px]">
                  <span className="font-medium" style={{ color: 'var(--anx-on-surface-variant)' }}>
                    {child ? number : floor + ' 楼'} · {note.isAiThought ? 'AI 伴读' : '我的想法'}
                  </span>
                  {!note.pendingId && (
                    <div className="flex items-center gap-1">
                      <button
                        type="button"
                        onClick={() => {
                          setEditing(note);
                        }}
                        className="p-1 opacity-70 hover:opacity-100"
                        title="编辑"
                      >
                        <Edit3 size={14} />
                      </button>
                      <button
                        type="button"
                        onClick={() => void onDeleteThought(note.noteKey, note.serverSeq).catch((error) => {
                          if (error?.message !== '已取消') setStatus('未能删除想法，请重试。');
                        })}
                        className="p-1 text-red-500 opacity-75 hover:opacity-100"
                        title="删除"
                      >
                        <Trash2 size={14} />
                      </button>
                    </div>
                  )}
                </div>

                {isEditing ? (
                  <div className="space-y-2">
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
                          setEditing(null);
                        }}
                        className="rounded-lg px-3 py-1 text-[13px]"
                      >
                        取消
                      </button>
                      <button
                        type="button"
                        disabled={!!note.pendingId}
                        onClick={async () => {
                          try {
                            const nextSource =
                              editSource === (editing.referenceJson ?? '') ? undefined : editSource || null;
                            if (editDraft !== (editing.readerNote ?? '') || nextSource !== undefined)
                              await onUpdateThought(note.noteKey, editDraft, editing.serverSeq, nextSource);
                          } catch (error) {
                            if (error instanceof Error && error.message === '已取消') { setEditing(null); return; }
                            setStatus('未能保存，文字和出处仍留在编辑框。');
                            return;
                          }
                          changeEditSource(editing.referenceJson ?? '');
                          setEditDraft(editing.readerNote ?? '');
                          setEditing(null);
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
                ) : (
                  <ReadingMarkdown text={note.readerNote || '（仅高亮）'} />
                )}

                {!isEditing && reference && <ThoughtReference passage={reference} onOpen={onOpenReference} />}

                <div className="mt-1 flex flex-wrap items-center gap-1 text-xs text-[var(--anx-primary)]">
                  {note.thoughtId && !note.pendingId && (
                    <button
                      type="button"
                      onClick={() => setReplyTo(note.thoughtId!)}
                      className="min-h-8 rounded-md px-1.5 hover:underline"
                    >
                      回复
                    </button>
                  )}
                  {target && <ReplyTarget list={list} target={target} />}
                  {replyCount > 0 && (
                    <button
                      type="button"
                      className="min-h-8 px-1.5"
                      aria-expanded={!collapsed.has(rootKey)}
                      onClick={(event) => toggleFloor(rootKey, event.currentTarget)}
                    >
                      {collapsed.has(rootKey) ? '展开' : '收起'} {replyCount} 条回复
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
                                setStatus('未能处理冲突，请检查网络和最新回复。有跟帖时请先保留文字版本。'),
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
            );
          })
        )}
      </div>

      {/* Composer pinned at bottom */}
      <form
        onSubmit={handleSubmit}
        className="anx-thought-form max-h-[55dvh] shrink-0 overflow-auto border-t p-3"
        style={{ borderColor: 'var(--anx-outline-variant)' }}
      >
        <div className="anx-thought-tools contents">
          {status && (
            <p role="status" className="mb-2 text-sm">
              {status}
            </p>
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
          {inline && invitesAi(draft) && (
            <div className="mb-2">
              <small>发送后，AI 会看到选文和此处各楼的想法。</small>
              <ReadingTools permissions={permissions} bookKey={bookKey} options={options}
                change={permissions.change} hasBook disabled={busy} />
            </div>
          )}
          {replyTo && (
            <div
              className="mb-2 flex items-center justify-between rounded-lg px-2.5 py-1 text-[12px]"
              style={{ backgroundColor: 'var(--anx-primary-container)' }}
            >
              <button
                type="button"
                className="min-h-8 truncate"
                disabled={!replyTarget}
                onClick={() => {
                  if (!replyTarget) return;
                  if (replyTarget.child && collapsed.has(replyTarget.rootKey)) {
                    reveal.current = replyTarget.note.noteKey;
                    toggleFloor(replyTarget.rootKey);
                  } else focusReply(list.current!, replyTarget.note.noteKey);
                }}
              >
                {replyTarget
                  ? '回复 ' + (replyTarget.note.isAiThought ? 'AI 伴读' : '我') + ' · ' + replyTarget.number
                  : '原楼暂不可见'}
              </button>
              <button type="button" aria-label="取消回复" onClick={() => setReplyTo('')}>
                <X size={14} />
              </button>
            </div>
          )}
        </div>
        <div className="flex items-end gap-2">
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
            scope={JSON.stringify([bookKey, anchorCfi, replyTo])}
            data-testid="thought-input"
            value={draft}
            onChange={setDraft}
            placeholder={replyTo ? '写下回复…' : '写下你的想法…'}
          />
          <button
            type="submit"
            disabled={!draft.trim() || busy}
            className="flex h-11 w-11 shrink-0 items-center justify-center rounded-xl disabled:opacity-40"
            style={{
              backgroundColor: 'var(--anx-primary)',
              color: 'var(--anx-on-primary)',
            }}
            aria-label="发送想法"
          >
            <Send size={18} />
          </button>
        </div>
      </form>
    </div>
  );
}
