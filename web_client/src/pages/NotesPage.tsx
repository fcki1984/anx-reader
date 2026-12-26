import React, { useMemo, useState } from 'react';
import { useMutation, useQuery, useQueryClient } from '@tanstack/react-query';
import {
  AlertTriangle,
  BookOpen,
  Check,
  Copy,
  Download,
  Edit3,
  ExternalLink,
  MessageSquare,
  Scan,
  Search,
  Share2,
  StickyNote,
  Trash2,
  X,
} from 'lucide-react';
import { useNavigate } from 'react-router-dom';
import { api } from '../api/client';
import type { CloudBook, CloudNote } from '../api/types';
import { ExcerptShareModal } from '../components/ExcerptShareModal';
import { decodePdfRegionAnchor, formatLocalDateIso, triggerDownload } from '../reader/locators';
import { HIGHLIGHT_COLORS } from '../reader/readerStyle';
import {
  describeNoteLocation,
  exportNotesAsCsv,
  exportNotesAsJson,
  exportNotesAsMarkdown,
} from '../utils/notesExport';

type NoteFilterType = 'all' | 'highlights' | 'thoughts' | 'regions' | 'bookmarks' | 'conflicts';
type NoteSortOrder = 'updated_desc' | 'created_asc' | 'book';

export function NotesPage() {
  const navigate = useNavigate();
  const queryClient = useQueryClient();

  const [query, setQuery] = useState('');
  const [filterType, setFilterType] = useState<NoteFilterType>('all');
  const [selectedBookKey, setSelectedBookKey] = useState<string>('');
  const [selectedColor, setSelectedColor] = useState<string>('');
  const [selectedTagKey, setSelectedTagKey] = useState<string>('');
  const [sortOrder, setSortOrder] = useState<NoteSortOrder>('updated_desc');

  const [editingNote, setEditingNote] = useState<{
    noteKey: string;
    bookKey: string;
    readerNote: string;
    color: string;
  } | null>(null);
  const [resolvingNote, setResolvingNote] = useState<{
    noteKey: string;
    draft: string;
  } | null>(null);
  const [shareNote, setShareNote] = useState<{
    quote: string;
    bookTitle: string;
    author: string;
    chapter: string;
  } | null>(null);
  const [exportToast, setExportToast] = useState<string | null>(null);

  const notesQuery = useQuery({
    queryKey: ['notes', 'all'],
    queryFn: () => api.listAllNotes({}),
  });

  const booksQuery = useQuery({
    queryKey: ['books', 'lookup'],
    queryFn: () => api.listBooks({}),
  });

  const tagsQuery = useQuery({
    queryKey: ['tags'],
    queryFn: () => api.listTags(),
  });

  const updateNoteMut = useMutation({
    mutationFn: ({
      noteKey,
      bookKey,
      readerNote,
      color,
    }: {
      noteKey: string;
      bookKey: string;
      readerNote: string;
      color: string;
    }) => api.updateNote(noteKey, { bookKey, readerNote, color }),
    onSuccess: () => {
      setEditingNote(null);
      void queryClient.invalidateQueries({ queryKey: ['notes'] });
      void queryClient.invalidateQueries({ queryKey: ['bookNotes'] });
    },
  });

  const resolveConflictMut = useMutation({
    mutationFn: ({ noteKey, readerNote }: { noteKey: string; readerNote: string }) =>
      api.resolveNoteConflict(noteKey, { readerNote }),
    onSuccess: () => {
      setResolvingNote(null);
      void queryClient.invalidateQueries({ queryKey: ['notes'] });
      void queryClient.invalidateQueries({ queryKey: ['bookNotes'] });
      void queryClient.invalidateQueries({ queryKey: ['books'] });
    },
  });

  const deleteNoteMut = useMutation({
    mutationFn: (noteKey: string) => api.deleteNote(noteKey),
    onSuccess: () => {
      void queryClient.invalidateQueries({ queryKey: ['notes'] });
      void queryClient.invalidateQueries({ queryKey: ['bookNotes'] });
    },
  });

  const books = booksQuery.data?.books ?? [];
  const tags = tagsQuery.data?.tags ?? [];
  const allNotes = notesQuery.data?.notes ?? [];

  const bookMap = useMemo(
    () => new Map<string, CloudBook>(books.map((b) => [b.bookKey, b])),
    [books],
  );

  // Per-book note counts for dropdown
  const bookNoteCounts = useMemo(() => {
    const map = new Map<string, number>();
    for (const n of allNotes) {
      map.set(n.bookKey, (map.get(n.bookKey) ?? 0) + 1);
    }
    return map;
  }, [allNotes]);

  const conflictTotal = useMemo(
    () => allNotes.filter((n) => n.hasConflict).length,
    [allNotes],
  );

  // Group replies by parent thoughtId
  const repliesByParent = useMemo(() => {
    const map = new Map<string, CloudNote[]>();
    for (const n of allNotes) {
      if (n.replyTo) {
        const list = map.get(n.replyTo) ?? [];
        list.push(n);
        map.set(n.replyTo, list);
      }
    }
    return map;
  }, [allNotes]);

  const filteredNotes = useMemo(() => {
    const q = query.trim().toLowerCase();
    const list = allNotes.filter((n) => {
      // Hide child replies from top-level unless searching or specifically viewing conflicts
      if (n.replyTo && !q && filterType !== 'conflicts') return false;

      if (selectedBookKey && n.bookKey !== selectedBookKey) return false;

      if (selectedTagKey) {
        const b = bookMap.get(n.bookKey);
        if (!b || !b.tagKeys.includes(selectedTagKey)) return false;
      }

      if (selectedColor) {
        const norm = n.color.replace(/^#/, '').toUpperCase();
        if (norm !== selectedColor.toUpperCase()) return false;
      }

      const isRegion = Boolean(decodePdfRegionAnchor(n.cfi));
      if (filterType === 'all') {
        if (n.type === 'bookmark') return false;
      } else if (filterType === 'highlights') {
        if (n.type === 'bookmark' || n.isThought || isRegion) return false;
      } else if (filterType === 'thoughts') {
        if (!n.isThought && !n.readerNote) return false;
      } else if (filterType === 'regions') {
        if (!isRegion) return false;
      } else if (filterType === 'bookmarks') {
        if (n.type !== 'bookmark') return false;
      } else if (filterType === 'conflicts') {
        if (!n.hasConflict) return false;
      }

      if (q) {
        const title = bookMap.get(n.bookKey)?.title?.toLowerCase() ?? '';
        const match =
          n.content.toLowerCase().includes(q) ||
          (n.readerNote ?? '').toLowerCase().includes(q) ||
          n.chapter.toLowerCase().includes(q) ||
          title.includes(q);
        if (!match) return false;
      }

      return true;
    });

    const sorted = [...list];
    if (sortOrder === 'updated_desc') {
      sorted.sort((a, b) => (b.updateTimeIso || '').localeCompare(a.updateTimeIso || ''));
    } else if (sortOrder === 'created_asc') {
      sorted.sort((a, b) => (a.createTimeIso || '').localeCompare(b.createTimeIso || ''));
    } else {
      sorted.sort((a, b) => {
        const bk = (bookMap.get(a.bookKey)?.title ?? a.bookKey).localeCompare(
          bookMap.get(b.bookKey)?.title ?? b.bookKey,
        );
        if (bk !== 0) return bk;
        return a.cfi.localeCompare(b.cfi);
      });
    }
    return sorted;
  }, [
    allNotes,
    query,
    filterType,
    selectedBookKey,
    selectedColor,
    selectedTagKey,
    sortOrder,
    bookMap,
  ]);

  const showToast = (msg: string) => {
    setExportToast(msg);
    window.setTimeout(() => setExportToast(null), 2600);
  };

  const handleExport = (fmt: 'md' | 'json' | 'csv' | 'copy-md') => {
    const dateStamp = formatLocalDateIso();
    if (fmt === 'md') {
      triggerDownload(
        `anx-notes-${dateStamp}.md`,
        exportNotesAsMarkdown(filteredNotes, bookMap),
        'text/markdown;charset=utf-8',
      );
      showToast(`已导出 ${filteredNotes.length} 条笔记为 Markdown`);
    } else if (fmt === 'json') {
      triggerDownload(
        `anx-notes-${dateStamp}.json`,
        exportNotesAsJson(filteredNotes, bookMap),
        'application/json;charset=utf-8',
      );
      showToast(`已导出 ${filteredNotes.length} 条笔记为 JSON`);
    } else if (fmt === 'csv') {
      triggerDownload(
        `anx-notes-${dateStamp}.csv`,
        exportNotesAsCsv(filteredNotes, bookMap),
        'text/csv;charset=utf-8',
      );
      showToast(`已导出 ${filteredNotes.length} 条笔记为 CSV`);
    } else {
      void navigator.clipboard?.writeText(exportNotesAsMarkdown(filteredNotes, bookMap));
      showToast(`已复制 ${filteredNotes.length} 条笔记（Markdown）`);
    }
  };

  return (
    <div className="flex h-full flex-col overflow-hidden">
      <header className="space-y-3 px-5 pb-3 pt-4">
        <div className="flex flex-wrap items-center justify-between gap-3">
          <div>
            <h1 className="font-semibold text-[24px]">笔记中心</h1>
            <p className="text-[12.5px]" style={{ color: 'var(--anx-on-surface-variant)' }}>
              当前匹配 {filteredNotes.length} 条
              {conflictTotal > 0 ? ` · ${conflictTotal} 条待核对离线冲突` : ''}
            </p>
          </div>

          {/* Export Buttons */}
          <div className="flex flex-wrap items-center gap-1.5">
            <button
              type="button"
              data-testid="notes-export-md"
              disabled={filteredNotes.length === 0}
              onClick={() => handleExport('md')}
              className="flex h-9 items-center gap-1 rounded-full border px-3 text-[12.5px] font-medium disabled:opacity-40"
              style={{
                backgroundColor: 'var(--anx-surface-container)',
                borderColor: 'var(--anx-outline-variant)',
              }}
            >
              <Download size={14} />
              Markdown
            </button>
            <button
              type="button"
              data-testid="notes-export-json"
              disabled={filteredNotes.length === 0}
              onClick={() => handleExport('json')}
              className="flex h-9 items-center gap-1 rounded-full border px-3 text-[12.5px] font-medium disabled:opacity-40"
              style={{
                backgroundColor: 'var(--anx-surface-container)',
                borderColor: 'var(--anx-outline-variant)',
              }}
            >
              <Download size={14} />
              JSON
            </button>
            <button
              type="button"
              data-testid="notes-export-csv"
              disabled={filteredNotes.length === 0}
              onClick={() => handleExport('csv')}
              className="flex h-9 items-center gap-1 rounded-full border px-3 text-[12.5px] font-medium disabled:opacity-40"
              style={{
                backgroundColor: 'var(--anx-surface-container)',
                borderColor: 'var(--anx-outline-variant)',
              }}
            >
              <Download size={14} />
              CSV
            </button>
            <button
              type="button"
              disabled={filteredNotes.length === 0}
              onClick={() => handleExport('copy-md')}
              className="flex h-9 items-center gap-1 rounded-full px-3 text-[12.5px] font-medium disabled:opacity-40"
              style={{
                backgroundColor: 'var(--anx-primary-container)',
                color: 'var(--anx-on-primary-container)',
              }}
              title="复制全部筛选结果为 Markdown"
            >
              <Copy size={14} />
              复制
            </button>
          </div>
        </div>

        {/* Multi-Dimensional Filter Row */}
        <div className="flex flex-wrap items-center gap-2">
          <div
            className="flex h-9 items-center rounded-full border px-3"
            style={{
              backgroundColor: 'var(--anx-surface-container)',
              borderColor: 'var(--anx-outline-variant)',
            }}
          >
            <Search size={14} style={{ color: 'var(--anx-on-surface-variant)' }} />
            <input
              value={query}
              onChange={(e) => setQuery(e.target.value)}
              placeholder="搜索摘录、想法、书名或章节…"
              className="w-44 bg-transparent px-2 text-[13.5px] outline-none sm:w-56"
            />
            {query && (
              <button type="button" onClick={() => setQuery('')} className="opacity-60">
                <X size={13} />
              </button>
            )}
          </div>

          {/* Book Filter */}
          <select
            value={selectedBookKey}
            onChange={(e) => setSelectedBookKey(e.target.value)}
            aria-label="按书籍筛选"
            className="h-9 max-w-52 rounded-full border px-3 text-[13px] outline-none"
            style={{
              backgroundColor: 'var(--anx-surface-container)',
              borderColor: 'var(--anx-outline-variant)',
            }}
          >
            <option value="">全部书籍（{books.length}）</option>
            {books
              .filter((b) => (bookNoteCounts.get(b.bookKey) ?? 0) > 0)
              .map((b) => (
                <option key={b.bookKey} value={b.bookKey}>
                  {b.title}（{bookNoteCounts.get(b.bookKey) ?? 0}）
                </option>
              ))}
          </select>

          {/* Tag Filter */}
          {tags.length > 0 && (
            <select
              value={selectedTagKey}
              onChange={(e) => setSelectedTagKey(e.target.value)}
              aria-label="按标签筛选"
              className="h-9 rounded-full border px-3 text-[13px] outline-none"
              style={{
                backgroundColor: 'var(--anx-surface-container)',
                borderColor: 'var(--anx-outline-variant)',
              }}
            >
              <option value="">全部标签</option>
              {tags.map((t) => (
                <option key={t.tagKey} value={t.tagKey}>
                  #{t.name}
                </option>
              ))}
            </select>
          )}

          {/* Sort Order */}
          <select
            value={sortOrder}
            onChange={(e) => setSortOrder(e.target.value as NoteSortOrder)}
            aria-label="排序方式"
            className="h-9 rounded-full border px-3 text-[13px] outline-none"
            style={{
              backgroundColor: 'var(--anx-surface-container)',
              borderColor: 'var(--anx-outline-variant)',
            }}
          >
            <option value="updated_desc">最近更新</option>
            <option value="created_asc">最早创建</option>
            <option value="book">按书与页序</option>
          </select>

          {/* Color Filter Swatches */}
          <div
            className="flex h-9 items-center gap-1.5 rounded-full border px-2.5"
            style={{
              backgroundColor: 'var(--anx-surface-container)',
              borderColor: 'var(--anx-outline-variant)',
            }}
          >
            <button
              type="button"
              onClick={() => setSelectedColor('')}
              className="rounded-full px-1.5 text-[11.5px] font-medium"
              style={{
                backgroundColor:
                  selectedColor === '' ? 'var(--anx-primary-container)' : 'transparent',
              }}
            >
              全色
            </button>
            {HIGHLIGHT_COLORS.map((c) => (
              <button
                key={c.hex}
                type="button"
                onClick={() =>
                  setSelectedColor((cur) => (cur === c.hex ? '' : c.hex))
                }
                title={c.label}
                className="flex h-5 w-5 items-center justify-center rounded-full border"
                style={{
                  backgroundColor: `#${c.hex}`,
                  borderColor:
                    selectedColor === c.hex ? 'var(--anx-on-surface)' : 'rgba(0,0,0,0.15)',
                }}
              >
                {selectedColor === c.hex && <Check size={11} color="#111" />}
              </button>
            ))}
          </div>
        </div>

        {/* Type Tabs */}
        <div
          className="inline-flex flex-wrap rounded-full p-0.5 text-[12.5px]"
          style={{ backgroundColor: 'var(--anx-surface-container)' }}
        >
          {(
            [
              ['all', '全部笔记'],
              ['highlights', '纯划线'],
              ['thoughts', '含想法'],
              ['regions', 'PDF 区域批注'],
              ['bookmarks', '书签'],
              ['conflicts', `离线冲突${conflictTotal > 0 ? ` (${conflictTotal})` : ''}`],
            ] as const
          ).map(([val, label]) => (
            <button
              key={val}
              type="button"
              data-testid={`notes-filter-${val}`}
              onClick={() => setFilterType(val)}
              className="rounded-full px-3 py-1 font-medium"
              style={{
                backgroundColor:
                  filterType === val ? 'var(--anx-primary-container)' : 'transparent',
                color:
                  filterType === val
                    ? 'var(--anx-on-primary-container)'
                    : 'var(--anx-on-surface-variant)',
              }}
            >
              {label}
            </button>
          ))}
        </div>

        {exportToast && (
          <div
            className="rounded-xl px-3.5 py-2 text-[13px] font-medium"
            style={{
              backgroundColor: 'var(--anx-primary-container)',
              color: 'var(--anx-on-primary-container)',
            }}
          >
            {exportToast}
          </div>
        )}
      </header>

      {/* Notes List */}
      <div className="flex-1 space-y-3 overflow-y-auto px-5 pb-8">
        {filteredNotes.length === 0 ? (
          <div className="anx-panel flex flex-col items-center justify-center py-16 text-center">
            <StickyNote size={36} style={{ color: 'var(--anx-primary)' }} />
            <div className="mt-3 font-semibold text-[16px]">暂无匹配的笔记</div>
            <div className="mt-1 text-[13px] opacity-65">
              试试调整筛选条件，或在 EPUB / PDF 阅读器中划词添加笔记。
            </div>
          </div>
        ) : (
          filteredNotes.map((n) => {
            const book = bookMap.get(n.bookKey);
            const loc = describeNoteLocation(n, book);
            const isRegion = Boolean(decodePdfRegionAnchor(n.cfi));
            const replies = n.thoughtId ? repliesByParent.get(n.thoughtId) ?? [] : [];
            const isEditing = editingNote?.noteKey === n.noteKey;
            const isResolving = resolvingNote?.noteKey === n.noteKey;

            return (
              <div key={n.noteKey} data-testid={`note-card-${n.noteKey}`} className="anx-panel p-4">
                <div className="mb-2 flex flex-wrap items-center justify-between gap-2 text-[12px]">
                  <button
                    type="button"
                    data-testid={`note-jump-${n.noteKey}`}
                    onClick={() =>
                      navigate(
                        `/read/${encodeURIComponent(n.bookKey)}?cfi=${encodeURIComponent(n.cfi)}`,
                      )
                    }
                    className="flex items-center gap-1.5 font-semibold hover:underline"
                    style={{ color: 'var(--anx-primary)' }}
                  >
                    {isRegion ? <Scan size={14} /> : <BookOpen size={14} />}
                    <span>{book?.title ?? n.bookKey}</span>
                    {loc && <span className="opacity-75">· {loc}</span>}
                    <ExternalLink size={12} className="opacity-65" />
                  </button>

                  <div className="flex items-center gap-1">
                    {n.hasConflict && (
                      <button
                        type="button"
                        onClick={() =>
                          setResolvingNote(
                            isResolving
                              ? null
                              : {
                                  noteKey: n.noteKey,
                                  draft: n.readerNote ?? n.conflictHeads?.[0]?.text ?? '',
                                },
                          )
                        }
                        className="mr-1 flex items-center gap-1 rounded-full bg-amber-500/15 px-2.5 py-0.5 font-semibold text-amber-700"
                      >
                        <AlertTriangle size={12} />
                        解决离线冲突
                      </button>
                    )}
                    <span className="mr-1 text-[11px] opacity-55">
                      {n.updateTimeIso?.slice(0, 10)}
                    </span>
                    {n.type !== 'bookmark' && (
                      <>
                        <button
                          type="button"
                          onClick={() =>
                            setEditingNote(
                              isEditing
                                ? null
                                : {
                                    noteKey: n.noteKey,
                                    bookKey: n.bookKey,
                                    readerNote: n.readerNote ?? '',
                                    color: n.color.replace(/^#/, '') || '66CCFF',
                                  },
                            )
                          }
                          className="rounded p-1 opacity-65 hover:opacity-100"
                          title="编辑想法与颜色"
                        >
                          <Edit3 size={14} />
                        </button>
                        <button
                          type="button"
                          onClick={() =>
                            setShareNote({
                              quote: n.content,
                              bookTitle: book?.title ?? n.bookKey,
                              author: book?.author ?? '',
                              chapter: loc || n.chapter,
                            })
                          }
                          className="rounded p-1 opacity-65 hover:opacity-100"
                          title="生成摘录分享卡"
                        >
                          <Share2 size={14} />
                        </button>
                      </>
                    )}
                    <button
                      type="button"
                      onClick={() => deleteNoteMut.mutate(n.noteKey)}
                      className="rounded p-1 opacity-55 hover:text-red-600 hover:opacity-100"
                      title="删除笔记"
                    >
                      <Trash2 size={14} />
                    </button>
                  </div>
                </div>

                {/* Quote Body */}
                <div
                  className="border-l-3 pl-3 text-[14px] leading-relaxed"
                  style={{ borderLeftColor: `#${n.color.replace(/^#/, '') || '66CCFF'}` }}
                >
                  {n.content}
                </div>

                {/* Reader Thought / Inline Edit */}
                {isEditing ? (
                  <div className="mt-3 space-y-2 rounded-xl border p-3" style={{ borderColor: 'var(--anx-outline-variant)' }}>
                    <div className="flex items-center gap-1.5">
                      {HIGHLIGHT_COLORS.map((c) => (
                        <button
                          key={c.hex}
                          type="button"
                          onClick={() => setEditingNote({ ...editingNote, color: c.hex })}
                          className="h-5 w-5 rounded-full border-2"
                          style={{
                            backgroundColor: `#${c.hex}`,
                            borderColor:
                              editingNote.color === c.hex ? 'var(--anx-on-surface)' : 'transparent',
                          }}
                        />
                      ))}
                    </div>
                    <textarea
                      value={editingNote.readerNote}
                      onChange={(e) =>
                        setEditingNote({ ...editingNote, readerNote: e.target.value })
                      }
                      rows={3}
                      className="w-full rounded-lg border p-2 text-[13.5px] outline-none"
                      style={{
                        backgroundColor: 'var(--anx-surface)',
                        borderColor: 'var(--anx-outline-variant)',
                      }}
                    />
                    <div className="flex justify-end gap-2">
                      <button
                        type="button"
                        onClick={() => setEditingNote(null)}
                        className="rounded-lg border px-3 py-1 text-[12.5px]"
                        style={{ borderColor: 'var(--anx-outline-variant)' }}
                      >
                        取消
                      </button>
                      <button
                        type="button"
                        onClick={() => updateNoteMut.mutate(editingNote)}
                        className="rounded-lg px-3 py-1 text-[12.5px] font-medium"
                        style={{
                          backgroundColor: 'var(--anx-primary)',
                          color: 'var(--anx-on-primary)',
                        }}
                      >
                        保存修改
                      </button>
                    </div>
                  </div>
                ) : (
                  n.readerNote && (
                    <div className="mt-2.5 whitespace-pre-wrap text-[14px] font-medium">
                      {n.readerNote}
                    </div>
                  )
                )}

                {/* Inline Offline Conflict Resolution */}
                {isResolving && n.conflictHeads && n.conflictHeads.length > 0 && (
                  <div className="mt-3 space-y-2 rounded-xl border border-amber-500/40 bg-amber-500/8 p-3">
                    <div className="text-[12.5px] font-semibold text-amber-700">
                      检测到 {n.conflictHeads.length} 个离线冲突版本，请选择或合并保存：
                    </div>
                    <div className="space-y-1.5">
                      {n.conflictHeads.map((h) => (
                        <div
                          key={h.hlc}
                          className="flex items-start justify-between gap-2 rounded-lg border p-2 text-[12.5px]"
                          style={{
                            backgroundColor: 'var(--anx-surface)',
                            borderColor: 'var(--anx-outline-variant)',
                          }}
                        >
                          <div className="min-w-0 flex-1">
                            <div className="text-[11px] opacity-60">
                              设备 {h.nodeId} · {new Date(h.wallTimeMs).toLocaleString()}
                            </div>
                            <div className="mt-0.5 whitespace-pre-wrap">
                              {h.text ?? '(已删除)'}
                            </div>
                          </div>
                          <button
                            type="button"
                            onClick={() =>
                              setResolvingNote({
                                noteKey: n.noteKey,
                                draft: h.text ?? '',
                              })
                            }
                            className="shrink-0 rounded-md border px-2 py-0.5 text-[11.5px]"
                            style={{ borderColor: 'var(--anx-outline-variant)' }}
                          >
                            填入
                          </button>
                        </div>
                      ))}
                    </div>
                    <textarea
                      value={resolvingNote.draft}
                      onChange={(e) =>
                        setResolvingNote({ ...resolvingNote, draft: e.target.value })
                      }
                      rows={2}
                      className="w-full rounded-lg border p-2 text-[13px] outline-none"
                      style={{
                        backgroundColor: 'var(--anx-surface)',
                        borderColor: 'var(--anx-outline-variant)',
                      }}
                    />
                    <div className="flex justify-end gap-2">
                      <button
                        type="button"
                        onClick={() => setResolvingNote(null)}
                        className="rounded-lg border px-3 py-1 text-[12px]"
                        style={{ borderColor: 'var(--anx-outline-variant)' }}
                      >
                        取消
                      </button>
                      <button
                        type="button"
                        onClick={() =>
                          resolveConflictMut.mutate({
                            noteKey: n.noteKey,
                            readerNote: resolvingNote.draft,
                          })
                        }
                        className="rounded-lg px-3 py-1 text-[12px] font-medium"
                        style={{
                          backgroundColor: 'var(--anx-primary)',
                          color: 'var(--anx-on-primary)',
                        }}
                      >
                        确认解决冲突
                      </button>
                    </div>
                  </div>
                )}

                {/* Nested Thought Replies (楼中楼) */}
                {replies.length > 0 && (
                  <div
                    className="mt-3 space-y-2 border-l-2 pl-3"
                    style={{ borderColor: 'var(--anx-outline-variant)' }}
                  >
                    <div className="flex items-center gap-1 text-[11.5px] opacity-65">
                      <MessageSquare size={12} />
                      {replies.length} 条楼中楼回复
                    </div>
                    {replies.map((rep) => (
                      <div
                        key={rep.noteKey}
                        className="rounded-lg px-2.5 py-1.5 text-[13px]"
                        style={{ backgroundColor: 'var(--anx-surface)' }}
                      >
                        <div className="whitespace-pre-wrap">{rep.readerNote || rep.content}</div>
                        <div className="mt-0.5 text-[10.5px] opacity-55">
                          {rep.updateTimeIso?.slice(0, 16).replace('T', ' ')}
                        </div>
                      </div>
                    ))}
                  </div>
                )}
              </div>
            );
          })
        )}
      </div>

      {shareNote && (
        <ExcerptShareModal
          quote={shareNote.quote}
          bookTitle={shareNote.bookTitle}
          author={shareNote.author}
          chapter={shareNote.chapter}
          onClose={() => setShareNote(null)}
        />
      )}
    </div>
  );
}
