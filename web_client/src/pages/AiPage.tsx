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
import { api } from '../api/client';
import type { AiChatMessage, AiCitation, AiSession, CloudBook } from '../api/types';
import { triggerDownload } from '../reader/locators';

type SessionFilter = 'all' | 'pinned' | 'book' | 'archived';
type KnowledgeTab =
  | 'roles'
  | 'skills'
  | 'book_memories'
  | 'book_methods'
  | 'memories'
  | 'topics';

interface KnowledgeRecord {
  name?: string;
  body?: string;
  bookKey?: string;
}

const SCOPE_OPTIONS = [
  { id: 'general', label: '自由对话' },
  { id: 'read_so_far', label: '已读防剧透' },
  { id: 'whole_book', label: '全书检索' },
  { id: 'notes', label: '本书笔记' },
  { id: 'library', label: '全库主题阅读' },
] as const;

const KNOWLEDGE_TABS: Array<{ id: KnowledgeTab; label: string; hint: string }> = [
  { id: 'roles', label: '伴读角色', hint: '定制 AI 伴读的身份视角（如文学评论家、苏格拉底导师）' },
  { id: 'skills', label: '阅读技能', hint: '可复用的分析指令模板（如拆解论证结构、人物关系图谱）' },
  { id: 'book_memories', label: '本书记忆', hint: '记录单本书的章节摘要与核心设定，供后续对话自动引用' },
  { id: 'book_methods', label: '本书读法', hint: '指定某本书专属的阅读框架与提问偏好' },
  { id: 'memories', label: '个人记忆', hint: '跨书生效的个人知识背景与阅读偏好' },
  { id: 'topics', label: '主题阅读', hint: '跨书专题研究笔记与关联主题清单' },
];

