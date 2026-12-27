import { ChatDisplay, useChatDisplay } from '../components/ChatDisplay';
import { useChatScroll } from '../components/useChatScroll';
import { SaveReplyNote } from '../components/SaveReplyNote';
import { chatMarkdown, chatTags, SessionManagement, taggedChats } from '../components/SessionManagement';
import { PersonalMemory } from '../components/PersonalMemory';
import { TurnActions, type Resend } from '../components/TurnActions';
import { ChatReferences, useChatReferences } from '../components/ChatReferences';
import { MessageInput } from '../components/MessageInput';
import { ChatImage, useChatImage } from '../components/ChatImage';
import { useTurnAssistance } from '../components/TurnAssistance';
import { preparedSummary } from '../api/compaction';
import { RecalledTurns } from '../components/CompressionSettings';
import { compressBranch, visibleMessages } from '../api/context';
import { BranchPicker, MessageExtras, SessionDetails, TurnResults, ToolSteps } from '../components/ConversationDetails';
import { InteractiveReply } from '../components/InteractiveReply';
import { ReadingMarkdown } from '../components/ReadingMarkdown';
import { ReadingTools, builtinRoles, conversationTools, type TurnOptions } from '../components/ReadingTools';
import { CitationPreview } from '../components/CitationPreview';
import { useChatDraft } from '../api/useChatDraft';
import React, { useEffect, useMemo, useRef, useState } from 'react';
import { useMutation, useQuery, useQueryClient } from '@tanstack/react-query';
import {
  Archive,
  BookOpen,
  Brain,
  Check,
  Copy,
  Download,
  ExternalLink,
  Layers,
  Minimize2,
  Pin,
  Plus,
  Search,
  Send,
  Settings,
  Sparkles,
  Square,
  Trash2,
  X,
} from 'lucide-react';
import { useNavigate, useSearchParams } from 'react-router-dom';
import { SkillGuide, EnableSkill } from '../components/SkillChoices';
import { api, ApiError, libraryStorageKey } from '../api/client';
import { aiTabChoice, rememberAiTab, rememberChat } from '../api/sessionChoice';
import { modelContext } from '../api/context';
import type { AiChatMessage, AiCitation, AiSession, CloudBook } from '../api/types';
import { triggerDownload } from '../reader/locators';

type SessionFilter = 'all' | 'pinned' | 'book' | 'archived';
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
  { id: 'skills', label: '技能', hint: '在对话的「工具与记忆」允许模型按需使用技能。自定义技能需在此浏览器先启用，内容变化后要重新确认。' },
  { id: 'memories', label: '个人记忆', hint: '可以在对话中手动选择本轮要用的记忆。' },
];

