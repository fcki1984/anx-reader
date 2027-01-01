import { chatMatches, chatParams, type ChatTarget } from './conversationSearch';
import { firstAlert, running, turnLabel, useAiTurns, viewTurn } from '../api/aiTurns';
import { useMemo, useState } from 'react';
import { useMutation, useQuery, useQueryClient, type UseQueryResult } from '@tanstack/react-query';
import { Bell, ChevronDown, Copy, Download, Pin, Search } from 'lucide-react';
import { useNavigate } from 'react-router-dom';
import { deleteChatDrafts } from '../api/useChatDraft';
import { api, libraryStorageKey } from '../api/client';
import { visibleMessages } from '../api/context';
import type { AiChatMessage, AiSession, AiTurn, CloudBook, CloudNote, CloudServicesConfig } from '../api/types';
import { triggerDownload } from '../reader/locators';
import { SessionDetails } from './ConversationDetails';
import { chatMarkdown, chatTags, SessionManagement, taggedChats } from './SessionManagement';

type SessionFilter = 'all' | 'pinned' | 'book' | 'archived';
type BookLabel = Pick<CloudBook, 'bookKey' | 'title'> & Partial<Pick<CloudBook, 'author'>>;

export function SessionExports({
  session,
  path,
  book,
  disabled,
  onStatus,
}: {
  session: AiSession;
  path: AiChatMessage[];
  book?: BookLabel;
  disabled: boolean;
  onStatus: (message: string) => void;
}) {
  const title = session.customTitle || session.title || 'AI 对话';
  const content = () => chatMarkdown(session, path, book);
  return (
    <>
      <button
        type="button"
        onClick={() =>
          triggerDownload(
            `${title.replace(/[^\w\u4e00-\u9fa5-]+/g, '_')}.md`,
            content(),
            'text/markdown;charset=utf-8',
          )
        }
        className="flex h-8 items-center gap-1 rounded-xl border px-2.5 text-[12px]"
        style={{ borderColor: 'var(--anx-outline-variant)' }}
        title="导出 Markdown"
        disabled={disabled}
      >
        <Download size={13} />
        导出当前分支
      </button>
      <button
        type="button"
        className="flex h-8 items-center gap-1 rounded-xl border px-2.5 text-xs"
        disabled={disabled}
        onClick={async () => {
          try {
            await navigator.clipboard.writeText(content());
            onStatus('已复制当前分支的 Markdown。');
          } catch {
            onStatus('无法写入剪贴板，请用“导出当前分支”保存。');
          }
        }}
      >
        <Copy size={13} />
        复制分支文本
      </button>
    </>
  );
}

function chapters(session: AiSession) {
  return [
    ...new Set(
      session.messages.flatMap((m) =>
        m.internal || m.role === 'system'
          ? []
          : (m.citations?.map((c) => c.chapter?.trim()).filter(Boolean) ?? []),
      ),
    ),
  ];
}