export function AiPage() {
  const navigate = useNavigate();
  const [searchParams, setSearchParams] = useSearchParams();
  const queryClient = useQueryClient();

  const [filter, setFilter] = useState<SessionFilter>('all');
  const [searchText, setSearchText] = useState('');
  const [filterBookKey, setFilterBookKey] = useState('');
  const [activeSessionId, setActiveSessionId] = useState<string>(
    () => searchParams.get('session') ?? '',
  );
  const [showKnowledge, setShowKnowledge] = useState(false);
  const [knowledgeTab, setKnowledgeTab] = useState<KnowledgeTab>('roles');

  // Composer & active draft state
  const [draft, setDraft] = useState('');
  const [selectedBookKey, setSelectedBookKey] = useState('');
  const [scope, setScope] = useState<string>('general');
  const [roleId, setRoleId] = useState('');
  const [skillId, setSkillId] = useState('');
  const [streaming, setStreaming] = useState(false);
  const [streamText, setStreamText] = useState('');
  const [streamCitations, setStreamCitations] = useState<AiCitation[]>([]);
  const [errorMsg, setErrorMsg] = useState<string | null>(null);
  const [copiedId, setCopiedId] = useState<string | null>(null);
  const [compressing, setCompressing] = useState(false);

  // Knowledge drawer add form
  const [kName, setKName] = useState('');
  const [kBody, setKBody] = useState('');

  const abortRef = useRef<AbortController | null>(null);
  const scrollEndRef = useRef<HTMLDivElement>(null);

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
  const skillsQuery = useQuery({
    queryKey: ['readingData', 'skills'],
    queryFn: () => api.listReadingData<KnowledgeRecord>('skills'),
  });
  const activeKnowledgeQuery = useQuery({
    queryKey: ['readingData', knowledgeTab],
    queryFn: () => api.listReadingData<KnowledgeRecord>(knowledgeTab),
    enabled: showKnowledge,
  });

  const books = booksQuery.data?.books ?? [];
  const bookMap = useMemo(() => new Map<string, CloudBook>(books.map((b) => [b.bookKey, b])), [books]);
  const sessions = sessionsQuery.data?.sessions ?? [];
  const roles = rolesQuery.data?.items ?? [];
  const skills = skillsQuery.data?.items ?? [];

  const activeProvider = useMemo(() => {
    const ai = configQuery.data?.ai;
    if (!ai) return null;
    return ai.providers.find((p) => p.id === ai.activeProviderId) ?? ai.providers[0] ?? null;
  }, [configQuery.data]);

  const filteredSessions = useMemo(() => {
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
      if (title.includes(q)) return true;
      return (s.messages ?? []).some((m) => (m.content ?? '').toLowerCase().includes(q));
    });
  }, [sessions, filter, filterBookKey, searchText]);

  const activeSession = useMemo(
    () => sessions.find((s) => s.id === activeSessionId) ?? null,
    [sessions, activeSessionId],
  );

  // Sync URL ?session= param into active session
  useEffect(() => {
    const paramId = searchParams.get('session');
    if (paramId && paramId !== activeSessionId) {
      setActiveSessionId(paramId);
    }
  }, [searchParams, activeSessionId]);

  useEffect(() => {
    if (activeSession) {
      setSelectedBookKey(activeSession.bookKey ?? '');
      if (activeSession.scope) setScope(activeSession.scope);
      else setScope(activeSession.bookKey ? 'whole_book' : 'general');
      if (activeSession.roleId !== undefined) setRoleId(activeSession.roleId ?? '');
      if (activeSession.skillId !== undefined) setSkillId(activeSession.skillId ?? '');
    }
  }, [activeSession?.id]);

  useEffect(() => {
    scrollEndRef.current?.scrollIntoView({ behavior: 'smooth' });
  }, [activeSession?.messages?.length, streamText]);

  const upsertSessionMut = useMutation({
    mutationFn: ({ id, data }: { id: string; data: Partial<AiSession> }) =>
      api.upsertAiSession(id, data),
    onSuccess: () => void queryClient.invalidateQueries({ queryKey: ['aiSessions'] }),
  });

  const deleteSessionMut = useMutation({
    mutationFn: (id: string) => api.deleteAiSession(id),
    onSuccess: (_, id) => {
      if (activeSessionId === id) {
        setActiveSessionId('');
        setSearchParams({});
      }
      void queryClient.invalidateQueries({ queryKey: ['aiSessions'] });
    },
  });

  const saveKnowledgeMut = useMutation({
    mutationFn: ({ kind, id, data }: { kind: KnowledgeTab; id: string; data: KnowledgeRecord }) =>
      api.upsertReadingData(kind, id, data),
    onSuccess: (_, vars) => {
      setKName('');
      setKBody('');
      void queryClient.invalidateQueries({ queryKey: ['readingData', vars.kind] });
    },
  });

  const deleteKnowledgeMut = useMutation({
    mutationFn: ({ kind, id }: { kind: KnowledgeTab; id: string }) =>
      api.deleteReadingData(kind, id),
    onSuccess: (_, vars) => {
      void queryClient.invalidateQueries({ queryKey: ['readingData', vars.kind] });
    },
  });

  const startNewSession = () => {
    abortRef.current?.abort();
    setStreaming(false);
    setStreamText('');
    setStreamCitations([]);
    setErrorMsg(null);
    setActiveSessionId('');
    setSearchParams({});
  };

  const selectSession = (s: AiSession) => {
    abortRef.current?.abort();
    setStreaming(false);
    setStreamText('');
    setStreamCitations([]);
    setErrorMsg(null);
    setActiveSessionId(s.id);
    setSearchParams({ session: s.id });
  };

  const handleSend = async (overrideText?: string) => {
    const content = (overrideText ?? draft).trim();
    if (!content || streaming) return;
    setErrorMsg(null);
    setDraft('');

    const sid = activeSession?.id || `ai_${Date.now()}_${Math.random().toString(36).slice(2, 7)}`;
    const nowMs = Date.now();
    const userMsg: AiChatMessage = {
      id: `m_${nowMs}_u`,
      role: 'user',
      content,
      timestampMs: nowMs,
    };
    const priorMessages = activeSession?.messages ?? [];
    const nextMessages = [...priorMessages, userMsg];

    const sessionTitle =
      activeSession?.customTitle ||
      activeSession?.title ||
      (content.length > 26 ? `${content.slice(0, 26)}…` : content);

    // Optimistically save user turn so the session immediately appears in the sidebar
    await upsertSessionMut.mutateAsync({
      id: sid,
      data: {
        ...(activeSession ?? {}),
        id: sid,
        title: sessionTitle,
        bookKey: selectedBookKey || null,
        scope,
        roleId,
        skillId,
        messages: nextMessages,
      },
    });
    if (activeSessionId !== sid) {
      setActiveSessionId(sid);
      setSearchParams({ session: sid });
    }

    const roleItem = roles.find((r) => r.id === roleId);
    const skillItem = skills.find((s) => s.id === skillId);

    setStreaming(true);
    setStreamText('');
    setStreamCitations([]);
    const ac = new AbortController();
    abortRef.current = ac;

    try {
      await api.streamAiChat(
        {
          sessionId: sid,
          sessionTitle,
          bookKey: selectedBookKey || undefined,
          scope,
          rolePrompt: roleItem?.data?.body || undefined,
          skillPrompt: skillItem?.data?.body || undefined,
          messages: nextMessages.map((m) => ({ role: m.role, content: m.content })),
          persistMessages: nextMessages,
        },
        {
          onCitations: (cits) => setStreamCitations(cits),
          onDelta: (chunk) => setStreamText((prev) => prev + chunk),
          onError: (msg) => setErrorMsg(msg),
          onDone: () => {
            void queryClient.invalidateQueries({ queryKey: ['aiSessions'] });
          },
        },
        ac.signal,
      );
    } catch (err) {
      if ((err as Error).name !== 'AbortError') {
        setErrorMsg(String((err as Error).message || err));
      }
    } finally {
      setStreaming(false);
      setStreamText('');
      setStreamCitations([]);
      abortRef.current = null;
      void queryClient.invalidateQueries({ queryKey: ['aiSessions'] });
    }
  };

  const handleCompressContext = async () => {
    if (!activeSession || (activeSession.messages?.length ?? 0) < 3 || compressing) return;
    setCompressing(true);
    setErrorMsg(null);
    try {
      const msgs = activeSession.messages;
      const older = msgs.slice(0, -2);
      const recent = msgs.slice(-2);
      const res = await api.compressAiContext(
        older.map((m) => ({ role: m.role, content: m.content })),
      );
      const compressedMsg: AiChatMessage = {
        id: `m_${Date.now()}_summary`,
        role: 'assistant',
        content: `【已压缩上文摘要】\n${res.summary}`,
        timestampMs: Date.now(),
      };
      await upsertSessionMut.mutateAsync({
        id: activeSession.id,
        data: {
          ...activeSession,
          messages: [compressedMsg, ...recent],
        },
      });
    } catch (err) {
      setErrorMsg(String((err as Error).message || err));
    } finally {
      setCompressing(false);
    }
  };

  const handleExportSession = (s: AiSession) => {
    const title = s.customTitle || s.title || 'AI伴读对话';
    const book = s.bookKey ? bookMap.get(s.bookKey) : undefined;
    const lines = [
      `# ${title}`,
      '',
      book ? `> 关联书籍：《${book.title}》${book.author ? ` — ${book.author}` : ''}` : '> 全局 AI 伴读',
      '',
    ];
    for (const m of s.messages ?? []) {
      lines.push(m.role === 'user' ? '## 读者提问' : '## AI 伴读回答', '', m.content, '');
      if (m.citations && m.citations.length > 0) {
        lines.push('**引文来源：**');
        for (const c of m.citations) {
          lines.push(`- [${c.index}] 《${c.bookTitle || c.bookKey}》· ${c.chapter}：${c.excerpt}`);
        }
        lines.push('');
      }
    }
    triggerDownload(
      `${title.replace(/[^\w\u4e00-\u9fa5-]+/g, '_')}.md`,
      lines.join('\n'),
      'text/markdown;charset=utf-8',
    );
  };

  const jumpToCitation = (c: AiCitation) => {
    if (!c.bookKey) return;
    const qs = c.locator ? `?cfi=${encodeURIComponent(c.locator)}` : '';
    navigate(`/read/${encodeURIComponent(c.bookKey)}${qs}`);
  };

  const displayedMessages = activeSession?.messages ?? [];

  return (
    <div className="flex h-full overflow-hidden">
      {/* Left Sessions Sidebar */}
      <aside
        className="flex w-72 shrink-0 flex-col border-r"
        style={{
          backgroundColor: 'var(--anx-surface-container)',
          borderColor: 'var(--anx-outline-variant)',
        }}
      >
        <div className="flex items-center justify-between px-4 pb-2 pt-4">
          <div className="flex items-center gap-2 font-semibold text-[18px]">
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

          <div className="grid grid-cols-4 gap-1 rounded-xl p-0.5 text-[11.5px]" style={{ backgroundColor: 'var(--anx-surface)' }}>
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
                onClick={() => setFilter(val)}
                className="rounded-lg py-1 font-medium"
                style={{
                  backgroundColor:
                    filter === val ? 'var(--anx-primary-container)' : 'transparent',
                  color:
                    filter === val
                      ? 'var(--anx-on-primary-container)'
                      : 'var(--anx-on-surface-variant)',
                }}
              >
                {label}
              </button>
            ))}
          </div>

          {filter === 'book' && (
            <select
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
        </div>

        {/* Sessions List */}
        <div className="flex-1 space-y-1.5 overflow-y-auto px-3 pb-4">
          {filteredSessions.length === 0 ? (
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
                  onClick={() => selectSession(s)}
                  className="group cursor-pointer rounded-xl border px-3 py-2.5 transition-colors"
                  style={{
                    backgroundColor: active
                      ? 'var(--anx-primary-container)'
                      : 'var(--anx-surface)',
                    borderColor: active
                      ? 'var(--anx-primary)'
                      : 'var(--anx-outline-variant)',
                  }}
                >
                  <div className="flex items-start justify-between gap-1.5">
                    <div className="line-clamp-1 font-medium text-[13px]">
                      {s.pinned && <Pin size={11} className="mr-1 inline" />}
                      {s.customTitle || s.title || '新对话'}
                    </div>
                    <div className="flex shrink-0 items-center gap-0.5 opacity-0 transition-opacity group-hover:opacity-100">
                      <button
                        type="button"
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
                        title="删除"
                        onClick={(e) => {
                          e.stopPropagation();
                          deleteSessionMut.mutate(s.id);
                        }}
                        className="rounded p-1 text-red-500 hover:bg-red-500/10"
                      >
                        <Trash2 size={12} />
                      </button>
                    </div>
                  </div>
                  <div className="mt-1 flex items-center justify-between text-[11px] opacity-70">
                    <span className="truncate">{book ? `《${book.title}》` : '自由伴读'}</span>
                    <span>{(s.messages ?? []).length} 条</span>
                  </div>
                </div>
              );
            })
          )}
        </div>
      </aside>

      {/* Main Streaming Chat Area */}
      <main className="flex min-w-0 flex-1 flex-col overflow-hidden">
        {/* Top Context & Controls Bar */}
        <header
          className="flex flex-wrap items-center justify-between gap-2 border-b px-4 py-2.5"
          style={{
            backgroundColor: 'var(--anx-surface-container)',
            borderColor: 'var(--anx-outline-variant)',
          }}
        >
          <div className="flex flex-wrap items-center gap-2">
            <select
              aria-label="关联书籍"
              data-testid="ai-book-select"
              value={selectedBookKey}
              onChange={(e) => {
                const nextKey = e.target.value;
                setSelectedBookKey(nextKey);
                if (nextKey && scope === 'general') setScope('whole_book');
                if (!nextKey && (scope === 'whole_book' || scope === 'read_so_far' || scope === 'notes')) {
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
              onChange={(e) => setScope(e.target.value)}
              className="h-8 rounded-xl border px-2.5 text-[12.5px] outline-none"
              style={{
                backgroundColor: 'var(--anx-surface)',
                borderColor: 'var(--anx-outline-variant)',
              }}
            >
              {SCOPE_OPTIONS.map((opt) => (
                <option key={opt.id} value={opt.id}>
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
              <option value="">默认角色</option>
              {roles.map((r) => (
                <option key={r.id} value={r.id}>
                  角色：{r.data.name || r.id}
                </option>
              ))}
            </select>

            <select
              aria-label="阅读技能"
              value={skillId}
              onChange={(e) => setSkillId(e.target.value)}
              className="h-8 max-w-[140px] rounded-xl border px-2 text-[12px] outline-none"
              style={{
                backgroundColor: 'var(--anx-surface)',
                borderColor: 'var(--anx-outline-variant)',
              }}
            >
              <option value="">不限技能</option>
              {skills.map((sk) => (
                <option key={sk.id} value={sk.id}>
                  技能：{sk.data.name || sk.id}
                </option>
              ))}
            </select>
          </div>

          <div className="flex items-center gap-1.5">
            {activeSession && displayedMessages.length >= 3 && (
              <button
                type="button"
                disabled={compressing}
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
              >
                <Download size={13} />
                导出
              </button>
            )}
            <button
              type="button"
              data-testid="ai-knowledge-btn"
              onClick={() => setShowKnowledge((v) => !v)}
              className="flex h-8 items-center gap-1 rounded-xl border px-2.5 text-[12px] font-medium"
              style={{
                backgroundColor: showKnowledge
                  ? 'var(--anx-primary-container)'
                  : 'transparent',
                color: showKnowledge
                  ? 'var(--anx-on-primary-container)'
                  : 'var(--anx-on-surface)',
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
              {activeProvider?.model || '配置模型'}
            </button>
          </div>
        </header>

        {/* Messages Stream */}
        <div className="flex-1 overflow-y-auto px-5 py-5">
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
              <h2 className="font-semibold text-[19px]">云端 AI 伴读工作台</h2>
              <p className="mt-1.5 text-[13.5px] opacity-70">
                所有模型 API Key 严格托管于服务端 SQLite，支持防剧透已读检索、全库 FTS5 主题阅读与可点击原书引文回跳。
              </p>

              <div className="mt-6 grid w-full grid-cols-1 gap-2.5 sm:grid-cols-2">
                {[
                  {
                    title: '梳理本书核心意象与脉络',
                    prompt: '请结合书内证据，帮我梳理本书目前的核心意象、人物情感与关键转折。',
                  },
                  {
                    title: '已读范围防剧透回顾',
                    prompt: '仅基于我已经读到的范围，总结前文伏笔和目前留下的悬念（不要剧透）。',
                  },
                  {
                    title: '整理我的划线与批注',
                    prompt: '请阅读我在这本书里留下的全部笔记与想法，提炼 3 个值得继续深挖的思考问题。',
                  },
                  {
                    title: '跨书主题阅读对比',
                    prompt: '请在我的整个书库中检索相关段落，做一次跨书主题对照分析。',
                  },
                ].map((card) => (
                  <button
                    key={card.title}
                    type="button"
                    onClick={() => void handleSend(card.prompt)}
                    className="anx-panel p-3.5 text-left transition-transform hover:-translate-y-0.5"
                  >
                    <div className="font-medium text-[13.5px]">{card.title}</div>
                    <div className="mt-1 line-clamp-2 text-[12px] opacity-65">{card.prompt}</div>
                  </button>
                ))}
              </div>
            </div>
          ) : (
            <div className="mx-auto max-w-3xl space-y-4">
              {displayedMessages.map((m) => (
                <ChatBubble
                  key={m.id}
                  message={m}
                  copied={copiedId === m.id}
                  onCopy={() => {
                    void navigator.clipboard?.writeText(m.content);
                    setCopiedId(m.id);
                    setTimeout(() => setCopiedId(null), 1500);
                  }}
                  onJumpCitation={jumpToCitation}
                />
              ))}

              {streaming && (
                <ChatBubble
                  message={{
                    id: 'streaming',
                    role: 'assistant',
                    content: streamText || '正在检索书库并思考…',
                    citations: streamCitations,
                    model: activeProvider?.model,
                  }}
                  streaming
                  copied={false}
                  onCopy={() => undefined}
                  onJumpCitation={jumpToCitation}
                />
              )}

              {errorMsg && (
                <div className="rounded-xl border border-red-400/40 bg-red-500/10 px-4 py-2.5 text-[13px] text-red-600 dark:text-red-300">
                  {errorMsg}
                </div>
              )}
              <div ref={scrollEndRef} />
            </div>
          )}
        </div>

        {/* Bottom Input Composer */}
        <div
          className="border-t px-4 py-3"
          style={{
            backgroundColor: 'var(--anx-surface-container)',
            borderColor: 'var(--anx-outline-variant)',
          }}
        >
          <form
            onSubmit={(e) => {
              e.preventDefault();
              void handleSend();
            }}
            className="mx-auto flex max-w-3xl items-end gap-2"
          >
            <textarea
              data-testid="ai-chat-input"
              value={draft}
              onChange={(e) => setDraft(e.target.value)}
              onKeyDown={(e) => {
                if (e.key === 'Enter' && !e.shiftKey) {
                  e.preventDefault();
                  void handleSend();
                }
              }}
              rows={2}
              placeholder="输入你的阅读问题（Enter 发送，Shift+Enter 换行）…"
              className="flex-1 resize-none rounded-2xl border px-3.5 py-2.5 text-[13.5px] outline-none"
              style={{
                backgroundColor: 'var(--anx-surface)',
                borderColor: 'var(--anx-outline-variant)',
              }}
            />
            {streaming ? (
              <button
                type="button"
                onClick={() => abortRef.current?.abort()}
                className="flex h-10 items-center gap-1.5 rounded-2xl bg-red-500 px-4 text-[13px] font-medium text-white"
              >
                <Square size={14} />
                停止
              </button>
            ) : (
              <button
                type="submit"
                data-testid="ai-chat-send-btn"
                disabled={!draft.trim()}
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

      {/* Right Knowledge Drawer (Roles / Skills / Book Memory / Book Method / Personal Memory / Topics) */}
      {showKnowledge && (
        <aside
          className="flex w-80 shrink-0 flex-col border-l sm:w-96"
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
              伴读知识库（跨端 CRDT 同步）
            </div>
            <button type="button" onClick={() => setShowKnowledge(false)}>
              <X size={16} />
            </button>
          </div>

          <div className="flex flex-wrap gap-1 border-b px-3 py-2" style={{ borderColor: 'var(--anx-outline-variant)' }}>
            {KNOWLEDGE_TABS.map((t) => (
              <button
                key={t.id}
                type="button"
                onClick={() => setKnowledgeTab(t.id)}
                className="rounded-lg px-2.5 py-1 text-[12px] font-medium"
                style={{
                  backgroundColor:
                    knowledgeTab === t.id ? 'var(--anx-primary-container)' : 'transparent',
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

            <form
              onSubmit={(e) => {
                e.preventDefault();
                if (!kName.trim() || !kBody.trim()) return;
                const id = `${knowledgeTab}_${Date.now()}`;
                saveKnowledgeMut.mutate({
                  kind: knowledgeTab,
                  id,
                  data: {
                    name: kName.trim(),
                    body: kBody.trim(),
                    ...(selectedBookKey ? { bookKey: selectedBookKey } : {}),
                  },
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
                onChange={(e) => setKName(e.target.value)}
                placeholder="名称 / 标题"
                className="w-full rounded-lg border px-2.5 py-1.5 text-[12.5px] outline-none"
                style={{
                  backgroundColor: 'var(--anx-surface-container)',
                  borderColor: 'var(--anx-outline-variant)',
                }}
              />
              <textarea
                value={kBody}
                onChange={(e) => setKBody(e.target.value)}
                rows={3}
                placeholder="详细提示词或记忆内容…"
                className="w-full rounded-lg border px-2.5 py-1.5 text-[12.5px] outline-none"
                style={{
                  backgroundColor: 'var(--anx-surface-container)',
                  borderColor: 'var(--anx-outline-variant)',
                }}
              />
              <button
                type="submit"
                disabled={!kName.trim() || !kBody.trim()}
                className="w-full rounded-lg py-1.5 text-[12.5px] font-medium disabled:opacity-45"
                style={{
                  backgroundColor: 'var(--anx-primary)',
                  color: 'var(--anx-on-primary)',
                }}
              >
                保存条目
              </button>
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
                  <div className="flex items-center justify-between gap-2">
                    <span className="font-semibold">{item.data.name || item.id}</span>
                    <button
                      type="button"
                      onClick={() => deleteKnowledgeMut.mutate({ kind: knowledgeTab, id: item.id })}
                      className="text-red-500 opacity-70 hover:opacity-100"
                    >
                      <Trash2 size={13} />
                    </button>
                  </div>
                  <div className="mt-1 whitespace-pre-wrap opacity-80">{item.data.body}</div>
                </div>
              ))}
            </div>
          </div>
        </aside>
      )}
    </div>
  );
}

function ChatBubble({
  message,
  streaming,
  copied,
  onCopy,
  onJumpCitation,
}: {
  message: AiChatMessage;
  streaming?: boolean;
  copied: boolean;
  onCopy: () => void;
  onJumpCitation: (c: AiCitation) => void;
}) {
  const isUser = message.role === 'user';
  return (
    <div className={`flex ${isUser ? 'justify-end' : 'justify-start'}`}>
      <div
        className="max-w-[88%] rounded-2xl border px-4 py-3 text-[13.5px] leading-relaxed"
        style={{
          backgroundColor: isUser
            ? 'var(--anx-primary-container)'
            : 'var(--anx-surface-container)',
          color: isUser ? 'var(--anx-on-primary-container)' : 'var(--anx-on-surface)',
          borderColor: isUser ? 'transparent' : 'var(--anx-outline-variant)',
        }}
      >
        <div className="whitespace-pre-wrap break-words">
          {message.content}
          {streaming && (
            <span className="ml-1 inline-block h-3.5 w-1.5 animate-pulse bg-current align-middle" />
          )}
        </div>

        {/* Clickable Source Citations */}
        {!isUser && message.citations && message.citations.length > 0 && (
          <div className="mt-3 space-y-1.5 border-t pt-2.5" style={{ borderColor: 'var(--anx-outline-variant)' }}>
            <div className="text-[11.5px] font-medium opacity-70">原书引文证据（点击回跳）</div>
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

        {!isUser && !streaming && (
          <div className="mt-2 flex items-center justify-between gap-2 text-[11px] opacity-60">
            <span>{message.model ? `模型：${message.model}` : ''}</span>
            <button
              type="button"
              onClick={onCopy}
              className="flex items-center gap-1 hover:opacity-100"
            >
              {copied ? <Check size={12} /> : <Copy size={12} />}
              {copied ? '已复制' : '复制'}
            </button>
          </div>
        )}
      </div>
    </div>
  );
}
