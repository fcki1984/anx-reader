import { notify } from '../components/Notifications';
import { ChatAdd, ChatMore, LatestMessage, toggleMessageActions } from '../components/ChatMenu';
import { useChatBranches } from '../components/ChatBranches';
import { useReplyView, promptPath } from '../components/useReplyView';
import { ChatModelPicker } from '../components/ChatModelPicker';
import { useChatModel } from '../api/chatModel';
import { ChatSessionList, SessionExports } from '../components/ChatSessionList';
import { ReferenceDialog } from './ReferenceDialog';
import { ChatDisplay, useChatDisplay } from '../components/ChatDisplay';
import { useChatScroll } from '../components/useChatScroll';
import { SaveReplyNote } from '../components/SaveReplyNote';
import { TurnActions, type Resend } from '../components/TurnActions';
import { ChatReferences, useChatReferences } from '../components/ChatReferences';
import { MessageInput } from '../components/MessageInput';
import { ChatImage, AttachedImage, useChatImage } from '../components/ChatImage';
import { useTurnAssistance } from '../components/TurnAssistance';
import { preparedSummary } from '../api/compaction';
import { RecalledTurns } from '../components/CompressionSettings';
import { conversationChange, visibleMessages } from '../api/context';
import { SessionCompression } from '../components/SessionCompression';
import {
  SessionDetails,
  BranchPicker,
  ConversationReview,
  MessageExtras,
  TurnResults,
  ToolSteps,
} from '../components/ConversationDetails';
import { InteractiveReply } from '../components/InteractiveReply';
import { ReadingMarkdown } from '../components/ReadingMarkdown';
import { ReadingTools, conversationTools } from '../components/ReadingTools';
import { UsedMemories } from '../components/PersonalMemory';
import { useSessionRole } from '../components/SessionRole';
import { forgetToolPermissions, useToolPermissions } from '../components/ToolPermissions';
import { CitationPreview } from '../components/CitationPreview';
import { deleteChatDrafts, useChatDraft } from '../api/useChatDraft';
import { draftBranch, imageModelIssue, useChatParts } from '../api/chatDraftParts';
import React, { useEffect, useRef, useState } from 'react';
import { useQuery, useQueryClient } from '@tanstack/react-query';
import { BookmarkPlus, BookOpen, ExternalLink, PanelLeft, Send, Sparkles, Square, X } from 'lucide-react';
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
  getChapterText: (limit: number) => Promise<string>;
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
  const [preview, setPreview] = useState<{ citation: AiCitation; sha?: string }>();
  // The message is refreshed from the server after streaming. Keep only the
  // selected edition, keyed by reply, never the temporary search permission.
  const sourceEditions = useRef(new Map<string, Map<string, string>>());
  const queryClient = useQueryClient();
  const appliedSelection = useRef<string | undefined>(undefined);
  const [scope, setScope] = useState<'current_chapter' | 'whole_book' | 'notes'>('current_chapter');
  const assistance = useTurnAssistance();
  const [messages, setMessages] = useState<AiChatMessage[]>([]);
  const revision = useRef(0);
  const [sessionId, setSessionId] = useState('');
  const showCitation = (message: AiChatMessage, citation: AiCitation) => {
    const sha = sourceEditions.current.get(JSON.stringify([sessionId, message.id]))?.get(citation.bookKey);
    setPreview({ citation, sha });
  };
  const permissions = useToolPermissions(sessionId, { book: true, location: !!currentCfi, format });
  const { options, setOptions } = permissions;
  const [current, setCurrent] = useState<AiSession>();
  const [ready, setReady] = useState(false);
  const [review, setReview] = useState(false);
  // A just-created chat is not in the cached list until the first refetch.
  const listed = useRef(false);
  const [managing, setManaging] = useState(false);
  const openSession = useRef(sessionId);
  openSession.current = sessionId;
  const history = useQuery({
    queryKey: ['aiSessions', 'book', bookKey],
    queryFn: () => api.listAiSessions({ bookKey }),
    refetchInterval: (query) =>
      query.state.data?.sessions.some((s) => s.id === sessionId && s.replying) ? 2500 : false,
    select: (data) => ({ sessions: data.sessions.filter((s) => s.bookKey === bookKey && !s.archived) }),
    refetchOnMount: 'always',
  });
  const [reset, resetPending] = React.useReducer((i) => i + 1, 0);
  const clearTemporary = () => {
    resetPending();
    setPreview(undefined);
  };
  const switchChat = (session?: AiSession) => {
    if (sessionId) clearTemporary();
    assistance.reset();
    setOptions({});
    chatModel.reset();
    revision.current = session?.revision ?? 0;
    listed.current = !!session;
    setReview(false);
    setSessionId(session?.id ?? `book_ai_${Date.now()}_${Math.random().toString(36).slice(2, 9)}`);
    reply.clear();
    setTip(session?.activeTip);
    setNotice('');
    setCurrent(session);
    role.reset();
    setScope(
      session?.scope === 'notes' || session?.scope === 'whole_book' ? session.scope : 'current_chapter',
    );
    setMessages(session?.messages ?? []);
    setStreamSteps(undefined);
    setErrorMsg(null);
    setReady(true);
    rememberChat(bookKey, session?.id ?? '');
  };
  // A metadata-only write must not reopen the chat, change branches or
  // clear the composer. Ignore late replies if a different turn has won.
  function applySessionUpdate(before: AiSession, seq: number, saved?: AiSession) {
    if (before.id !== openSession.current || before.revision !== revision.current) return;
    const apply = (next?: AiSession) => {
      if (
        !next ||
        next.id !== openSession.current ||
        next.bookKey !== bookKey ||
        next.revision !== seq ||
        revision.current !== before.revision
      )
        return;
      revision.current = seq;
      setCurrent(next);
      setMessages(next.messages);
    };
    if (saved) apply(saved);
    else void history.refetch().then(({ data }) => apply(data?.sessions.find((s) => s.id === before.id)));
  }
  const composer = useChatDraft(current?.id ?? '', bookKey);
  const { draft, setDraft, clearSubmitted } = composer;
  const [tip, setTip] = useState<number>();
  const [notice, setNotice] = useState('');
  const [streaming, setStreaming] = useState(false);
  const [streamText, setStreamText] = useState('');
  const [streamSteps, setStreamSteps] = useState<AiChatMessage['toolSteps']>();
  const [streamCitations, setStreamCitations] = useState<AiCitation[]>([]);
  const [errorMsg, setErrorMsg] = useState<string | null>(null);

  const abortRef = useRef<AbortController | null>(null);
  const [requestId, setRequestId] = useState('');
  React.useLayoutEffect(
    () => () => {
      abortRef.current?.abort();
      openSession.current = '';
    },
    [],
  );
  async function stopReply() {
    const active = abortRef.current;
    try {
      await api.stopReply(requestId);
    } catch {
      if (active && active === abortRef.current) setErrorMsg('未能确认停止，请检查连接和会话记录。');
    }
  }
  const display = useChatDisplay();

  const role = useSessionRole(current, applySessionUpdate, (before) => {
    if (openSession.current === before.id && revision.current === before.revision) setReady(false);
  });
  const roleId = role.id;
  const parts = useChatParts(composer.slot, draftBranch(messages, tip), fileSha256);
  const quote = parts.value.quote?.text;
  useEffect(() => {
    if (!ready) return;
    const text = initialQuote?.trim();
    const selection = JSON.stringify([bookKey, text, initialQuoteCfi]);
    if (appliedSelection.current === selection) return;
    appliedSelection.current = selection;
    if (text) parts.update({ quote: { text, cfi: initialQuoteCfi } });
  }, [ready, initialQuote, initialQuoteCfi, bookKey]);

  const scroll = useChatScroll(current?.id ?? '', tip, streaming);

  const reply = useReplyView();
  const refresh = async () => {
    const result = await history.refetch();
    return result.isSuccess ? result.data.sessions.find((s) => s.id === sessionId) : undefined;
  };
  const path = visibleMessages(messages, tip);
  const view = reply.render(
    current,
    path,
    streaming,
    {
      id: 'streaming',
      role: 'assistant',
      toolSteps: streamSteps,
      citations: streamCitations,
      content: streamText || '正在生成回复…',
    },
    refresh,
  );
  const displayedMessages = view.rows;
  const lastAnswer = displayedMessages.filter((m) => m.role === 'assistant').at(-1);
  const refs = useChatReferences(sessionId, bookKey, displayedMessages, parts, tip, reset);
  const imageScope = JSON.stringify([refs.scope, fileSha256]);
  const attachment = useChatImage(imageScope, parts);
  const modelConfig = useQuery({
    queryKey: ['servicesConfig'],
    queryFn: () => api.getServicesConfig(),
  });
  const chatModel = useChatModel(current, modelConfig, () => setErrorMsg(null));
  const [compressing, setCompressing] = useState(false);
  const branches = useChatBranches(
    current,
    tip,
    streaming || view.waiting || compressing || role.pending || !ready,
    (saved, index) => {
      clearTemporary();
      reply.clear();
      assistance.reset();
      setCurrent(saved);
      revision.current = saved.revision ?? 0;
      setMessages(saved.messages);
      setTip(index);
      setReview(false);
      setOptions({});
      setNotice('');
    },
    switchChat,
    setErrorMsg,
  );
  const turnBusy = streaming || view.waiting || branches.saving;
  React.useLayoutEffect(() => {
    if (!history.data || history.isFetching || history.isError || streaming || compressing || role.pending)
      return;
    if (!sessionId) {
      switchChat(resumeChat(bookKey, history.data.sessions));
      return;
    }
    // Never use another tab's most recent chat for a refresh or a conflict.
    const latest = history.data.sessions.find((s) => s.id === sessionId);
    const unavailable = '此会话暂时不可用，请核对原草稿或新开对话。';
    if (!latest) {
      if (!ready || (listed.current && current && !current.readOnly)) {
        setReady(true);
        setCurrent((s) => s && { ...s, readOnly: true });
        setErrorMsg(unavailable);
      }
      return;
    }
    listed.current = true;
    const seq = latest.revision ?? 0;
    if (
      seq < revision.current ||
      (ready &&
        seq === revision.current &&
        current?.revision === latest.revision &&
        !!current?.readOnly === !!latest.readOnly &&
        !!current?.replying === !!latest.replying)
    )
      return;

    // Apply the revision and its full transcript together. Calling switchChat
    // here would discard local choices, in-progress file reads and the tip.
    const change =
      current?.activeTip !== latest.activeTip && messages.length === latest.messages.length
        ? 'branch'
        : conversationChange(messages, latest.messages);
    if (
      change !== 'metadata' &&
      (change === 'branch' ||
        tip !== undefined ||
        draft ||
        quote ||
        refs.hasItems ||
        attachment.image ||
        attachment.reading ||
        composer.stale)
    ) {
      if (change === 'branch' || tip !== undefined) {
        clearTemporary();
        setTip(latest.activeTip);
        setOptions({});
      }
      setReview(true);
    }
    revision.current = seq;
    setCurrent(latest);
    setMessages(latest.messages);
    if (!ready) {
      setReady(true);
      setErrorMsg('此会话已在别处更新，请核对后继续。');
    } else setErrorMsg((error) => (error === unavailable ? null : error));
  }, [
    ready,
    history.data,
    history.isFetching,
    history.isError,
    bookKey,
    sessionId,
    current,
    streaming,
    compressing,
    role.pending,
  ]);

  const handleSend = async (resend?: Resend) => {
    const retry = resend?.retryMessageId;
    const text = resend?.content ?? refs.question(draft);
    if (
      turnBusy ||
      review ||
      role.blocked ||
      !!chatModel.issue ||
      (!resend && composer.stale) ||
      !text.trim() ||
      compressing ||
      streaming ||
      !ready ||
      current?.readOnly
    )
      return;
    if (resend ? resend.image : attachment.image) {
      const issue = imageModelIssue(chatModel.request, queryClient.getQueryData(['servicesConfig']));
      if (issue) {
        setErrorMsg(issue);
        return;
      }
    }
    let tools = conversationTools(options, queryClient.getQueryData(['servicesConfig']));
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
    const baseRevision = revision.current;
    assistance.reset();
    setRequestId('');
    if (!resend) attachment.sending(sessionId, userMsg.id);
    const requested = promptPath(path, userMsg, resend);
    reply.start(sessionId, requested, messages);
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
        // Also bound PDF and fallback extractors before building the HTTP request.
        const limit = 6000;
        chapterText = (await getChapterText(limit)).slice(0, limit).replace(/[\uD800-\uDBFF]$/, '');
      } catch {
        chapterText = '';
      }
    }

    let finalAssistantText = '';

    let finalId: string | undefined;
    let committed = false;
    let reported = false;
    function failed(message: string) {
      if (reported || ac.signal.aborted || library !== libraryStorageKey('chat') || !parts.current()) return;
      reported = true;
      const restored =
        committed && !resend && attachment.image && composer.restoreRejected(sessionId, parts.restore);
      setErrorMsg(restored ? message + ' 已保留输入和附图，请核对模型是否支持图片。' : message);
    }
    try {
      if (ac.signal.aborted || library !== libraryStorageKey('chat')) return;
      if (!(await role.verify()) || !(await chatModel.verify())) return;
      // The verification above refreshes the cloud model catalog. Resolve
      // follows again before saving this question, retaining explicit pins.
      tools = conversationTools(options, queryClient.getQueryData(['servicesConfig']));
      if (typeof tools === 'string') {
        failed(tools);
        return;
      }
      const checkpoint = resend ? undefined : preparedSummary(current, tip);
      if (ac.signal.aborted || library !== libraryStorageKey('chat')) return;
      const turn =
        retry && current?.revision
          ? { seq: current.revision, session: current }
          : await api.upsertAiSession(sessionId, {
              ...current,
              ...(checkpoint ? { contextSummary: checkpoint } : {}),
              messages: nextMessages,
              ...(resend ? { editMessageId: resend.source.id } : {}),
              continueFrom: tip ?? messages.length - 1,
              revision: baseRevision,
              roleId,
              scope,
              bookKey,
              title: current?.title ?? `《${bookTitle}》· ${text.slice(0, 20)}`,
            });
      if (!resend && parts.current()) {
        committed = true;
        refs.committed(sessionId);
        parts.consumed();
        clearSubmitted(sessionId, !ac.signal.aborted);
      }
      resend?.onSaved?.();
      if (ac.signal.aborted || library !== libraryStorageKey('chat') || !parts.current()) return;
      reply.update({ revision: turn.seq });
      setCurrent(turn.session);
      rememberChat(bookKey, sessionId);
      revision.current = turn.seq;
      if (checkpoint) setNotice('已使用此分支的后台摘要，历史原文已保留。');
      setOptions((prev) => ({
        ...prev,
        otherBooks: undefined,
        otherBookAgent: undefined,
        memory: undefined,
        additionalMemories: undefined,
        discussionGrant: undefined,
        replyGrant: undefined,
      }));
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
          selectedCfi: !resend && quote ? parts.value.quote?.cfi : undefined,
          roleId,
          ...tools,
          ...chatModel.request,
          ...assistance.startTurn(),
          discussionGrant:
            (scope === 'notes' || options.searchNotes) && options.discussionGrant === bookKey
              ? bookKey
              : undefined,
          replyGrant:
            (scope === 'notes' || options.searchNotes) &&
            options.discussionGrant === bookKey &&
            options.replyGrant === bookKey
              ? bookKey
              : undefined,
          currentCfi,
          fileSha256,
          utcOffsetMinutes: -new Date().getTimezoneOffset(),
          messages: modelContext(requested, checkpoint ?? current?.contextSummary),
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
            setStreamCitations(cits);
          },
          onDelta: (chunk) => {
            finalAssistantText += chunk;
            setStreamText((prev) => prev + chunk);
          },
          onDone: (d) => {
            if (ac.signal.aborted) return;
            reply.update({ final: d, partial: finalAssistantText });
            finalAssistantText = d.text || finalAssistantText;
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
          onError: failed,
        },
        ac.signal,
      );

      if (finalAssistantText && finalId) {
        const id = finalId;
        if (tools.otherBooks?.length) {
          sourceEditions.current.set(
            JSON.stringify([sessionId, id]),
            new Map(tools.otherBooks.map((b) => [b.bookKey, b.fileSha256])),
          );
        }
      }
    } catch (err) {
      if (
        err instanceof ApiError &&
        [
          'search_changed',
          'web_agent_changed',
          'book_agent_changed',
          'bad_agent',
          'chat_model_changed',
          'ai_not_configured',
          'unknown_model',
        ].includes(err.code)
      ) {
        void queryClient.invalidateQueries({ queryKey: ['servicesConfig'] });
      } else if (err instanceof ApiError && err.code === 'role_changed') {
        role.refresh();
      } else if (err instanceof ApiError && err.status === 409) {
        setReady(false);
        void history.refetch();
      }
      if ((err as Error).name !== 'AbortError') {
        failed(String((err as Error).message || err));
      }
    } finally {
      if (abortRef.current !== ac || ac.signal.aborted) return;
      reply.update({ partial: finalAssistantText });
      void reply
        .check(async () => {
          const latest = await refresh();
          if (
            latest &&
            !ac.signal.aborted &&
            openSession.current === sessionId &&
            (latest.revision ?? 0) >= revision.current &&
            (!finalId || latest.messages.some((m) => m.id === finalId))
          ) {
            revision.current = latest.revision ?? revision.current;
            setCurrent(latest);
            setTip(latest.activeTip);
            setMessages(latest.messages);
          }
          return latest;
        })
        .finally(() => attachment.settled(userMsg.id));
      void queryClient.invalidateQueries({ queryKey: ['aiSessions'], exact: true });
      setStreaming(false);
      abortRef.current = null;
    }
  };

  return (
    <div className="anx-book-chat @container flex h-full min-h-0 flex-col overflow-y-auto">
      {preview && (
        <CitationPreview
          citation={preview.citation}
          sourceSha={preview.sha}
          onClose={() => setPreview(undefined)}
          currentBook={bookKey}
          onContinue={(item) => {
            onJumpToLocator(item.locator);
            onClose();
          }}
        />
      )}
      {managing && (
        <ReferenceDialog title="管理本书对话" guardReaderTouch onClose={() => setManaging(false)}>
          <div className="mb-2 flex items-center justify-between gap-2 px-3">
            <span className="truncate text-xs">《{bookTitle}》</span>
            <button
              type="button"
              className="shrink-0 rounded-xl border px-3 py-1.5"
              onClick={() => {
                switchChat();
                setManaging(false);
              }}
            >
              新对话
            </button>
          </div>
          <div className="flex min-h-0 flex-col overflow-y-auto">
            <ChatSessionList
              history={history}
              books={[{ bookKey, title: bookTitle }]}
              scopedBookKey={bookKey}
              activeSessionId={sessionId}
              activeRevision={current?.revision}
              config={modelConfig.data}
              pinnedLabels={refs.saved.map((item) => item.label)}
              tip={tip}
              busy={!ready || streaming || compressing || role.pending}
              onSelect={(session) => {
                if (session.id !== sessionId) switchChat(session);
                setManaging(false);
              }}
              onUpdated={applySessionUpdate}
              onRemoved={(ids) => {
                deleteChatDrafts(ids);
                forgetToolPermissions(ids);
                if (ids.includes(openSession.current)) {
                  switchChat();
                  setManaging(false);
                }
              }}
            />
          </div>
        </ReferenceDialog>
      )}
      <div
        data-reader-grip
        style={{ borderColor: 'var(--anx-outline-variant)' }}
        className="grid shrink-0 grid-cols-[auto_1fr_auto_auto] items-center gap-1 border-b px-2 py-1"
      >
        <button
          type="button"
          aria-label="管理本书会话"
          title="会话列表"
          className="grid size-9 place-items-center"
          disabled={!ready || streaming || branches.saving || compressing || role.pending}
          onClick={() => setManaging(true)}
        >
          <PanelLeft size={17} />
        </button>
        {!ready && history.isError ? (
          <button type="button" onClick={() => void history.refetch()}>
            对话加载失败，点击重试
          </button>
        ) : (
          <div className="flex min-w-0 items-center gap-1">
            <select
              aria-label="本书对话"
              className="min-w-0 flex-1 appearance-none rounded-lg px-2 py-2 text-center text-sm font-semibold"
              style={{ background: 'var(--anx-surface)', borderColor: 'var(--anx-outline-variant)' }}
              disabled={!ready || streaming || branches.saving || compressing || role.pending}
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
          </div>
        )}
        <ChatMore key={sessionId}>
          <div className="anx-chat-menu-row">
            <ChatDisplay display={display} book />
            对话显示
          </div>
          {current && (
            <SessionDetails
              key={current.id}
              session={current}
              config={modelConfig.data}
              pinnedLabels={refs.saved.map((item) => item.label)}
              tip={tip}
              disabled={!ready || turnBusy || compressing || role.pending || review}
              onSave={async (s) => {
                const result = await api.upsertAiSession(s.id, s);
                applySessionUpdate(current, result.seq, result.session);
                void history.refetch();
                return result;
              }}
              onRevision={(seq) => applySessionUpdate(current, seq)}
            />
          )}
          {branches.clone}
          {current && (
            <SessionExports
              session={current}
              path={path}
              book={{ bookKey, title: bookTitle }}
              disabled={turnBusy || review || !ready}
              onStatus={setNotice}
            />
          )}
          <BranchPicker
            session={current}
            tip={tip}
            disabled={turnBusy || compressing || role.pending}
            onSelect={branches.select}
          />
          {current && (
            <SessionCompression
              key={'compress-' + current.id}
              session={current}
              tip={tip}
              model={chatModel.request}
              busy={compressing}
              setBusy={setCompressing}
              disabled={!!chatModel.modelIssue || review || turnBusy || role.pending || !ready}
              saved={(s, notice) => {
                if (s.revision) applySessionUpdate(current, s.revision, s);
                setErrorMsg(null);
                setNotice(notice);
              }}
              conflict={() => {
                setReady(false);
                void history.refetch();
                setErrorMsg('会话或模型已在别处更新，请核对后继续。');
              }}
            />
          )}
        </ChatMore>
        <button
          type="button"
          aria-label="关闭书内 AI 对话"
          onClick={onClose}
          className="grid size-8 place-items-center"
        >
          <X size={16} />
        </button>
      </div>

      <RecalledTurns sessionId={sessionId} messages={displayedMessages} />
      {notice && (
        <small className="block px-4 py-1" role="status">
          {notice}
        </small>
      )}
      <div
        ref={scroll.viewport}
        data-chat-scroll="book"
        className="min-h-24 flex-1 overflow-y-auto p-3.5 [overflow-anchor:none]"
      >
        <div
          ref={scroll.content}
          className="space-y-3 [overflow-wrap:anywhere]"
          style={{ fontSize: display.values.font }}
        >
          {displayedMessages.map((m, index) => (
            <div
              onPointerUp={toggleMessageActions}
              data-chat-row={m.id}
              key={JSON.stringify([sessionId, view.rowKey(m.id)])}
              className={
                'w-fit max-w-[94%] rounded-xl border px-3 py-2.5 leading-relaxed ' +
                (m.role === 'user' ? 'ml-auto' : '')
              }
              style={{
                backgroundColor:
                  m.role === 'user' ? 'var(--anx-primary-container)' : 'var(--anx-surface-container)',
                color: m.role === 'user' ? 'var(--anx-on-primary-container)' : 'var(--anx-on-surface)',
                borderColor: m.role === 'user' ? 'transparent' : 'var(--anx-outline-variant)',
              }}
            >
              {m.id === 'streaming' ? (
                <>
                  <ToolSteps steps={m.toolSteps} live />
                  <ReadingMarkdown text={m.content} />
                </>
              ) : (
                <>
                  <div data-chat-answer={m.role === 'assistant' || undefined}>
                    <InteractiveReply
                      message={m}
                      onCite={(citation) => showCitation(m, citation)}
                      onPick={
                        !ready || streaming || compressing || current?.readOnly || composer.stale
                          ? undefined
                          : (text) => setDraft([draft, text].filter(Boolean).join('\n'))
                      }
                    />
                  </div>
                  <MessageExtras message={m} imagePreview={attachment.preview(sessionId, m.id)} />
                  {ready && !streaming && m === lastAnswer && (
                    <UsedMemories sessionId={sessionId} messageId={m.id} book />
                  )}
                  <TurnResults
                    session={current}
                    message={m}
                    grants={options.grants}
                    disabled={!ready || turnBusy || compressing || !!current?.readOnly}
                    onDraft={(text) => setDraft([draft, text].filter(Boolean).join('\n'))}
                    onApplied={() => void history.refetch()}
                  />
                  {m.interruption && (
                    <small>
                      {m.interruption === 'stopped' ? '已停止' : '生成中断'}
                      {m.content.trim() && ' · 已保留部分回复'}
                    </small>
                  )}
                </>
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
                        showCitation(m, c);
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
              {m.id !== 'streaming' && (
                <div className="flex flex-wrap items-center justify-between gap-1">
                  {branches.picker(m)}
                  <SaveReplyNote
                    message={m}
                    book={current?.bookKey === bookKey ? { bookKey, title: bookTitle } : undefined}
                    disabled={!ready || turnBusy || compressing || !!current?.readOnly}
                  />

                  <TurnActions
                    retryQuestion={view.retry}
                    previous={displayedMessages[index - 1]}
                    message={m}
                    sessionId={sessionId}
                    path={displayedMessages}
                    disabled={
                      turnBusy ||
                      review ||
                      role.blocked ||
                      !!chatModel.issue ||
                      !ready ||
                      streaming ||
                      compressing ||
                      !current?.revision ||
                      !!current.readOnly
                    }
                    submit={handleSend}
                  />
                  {m.role === 'assistant' && onSaveAsThought && (
                    <div className="anx-message-actions flex justify-end">
                      <button
                        type="button"
                        onClick={async () => {
                          const src = m.citations?.find(
                            (c) => c.bookKey === bookKey && c.locator.startsWith('epubcfi('),
                          );
                          try {
                            await onSaveAsThought({
                              cfi: src?.locator || currentCfi,
                              chapter: src?.chapter || chapterTitle,
                              content: src?.excerpt || chapterTitle || bookTitle,
                              readerNote: m.content,
                            });
                            notify('已存入本书想法');
                          } catch {
                            notify('未能存为想法。请检查浏览器存储后重试。');
                          }
                        }}
                        className="flex items-center gap-1 text-[11.5px] font-medium"
                        style={{ color: 'var(--anx-primary)' }}
                      >
                        <BookmarkPlus size={12} />
                        存为想法
                      </button>
                    </div>
                  )}
                </div>
              )}
            </div>
          ))}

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
          <button type="button" aria-label="移除选文" onClick={() => parts.update({ quote: undefined })}>
            ×
          </button>
        </div>
      )}
      {composer.alternatives(!ready || streaming, clearTemporary)}
      {view.status}
      {role.issue && (
        <p role="alert" className="px-3 py-1 text-sm">
          {role.issue}，请在「对话参数」中核对角色。
        </p>
      )}
      {attachment.warning && (
        <div role="alert" className="mx-3 my-1 text-sm">
          {attachment.warning}
        </div>
      )}
      {review && <ConversationReview onContinue={() => setReview(false)} />}
      {/* Composer */}
      <form
        onSubmit={(e) => {
          e.preventDefault();
          void handleSend();
        }}
        className="flex items-end gap-1.5 border-t p-3"
        style={{ borderColor: 'var(--anx-outline-variant)' }}
      >
        {/* Re-enable the existing field after the modal closes. Chromium can
            otherwise leave its inner editor read-only on a sheet resize. */}
        <MessageInput
          scope={composer.slot}
          data-testid="inbook-ai-input"
          value={draft}
          onChange={setDraft}
          disabled={!ready || current?.readOnly || !!preview}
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
            disabled={
              turnBusy ||
              review ||
              role.blocked ||
              !!chatModel.issue ||
              composer.stale ||
              attachment.reading ||
              (!draft.trim() && !refs.hasItems && !attachment.image) ||
              compressing ||
              !ready ||
              current?.readOnly
            }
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
      <div className="anx-chat-commands flex shrink-0 items-center gap-1 px-2 pb-1 text-xs">
        <LatestMessage latest={scroll.latest} />
        <AttachedImage draft={attachment} disabled={turnBusy || compressing} />
        <ChatReferences
          key={refs.scope}
          refs={refs}
          disabled={!ready || turnBusy || compressing || !!current?.readOnly}
          add={(picker, attached) => (
            <ChatAdd attached={attached || !!attachment.image}>
              {picker}
              <div className="anx-chat-menu-row">
                <ChatImage
                  key={imageScope}
                  draft={attachment}
                  capturePage={capturePage}
                  pageKey={format?.toLowerCase() === 'pdf' ? currentCfi : undefined}
                  disabled={!ready || turnBusy || compressing || !!current?.readOnly}
                />
              </div>
              <small>关联书籍 · 《{bookTitle}》</small>
            </ChatAdd>
          )}
        />
        <ReadingTools
          model={
            <ChatModelPicker
              book
              model={chatModel}
              disabled={!ready || turnBusy || compressing || !!current?.readOnly}
            />
          }
          parameters={
            <>
              {role.picker(!ready || review || turnBusy || compressing, true)}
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
                      setOptions((prev) => ({ ...prev, discussionGrant: undefined, replyGrant: undefined }));
                    }}
                    className="rounded-lg py-1 font-medium"
                    style={{
                      backgroundColor: scope === val ? 'var(--anx-primary-container)' : 'transparent',
                      color:
                        scope === val ? 'var(--anx-on-primary-container)' : 'var(--anx-on-surface-variant)',
                    }}
                  >
                    {label}
                  </button>
                ))}
              </div>
            </>
          }
          permissions={permissions}
          bookKey={bookKey}
          notesScope={scope === 'notes'}
          format={format}
          hasLocation={!!currentCfi}
          conversation
          options={options}
          change={(next) => {
            if (
              next.webSearch !== options.webSearch ||
              next.webAgent !== options.webAgent ||
              next.bookAgent !== options.bookAgent ||
              next.otherBookAgent !== options.otherBookAgent
            )
              setErrorMsg(null);
            permissions.change(next);
          }}
          hasBook
          disabled={turnBusy || !!current?.readOnly}
        />
      </div>
    </div>
  );
}