// The list remains usable after a toast expires, even for several versions
// of one question or a thought that has no chat session at all.
function BackgroundReplies({ turns, sessions, books }: {
  turns: AiTurn[];
  sessions: AiSession[];
  books: Map<string, BookLabel>;
}) {
  const client = useQueryClient();
  const [expanded, setExpanded] = useState(false);
  const unread = turns.filter(t => t.unread && !running(t));
  const live = turns.filter(running);
  const counts = [unread.length && unread.length + ' 条未读', live.length && live.length + ' 条进行中'].filter(Boolean);
  return (
    <div className="rounded-xl bg-[var(--anx-primary-container)] text-[var(--anx-on-primary-container)]">
      <button type="button" aria-expanded={expanded} onClick={() => setExpanded(!expanded)}
        className="flex min-h-10 w-full items-center gap-1.5 px-3 text-left text-xs">
        <Bell size={14} className="shrink-0" />
        <span className="font-medium">后台回复</span>
        <span className="ml-auto">{counts.join(' · ')}</span>
        <ChevronDown size={14} className={expanded ? 'shrink-0 rotate-180' : 'shrink-0'} />
      </button>
      {expanded && <div role="group" aria-label="后台回复" className="px-2 pb-2">
        {[...unread, ...live].map(turn => {
          const session = turn.sessionId ? sessions.find(s => s.id === turn.sessionId) : undefined;
          const book = turn.bookKey && books.get(turn.bookKey);
          const title = session?.customTitle || session?.title || (turn.thoughtId ? '想法' : 'AI 对话');
          const notes = turn.thoughtId && (client.getQueryData<{ notes: CloudNote[] }>(['bookNotes', turn.bookKey]) ??
            client.getQueryData<{ notes: CloudNote[] }>(['notes', 'all']));
          const question = notes ? notes.notes.find(n => n.bookKey === turn.bookKey && n.cfi === turn.cfi &&
            n.thoughtId === turn.thoughtId && !n.isDeleted)?.readerNote :
            session?.messages.find(m => m.id === turn.questionId && !m.internal)?.content;
          const answer = session?.messages.find(m => m.id === turn.messageId && !m.internal && m.role === 'assistant');
          const time = new Date(turn.updatedAtMs).toLocaleString('zh-CN', {
            month: 'numeric', day: 'numeric', hour: '2-digit', minute: '2-digit', second: '2-digit', hour12: false,
          });
          return (
            <button type="button" key={turn.submissionId} onClick={() => void viewTurn(client, turn.submissionId)}
              className="block min-h-11 w-full rounded-lg px-2 py-2 text-left text-xs hover:bg-[var(--anx-surface)]">
              <span className="flex items-center justify-between gap-2 font-medium">
                <span className="truncate">{book && '《' + book.title + '》'}{title}</span>
                <span className="shrink-0">{turnLabel(turn)}</span>
              </span>
              {question && <span className="block truncate">{question}</span>}
              {answer?.content && <span className="block truncate opacity-75">{answer.content}</span>}
              <span className="block text-[11px] opacity-70">{time} · 查看</span>
            </button>
          );
        })}
      </div>}
    </div>
  );
}

export function ChatSessionSettings() {
  const navigate = useNavigate();
  const history = useQuery({
    queryKey: ['aiSessions'],
    queryFn: () => api.listAiSessions({ archived: true }),
  });
  const books = useQuery({ queryKey: ['books'], queryFn: () => api.listBooks() });
  const config = useQuery({ queryKey: ['servicesConfig'], queryFn: () => api.getServicesConfig() });
  return (
    <section className="anx-panel flex min-h-0 flex-col pt-3">
      <ChatSessionList
        history={history}
        books={books.data?.books ?? []}
        management
        activeSessionId=""
        config={config.data}
        busy={false}
        onSelect={(session, target) => navigate('/ai?' + chatParams(session, target))}
        onRemoved={(ids) => {
          deleteChatDrafts(ids);
        }}
      />
    </section>
  );
}

