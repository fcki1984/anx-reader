import React, { useMemo, useState } from 'react';
import {
  AlertTriangle,
  CornerDownRight,
  Edit3,
  MessageSquarePlus,
  Send,
  Trash2,
  X,
} from 'lucide-react';
import type { CloudNote } from '../api/types';

interface ThoughtThreadPanelProps {
  bookKey: string;
  anchorCfi: string;
  anchorQuote: string;
  chapterTitle: string;
  notes: CloudNote[];
  onClose: () => void;
  onJumpToCfi: (cfi: string) => void;
  onCreateThought: (payload: {
    cfi: string;
    content: string;
    chapter: string;
    readerNote: string;
    replyTo?: string;
  }) => Promise<void>;
  onUpdateThought: (noteKey: string, readerNote: string) => Promise<void>;
  onDeleteThought: (noteKey: string) => Promise<void>;
  onResolveConflict: (noteKey: string, text: string | null) => Promise<void>;
}

/**
 * 1:1 Web counterpart of device `ThoughtSheet` (paragraph thoughts + nested replies +
 * multi-version offline conflict review & resolution).
 */
export function ThoughtThreadPanel({
  anchorCfi,
  anchorQuote,
  chapterTitle,
  notes,
  onClose,
  onJumpToCfi,
  onCreateThought,
  onUpdateThought,
  onDeleteThought,
  onResolveConflict,
}: ThoughtThreadPanelProps) {
  const [draft, setDraft] = useState('');
  const [replyTarget, setReplyTarget] = useState<CloudNote | null>(null);
  const [editingKey, setEditingKey] = useState<string | null>(null);
  const [editDraft, setEditDraft] = useState('');
  const [busy, setBusy] = useState(false);

  const threadNotes = useMemo(() => {
    return notes
      .filter((n) => n.cfi === anchorCfi && !n.isDeleted)
      .sort((a, b) => (a.createTimeIso ?? a.updateTimeIso).localeCompare(b.createTimeIso ?? b.updateTimeIso));
  }, [notes, anchorCfi]);

  const byThoughtId = useMemo(() => {
    const map = new Map<string, CloudNote>();
    for (const n of threadNotes) {
      if (n.thoughtId) map.set(n.thoughtId, n);
    }
    return map;
  }, [threadNotes]);

  const handleSubmit = async (e: React.FormEvent) => {
    e.preventDefault();
    const text = draft.trim();
    if (!text || busy) return;
    setBusy(true);
    try {
      await onCreateThought({
        cfi: anchorCfi,
        content: anchorQuote,
        chapter: chapterTitle,
        readerNote: text,
        replyTo: replyTarget?.thoughtId ?? undefined,
      });
      setDraft('');
      setReplyTarget(null);
    } finally {
      setBusy(false);
    }
  };

  return (
    <div className="flex h-full flex-col">
      <div
        className="flex items-center justify-between border-b px-4 py-3"
        style={{ borderColor: 'var(--anx-outline-variant)' }}
      >
        <div className="flex items-center gap-2">
          <MessageSquarePlus size={18} style={{ color: 'var(--anx-primary)' }} />
          <span className="font-semibold text-[16px]">
            想法与批注 ({threadNotes.length})
          </span>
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
          onClick={() => onJumpToCfi(anchorCfi)}
          className="mx-4 mt-3 rounded-xl border-l-4 px-3 py-2 text-left text-[13px] leading-relaxed"
          style={{
            borderLeftColor: 'var(--anx-primary)',
            backgroundColor: 'var(--anx-primary-container)',
            color: 'var(--anx-on-surface)',
          }}
        >
          <div className="line-clamp-4">{anchorQuote}</div>
          {chapterTitle && (
            <div className="mt-1 text-[11px]" style={{ color: 'var(--anx-on-surface-variant)' }}>
              {chapterTitle} · 点击回看原文
            </div>
          )}
        </button>
      )}

      {/* Thread list */}
      <div className="flex-1 space-y-3 overflow-y-auto px-4 py-3">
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
          threadNotes.map((note, idx) => {
            const parent = note.replyTo ? byThoughtId.get(note.replyTo) : undefined;
            const isEditing = editingKey === note.noteKey;
            return (
              <div
                key={note.noteKey}
                className="rounded-2xl border p-3"
                style={{
                  backgroundColor: 'var(--anx-surface)',
                  borderColor: note.hasConflict
                    ? '#d97706'
                    : 'var(--anx-outline-variant)',
                }}
              >
                <div className="mb-1.5 flex items-center justify-between text-[12px]">
                  <span
                    className="font-medium"
                    style={{ color: 'var(--anx-on-surface-variant)' }}
                  >
                    #{idx + 1} · {note.isAiThought ? 'AI 伴读' : '我的想法'}
                  </span>
                  <div className="flex items-center gap-1">
                    {note.thoughtId && (
                      <button
                        type="button"
                        onClick={() => setReplyTarget(note)}
                        className="rounded-md px-1.5 py-0.5 hover:underline"
                        style={{ color: 'var(--anx-primary)' }}
                      >
                        回复
                      </button>
                    )}
                    <button
                      type="button"
                      onClick={() => {
                        setEditingKey(note.noteKey);
                        setEditDraft(note.readerNote ?? '');
                      }}
                      className="p-1 opacity-70 hover:opacity-100"
                      title="编辑"
                    >
                      <Edit3 size={14} />
                    </button>
                    <button
                      type="button"
                      onClick={() => void onDeleteThought(note.noteKey)}
                      className="p-1 text-red-500 opacity-75 hover:opacity-100"
                      title="删除"
                    >
                      <Trash2 size={14} />
                    </button>
                  </div>
                </div>

                {parent && (
                  <div
                    className="mb-2 flex items-start gap-1.5 rounded-lg px-2.5 py-1.5 text-[12px]"
                    style={{
                      backgroundColor: 'var(--anx-surface-container)',
                      color: 'var(--anx-on-surface-variant)',
                    }}
                  >
                    <CornerDownRight size={13} className="mt-0.5 shrink-0" />
                    <span className="line-clamp-2">
                      回复：{parent.readerNote || parent.content}
                    </span>
                  </div>
                )}

                {isEditing ? (
                  <div className="space-y-2">
                    <textarea
                      value={editDraft}
                      onChange={(e) => setEditDraft(e.target.value)}
                      rows={3}
                      className="w-full rounded-xl border p-2 text-[14px] outline-none"
                      style={{
                        borderColor: 'var(--anx-primary)',
                        backgroundColor: 'var(--anx-surface-container)',
                      }}
                    />
                    <div className="flex justify-end gap-2">
                      <button
                        type="button"
                        onClick={() => setEditingKey(null)}
                        className="rounded-lg px-3 py-1 text-[13px]"
                      >
                        取消
                      </button>
                      <button
                        type="button"
                        onClick={async () => {
                          await onUpdateThought(note.noteKey, editDraft);
                          setEditingKey(null);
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
                  <p className="whitespace-pre-wrap text-[14px] leading-relaxed">
                    {note.readerNote || '（仅高亮）'}
                  </p>
                )}

                {/* Offline multi-version conflict resolver */}
                {note.hasConflict && note.conflictHeads && note.conflictHeads.length > 1 && (
                  <div className="mt-3 rounded-xl border border-amber-500/60 bg-amber-500/10 p-2.5 text-[12px]">
                    <div className="mb-2 flex items-center gap-1.5 font-semibold text-amber-700 dark:text-amber-300">
                      <AlertTriangle size={14} />
                      检测到跨端离线并发修改，请选择保留版本：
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
                            <div
                              className="text-[11px]"
                              style={{ color: 'var(--anx-on-surface-variant)' }}
                            >
                              设备 {head.nodeId} ·{' '}
                              {new Date(head.wallTimeMs).toLocaleString()}
                            </div>
                            <div className="mt-0.5 whitespace-pre-wrap text-[13px]">
                              {head.text === null ? '（该端删除了此条想法）' : head.text}
                            </div>
                          </div>
                          <button
                            type="button"
                            onClick={() => void onResolveConflict(note.noteKey, head.text)}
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
        className="border-t p-3"
        style={{ borderColor: 'var(--anx-outline-variant)' }}
      >
        {replyTarget && (
          <div
            className="mb-2 flex items-center justify-between rounded-lg px-2.5 py-1 text-[12px]"
            style={{ backgroundColor: 'var(--anx-primary-container)' }}
          >
            <span className="truncate">
              正在回复：{replyTarget.readerNote || replyTarget.content}
            </span>
            <button type="button" onClick={() => setReplyTarget(null)}>
              <X size={14} />
            </button>
          </div>
        )}
        <div className="flex items-end gap-2">
          <textarea
            value={draft}
            onChange={(e) => setDraft(e.target.value)}
            onKeyDown={(e) => {
              if ((e.metaKey || e.ctrlKey) && e.key === 'Enter') {
                void handleSubmit(e);
              }
            }}
            placeholder={replyTarget ? '写下回复… (Ctrl+Enter 发送)' : '写下你的想法… (Ctrl+Enter 发送)'}
            rows={2}
            className="min-h-[44px] flex-1 resize-none rounded-xl border px-3 py-2 text-[14px] outline-none"
            style={{
              borderColor: 'var(--anx-outline-variant)',
              backgroundColor: 'var(--anx-surface)',
            }}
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
