import { chatParams, jumpToHit, linkedLeaf, type ChatTarget } from '../components/conversationSearch';
import { pdfSearchTarget } from '../reader/pdfSearch';
import { sendTurn } from '../api/aiTurns';
import { operationId } from '../api/readingOutbox';
import { useChatTurns, useSessionTurns, type ReplyFailure } from '../components/BackgroundReply';
import { ChatMore } from '../components/ChatMenu';
import { useChatBranches } from '../components/ChatBranches';
import { useReplyView, promptPath } from '../components/useReplyView';
import { MessagesSquare } from 'lucide-react';
import { ChatModelPicker } from '../components/ChatModelPicker';
import { useChatModel } from '../api/chatModel';
import { ChatFontButtons, useChatDisplay } from '../components/ChatDisplay';
import { useChatScroll } from '../components/useChatScroll';
import { SaveReplyNote } from '../components/SaveReplyNote';
import { ChatSessionList, SessionExports } from '../components/ChatSessionList';
import { UsedMemories } from '../components/PersonalMemory';
import { useSessionRole } from '../components/SessionRole';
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
  BranchPicker,
  ConversationReview,
  SessionDetails,
  TurnResults,
} from '../components/ConversationDetails';
import { ChatFeedback } from '../components/ChatFeedback';
import { ChatBubble } from '../components/ChatBubble';
import { ReadingTools, conversationTools, turnSearch } from '../components/ReadingTools';
import { useToolPermissions } from '../components/ToolPermissions';
import { CitationPreview } from '../components/CitationPreview';
import { deleteChatDrafts, useChatDraft } from '../api/useChatDraft';
import { imageModelIssue, useConversationParts } from '../api/chatDraftParts';
import { usePdfOriginal } from '../api/pdfOriginal';
import { useChatRecovery } from '../api/useChatRecovery';
import React, { useEffect, useMemo, useRef, useState } from 'react';
import { useMutation, useQuery, useQueryClient } from '@tanstack/react-query';
import { Plus, Sparkles, X } from 'lucide-react';
import { Navigate, useLocation, useNavigate, useSearchParams } from 'react-router-dom';
import { api, ApiError, libraryStorageKey } from '../api/client';
import { aiTabChoice, globalChat, rememberAiTab } from '../api/sessionChoice';
import { selectionPayload, selectionPreview, sourceCitation, withSelections } from '../api/selectionSource';
import { originalLocation } from '../api/readingOrigin';
import { branchSummary, modelContext } from '../api/context';
import { rememberConversation } from '../reader/readerReturn';
import { readable } from '../utils/shelf';
import type { AiChatMessage, AiCitation, AiSession, CloudBook } from '../api/types';

const SCOPE_OPTIONS = [
  { id: 'general', label: '自由对话' },
  { id: 'whole_book', label: '全书检索' },
  { id: 'notes', label: '本书笔记' },
  { id: 'library', label: '全库检索' },
] as const;

// A round trip through the reader unmounts the composer. As with the
// reader's return positions, only an opaque entry key goes into history.
const draftScopes = new Map<string, { book: string; scope: string }>();

type ChatNavigation = {
  action: 'select' | 'draft' | 'accepted' | 'replace';
  params: URLSearchParams;
  draftPage?: string;
};

// Old bookmarks still lead directly to the relocated settings.
export function AiPage() {
  const [params] = useSearchParams();
  const management = params.get('manage');
  const destination =
    management === 'skills' ? 'manageSkills' : management === 'memories' ? 'memory' : management;
  if (destination && ['roles', 'manageSkills', 'memory', 'sessions'].includes(destination))
    return <Navigate replace to={'/settings?section=ai&item=' + destination} />;
  return <Conversation />;
}

