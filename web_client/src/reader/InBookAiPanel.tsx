import type { DraftQuote } from '../api/chatDraftParts';
import { jumpToHit, type ChatTarget } from '../components/conversationSearch';
import { PassageDiscussions } from './PassageDiscussions';
import { cancelTurnLookup, sendTurn, turnAnswerId, turnFocusId } from '../api/aiTurns';
import { operationId } from '../api/readingOutbox';
import { useChatTurns, useSessionTurns, type ReplyFailure } from '../components/BackgroundReply';
import { usedEdition } from '../api/personalMemory';
import { notify } from '../components/Notifications';
import { ChatMore } from '../components/ChatMenu';
import { useChatBranches } from '../components/ChatBranches';
import { useReplyView, promptPath } from '../components/useReplyView';
import { ChatModelPicker } from '../components/ChatModelPicker';
import { useChatModel } from '../api/chatModel';
import { ChatSessionList, SessionExports } from '../components/ChatSessionList';
import { ReferenceDialog } from './ReferenceDialog';
import { useChatDisplay } from '../components/ChatDisplay';
import { BookChatControls, BookChatDivider } from './BookChatControls';
import { useChatScroll } from '../components/useChatScroll';
import { SavePassageAction, SaveReplyNote } from '../components/SaveReplyNote';
import { TurnActions, type Resend } from '../components/TurnActions';
import { useChatReferences } from '../components/ChatReferences';
import { Composer } from '../components/Composer';
import { TurnNavigator, TurnReturn } from '../components/TurnNavigator';
import { useChatImage } from '../components/ChatImage';
import { useTurnAssistance } from '../components/TurnAssistance';
import { consumePreparedSummary, preparedSummary } from '../api/compaction';
import { RecalledTurns } from '../components/CompressionSettings';
import { conversationChange, visibleMessages } from '../api/context';
import { SessionCompression } from '../components/SessionCompression';
import {
  SessionDetails,
  BranchPicker,
  ConversationReview,
  TurnResults,
} from '../components/ConversationDetails';
import { ChatFeedback } from '../components/ChatFeedback';
import { ChatBubble } from '../components/ChatBubble';
import { ReadingTools, conversationTools, turnSearch } from '../components/ReadingTools';
import { UsedMemories } from '../components/PersonalMemory';
import { useSessionRole } from '../components/SessionRole';
import { useToolPermissions } from '../components/ToolPermissions';
import { CitationPreview } from '../components/CitationPreview';
import { deleteChatDrafts, useChatDraft } from '../api/useChatDraft';
import { imageModelIssue, useConversationParts } from '../api/chatDraftParts';
import { usePdfOriginal } from '../api/pdfOriginal';
import { useChatRecovery } from '../api/useChatRecovery';
import React, { useEffect, useRef, useState } from 'react';
import { useQuery, useQueryClient } from '@tanstack/react-query';
import { BookmarkPlus, MessagesSquare, Sparkles, X } from 'lucide-react';
import { api, ApiError, libraryStorageKey } from '../api/client';
import { selectionPayload, selectionPreview, withSelections } from '../api/selectionSource';
import { originalLocation } from '../api/readingOrigin';
import { encodePdfPageCfi } from './locators';
import type { ReadingVisit } from './readingVisit';
import { branchSummary, modelContext } from '../api/context';
import type { AiChatMessage, AiCitation, AiSession, AiTurn } from '../api/types';

interface InBookAiPanelProps {
  readingVisit?: ReadingVisit;
  focusTurn?: AiTurn;
  initialSession?: string;
  capturePage?: import('./pageCapture').CapturePage;
  format?: string;
  pdfPageCount?: number;
  bookKey: string;
  bookTitle: string;
  fileSha256?: string | null;
  chapterTitle: string;
  currentCfi: string;
  initialQuotes?: DraftQuote[];
  initialQuote?: string;
  initialQuoteCfi?: string;
  chapterHref?: string;
  initialQuoteChapter?: string;
  initialQuoteHref?: string;
  initialQuotePosition?: string;
  onQuoteReady?: () => void;
  getChapterText: (limit?: number, origin?: { currentCfi?: string; chapterHref?: string }) => Promise<string>;
  onJumpToLocator: (locator: string) => void;
  onSaveAsThought?: (payload: {
    cfi: string;
    content: string;
    readerNote: string;
    chapter?: string;
  }) => Promise<void>;
  onClose: () => void;
}

// A book visit owns its choice independently of the library chat page.
export function InBookAiPanel(props: InBookAiPanelProps) {
  return <BookConversation key={libraryStorageKey(props.bookKey)} {...props} />;
}

