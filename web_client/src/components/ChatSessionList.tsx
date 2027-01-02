import { chatMatches, chatParams, type ChatTarget } from './conversationSearch';
import { firstAlert, running, turnLabel, useAiTurns, viewTurn } from '../api/aiTurns';
import { useLayoutEffect, useMemo, useRef, useState, type ReactNode } from 'react';
import { useMutation, useQuery, useQueryClient, type UseQueryResult } from '@tanstack/react-query';
import {
  Archive, ArchiveRestore, Bell, BookOpen, Check, ChevronDown, ChevronLeft, ChevronRight, Copy,
  Download, Ellipsis, GitBranch, LoaderCircle, Pin, PinOff, Search, Trash2, X,
} from 'lucide-react';
import { rememberConversation } from '../reader/readerReturn';
import { readable } from '../utils/shelf';
import './history-actions.css';
import { useLocation, useNavigate } from 'react-router-dom';
import { deleteChatDrafts } from '../api/useChatDraft';
import { api, libraryStorageKey } from '../api/client';
import { visibleMessages } from '../api/context';
import type { AiChatMessage, AiSession, AiTurn, CloudBook, CloudNote, CloudServicesConfig } from '../api/types';
import { triggerDownload } from '../reader/locators';
import { SessionDetails } from './ConversationDetails';
import { notify } from './Notifications';
import { chatMarkdown, chatTags, SessionManagement, taggedChats } from './SessionManagement';

type SessionFilter = 'all' | 'pinned' | 'book' | 'archived';
type BookLabel = CloudBook | (Pick<CloudBook, 'bookKey' | 'title'> & { author?: string });

export function SessionExports({
  session,
  path,
  book,
  disabled,
  onStatus,
  inMenu = false,
}: {
  inMenu?: boolean;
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
        {inMenu ? '导出 Markdown' : '导出当前分支'}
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
        {inMenu ? '复制当前分支' : '复制分支文本'}
      </button>
    </>
  );
}