export function AiPage() {
  const navigate = useNavigate();
  const [searchParams, setSearchParams] = useSearchParams();
  const [preview, setPreview] = useState<AiCitation>();
  const queryClient = useQueryClient();

  const [filter, setFilter] = useState<SessionFilter>('all');
  const [searchText, setSearchText] = useState('');
  const [filterBookKey, setFilterBookKey] = useState('');
  const [tagFilter, setTagFilter] = useState('');
  const [chatLibrary] = useState(() => libraryStorageKey('chat-maintenance'));
  // Router transitions can commit after an ordinary state update. A second
  // copy of the session id would mistake our first send for a back gesture.
  const [initialChoice] = useState(aiTabChoice);
  const [restoring, setRestoring] = useState(() => !searchParams.has('session') && !!initialChoice.id);
  const activeSessionId = searchParams.get('session') ?? (restoring ? initialChoice.id : '');
  const openingTurn = useRef<string | null>(null);
  const lastSessionId = useRef(activeSessionId);
  const [showSessions, setShowSessions] = useState(false);
  const [showKnowledge, setShowKnowledge] = useState(false);
  const [knowledgeTab, setKnowledgeTab] = useState<KnowledgeTab>('roles');

  // Composer & active draft state
  const [selectedBookKey, setSelectedBookKey] = useState(() => searchParams.has('session') ? '' : initialChoice.bookKey);
  const composer = useChatDraft(activeSessionId, selectedBookKey);
  const {draft, setDraft, clearSubmitted} = composer;
  const [reset, resetPending] = React.useReducer((i) => i + 1, 0);
  const [scope, setScope] = useState<string>(() => selectedBookKey ? 'whole_book' : 'general');
  const assistance = useTurnAssistance();
  const [options, setOptions] = useState<TurnOptions>({});
  const [roleId, setRoleId] = useState('');
  const [chosen, setChosen] = useState<{ sessionId: string; tip: number; revision?: number }>();
  const [notice, setNotice] = useState('');
  const [streaming, setStreaming] = useState(false);
  const [streamText, setStreamText] = useState('');
  const [streamSteps, setStreamSteps] = useState<AiChatMessage['toolSteps']>();
  const [streamCitations, setStreamCitations] = useState<AiCitation[]>([]);
  const [errorMsg, setErrorMsg] = useState<string | null>(null);
  const [copiedId, setCopiedId] = useState<string | null>(null);
  const [compressing, setCompressing] = useState(false);

  // Knowledge drawer add form
  const [editingItem, setEditingItem] = useState<{ id: string; revision: string }>();
  const [kName, setKName] = useState('');
  const isMemory = knowledgeTab === 'memories';
  const [kBody, setKBody] = useState('');

  const abortRef = useRef<AbortController | null>(null);
  const [requestId, setRequestId] = useState('');
  const compression = useRef(0);
  React.useLayoutEffect(() => () => {
    abortRef.current?.abort();
    compression.current++;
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
  const split = display.values.sessions === 'side'
    ? { sidebar: 'min-[660px]:flex min-[660px]:w-64', chat: 'min-[660px]:flex', toggle: 'min-[660px]:hidden' }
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
  });
  const configQuery = useQuery({
    queryKey: ['servicesConfig'],
    queryFn: () => api.getServicesConfig(),
  });
  const rolesQuery = useQuery({
    queryKey: ['readingData', 'roles'],
    queryFn: () => api.listReadingData<KnowledgeRecord>('roles'),
  });
  const activeKnowledgeQuery = useQuery({
    queryKey: ['readingData', knowledgeTab],
    queryFn: () => api.listReadingData<KnowledgeRecord>(knowledgeTab),
    enabled: showKnowledge && !isMemory,
  });

  const books = booksQuery.data?.books ?? [];
  const bookMap = useMemo(() => new Map<string, CloudBook>(books.map((b) => [b.bookKey, b])), [books]);
  const sessions = sessionsQuery.data?.sessions ?? [];
  const roles = rolesQuery.data?.items ?? [];

  const activeProvider = useMemo(() => {
    const ai = configQuery.data?.ai;
    if (!ai) return null;
    return ai.scenes ? ai.scenes.chat : (ai.providers.find((p) => p.id === ai.activeProviderId) ?? null);
  }, [configQuery.data]);

  const matchingSessions = useMemo(() => {
    const q = searchText.trim().toLowerCase();
    return sessions.filter((s) => {
      if (filter === 'archived') {
        if (!s.archived) return false;
      } else {
        if (s.archived) return false;
        if (filter === 'pinned' && !s.pinned) return false;
        if (filter === 'book') {
          if (!s.bookKey) return false;
          if (filterBookKey && s.bookKey !== filterBookKey) return false;
        }
      }
      if (!q) return true;
      const title = (s.customTitle || s.title || '').toLowerCase();
      if (
        title.includes(q) ||
        (s.bookKey && bookMap.get(s.bookKey)?.title.toLowerCase().includes(q)) ||
        chatTags(s).some((tag) => tag.toLowerCase().includes(q))
      )
        return true;
      return (s.messages ?? []).some((m) => !m.internal && m.role !== 'system' &&
        ((m.content ?? '').toLowerCase().includes(q) || m.citations?.some(c => c.chapter?.toLowerCase().includes(q))));
    });
  }, [sessions, filter, filterBookKey, searchText, bookMap]);
  const filteredSessions = taggedChats(matchingSessions, tagFilter);

  const activeSession = useMemo(
    () => sessions.find((s) => s.id === activeSessionId) ?? null,
    [sessions, activeSessionId],
  );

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
      setSearchParams({session: activeSession.id}, {replace: true});
    } else {
      rememberAiTab('', initialChoice.bookKey);
      setRestoring(false);
    }
  }, [restoring, searchParams, activeSession, sessionsQuery.data, sessionsQuery.isFetching, sessionsQuery.isError]);
  useEffect(() => {
    if (!activeSessionId && selectedBookKey && !streaming && booksQuery.data && !booksQuery.isFetching && !booksQuery.isError && !bookMap.has(selectedBookKey)) {
      setSelectedBookKey('');
      setScope('general');
      rememberAiTab('', '');
    }
  }, [activeSessionId, selectedBookKey, streaming, booksQuery.data, booksQuery.isFetching, booksQuery.isError]);
  const unavailable = restoring || (!!activeSessionId && (!activeSession || (activeSession.bookKey ?? '') !== selectedBookKey));
  const selected = chosen?.sessionId === activeSessionId ? chosen : undefined;
  const staleBranch = !!selected && selected.revision !== activeSession?.revision;
  const tip = staleBranch ? undefined : selected?.tip;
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
    compression.current++;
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
    setRoleId('');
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
      setRoleId(activeSession.roleId ?? '');
    }
  }, [activeSession?.id, activeSession?.bookKey, restoring]);

  const scroll = useChatScroll(activeSession?.id ?? '', tip, streaming);

  const checkChatLibrary = () => {
    if (chatLibrary !== libraryStorageKey('chat-maintenance')) throw new Error('书库已切换，请刷新。');
  };
  const removedSessions = (ids: string[]) => {
    if (chatLibrary !== libraryStorageKey('chat-maintenance') || !ids.includes(lastSessionId.current)) return;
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

  const deleteSessionMut = useMutation({
    networkMode: 'always',
    mutationFn: (s: AiSession) => {
      checkChatLibrary();
      return api.deleteAiSession(s.id, s.revision ?? 0);
    },
    onSuccess: (_, s) => removedSessions([s.id]),
    onSettled: () => void queryClient.invalidateQueries({ queryKey: ['aiSessions'] }),
  });

  const saveKnowledgeMut = useMutation({
    mutationFn: ({ kind, id, data }: { kind: KnowledgeTab; id: string; data: KnowledgeRecord }) =>
      api.upsertReadingData(kind, id, data, editingItem?.revision),
    onError: (_, vars) => void queryClient.invalidateQueries({ queryKey: ['readingData', vars.kind] }),
    onSuccess: (_, vars) => {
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
      void queryClient.invalidateQueries({ queryKey: ['readingData', vars.kind] });
    },
  });

  const startNewSession = () => {
    setShowSessions(false);
    setOptions({});
    setRoleId('');
    abortRef.current?.abort();
    setStreaming(false);
    setStreamText('');
    setStreamCitations([]);
    setErrorMsg(null);
    setRestoring(false);
    resetPending();
    rememberAiTab('',selectedBookKey);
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

  const displayedMessages = visibleMessages(activeSession?.messages ?? [], tip);
  const refs = useChatReferences(activeSessionId, selectedBookKey, displayedMessages, tip, reset);
  const attachment = useChatImage(refs.scope);
  // A remote regeneration can move the default branch without the reader
  // touching the picker. Require the same review as for an explicit branch.
  const priorPath = useRef<AiSession | null>(null);
  const ownAnswer = useRef<string | undefined>(undefined);
  React.useLayoutEffect(() => {
    const before = priorPath.current;
    priorPath.current = activeSession;
    if (!activeSession || before?.id !== activeSession.id || before.revision === activeSession.revision ||
      streaming || selected || (!draft && !refs.hasItems && !attachment.image && !attachment.reading)) return;
    const previous = before.messages.at(-1)?.id;
    if (!previous || displayedMessages.at(-1)?.id === ownAnswer.current ||
      displayedMessages.some((message) => message.id === previous)) return;
    resetPending();
    setOptions({});
    setChosen({sessionId: before.id, tip: before.messages.length - 1, revision: before.revision});
  }, [activeSession]);
  const handleSend = async (resend?: Resend) => {
    const retry = resend?.retryMessageId;
    const content = resend?.content ?? refs.question(draft);
    if (unavailable || (!resend && composer.stale) || !content.trim() || staleBranch || streaming || compressing || activeSession?.readOnly) return;
    const tools = conversationTools(options, queryClient.getQueryData(['servicesConfig']));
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
      content: resend ? content : refs.attach(content),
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
    setStreaming(true);
    setStreamSteps(undefined);
    const library = libraryStorageKey('chat');
    const ac = new AbortController();
    abortRef.current = ac;
    try {
      const checkpoint = retry ? undefined : preparedSummary(activeSession, tip);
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
                continueFrom: tip ?? (activeSession?.messages ?? []).length - 1,
              },
            });
      if (!resend) {
        refs.committed(sid);
        clearSubmitted(sid, !ac.signal.aborted);
      }
      resend?.onSaved?.();
      if (ac.signal.aborted || library !== libraryStorageKey('chat')) return;
      if (!retry) setChosen(undefined);
      if (!resend) attachment.remove();
      if (checkpoint) setNotice('已使用此分支的后台摘要，历史原文已保留。');
      setOptions((prev) => ({ ...prev, memory: undefined, additionalMemories: undefined, discussionGrant: undefined, replyGrant: undefined }));
      rememberAiTab(sid,selectedBookKey);
      rememberChat(selectedBookKey, sid);
      if (activeSessionId !== sid) {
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
          discussionGrant: (scope === 'notes' || options.searchNotes) && options.discussionGrant === selectedBookKey
              ? selectedBookKey : undefined,
          replyGrant: (scope === 'notes' || options.searchNotes) && options.discussionGrant === selectedBookKey && options.replyGrant === selectedBookKey
              ? selectedBookKey : undefined,
          utcOffsetMinutes: -new Date().getTimezoneOffset(),
          fileSha256: bookMap.get(selectedBookKey)?.fileSha256,
          searchBook: !!selectedBookKey && options.searchBook,
          bookAgent: selectedBookKey ? options.bookAgent : undefined,
          semanticModel: selectedBookKey ? options.semanticModel : undefined,
          searchNotes: !!selectedBookKey && options.searchNotes,
          revision: turn.seq,
          messages: modelContext(
            [...displayedMessages, userMsg],
            checkpoint ?? activeSession?.contextSummary,
          ),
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
            !ac.signal.aborted && setNotice('本次超出上下文上限，略去较早的 ' + removed + ' 条消息，历史原文已保留。'),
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
            if (!ac.signal.aborted) setStreamText((prev) => prev + chunk);
          },
          onError: (msg) => {
            if (!ac.signal.aborted) setErrorMsg(msg);
          },
          onDone: (answer) => {
            if (!ac.signal.aborted) {
              setStreamSteps(undefined);
              ownAnswer.current = answer.messageId;
              setChosen(undefined);
              void assistance.run(sid, answer, priorMessages.length === 0);
            }
            void queryClient.invalidateQueries({ queryKey: ['aiSessions'] });
          },
        },
        ac.signal,
      );
    } catch (err) {
      if ((err as Error).name !== 'AbortError' && !ac.signal.aborted) {
        if (err instanceof ApiError && ['search_changed', 'web_agent_changed', 'bad_agent'].includes(err.code))
          void queryClient.invalidateQueries({ queryKey: ['servicesConfig'] });
        setErrorMsg(String((err as Error).message || err));
      }
    } finally {
      if (abortRef.current !== ac) return;
      setStreaming(false);
      setStreamText('');
      setStreamCitations([]);
      abortRef.current = null;
      void queryClient.invalidateQueries({ queryKey: ['aiSessions'] });
    }
  };

  const handleCompressContext = async () => {
    if (
      !activeSession ||
      displayedMessages.length < 3 ||
      staleBranch ||
      activeSession.readOnly ||
      compressing ||
      streaming
    )
      return;
    const attempt = ++compression.current;
    setCompressing(true);
    setErrorMsg(null);
    try {
      const saved = await compressBranch(activeSession, tip, options);
      void queryClient.invalidateQueries({ queryKey: ['aiSessions'] });
      if (attempt !== compression.current) return;
      if (tip !== undefined) setChosen({ sessionId: activeSession.id, tip, revision: saved.seq });
      setNotice('已压缩当前分支的早期对话，历史原文已保留。');
    } catch (err) {
      if (attempt === compression.current) setErrorMsg(String((err as Error).message || err));
    } finally {
      if (attempt === compression.current) setCompressing(false);
    }
  };

  const handleExportSession = (s: AiSession) => {
    const title = s.customTitle || s.title || 'AI伴读对话';
    const book = s.bookKey ? bookMap.get(s.bookKey) : undefined;
    triggerDownload(
      `${title.replace(/[^\w\u4e00-\u9fa5-]+/g, '_')}.md`,
      chatMarkdown(s, displayedMessages, book),
      'text/markdown;charset=utf-8',
    );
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
        className={(showSessions ? 'flex w-full' : 'hidden') + ' shrink-0 flex-col border-r ' + split.sidebar}
        style={{
          backgroundColor: 'var(--anx-surface-container)',
          borderColor: 'var(--anx-outline-variant)',
        }}
      >
        <div className="flex items-center justify-between px-4 pb-2 pt-4">
          <div className="flex items-center gap-2 font-semibold text-[18px]">
            <button type="button" className={split.toggle} aria-label="关闭会话列表" onClick={() => setShowSessions(false)}><X size={18} /></button>
            <Sparkles size={19} style={{ color: 'var(--anx-primary)' }} />
            AI 伴读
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

        {/* Search & Filter Tabs */}
        <div className="space-y-2 px-3 pb-3">
          <div
            className="flex items-center gap-2 rounded-full border px-3 py-1.5"
            style={{
              backgroundColor: 'var(--anx-surface)',
              borderColor: 'var(--anx-outline-variant)',
            }}
          >
            <Search size={14} className="opacity-55" />
            <input
              value={searchText}
              onChange={(e) => setSearchText(e.target.value)}
              placeholder="搜索对话记录…"
              className="w-full bg-transparent text-[12.5px] outline-none"
            />
          </div>

          <div
            className="grid grid-cols-4 gap-1 rounded-xl p-0.5 text-[11.5px]"
            style={{ backgroundColor: 'var(--anx-surface)' }}
          >
            {(
              [
                ['all', '最近'],
                ['pinned', '置顶'],
                ['book', '按书'],
                ['archived', '归档'],
              ] as Array<[SessionFilter, string]>
            ).map(([val, label]) => (
              <button
                key={val}
                type="button"
                onClick={() => { setFilter(val); setTagFilter(''); }}
                className="rounded-lg py-1 font-medium"
                style={{
                  backgroundColor: filter === val ? 'var(--anx-primary-container)' : 'transparent',
                  color: filter === val ? 'var(--anx-on-primary-container)' : 'var(--anx-on-surface-variant)',
                }}
              >
                {label}
              </button>
            ))}
          </div>

          {filter === 'book' && (
            <select
              aria-label="按对话关联书籍筛选"
              value={filterBookKey}
              onChange={(e) => setFilterBookKey(e.target.value)}
              className="w-full rounded-xl border px-2.5 py-1.5 text-[12px] outline-none"
              style={{
                backgroundColor: 'var(--anx-surface)',
                borderColor: 'var(--anx-outline-variant)',
              }}
            >
              <option value="">全部关联书籍</option>
              {books.map((b) => (
                <option key={b.bookKey} value={b.bookKey}>
                  {b.title}
                </option>
              ))}
            </select>
          )}
          <SessionManagement
            sessions={matchingSessions}
            filter={tagFilter}
            onFilter={setTagFilter}
            allowClear={filter === 'all' && !tagFilter && !searchText.trim()}
            busy={streaming || compressing || sessionsQuery.isFetching || sessionsQuery.isError ||
              upsertSessionMut.isPending || deleteSessionMut.isPending}
            onRemoved={removedSessions}
          />
          {(upsertSessionMut.isError || deleteSessionMut.isError) && (
            <p role="alert" className="text-xs">未确认修改，请刷新列表后核对。</p>
          )}
        </div>

        {/* Sessions List */}
        <div className="flex-1 space-y-1.5 overflow-y-auto px-3 pb-4">
          {sessionsQuery.isError ? (
            <button type="button" onClick={() => void sessionsQuery.refetch()}>对话加载失败，点击重试</button>
          ) : sessionsQuery.isPending ? '正在读取对话…' : filteredSessions.length === 0 ? (
            <div className="px-2 py-8 text-center text-[12.5px] opacity-60">
              暂无匹配对话，点击「新对话」开启伴读
            </div>
          ) : (
            filteredSessions.map((s) => {
              const active = s.id === activeSessionId;
              const book = s.bookKey ? bookMap.get(s.bookKey) : undefined;
              return (
                <div
                  key={s.id}
                  data-chat-session={s.id}
                  onClick={() => selectSession(s)}
                  className="group cursor-pointer rounded-xl border px-3 py-2.5 transition-colors"
                  style={{
                    backgroundColor: active ? 'var(--anx-primary-container)' : 'var(--anx-surface)',
                    borderColor: active ? 'var(--anx-primary)' : 'var(--anx-outline-variant)',
                  }}
                >
                  <div className="flex items-start justify-between gap-1.5">
                    <button type="button" className="line-clamp-1 text-left font-medium text-[13px]">
                      {s.pinned && <Pin size={11} className="mr-1 inline" />}
                      {s.customTitle || s.title || '新对话'}
                    </button>
                    <div className="flex shrink-0 items-center gap-0.5 md:opacity-0 transition-opacity group-hover:opacity-100 focus-within:opacity-100">
                      <button
                        type="button"
                        disabled={s.readOnly || (s.id === activeSessionId && streaming) || deleteSessionMut.isPending || upsertSessionMut.isPending}
                        title={s.pinned ? '取消置顶' : '置顶'}
                        onClick={(e) => {
                          e.stopPropagation();
                          upsertSessionMut.mutate({ id: s.id, data: { ...s, pinned: !s.pinned } });
                        }}
                        className="rounded p-1 hover:bg-black/10"
                      >
                        <Pin size={12} />
                      </button>
                      <button
                        type="button"
                        disabled={s.readOnly || (s.id === activeSessionId && streaming) || deleteSessionMut.isPending || upsertSessionMut.isPending}
                        title={s.archived ? '取消归档' : '归档'}
                        onClick={(e) => {
                          e.stopPropagation();
                          upsertSessionMut.mutate({
                            id: s.id,
                            data: { ...s, archived: !s.archived },
                          });
                        }}
                        className="rounded p-1 hover:bg-black/10"
                      >
                        <Archive size={12} />
                      </button>
                      <button
                        type="button"
                        disabled={s.readOnly || (s.id === activeSessionId && streaming) || deleteSessionMut.isPending || upsertSessionMut.isPending}
                        title="删除"
                        onClick={(e) => {
                          e.stopPropagation();
                          if (window.confirm('删除这条对话及其所有分支？其他已连接的设备也会移除它。'))
                            deleteSessionMut.mutate(s);
                        }}
                        className="rounded p-1 text-red-500 hover:bg-red-500/10"
                      >
                        <Trash2 size={12} />
                      </button>
                    </div>
                  </div>
                  <div className="mt-1 flex items-center justify-between text-[11px] opacity-70">
                    <span className="truncate">{book ? `《${book.title}》` : '自由伴读'}</span>
                    <span className="truncate">
                      {chatTags(s).join(' · ') ||
                        (s.messages ?? []).filter((m) => !m.internal).length + ' 条'}
                    </span>
                  </div>
                </div>
              );
            })
          )}
        </div>
      </aside>

      {/* Main Streaming Chat Area */}
      <main
        className={(showSessions ? 'hidden' : 'flex') + ' min-w-0 flex-1 flex-col overflow-hidden ' + split.chat}
      >
        {/* Top Context & Controls Bar */}
        <header
          className="flex max-h-[45dvh] flex-wrap items-center justify-between gap-2 overflow-auto border-b px-4 py-2.5"
          style={{
            backgroundColor: 'var(--anx-surface-container)',
            borderColor: 'var(--anx-outline-variant)',
          }}
        >
          <div className="flex min-w-0 max-w-full flex-wrap items-center gap-2">
            <button
              className={'rounded-lg border px-2 py-1 text-sm ' + split.toggle}
              onClick={() => setShowSessions(true)}
            >
              会话列表
            </button>
            <ChatDisplay display={display} latest={scroll.latest} />
            <select
              aria-label="关联书籍"
              data-testid="ai-book-select"
              disabled={!!activeSessionId || streaming}
              title={activeSession ? '如需换书，请新开对话。' : undefined}
              value={selectedBookKey}
              onChange={(e) => {
                const nextKey = e.target.value;
                rememberChat(nextKey, '');
                rememberAiTab('', nextKey);
                setSelectedBookKey(nextKey);
                setOptions({});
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

            <select
              aria-label="检索范围"
              data-testid="ai-scope-select"
              value={scope}
              onChange={(e) => {
                setScope(e.target.value);
                setOptions((prev) => ({...prev, discussionGrant: undefined, replyGrant: undefined}));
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

            <select
              aria-label="伴读角色"
              value={roleId}
              onChange={(e) => setRoleId(e.target.value)}
              className="h-8 max-w-[140px] rounded-xl border px-2 text-[12px] outline-none"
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
              {roles.map((r) => (
                <option key={r.id} disabled={r.hasConflict} value={r.id}>
                  角色：{r.data.name || r.id}
                </option>
              ))}
            </select>
            {activeSession && (
              <SessionDetails
                key={activeSession.id}
                session={activeSession}
                config={configQuery.data}
                pinnedLabels={refs.saved.map(r => r.label)}
                tip={tip}
                disabled={streaming || compressing || staleBranch || upsertSessionMut.isPending}
                onSave={(s) => upsertSessionMut.mutateAsync({ id: s.id, data: s })}
                onRevision={(seq) => {
                  if (tip !== undefined && lastSessionId.current === activeSession.id)
                    setChosen({ sessionId: activeSession.id, tip, revision: seq });
                }}
              />
            )}
            <BranchPicker
              session={activeSession}
              tip={tip}
              disabled={streaming || compressing}
              onSelect={(i) => {
                setChosen({ sessionId: activeSessionId, revision: activeSession?.revision, tip: i });
                setOptions({});
                setNotice('');
              }}
            />
            {staleBranch && (
              <div role="alert" className="text-sm">
                其他设备更新了会话，请重新选分支，或
                <button
                  type="button"
                  className="underline"
                  onClick={() => {
                    setChosen(undefined);
                    setOptions({});
                  }}
                >
                  沿当前显示的分支继续
                </button>
              </div>
            )}
            <ReadingTools
            bookKey={selectedBookKey}
            notesScope={scope === 'notes'}
              conversation
              options={options}
              change={(next) => {
                if (next.webSearch !== options.webSearch || next.webAgent !== options.webAgent) setErrorMsg(null);
                setOptions(next);
              }}
              hasBook={!!selectedBookKey}
              format={bookMap.get(selectedBookKey)?.format}
              disabled={streaming || staleBranch || !!activeSession?.readOnly}
            />
          </div>

          <div className="flex min-w-0 max-w-full flex-wrap items-center gap-1.5 [&>button]:whitespace-nowrap">
            {activeSession && displayedMessages.length >= 3 && (
              <button
                type="button"
                disabled={staleBranch || compressing || streaming || activeSession.readOnly}
                onClick={() => void handleCompressContext()}
                className="flex h-8 items-center gap-1 rounded-xl border px-2.5 text-[12px]"
                style={{ borderColor: 'var(--anx-outline-variant)' }}
                title="将较早对话轮次压缩为摘要，节省上下文窗口"
              >
                <Minimize2 size={13} />
                {compressing ? '压缩中…' : '压缩上下文'}
              </button>
            )}
            {activeSession && (
              <button
                type="button"
                onClick={() => handleExportSession(activeSession)}
                className="flex h-8 items-center gap-1 rounded-xl border px-2.5 text-[12px]"
                style={{ borderColor: 'var(--anx-outline-variant)' }}
                title="导出 Markdown"
                disabled={staleBranch || unavailable || streaming}
              >
                <Download size={13} />
                导出当前分支
              </button>
            )}
            {activeSession && (
              <button type="button" className="flex h-8 items-center gap-1 rounded-xl border px-2.5 text-xs"
                disabled={staleBranch || unavailable || streaming}
                onClick={async () => {
                  try {
                    const book = activeSession.bookKey ? bookMap.get(activeSession.bookKey) : undefined;
                    await navigator.clipboard.writeText(chatMarkdown(activeSession, displayedMessages, book));
                    setNotice('已复制当前分支的 Markdown。');
                  } catch {
                    setNotice('无法写入剪贴板，请用“导出当前分支”保存。');
                  }
                }}>
                <Copy size={13} />复制当前分支
              </button>
            )}
            <button
              type="button"
              data-testid="ai-knowledge-btn"
              onClick={() => setShowKnowledge((v) => !v)}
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
              onClick={() => navigate('/settings')}
              className="flex h-8 items-center gap-1 rounded-xl border px-2.5 text-[12px]"
              style={{ borderColor: 'var(--anx-outline-variant)' }}
              title="配置 AI 供应商与密钥（仅存于服务端）"
            >
              <Settings size={13} />
              <span className="max-w-[min(60vw,16rem)] truncate">{activeProvider?.model || '配置模型'}</span>
            </button>
          </div>
        </header>

        {unavailable && !streaming && (
          <small role="status" className="block px-4 py-1">
            {sessionsQuery.isError ? <button type="button" onClick={() => void sessionsQuery.refetch()}>对话加载失败，点击重试</button>
              : sessionsQuery.isFetching || activeSession ? '正在读取对话…' : '此会话暂时不可用，可从会话列表新开对话。'}
          </small>
        )}
        <RecalledTurns sessionId={activeSessionId} messages={displayedMessages} />
        {notice && (
          <small className="block px-4 py-1" role="status">
            {notice}
          </small>
        )}
        <div ref={scroll.viewport} data-chat-scroll="global" className="min-h-0 flex-1 overflow-y-auto px-5 py-5 [overflow-anchor:none]">
          <div ref={scroll.content} style={{fontSize: display.values.font}}>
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
              {displayedMessages.map((m) => (
                <ChatBubble
                  key={JSON.stringify([activeSessionId, m.id])}
                  message={m}
                  actions={
                    <TurnActions
                      message={m}
                      sessionId={activeSessionId}
                      path={displayedMessages}
                      disabled={
                        streaming ||
                        compressing ||
                        staleBranch ||
                        !activeSession?.revision ||
                        !!activeSession.readOnly
                      }
                      submit={handleSend}
                    />
                  }
                  extra={<>
                    <SaveReplyNote message={m}
                      book={activeSession?.bookKey ? bookMap.get(activeSession.bookKey) : undefined}
                      disabled={streaming || compressing || staleBranch || unavailable || !!activeSession?.readOnly} />
                    <TurnResults
                      session={activeSession}
                      message={m}
                      grants={options.grants}
                      disabled={streaming || compressing || !!activeSession?.readOnly}
                      onDraft={(text) => setDraft([draft, text].filter(Boolean).join('\n'))}
                      onApplied={() => void sessionsQuery.refetch()}
                    />
                  </>}
                  onPick={streaming || compressing || staleBranch || unavailable || composer.stale ||
                    activeSession?.readOnly ? undefined : (text) => setDraft([draft, text].filter(Boolean).join('\n'))}
                  copied={copiedId === m.id}
                  onCopy={() => {
                    void navigator.clipboard?.writeText(m.content);
                    setCopiedId(m.id);
                    setTimeout(() => setCopiedId(null), 1500);
                  }}
                  onJumpCitation={setPreview}
                />
              ))}

              {streaming && (
                <ChatBubble
                  message={{
                    id: 'streaming',
                    toolSteps: streamSteps,
                    role: 'assistant',
                    content: streamText || '正在检索书库并思考…',
                    citations: streamCitations,
                    model: activeProvider?.model,
                  }}
                  streaming
                  copied={false}
                  onCopy={() => undefined}
                  onJumpCitation={setPreview}
                />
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
          {composer.alternatives(streaming, resetPending)}
          <ChatReferences
            key={refs.scope}
            refs={refs}
            disabled={unavailable || streaming || compressing || staleBranch || !!activeSession?.readOnly}
          />
          {attachment.warning && (
            <div role="alert" className="mx-3 my-1 text-sm">
              {attachment.warning}
            </div>
          )}
          <form
            onSubmit={(e) => {
              e.preventDefault();
              void handleSend();
            }}
            className="mx-auto flex max-w-3xl items-end gap-2"
          >
            <ChatImage key={refs.scope} draft={attachment} disabled={unavailable || streaming || compressing || !!activeSession?.readOnly} />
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
                  unavailable || composer.stale || (!draft.trim() && !refs.hasItems) || staleBranch || compressing || activeSession?.readOnly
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
            <button type="button" aria-label="关闭伴读设置" onClick={() => setShowKnowledge(false)}>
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
            {isMemory ? <PersonalMemory key={activeSessionId} sessionId={activeSessionId} /> : <>
            <form
              onSubmit={(e) => {
                e.preventDefault();
                if (!kName.trim() || !kBody.trim() || saveKnowledgeMut.isPending) return;
                const id = editingItem?.id ??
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
              {deleteKnowledgeMut.isError && <p role="alert">未删除。{deleteKnowledgeMut.error.message}</p>}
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
                    <span className="font-semibold break-all">
                      {item.data.name || item.id}
                    </span>
                    {knowledgeTab==='skills' && item.revision && !item.hasConflict &&
                      <EnableSkill id={item.id} name={item.data.name ?? item.id} revision={item.revision}/>}
                    {item.hasConflict ? (
                      <span>请在客户端核对冲突</span>
                    ) : (
                      <button
                        type="button"
                        className="ml-auto mr-3"
                        disabled={!item.revision || saveKnowledgeMut.isPending}
                        onClick={(e) => {
                          if (!item.revision) return;
                          setEditingItem({ id: item.id, revision: item.revision });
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
                    <button
                      type="button"
                      disabled={item.hasConflict || editingItem?.id === item.id || !item.revision}
                      title={item.hasConflict ? '请先在原生端核对冲突' : '删除'}
                      onClick={() =>
                        deleteKnowledgeMut.mutate({
                          kind: knowledgeTab,
                          id: item.id,
                          revision: item.revision,
                        })
                      }
                      className="text-red-500 opacity-70 hover:opacity-100"
                    >
                      <Trash2 size={13} />
                    </button>
                  </div>
                  <div className="mt-1 whitespace-pre-wrap opacity-80">
                    {item.data.text ?? item.data.body}
                  </div>
                </div>
              ))}
            </div>
            </>}
          </div>
        </aside>
      )}
    </div>
  );
}

function ChatBubble({
  message,
  extra,
  actions,
  streaming,
  copied,
  onCopy,
  onJumpCitation,
  onPick,
}: {
  onPick?: (text: string) => void;
  message: AiChatMessage;
  extra?: React.ReactNode;
  actions?: React.ReactNode;
  streaming?: boolean;
  copied: boolean;
  onCopy: () => void;
  onJumpCitation: (c: AiCitation) => void;
}) {
  const isUser = message.role === 'user';
  return (
    <div data-chat-row={message.id} className={`flex ${isUser ? 'justify-end' : 'justify-start'}`}>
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
            {streaming ? <ReadingMarkdown text={message.content} /> :
              <InteractiveReply message={message} onPick={onPick} onCite={onJumpCitation} />}
          </div>
          <MessageExtras message={message} live={streaming} />
          {extra}
          {message.interruption && (
            <small className="block">
              {message.interruption === 'stopped' ? '已停止' : '生成中断'}{message.content.trim() && ' · 已保留部分回复'}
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

        {isUser && actions}
        {!isUser && !streaming && (
          <div className="mt-2 flex items-center justify-between gap-2 text-[11px] opacity-60">
            <span>{message.model ? `模型：${message.model}` : ''}</span>
            {actions}
            <button type="button" onClick={onCopy} className="flex items-center gap-1 hover:opacity-100">
              {copied ? <Check size={12} /> : <Copy size={12} />}
              {copied ? '已复制' : '复制'}
            </button>
          </div>
        )}
      </div>
    </div>
  );
}
