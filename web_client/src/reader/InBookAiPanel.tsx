import { ChatDisplay, useChatDisplay } from '../components/ChatDisplay';
import { useChatScroll } from '../components/useChatScroll';
import { SaveReplyNote } from '../components/SaveReplyNote';
import { TurnActions, type Resend } from '../components/TurnActions';
import { ChatReferences, useChatReferences } from '../components/ChatReferences';
import { MessageInput } from '../components/MessageInput';
import { ChatImage, useChatImage } from '../components/ChatImage';
import { useTurnAssistance } from '../components/TurnAssistance';
import { preparedSummary } from '../api/compaction';
import { RecalledTurns } from '../components/CompressionSettings';
import { compressBranch, visibleMessages } from '../api/context';
import { BranchPicker, MessageExtras, TurnResults, ToolSteps } from '../components/ConversationDetails';
import { InteractiveReply } from '../components/InteractiveReply';
import { ReadingMarkdown } from '../components/ReadingMarkdown';
import { ReadingTools, builtinRoles, conversationTools, type TurnOptions } from '../components/ReadingTools';
import { CitationPreview } from '../components/CitationPreview';
import { useChatDraft } from '../api/useChatDraft';
import React, { useEffect, useRef, useState } from 'react';
import { useQuery, useQueryClient } from '@tanstack/react-query';
import { BookmarkPlus, BookOpen, ExternalLink, Send, Sparkles, Square, X } from 'lucide-react';
import { api, ApiError, libraryStorageKey } from '../api/client';
import { rememberChat, resumeChat } from '../api/sessionChoice';
import { modelContext } from '../api/context';
import type { AiChatMessage, AiCitation, AiSession } from '../api/types';

interface InBookAiPanelProps {
  capturePage?: import('./pageCapture').CapturePage;
  format?: string;
  bookKey: string;
  bookTitle: string;
  fileSha256?: string | null;
  chapterTitle: string;
  currentCfi: string;
  initialQuote?: string;
  initialQuoteCfi?: string;
  getChapterText: () => Promise<string>;
  onJumpToLocator: (locator: string) => void;
  onSaveAsThought?: (payload: {
    cfi: string;
    content: string;
    readerNote: string;
    chapter?: string;
  }) => Promise<void>;
  onClose: () => void;
}

// The reader reopens the same thread as the main AI page.
export function InBookAiPanel(props: InBookAiPanelProps) {
  return <BookConversation key={libraryStorageKey(props.bookKey)} {...props} />;
}

