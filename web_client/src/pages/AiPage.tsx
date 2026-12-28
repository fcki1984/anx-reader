import { ChatAdd, ChatMore, LatestMessage, toggleMessageActions } from '../components/ChatMenu';
import { useChatBranches } from '../components/ChatBranches';
import { useReplyView, promptPath } from '../components/useReplyView';
import { PanelLeft } from 'lucide-react';
import { ChatModelPicker } from '../components/ChatModelPicker';
import { useChatModel } from '../api/chatModel';
import { ChatDisplay, useChatDisplay } from '../components/ChatDisplay';
import { useChatScroll } from '../components/useChatScroll';
import { SaveReplyNote } from '../components/SaveReplyNote';
import { ChatSessionList, SessionExports } from '../components/ChatSessionList';
import { PersonalMemory, UsedMemories } from '../components/PersonalMemory';
import { CompanionVersions } from '../components/CompanionVersions';
import { useSessionRole } from '../components/SessionRole';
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
  BranchPicker,
  ConversationReview,
  MessageExtras,
  SessionDetails,
  TurnResults,
  ToolSteps,
} from '../components/ConversationDetails';
import { InteractiveReply } from '../components/InteractiveReply';
import { ReadingMarkdown } from '../components/ReadingMarkdown';
import { ReadingTools, conversationTools } from '../components/ReadingTools';
import { forgetToolPermissions, useToolPermissions } from '../components/ToolPermissions';
import { CitationPreview } from '../components/CitationPreview';
import { deleteChatDrafts, useChatDraft } from '../api/useChatDraft';
import { draftBranch, imageModelIssue, useChatParts } from '../api/chatDraftParts';
import React, { useEffect, useMemo, useRef, useState } from 'react';
import { useMutation, useQuery, useQueryClient } from '@tanstack/react-query';
import {
  BookOpen,
  Brain,
  ExternalLink,
  Layers,
  Plus,
  Send,
  Settings,
  Sparkles,
  Square,
  Trash2,
  X,
} from 'lucide-react';
import { useNavigate, useSearchParams } from 'react-router-dom';
import { SkillGuide, EnableSkill, SkillTrial } from '../components/SkillChoices';
import { enableSkill, previousDraft, savePrevious } from '../api/skillSelection';
import { api, ApiError, libraryStorageKey } from '../api/client';
import { aiTabChoice, rememberAiTab, rememberChat } from '../api/sessionChoice';
import { modelContext } from '../api/context';
import type { AiChatMessage, AiCitation, AiSession, CloudBook } from '../api/types';

type KnowledgeTab = 'roles' | 'skills' | 'memories';

interface KnowledgeRecord {
  text?: string;
  tags?: string[];
  name?: string;
  body?: string;
  bookKey?: string;
}

const SCOPE_OPTIONS = [
  { id: 'general', label: '自由对话' },
  { id: 'whole_book', label: '全书检索' },
  { id: 'notes', label: '本书笔记' },
  { id: 'library', label: '全库检索' },
] as const;

const KNOWLEDGE_TABS: Array<{ id: KnowledgeTab; label: string; hint: string }> = [
  { id: 'roles', label: '伴读角色', hint: '定制 AI 伴读的身份视角（如文学评论家、苏格拉底导师）' },
  {
    id: 'skills',
    label: '技能',
    hint: '在「对话参数」允许模型按需调用技能。自定义技能需在此浏览器先启用，内容变化后要重新确认。',
  },
  { id: 'memories', label: '记忆库', hint: '可以在对话中手动选择本轮要用的记忆。' },
];

