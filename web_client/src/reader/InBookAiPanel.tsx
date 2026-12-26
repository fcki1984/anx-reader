import React, { useEffect, useRef, useState } from 'react';
import { useQuery, useQueryClient } from '@tanstack/react-query';
import {
  BookmarkPlus,
  BookOpen,
  ExternalLink,
  Send,
  Sparkles,
  Square,
  X,
} from 'lucide-react';
import { api } from '../api/client';
import type { AiChatMessage, AiCitation } from '../api/types';

interface InBookAiPanelProps {
  bookKey: string;
  bookTitle: string;
  chapterTitle: string;
  currentCfi: string;
  initialQuote?: string;
  initialQuoteCfi?: string;
  getChapterText: () => Promise<string>;
  onJumpToLocator: (locator: string) => void;
  onSaveAsThought?: (payload: { cfi: string; content: string; readerNote: string }) => Promise<void>;
  onClose: () => void;
}

/**
 * Reusable In-Book AI Ask panel shared by EPUB (`ReaderPage`) and PDF (`PdfReaderView`).
 * Streams answers from `/api/ai/chat/stream` with live chapter context, spoiler-safe
 * read-so-far FTS5 retrieval, clickable in-book citation jumps, and save-to-thought.
 */
export function InBookAiPanel({
  bookKey,
  bookTitle,
  chapterTitle,
  currentCfi,
  initialQuote,
  initialQuoteCfi,
  getChapterText,
  onJumpToLocator,
  onSaveAsThought,
  onClose,
}: InBookAiPanelProps) {
  const queryClient = useQueryClient();
  const [scope, setScope] = useState<'current_chapter' | 'read_so_far' | 'whole_book' | 'notes'>(
    'current_chapter',
  );
  const [roleId, setRoleId] = useState('');
  const [skillId, setSkillId] = useState('');
  const [messages, setMessages] = useState<AiChatMessage[]>([]);
  const [sessionId] = useState(() => `book_ai_${Date.now()}_${Math.random().toString(36).slice(2, 6)}`);
  const [draft, setDraft] = useState('');
  const [streaming, setStreaming] = useState(false);
  const [streamText, setStreamText] = useState('');
  const [streamCitations, setStreamCitations] = useState<AiCitation[]>([]);
  const [errorMsg, setErrorMsg] = useState<string | null>(null);
  const [savedMsgId, setSavedMsgId] = useState<string | null>(null);

  const abortRef = useRef<AbortController | null>(null);
  const endRef = useRef<HTMLDivElement>(null);

  const rolesQuery = useQuery({
    queryKey: ['readingData', 'roles'],
    queryFn: () => api.listReadingData<{ name?: string; body?: string }>('roles'),
  });
  const skillsQuery = useQuery({
    queryKey: ['readingData', 'skills'],
    queryFn: () => api.listReadingData<{ name?: string; body?: string }>('skills'),
  });

  useEffect(() => {
    if (initialQuote && initialQuote.trim()) {
      setDraft(`请结合上下文解释这段话：\n「${initialQuote.trim()}」`);
    }
  }, [initialQuote]);

  useEffect(() => {
    endRef.current?.scrollIntoView({ behavior: 'smooth' });
  }, [messages.length, streamText]);

  const handleSend = async (override?: string) => {
    const text = (override ?? draft).trim();
    if (!text || streaming) return;
    setErrorMsg(null);
    setDraft('');

    const nowMs = Date.now();
    const userMsg: AiChatMessage = {
      id: `m_${nowMs}_u`,
      role: 'user',
      content: text,
      timestampMs: nowMs,
    };
    const nextMessages = [...messages, userMsg];
    setMessages(nextMessages);
    setStreaming(true);
    setStreamText('');
    setStreamCitations([]);

    let chapterText = '';
    if (scope === 'current_chapter' || scope === 'read_so_far') {
      try {
        chapterText = await getChapterText();
      } catch {
        chapterText = '';
      }
    }

    const roleItem = (rolesQuery.data?.items ?? []).find((r) => r.id === roleId);
    const skillItem = (skillsQuery.data?.items ?? []).find((s) => s.id === skillId);
    const ac = new AbortController();
    abortRef.current = ac;

    let finalAssistantText = '';
    let finalCitations: AiCitation[] = [];
    let finalModel: string | undefined;

    try {
      await api.streamAiChat(
        {
          sessionId,
          sessionTitle: `《${bookTitle}》· ${text.slice(0, 20)}`,
          bookKey,
          scope,
          chapterTitle,
          chapterText,
          selectedText: initialQuote,
          selectedCfi: initialQuoteCfi || currentCfi,
          rolePrompt: roleItem?.data?.body,
          skillPrompt: skillItem?.data?.body,
          messages: nextMessages.map((m) => ({ role: m.role, content: m.content })),
          persistMessages: nextMessages,
        },
        {
          onCitations: (cits) => {
            finalCitations = cits;
            setStreamCitations(cits);
          },
          onDelta: (chunk) => {
            finalAssistantText += chunk;
            setStreamText((prev) => prev + chunk);
          },
          onDone: (d) => {
            finalAssistantText = d.text || finalAssistantText;
            finalCitations = d.citations.length ? d.citations : finalCitations;
            finalModel = d.model;
          },
          onError: (msg) => setErrorMsg(msg),
        },
        ac.signal,
      );

      if (finalAssistantText) {
        setMessages((prev) => [
          ...prev,
          {
            id: `m_${Date.now()}_a`,
            role: 'assistant',
            content: finalAssistantText,
            citations: finalCitations,
            model: finalModel,
            timestampMs: Date.now(),
          },
        ]);
      }
      void queryClient.invalidateQueries({ queryKey: ['aiSessions'] });
    } catch (err) {
      if ((err as Error).name !== 'AbortError') {
        setErrorMsg(String((err as Error).message || err));
      }
    } finally {
      setStreaming(false);
      setStreamText('');
      setStreamCitations([]);
      abortRef.current = null;
    }
  };

  return (
    <div className="flex h-full flex-col">
      {/* Header */}
      <div
        className="flex items-center justify-between border-b px-4 py-3"
        style={{ borderColor: 'var(--anx-outline-variant)' }}
      >
        <div className="flex items-center gap-2 font-semibold text-[15px]">
          <Sparkles size={16} style={{ color: 'var(--anx-primary)' }} />
          书内 AI 伴读
        </div>
        <button type="button" onClick={onClose} className="rounded-lg p-1 opacity-70 hover:opacity-100">
          <X size={16} />
        </button>
      </div>

      {/* Scope & Role Controls */}
      <div
        className="space-y-2 border-b px-3 py-2.5 text-[12px]"
        style={{ borderColor: 'var(--anx-outline-variant)' }}
      >
        <div className="grid grid-cols-4 gap-1 rounded-xl p-0.5" style={{ backgroundColor: 'var(--anx-surface)' }}>
          {(
            [
              ['current_chapter', '本章'],
              ['read_so_far', '已读'],
              ['whole_book', '全书'],
              ['notes', '笔记'],
            ] as const
          ).map(([val, label]) => (
            <button
              key={val}
              type="button"
              data-testid={`inbook-ai-scope-${val}`}
              onClick={() => setScope(val)}
              className="rounded-lg py-1 font-medium"
              style={{
                backgroundColor: scope === val ? 'var(--anx-primary-container)' : 'transparent',
                color:
                  scope === val
                    ? 'var(--anx-on-primary-container)'
                    : 'var(--anx-on-surface-variant)',
              }}
            >
              {label}
            </button>
          ))}
        </div>

        <div className="grid grid-cols-2 gap-1.5">
          <select
            value={roleId}
            onChange={(e) => setRoleId(e.target.value)}
            className="rounded-lg border px-2 py-1 text-[11.5px] outline-none"
            style={{
              backgroundColor: 'var(--anx-surface)',
              borderColor: 'var(--anx-outline-variant)',
            }}
          >
            <option value="">默认角色</option>
            {(rolesQuery.data?.items ?? []).map((r) => (
              <option key={r.id} value={r.id}>
                {r.data.name || r.id}
              </option>
            ))}
          </select>
          <select
            value={skillId}
            onChange={(e) => setSkillId(e.target.value)}
            className="rounded-lg border px-2 py-1 text-[11.5px] outline-none"
            style={{
              backgroundColor: 'var(--anx-surface)',
              borderColor: 'var(--anx-outline-variant)',
            }}
          >
            <option value="">默认技能</option>
            {(skillsQuery.data?.items ?? []).map((s) => (
              <option key={s.id} value={s.id}>
                {s.data.name || s.id}
              </option>
            ))}
          </select>
        </div>
      </div>

      {/* Messages */}
      <div className="flex-1 space-y-3 overflow-y-auto p-3.5 text-[13px]">
        {messages.length === 0 && !streaming && (
          <div className="space-y-2 py-2">
            <div className="text-[12px] opacity-65">快捷问书（{chapterTitle || bookTitle}）：</div>
            {[
              '总结当前章节的核心观点与关键细节',
              '解释当前段落的隐喻或背景知识',
              '结合前文梳理相关人物关系（不剧透）',
            ].map((q) => (
              <button
                key={q}
                type="button"
                onClick={() => void handleSend(q)}
                className="block w-full rounded-xl border px-3 py-2 text-left text-[12.5px] hover:opacity-85"
                style={{
                  backgroundColor: 'var(--anx-surface)',
                  borderColor: 'var(--anx-outline-variant)',
                }}
              >
                {q}
              </button>
            ))}
          </div>
        )}

        {messages.map((m) => (
          <div
            key={m.id}
            className="rounded-xl border px-3 py-2.5 leading-relaxed"
            style={{
              backgroundColor:
                m.role === 'user' ? 'var(--anx-primary-container)' : 'var(--anx-surface)',
              color:
                m.role === 'user' ? 'var(--anx-on-primary-container)' : 'var(--anx-on-surface)',
              borderColor:
                m.role === 'user' ? 'transparent' : 'var(--anx-outline-variant)',
            }}
          >
            <div className="whitespace-pre-wrap break-words">{m.content}</div>
            {m.role === 'assistant' && m.citations && m.citations.length > 0 && (
              <div className="mt-2 flex flex-wrap gap-1 border-t pt-2" style={{ borderColor: 'var(--anx-outline-variant)' }}>
                {m.citations.map((c) => (
                  <button
                    key={`${c.index}-${c.locator}`}
                    type="button"
                    data-testid={`inbook-ai-citation-${c.index}`}
                    onClick={() => {
                      if (c.locator) onJumpToLocator(c.locator);
                    }}
                    className="flex items-center gap-1 rounded-lg border px-2 py-0.5 text-[11px]"
                    style={{
                      backgroundColor: 'var(--anx-surface-container)',
                      borderColor: 'var(--anx-outline-variant)',
                    }}
                    title={c.excerpt}
                  >
                    <BookOpen size={11} style={{ color: 'var(--anx-primary)' }} />
                    <span>[{c.index}] {c.chapter || '定位'}</span>
                    <ExternalLink size={10} className="opacity-60" />
                  </button>
                ))}
              </div>
            )}
            {m.role === 'assistant' && onSaveAsThought && (
              <div className="mt-2 flex justify-end">
                <button
                  type="button"
                  onClick={async () => {
                    await onSaveAsThought({
                      cfi: initialQuoteCfi || currentCfi,
                      content: initialQuote || chapterTitle || bookTitle,
                      readerNote: m.content,
                    });
                    setSavedMsgId(m.id);
                    setTimeout(() => setSavedMsgId(null), 1800);
                  }}
                  className="flex items-center gap-1 text-[11.5px] font-medium"
                  style={{ color: 'var(--anx-primary)' }}
                >
                  <BookmarkPlus size={12} />
                  {savedMsgId === m.id ? '已存入本书想法' : '存为想法'}
                </button>
              </div>
            )}
          </div>
        ))}

        {streaming && (
          <div
            className="rounded-xl border px-3 py-2.5 leading-relaxed"
            style={{
              backgroundColor: 'var(--anx-surface)',
              borderColor: 'var(--anx-outline-variant)',
            }}
          >
            <div className="whitespace-pre-wrap break-words">
              {streamText || '正在流式生成回答…'}
            </div>
            {streamCitations.length > 0 && (
              <div className="mt-2 flex flex-wrap gap-1 border-t pt-2" style={{ borderColor: 'var(--anx-outline-variant)' }}>
                {streamCitations.map((c) => (
                  <span
                    key={c.index}
                    className="rounded-lg border px-2 py-0.5 text-[11px] opacity-80"
                    style={{ borderColor: 'var(--anx-outline-variant)' }}
                  >
                    [{c.index}] {c.chapter}
                  </span>
                ))}
              </div>
            )}
          </div>
        )}

        {errorMsg && (
          <div className="rounded-xl border border-red-400/40 bg-red-500/10 px-3 py-2 text-[12px] text-red-600 dark:text-red-300">
            {errorMsg}
          </div>
        )}
        <div ref={endRef} />
      </div>

      {/* Composer */}
      <form
        onSubmit={(e) => {
          e.preventDefault();
          void handleSend();
        }}
        className="flex items-end gap-1.5 border-t p-3"
        style={{ borderColor: 'var(--anx-outline-variant)' }}
      >
        <textarea
          data-testid="inbook-ai-input"
          value={draft}
          onChange={(e) => setDraft(e.target.value)}
          onKeyDown={(e) => {
            if (e.key === 'Enter' && !e.shiftKey) {
              e.preventDefault();
              void handleSend();
            }
          }}
          rows={2}
          placeholder="针对本书提问…"
          className="flex-1 resize-none rounded-xl border px-3 py-2 text-[12.5px] outline-none"
          style={{
            backgroundColor: 'var(--anx-surface)',
            borderColor: 'var(--anx-outline-variant)',
          }}
        />
        {streaming ? (
          <button
            type="button"
            onClick={() => abortRef.current?.abort()}
            className="flex h-9 w-9 shrink-0 items-center justify-center rounded-xl bg-red-500 text-white"
            title="停止生成"
          >
            <Square size={14} />
          </button>
        ) : (
          <button
            type="submit"
            data-testid="inbook-ai-send-btn"
            disabled={!draft.trim()}
            className="flex h-9 w-9 shrink-0 items-center justify-center rounded-xl disabled:opacity-45"
            style={{
              backgroundColor: 'var(--anx-primary)',
              color: 'var(--anx-on-primary)',
            }}
            title="发送"
          >
            <Send size={14} />
          </button>
        )}
      </form>
    </div>
  );
}
