import React, { useMemo, useState } from 'react';
import { useQuery } from '@tanstack/react-query';
import { AlertTriangle, BookOpen, Search, StickyNote } from 'lucide-react';
import { useNavigate } from 'react-router-dom';
import { api } from '../api/client';

export function NotesPage() {
  const navigate = useNavigate();
  const [query, setQuery] = useState('');
  const [filterMode, setFilterMode] = useState<'all' | 'thoughts' | 'conflicts'>('all');

  const notesQuery = useQuery({
    queryKey: ['notes', query],
    queryFn: () => api.listAllNotes({ q: query || undefined }),
  });

  const booksQuery = useQuery({
    queryKey: ['books', 'lookup'],
    queryFn: () => api.listBooks({}),
  });

  const bookTitleMap = useMemo(() => {
    const map = new Map<string, string>();
    for (const b of booksQuery.data?.books ?? []) {
      map.set(b.bookKey, b.title);
    }
    return map;
  }, [booksQuery.data]);

  const notes = useMemo(() => {
    const list = (notesQuery.data?.notes ?? []).filter((n) => n.type !== 'bookmark');
    if (filterMode === 'thoughts') return list.filter((n) => n.isThought || n.readerNote);
    if (filterMode === 'conflicts') return list.filter((n) => n.hasConflict);
    return list;
  }, [notesQuery.data, filterMode]);

  return (
    <div className="flex h-full flex-col overflow-hidden">
      <header className="flex flex-wrap items-center justify-between gap-3 px-5 pb-3 pt-4">
        <h1 className="font-semibold text-[24px]">笔记与想法</h1>
        <div className="flex flex-wrap items-center gap-2">
          <div
            className="flex h-10 items-center rounded-full border px-3"
            style={{
              backgroundColor: 'var(--anx-surface-container)',
              borderColor: 'var(--anx-outline-variant)',
            }}
          >
            <Search size={15} style={{ color: 'var(--anx-on-surface-variant)' }} />
            <input
              value={query}
              onChange={(e) => setQuery(e.target.value)}
              placeholder="搜索摘录、想法或章节…"
              className="w-44 bg-transparent px-2 text-[14px] outline-none sm:w-56"
            />
          </div>
          <div
            className="flex rounded-full p-0.5 text-[13px]"
            style={{ backgroundColor: 'var(--anx-surface-container)' }}
          >
            {(
              [
                ['all', '全部'],
                ['thoughts', '含想法'],
                ['conflicts', '待核对冲突'],
              ] as const
            ).map(([val, label]) => (
              <button
                key={val}
                type="button"
                onClick={() => setFilterMode(val)}
                className="rounded-full px-3 py-1 font-medium"
                style={{
                  backgroundColor:
                    filterMode === val ? 'var(--anx-primary-container)' : 'transparent',
                  color:
                    filterMode === val
                      ? 'var(--anx-on-primary-container)'
                      : 'var(--anx-on-surface-variant)',
                }}
              >
                {label}
              </button>
            ))}
          </div>
        </div>
      </header>

      <div className="flex-1 space-y-3 overflow-y-auto px-5 pb-8">
        {notes.length === 0 ? (
          <div className="anx-panel flex flex-col items-center justify-center py-16 text-center">
            <StickyNote size={36} style={{ color: 'var(--anx-primary)' }} />
            <div className="mt-3 font-semibold text-[16px]">暂无匹配的笔记</div>
          </div>
        ) : (
          notes.map((n) => (
            <button
              key={n.noteKey}
              type="button"
              onClick={() =>
                navigate(
                  `/read/${encodeURIComponent(n.bookKey)}?cfi=${encodeURIComponent(n.cfi)}`,
                )
              }
              className="anx-panel block w-full p-4 text-left transition-opacity hover:opacity-90"
            >
              <div className="mb-2 flex items-center justify-between text-[12px]">
                <span
                  className="flex items-center gap-1.5 font-medium"
                  style={{ color: 'var(--anx-primary)' }}
                >
                  <BookOpen size={14} />
                  {bookTitleMap.get(n.bookKey) ?? n.bookKey}
                  {n.chapter ? ` · ${n.chapter}` : ''}
                </span>
                {n.hasConflict && (
                  <span className="flex items-center gap-1 font-semibold text-amber-600">
                    <AlertTriangle size={13} />
                    存在离线冲突
                  </span>
                )}
              </div>
              <div
                className="border-l-3 pl-3 text-[14px] leading-relaxed"
                style={{ borderLeftColor: `#${n.color.replace(/^#/, '') || '66CCFF'}` }}
              >
                {n.content}
              </div>
              {n.readerNote && (
                <div className="mt-2.5 whitespace-pre-wrap text-[14px] font-medium">
                  {n.readerNote}
                </div>
              )}
            </button>
          ))
        )}
      </div>
    </div>
  );
}