function Conversation() {
  const navigate = useNavigate();
  const location = useLocation();
  const [routeParams, setSearchParams] = useSearchParams();
  const [preview, setPreview] = useState<{ citation: AiCitation; sha?: string }>();
  const queryClient = useQueryClient();

  const [chatLibrary] = useState(() => libraryStorageKey('chat-maintenance'));
  // React Router can defer rendering the new URL. Apply an explicit choice
  // to the editor in the click itself so typing cannot overwrite the old
  // draft. Back can cancel a pending push without ever changing the
  // committed location, so the override lives only for that transition.
  const [navigating, startNavigation] = React.useTransition();
  const [intent, setIntent] = useState<ChatNavigation>();
  const reachedTarget = !!intent && intent.params.toString() === routeParams.toString();
  const selecting = navigating && (intent?.action === 'select' || intent?.action === 'draft') ? intent : undefined;
  const searchParams = selecting?.params ?? routeParams;
  const changeEntry = React.useCallback((
    target: URLSearchParams | Record<string, string>, action: ChatNavigation['action'] = 'replace', draftPage?: string,
  ) => {
    const params = new URLSearchParams(target);
    setIntent({ action, params, draftPage });
    startNavigation(() => setSearchParams(params, {
      replace: action === 'draft' || action === 'replace',
      state: draftPage ? { draftPage } :
        action === 'replace' && location.state?.fromPassage === true && params.get('session') === routeParams.get('session')
          ? { fromPassage: true } : undefined,
    }));
  }, [setSearchParams, location.state, routeParams]);
  // The main navigation can revisit /ai without remounting this page.
  // An explicit empty session denotes a new draft, including a book the
  // reader chose for this entry. Neither it nor a deep link changes /ai.
  const explicitSession = searchParams.get('session');
  const sourceId = searchParams.get('message');
  const sourceBranch = searchParams.get('answer') || sourceId;
  const restoring = useMemo(() => explicitSession === null ? aiTabChoice().id : '',
    [location.key, explicitSession]);
  const activeSessionId = explicitSession ?? restoring;
  const draftBook = explicitSession === '' ? searchParams.get('book') ?? '' : '';
  const openingTurn = intent?.action === 'accepted' ? intent.params.get('session') ?? undefined : undefined;
  const awaitingRoute = !activeSessionId && navigating && !!openingTurn;
  const lastSessionId = useRef(activeSessionId);
  const [collapsed, setCollapsed] = useState(false);
  const sidebar = useRef<HTMLElement>(null);
  const [showSessions, setShowSessions] = useState(false);

  // Composer & active draft state
  const [reset, resetPending] = React.useReducer((i) => i + 1, 0);
  const assistance = useTurnAssistance();
  const [chosen, setChosen] = useState<
    { sessionId: string; tip: number; revision?: number } | { sessionId: string; review: true }
  >();
  const [notice, setNotice] = useState('');
  const [streaming, setStreaming] = useState(false);
  const [streamText, setStreamText] = useState('');
  const [streamSteps, setStreamSteps] = useState<AiChatMessage['toolSteps']>();
  const [streamCitations, setStreamCitations] = useState<AiCitation[]>([]);
  const [errorMsg, setErrorMsg] = useState<string | ReplyFailure | null>(null);
  const [compressing, setCompressing] = useState(false);

  const abortRef = useRef<AbortController | null>(null);
  const [requestId, setRequestId] = useState('');
  React.useLayoutEffect(
    () => () => {
      abortRef.current?.abort();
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
  const split =
    display.values.sessions === 'side'
      ? {
          sidebar: 'min-[660px]:flex min-[660px]:w-64',
          chat: 'min-[660px]:flex',
          toggle: 'min-[660px]:hidden',
        }
      : display.values.sessions === 'single'
        ? { sidebar: '', chat: '', toggle: '' }
        : { sidebar: 'md:flex md:w-72', chat: 'md:flex', toggle: 'md:hidden' };

  const booksQuery = useQuery({
    queryKey: ['books'],
    queryFn: () => api.listBooks(),
  });
  const sessionsQuery = useQuery({
    queryKey: ['aiSessions'],
    queryFn: () => api.listAiSessions({ archived: true }),
    refetchOnMount: 'always',
    refetchInterval: (query) =>
      query.state.data?.sessions.some((s) => s.id === activeSessionId && s.replying) ? 2500 : false,
  });
  const configQuery = useQuery({
    queryKey: ['servicesConfig'],
    queryFn: () => api.getServicesConfig(),
  });
  const books = booksQuery.data?.books ?? [];
  const bookMap = useMemo(() => new Map<string, CloudBook>(books.map((b) => [b.bookKey, b])), [books]);
  const sessions = sessionsQuery.data?.sessions ?? [];
  const activeSession = useMemo(
    () => sessions.find(s => s.id === activeSessionId && (!restoring || globalChat(s))) ?? null,
    [sessions, activeSessionId, restoring],
  );
  // Keep the viewed historical leaf after a notification's one-time
  // scroll. Reconnecting or opening the cited book can unmount this editor.
  const restoredTip = useMemo(() => activeSession && sourceBranch && !sourceId
    ? linkedLeaf(activeSession, sourceBranch) : undefined, [activeSession, sourceBranch, sourceId]);
  const missingAnswer = !!sourceBranch && !sourceId && restoredTip === undefined;
  // Router navigation within this page does not trigger refetchOnMount.
  // A notification or another browser's choice can precede the list update.
  const [checkedEntry, setCheckedEntry] = useState(location.key);
  const rechecking = checkedEntry !== location.key && !!activeSessionId &&
    (!!restoring || !!sourceId || missingAnswer || (!activeSession && !streaming));
  useEffect(() => {
    if (!rechecking) return;
    let active = true;
    void sessionsQuery.refetch({ cancelRefetch: false }).then(() => {
      if (active) setCheckedEntry(location.key);
    });
    return () => { active = false; };
  }, [location.key, rechecking, sessionsQuery.refetch]);
  const selectedBookKey = activeSession?.bookKey ?? draftBook;
  // The accepted question can clear the field before the router commits
  // its new URL. Keystrokes in that gap already belong to the new session.
  const searchSlot = !activeSessionId && !selectedBookKey && !selecting ? location.state?.searchSlot : undefined;
  const composer = useChatDraft(awaitingRoute ? openingTurn : activeSessionId, selectedBookKey, undefined, searchSlot);
  const { draft, setDraft, clearSubmitted } = composer;
  const permissions = useToolPermissions(activeSessionId, {
    book: !!selectedBookKey,
    webUrl: configQuery.data?.search?.baseUrl,
    format: bookMap.get(selectedBookKey)?.format,
  });
  const { options, setOptions } = permissions;

  const chatModel = useChatModel(activeSession, configQuery, () => setErrorMsg(null), activeSessionId ? null : selectedBookKey);
  const defaultScope = selectedBookKey ? 'whole_book' : 'general';
  const draftPage = selecting ? selecting.draftPage : location.state?.draftPage;
  const draftChoice = draftPage ? draftScopes.get(libraryStorageKey(draftPage)) : undefined;
  const scope = activeSession
    ? chatModel.scope || activeSession.scope || defaultScope
    : draftChoice?.book === draftBook ? draftChoice.scope : defaultScope;
  const scopeIssue = !SCOPE_OPTIONS.some((o) => o.id === scope);
  const range = { bookKey: selectedBookKey, scope };
  const chooseDraft = (book: string, scope?: string) => {
    const key = draftPage ?? operationId();
    if (scope) draftScopes.set(libraryStorageKey(key), { book, scope });
    else draftScopes.delete(libraryStorageKey(key));
    changeEntry(book ? { session: '', book } : { session: '' }, 'draft', scope ? key : undefined);
  };
  const chooseScope = (next: string) => {
    if (activeSession) chatModel.chooseScope(next);
    else if (!activeSessionId) chooseDraft(draftBook, next);
  };
  // The pending scope can also be updated from a second browser.
  useEffect(() => {
    if (scope === 'library' && options.otherBooks?.length)
      setOptions((prev) => ({ ...prev, otherBooks: undefined }));
  }, [scope, options.otherBooks]);

  // The chosen thread and the unsubmitted new-chat draft coexist. Do not
  // open the latter while awaiting history, even if it already contains text.
  useEffect(() => {
    if (!restoring || rechecking) return;
    if (!sessionsQuery.data || sessionsQuery.isFetching || sessionsQuery.isError) return;
    if (!activeSession && aiTabChoice().id === restoring) rememberAiTab('');
    changeEntry({ ...Object.fromEntries(searchParams), session: activeSession?.id ?? '' });
  }, [
    restoring,
    rechecking,
    searchParams,
    activeSession,
    sessionsQuery.data,
    sessionsQuery.isFetching,
    sessionsQuery.isError,
  ]);
  useEffect(() => {
    if (
      !activeSessionId &&
      selectedBookKey &&
      !streaming &&
      booksQuery.data &&
      !booksQuery.isFetching &&
      !booksQuery.isError &&
      !bookMap.has(selectedBookKey)
    ) {
      changeEntry({ session: '' });
    }
  }, [
    activeSessionId,
    selectedBookKey,
    streaming,
    booksQuery.data,
    booksQuery.isFetching,
    booksQuery.isError,
  ]);
  const unavailable = awaitingRoute || !!restoring || rechecking || missingAnswer || (!!sourceId && sessionsQuery.isError) ||
    (!!activeSessionId && !activeSession) ||
    (!!draftBook && !bookMap.has(draftBook));
  const associatedBook = bookMap.get(selectedBookKey);
  const edition = associatedBook?.fileSha256;
  const continueChat = !activeSession?.archived && associatedBook?.format.toLowerCase() !== 'cbz';
  const openBook = !unavailable && edition && readable(associatedBook) ? () => {
    if (chatLibrary !== libraryStorageKey('chat-maintenance')) return;
    const answerId = continueChat && activeSession ? path.at(-1)?.id : undefined;
    // Let the reader flag a scope it cannot use. The implicit book default
    // after linking is not an explicit choice of reading material.
    const draftScope = continueChat && !activeSessionId && draftChoice?.book === selectedBookKey ? scope : undefined;
    const aiPage = rememberConversation(location.key, selectedBookKey,
      continueChat ? activeSessionId : undefined, answerId, draftScope);
    // Let the reader fetch current progress. Never position it at an earlier citation.
    navigate(`/read/${encodeURIComponent(selectedBookKey)}?sha=${encodeURIComponent(edition)}`,
      { state: { aiPage } });
  } : undefined;
  // Keep the branch (and any pending image read) stable until we know what
  // changed. A review of a new message is not a branch selection.
  const choice = chosen?.sessionId === activeSessionId ? chosen : undefined;
  const selected = choice && 'tip' in choice ? choice : undefined;
  const staleBranch = !!choice && ('review' in choice || choice.revision !== activeSession?.revision);
  const tip = selected?.tip ?? restoredTip ?? activeSession?.activeTip;
  const currentEntry = useRef(location.key);
  currentEntry.current = location.key;
  const leaveLinkedBranch = () => {
    if (sourceBranch && currentEntry.current === location.key)
      changeEntry({ session: activeSessionId });
  };
  const reply = useReplyView();
  const role = useSessionRole(activeSession, (before, revision) => {
    if (
      tip !== undefined &&
      lastSessionId.current === before.id &&
      before.revision === activeSession?.revision
    )
      setChosen({ sessionId: before.id, tip, revision });
  });
  const roleId = role.id;
  const lastDraftBook = useRef(draftBook);
  const clearReply = () => {
    setNotice('');
    reply.clear();
    setCompressing(false);
    setPreview(undefined);
    abortRef.current?.abort();
    abortRef.current = null;
    setStreaming(false);
    setStreamText('');
    setStreamCitations([]);
    setStreamSteps(undefined);
    setErrorMsg(null);
    setOptions({});
  };
  React.useLayoutEffect(() => {
    if (!navigating && intent) {
      setIntent(undefined);
      // Back can cancel the switch while the previous URL still owns
      // the same history key. Reveal that editor even in this case.
      if (!reachedTarget) setShowSessions(false);
    }
    const canceled = !navigating && openingTurn && openingTurn !== activeSessionId;
    if (!canceled && lastSessionId.current === activeSessionId && lastDraftBook.current === draftBook) return;
    lastDraftBook.current = draftBook;
    setChosen(undefined);
    lastSessionId.current = activeSessionId;
    const continuing = openingTurn === activeSessionId;
    // The first stream can finish before its session URL commits. Keep
    // that turn's notices when adopting its ID, clear them on a real switch.
    if (continuing) return;
    clearReply();
    role.reset();
  }, [activeSessionId, draftBook, navigating, intent, reachedTarget]);

  React.useLayoutEffect(() => {
    if (activeSession && restoredTip !== undefined && !choice)
      setChosen({ sessionId: activeSession.id, tip: restoredTip, revision: activeSession.revision });
  }, [restoredTip, activeSession?.id]);

  const previousEntry = useRef({ key: location.key, session: activeSessionId });
  React.useLayoutEffect(() => {
    const previous = previousEntry.current;
    previousEntry.current = { key: location.key, session: activeSessionId };
    if (previous.key === location.key) return;
    // The list was already closed on selection. A local URL update must
    // not undo a later click to reopen it. ReaderRoutes passes an explicit
    // location, which makes the router report POP even for replacements.
    if (explicitSession !== null && reachedTarget) return;
    setShowSessions(false);
    // Back/forward can change branches without changing session IDs.
    // The main entry and URLs without an answer use the saved branch.
    if (previous.session !== activeSessionId || !activeSession || sourceId) return;
    const target = restoredTip ?? activeSession.activeTip;
    if (missingAnswer || (selected?.tip ?? activeSession.activeTip) !== target) {
      setChosen(restoredTip === undefined ? undefined
        : { sessionId: activeSession.id, tip: restoredTip, revision: activeSession.revision });
      resetPending();
      clearReply();
    }
  }, [location.key]);

  const checkChatLibrary = () => {
    if (chatLibrary !== libraryStorageKey('chat-maintenance')) throw new Error('书库已切换，请刷新。');
  };
  const removedSessions = (ids: string[]) => {
    if (chatLibrary !== libraryStorageKey('chat-maintenance')) return;
    deleteChatDrafts(ids);
    if (!ids.includes(lastSessionId.current)) return;
    changeEntry({});
  };
  const upsertSessionMut = useMutation({
    networkMode: 'always',
    mutationFn: ({ id, data }: { id: string; data: Partial<AiSession> }) => {
      checkChatLibrary();
      return api.upsertAiSession(id, data);
    },
    onSettled: () => void queryClient.invalidateQueries({ queryKey: ['aiSessions'] }),
  });

  const startNewSession = () => {
    reply.clear();
    setShowSessions(false);
    setOptions({});
    chatModel.startNew('');
    role.reset();
    abortRef.current?.abort();
    abortRef.current = null;
    setStreaming(false);
    setStreamText('');
    setStreamCitations([]);
    setErrorMsg(null);
    resetPending();
    changeEntry({ session: '' }, 'select');
  };

  const selectSession = (s: AiSession, target?: ChatTarget) => {
    setShowSessions(false);
    if (globalChat(s)) rememberAiTab(s.id);
    if (s.id === activeSessionId && !restoring) {
      if (target) changeEntry(chatParams(s, target), 'select');
      return;
    }
    setOptions({});
    abortRef.current?.abort();
    abortRef.current = null;
    setStreaming(false);
    setStreamText('');
    setStreamCitations([]);
    setErrorMsg(null);
    changeEntry(chatParams(s, target), 'select');
  };

  const refresh = async (id: string) => {
    const result = await sessionsQuery.refetch();
    return result.isSuccess ? result.data.sessions.find((s) => s.id === id) : undefined;
  };
  const path = visibleMessages(activeSession?.messages ?? [], tip);
  const sessionTurns = useSessionTurns(activeSession);
  const view = reply.render(
    activeSession,
    path,
    streaming,
    {
      id: 'streaming',
      role: 'assistant',
      toolSteps: streamSteps,
      citations: streamCitations,
      content: streamText || (streamSteps?.length ? '' : requestId ? '正在生成回复…' : '正在发送…'),
      model: chatModel.model,
    },
    () => refresh(activeSessionId),
    sessionTurns.turns,
  );
  const onTarget = !sourceBranch || path.some(m => m.id === sourceBranch);
  const background = useChatTurns(sessionTurns, path, streaming, !showSessions && onTarget,
    sessionsQuery.isFetchedAfterMount && sessionsQuery.isSuccess && !sessionsQuery.isFetching && !view.waiting,
    view.pendingSubmission);
  const displayedMessages = background.recovered ?? view.rows;
  // A finished stream keeps its temporary row while the saved transcript is read.
  const scroll = useChatScroll(
    activeSession?.id ?? '',
    tip,
    streaming || displayedMessages.at(-1)?.id === 'streaming',
  );
  // A memory links to one question. Inspect a historical branch locally
  // without publishing a branch switch or replacing the reader's active tip.
  // Several regenerated answers may share a question. Select its exact
  // branch first so a different visible answer cannot be marked read.
  const handled = useRef<URLSearchParams | undefined>(undefined);
  useEffect(() => {
    if (
      !sourceId ||
      !activeSession ||
      unavailable ||
      sessionsQuery.isFetching ||
      streaming ||
      handled.current === searchParams
    )
      return;
    if (!path.some((row) => row.id === sourceBranch)) {
      const leaf = linkedLeaf(activeSession, sourceBranch || sourceId);
      if (leaf !== undefined && leaf !== tip) {
        setErrorMsg(null);
        resetPending();
        setOptions({});
        setChosen({ sessionId: activeSession.id, tip: leaf, revision: activeSession.revision });
        setNotice('正在查看对应消息所在的历史分支。');
        return;
      }
      setNotice('此会话中找不到原消息。');
    } else {
      jumpToHit(scroll, displayedMessages, {
        messageId: sourceId,
        start: Number(searchParams.get('hitStart')),
        end: Number(searchParams.get('hitEnd')),
      });
    }
    handled.current = searchParams;
    const next = new URLSearchParams(searchParams);
    next.delete('message');
    next.delete('hitStart');
    next.delete('hitEnd');
    const savedTip = activeSession.activeTip ?? activeSession.messages.length - 1;
    if (onTarget && tip !== undefined && tip !== savedTip && activeSession.messages[tip]?.id)
      next.set('answer', activeSession.messages[tip].id);
    else next.delete('answer');
    changeEntry(next);
  }, [
    sourceId,
    sourceBranch,
    path,
    activeSession,
    unavailable,
    sessionsQuery.isFetching,
    streaming,
    searchParams,
    displayedMessages,
    tip,
    scroll.jump,
    changeEntry,
  ]);
  const branches = useChatBranches(
    activeSession,
    tip,
    streaming || !!background.live || view.waiting || compressing || role.pending || upsertSessionMut.isPending,
    (saved, index) => {
      leaveLinkedBranch();
      setChosen({ sessionId: saved.id, tip: index, revision: saved.revision });
      reply.clear();
      resetPending();
      setErrorMsg(null);
      setOptions({});
      setNotice('');
    },
    selectSession,
    setErrorMsg,
  );
  const turnBusy = streaming || !!background.live || view.waiting || branches.saving;
  const lastAnswer = displayedMessages.filter((m) => m.role === 'assistant').at(-1);
  const parts = useConversationParts(
    composer.slot, selectedBookKey, edition, reset, activeSession?.messages ?? [], tip, sessionTurns.turns,
  );
  const [quote] = parts.quotes;
  React.useLayoutEffect(() => {
    if (searchSlot) setOptions({});
  }, [searchSlot]);
  const refs = useChatReferences(activeSessionId, selectedBookKey, displayedMessages, parts, tip, reset);
  const attachment = useChatImage(refs.scope, parts);
  const pdf = usePdfOriginal(parts.draftScope, {
    book: associatedBook, grants: options.grants, model: chatModel, config: configQuery.data,
  });
  const { recordDispatch, recoveredAnswer } = useChatRecovery(
    parts, draft, pdf, permissions, sessionTurns, chatModel.request.chatTarget,
    !unavailable && !activeSession?.readOnly && booksQuery.isSuccess && configQuery.isSuccess,
  );
  // Compare only settled turns. A refresh during our own PUT can contain
  // just the user message, or a concurrent reply that will make the PUT fail.
  const priorPath = useRef<AiSession | null>(null);
  const ownTurn = useRef<{ session: string; question?: string; answer?: string } | null>(null);
  React.useLayoutEffect(() => {
    // The cached path was never the requested branch. Its replacement
    // by the first matching transcript is part of opening the link.
    if (missingAnswer) {
      priorPath.current = null;
      return;
    }
    const before = priorPath.current;
    if (streaming || (!activeSession && before?.id === activeSessionId)) return;
    priorPath.current = activeSession;
    if (
      !activeSession ||
      before?.id !== activeSession.id ||
      before.revision === activeSession.revision ||
      selected?.revision === activeSession.revision
    )
      return;
    const change =
      before.activeTip !== activeSession.activeTip && before.messages.length === activeSession.messages.length
        ? 'branch'
        : conversationChange(before.messages, activeSession.messages);
    if (change === 'metadata') {
      // Keep an explicit branch on a rename, but never acknowledge an
      // earlier, still unreviewed transcript by a later metadata change.
      if (selected && selected.revision === before.revision)
        setChosen({ ...selected, revision: activeSession.revision });
      return;
    }
    const sent = ownTurn.current;
    if (recoveredAnswer && recoveredAnswer === activeSession.messages[activeSession.activeTip ?? activeSession.messages.length - 1]?.id)
      return;
    const lastId = visibleMessages(activeSession.messages).at(-1)?.id;
    if (sent?.session === activeSession.id && lastId && (lastId === sent.question || lastId === sent.answer))
      return;
    if (
      change === 'continued' &&
      !selected &&
      !draft &&
      !quote &&
      !refs.hasItems &&
      !attachment.image &&
      !attachment.reading &&
      !composer.stale
    )
      return;
    if (change === 'branch' || selected) {
      resetPending();
      setOptions({});
    }
    setChosen({ sessionId: before.id, review: true });
  }, [activeSession, activeSessionId, streaming, missingAnswer]);
  const handleSend = async (resend?: Resend) => {
    const retry = resend?.retryMessageId;
    const content = resend?.content ?? refs.question(draft);
    if (
      turnBusy ||
      role.blocked ||
      !!chatModel.issue ||
      (scopeIssue && !resend?.retryScope) ||
      unavailable ||
      (!resend && composer.stale) ||
      !content.trim() ||
      staleBranch ||
      streaming ||
      compressing ||
      activeSession?.readOnly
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
    // The global page has no open chapter. Preserve only coordinates that
    // belong to this selection or to the original question's exact edition.
    const origin = resend ? originalLocation(resend.source, selectedBookKey, edition) : undefined;
    const sid = activeSession?.id || `ai_${Date.now()}_${Math.random().toString(36).slice(2, 7)}`;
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
      content: resend ? content : refs.attach(withSelections(parts.quotes, content)),
      timestampMs: nowMs,
    };
    const priorMessages = activeSession?.messages ?? [];
    setNotice('');
    const nextMessages = [...priorMessages, userMsg];

    const sessionTitle =
      activeSession?.customTitle ||
      activeSession?.title ||
      (content.length > 26 ? `${content.slice(0, 26)}…` : content);

    setRequestId('');
    const releaseDraft = resend ? undefined : composer.beginSubmission();
    if (!resend) attachment.sending(sid, userMsg.id);
    const requested = promptPath(path, userMsg, resend);
    reply.start(sid, requested, priorMessages);
    setStreamText('');
    setStreamCitations([]);
    setStreaming(true);
    setStreamSteps(undefined);
    const library = libraryStorageKey('chat');
    const ac = new AbortController();
    abortRef.current = ac;
    let partial = '';
    let committed = false;
    let reported = false;
    const submissionId = operationId();
    let releaseDispatch: (() => void) | undefined;
    function failed(message: string) {
      if (reported || ac.signal.aborted || library !== libraryStorageKey('chat') || !parts.current()) return;
      reported = true;
      const restored =
        committed && !resend && attachment.image && composer.restoreRejected(sid, parts.restore);
      setErrorMsg({ submissionId, message, hint: restored ? '已保留输入和附图，请核对模型是否支持图片。' : undefined });
    }
    try {
      if (!(await role.verify()) || !(await chatModel.verify())) return;
      // The verification above refreshes the cloud model catalog. Resolve
      // follows again before saving this question, retaining explicit pins.
      tools = conversationTools(search.options, queryClient.getQueryData(['servicesConfig']), search.range);
      if (typeof tools === 'string') {
        if (!ac.signal.aborted) setErrorMsg(tools);
        return;
      }
      const checkpoint = resend ? undefined : preparedSummary(activeSession, tip);
      if (library !== libraryStorageKey('chat') || !parts.current()) return;
      const sessionWrite = retry ? undefined : {
        ...(activeSession ?? {}),
        id: sid,
        title: sessionTitle,
        bookKey: selectedBookKey || null,
        scope,
        roleId,
        contextSummary: checkpoint ?? branchSummary(activeSession, requested),
        messages: nextMessages,
        ...(resend ? { editMessageId: resend.source.id } : {}),
        continueFrom: tip ?? (activeSession?.messages ?? []).length - 1,
      };
      const recovered = await sendTurn(queryClient, ac.signal,
        {
          submissionId,
          sessionWrite,
          submittedDraft: resend ? undefined : composer.submittedDraft,
          initialTools: !activeSession?.revision ? permissions.initialSettings : undefined,
          retryReadOnlyOf: resend?.retryReadOnlyOf,
          sessionId: sid,
          sessionTitle,
          bookKey: selectedBookKey || undefined,
          scope: search.range.scope,
          roleId,
          ...tools,
          ...chatModel.request,
          verifyTools: (id) => chatModel.current() && !!options.verifyTools?.(activeSession?.revision ? id : undefined),
          ...assistance.startTurn(),
          utcOffsetMinutes: -new Date().getTimezoneOffset(),
          fileSha256: edition || undefined,
          fromSearch: resend ? origin?.fromSearch : (!!selectedBookKey && parts.quotes.some(q => q.fromSearch)) || undefined,
          currentCfi: resend ? origin?.currentCfi : quote?.currentCfi,
          chapterHref: resend ? origin?.chapterHref : quote?.href,
          chapterTitle: resend ? origin?.chapterTitle : quote?.source ? undefined : quote?.chapter,
          revision: activeSession?.revision,
          messages: modelContext(requested, checkpoint ?? branchSummary(activeSession, requested)),
          ...selectionPayload(parts.quotes, selectedBookKey, edition, resend),
          pinnedReferences: refs.pinIds,
          sendImage: resend ? resend.image : !!attachment.upload,
          pdfImagePage: resend || attachment.image ? undefined : pdf?.page,
          retryMessageId: retry,
          persistMessages: retry
            ? undefined
            : nextMessages.map(({ id, role, content }) => ({ id, role, content })),
        },
        {
          onDispatch: () => { releaseDispatch = recordDispatch(submissionId, !!resend); },
          onAccepted: (turn) => {
            releaseDraft?.();
            if (!resend && parts.current()) {
              committed = true;
              pdf?.remove();
              refs.committed(sid);
              parts.consumed();
              // Closing detaches the stream but leaves this editor's next
              // question with the new chat. A deliberate switch clears ac.
              clearSubmitted(sid, abortRef.current === ac, turn.draftConsumed);
            }
            resend?.onSaved?.();
            if (!activeSession?.revision) {
              chatModel.remember(sid);
              if (!permissions.remember(sid) && !ac.signal.aborted)
                setErrorMsg('会话工具权限已变化，请核对后继续。');
            }
            if (ac.signal.aborted || library !== libraryStorageKey('chat') || !parts.current()) return;
            reply.update({ revision: turn.revision, submissionId: turn.submissionId });
            if (resend) parts.followResend(submissionId, retry ? undefined : userMsg.id);
            ownTurn.current = { session: sid, question: retry ? resend?.source.id : userMsg.id };
            if (!retry) {
              leaveLinkedBranch();
              setChosen(undefined);
            }
            if (checkpoint) {
              consumePreparedSummary(sid, activeSession?.revision);
              setNotice('已使用此分支的后台摘要，历史原文已保留。');
            }
            if (!resend) setOptions((prev) => ({ ...prev, otherBooks: undefined }));
            if (!selectedBookKey && !resend && !activeSession?.archived) rememberAiTab(sid);
            if (activeSessionId !== sid) {
              changeEntry({ session: sid }, 'accepted');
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
            !ac.signal.aborted &&
            setNotice('本次超出上下文上限，略去较早的 ' + removed + ' 条消息，历史原文已保留。'),
          onStarted: (id) => {
            if (!ac.signal.aborted) setRequestId(id);
          },
          onToolSteps: (steps, resetText) => {
            if (ac.signal.aborted || library !== libraryStorageKey('chat')) return;
            if (resetText) {
              partial = '';
              setStreamText('');
            }
            setStreamSteps(steps);
          },
          onCitations: (cits) => {
            if (!ac.signal.aborted) setStreamCitations(cits);
          },
          onDelta: (chunk) => {
            if (!ac.signal.aborted) {
              partial += chunk;
              setStreamText(partial);
            }
          },
          onError: failed,
          onDone: (answer) => {
            if (!ac.signal.aborted) {
              reply.update({ final: answer, partial });
              if (!answer.text && answer.interruption === 'stopped') {
                setErrorMsg({ submissionId, message: '已停止，尚未生成回复正文。', stopped: true });
              }
              followAnswer(answer.messageId);
            }
          },
        },
      );
      if (recovered?.messageId && !ac.signal.aborted) followAnswer(recovered.messageId);

      function followAnswer(messageId?: string) {
        if (ownTurn.current?.session === sid) ownTurn.current.answer = messageId;
        if (retry && messageId) {
          leaveLinkedBranch();
          parts.followResend(submissionId, messageId);
        }
        setChosen(undefined);
      }
    } catch (err) {
      if ((err as Error).name !== 'AbortError' && !ac.signal.aborted) {
        if (err instanceof ApiError && err.code === 'role_changed') role.refresh();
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
        )
          void queryClient.invalidateQueries({ queryKey: ['servicesConfig'] });
        failed(String((err as Error).message || err));
      }
    } finally {
      releaseDraft?.();
      if (!committed) releaseDispatch?.();
      if (abortRef.current !== ac) {
        attachment.settled(userMsg.id);
        return;
      }
      reply.update({ partial });
      void reply.check(() => refresh(sid)).finally(() => attachment.settled(userMsg.id));
      setStreaming(false);
      abortRef.current = null;
    }
  };

  const showCitation = (citation: AiCitation, message: AiChatMessage, previous?: AiChatMessage) => {
    setPreview(selectionPreview(citation, message, previous) ?? { citation });
  };
  const jumpToCitation = (c: AiCitation) => {
    if (!c.bookKey) return;
    const query = new URLSearchParams({ cfi: c.locator });
    const sha = c.fileSha256 || (preview?.citation.bookKey === c.bookKey && preview.sha);
    if (sha) query.set('sha', sha);
    const pdfSearchQuote = c.format === 'pdf' && c.entityKey
      ? pdfSearchTarget({ preview: c.excerpt, matchOffset: c.matchOffset,
          snippet: { pre: '', match: c.match ?? '', post: '' } })
      : undefined;
    navigate(`/read/${encodeURIComponent(c.bookKey)}?${query}`,
      pdfSearchQuote ? { state: { pdfSearchQuote } } : undefined);
  };

  return (
    <div className="flex h-full overflow-hidden">
      {preview && (
        <CitationPreview
          citation={preview.citation}
          sourceFormat={bookMap.get(preview.citation.bookKey)?.format}
          sourceSha={preview.sha}
          onClose={() => setPreview(undefined)}
          onContinue={jumpToCitation}
        />
      )}
      {/* Left Sessions Sidebar */}
      <aside
        ref={sidebar}
        className={
          (showSessions ? 'flex w-full' : 'hidden') +
          ' shrink-0 flex-col border-r ' +
          (collapsed ? '' : split.sidebar)
        }
        style={{
          backgroundColor: 'var(--anx-surface-container)',
          borderColor: 'var(--anx-outline-variant)',
        }}
      >
        <div className="flex items-center justify-between px-4 pb-2 pt-4">
          <div className="flex items-center gap-2 font-semibold text-[18px]">
            <button
              type="button"
              className={split.toggle}
              aria-label="关闭会话列表"
              onClick={() => setShowSessions(false)}
            >
              <X size={18} />
            </button>
            <Sparkles size={19} style={{ color: 'var(--anx-primary)' }} />
            AI 对话
          </div>
          <button
            type="button"
            data-testid="ai-new-session-btn"
            onClick={startNewSession}
            className="flex items-center gap-1 rounded-full px-3 py-1.5 text-[12.5px] font-medium"
            style={{
              backgroundColor: 'var(--anx-primary)',
              color: 'var(--anx-on-primary)',
            }}
          >
            <Plus size={14} />
            新对话
          </button>
        </div>

        <ChatSessionList
          history={sessionsQuery}
          books={books}
          activeSessionId={activeSessionId}
          busy={turnBusy || compressing || role.pending || upsertSessionMut.isPending}
          onSelect={selectSession}
          onRemoved={removedSessions}
          onUpdated={(s, revision) => {
            if (tip !== undefined && lastSessionId.current === s.id && s.revision === activeSession?.revision)
              setChosen({ sessionId: s.id, tip, revision });
          }}
        />
      </aside>

      {/* Main Streaming Chat Area */}
      <main
        style={{ '--anx-chat-size-px': display.values.font + 'px' } as React.CSSProperties}
        className={
          (showSessions ? 'hidden' : 'flex') +
          ' anx-conversation @container min-w-0 flex-1 flex-col overflow-hidden ' +
          split.chat
        }
      >
        <header
          style={{ borderColor: 'var(--anx-outline-variant)' }}
          className="anx-conversation-heading shrink-0 items-center border-b"
        >
          <button
            type="button"
            aria-label="会话列表"
            title="会话列表"
            className="anx-session-list"
            onClick={() => {
              const list = sidebar.current;
              if (list?.offsetWidth) {
                setCollapsed(true);
                setShowSessions(false);
              } else {
                setCollapsed(false);
                setShowSessions(true);
              }
            }}
          >
            <MessagesSquare size={18} aria-hidden="true" />会话列表
          </button>
          <strong
            title={activeSession?.customTitle || activeSession?.title || '新对话'}
            className="anx-chat-title truncate text-center"
          >
            {activeSession?.customTitle || activeSession?.title || '新对话'}
          </strong>
          <TurnNavigator scroll={scroll} messages={displayedMessages} summary={branchSummary(activeSession, displayedMessages)} />
          <ChatFontButtons display={display} />
          {activeSession && (
            <ChatMore key={activeSessionId}>
              <SessionDetails
                key={'details-' + activeSession.id}
                session={activeSession}
                config={configQuery.data}
                pinnedLabels={refs.saved.map((r) => r.label)}
                tip={tip}
                disabled={
                  turnBusy || compressing || role.pending || staleBranch || upsertSessionMut.isPending
                }
                onSave={(s) => upsertSessionMut.mutateAsync({ id: s.id, data: s })}
                onRevision={(seq) => {
                  if (tip !== undefined && lastSessionId.current === activeSession.id)
                    setChosen({ sessionId: activeSession.id, tip, revision: seq });
                }}
              />
              {branches.clone}
              <BranchPicker
                session={activeSession}
                tip={tip}
                disabled={turnBusy || compressing || role.pending}
                onSelect={branches.select}
              />
              <SessionCompression jump={scroll.jump}
                key={'compress-' + activeSession.id}
                session={activeSession}
                tip={tip}
                model={chatModel.request}
                busy={compressing}
                setBusy={setCompressing}
                disabled={
                  !!chatModel.modelIssue ||
                  staleBranch ||
                  unavailable ||
                  turnBusy ||
                  role.pending ||
                  upsertSessionMut.isPending
                }
                saved={(s, notice) => {
                  if (tip !== undefined) setChosen({ sessionId: s.id, tip, revision: s.revision });
                  setErrorMsg(null);
                  setNotice(notice);
                }}
                conflict={() => setErrorMsg('会话或模型已在别处更新，请核对后继续。')}
              />
              <SessionExports
                session={activeSession}
                path={displayedMessages}
                book={activeSession.bookKey ? bookMap.get(activeSession.bookKey) : undefined}
                disabled={staleBranch || unavailable || turnBusy}
                onStatus={setNotice}
              />
            </ChatMore>
          )}
        </header>

        {display.failed && (
          <small role="alert" className="px-3">
            未能保存显示设置，请重新连接云库后核对。
          </small>
        )}
        {unavailable && !streaming && (
          <small role="status" className="block px-4 py-1">
            {sessionsQuery.isError ? (
              <button type="button" onClick={() => void sessionsQuery.refetch()}>
                对话加载失败，点击重试
              </button>
            ) : missingAnswer && activeSession && !sessionsQuery.isFetching && !rechecking ? (
              <button type="button" onClick={leaveLinkedBranch}>
                找不到原回答，查看当前分支
              </button>
            ) : sessionsQuery.isFetching || activeSession ? (
              '正在读取对话…'
            ) : (
              '此会话暂时不可用，可从会话列表新开对话。'
            )}
          </small>
        )}
        {location.state?.fromPassage === true && (
          <button type="button" className="mx-3 min-h-9 self-start text-sm underline" onClick={() => navigate(-1)}>
            返回原文
          </button>
        )}
        <RecalledTurns jump={scroll.jump} sessionId={activeSessionId} messages={displayedMessages} />
        {notice && (
          <small className="block px-4 py-1" role="status">
            {notice}
          </small>
        )}
        <div
          ref={scroll.viewport}
          data-chat-scroll="global"
          className="min-h-0 flex-1 overflow-y-auto px-5 py-5 [overflow-anchor:none]"
        >
          <div ref={scroll.content} style={{ fontSize: display.values.font }}>
            {displayedMessages.length === 0 && !streaming ? (
              <div className="mx-auto flex max-w-2xl flex-col items-center py-10 text-center">
                <div
                  className="mb-3 flex h-12 w-12 items-center justify-center rounded-2xl"
                  style={{
                    backgroundColor: 'var(--anx-primary-container)',
                    color: 'var(--anx-primary)',
                  }}
                >
                  <Sparkles size={24} />
                </div>
                <h2 className="font-semibold text-[19px]">AI 对话</h2>
                <p className="mt-1.5 text-[13.5px] opacity-70">直接提问，或选择一本书继续讨论。</p>
              </div>
            ) : (
              <div className="mx-auto max-w-3xl space-y-4">
                {displayedMessages.map((m, index) =>
                  m.id === 'streaming' ? (
                    <ChatBubble
                      key={JSON.stringify([activeSessionId, m.id])}
                      generating={streaming || !!background.live}
                      message={m}
                      onJumpCitation={c => showCitation(c, m, displayedMessages[index - 1])}
                    />
                  ) : (
                    <ChatBubble
                      key={JSON.stringify([activeSessionId, view.rowKey(m.id)])}
                      message={m}
                      after={background.after.get(m.id)}
                      messages={displayedMessages}
                      jump={scroll.jump}
                      imagePreview={attachment.preview(activeSessionId, m.id)}
                      versions={branches.picker(m)}
                      retryable={view.retry === m.id}
                      actions={
                        <>
                          <SaveReplyNote
                            message={m}
                            book={activeSession?.bookKey ? bookMap.get(activeSession.bookKey) : undefined}
                            disabled={
                              turnBusy ||
                              compressing ||
                              staleBranch ||
                              unavailable ||
                              !!activeSession?.readOnly
                            }
                          />

                          <TurnActions
                            retryQuestion={view.retry}
                            previous={displayedMessages[index - 1]}
                            message={m}
                            sessionId={activeSessionId}
                            path={displayedMessages}
                            disabled={
                              turnBusy ||
                              compressing ||
                              unavailable ||
                              staleBranch ||
                              role.blocked ||
                              !!chatModel.issue ||
                              scopeIssue ||
                              !activeSession?.revision ||
                              !!activeSession.readOnly
                            }
                            submit={handleSend}
                          />
                        </>
                      }
                      extra={
                        <>
                          {!streaming && !unavailable && m.memoryCount === undefined && m === lastAnswer && (
                            <UsedMemories sessionId={activeSessionId} messageId={m.id} />
                          )}
                          {background.status(m, handleSend, {
                            disabled: unavailable || staleBranch || turnBusy || compressing || role.blocked || !!chatModel.issue,
                            bookTitle: associatedBook?.title, scopeIssue,
                          })}
                          <TurnResults
                            session={activeSession}
                            message={m}
                            grants={options.grants}
                            disabled={turnBusy || compressing || !!activeSession?.readOnly}
                            onDraft={(text) => setDraft([draft, text].filter(Boolean).join('\n'))}
                            onApplied={() => void sessionsQuery.refetch()}
                          />
                        </>
                      }
                      onPick={
                        streaming ||
                        compressing ||
                        staleBranch ||
                        unavailable ||
                        composer.stale ||
                        activeSession?.readOnly
                          ? undefined
                          : (text) => setDraft([draft, text].filter(Boolean).join('\n'))
                      }
                      onJumpCitation={c => showCitation(c, m, displayedMessages[index - 1])}
                    />
                  ),
                )}

                {!turnBusy && !staleBranch && !unavailable && !composer.stale && !activeSession?.readOnly &&
                  assistance.render(activeSessionId, displayedMessages.at(-1), sessionTurns.turns, (q) =>
                    setDraft(draft ? draft + '\n' + q : q),
                  )}
              </div>
            )}
          </div>
        </div>

        <div className="anx-composer-dock">
          {composer.alternatives(streaming, resetPending)}
          {!background.live && !background.unanswered && view.status}
          {scopeIssue && (
            <p role="alert" className="px-3 py-1 text-sm">
              {scope === 'current_chapter' ? '「本章」需要书内的阅读位置。' : '此处无法使用原检索范围。'}
              请在「对话参数」中重新选择检索范围{openBook && continueChat && (
                <>，或<button type="button" className="text-[var(--anx-primary)] underline" onClick={openBook}>
                  回到书内继续
                </button></>
              )}。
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
            config={configQuery.data}
            range={range}
            options={options}
            image={attachment.image}
            removeImage={attachment.remove}
            stopSearch={() => {
              permissions.change({ ...options, webSearch: undefined, webTrail: undefined });
              setErrorMsg(null);
            }}
          />
          {staleBranch && <ConversationReview onContinue={() => setChosen(undefined)} />}
          <TurnReturn scroll={scroll} messages={displayedMessages} />
          <Composer
            input={{
              scope: composer.slot,
              'data-testid': 'ai-chat-input',
              value: draft,
              onChange: setDraft,
              disabled: !!restoring || activeSession?.readOnly,
              placeholder: activeSession?.readOnly
                ? '此会话有未完成的记录或无法识别的分支，请在原设备核对。'
                : '输入你的阅读问题…',
            }}
            permissions={permissions}
            quotes={parts.quotes}
            removeQuote={parts.removeQuote}
            previewSource={({ source }, index) => {
              if (source) setPreview({ citation: sourceCitation(source, index + 1), sha: source.fileSha256 });
            }}
            jumpToQuote={openBook && edition ? (locator) => {
              const query = new URLSearchParams({ cfi: locator, sha: edition });
              navigate(`/read/${encodeURIComponent(selectedBookKey)}?${query}`);
            } : undefined}
            refs={refs}
            referencesDisabled={
              unavailable || turnBusy || compressing || staleBranch || !!activeSession?.readOnly
            }
            image={{
              draft: attachment,
              disabled: unavailable || turnBusy || compressing || !!activeSession?.readOnly,
            }}
            imageScope={refs.scope}
            pdf={pdf}
            imageBusy={turnBusy || compressing}
            associated={!!selectedBookKey}
            bookTitle={associatedBook?.title}
            openBook={openBook}
            library={scope === 'library'}
            leaveLibrary={() => chooseScope(selectedBookKey ? 'whole_book' : 'general')}
            association={
              <>
                <label>
                  关联书籍
                  <select
                    aria-label="关联书籍"
                    data-testid="ai-book-select"
                    disabled={!!activeSessionId || awaitingRoute || turnBusy}
                    title={activeSession ? '如需换书，请新开对话。' : undefined}
                    value={selectedBookKey}
                    onChange={(e) => {
                      const nextKey = e.target.value;
                      setOptions({});
                      chooseDraft(nextKey, scope === 'library' || (nextKey && scope === 'notes') ? scope : undefined);
                    }}
                    className="h-8 max-w-[200px] rounded-xl border px-2.5 text-[12.5px] outline-none"
                    style={{
                      backgroundColor: 'var(--anx-surface)',
                      borderColor: 'var(--anx-outline-variant)',
                    }}
                  >
                    <option value="">全局自由对话</option>
                    {books.map((b) => (
                      <option key={b.bookKey} value={b.bookKey}>
                        《{b.title}》
                      </option>
                    ))}
                  </select>
                </label>
                {activeSessionId && <small>如需换书，请新开对话。</small>}
              </>
            }
            streaming={streaming || !!background.liveHere}
            send={() => void handleSend()}
            stop={(streaming ? requestId : background.liveHere && background.live?.canStop) ? stopReply : undefined}
            disabled={
              turnBusy ||
              role.blocked ||
              !!chatModel.issue ||
              scopeIssue ||
              unavailable ||
              composer.stale ||
              attachment.reading ||
              (!draft.trim() && !refs.hasItems && !attachment.image) ||
              staleBranch ||
              compressing ||
              !!activeSession?.readOnly
            }
          >
            <ReadingTools
              model={
                <ChatModelPicker
                  model={chatModel}
                  disabled={
                    unavailable || turnBusy || compressing || staleBranch || !!activeSession?.readOnly
                  }
                />
              }
              parameters={
                <>
                  <select
                    aria-label="检索范围"
                    data-testid="ai-scope-select"
                    value={scope}
                    onChange={(e) => chooseScope(e.target.value)}
                    className="h-8 rounded-xl border px-2.5 text-[12.5px] outline-none"
                    style={{
                      backgroundColor: 'var(--anx-surface)',
                      borderColor: 'var(--anx-outline-variant)',
                    }}
                  >
                    {scopeIssue && <option value={scope} disabled>请重新选择检索范围</option>}
                    {SCOPE_OPTIONS.map((opt) => (
                      <option
                        key={opt.id}
                        value={opt.id}
                        disabled={!selectedBookKey && (opt.id === 'whole_book' || opt.id === 'notes')}
                      >
                        {opt.label}
                      </option>
                    ))}
                  </select>

                  {role.picker(
                    unavailable || turnBusy || compressing || staleBranch || upsertSessionMut.isPending,
                  )}
                </>
              }
              permissions={permissions}
              bookKey={selectedBookKey}
              library={scope === 'library'}
              options={options}
              change={(next) => {
                if (next.webSearch !== options.webSearch || next.searchBook !== options.searchBook)
                  setErrorMsg(null);
                permissions.change(next);
              }}
              hasBook={!!selectedBookKey}
              format={bookMap.get(selectedBookKey)?.format}
              disabled={turnBusy || staleBranch || !!activeSession?.readOnly}
            />
          </Composer>
        </div>
      </main>
    </div>
  );
}