export function ChatSessionList({
  history,
  books,
  scopedBookKey,
  activeSessionId,
  management = false,
  activeRevision,
  tip,
  pinnedLabels,
  config,
  busy,
  onSelect,
  onRemoved,
  onUpdated,
}: {
  history: UseQueryResult<{ sessions: AiSession[] }>;
  books: BookLabel[];
  scopedBookKey?: string;
  activeSessionId: string;
  management?: boolean;
  activeRevision?: number;
  tip?: number;
  pinnedLabels?: string[];
  config?: CloudServicesConfig;
  busy: boolean;
  onSelect: (session: AiSession, target?: ChatTarget) => void;
  onRemoved: (ids: string[]) => void;
  onUpdated?: (before: AiSession, revision: number, saved?: AiSession) => void;
}) {
  const client = useQueryClient();
  const { turns } = useAiTurns();
  const alerts = turns.filter(t => (t.unread || running(t)) &&
    (scopedBookKey === undefined || t.bookKey === scopedBookKey));
  const [library] = useState(() => libraryStorageKey('chat-maintenance'));
  const [filter, setFilter] = useState<SessionFilter>('all');
  const [searchText, setSearchText] = useState('');
  const [filterBookKey, setFilterBookKey] = useState('');
  const [tagFilter, setTagFilter] = useState('');
  const [status, setStatus] = useState('');
  const [expanded, setExpanded] = useState('');
  const bookMap = useMemo(() => new Map(books.map((b) => [b.bookKey, b])), [books]);
  const scopedBook = scopedBookKey !== undefined;
  const inScope = (s: AiSession) => !scopedBook || (s.bookKey === scopedBookKey && !s.archived);
  const { matchingSessions, targets } = useMemo(() => {
    const q = searchText.trim().toLowerCase();
    const targets = new Map<string, ChatTarget>();
    const matchingSessions = (history.data?.sessions ?? []).filter((s) => {
      if (!inScope(s)) return false;
      if (filter === 'archived') {
        if (!s.archived) return false;
      } else {
        if (s.archived || (filter === 'pinned' && !s.pinned)) return false;
        if (filter === 'book' && (!s.bookKey || (filterBookKey && s.bookKey !== filterBookKey))) return false;
      }
      if (!q) return true;
      const first = chatMatches(s, searchText).next().value;
      if (first) targets.set(s.id, first.target);
      if (
        (s.customTitle || s.title || '').toLowerCase().includes(q) ||
        (s.bookKey && bookMap.get(s.bookKey)?.title.toLowerCase().includes(q)) ||
        chatTags(s).some((tag) => tag.toLowerCase().includes(q))
      )
        return true;
      return !!first;
    });
    return { matchingSessions, targets };
  }, [history.data, scopedBookKey, filter, filterBookKey, searchText, bookMap]);
  const filteredSessions = taggedChats(matchingSessions, tagFilter);
  const refresh = () => {
    void client.invalidateQueries({ queryKey: ['aiSessions'] });
    void client.invalidateQueries({ queryKey: ['aiTurns'] });
  };
  const check = (s: AiSession) => {
    if (library !== libraryStorageKey('chat-maintenance') || !inScope(s))
      throw new Error('书库或会话已切换，请重新打开。');
  };
  const save = useMutation({
    networkMode: 'always',
    mutationFn: (s: AiSession) => {
      check(s);
      return api.upsertAiSession(s.id, s);
    },
    onSuccess: (result, s) => {
      if (library === libraryStorageKey('chat-maintenance')) onUpdated?.(s, result.seq, result.session);
    },
    onSettled: refresh,
  });
  const remove = useMutation({
    networkMode: 'always',
    mutationFn: (s: AiSession) => {
      check(s);
      return api.deleteAiSession(s.id, s.revision ?? 0);
    },
    onSuccess: (_, s) => {
      if (library === libraryStorageKey('chat-maintenance')) onRemoved([s.id]);
    },
    onSettled: refresh,
  });
  const mutating = save.isPending || remove.isPending;
  const tabs: [SessionFilter, string][] = [
    ['all', '最近'],
    ['pinned', '置顶'],
  ];
  if (!scopedBook) tabs.push(['book', '按书'], ['archived', '归档']);

  return (
    <>
      <div className="space-y-2 px-3 pb-3">
        <div
          className="flex items-center gap-2 rounded-full border px-3 py-1.5"
          style={{ backgroundColor: 'var(--anx-surface)', borderColor: 'var(--anx-outline-variant)' }}
        >
          <Search size={14} className="opacity-55" />
          <input
            value={searchText}
            onChange={(e) => setSearchText(e.target.value)}
            aria-label={scopedBook ? '搜索本书对话' : '搜索对话记录'}
            placeholder={scopedBook ? '搜索标题、章节、正文或标签…' : '搜索对话记录…'}
            className="min-w-0 w-full bg-transparent text-[12.5px] outline-none"
          />
        </div>
        <div
          className={`grid ${scopedBook ? 'grid-cols-2' : 'grid-cols-4'} gap-1 rounded-xl p-0.5 text-[11.5px]`}
          style={{ backgroundColor: 'var(--anx-surface)' }}
        >
          {tabs.map(([val, label]) => (
            <button
              key={val}
              type="button"
              aria-pressed={filter === val}
              onClick={() => {
                setFilter(val);
                setTagFilter('');
              }}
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
        {filter === 'book' && !scopedBook && (
          <select
            aria-label="按对话关联书籍筛选"
            value={filterBookKey}
            onChange={(e) => setFilterBookKey(e.target.value)}
            className="w-full rounded-xl border px-2.5 py-1.5 text-[12px] outline-none"
            style={{ backgroundColor: 'var(--anx-surface)', borderColor: 'var(--anx-outline-variant)' }}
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
          allowClear={management && !scopedBook && filter === 'all' && !tagFilter && !searchText.trim()}
          busy={busy || history.isFetching || history.isError || mutating}
          onRemoved={onRemoved}
        />
        {(save.isError || remove.isError) && (
          <p role="alert" className="text-xs">
            未确认修改，请刷新列表后核对。
          </p>
        )}
        {status && (
          <p role="status" className="text-xs">
            {status}
          </p>
        )}
      </div>
      <div className={`${scopedBook ? 'min-h-28' : 'min-h-0'} flex-1 space-y-1.5 overflow-y-auto px-3 pb-4`}>
        {alerts.length > 0 && <BackgroundReplies turns={alerts} sessions={history.data?.sessions ?? []} books={bookMap} />}
        {history.isError ? (
          <button type="button" onClick={() => void history.refetch()}>
            对话加载失败，点击重试
          </button>
        ) : history.isPending ? (
          '正在读取对话…'
        ) : filteredSessions.length === 0 ? (
          <div className="px-2 py-8 text-center text-[12.5px] opacity-60">
            暂无匹配对话{!management && !scopedBook && '，点击「新对话」开始提问'}
          </div>
        ) : (
          filteredSessions.map((s) => {
            const turn = firstAlert(alerts.filter(t => t.sessionId === s.id));
            const active = s.id === activeSessionId;
            const book = s.bookKey ? bookMap.get(s.bookKey) : undefined;
            const title = s.customTitle || s.title || '新对话';
            const stale = active && !!scopedBook && activeRevision !== s.revision;
            const disabled = !!s.readOnly || !!s.replying || (active && busy) || mutating || stale;
            const pin = s.pinned ? '取消置顶' : '置顶';
            const removeSession = () => {
              if (window.confirm('删除这条对话及其所有分支？其他已连接的设备也会移除它。')) remove.mutate(s);
            };
            return (
              <div
                key={s.id}
                data-chat-session={s.id}
                onClick={() => {
                  const target = targets.get(s.id);
                  if (target) onSelect(s, target);
                  else onSelect(s);
                }}
                className="group cursor-pointer rounded-xl border px-3 py-2.5 transition-colors"
                style={{
                  backgroundColor: active ? 'var(--anx-primary-container)' : 'var(--anx-surface)',
                  borderColor: active ? 'var(--anx-primary)' : 'var(--anx-outline-variant)',
                }}
              >
                <div className="flex items-center justify-between gap-1.5">
                  <button
                    type="button"
                    aria-current={active}
                    className="line-clamp-1 min-w-0 text-left font-medium text-[13px] [overflow-wrap:anywhere]"
                  >
                    {s.pinned && <Pin size={11} className="mr-1 inline" />}
                    {title}
                  </button>
                  {turn && <button type="button" className="ml-auto shrink-0 text-xs text-[var(--anx-primary)]"
                    onClick={(event) => {
                      event.stopPropagation();
                      void viewTurn(client, turn.submissionId);
                    }}>{turnLabel(turn)}</button>}
                  <button
                    type="button"
                    className="min-h-8 shrink-0 rounded px-2 text-xs underline"
                    aria-label={'管理会话 ' + title}
                    aria-expanded={expanded === s.id}
                    onClick={(event) => {
                      event.stopPropagation();
                      setStatus('');
                      setExpanded(expanded === s.id ? '' : s.id);
                    }}
                  >
                    {expanded === s.id ? '收起' : '更多'}
                  </button>
                </div>
                <div className="mt-1 flex items-center justify-between gap-2 text-[11px] opacity-70">
                  <span className="truncate">
                    {scopedBook
                      ? chapters(s).join(' · ') ||
                        s.messages.find((m) => m.role === 'user' && !m.internal)?.content
                      : book
                        ? `《${book.title}》`
                        : '自由对话'}
                  </span>
                  <span className="truncate">
                    {chatTags(s).join(' · ') || s.messages.filter((m) => !m.internal).length + ' 条'}
                  </span>
                </div>
                {targets.has(s.id) && (
                  <SessionMatches key={searchText} session={s} query={searchText}
                    select={(target) => onSelect(s, target)} />
                )}
                {expanded === s.id && (
                  <div
                    className="mt-2 flex cursor-default flex-wrap items-center gap-x-3 gap-y-2 text-sm [&>button]:min-h-9"
                    onClick={(event) => event.stopPropagation()}
                  >
                    {stale && <small role="alert">会话已更新，请点击标题重新打开。</small>}
                    <button
                      type="button"
                      disabled={disabled}
                      onClick={() => save.mutate({ ...s, pinned: !s.pinned })}
                    >
                      {pin}
                    </button>
                    {!scopedBook && (
                      <button
                        type="button"
                        disabled={disabled}
                        onClick={() => save.mutate({ ...s, archived: !s.archived })}
                      >
                        {s.archived ? '取消归档' : '归档'}
                      </button>
                    )}
                    {(scopedBook || management) && (
                      <SessionDetails
                        session={s}
                        config={config}
                        tip={active ? (tip ?? s.activeTip) : s.activeTip}
                        pinnedLabels={active ? (pinnedLabels ?? []) : []}
                        disabled={busy || stale || mutating}
                        onSave={(next) => save.mutateAsync(next)}
                        onRevision={(seq) => onUpdated?.(s, seq)}
                      />
                    )}
                    <button
                      type="button"
                      disabled={disabled}
                      className="text-red-600"
                      onClick={removeSession}
                    >
                      删除
                    </button>
                    {(scopedBook || management) && (
                      <SessionExports
                        session={s}
                        book={book}
                        path={visibleMessages(s.messages, active ? tip : s.activeTip)}
                        disabled={stale || busy}
                        onStatus={setStatus}
                      />
                    )}
                  </div>
                )}
              </div>
            );
          })
        )}
      </div>
    </>
  );
}

function SessionMatches({ session, query, select }: {
  session: AiSession;
  query: string;
  select: (target: ChatTarget) => void;
}) {
  const [limit, setLimit] = useState(4);
  const { hits, count } = useMemo(() => {
    const hits = [];
    let count = 0;
    for (const hit of chatMatches(session, query)) {
      if (++count <= limit) hits.push(hit);
    }
    return { hits, count };
  }, [session, query, limit]);
  return (
    <div className="mt-1 text-xs" onClick={event => event.stopPropagation()}>
      <small>匹配 {count} 处</small>
      {hits.map(({ target, label, pre, match, post }, i) => (
        <button type="button" key={i} data-chat-match={target.messageId} onClick={() => select(target)}
          className="block min-h-11 w-full border-t py-1 text-left [overflow-wrap:anywhere]">
          <span className="block opacity-70">{label}</span>
          {pre}<mark>{match}</mark>{post}
        </button>
      ))}
      {count > limit && <button type="button" className="min-h-9 underline"
        onClick={() => setLimit(limit + 20)}>继续查看（剩余 {count - limit} 处）</button>}
    </div>
  );
}