function chapters(path: AiChatMessage[]) {
  return [
    ...new Set(
      path.flatMap((m) =>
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
  onArchiveActive,
}: {
  onArchiveActive?: (id: string) => void;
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
  const [undo, setUndo] = useState<{ run: () => void }>();
  const currentId = useRef(activeSessionId);
  useLayoutEffect(() => { currentId.current = activeSessionId; }, [activeSessionId]);
  const [expanded, setExpanded] = useState<{ id: string; anchor: HTMLButtonElement }>();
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
  const showUndo = (text: string, action: () => Promise<unknown>, inline = false) => {
    const run = async () => {
      if (library !== libraryStorageKey('chat-maintenance')) return;
      setUndo(undefined);
      try {
        await action();
        if (library === libraryStorageKey('chat-maintenance')) notify('已撤销。');
      } catch {
        if (library === libraryStorageKey('chat-maintenance')) notify('未能确认撤销结果，请核对会话列表。');
      } finally {
        if (library === libraryStorageKey('chat-maintenance')) refresh();
      }
    };
    // A native reader dialog sits above page notices. Keep its action inside.
    if (inline) setUndo({ run });
    else notify(text, { label: '撤销', onClick: run });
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
    onSuccess: (result, s) => {
      if (library !== libraryStorageKey('chat-maintenance')) return;
      const receipt = result.undo;
      if (receipt) showUndo('会话已删除。', () => api.undoSessionDeletion(s.id, result.seq, receipt),
        scopedBook && currentId.current !== s.id);
      onRemoved([s.id]);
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
        {undo && (
          <p role="status" className="text-xs">
            会话已删除。<button type="button" className="underline" onClick={undo.run}>撤销</button>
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
            暂无匹配对话{!management && !scopedBook && '，点击「新会话」开始提问'}
          </div>
        ) : (
          filteredSessions.map((s) => {
            const turn = firstAlert(alerts.filter(t => t.sessionId === s.id));
            const active = s.id === activeSessionId;
            const book = s.bookKey ? bookMap.get(s.bookKey) : undefined;
            const title = s.customTitle || s.title || '新会话';
            const stale = active && !!scopedBook && activeRevision !== s.revision;
            const disabled = !!s.readOnly || !!s.replying || (active && busy) || mutating || stale;
            const open = expanded?.id === s.id && expanded.anchor.isConnected;
            const close = () => setExpanded((item) => item?.id === s.id ? undefined : item);
            return (
              <div key={s.id} data-chat-session={s.id}>
                <div className="anx-history-row" data-current={active}>
                  <button
                    type="button"
                    className="anx-history-title"
                    aria-current={active || undefined}
                    title={title}
                    onClick={() => {
                      const target = targets.get(s.id);
                      if (target) onSelect(s, target);
                      else onSelect(s);
                    }}
                  >
                    <span className="truncate">{title}</span>
                  </button>
                  {turn && (
                    <button
                      type="button"
                      className="anx-history-alert"
                      aria-label={turnLabel(turn)}
                      title={turnLabel(turn)}
                      onClick={() => void viewTurn(client, turn.submissionId)}
                    >
                      {running(turn)
                        ? <LoaderCircle className="motion-safe:animate-spin" size={14} />
                        : <span className="anx-unread-dot" />}
                    </button>
                  )}
                  <button
                    type="button"
                    className="anx-history-more"
                    aria-label={'管理会话 ' + title}
                    title="更多"
                    aria-expanded={!!open}
                    aria-haspopup="dialog"
                    onClick={(event) => {
                      if (!mutating) {
                        save.reset();
                        remove.reset();
                      }
                      setExpanded({ id: s.id, anchor: event.currentTarget });
                    }}
                  >
                    <Ellipsis size={18} />
                  </button>
                </div>
                {targets.has(s.id) && (
                  <SessionMatches key={searchText} session={s} query={searchText}
                    select={(target) => onSelect(s, target)} />
                )}
                {open && (
                  <HistoryActions
                    anchor={expanded.anchor}
                    session={s}
                    title={title}
                    book={book}
                    scoped={scopedBook}
                    tip={active ? tip ?? s.activeTip : s.activeTip}
                    disabled={disabled}
                    stale={stale}
                    failed={save.isError || remove.isError}
                    onClose={close}
                    onChoose={(target) => { close(); onSelect(s, target); }}
                    onPin={() => save.mutate({ ...s, pinned: !s.pinned })}
                    onArchive={() => save.mutate({ ...s, archived: !s.archived }, {
                      onSuccess: ({ session }) => {
                        if (library !== libraryStorageKey('chat-maintenance')) return;
                        close();
                        showUndo(s.archived ? '已取消归档。' : '会话已归档。',
                          () => api.upsertAiSession(s.id, { ...session, archived: !!s.archived }));
                        if (active && !s.archived) onArchiveActive?.(s.id);
                      },
                    })}
                    onDelete={() => remove.mutate(s, { onSuccess: close })}
                  >
                    <SessionDetails
                      session={s}
                      config={config}
                      tip={active ? (tip ?? s.activeTip) : s.activeTip}
                      pinnedLabels={active ? (pinnedLabels ?? []) : []}
                      disabled={stale || mutating || (active && busy)}
                      onSave={(next) => save.mutateAsync(next)}
                      onRevision={(seq) => onUpdated?.(s, seq)}
                      inMenu
                    />
                  </HistoryActions>
                )}
              </div>
            );
          })
        )}
      </div>
    </>
  );
}

function ContinueInBook({ book, session, answer }: { book: CloudBook; session: AiSession; answer?: string }) {
  const navigate = useNavigate();
  const location = useLocation();
  if (!book.fileSha256 || !readable(book) || book.format.toLowerCase() === 'cbz' || session.archived) return null;
  return (
    <button type="button" onClick={() => {
      const aiPage = rememberConversation(location.key, book.bookKey, session.id, answer);
      navigate('/read/' + encodeURIComponent(book.bookKey) + '?sha=' + encodeURIComponent(book.fileSha256!), {
        state: { aiPage },
      });
    }}>
      <BookOpen />回到书中继续
    </button>
  );
}

function HistoryActions({
  anchor, session, title, book, scoped, tip, disabled, stale, failed, children,
  onChoose, onClose, onPin, onArchive, onDelete,
}: {
  anchor: HTMLButtonElement;
  session: AiSession;
  title: string;
  book?: BookLabel;
  scoped: boolean;
  tip?: number;
  disabled: boolean;
  stale: boolean;
  failed: boolean;
  children: ReactNode;
  onChoose: (target: ChatTarget) => void;
  onClose: () => void;
  onPin: () => void;
  onArchive: () => void;
  onDelete: () => void;
}) {
  const dialog = useRef<HTMLDialogElement>(null);
  const [page, setPage] = useState<'' | '切换分支' | '复制与导出' | '删除这条会话？'>('');
  const [notice, setNotice] = useState('');
  const path = visibleMessages(session.messages, tip);
  const labels = chatTags(session);
  const chapter = chapters(path).join(' · ');
  const origin = book ? '《' + book.title + '》' : session.bookKey ? '关联书籍暂不可用'
    : session.scope === 'library' ? '全库对话' : '自由对话';
  useLayoutEffect(() => {
    const el = dialog.current!;
    el.showModal();
    const position = () => {
      const rect = anchor.getBoundingClientRect();
      if (innerWidth <= 600) {
        el.style.removeProperty('left');
        el.style.removeProperty('top');
        return;
      }
      const width = el.offsetWidth;
      const left = rect.right + width + 16 <= innerWidth ? rect.right + 6 : rect.right - width;
      el.style.left = Math.max(10, Math.min(innerWidth - width - 10, left)) + 'px';
      el.style.top = Math.max(10, Math.min(innerHeight - el.offsetHeight - 10, rect.top - 6)) + 'px';
    };
    position();
    const observer = typeof ResizeObserver === 'undefined' ? undefined : new ResizeObserver(position);
    observer?.observe(el);
    window.addEventListener('resize', position);
    return () => {
      observer?.disconnect();
      window.removeEventListener('resize', position);
      el.close();
    };
  }, [anchor]);
  useLayoutEffect(() => {
    const element = dialog.current!;
    element.scrollTop = 0;
    element.querySelector<HTMLButtonElement>('header button')?.focus({ preventScroll: true });
    setNotice('');
  }, [page]);
  return (
    <dialog
      className="anx-history-actions"
      ref={dialog}
      aria-label={page || '更多操作'}
      onCancel={(event) => {
        if (event.target !== event.currentTarget) return;
        event.preventDefault();
        event.stopPropagation();
        if (page) setPage('');
        else onClose();
      }}
      onClick={(event) => {
        if (event.target !== event.currentTarget) return;
        const bounds = event.currentTarget.getBoundingClientRect();
        if (event.clientX < bounds.left || event.clientX > bounds.right ||
            event.clientY < bounds.top || event.clientY > bounds.bottom) onClose();
      }}
    >
      <header>
        {page && <button type="button" aria-label="返回更多" onClick={() => setPage('')}><ChevronLeft /></button>}
        <strong className="min-w-0 flex-1 truncate" title={title}>{page || title}</strong>
        <button type="button" aria-label="关闭更多" onClick={onClose}><X /></button>
      </header>
      {page === '' && <>
        <div className="anx-history-meta">
          <span>{origin}{chapter && ' · ' + chapter} · {path.filter(m => m.role === 'user').length} 轮</span>
          {!!labels.length && <span>{labels.map(tag => '#' + tag).join('　')}</span>}
        </div>
        <hr />
        {!scoped && book && 'format' in book && (
          <ContinueInBook book={book} session={session} answer={path.at(-1)?.id} />
        )}
        <button type="button" disabled={disabled} onClick={onPin}>
          {session.pinned ? <PinOff /> : <Pin />}{session.pinned ? '取消置顶' : '置顶'}
        </button>
        {children}
        {(session.leaves?.length ?? 0) > 1 && (
          <button type="button" onClick={() => setPage('切换分支')}>
            <GitBranch />切换分支<ChevronRight className="ml-auto" />
          </button>
        )}
        <button type="button" onClick={() => setPage('复制与导出')}>
          <Download />复制与导出<ChevronRight className="ml-auto" />
        </button>
        <hr />
        {!scoped && (
          <button type="button" disabled={disabled} onClick={onArchive}>
            {session.archived ? <ArchiveRestore /> : <Archive />}{session.archived ? '取消归档' : '归档'}
          </button>
        )}
        <button type="button" className="anx-history-danger" disabled={disabled} onClick={() => setPage('删除这条会话？')}>
          <Trash2 />删除
        </button>
      </>}
      {page === '切换分支' && session.leaves?.map((index, i) => {
        const last = visibleMessages(session.messages, index).at(-1);
        return last && <button
          key={index}
          type="button"
          aria-current={index === (tip ?? session.messages.length - 1) || undefined}
          onClick={() => onChoose({ messageId: last.id, answerId: last.id })}
        >
          {index === (tip ?? session.messages.length - 1) ? <Check /> : <GitBranch />}
          <span className="line-clamp-2">分支 {i + 1} · {last.content || '附图或工具记录'}</span>
        </button>;
      })}
      {page === '复制与导出' && (
        <SessionExports session={session} book={book} path={path} disabled={stale} onStatus={setNotice} inMenu />
      )}
      {page === '删除这条会话？' && <>
        <p>「{title}」及其所有分支将从本库删除，其他已连接设备也会同步删除。撤销可恢复会话和分支，不恢复草稿和待批准操作。</p>
        <div className="flex justify-end gap-2">
          <button type="button" onClick={() => setPage('')}>取消</button>
          <button type="button" disabled={disabled} className="anx-history-danger" onClick={onDelete}>删除会话</button>
        </div>
      </>}
      {notice && <p role="status">{notice}</p>}
      {stale && <p role="alert">会话已更新，请点击标题重新打开。</p>}
      {failed && <p role="alert">未确认修改，请刷新列表后核对。</p>}
    </dialog>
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