function BookConversation({
  readingVisit,
  focusTurn,
  initialSession,
  capturePage,
  pdfPageCount,
  format,
  bookKey,
  bookTitle,
  fileSha256,
  chapterTitle,
  currentCfi,
  initialQuotes,
  initialQuote,
  initialQuoteCfi,
  chapterHref,
  initialQuoteChapter,
  initialQuoteHref,
  initialQuotePosition,
  onQuoteReady,
  getChapterText,
  onJumpToLocator,
  onSaveAsThought,
  onClose,
}: InBookAiPanelProps) {
  const [localVisit] = useState<ReadingVisit>(() => ({}));
  const visit = readingVisit ?? localVisit;
  // Closing and immediately reopening during the first POST must not
  // create a second chat or select an unrelated item from the history list.
  const [opening, setOpening] = useState(() => visit.pending);
  const [preview, setPreview] = useState<{ citation: AiCitation; sha?: string }>();
  // The message is refreshed from the server after streaming. Keep only the
  // selected edition, keyed by reply, never the temporary search permission.
  const sourceEditions = useRef(new Map<string, Map<string, string>>());
  const queryClient = useQueryClient();
  const appliedSelection = useRef<string | undefined>(undefined);
  const [defaultScope, setScope] = useState('current_chapter');
  const assistance = useTurnAssistance();
  const [messages, setMessages] = useState<AiChatMessage[]>([]);
  const revision = useRef(0);
  const [sessionId, setSessionId] = useState('');
  const showCitation = (message: AiChatMessage, citation: AiCitation, previous?: AiChatMessage) => {
    const selected = selectionPreview(citation, message, previous);
    if (selected) return setPreview(selected);
    const sha = usedEdition(sessionId, message.id, citation.bookKey) ??
      sourceEditions.current.get(JSON.stringify([sessionId, message.id]))?.get(citation.bookKey);
    setPreview({ citation, sha });
  };
  const modelConfig = useQuery({
    queryKey: ['servicesConfig'],
    queryFn: () => api.getServicesConfig(),
  });
  const permissions = useToolPermissions(revision.current ? sessionId : '', {
    book: true, location: !!currentCfi, format, webUrl: modelConfig.data?.search?.baseUrl,
  });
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
  useEffect(() => {
    if (!opening) return;
    let active = true;
    void opening.then(async () => {
      if (!active) return;
      await history.refetch();
      if (active) setOpening(undefined);
    });
    return () => { active = false; };
  }, [opening]);
  const [reset, resetPending] = React.useReducer((i) => i + 1, 0);
  const clearTemporary = () => {
    resetPending();
    setPreview(undefined);
  };
  const switchChat = (session?: AiSession, viewedAnswer?: string) => {
    visit.pending = undefined;
    visit.dispatchedId = undefined;
    visit.sessionId = session?.id;
    visit.viewedAnswer = viewedAnswer;
    if (sessionId) clearTemporary();
    abortRef.current?.abort();
    abortRef.current = null;
    setStreaming(false);
    setStreamText('');
    setStreamCitations([]);
    setRequestId('');
    setOptions({});
    if (!session && (ready || !visit.opened)) chatModel.startNew(bookKey);
    visit.opened = true;
    revision.current = session?.revision ?? 0;
    listed.current = !!session;
    setReview(false);
    setSessionId(session?.id ?? `book_ai_${Date.now()}_${Math.random().toString(36).slice(2, 9)}`);
    reply.clear();
    const needBranch = session && viewedAnswer &&
      !visibleMessages(session.messages, session.activeTip).some(m => m.id === viewedAnswer);
    const leaf = needBranch ? session.leaves?.slice().reverse().find(i =>
      visibleMessages(session.messages, i).some(m => m.id === viewedAnswer)) : undefined;
    setTip(leaf ?? session?.activeTip);
    setNotice('');
    setCurrent(session);
    role.reset();
    setScope(
      !session ? visit.draftScope ?? 'current_chapter' :
        session.scope === 'notes' || session.scope === 'whole_book' ? session.scope : 'current_chapter',
    );
    setMessages(session?.messages ?? []);
    setStreamSteps(undefined);
    if (needBranch && leaf === undefined) {
      visit.viewedAnswer = undefined;
      setReview(true);
      setErrorMsg('原回答已不在此会话中，请核对当前分支和草稿。');
    } else setErrorMsg(null);
    setReady(true);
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
  const composer = useChatDraft(current?.id ?? '', bookKey, visit);
  const { draft, setDraft, clearSubmitted } = composer;
  const [tip, setTip] = useState<number>();
  const [notice, setNotice] = useState('');
  const [streaming, setStreaming] = useState(false);
  const [streamText, setStreamText] = useState('');
  const [streamSteps, setStreamSteps] = useState<AiChatMessage['toolSteps']>();
  const [streamCitations, setStreamCitations] = useState<AiCitation[]>([]);
  const [errorMsg, setErrorMsg] = useState<string | ReplyFailure | null>(null);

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
      await api.stopReply(streaming ? requestId : background.live!.requestId);
    } catch {
      if (active === abortRef.current) setErrorMsg('未能确认停止，请检查连接和会话记录。');
    }
  }
  const display = useChatDisplay();
  const [expanded, setExpanded] = useState(false);

  const role = useSessionRole(current, applySessionUpdate, (before) => {
    if (openSession.current === before.id && revision.current === before.revision) setReady(false);
  });
  const roleId = role.id;
  const sessionTurns = useSessionTurns(current);
  const parts = useConversationParts(composer.slot, bookKey, fileSha256, reset, messages, tip, sessionTurns.turns);
  const [quote] = parts.quotes;
  useEffect(() => {
    if (!ready) return;
    const text = initialQuote?.trim() ?? '';
    if (!text && !initialQuotes?.length) {
      appliedSelection.current = undefined;
      return;
    }
    const selection = JSON.stringify([bookKey, text, initialQuoteCfi, initialQuotes]);
    if (appliedSelection.current === selection) return;
    const incoming = initialQuotes?.length ? initialQuotes : {
      text, cfi: initialQuoteCfi, chapter: initialQuoteChapter ?? chapterTitle,
      href: initialQuoteHref ?? chapterHref, currentCfi: initialQuotePosition ?? currentCfi,
    };
    const appended = composer.appendSelection(parts, incoming);
    if (appended || composer.startSelection(parts, incoming)) {
      appliedSelection.current = selection;
      if (!appended) {
        clearTemporary();
        setOptions(prev => ({ ...prev, otherBooks: undefined }));
      }
      onQuoteReady?.();
    }
  }, [ready, initialQuotes, initialQuote, initialQuoteCfi, initialQuoteChapter, initialQuoteHref, initialQuotePosition,
    bookKey, composer.slot, sessionId]);

  function keepCurrentChoice() {
    cancelTurnLookup(queryClient);
    followed.current = focusTurn;
  }
  function chooseChat(session?: AiSession) {
    keepCurrentChoice();
    if (session?.id === current?.id) return;
    composer.moveSelection(parts, session);
    switchChat(session);
  }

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
      content: streamText || (streamSteps?.length ? '' : requestId ? '正在生成回复…' : '正在发送…'),
    },
    refresh,
    sessionTurns.turns,
  );
  const followed = useRef<AiTurn | undefined>(undefined);
  const targetId = focusTurn && (turnAnswerId(focusTurn) || focusTurn.questionId);
  const onTarget = !focusTurn || followed.current === focusTurn ||
    (sessionId === focusTurn.sessionId && path.some(m => m.id === targetId));
  const background = useChatTurns(sessionTurns, path, streaming, !managing && onTarget,
    history.isFetchedAfterMount && history.isSuccess && !history.isFetching && !view.waiting,
    view.pendingSubmission);
  const displayedMessages = background.recovered ?? view.rows;
  // A finished stream keeps its temporary row while the saved transcript is read.
  const scroll = useChatScroll(
    current?.id ?? '',
    tip,
    streaming || displayedMessages.at(-1)?.id === 'streaming',
  );
  const [hit, setHit] = useState<ChatTarget>();
  function openMatch(session: AiSession, target?: ChatTarget) {
    setManaging(false);
    if (!target) return chooseChat(session);
    keepCurrentChoice();
    const branch = target.answerId ?? target.messageId;
    if (sessionId !== session.id || !path.some(row => row.id === branch)) {
      const active = visibleMessages(session.messages, session.activeTip);
      const leaf = active.some(row => row.id === branch) ? session.activeTip :
        session.leaves?.slice().reverse().find(i => visibleMessages(session.messages, i).some(row => row.id === branch));
      composer.moveSelection(parts, { ...session, activeTip: leaf });
      switchChat(session, branch);
    }
    setHit(target);
  }
  useEffect(() => {
    if (!hit) return;
    if (!jumpToHit(scroll, displayedMessages, hit)) setNotice('未找到命中消息，请重新搜索。');
    setHit(undefined);
  }, [hit, displayedMessages, scroll.jump]);
  const lastAnswer = displayedMessages.filter((m) => m.role === 'assistant').at(-1);
  const refs = useChatReferences(sessionId, bookKey, displayedMessages, parts, tip, reset);
  const imageScope = JSON.stringify([refs.scope, fileSha256]);
  const attachment = useChatImage(imageScope, parts);
  const chatModel = useChatModel(current, modelConfig, () => setErrorMsg(null), ready ? bookKey : null);
  const pdf = usePdfOriginal(parts.draftScope, {
    book: { title: bookTitle, format, fileSha256 }, currentCfi, pageCount: pdfPageCount, allowCopy: !!capturePage,
    grants: options.grants, model: chatModel, config: modelConfig.data,
  });
  const { recordDispatch, recoveredAnswer } = useChatRecovery(
    parts, draft, pdf, permissions, sessionTurns, chatModel.request.chatTarget,
    ready && !current?.readOnly && modelConfig.isSuccess,
  );
  const scope = chatModel.scope || current?.scope || defaultScope;
  const range = { bookKey, scope };
  const scopeIssue = !['current_chapter', 'whole_book', 'notes'].includes(scope);
  const [compressing, setCompressing] = useState(false);
  const branches = useChatBranches(
    current,
    tip,
    streaming || !!background.live || view.waiting || compressing || role.pending || !ready,
    (saved, index) => {
      keepCurrentChoice();
      visit.viewedAnswer = undefined;
      clearTemporary();
      setErrorMsg(null);
      reply.clear();
      setCurrent(saved);
      revision.current = saved.revision ?? 0;
      setMessages(saved.messages);
      setTip(index);
      setReview(false);
      setOptions({});
      setNotice('');
    },
    chooseChat,
    setErrorMsg,
  );
  useEffect(() => {
    if (!focusTurn?.sessionId || !history.isSuccess || history.isFetching || followed.current === focusTurn) return;
    const target = history.data.sessions.find(s => s.id === focusTurn.sessionId);
    if (!target) {
      followed.current = focusTurn;
      setErrorMsg('未找到本书中的对应会话，请到 AI 对话核对。');
      return;
    }
    if (sessionId !== target.id) {
      switchChat(target, turnAnswerId(focusTurn));
      setManaging(false);
      return;
    }
    const update = sessionTurns.turns.find(t => t.submissionId === focusTurn.submissionId);
    const targetTurn = update?.messageId ? update : focusTurn;
    const source = turnFocusId(targetTurn);
    const branch = turnAnswerId(targetTurn) || source;
    visit.viewedAnswer = branch;
    if (branch && !path.some(m => m.id === branch)) {
      const leaf = target.leaves?.find(i => visibleMessages(target.messages, i).some(m => m.id === branch));
      if (leaf !== undefined && leaf !== tip) {
        setErrorMsg(null);
        clearTemporary();
        setOptions({});
        setTip(leaf);
        return;
      }
    }
    followed.current = focusTurn;
    setManaging(false);
    if (source) scroll.jump(source);
  }, [focusTurn, sessionId, history.data, history.isFetching, displayedMessages, path, tip]);
  const turnBusy = streaming || !!background.live || view.waiting || branches.saving;
  React.useLayoutEffect(() => {
    if (!history.data || history.isFetching || history.isError || streaming || compressing || role.pending)
      return;
    if (!sessionId) {
      const explicit = focusTurn?.sessionId ?? initialSession;
      if (opening && explicit === undefined) return;
      const requested = explicit ?? visit.sessionId ?? visit.dispatchedId;
      const session = history.data.sessions.find((s) => s.id === requested);
      const answer = focusTurn ? turnAnswerId(focusTurn) : session?.id === visit.sessionId ? visit.viewedAnswer : undefined;
      switchChat(session, answer);
      if (explicit && !session) setErrorMsg('未找到本书中的对应会话，请到 AI 对话核对。');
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
    const previousPath = visibleMessages(messages, tip);
    const nextPath = visibleMessages(latest.messages, latest.activeTip);
    const completed = (!!recoveredAnswer && recoveredAnswer === nextPath.at(-1)?.id) ||
      current?.replying && !latest.replying && previousPath.at(-1)?.role === 'user' &&
      nextPath.at(-1)?.role === 'assistant' && nextPath.length === previousPath.length + 1 &&
      previousPath.every((m, i) => m.id === nextPath[i]?.id);
    if (completed) setTip(latest.activeTip);
    if (
      !completed && change !== 'metadata' &&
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
    opening,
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
      (scopeIssue && !resend?.retryScope) ||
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
        // Draft issues are shown next to the composer, including before
        // the first message. An edited historical image has its own check.
        setErrorMsg(resend ? issue : null);
        return;
      }
    }
    const search = turnSearch(options, range, resend);
    if (typeof search === 'string') return setErrorMsg(search);
    let tools = conversationTools(search.options, queryClient.getQueryData(['servicesConfig']), search.range);
    setErrorMsg(null);
    if (typeof tools === 'string') {
      if (resend) setErrorMsg(tools);
      return;
    }

    if (!resend && pdf?.issue) return;
    const pdfImagePage = resend || attachment.image ? undefined : pdf?.page;
    const selected = resend ? undefined : quote;
    const original = resend ? originalLocation(resend.source, bookKey, fileSha256) : undefined;
    const searchPassages = resend ? original?.fromSearch : parts.quotes.some(q => q.fromSearch);
    const origin = resend ? original : selected && !searchPassages ? {
      currentCfi: selected.currentCfi, chapterTitle: selected.chapter, chapterHref: selected.href,
    } : { currentCfi, chapterTitle, chapterHref };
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
      content: resend?.content ?? refs.attach(withSelections(parts.quotes, text)),
      timestampMs: nowMs,
    };
    setNotice('');
    const nextMessages = [...messages, userMsg];
    const baseRevision = revision.current;
    setRequestId('');
    keepCurrentChoice();
    const releaseDraft = resend ? undefined : composer.beginSubmission();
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
    let resolveOpening: (() => void) | undefined;
    const pending = !baseRevision ? new Promise<void>(resolve => { resolveOpening = resolve; }) : undefined;
    if (pending) visit.pending = pending;
    function settled(accepted: boolean) {
      if (pending && visit.pending === pending) {
        visit.pending = undefined;
        if (accepted) {
          visit.sessionId = sessionId;
          visit.draftScope = undefined;
        }
      }
      resolveOpening?.();
    }
    let chapterText = searchPassages ? undefined : '';
    if (!searchPassages && origin && search.range.scope === 'current_chapter' && !pdfImagePage &&
      (!original?.pdfImagePage || original.currentCfi === encodePdfPageCfi(original.pdfImagePage))) {
      try {
        // The cloud knows the active model's window, memory and tool framing.
        chapterText = await getChapterText(undefined, resend || selected ? origin : undefined);
      } catch {
        chapterText = '';
      }
    }

    let finalAssistantText = '';

    let finalId: string | undefined;
    let committed = false;
    let reported = false;
    const submissionId = operationId();
    let releaseDispatch: (() => void) | undefined;
    function failed(message: string) {
      if (reported || ac.signal.aborted || library !== libraryStorageKey('chat') || !parts.current()) return;
      reported = true;
      const restored =
        committed && !resend && attachment.image && composer.restoreRejected(sessionId, parts.restore);
      setErrorMsg({ submissionId, message, hint: restored ? '已保留输入和附图，请核对模型是否支持图片。' : undefined });
    }
    try {
      if (library !== libraryStorageKey('chat') || !parts.current()) return;
      if (!(await role.verify()) || !(await chatModel.verify())) return;
      // The verification above refreshes the cloud model catalog. Resolve
      // follows again before saving this question, retaining explicit pins.
      tools = conversationTools(search.options, queryClient.getQueryData(['servicesConfig']), search.range);
      if (typeof tools === 'string') {
        if (!ac.signal.aborted) setErrorMsg(tools);
        return;
      }
      const checkpoint = resend ? undefined : preparedSummary(current, tip);
      if (library !== libraryStorageKey('chat') || !parts.current()) return;
      const sessionWrite = retry ? undefined : {
        ...current,
        id: sessionId,
        contextSummary: checkpoint ?? branchSummary(current, requested),
        messages: nextMessages,
        ...(resend ? { editMessageId: resend.source.id } : {}),
        continueFrom: tip ?? messages.length - 1,
        revision: baseRevision,
        roleId,
        scope,
        bookKey,
        title: current?.title ?? `《${bookTitle}》· ${text.slice(0, 20)}`,
      };
      const recovered = await sendTurn(queryClient, ac.signal,
        {
          submissionId,
          sessionWrite,
          submittedDraft: resend ? undefined : composer.submittedDraft,
          initialTools: !baseRevision ? permissions.initialSettings : undefined,
          retryReadOnlyOf: resend?.retryReadOnlyOf,
          sessionId,
          revision: baseRevision,
          sessionTitle: `《${bookTitle}》· ${text.slice(0, 20)}`,
          bookKey,
          scope: search.range.scope,
          chapterTitle: origin?.chapterTitle,
          chapterHref: origin?.chapterHref,
          chapterText,
          fromSearch: searchPassages || undefined,
          ...selectionPayload(parts.quotes, bookKey, fileSha256, resend),
          roleId,
          ...tools,
          ...chatModel.request,
          verifyTools: (id) => chatModel.current() && !!options.verifyTools?.(baseRevision ? id : undefined),
          ...assistance.startTurn(),
          currentCfi: origin?.currentCfi,
          fileSha256,
          utcOffsetMinutes: -new Date().getTimezoneOffset(),
          messages: modelContext(requested, checkpoint ?? branchSummary(current, requested)),
          pinnedReferences: refs.pinIds,
          sendImage: resend ? resend.image : !!attachment.upload,
          pdfImagePage,
          retryMessageId: retry,
          persistMessages: retry
            ? undefined
            : nextMessages.map(({ id, role, content }) => ({ id, role, content })),
        },
        {
          onDispatch: () => {
            if (pending && visit.pending === pending) visit.dispatchedId = sessionId;
            releaseDispatch = recordDispatch(submissionId, !!resend);
          },
          onAccepted: (turn) => {
            settled(true);
            if (visit.sessionId === sessionId && !ac.signal.aborted) visit.viewedAnswer = undefined;
            releaseDraft?.();
            if (!resend && parts.current()) {
              committed = true;
              pdf?.remove();
              refs.committed(sessionId);
              parts.consumed();
              // Closing detaches the stream but leaves this editor's next
              // question with the new chat. A deliberate switch clears ac.
              clearSubmitted(sessionId, abortRef.current === ac, turn.draftConsumed);
            }
            resend?.onSaved?.();
            if (!baseRevision) {
              chatModel.remember(sessionId);
              if (!permissions.remember(sessionId) && !ac.signal.aborted)
                setErrorMsg('会话工具权限已变化，请核对后继续。');
            }
            if (ac.signal.aborted || library !== libraryStorageKey('chat') || !parts.current()) return;
            reply.update({ revision: turn.revision, submissionId: turn.submissionId });
            if (resend) parts.followResend(submissionId, retry ? undefined : userMsg.id);
            if (turn.session) setCurrent(turn.session);
            revision.current = turn.revision ?? baseRevision;
            if (checkpoint) {
              consumePreparedSummary(sessionId, baseRevision);
              setNotice('已使用此分支的后台摘要，历史原文已保留。');
            }
            if (!resend) setOptions((prev) => ({ ...prev, otherBooks: undefined }));
            if (!retry) {
              setTip(undefined);
              setMessages(
                turn.session?.messages?.length === nextMessages.length ? turn.session.messages : nextMessages,
              );
            }
          },
          onMemory: (added) => {
            if (ac.signal.aborted || added === 0) return;
            setNotice((s) =>
              [s, added == null ? '自动记忆未完成，回答已保存。' : '已保存 ' + added + ' 条个人记忆。']
                .filter(Boolean)
                .join(' '),
            );
            void queryClient.invalidateQueries({ queryKey: ['readingData', 'memories'] });
          },
          onTrim: (removed) =>
            !ac.signal.aborted && setNotice('本次超出上下文上限，略去较早的 ' + removed + ' 条消息，历史原文已保留。'),
          onStarted: (id) => {
            if (!ac.signal.aborted) setRequestId(id);
          },
          onToolSteps: (steps, resetText) => {
            if (ac.signal.aborted || library !== libraryStorageKey('chat')) return;
            if (resetText) {
              finalAssistantText = '';
              setStreamText('');
            }
            setStreamSteps(steps);
          },
          onCitations: (cits) => {
            if (!ac.signal.aborted) setStreamCitations(cits);
          },
          onDelta: (chunk) => {
            if (ac.signal.aborted) return;
            finalAssistantText += chunk;
            setStreamText((prev) => prev + chunk);
          },
          onDone: (d) => {
            if (ac.signal.aborted) return;
            reply.update({ final: d, partial: finalAssistantText });
            if (!d.text && d.interruption === 'stopped') {
              setErrorMsg({ submissionId, message: '已停止，尚未生成回复正文。', stopped: true });
            }
            finalAssistantText = d.text || finalAssistantText;
            followAnswer(d);
          },
          onError: failed,
        },
      );
      if (recovered?.messageId && !ac.signal.aborted) followAnswer(recovered);

      function followAnswer(answer: { messageId?: string; revision?: number }) {
        finalId = answer.messageId;
        if (retry && finalId) parts.followResend(submissionId, finalId);
        revision.current = answer.revision ?? revision.current;
      }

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
      if (ac.signal.aborted) return;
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
      settled(false);
      releaseDraft?.();
      if (!committed) releaseDispatch?.();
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
            if (!retry || finalId) setTip(latest.activeTip);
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
    <div
      data-book-chat-expanded={expanded || undefined}
      style={{ '--anx-chat-size-px': display.values.font + 'px' } as React.CSSProperties}
      tabIndex={-1}
      onKeyDown={(event) => {
        if (['ArrowLeft', 'ArrowRight', 'ArrowUp', 'ArrowDown', 'PageUp', 'PageDown', ' '].includes(event.key))
          event.stopPropagation();
      }}
      className="anx-book-chat @container relative flex h-full min-h-0 flex-col overflow-y-auto"
    >
      {!expanded && <BookChatDivider display={display} />}
      {preview && (
        <CitationPreview
          citation={preview.citation}
          sourceFormat={preview.citation.bookKey === bookKey ? format : undefined}
          sourceSha={preview.sha}
          onClose={() => setPreview(undefined)}
          currentBook={bookKey}
          currentSha={fileSha256}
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
                chooseChat();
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
              onSelect={openMatch}
              onUpdated={applySessionUpdate}
              onRemoved={(ids) => {
                deleteChatDrafts(ids);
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
        data-reader-grip={expanded ? undefined : true}
        style={{ borderColor: 'var(--anx-outline-variant)' }}
        className="anx-book-chat-heading grid shrink-0 items-center border-b"
      >
        <button
          type="button"
          aria-label="管理本书会话"
          title="会话列表"
          className="anx-session-list"
          disabled={!ready || branches.saving || compressing || role.pending}
          onClick={() => setManaging(true)}
        >
          <MessagesSquare size={17} aria-hidden="true" />会话列表
        </button>
        <div className="anx-book-chat-choice">
          {!ready && history.isError ? (
            <button type="button" onClick={() => void history.refetch()}>
              对话加载失败，点击重试
            </button>
          ) : (
            <div className="anx-chat-title flex min-w-0 items-center gap-1">
              <select
                aria-label="本书对话"
                className="min-w-0 flex-1 appearance-none rounded-lg px-2 py-2 text-center text-sm font-semibold"
                style={{ background: 'var(--anx-surface)', borderColor: 'var(--anx-outline-variant)' }}
                disabled={!ready || branches.saving || compressing || role.pending}
                value={current?.id ?? ''}
                onChange={(e) => chooseChat(history.data?.sessions.find((s) => s.id === e.target.value))}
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
          <TurnNavigator scroll={scroll} messages={displayedMessages} summary={branchSummary(current, displayedMessages)} />
        </div>
        {current ? (
          <ChatMore key={sessionId}>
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
            {branches.clone}
            <SessionExports
              session={current}
              path={path}
              book={{ bookKey, title: bookTitle }}
              disabled={turnBusy || review || !ready}
              onStatus={setNotice}
            />
            <BranchPicker
              session={current}
              tip={tip}
              disabled={turnBusy || compressing || role.pending}
              onSelect={branches.select}
            />
            <SessionCompression jump={scroll.jump}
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
          </ChatMore>
        ) : (
          <span />
        )}
        <BookChatControls display={display} expanded={expanded} setExpanded={setExpanded} />
        <button
          type="button"
          aria-label="关闭书内 AI 对话"
          onClick={() => { keepCurrentChoice(); onClose(); }}
          className="grid size-8 place-items-center"
        >
          <X size={16} />
        </button>
      </div>

      {display.failed && (
        <small role="alert" className="px-3">未能保存显示设置，请重新连接云库后核对。</small>
      )}
      <RecalledTurns jump={scroll.jump} sessionId={sessionId} messages={displayedMessages} />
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
            <ChatBubble
              key={JSON.stringify([sessionId, view.rowKey(m.id)])}
              generating={streaming || !!background.live}
              book
              message={m}
              after={background.after.get(m.id)}
              messages={displayedMessages}
              jump={scroll.jump}
              imagePreview={attachment.preview(sessionId, m.id)}
              onJumpCitation={(citation) => showCitation(m, citation, displayedMessages[index - 1])}
              onPick={
                !ready || review || streaming || compressing || current?.readOnly || composer.stale
                  ? undefined
                  : (text) => setDraft([draft, text].filter(Boolean).join('\n'))
              }
              versions={branches.picker(m)}
              retryable={view.retry === m.id}
              extra={
                m.id !== 'streaming' && (
                  <>
                    {ready && !streaming && m.memoryCount === undefined && m === lastAnswer && (
                      <UsedMemories sessionId={sessionId} messageId={m.id} book />
                    )}
                    {background.status(m, handleSend, {
                      disabled: !ready || review || turnBusy || compressing || role.blocked || !!chatModel.issue,
                      bookTitle, scopeIssue,
                    })}
                    <TurnResults
                      session={current}
                      message={m}
                      grants={options.grants}
                      disabled={!ready || turnBusy || compressing || !!current?.readOnly}
                      onDraft={(text) => setDraft([draft, text].filter(Boolean).join('\n'))}
                      onApplied={() => void history.refetch()}
                    />
                  </>
                )
              }
              actions={
                <>
                  <SaveReplyNote
                    message={m}
                    book={current?.bookKey === bookKey ? { bookKey, title: bookTitle, fileSha256 } : undefined}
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
                      scopeIssue ||
                      !ready ||
                      streaming ||
                      compressing ||
                      !current?.revision ||
                      !!current.readOnly
                    }
                    submit={handleSend}
                  />
                  {m.role === 'assistant' && onSaveAsThought && (
                    <SavePassageAction message={m}
                      save={async (selection) => {
                        if (selection && (selection.bookKey !== bookKey || selection.fileSha256 !== fileSha256 ||
                            !selection.locator)) {
                          notify('无法核对原版位置，请用「存为笔记」另存。');
                          return;
                        }
                        const legacy = !selection && (m.legacySelectionText || m.quotedSelection);
                        const src = legacy ? m.citations?.[0] : m.citations?.find(
                          (c) => c.bookKey === bookKey && c.locator.startsWith('epubcfi('),
                        );
                        if (legacy && (!src?.locator || src.bookKey !== bookKey || src.nativeRef)) {
                          notify('旧选文无法核对原位置，请用「存为笔记」另存。');
                          return;
                        }
                        if (legacy && !confirm('旧会话没有记录书籍版本。确认原文位置仍然有效，存为想法？')) return;
                        try {
                          await onSaveAsThought({
                            cfi: selection?.locator || src?.locator || currentCfi,
                            chapter: selection ? selection.chapter : src?.chapter || chapterTitle,
                            content: selection?.text || m.legacySelectionText || src?.excerpt || chapterTitle || bookTitle,
                            readerNote: m.content,
                          });
                          notify('已存入本书想法');
                        } catch {
                          notify('未能存为想法。请重新连接云库后核对。');
                        }
                      }}
                    >
                      <BookmarkPlus size={12} />
                      存为想法
                    </SavePassageAction>
                  )}
                </>
              }
            />
          ))}

          {ready && !review && !composer.stale && !turnBusy && !current?.readOnly &&
            assistance.render(sessionId, displayedMessages.at(-1), sessionTurns.turns, (q) =>
              setDraft(draft ? draft + '\n' + q : q),
            )}
        </div>
      </div>

      {composer.alternatives(!ready || streaming, clearTemporary)}
      {!background.live && !background.unanswered && view.status}
      {scopeIssue && (
        <p role="alert" className="px-3 py-1 text-sm">
          {scope === 'library' ? '「全库检索」' : scope === 'general' ? '「自由对话」' : '原检索范围'}
          在书内不可用。请在「对话参数」中重新选择检索范围，或回到全局对话继续。
        </p>
      )}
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
      <ChatFeedback
        {...background.feedback(errorMsg, displayedMessages, view.errorSteps)}
        model={chatModel}
        config={modelConfig.data}
        range={range}
        options={options}
        image={attachment.image}
        removeImage={attachment.remove}
        stopSearch={() => {
          permissions.change({ ...options, webSearch: undefined, webTrail: undefined });
          setErrorMsg(null);
        }}
      />
      {review && <ConversationReview onContinue={() => setReview(false)} />}
      <TurnReturn scroll={scroll} messages={displayedMessages} />
      {parts.quotes.length > 0 && <PassageDiscussions bookKey={bookKey} fileSha256={fileSha256}
        passages={parts.quotes.map(q => ({ locator: q.cfi ?? '', text: q.text }))}
        sessions={history.data?.sessions} select={openMatch} />}
      <Composer
        book
        input={{
          scope: composer.slot,
          'data-testid': 'inbook-ai-input',
          value: draft,
          onChange: setDraft,
          disabled: !ready || current?.readOnly || !!preview,
          placeholder: current?.readOnly
            ? '此会话有未完成的记录或无法识别的分支，请在原设备核对。'
            : parts.quotes.length > 1
              ? '想问这些选文的什么问题？'
              : quote ? '想问这段话的什么问题？'
              : '输入消息…',
        }}
        permissions={permissions}
        quotes={parts.quotes}
        removeQuote={parts.removeQuote}
        jumpToQuote={(locator) => { keepCurrentChoice(); onJumpToLocator(locator); onClose(); }}
        continueSelecting={() => {
          if (!composer.resumeSelection(parts)) return notify('当前草稿已变化或正在发送，请核对后继续。');
          keepCurrentChoice();
          onClose();
        }}
        refs={refs}
        referencesDisabled={!ready || turnBusy || compressing || !!current?.readOnly}
        image={{
          draft: attachment,
          capturePage,
          pageKey: format?.toLowerCase() === 'pdf' ? currentCfi : undefined,
          disabled: !ready || turnBusy || compressing || !!current?.readOnly,
        }}
        imageScope={imageScope}
        pdf={pdf}
        imageBusy={turnBusy || compressing}
        bookTitle={bookTitle}
        association={<small>关联书籍 · 《{bookTitle}》</small>}
        streaming={streaming || !!background.liveHere}
        send={() => void handleSend()}
        stop={(streaming ? requestId : background.liveHere && background.live?.canStop) ? stopReply : undefined}
        disabled={
          turnBusy ||
          review ||
          role.blocked ||
          !!chatModel.issue ||
          scopeIssue ||
          composer.stale ||
          attachment.reading ||
          (!draft.trim() && !refs.hasItems && !attachment.image) ||
          compressing ||
          !ready ||
          !!current?.readOnly
        }
      >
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
              {role.picker(!ready || review || turnBusy || compressing)}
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
                      if (!current) visit.draftScope = val;
                      chatModel.chooseScope(val);
                      setScope(val);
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
          format={format}
          hasLocation={!!currentCfi}
          options={options}
          change={(next) => {
            if (next.webSearch !== options.webSearch || next.searchBook !== options.searchBook)
              setErrorMsg(null);
            permissions.change(next);
          }}
          hasBook
          disabled={turnBusy || !!current?.readOnly}
        />
      </Composer>
    </div>
  );
}
