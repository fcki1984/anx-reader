import React, { useEffect, useRef, useState } from 'react';
import { useMutation, useQuery, useQueryClient } from '@tanstack/react-query';
import {
  BookOpen,
  FileText,
  RefreshCw,
  Search,
  Sparkles,
  StickyNote,
  X,
} from 'lucide-react';
import { useNavigate } from 'react-router-dom';
import { api } from '../api/client';
import type { SearchHit } from '../api/types';

interface GlobalSearchModalProps {
  open: boolean;
  onClose: () => void;
}

const SCOPES = [
  { id: 'all', label: '全部' },
  { id: 'passages', label: '书籍正文' },
  { id: 'books', label: '书目' },
  { id: 'notes', label: '笔记与想法' },
  { id: 'ai', label: 'AI 对话' },
] as const;

/**
 * Full-library SQLite FTS5 Search modal (Ctrl+K / Cmd+K) supporting CJK + English
 * passages, book metadata, notes/thoughts, and AI chat history with exact-location deep jump.
 */
export function GlobalSearchModal({ open, onClose }: GlobalSearchModalProps) {
  const navigate = useNavigate();
  const queryClient = useQueryClient();
  const inputRef = useRef<HTMLInputElement>(null);

  const [query, setQuery] = useState('');
  const [debouncedQuery, setDebouncedQuery] = useState('');
  const [scope, setScope] = useState<string>('all');

  useEffect(() => {
    if (!open) return;
    const t = window.setTimeout(() => inputRef.current?.focus(), 40);
    return () => window.clearTimeout(t);
  }, [open]);

  useEffect(() => {
    const t = window.setTimeout(() => setDebouncedQuery(query.trim()), 180);
    return () => window.clearTimeout(t);
  }, [query]);

  useEffect(() => {
    if (!open) return;
    const onKey = (e: KeyboardEvent) => {
      if (e.key === 'Escape') onClose();
    };
    window.addEventListener('keydown', onKey);
    return () => window.removeEventListener('keydown', onKey);
  }, [open, onClose]);

  const statusQuery = useQuery({
    queryKey: ['searchStatus'],
    queryFn: () => api.getSearchStatus(),
    enabled: open,
  });

  const searchQuery = useQuery({
    queryKey: ['globalSearch', debouncedQuery, scope],
    queryFn: () => api.searchLibrary({ q: debouncedQuery, scope, limit: 50 }),
    enabled: open && debouncedQuery.length > 0,
  });

  const reindexMut = useMutation({
    mutationFn: () => api.reindexSearch(true),
    onSuccess: () => {
      void queryClient.invalidateQueries({ queryKey: ['searchStatus'] });
      void queryClient.invalidateQueries({ queryKey: ['globalSearch'] });
    },
  });

  if (!open) return null;

  const hits = searchQuery.data?.hits ?? [];
  const status = searchQuery.data?.status ?? statusQuery.data;

  const handleSelectHit = (hit: SearchHit) => {
    onClose();
    if (hit.entityType === 'ai_session') {
      navigate(`/ai?session=${encodeURIComponent(hit.entityKey)}`);
      return;
    }
    if (!hit.bookKey) return;
    const qs = hit.locator ? `?cfi=${encodeURIComponent(hit.locator)}` : '';
    navigate(`/read/${encodeURIComponent(hit.bookKey)}${qs}`);
  };

  const renderBadge = (type: SearchHit['entityType']) => {
    switch (type) {
      case 'book':
        return (
          <span className="inline-flex items-center gap-1 rounded-md bg-emerald-500/15 px-1.5 py-0.5 text-[11px] font-medium text-emerald-700 dark:text-emerald-300">
            <BookOpen size={11} />
            书目
          </span>
        );
      case 'passage':
        return (
          <span
            className="inline-flex items-center gap-1 rounded-md px-1.5 py-0.5 text-[11px] font-medium"
            style={{
              backgroundColor: 'var(--anx-primary-container)',
              color: 'var(--anx-on-primary-container)',
            }}
          >
            <FileText size={11} />
            正文
          </span>
        );
      case 'note':
        return (
          <span className="inline-flex items-center gap-1 rounded-md bg-amber-500/15 px-1.5 py-0.5 text-[11px] font-medium text-amber-700 dark:text-amber-300">
            <StickyNote size={11} />
            笔记
          </span>
        );
      case 'ai_session':
        return (
          <span className="inline-flex items-center gap-1 rounded-md bg-violet-500/15 px-1.5 py-0.5 text-[11px] font-medium text-violet-700 dark:text-violet-300">
            <Sparkles size={11} />
            AI 对话
          </span>
        );
    }
  };

  return (
    <div
      data-testid="global-search-modal"
      className="fixed inset-0 z-50 flex items-start justify-center bg-black/45 px-4 pt-[10vh]"
      onClick={onClose}
    >
      <div
        className="anx-panel flex max-h-[76vh] w-full max-w-2xl flex-col overflow-hidden shadow-2xl"
        onClick={(e) => e.stopPropagation()}
      >
        {/* Search Input Header */}
        <div
          className="flex items-center gap-2.5 border-b px-4 py-3"
          style={{ borderColor: 'var(--anx-outline-variant)' }}
        >
          <Search size={18} style={{ color: 'var(--anx-primary)' }} />
          <input
            ref={inputRef}
            data-testid="global-search-input"
            value={query}
            onChange={(e) => setQuery(e.target.value)}
            placeholder="全库 FTS5 瞬时检索：书名、正文段落、笔记想法或 AI 对话…"
            className="flex-1 bg-transparent text-[14.5px] outline-none"
          />
          {query && (
            <button
              type="button"
              onClick={() => setQuery('')}
              className="rounded-lg p-1 opacity-60 hover:opacity-100"
            >
              <X size={15} />
            </button>
          )}
          <kbd
            className="hidden rounded-md border px-1.5 py-0.5 text-[11px] opacity-65 sm:inline-block"
            style={{ borderColor: 'var(--anx-outline-variant)' }}
          >
            ESC
          </kbd>
        </div>

        {/* Scope Pills & Index Status */}
        <div
          className="flex flex-wrap items-center justify-between gap-2 border-b px-4 py-2 text-[12px]"
          style={{ borderColor: 'var(--anx-outline-variant)' }}
        >
          <div className="flex flex-wrap items-center gap-1">
            {SCOPES.map((s) => (
              <button
                key={s.id}
                type="button"
                data-testid={`global-search-scope-${s.id}`}
                onClick={() => setScope(s.id)}
                className="rounded-full px-2.5 py-1 font-medium"
                style={{
                  backgroundColor:
                    scope === s.id ? 'var(--anx-primary-container)' : 'transparent',
                  color:
                    scope === s.id
                      ? 'var(--anx-on-primary-container)'
                      : 'var(--anx-on-surface-variant)',
                }}
              >
                {s.label}
              </button>
            ))}
          </div>

          <div className="flex items-center gap-2 text-[11.5px] opacity-75">
            {status && (
              <span>
                已索引 {status.indexedBooks}/{status.totalBooks} 本 · {status.totalPassages} 段
              </span>
            )}
            <button
              type="button"
              data-testid="global-search-reindex-btn"
              disabled={reindexMut.isPending}
              onClick={() => reindexMut.mutate()}
              className="flex items-center gap-1 rounded-lg border px-2 py-0.5 hover:opacity-100 disabled:opacity-50"
              style={{ borderColor: 'var(--anx-outline-variant)' }}
            >
              <RefreshCw size={11} className={reindexMut.isPending ? 'animate-spin' : ''} />
              {reindexMut.isPending ? '建索引中…' : '重建索引'}
            </button>
          </div>
        </div>

        {/* Results */}
        <div className="flex-1 space-y-2 overflow-y-auto p-3">
          {!debouncedQuery ? (
            <div className="py-12 text-center text-[13px] opacity-65">
              输入关键词即可秒级检索全库 EPUB / PDF / TXT 正文、笔记与 AI 对话（快捷键 Ctrl+K / ⌘K）
            </div>
          ) : searchQuery.isFetching ? (
            <div className="py-10 text-center text-[13px] opacity-65">正在全库 FTS5 检索…</div>
          ) : hits.length === 0 ? (
            <div className="py-10 text-center text-[13px] opacity-65">
              未找到与「{debouncedQuery}」匹配的条目
            </div>
          ) : (
            hits.map((hit, idx) => (
              <button
                key={`${hit.entityType}-${hit.entityKey}-${idx}`}
                type="button"
                data-testid={`global-search-hit-${idx}`}
                onClick={() => handleSelectHit(hit)}
                className="block w-full rounded-xl border p-3 text-left transition-colors hover:opacity-90"
                style={{
                  backgroundColor: 'var(--anx-surface)',
                  borderColor: 'var(--anx-outline-variant)',
                }}
              >
                <div className="mb-1 flex items-center justify-between gap-2">
                  <div className="flex min-w-0 items-center gap-2">
                    {renderBadge(hit.entityType)}
                    <span className="truncate font-semibold text-[13.5px]">{hit.title}</span>
                  </div>
                  {hit.chapter && (
                    <span className="shrink-0 text-[11.5px] opacity-65">{hit.chapter}</span>
                  )}
                </div>
                <div className="line-clamp-2 text-[12.5px] leading-relaxed opacity-85">
                  <span>{hit.snippet.pre}</span>
                  {hit.snippet.match && (
                    <mark className="rounded bg-amber-300/70 px-0.5 text-inherit">
                      {hit.snippet.match}
                    </mark>
                  )}
                  <span>{hit.snippet.post}</span>
                </div>
              </button>
            ))
          )}
        </div>
      </div>
    </div>
  );
}