export function AiPage() {
  const navigate = useNavigate();
  const [searchParams, setSearchParams] = useSearchParams();
  const [preview, setPreview] = useState<AiCitation>();
  const queryClient = useQueryClient();

  const [chatLibrary] = useState(() => libraryStorageKey('chat-maintenance'));
  // Router transitions can commit after an ordinary state update. A second
  // copy of the session id would mistake our first send for a back gesture.
  const [initialChoice] = useState(aiTabChoice);
  const [restoring, setRestoring] = useState(() => !searchParams.has('session') && !!initialChoice.id);
  const activeSessionId = searchParams.get('session') ?? (restoring ? initialChoice.id : '');
  const openingTurn = useRef<string | null>(null);
  const lastSessionId = useRef(activeSessionId);
  const management = searchParams.get('manage');
  const fromSettings = !!management && searchParams.get('from') === 'settings';
  const [collapsed, setCollapsed] = useState(false);
  const sidebar = useRef<HTMLElement>(null);
  const commands = useRef<HTMLDivElement>(null);
  const [showSessions, setShowSessions] = useState(management === 'sessions');
  const [showKnowledge, setShowKnowledge] = useState(() => KNOWLEDGE_TABS.some((t) => t.id === management));
  const [knowledgeTab, setKnowledgeTab] = useState<KnowledgeTab>(
    () => KNOWLEDGE_TABS.find((t) => t.id === management)?.id ?? 'roles',
  );
  const closeManager = () => {
    if (fromSettings) {
      navigate(-1);
      return;
    }
    setShowKnowledge(false);
    setShowSessions(false);
    if (management) {
      const next = new URLSearchParams(searchParams);
      next.delete('manage');
      setSearchParams(next, { replace: true });
    }
  };

  // Composer & active draft state
  const [selectedBookKey, setSelectedBookKey] = useState(() =>
    searchParams.has('session') ? '' : initialChoice.bookKey,
  );
  const composer = useChatDraft(activeSessionId, selectedBookKey);
  const { draft, setDraft, clearSubmitted } = composer;
  const [reset, resetPending] = React.useReducer((i) => i + 1, 0);
  const [scope, setScope] = useState<string>(() => (selectedBookKey ? 'whole_book' : 'general'));
  const assistance = useTurnAssistance();
  const [chosen, setChosen] = useState<
    { sessionId: string; tip: number; revision?: number } | { sessionId: string; review: true }
  >();
  const [notice, setNotice] = useState('');
  const [streaming, setStreaming] = useState(false);
  const [streamText, setStreamText] = useState('');
  const [streamSteps, setStreamSteps] = useState<AiChatMessage['toolSteps']>();
  const [streamCitations, setStreamCitations] = useState<AiCitation[]>([]);
  const [errorMsg, setErrorMsg] = useState<string | null>(null);
  const [compressing, setCompressing] = useState(false);

  // Knowledge drawer add form
  const [editingItem, setEditingItem] = useState<{ id: string; revision: string; data: KnowledgeRecord }>();
  const [catalogNotice, setCatalogNotice] = useState('');
  const previous = editingItem && previousDraft(knowledgeTab, editingItem.id, editingItem.revision);
  const [kName, setKName] = useState('');
  const isMemory = knowledgeTab === 'memories';
  const [kBody, setKBody] = useState('');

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
      await api.stopReply(requestId);
    } catch {
      if (active && active === abortRef.current) setErrorMsg('未能确认停止，请检查连接和会话记录。');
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
    refetchInterval: (query) =>
      query.state.data?.sessions.some((s) => s.id === activeSessionId && s.replying) ? 2500 : false,
  });
  const configQuery = useQuery({
    queryKey: ['servicesConfig'],
    queryFn: () => api.getServicesConfig(),
  });
  const activeKnowledgeQuery = useQuery({
    queryKey: ['readingData', knowledgeTab],
    queryFn: () => api.listReadingData<KnowledgeRecord>(knowledgeTab),
    enabled: showKnowledge && !isMemory,
  });

  const books = booksQuery.data?.books ?? [];
  const bookMap = useMemo(() => new Map<string, CloudBook>(books.map((b) => [b.bookKey, b])), [books]);
  const permissions = useToolPermissions(activeSessionId, {
    book: !!selectedBookKey,
    format: bookMap.get(selectedBookKey)?.format,
  });
  const { options, setOptions } = permissions;
  const sessions = sessionsQuery.data?.sessions ?? [];

  const activeSession = useMemo(
    () => sessions.find((s) => s.id === activeSessionId) ?? null,
    [sessions, activeSessionId],
  );

  const chatModel = useChatModel(activeSession, configQuery, () => setErrorMsg(null));

  // The chosen thread and the unsubmitted new-chat draft coexist. Do not
  // open the latter while awaiting history, even if it already contains text.
  useEffect(() => {
    if (!restoring) return;
    if (searchParams.has('session')) {
      setRestoring(false);
      return;
    }
    if (!sessionsQuery.data || sessionsQuery.isFetching || sessionsQuery.isError) return;
    if (activeSession && !activeSession.archived && (activeSession.bookKey ?? '') === initialChoice.bookKey) {
      setSearchParams({ ...Object.fromEntries(searchParams), session: activeSession.id }, { replace: true });
    } else {
      rememberAiTab('', initialChoice.bookKey);
      setRestoring(false);
    }
  }, [
    restoring,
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
      setSelectedBookKey('');
      setScope('general');
      rememberAiTab('', '');
    }
  }, [
    activeSessionId,
    selectedBookKey,
    streaming,
    booksQuery.data,
    booksQuery.isFetching,
    booksQuery.isError,
  ]);
  const unavailable =
    restoring || (!!activeSessionId && (!activeSession || (activeSession.bookKey ?? '') !== selectedBookKey));
  // Keep the branch (and any pending image read) stable until we know what
  // changed. A review of a new message is not a branch selection.
  const choice = chosen?.sessionId === activeSessionId ? chosen : undefined;
  const selected = choice && 'tip' in choice ? choice : undefined;
  const staleBranch = !!choice && ('review' in choice || choice.revision !== activeSession?.revision);
  const tip = selected?.tip ?? activeSession?.activeTip;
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
  useEffect(() => {
    setChosen(undefined);
    setNotice('');
  }, [activeSessionId]);
  React.useLayoutEffect(() => {
    if (lastSessionId.current === activeSessionId) return;
    lastSessionId.current = activeSessionId;
    const continuing = openingTurn.current === activeSessionId;
    openingTurn.current = null;
    if (continuing) return;
    reply.clear();
    setCompressing(false);
    setPreview(undefined);
    assistance.reset();
    abortRef.current?.abort();
    abortRef.current = null;
    setStreaming(false);
    setStreamText('');
    setStreamCitations([]);
    setStreamSteps(undefined);
    setErrorMsg(null);
    setOptions({});
    chatModel.reset();
    role.reset();
  }, [activeSessionId]);

  React.useLayoutEffect(() => {
    if (activeSession && !restoring) {
      if (!activeSession.archived) {
        rememberChat(activeSession.bookKey ?? '', activeSession.id);
        rememberAiTab(activeSession.id, activeSession.bookKey ?? '');
      }
      setSelectedBookKey(activeSession.bookKey ?? '');
      if (activeSession.scope && SCOPE_OPTIONS.some((o) => o.id === activeSession.scope))
        setScope(activeSession.scope);
      else setScope(activeSession.bookKey ? 'whole_book' : 'general');
    }
  }, [activeSession?.id, activeSession?.bookKey, restoring]);

  const scroll = useChatScroll(activeSession?.id ?? '', tip, streaming);

  const checkChatLibrary = () => {
    if (chatLibrary !== libraryStorageKey('chat-maintenance')) throw new Error('书库已切换，请刷新。');
  };
  const removedSessions = (ids: string[]) => {
    if (chatLibrary !== libraryStorageKey('chat-maintenance')) return;
    deleteChatDrafts(ids);
    forgetToolPermissions(ids);
    if (!ids.includes(lastSessionId.current)) return;
    rememberAiTab('', selectedBookKey);
    setSearchParams({}, { replace: true });
  };
  const upsertSessionMut = useMutation({
    networkMode: 'always',
    mutationFn: ({ id, data }: { id: string; data: Partial<AiSession> }) => {
      checkChatLibrary();
      return api.upsertAiSession(id, data);
    },
    onSettled: () => void queryClient.invalidateQueries({ queryKey: ['aiSessions'] }),
  });

  const saveKnowledgeMut = useMutation({
    mutationFn: ({ kind, id, data }: { kind: KnowledgeTab; id: string; data: KnowledgeRecord }) =>
      api.upsertReadingData(kind, id, data, editingItem?.revision),
    onError: (_, vars) => void queryClient.invalidateQueries({ queryKey: ['readingData', vars.kind] }),
    onSuccess: (saved, vars) => {
      try {
        if (editingItem) savePrevious(vars.kind, vars.id, saved.revision, editingItem.data);
        setCatalogNotice(vars.kind === 'skills' ? '已保存。核对新指令后可在此浏览器启用。' : '已保存。');
      } catch {
        setCatalogNotice('已保存，但未能在此浏览器保留上一版。');
      }
      setEditingItem(undefined);
      setKName('');
      setKBody('');
      void queryClient.invalidateQueries({ queryKey: ['readingData', vars.kind] });
    },
  });

  const deleteKnowledgeMut = useMutation({
    mutationFn: ({ kind, id, revision }: { kind: KnowledgeTab; id: string; revision?: string }) =>
      api.deleteReadingData(kind, id, revision),
    onError: (_, vars) => void queryClient.invalidateQueries({ queryKey: ['readingData', vars.kind] }),
    onSuccess: (_, vars) => {
      try {
        savePrevious(vars.kind, vars.id);
        if (vars.kind === 'skills') enableSkill(vars.id);
        setCatalogNotice('已删除。');
      } catch {
        setCatalogNotice('已删除，但未能清理此浏览器的上一版。');
      }
      void queryClient.invalidateQueries({ queryKey: ['readingData', vars.kind] });
    },
  });

  const startNewSession = () => {
    reply.clear();
    setShowSessions(false);
    setOptions({});
    chatModel.reset();
    role.reset();
    abortRef.current?.abort();
    setStreaming(false);
    setStreamText('');
    setStreamCitations([]);
    setErrorMsg(null);
    setRestoring(false);
    resetPending();
    rememberAiTab('', selectedBookKey);
    rememberChat(selectedBookKey, '');
    openingTurn.current = null;
    setSearchParams({});
  };

  const selectSession = (s: AiSession) => {
    setShowSessions(false);
    if (s.id === activeSessionId && !restoring) return;
    setRestoring(false);
    setOptions({});
    abortRef.current?.abort();
    setStreaming(false);
    setStreamText('');
    setStreamCitations([]);
    setErrorMsg(null);
    openingTurn.current = null;
    setSearchParams({ session: s.id });
  };

  const refresh = async (id: string) => {
    const result = await sessionsQuery.refetch();
    return result.isSuccess ? result.data.sessions.find((s) => s.id === id) : undefined;
  };
  const path = visibleMessages(activeSession?.messages ?? [], tip);
  const view = reply.render(
    activeSession,
    path,
    streaming,
    {
      id: 'streaming',
      role: 'assistant',
      toolSteps: streamSteps,
      citations: streamCitations,
      content: streamText || '正在生成回复…',
      model: chatModel.model,
    },
    () => refresh(activeSessionId),
  );
  const displayedMessages = view.rows;
  const branches = useChatBranches(
    activeSession,
    tip,
    streaming || view.waiting || compressing || role.pending || upsertSessionMut.isPending,
    (saved, index) => {
      setChosen({ sessionId: saved.id, tip: index, revision: saved.revision });
      reply.clear();
      resetPending();
      assistance.reset();
      setOptions({});
      setNotice('');
    },
    selectSession,
    setErrorMsg,
  );
  const turnBusy = streaming || view.waiting || branches.saving;
  const associate = () => {
    if (activeSessionId) startNewSession();
    requestAnimationFrame(() => {
      const menu = commands.current?.querySelector<HTMLDetailsElement>('.anx-chat-add');
      if (menu) {
        menu.open = true;
        menu.querySelector('select')?.focus();
      }
    });
  };
  const lastAnswer = displayedMessages.filter((m) => m.role === 'assistant').at(-1);
  const parts = useChatParts(
    composer.slot,
    draftBranch(activeSession?.messages ?? [], tip),
    bookMap.get(selectedBookKey)?.fileSha256,
  );
  const quote = parts.value.quote;
  const refs = useChatReferences(activeSessionId, selectedBookKey, displayedMessages, parts, tip, reset);
  const attachment = useChatImage(refs.scope, parts);
  // Compare only settled turns. A refresh during our own PUT can contain
  // just the user message, or a concurrent reply that will make the PUT fail.
  const priorPath = useRef<AiSession | null>(null);
  const ownTurn = useRef<{ session: string; question?: string; answer?: string } | null>(null);
  React.useLayoutEffect(() => {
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
  }, [activeSession, activeSessionId, streaming]);
  const handleSend = async (resend?: Resend) => {
    const retry = resend?.retryMessageId;
    const content = resend?.content ?? refs.question(draft);
    if (
      turnBusy ||
      role.blocked ||
      !!chatModel.issue ||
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
      content: resend ? content : refs.attach(quote ? '「' + quote.text + '」\n' + content : content),
      timestampMs: nowMs,
    };
    const priorMessages = activeSession?.messages ?? [];
    setNotice('');
    const nextMessages = [...priorMessages, userMsg];

    const sessionTitle =
      activeSession?.customTitle ||
      activeSession?.title ||
      (content.length > 26 ? `${content.slice(0, 26)}…` : content);

    assistance.reset();
    setRequestId('');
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
    function failed(message: string) {
      if (reported || ac.signal.aborted || library !== libraryStorageKey('chat') || !parts.current()) return;
      reported = true;
      const restored =
        committed && !resend && attachment.image && composer.restoreRejected(sid, parts.restore);
      setErrorMsg(restored ? message + ' 已保留输入和附图，请核对模型是否支持图片。' : message);
    }
    try {
      if (!(await role.verify()) || !(await chatModel.verify())) return;
      // The verification above refreshes the cloud model catalog. Resolve
      // follows again before saving this question, retaining explicit pins.
      tools = conversationTools(options, queryClient.getQueryData(['servicesConfig']));
      if (typeof tools === 'string') {
        failed(tools);
        return;
      }
      const checkpoint = resend ? undefined : preparedSummary(activeSession, tip);
      if (ac.signal.aborted || library !== libraryStorageKey('chat')) return;
      const turn =
        retry && activeSession?.revision
          ? { seq: activeSession.revision }
          : await upsertSessionMut.mutateAsync({
              id: sid,
              data: {
                ...(activeSession ?? {}),
                id: sid,
                title: sessionTitle,
                bookKey: selectedBookKey || null,
                scope,
                roleId,
                ...(checkpoint ? { contextSummary: checkpoint } : {}),
                messages: nextMessages,
                ...(resend ? { editMessageId: resend.source.id } : {}),
                continueFrom: tip ?? (activeSession?.messages ?? []).length - 1,
              },
            });
      if (!resend && parts.current()) {
        committed = true;
        refs.committed(sid);
        parts.consumed();
        clearSubmitted(sid, !ac.signal.aborted);
      }
      resend?.onSaved?.();
      if (ac.signal.aborted || library !== libraryStorageKey('chat') || !parts.current()) return;
      reply.update({ revision: turn.seq });
      ownTurn.current = { session: sid, question: retry ? resend?.source.id : userMsg.id };
      if (!retry) setChosen(undefined);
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
      rememberAiTab(sid, selectedBookKey);
      rememberChat(selectedBookKey, sid);
      if (activeSessionId !== sid) {
        permissions.remember(sid);
        openingTurn.current = sid;
        setSearchParams({ session: sid });
      }

      setStreamText('');
      setStreamCitations([]);
      await api.streamAiChat(
        {
          sessionId: sid,
          sessionTitle,
          bookKey: selectedBookKey || undefined,
          scope,
          roleId,
          ...tools,
          ...chatModel.request,
          ...assistance.startTurn(),
          discussionGrant:
            (scope === 'notes' || options.searchNotes) && options.discussionGrant === selectedBookKey
              ? selectedBookKey
              : undefined,
          replyGrant:
            (scope === 'notes' || options.searchNotes) &&
            options.discussionGrant === selectedBookKey &&
            options.replyGrant === selectedBookKey
              ? selectedBookKey
              : undefined,
          utcOffsetMinutes: -new Date().getTimezoneOffset(),
          fileSha256: bookMap.get(selectedBookKey)?.fileSha256,
          searchBook: !!selectedBookKey && options.searchBook,
          bookAgent: selectedBookKey ? tools.bookAgent : undefined,
          semanticModel: selectedBookKey ? options.semanticModel : undefined,
          searchNotes: !!selectedBookKey && options.searchNotes,
          revision: turn.seq,
          messages: modelContext(requested, checkpoint ?? activeSession?.contextSummary),
          selectedText: resend ? undefined : quote?.text,
          selectedCfi: resend ? undefined : quote?.cfi,
          pinnedReferences: refs.pinIds,
          sendImage: resend ? resend.image : !!attachment.upload,
          retryMessageId: retry,
          persistMessages: retry
            ? undefined
            : nextMessages.map(({ id, role, content }) => ({ id, role, content })),
        },
        {
          onMemory: (added) => {
            if (ac.signal.aborted) return;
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
          onToolSteps: (steps) => {
            if (!ac.signal.aborted && library === libraryStorageKey('chat')) setStreamSteps(steps);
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
              if (ownTurn.current?.session === sid) ownTurn.current.answer = answer.messageId;
              setChosen(undefined);
              void assistance.run(sid, answer, priorMessages.length === 0);
            }
          },
        },
        ac.signal,
      );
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

  const jumpToCitation = (c: AiCitation) => {
    if (!c.bookKey) return;
    const qs = c.locator ? `?cfi=${encodeURIComponent(c.locator)}` : '';
    navigate(`/read/${encodeURIComponent(c.bookKey)}${qs}`);
  };

  return (
    <div className="flex h-full overflow-hidden">
      {preview && (
        <CitationPreview
          citation={preview}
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
              className={management ? '' : split.toggle}
              aria-label="关闭会话列表"
              onClick={closeManager}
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
        className={
          (showSessions ? 'hidden' : 'flex') + ' min-w-0 flex-1 flex-col overflow-hidden ' + split.chat
        }
      >
        <header
          style={{ borderColor: 'var(--anx-outline-variant)' }}
          className="grid shrink-0 grid-cols-[auto_1fr_auto] items-center gap-2 border-b px-3 py-1.5"
        >
          <button
            type="button"
            aria-label="会话列表"
            title="会话列表"
            className="grid size-9 place-items-center rounded-lg"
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
            <PanelLeft size={18} />
          </button>
          <strong className="truncate text-center text-sm">
            {activeSession?.customTitle || activeSession?.title || '新对话'}
          </strong>
          <ChatMore key={activeSessionId}>
            <div className="anx-chat-menu-row">
              <ChatDisplay display={display} />
              对话显示
            </div>
            {activeSession && (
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
            )}
            {branches.clone}
            <BranchPicker
              session={activeSession}
              tip={tip}
              disabled={turnBusy || compressing || role.pending}
              onSelect={branches.select}
            />
            {activeSession && (
              <SessionCompression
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
            )}
            {activeSession && (
              <SessionExports
                session={activeSession}
                path={displayedMessages}
                book={activeSession.bookKey ? bookMap.get(activeSession.bookKey) : undefined}
                disabled={staleBranch || unavailable || turnBusy}
                onStatus={setNotice}
              />
            )}
            <button
              type="button"
              data-testid="ai-knowledge-btn"
              onClick={(e) => {
                e.currentTarget.closest('details')?.removeAttribute('open');
                setShowKnowledge((v) => !v);
              }}
              className="flex h-8 items-center gap-1 rounded-xl border px-2.5 text-[12px] font-medium"
              style={{
                backgroundColor: showKnowledge ? 'var(--anx-primary-container)' : 'transparent',
                color: showKnowledge ? 'var(--anx-on-primary-container)' : 'var(--anx-on-surface)',
                borderColor: 'var(--anx-outline-variant)',
              }}
            >
              <Brain size={13} />
              角色与记忆
            </button>
            <button
              type="button"
              onClick={() => navigate('/settings?section=ai&item=providers')}
              className="flex h-8 items-center gap-1 rounded-xl border px-2.5 text-[12px]"
              style={{ borderColor: 'var(--anx-outline-variant)' }}
              title="配置 AI 供应商与密钥（仅存于服务端）"
            >
              <Settings size={13} />
              AI 服务
            </button>
          </ChatMore>
        </header>

        {unavailable && !streaming && (
          <small role="status" className="block px-4 py-1">
            {sessionsQuery.isError ? (
              <button type="button" onClick={() => void sessionsQuery.refetch()}>
                对话加载失败，点击重试
              </button>
            ) : sessionsQuery.isFetching || activeSession ? (
              '正在读取对话…'
            ) : (
              '此会话暂时不可用，可从会话列表新开对话。'
            )}
          </small>
        )}
        <RecalledTurns sessionId={activeSessionId} messages={displayedMessages} />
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
                      message={m}
                      streaming
                      onJumpCitation={setPreview}
                    />
                  ) : (
                    <ChatBubble
                      key={JSON.stringify([activeSessionId, view.rowKey(m.id)])}
                      message={m}
                      imagePreview={attachment.preview(activeSessionId, m.id)}
                      actions={
                        <>
                          {branches.picker(m)}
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
                              staleBranch ||
                              role.blocked ||
                              !!chatModel.issue ||
                              !activeSession?.revision ||
                              !!activeSession.readOnly
                            }
                            submit={handleSend}
                          />
                        </>
                      }
                      extra={
                        <>
                          {!streaming && !unavailable && m === lastAnswer && (
                            <UsedMemories sessionId={activeSessionId} messageId={m.id} />
                          )}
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
                      onJumpCitation={setPreview}
                    />
                  ),
                )}

                {errorMsg && (
                  <div className="rounded-xl border border-red-400/40 bg-red-500/10 px-4 py-2.5 text-[13px] text-red-600 dark:text-red-300">
                    {errorMsg}
                    {!streaming && <ToolSteps steps={streamSteps} />}
                  </div>
                )}
                {!streaming &&
                  assistance.render(activeSessionId, displayedMessages.at(-1), (q) =>
                    setDraft(draft ? draft + '\n' + q : q),
                  )}
              </div>
            )}
          </div>
        </div>

        {/* Bottom Input Composer */}
        <div
          className="border-t px-4 py-3"
          style={{
            backgroundColor: 'var(--anx-surface-container)',
            borderColor: 'var(--anx-outline-variant)',
          }}
        >
          {quote && (
            <div className="mx-3 flex items-center gap-2 rounded-xl bg-[var(--anx-surface-container)] p-3 text-sm">
              <span className="line-clamp-3 flex-1">「{quote.text}」</span>
              <button type="button" aria-label="移除选文" onClick={() => parts.update({ quote: undefined })}>
                ×
              </button>
            </div>
          )}
          {composer.alternatives(streaming, resetPending)}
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
          {staleBranch && <ConversationReview onContinue={() => setChosen(undefined)} />}
          <form
            onSubmit={(e) => {
              e.preventDefault();
              void handleSend();
            }}
            className="mx-auto flex max-w-3xl items-end gap-2"
          >
            <MessageInput
              scope={composer.slot}
              data-testid="ai-chat-input"
              value={draft}
              onChange={setDraft}
              disabled={activeSession?.readOnly}
              placeholder={
                activeSession?.readOnly
                  ? '此会话有未完成的记录或无法识别的分支，请在原设备核对。'
                  : '输入你的阅读问题…'
              }
            />
            {streaming ? (
              <button
                type="button"
                disabled={!requestId}
                onClick={() => void stopReply()}
                className="flex h-10 items-center gap-1.5 rounded-2xl bg-red-500 px-4 text-[13px] font-medium text-white"
              >
                <Square size={14} />
                停止
              </button>
            ) : (
              <button
                type="submit"
                data-testid="ai-chat-send-btn"
                disabled={
                  turnBusy ||
                  role.blocked ||
                  !!chatModel.issue ||
                  unavailable ||
                  composer.stale ||
                  attachment.reading ||
                  (!draft.trim() && !refs.hasItems && !attachment.image) ||
                  staleBranch ||
                  compressing ||
                  activeSession?.readOnly
                }
                className="flex h-10 items-center gap-1.5 rounded-2xl px-4 text-[13px] font-medium disabled:opacity-45"
                style={{
                  backgroundColor: 'var(--anx-primary)',
                  color: 'var(--anx-on-primary)',
                }}
              >
                <Send size={14} />
                发送
              </button>
            )}
          </form>
          <div
            ref={commands}
            className="anx-chat-commands mx-auto mt-1 flex max-w-3xl items-center gap-1 text-xs"
          >
            <LatestMessage latest={scroll.latest} />
            <AttachedImage draft={attachment} disabled={turnBusy || compressing} />
            <ChatReferences
              key={refs.scope}
              refs={refs}
              disabled={unavailable || turnBusy || compressing || staleBranch || !!activeSession?.readOnly}
              add={(picker, attached) => (
                <ChatAdd attached={attached || !!attachment.image || !!selectedBookKey}>
                  {picker}
                  <div className="anx-chat-menu-row">
                    <ChatImage
                      key={refs.scope}
                      draft={attachment}
                      disabled={unavailable || turnBusy || compressing || !!activeSession?.readOnly}
                    />
                  </div>
                  <label>
                    关联书籍
                    <select
                      aria-label="关联书籍"
                      data-testid="ai-book-select"
                      disabled={!!activeSessionId || turnBusy}
                      title={activeSession ? '如需换书，请新开对话。' : undefined}
                      value={selectedBookKey}
                      onChange={(e) => {
                        const nextKey = e.target.value;
                        rememberChat(nextKey, '');
                        rememberAiTab('', nextKey);
                        setSelectedBookKey(nextKey);
                        setOptions({});
                        chatModel.reset();
                        if (nextKey && scope === 'general') setScope('whole_book');
                        if (!nextKey && (scope === 'whole_book' || scope === 'notes')) {
                          setScope('general');
                        }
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
                </ChatAdd>
              )}
            />
            <ReadingTools
              associate={associate}
              newForBook={!!activeSessionId}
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
                    onChange={(e) => {
                      setScope(e.target.value);
                      setOptions((prev) => ({ ...prev, discussionGrant: undefined, replyGrant: undefined }));
                    }}
                    className="h-8 rounded-xl border px-2.5 text-[12.5px] outline-none"
                    style={{
                      backgroundColor: 'var(--anx-surface)',
                      borderColor: 'var(--anx-outline-variant)',
                    }}
                  >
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
              notesScope={scope === 'notes'}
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
              hasBook={!!selectedBookKey}
              format={bookMap.get(selectedBookKey)?.format}
              disabled={turnBusy || staleBranch || !!activeSession?.readOnly}
            />
          </div>
        </div>
      </main>

      {/* Companion settings */}
      {showKnowledge && (
        <aside
          aria-label="伴读设置"
          className="absolute inset-y-0 right-0 z-30 flex w-full max-w-96 shrink-0 flex-col border-l shadow-xl xl:static xl:w-80"
          style={{
            backgroundColor: 'var(--anx-surface-container)',
            borderColor: 'var(--anx-outline-variant)',
          }}
        >
          <div
            className="flex items-center justify-between border-b px-4 py-3"
            style={{ borderColor: 'var(--anx-outline-variant)' }}
          >
            <div className="flex items-center gap-2 font-semibold text-[15px]">
              <Layers size={16} style={{ color: 'var(--anx-primary)' }} />
              伴读设置
            </div>
            <button type="button" aria-label="关闭伴读设置" onClick={closeManager}>
              <X size={16} />
            </button>
          </div>

          <div
            className="flex flex-wrap gap-1 border-b px-3 py-2"
            style={{ borderColor: 'var(--anx-outline-variant)' }}
          >
            {KNOWLEDGE_TABS.map((t) => (
              <button
                key={t.id}
                type="button"
                disabled={saveKnowledgeMut.isPending}
                onClick={() => {
                  if (t.id !== knowledgeTab) {
                    setCatalogNotice('');
                    setEditingItem(undefined);
                    saveKnowledgeMut.reset();
                    deleteKnowledgeMut.reset();
                    setKName('');
                    setKBody('');
                    setKnowledgeTab(t.id);
                  }
                }}
                className="rounded-lg px-2.5 py-1 text-[12px] font-medium"
                style={{
                  backgroundColor: knowledgeTab === t.id ? 'var(--anx-primary-container)' : 'transparent',
                  color:
                    knowledgeTab === t.id
                      ? 'var(--anx-on-primary-container)'
                      : 'var(--anx-on-surface-variant)',
                }}
              >
                {t.label}
              </button>
            ))}
          </div>

          <div className="flex-1 space-y-3 overflow-y-auto p-3.5">
            <div className="text-[12px] opacity-70">
              {KNOWLEDGE_TABS.find((t) => t.id === knowledgeTab)?.hint}
            </div>

            {knowledgeTab === 'skills' && <SkillGuide />}
            {isMemory ? (
              <PersonalMemory key={activeSessionId} sessionId={activeSessionId} />
            ) : (
              <>
                <form
                  onSubmit={(e) => {
                    e.preventDefault();
                    if (!kName.trim() || !kBody.trim() || saveKnowledgeMut.isPending) return;
                    if (
                      activeKnowledgeQuery.data?.items.some(
                        (item) =>
                          item.id !== editingItem?.id &&
                          item.data.name?.toLowerCase() === kName.trim().toLowerCase(),
                      )
                    ) {
                      setCatalogNotice('名称已存在，请换一个名称。');
                      return;
                    }
                    const id =
                      editingItem?.id ??
                      `${knowledgeTab}_${Array.from(crypto.getRandomValues(new Uint8Array(16)), (b) => b.toString(16).padStart(2, '0')).join('')}`;
                    saveKnowledgeMut.mutate({
                      kind: knowledgeTab,
                      id,
                      data: { name: kName.trim(), body: kBody.trim() },
                    });
                  }}
                  className="space-y-2 rounded-xl border p-3"
                  style={{
                    backgroundColor: 'var(--anx-surface)',
                    borderColor: 'var(--anx-outline-variant)',
                  }}
                >
                  {knowledgeTab === 'skills' && (
                    <p className="text-xs">
                      写明什么时候使用、何时跳过、依据什么材料、具体步骤和最后如何核对。
                    </p>
                  )}
                  <input
                    value={kName}
                    disabled={saveKnowledgeMut.isPending}
                    onChange={(e) => setKName(e.target.value)}
                    maxLength={80}
                    placeholder="名称 / 标题"
                    className="w-full rounded-lg border px-2.5 py-1.5 text-[12.5px] outline-none"
                    style={{
                      backgroundColor: 'var(--anx-surface-container)',
                      borderColor: 'var(--anx-outline-variant)',
                    }}
                  />
                  <textarea
                    value={kBody}
                    disabled={saveKnowledgeMut.isPending}
                    onChange={(e) => setKBody(e.target.value)}
                    rows={3}
                    maxLength={8000}
                    placeholder="详细指令…"
                    className="w-full rounded-lg border px-2.5 py-1.5 text-[12.5px] outline-none"
                    style={{
                      backgroundColor: 'var(--anx-surface-container)',
                      borderColor: 'var(--anx-outline-variant)',
                    }}
                  />
                  {knowledgeTab === 'skills' && (
                    <SkillTrial key={editingItem?.id ?? 'new'} method={kBody} config={configQuery.data} />
                  )}
                  {previous && (
                    <button
                      type="button"
                      className="text-xs underline"
                      disabled={saveKnowledgeMut.isPending}
                      onClick={() => {
                        setKName(previous.name);
                        setKBody(previous.body);
                        setCatalogNotice('已将此浏览器保存的上一版填入草稿。核对后再保存。');
                      }}
                    >
                      恢复上一版到草稿
                    </button>
                  )}
                  <button
                    type="submit"
                    disabled={saveKnowledgeMut.isPending || !kName.trim() || !kBody.trim()}
                    className="w-full rounded-lg py-1.5 text-[12.5px] font-medium disabled:opacity-45"
                    style={{
                      backgroundColor: 'var(--anx-primary)',
                      color: 'var(--anx-on-primary)',
                    }}
                  >
                    {editingItem ? '保存修改' : '保存条目'}
                  </button>
                  {editingItem && (
                    <button
                      type="button"
                      disabled={saveKnowledgeMut.isPending}
                      onClick={() => {
                        setEditingItem(undefined);
                        setKName('');
                        setKBody('');
                        saveKnowledgeMut.reset();
                      }}
                    >
                      取消编辑
                    </button>
                  )}
                  {saveKnowledgeMut.isError && <p role="alert">未保存。{saveKnowledgeMut.error.message}</p>}
                  {catalogNotice && <p role="status">{catalogNotice}</p>}
                  {deleteKnowledgeMut.isError && (
                    <p role="alert">未删除。{deleteKnowledgeMut.error.message}</p>
                  )}
                </form>

                <div className="space-y-2">
                  {(activeKnowledgeQuery.data?.items ?? []).map((item) => (
                    <div
                      key={item.id}
                      className="rounded-xl border p-3 text-[12.5px]"
                      style={{
                        backgroundColor: 'var(--anx-surface)',
                        borderColor: 'var(--anx-outline-variant)',
                      }}
                    >
                      <div className="flex flex-wrap items-center justify-between gap-2">
                        <span className="font-semibold break-all">{item.data.name || item.id}</span>
                        {knowledgeTab === 'skills' && item.revision && !item.hasConflict && (
                          <EnableSkill
                            id={item.id}
                            name={item.data.name ?? item.id}
                            revision={item.revision}
                          />
                        )}
                        {item.hasConflict ? (
                          <span>待核对</span>
                        ) : (
                          <button
                            type="button"
                            className="ml-auto mr-3"
                            disabled={!item.revision || saveKnowledgeMut.isPending}
                            onClick={(e) => {
                              if (!item.revision) return;
                              setCatalogNotice('');
                              setEditingItem({ id: item.id, revision: item.revision, data: item.data });
                              setKName(item.data.name ?? '');
                              setKBody(item.data.body ?? '');
                              saveKnowledgeMut.reset();
                              e.currentTarget
                                .closest('aside')
                                ?.querySelector('form')
                                ?.scrollIntoView({ block: 'nearest' });
                            }}
                          >
                            编辑
                          </button>
                        )}
                        {!item.hasConflict && (
                          <button
                            type="button"
                            disabled={editingItem?.id === item.id || !item.revision}
                            title="删除"
                            onClick={() => {
                              if (
                                !window.confirm(
                                  '确认删除「' + (item.data.name ?? item.id) + '」？此修改将同步到当前书库。',
                                )
                              )
                                return;
                              deleteKnowledgeMut.mutate({
                                kind: knowledgeTab,
                                id: item.id,
                                revision: item.revision,
                              });
                            }}
                            className="text-red-500 opacity-70 hover:opacity-100"
                          >
                            <Trash2 size={13} />
                          </button>
                        )}
                      </div>
                      {item.hasConflict ? (
                        <CompanionVersions
                          kind={knowledgeTab}
                          item={item}
                          disabled={
                            !!editingItem || saveKnowledgeMut.isPending || deleteKnowledgeMut.isPending
                          }
                        />
                      ) : (
                        <div className="mt-1 whitespace-pre-wrap [overflow-wrap:anywhere] opacity-80">
                          {item.data.text ?? item.data.body}
                        </div>
                      )}
                    </div>
                  ))}
                </div>
              </>
            )}
          </div>
        </aside>
      )}
    </div>
  );
}