function BookConversation({
  capturePage,
  format,
  bookKey,
  bookTitle,
  fileSha256,
  chapterTitle,
  currentCfi,
  initialQuote,
  initialQuoteCfi,
  getChapterText,
  onJumpToLocator,
  onSaveAsThought,
  onClose,
}: InBookAiPanelProps) {
  const [preview, setPreview] = useState<AiCitation>();
  const queryClient = useQueryClient();
  const [quote, setQuote] = useState(initialQuote?.trim());
  const [scope, setScope] = useState<'current_chapter' | 'whole_book' | 'notes'>('current_chapter');
  const assistance = useTurnAssistance();
  const [options, setOptions] = useState<TurnOptions>({});
  const [roleId, setRoleId] = useState('');
  const [messages, setMessages] = useState<AiChatMessage[]>([]);
  const revision = useRef(0);
  const [sessionId, setSessionId] = useState('');
  const [current, setCurrent] = useState<AiSession>();
  const [ready, setReady] = useState(false);
  const openSession = useRef(sessionId);
  openSession.current = sessionId;
  const history = useQuery({
    queryKey: ['aiSessions', 'book', bookKey],
    queryFn: () => api.listAiSessions({ bookKey }),
    refetchOnMount: 'always',
  });
  const [reset, resetPending] = React.useReducer((i) => i + 1, 0);
  const clearTemporary = () => {
    resetPending();
    setQuote(undefined);
    setPreview(undefined);
  };
  const switchChat = (session?: AiSession) => {
    if (sessionId) clearTemporary();
    assistance.reset();
    setOptions({});
    revision.current = session?.revision ?? 0;
    setSessionId(session?.id ?? `book_ai_${Date.now()}_${Math.random().toString(36).slice(2, 9)}`);
    setTip(undefined);
    setNotice('');
    setCurrent(session);
    setRoleId(session?.roleId ?? '');
    setScope(
      session?.scope === 'notes' || session?.scope === 'whole_book' ? session.scope : 'current_chapter',
    );
    setMessages(session?.messages ?? []);
    setStreamSteps(undefined);
    setErrorMsg(null);
    setReady(true);
    rememberChat(bookKey, session?.id ?? '');
  };
  const composer = useChatDraft(current?.id ?? '', bookKey);
  const {draft, setDraft, clearSubmitted} = composer;
  const [tip, setTip] = useState<number>();
  const [notice, setNotice] = useState('');
  const [streaming, setStreaming] = useState(false);
  const [streamText, setStreamText] = useState('');
  const [streamSteps, setStreamSteps] = useState<AiChatMessage['toolSteps']>();
  const [streamCitations, setStreamCitations] = useState<AiCitation[]>([]);
  const [errorMsg, setErrorMsg] = useState<string | null>(null);
  const [savedMsgId, setSavedMsgId] = useState<string | null>(null);

  const abortRef = useRef<AbortController | null>(null);
  const [requestId, setRequestId] = useState('');
  React.useLayoutEffect(() => () => {
    abortRef.current?.abort();
    openSession.current = '';
  }, []);
  async function stopReply() {
    const active = abortRef.current;
    try {
      await api.stopReply(requestId);
    } catch {
      if (active && active === abortRef.current) setErrorMsg('未能确认停止，请检查连接和会话记录。');
    }
  }
  const display = useChatDisplay();

  const rolesQuery = useQuery({
    queryKey: ['readingData', 'roles'],
    queryFn: () => api.listReadingData<{ name?: string; body?: string }>('roles'),
  });
  useEffect(() => {
    if (ready || !history.data || history.isFetching || history.isError) return;
    if (sessionId) {
      // A revision conflict must never resume another tab's last choice.
      const reloaded = history.data.sessions.find((s) => s.id === sessionId && s.bookKey === bookKey);
      if (reloaded) {
        switchChat(reloaded);
        setErrorMsg('此会话已在别处更新，请核对后继续。');
      } else {
        setReady(true);
        setCurrent((s) => s && {...s, readOnly: true});
        setErrorMsg('此会话暂时不可用，请核对原草稿或新开对话。');
      }
    } else switchChat(resumeChat(bookKey, history.data.sessions));
  }, [ready, history.data, history.isFetching, history.isError, bookKey]);

  useEffect(() => {
    setQuote(initialQuote?.trim());
  }, [initialQuote, initialQuoteCfi]);

  const scroll = useChatScroll(current?.id ?? '', tip, streaming);

  const displayedMessages = visibleMessages(messages, tip);
  const refs = useChatReferences(sessionId, bookKey, displayedMessages, tip, reset);
  const imageScope = JSON.stringify([refs.scope, fileSha256]);
  const attachment = useChatImage(imageScope);
  const [compressing, setCompressing] = useState(false);
  const compress = async () => {
    if (!current || current.readOnly || !ready || streaming || compressing) return;
    setCompressing(true);
    setErrorMsg(null);
    try {
      const result = await compressBranch(current, tip, options);
      setCurrent(result.session);
      setMessages(result.session.messages);
      revision.current = result.seq;
      setNotice('已压缩当前分支的早期对话，历史原文已保留。');
      void queryClient.invalidateQueries({ queryKey: ['aiSessions'] });
    } catch (err) {
      if (err instanceof ApiError && err.status === 409) {
        setReady(false);
        void history.refetch();
      }
      setErrorMsg(String((err as Error).message || err));
    } finally {
      setCompressing(false);
    }
  };
  const handleSend = async (resend?: Resend) => {
    const retry = resend?.retryMessageId;
    const text = resend?.content ?? refs.question(draft);
    if ((!resend && composer.stale) || !text.trim() || compressing || streaming || !ready || current?.readOnly) return;
    const tools = conversationTools(options, queryClient.getQueryData(['servicesConfig']));
    if (typeof tools === 'string') {
      setErrorMsg(tools);
      return;
    }
    setErrorMsg(null);

    const nowMs = Date.now();
    if (attachment.reading) return;
    const userMsg: AiChatMessage = {
      ...(resend
        ? resend.image
          ? { reuseImageOf: resend.source.id }
          : {}
        : attachment.upload
          ? { upload: attachment.upload }
          : {}),
      id: `m_${nowMs}_u`,
      role: 'user',
      content: resend?.content ?? refs.attach(quote ? '「' + quote + '」\n' + text : text),
      timestampMs: nowMs,
    };
    setNotice('');
    const nextMessages = [...messages, userMsg];
    assistance.reset();
    setRequestId('');
    setStreaming(true);
    setStreamSteps(undefined);
    setStreamText('');
    setStreamCitations([]);

    const library = libraryStorageKey('chat');
    const ac = new AbortController();
    abortRef.current = ac;
    let chapterText = '';
    if (scope === 'current_chapter') {
      try {
        chapterText = await getChapterText();
      } catch {
        chapterText = '';
      }
    }

    let finalAssistantText = '';
    let finalCitations: AiCitation[] = [];
    let finalModel: string | undefined;
    let interrupted: AiChatMessage['interruption'];

    let finalId: string | undefined;
    try {
      if (ac.signal.aborted || library !== libraryStorageKey('chat')) return;
      const checkpoint = retry ? undefined : preparedSummary(current, tip);
      if (ac.signal.aborted || library !== libraryStorageKey('chat')) return;
      const turn =
        retry && current?.revision
          ? { seq: current.revision, session: current }
          : await api.upsertAiSession(sessionId, {
              ...current,
              ...(checkpoint ? { contextSummary: checkpoint } : {}),
              messages: nextMessages,
              continueFrom: tip ?? messages.length - 1,
              revision: revision.current,
              roleId,
              scope,
              bookKey,
              title: current?.title ?? `《${bookTitle}》· ${text.slice(0, 20)}`,
            });
      if (!resend) {
        refs.committed(sessionId);
        clearSubmitted(sessionId, !ac.signal.aborted);
      }
      resend?.onSaved?.();
      if (ac.signal.aborted || library !== libraryStorageKey('chat')) return;
      setCurrent(turn.session);
      rememberChat(bookKey, sessionId);
      revision.current = turn.seq;
      if (!resend) {
        attachment.remove();
        setQuote(undefined);
      }
      if (checkpoint) setNotice('已使用此分支的后台摘要，历史原文已保留。');
      setOptions((prev) => ({ ...prev, memory: undefined, additionalMemories: undefined, discussionGrant: undefined, replyGrant: undefined }));
      if (!retry) {
        setTip(undefined);
        setMessages(
          turn.session?.messages?.length === nextMessages.length ? turn.session.messages : nextMessages,
        );
      }
      await api.streamAiChat(
        {
          sessionId,
          revision: turn.seq,
          sessionTitle: `《${bookTitle}》· ${text.slice(0, 20)}`,
          bookKey,
          scope,
          chapterTitle,
          chapterText,
          selectedText: resend ? undefined : quote,
          selectedCfi: !resend && quote ? initialQuoteCfi : undefined,
          roleId,
          ...tools,
          discussionGrant: (scope === 'notes' || options.searchNotes) && options.discussionGrant === bookKey
              ? bookKey : undefined,
          replyGrant: (scope === 'notes' || options.searchNotes) && options.discussionGrant === bookKey && options.replyGrant === bookKey
              ? bookKey : undefined,
          currentCfi,
          fileSha256,
          utcOffsetMinutes: -new Date().getTimezoneOffset(),
          messages: modelContext([...displayedMessages, userMsg], checkpoint ?? current?.contextSummary),
          pinnedReferences: refs.pinIds,
          sendImage: resend ? resend.image : !!attachment.upload,
          retryMessageId: retry,
          persistMessages: retry
            ? undefined
            : nextMessages.map(({ id, role, content }) => ({ id, role, content })),
        },
        {
          onMemory: (added) => {
            setNotice((s) =>
              [s, added == null ? '自动记忆未完成，回答已保存。' : '已保存 ' + added + ' 条个人记忆。']
                .filter(Boolean)
                .join(' '),
            );
            void queryClient.invalidateQueries({ queryKey: ['readingData', 'memories'] });
          },
          onTrim: (removed) =>
            setNotice('本次超出上下文上限，略去较早的 ' + removed + ' 条消息，历史原文已保留。'),
          onStarted: (id) => {
            if (!ac.signal.aborted) setRequestId(id);
          },
          onToolSteps: (steps) => {
            if (!ac.signal.aborted && library === libraryStorageKey('chat')) setStreamSteps(steps);
          },
          onCitations: (cits) => {
            finalCitations = cits;
            setStreamCitations(cits);
          },
          onDelta: (chunk) => {
            finalAssistantText += chunk;
            setStreamText((prev) => prev + chunk);
          },
          onDone: (d) => {
            setStreamSteps(undefined);
            finalAssistantText = d.text || finalAssistantText;
            finalCitations = d.citations.length ? d.citations : finalCitations;
            finalModel = d.model;
            interrupted = d.interruption;
            finalId = d.messageId;
            revision.current = d.revision ?? revision.current;
            if (!ac.signal.aborted)
              void assistance.run(sessionId, d, messages.length === 0, async (before, after) => {
                const latest = (await history.refetch()).data?.sessions.find((s) => s.id === sessionId);
                if (
                  openSession.current !== sessionId ||
                  revision.current !== before ||
                  latest?.revision !== after
                )
                  return;
                revision.current = after;
                setCurrent(latest);
                setMessages(latest.messages);
              });
          },
          onError: (msg) => setErrorMsg(msg),
        },
        ac.signal,
      );

      if (finalAssistantText && finalId) {
        const id = finalId;
        setTip(undefined);
        setMessages((prev) => [
          ...prev,
          {
            id,
            ...(retry && resend ? { parent: messages.findIndex((m) => m.id === resend.source.id) } : {}),
            role: 'assistant',
            content: finalAssistantText,
            citations: finalCitations,
            model: finalModel,
            interruption: interrupted,
            timestampMs: Date.now(),
          },
        ]);
        const latest = (await history.refetch()).data?.sessions.find((s) => s.id === sessionId);
        if (!ac.signal.aborted && latest && latest.revision === revision.current) {
          setCurrent(latest);
          setMessages(latest.messages);
        }
      }
    } catch (err) {
      if (err instanceof ApiError && ['search_changed', 'web_agent_changed', 'bad_agent'].includes(err.code)) {
        void queryClient.invalidateQueries({ queryKey: ['servicesConfig'] });
      } else if (err instanceof ApiError && err.status === 409) {
        setReady(false);
        void history.refetch();
      }
      if ((err as Error).name !== 'AbortError') {
        setErrorMsg(String((err as Error).message || err));
      }
    } finally {
      void queryClient.invalidateQueries({ queryKey: ['aiSessions'] });
      setStreaming(false);
      setStreamText('');
      setStreamCitations([]);
      abortRef.current = null;
    }
  };

  return (
    <div className="anx-book-chat @container flex h-full min-h-0 flex-col overflow-y-auto">
      {preview && (
        <CitationPreview
          citation={preview}
          onClose={() => setPreview(undefined)}
          currentBook={bookKey}
          onContinue={(item) => {
            onJumpToLocator(item.locator);
            onClose();
          }}
        />
      )}
      {/* Header */}
      <div
        data-reader-grip
        className="flex shrink-0 items-center gap-1 border-b px-3 py-1.5"
        style={{ borderColor: 'var(--anx-outline-variant)' }}
      >
        <div className="mr-auto flex items-center gap-2 font-semibold text-[15px]">
          <Sparkles size={16} style={{ color: 'var(--anx-primary)' }} />
          AI 对话
        </div>
        <ChatDisplay display={display} book latest={scroll.latest} />
        <button type="button" aria-label="关闭书内 AI 对话" onClick={onClose} className="rounded-lg p-1 opacity-70 hover:opacity-100">
          <X size={16} />
        </button>
      </div>

      {/* Scope & Role Controls */}
      <div
        className="anx-chat-tools min-h-14 max-h-[34%] space-y-2 overflow-auto border-b px-3 py-2.5 text-[12px] @2xl:grid @2xl:grid-cols-2 @2xl:gap-1.5 @2xl:space-y-0"
        style={{ borderColor: 'var(--anx-outline-variant)' }}
      >
        {!ready && history.isError ? (
          <button type="button" onClick={() => void history.refetch()}>
            对话加载失败，点击重试
          </button>
        ) : (
          <select
            aria-label="本书对话"
            className="w-full rounded-lg border px-2 py-2 text-sm"
            style={{ background: 'var(--anx-surface)', borderColor: 'var(--anx-outline-variant)' }}
            disabled={!ready || streaming || compressing}
            value={current?.id ?? ''}
            onChange={(e) => switchChat(history.data?.sessions.find((s) => s.id === e.target.value))}
          >
            <option value="">{ready ? '新对话' : '正在读取对话…'}</option>
            {current && !history.data?.sessions.some((s) => s.id === current.id) && (
              <option value={current.id}>{current.customTitle || current.title || '当前对话'}</option>
            )}
            {history.data?.sessions.map((s) => (
              <option key={s.id} value={s.id}>
                {s.customTitle || s.title || '未命名对话'}
              </option>
            ))}
          </select>
        )}
        <div
          className="grid grid-cols-3 gap-1 rounded-xl p-0.5"
          style={{ backgroundColor: 'var(--anx-surface)' }}
        >
          {(
            [
              ['current_chapter', '本章'],
              ['whole_book', '全书'],
              ['notes', '笔记'],
            ] as const
          ).map(([val, label]) => (
            <button
              key={val}
              type="button"
              data-testid={`inbook-ai-scope-${val}`}
              onClick={() => {
                setScope(val);
                setOptions((prev) => ({...prev, discussionGrant: undefined, replyGrant: undefined}));
              }}
              className="rounded-lg py-1 font-medium"
              style={{
                backgroundColor: scope === val ? 'var(--anx-primary-container)' : 'transparent',
                color: scope === val ? 'var(--anx-on-primary-container)' : 'var(--anx-on-surface-variant)',
              }}
            >
              {label}
            </button>
          ))}
        </div>

        <div className="grid grid-cols-1 gap-1.5 @2xl:col-span-2 @2xl:flex @2xl:flex-wrap @2xl:items-center">
          <select
            value={roleId}
            onChange={(e) => setRoleId(e.target.value)}
            className="rounded-lg border px-2 py-1 text-[11.5px] outline-none"
            style={{
              backgroundColor: 'var(--anx-surface)',
              borderColor: 'var(--anx-outline-variant)',
            }}
          >
            <option value="">跟随默认</option>
            {Object.entries(builtinRoles).map(([id, label]) => (
              <option key={id} value={id}>
                {label}
              </option>
            ))}
            {(rolesQuery.data?.items ?? []).map((r) => (
              <option key={r.id} disabled={r.hasConflict} value={r.id}>
                {r.data.name || r.id}
              </option>
            ))}
          </select>
          <BranchPicker
            session={current}
            tip={tip}
            disabled={streaming || compressing}
            onSelect={(i) => {
              clearTemporary();
              setTip(i);
              setOptions({});
              setNotice('');
            }}
          />
          {current && displayedMessages.length >= 3 && (
            <button
              type="button"
              className="justify-self-start rounded-lg border px-2 py-1 text-sm"
              disabled={streaming || compressing || !ready || current.readOnly}
              onClick={() => void compress()}
            >
              {compressing ? '压缩中…' : '压缩上下文'}
            </button>
          )}
          <ReadingTools
            bookKey={bookKey}
            notesScope={scope === 'notes'}
            format={format}
            hasLocation={!!currentCfi}
            conversation
            options={options}
            change={(next) => {
              if (next.webSearch !== options.webSearch || next.webAgent !== options.webAgent) setErrorMsg(null);
              setOptions(next);
            }}
            hasBook
            disabled={streaming || !!current?.readOnly}
          />
        </div>
      </div>

      <RecalledTurns sessionId={sessionId} messages={displayedMessages} />
        {notice && (
        <small className="block px-4 py-1" role="status">
          {notice}
        </small>
      )}
      <div ref={scroll.viewport} data-chat-scroll="book" className="min-h-24 flex-1 overflow-y-auto p-3.5 [overflow-anchor:none]">
        <div ref={scroll.content} className="space-y-3 [overflow-wrap:anywhere]" style={{fontSize:display.values.font}}>
        {displayedMessages.map((m) => (
          <div
            data-chat-row={m.id}
            key={JSON.stringify([sessionId, m.id])}
            className="rounded-xl border px-3 py-2.5 leading-relaxed"
            style={{
              backgroundColor: m.role === 'user' ? 'var(--anx-primary-container)' : 'var(--anx-surface)',
              color: m.role === 'user' ? 'var(--anx-on-primary-container)' : 'var(--anx-on-surface)',
              borderColor: m.role === 'user' ? 'transparent' : 'var(--anx-outline-variant)',
            }}
          >
            <div data-chat-answer={m.role === 'assistant' || undefined}>
              <InteractiveReply message={m} onCite={setPreview}
                onPick={!ready || streaming || compressing || current?.readOnly || composer.stale
                  ? undefined : (text) => setDraft([draft, text].filter(Boolean).join('\n'))} />
            </div>
            <MessageExtras message={m} />
            <SaveReplyNote message={m} book={current?.bookKey === bookKey ? {bookKey,title:bookTitle} : undefined}
              disabled={!ready || streaming || compressing || !!current?.readOnly}/>
            <TurnResults
              session={current}
              message={m}
              grants={options.grants}
              disabled={!ready || streaming || compressing || !!current?.readOnly}
              onDraft={(text) => setDraft([draft, text].filter(Boolean).join('\n'))}
              onApplied={async () => {
                const latest = (await history.refetch()).data?.sessions.find((s) => s.id === sessionId);
                if (
                  !latest?.revision ||
                  sessionId !== openSession.current ||
                  latest.revision < revision.current
                )
                  return;
                setCurrent(latest);
                revision.current = latest.revision;
                setMessages(latest.messages);
              }}
            />
            {m.interruption && (
              <small>{m.interruption === 'stopped' ? '已停止' : '生成中断'}{m.content.trim() && ' · 已保留部分回复'}</small>
            )}
            {m.role === 'assistant' && m.citations && m.citations.length > 0 && (
              <div
                className="mt-2 flex flex-wrap gap-1 border-t pt-2"
                style={{ borderColor: 'var(--anx-outline-variant)' }}
              >
                {m.citations.map((c) => (
                  <button
                    key={`${c.index}-${c.locator}`}
                    type="button"
                    data-testid={`inbook-ai-citation-${c.index}`}
                    onClick={() => {
                      setPreview(c);
                    }}
                    className="flex items-center gap-1 rounded-lg border px-2 py-0.5 text-[11px]"
                    style={{
                      backgroundColor: 'var(--anx-surface-container)',
                      borderColor: 'var(--anx-outline-variant)',
                    }}
                    title={c.excerpt}
                  >
                    <BookOpen size={11} style={{ color: 'var(--anx-primary)' }} />
                    <span>
                      [{c.index}] {c.chapter || '定位'}
                    </span>
                    <ExternalLink size={10} className="opacity-60" />
                  </button>
                ))}
              </div>
            )}
            <TurnActions
              message={m}
              sessionId={sessionId}
              path={displayedMessages}
              disabled={!ready || streaming || compressing || !current?.revision || !!current.readOnly}
              submit={handleSend}
            />
            {m.role === 'assistant' && onSaveAsThought && (
              <div className="mt-2 flex justify-end">
                <button
                  type="button"
                  onClick={async () => {
                    const src = m.citations?.find(
                      (c) => c.bookKey === bookKey && c.locator.startsWith('epubcfi('),
                    );
                    await onSaveAsThought({
                      cfi: src?.locator || currentCfi,
                      chapter: src?.chapter || chapterTitle,
                      content: src?.excerpt || chapterTitle || bookTitle,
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
          <div data-chat-row="streaming"
            className="rounded-xl border px-3 py-2.5 leading-relaxed"
            style={{
              backgroundColor: 'var(--anx-surface)',
              borderColor: 'var(--anx-outline-variant)',
            }}
          >
            <div className="whitespace-pre-wrap break-words">
              <ToolSteps steps={streamSteps} live />
              <ReadingMarkdown text={streamText || '正在流式生成回答…'} />
            </div>
            {streamCitations.length > 0 && (
              <div
                className="mt-2 flex flex-wrap gap-1 border-t pt-2"
                style={{ borderColor: 'var(--anx-outline-variant)' }}
              >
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
            {!streaming && <ToolSteps steps={streamSteps} />}
          </div>
        )}
        {!streaming &&
          assistance.render(sessionId, displayedMessages.at(-1), (q) =>
            setDraft(draft ? draft + '\n' + q : q),
          )}
        </div>
      </div>

      {quote && (
        <div
          className="anx-chat-quote mx-3 flex items-start gap-2 rounded-xl p-3 text-sm"
          style={{ background: 'var(--anx-surface-container)' }}
        >
          <span className="line-clamp-3 flex-1">「{quote}」</span>
          <button type="button" aria-label="移除选文" onClick={() => setQuote(undefined)}>
            ×
          </button>
        </div>
      )}
      {composer.alternatives(!ready || streaming, clearTemporary)}
      <ChatReferences key={refs.scope} refs={refs} disabled={!ready || streaming || compressing || !!current?.readOnly} />
      {attachment.warning && (
        <div role="alert" className="mx-3 my-1 text-sm">
          {attachment.warning}
        </div>
      )}
      {/* Composer */}
      <form
        onSubmit={(e) => {
          e.preventDefault();
          void handleSend();
        }}
        className="flex items-end gap-1.5 border-t p-3"
        style={{ borderColor: 'var(--anx-outline-variant)' }}
      >
        <ChatImage
          key={imageScope}
          draft={attachment}
          capturePage={capturePage}
          pageKey={format?.toLowerCase() === 'pdf' ? currentCfi : undefined}
          disabled={!ready || streaming || compressing || !!current?.readOnly}
        />
        <MessageInput
          scope={composer.slot}
          data-testid="inbook-ai-input"
          value={draft}
          onChange={setDraft}
          disabled={!ready || current?.readOnly}
          placeholder={
            current?.readOnly
              ? '此会话有未完成的记录或无法识别的分支，请在原设备核对。'
              : quote
                ? '想问这段话的什么问题？'
                : '输入消息…'
          }
        />
        {streaming ? (
          <button
            type="button"
            disabled={!requestId}
            onClick={() => void stopReply()}
            className="flex h-9 w-9 shrink-0 items-center justify-center rounded-xl bg-red-500 text-white"
            title="停止生成"
          >
            <Square size={14} />
          </button>
        ) : (
          <button
            type="submit"
            data-testid="inbook-ai-send-btn"
            disabled={composer.stale || (!draft.trim() && !refs.hasItems) || compressing || !ready || current?.readOnly}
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