function ChatBubble({
  message,
  imagePreview,
  extra,
  actions,
  streaming,
  onJumpCitation,
  onPick,
}: {
  onPick?: (text: string) => void;
  message: AiChatMessage;
  imagePreview?: string;
  extra?: React.ReactNode;
  actions?: React.ReactNode;
  streaming?: boolean;
  onJumpCitation: (c: AiCitation) => void;
}) {
  const isUser = message.role === 'user';
  return (
    <div
      onPointerUp={toggleMessageActions}
      data-chat-row={message.id}
      className={`flex ${isUser ? 'justify-end' : 'justify-start'}`}
    >
      <div
        className="min-w-0 max-w-[88%] rounded-2xl border px-4 py-3 leading-relaxed [overflow-wrap:anywhere]"
        style={{
          backgroundColor: isUser ? 'var(--anx-primary-container)' : 'var(--anx-surface-container)',
          color: isUser ? 'var(--anx-on-primary-container)' : 'var(--anx-on-surface)',
          borderColor: isUser ? 'transparent' : 'var(--anx-outline-variant)',
        }}
      >
        <div className="whitespace-pre-wrap break-words">
          <div data-chat-answer={(!isUser && !streaming) || undefined}>
            {streaming ? (
              <ReadingMarkdown text={message.content} />
            ) : (
              <InteractiveReply message={message} onPick={onPick} onCite={onJumpCitation} />
            )}
          </div>
          <MessageExtras message={message} live={streaming} imagePreview={imagePreview} />
          {extra}
          {message.interruption && (
            <small className="block">
              {message.interruption === 'stopped' ? '已停止' : '生成中断'}
              {message.content.trim() && ' · 已保留部分回复'}
            </small>
          )}
          {streaming && (
            <span className="ml-1 inline-block h-3.5 w-1.5 animate-pulse bg-current align-middle" />
          )}
        </div>

        {/* Clickable Source Citations */}
        {!isUser && message.citations && message.citations.length > 0 && (
          <div
            className="mt-3 space-y-1.5 border-t pt-2.5"
            style={{ borderColor: 'var(--anx-outline-variant)' }}
          >
            <div className="text-[11.5px] font-medium opacity-70">出处 · 点击预览</div>
            <div className="flex flex-wrap gap-1.5">
              {message.citations.map((c) => (
                <button
                  key={`${c.index}-${c.locator}`}
                  type="button"
                  data-testid={`ai-citation-${c.index}`}
                  onClick={() => onJumpCitation(c)}
                  className="flex max-w-full items-center gap-1.5 rounded-xl border px-2.5 py-1 text-left text-[11.5px] transition-colors hover:opacity-85"
                  style={{
                    backgroundColor: 'var(--anx-surface)',
                    borderColor: 'var(--anx-outline-variant)',
                  }}
                  title={c.excerpt}
                >
                  <BookOpen size={12} style={{ color: 'var(--anx-primary)' }} />
                  <span className="font-semibold">[{c.index}]</span>
                  <span className="truncate">
                    {c.bookTitle ? `《${c.bookTitle}》· ` : ''}
                    {c.chapter || '定位'}
                  </span>
                  <ExternalLink size={11} className="shrink-0 opacity-60" />
                </button>
              ))}
            </div>
          </div>
        )}

        {isUser && <div className="flex flex-wrap items-center justify-end gap-1">{actions}</div>}
        {!isUser && !streaming && (
          <div className="mt-1 flex flex-wrap items-center gap-2 text-[11px]">
            {message.model && <span className="text-[var(--anx-on-surface-variant)]">{message.model}</span>}
            {actions}
          </div>
        )}
      </div>
    </div>
  );
}
