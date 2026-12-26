import React, { useMemo, useRef, useState } from 'react';
import { useMutation, useQuery, useQueryClient } from '@tanstack/react-query';
import {
  BookOpen,
  Folder,
  FolderPlus,
  Search,
  Tag,
  Trash2,
  Upload,
  X,
} from 'lucide-react';
import { useNavigate } from 'react-router-dom';
import { api, bookCoverUrl, bookFileUrl } from '../api/client';
import type { CloudBook } from '../api/types';
import { BookCard, formatDuration } from '../components/BookCard';

export function BookshelfPage() {
  const navigate = useNavigate();
  const queryClient = useQueryClient();
  const fileInputRef = useRef<HTMLInputElement>(null);

  const [query, setQuery] = useState('');
  const [sort, setSort] = useState<'recent' | 'title' | 'added' | 'progress'>('recent');
  const [formatTab, setFormatTab] = useState<'all' | 'book' | 'comic'>('all');
  const [selectedGroup, setSelectedGroup] = useState<string>('');
  const [selectedTag, setSelectedTag] = useState<string>('');
  const [showTrash, setShowTrash] = useState(false);
  const [detailBook, setDetailBook] = useState<CloudBook | null>(null);
  const [dragOver, setDragOver] = useState(false);
  const [uploadingCount, setUploadingCount] = useState(0);
  const [bannerMsg, setBannerMsg] = useState<string | null>(null);
  const [creatingGroup, setCreatingGroup] = useState(false);
  const [newGroupName, setNewGroupName] = useState('');

  const booksQuery = useQuery({
    queryKey: ['books', { showTrash, selectedGroup, selectedTag, formatTab, query, sort }],
    queryFn: () =>
      api.listBooks({
        deleted: showTrash,
        groupKey: selectedGroup || undefined,
        tagKey: selectedTag || undefined,
        format: formatTab === 'all' ? undefined : formatTab,
        q: query || undefined,
        sort,
      }),
  });

  const groupsQuery = useQuery({
    queryKey: ['groups'],
    queryFn: () => api.listGroups(),
  });

  const tagsQuery = useQuery({
    queryKey: ['tags'],
    queryFn: () => api.listTags(),
  });

  const deleteMut = useMutation({
    mutationFn: (bookKey: string) => api.deleteBook(bookKey),
    onSuccess: () => void queryClient.invalidateQueries({ queryKey: ['books'] }),
  });

  const restoreMut = useMutation({
    mutationFn: (bookKey: string) => api.restoreBook(bookKey),
    onSuccess: () => void queryClient.invalidateQueries({ queryKey: ['books'] }),
  });

  const createGroupMut = useMutation({
    mutationFn: (name: string) => api.createGroup(name),
    onSuccess: () => {
      setNewGroupName('');
      setCreatingGroup(false);
      void queryClient.invalidateQueries({ queryKey: ['groups'] });
    },
  });

  const patchBookMut = useMutation({
    mutationFn: ({
      bookKey,
      patch,
    }: {
      bookKey: string;
      patch: { title?: string; author?: string; groupKey?: string; rating?: number };
    }) => api.patchBook(bookKey, patch),
    onSuccess: (updated) => {
      setDetailBook(updated);
      void queryClient.invalidateQueries({ queryKey: ['books'] });
    },
  });

  const books = booksQuery.data?.books ?? [];
  const groups = (groupsQuery.data?.groups ?? []).filter((g) => g.groupKey !== 'group:root');
  const tags = tagsQuery.data?.tags ?? [];

  const continueReadingBook = useMemo(() => {
    if (showTrash || query || selectedGroup || selectedTag) return null;
    const readable = new Set(['epub', 'pdf', 'cbz', 'fb2', 'mobi', 'azw3', 'txt']);
    return (
      books.find(
        (b) => !b.isDeleted && b.hasFile && readable.has(b.format.toLowerCase()),
      ) ?? null
    );
  }, [books, showTrash, query, selectedGroup, selectedTag]);

  const handleOpenBook = (book: CloudBook) => {
    if (book.isDeleted) return;
    if (!book.hasFile) {
      setBannerMsg(`《${book.title}》尚未上传原件到云端。`);
      return;
    }
    const fmt = book.format.toLowerCase();
    if (
      fmt === 'epub' ||
      fmt === 'pdf' ||
      fmt === 'cbz' ||
      fmt === 'fb2' ||
      fmt === 'mobi' ||
      fmt === 'azw3' ||
      fmt === 'txt'
    ) {
      navigate(`/read/${encodeURIComponent(book.bookKey)}`);
      return;
    }
    setBannerMsg(`暂不支持网页直接阅读 ${book.format.toUpperCase()} 格式，可点击详情下载原件。`);
    setDetailBook(book);
  };

  const handleUploadFiles = async (files: FileList | File[]) => {
    const arr = Array.from(files);
    if (arr.length === 0) return;
    setUploadingCount(arr.length);
    setBannerMsg(null);
    let ok = 0;
    try {
      for (const file of arr) {
        await api.importBookFile(file, selectedGroup || 'group:root');
        ok++;
      }
      setBannerMsg(`已成功导入 ${ok} 本书到云端书库。`);
      void queryClient.invalidateQueries({ queryKey: ['books'] });
    } catch (err) {
      setBannerMsg(`导入失败：${String(err)}`);
    } finally {
      setUploadingCount(0);
    }
  };

  return (
    <div
      className="flex h-full flex-col overflow-hidden"
      onDragOver={(e) => {
        e.preventDefault();
        setDragOver(true);
      }}
      onDragLeave={() => setDragOver(false)}
      onDrop={(e) => {
        e.preventDefault();
        setDragOver(false);
        if (e.dataTransfer.files?.length) {
          void handleUploadFiles(e.dataTransfer.files);
        }
      }}
    >
      {/* Top App Bar */}
      <header className="flex flex-wrap items-center justify-between gap-3 px-5 pb-3 pt-4">
        <div className="flex items-center gap-3">
          <h1 className="font-semibold text-[24px] tracking-tight">
            {showTrash ? '回收站' : '书架'}
          </h1>
          <div
            className="flex rounded-full p-0.5 text-[13px]"
            style={{ backgroundColor: 'var(--anx-surface-container)' }}
          >
            {(
              [
                ['all', '全部'],
                ['book', '书籍'],
                ['comic', '漫画'],
              ] as const
            ).map(([val, label]) => (
              <button
                key={val}
                type="button"
                onClick={() => setFormatTab(val)}
                className="rounded-full px-3 py-1 font-medium transition-colors"
                style={{
                  backgroundColor:
                    formatTab === val ? 'var(--anx-primary-container)' : 'transparent',
                  color:
                    formatTab === val
                      ? 'var(--anx-on-primary-container)'
                      : 'var(--anx-on-surface-variant)',
                }}
              >
                {label}
              </button>
            ))}
          </div>
        </div>

        <div className="flex flex-wrap items-center gap-2">
          {/* Search box */}
          <div
            className="flex h-10 items-center rounded-full border px-3"
            style={{
              backgroundColor: 'var(--anx-surface-container)',
              borderColor: 'var(--anx-outline-variant)',
            }}
          >
            <Search size={16} style={{ color: 'var(--anx-on-surface-variant)' }} />
            <input
              type="text"
              value={query}
              onChange={(e) => setQuery(e.target.value)}
              placeholder="搜书名或作者…"
              className="w-36 bg-transparent px-2 text-[14px] outline-none sm:w-48"
            />
            {query && (
              <button type="button" onClick={() => setQuery('')}>
                <X size={14} />
              </button>
            )}
          </div>

          {/* Sort selector */}
          <select
            value={sort}
            onChange={(e) => setSort(e.target.value as typeof sort)}
            className="h-10 rounded-full border px-3 text-[13px] outline-none"
            style={{
              backgroundColor: 'var(--anx-surface-container)',
              borderColor: 'var(--anx-outline-variant)',
            }}
          >
            <option value="recent">最近阅读</option>
            <option value="added">最新导入</option>
            <option value="title">按书名</option>
            <option value="progress">按进度</option>
          </select>

          <button
            type="button"
            onClick={() => setShowTrash((v) => !v)}
            className="flex h-10 items-center gap-1.5 rounded-full border px-3.5 text-[13px] font-medium"
            style={{
              backgroundColor: showTrash
                ? 'var(--anx-primary-container)'
                : 'var(--anx-surface-container)',
              borderColor: 'var(--anx-outline-variant)',
              color: showTrash ? 'var(--anx-on-primary-container)' : 'var(--anx-on-surface)',
            }}
          >
            <Trash2 size={15} />
            {showTrash ? '返回书架' : '回收站'}
          </button>

          <button
            type="button"
            onClick={() => fileInputRef.current?.click()}
            disabled={uploadingCount > 0}
            className="flex h-10 items-center gap-1.5 rounded-full px-4 font-medium text-[13.5px]"
            style={{
              backgroundColor: 'var(--anx-primary)',
              color: 'var(--anx-on-primary)',
            }}
          >
            <Upload size={16} />
            {uploadingCount > 0 ? `正在导入 (${uploadingCount})…` : '导入电子书'}
          </button>
          <input
            ref={fileInputRef}
            type="file"
            multiple
            accept=".epub,.pdf,.cbz,.mobi,.fb2,.txt"
            className="hidden"
            onChange={(e) => {
              if (e.target.files) void handleUploadFiles(e.target.files);
              e.target.value = '';
            }}
          />
        </div>
      </header>

      {/* Folder & Tag Filter Strip */}
      <div className="flex flex-wrap items-center gap-2 px-5 pb-3">
        <button
          type="button"
          onClick={() => setSelectedGroup('')}
          className="flex items-center gap-1 rounded-full border px-3 py-1 text-[12.5px] font-medium"
          style={{
            backgroundColor: !selectedGroup
              ? 'var(--anx-primary-container)'
              : 'var(--anx-surface-container)',
            borderColor: 'var(--anx-outline-variant)',
          }}
        >
          <Folder size={13} />
          全部文件夹
        </button>

        {groups.map((g) => (
          <button
            key={g.groupKey}
            type="button"
            onClick={() =>
              setSelectedGroup((prev) => (prev === g.groupKey ? '' : g.groupKey))
            }
            className="flex items-center gap-1 rounded-full border px-3 py-1 text-[12.5px]"
            style={{
              backgroundColor:
                selectedGroup === g.groupKey
                  ? 'var(--anx-primary-container)'
                  : 'var(--anx-surface-container)',
              borderColor: 'var(--anx-outline-variant)',
            }}
          >
            <Folder size={13} />
            {g.name}
          </button>
        ))}

        {creatingGroup ? (
          <form
            className="flex items-center gap-1"
            onSubmit={(e) => {
              e.preventDefault();
              if (newGroupName.trim()) createGroupMut.mutate(newGroupName.trim());
            }}
          >
            <input
              value={newGroupName}
              onChange={(e) => setNewGroupName(e.target.value)}
              placeholder="文件夹名"
              autoFocus
              className="h-7 w-28 rounded-full border px-2.5 text-[12.5px] outline-none"
              style={{
                borderColor: 'var(--anx-primary)',
                backgroundColor: 'var(--anx-surface-container)',
              }}
            />
            <button
              type="submit"
              className="rounded-full px-2.5 py-1 text-[12px]"
              style={{
                backgroundColor: 'var(--anx-primary)',
                color: 'var(--anx-on-primary)',
              }}
            >
              建
            </button>
            <button
              type="button"
              onClick={() => setCreatingGroup(false)}
              className="p-1"
            >
              <X size={13} />
            </button>
          </form>
        ) : (
          <button
            type="button"
            onClick={() => setCreatingGroup(true)}
            className="flex items-center gap-1 rounded-full border border-dashed px-2.5 py-1 text-[12px]"
            style={{
              borderColor: 'var(--anx-outline-variant)',
              color: 'var(--anx-on-surface-variant)',
            }}
          >
            <FolderPlus size={13} />
            新建文件夹
          </button>
        )}

        {tags.length > 0 && (
          <span
            className="mx-1 h-4 w-px"
            style={{ backgroundColor: 'var(--anx-outline-variant)' }}
          />
        )}
        {tags.map((t) => (
          <button
            key={t.tagKey}
            type="button"
            onClick={() => setSelectedTag((prev) => (prev === t.tagKey ? '' : t.tagKey))}
            className="flex items-center gap-1 rounded-full border px-2.5 py-1 text-[12px]"
            style={{
              backgroundColor:
                selectedTag === t.tagKey
                  ? 'var(--anx-primary-container)'
                  : 'transparent',
              borderColor: 'var(--anx-outline-variant)',
            }}
          >
            <Tag size={12} />
            {t.name}
          </button>
        ))}
      </div>

      {bannerMsg && (
        <div
          className="mx-5 mb-3 flex items-center justify-between rounded-xl px-4 py-2 text-[13px]"
          style={{
            backgroundColor: 'var(--anx-primary-container)',
            color: 'var(--anx-on-primary-container)',
          }}
        >
          <span>{bannerMsg}</span>
          <button type="button" onClick={() => setBannerMsg(null)}>
            <X size={15} />
          </button>
        </div>
      )}

      {/* Scrollable Bookshelf Body */}
      <div className="flex-1 overflow-y-auto px-5 pb-8">
        {/* Continue Reading Hero Card (matches device ContinueReadingCard) */}
        {continueReadingBook && (
          <div
            className="anx-panel mb-5 flex flex-col gap-4 p-4 sm:flex-row sm:items-center sm:justify-between"
          >
            <div className="flex items-center gap-4">
              <div
                className="h-24 w-16 shrink-0 overflow-hidden rounded-xl border"
                style={{
                  borderColor: 'var(--anx-outline-variant)',
                  backgroundColor: 'var(--anx-primary-container)',
                }}
              >
                {continueReadingBook.hasCover ? (
                  <img
                    src={bookCoverUrl(continueReadingBook)}
                    alt={continueReadingBook.title}
                    className="h-full w-full object-cover"
                  />
                ) : (
                  <div className="flex h-full items-center justify-center">
                    <BookOpen size={22} style={{ color: 'var(--anx-primary)' }} />
                  </div>
                )}
              </div>
              <div>
                <div
                  className="text-[12px] font-medium"
                  style={{ color: 'var(--anx-primary)' }}
                >
                  继续阅读
                </div>
                <div className="mt-0.5 font-semibold text-[18px]">
                  {continueReadingBook.title}
                </div>
                <div
                  className="mt-1 text-[13px]"
                  style={{ color: 'var(--anx-on-surface-variant)' }}
                >
                  {[
                    continueReadingBook.author,
                    `已读 ${Math.round(continueReadingBook.readingPercentage * 100)}%`,
                    formatDuration(continueReadingBook.totalReadingSeconds),
                    `${continueReadingBook.noteCount} 条笔记`,
                  ]
                    .filter(Boolean)
                    .join(' · ')}
                </div>
              </div>
            </div>
            <button
              type="button"
              onClick={() => handleOpenBook(continueReadingBook)}
              className="flex h-11 shrink-0 items-center justify-center gap-2 rounded-xl px-5 font-medium text-[14px]"
              style={{
                backgroundColor: 'var(--anx-primary)',
                color: 'var(--anx-on-primary)',
              }}
            >
              <BookOpen size={17} />
              立即续读
            </button>
          </div>
        )}

        {/* Book Grid */}
        {booksQuery.isLoading ? (
          <div className="grid grid-cols-2 gap-4 sm:grid-cols-3 md:grid-cols-4 lg:grid-cols-5 xl:grid-cols-6">
            {Array.from({ length: 8 }).map((_, i) => (
              <div
                key={i}
                className="aspect-[3/4.8] animate-pulse rounded-[16px]"
                style={{ backgroundColor: 'var(--anx-surface-container)' }}
              />
            ))}
          </div>
        ) : books.length === 0 ? (
          <div
            className="anx-panel flex flex-col items-center justify-center py-16 text-center"
          >
            <BookOpen size={40} style={{ color: 'var(--anx-primary)' }} />
            <div className="mt-3 font-semibold text-[17px]">
              {showTrash ? '回收站为空' : '云端书架还是空的'}
            </div>
            <p
              className="mt-1 max-w-md text-[13.5px]"
              style={{ color: 'var(--anx-on-surface-variant)' }}
            >
              {showTrash
                ? '软删除的书籍会暂存于此，随时可以一键恢复。'
                : '把 EPUB / PDF / CBZ 文件拖到这里，或点击右上角「导入电子书」，也可以在 VPS 上执行 import 命令零上传导入现有 anx/ 书库。'}
            </p>
          </div>
        ) : (
          <div className="grid grid-cols-2 gap-4 sm:grid-cols-3 md:grid-cols-4 lg:grid-cols-5 xl:grid-cols-6">
            {books.map((book) => (
              <BookCard
                key={book.bookKey}
                book={book}
                onOpen={handleOpenBook}
                onShowDetail={setDetailBook}
                onDelete={(b) => deleteMut.mutate(b.bookKey)}
                onRestore={(b) => restoreMut.mutate(b.bookKey)}
              />
            ))}
          </div>
        )}
      </div>

      {/* Drag & Drop Overlay */}
      {dragOver && (
        <div
          className="pointer-events-none fixed inset-0 z-50 flex items-center justify-center bg-black/40 backdrop-blur-xs"
        >
          <div className="anx-panel px-10 py-8 text-center shadow-2xl">
            <Upload size={36} className="mx-auto" style={{ color: 'var(--anx-primary)' }} />
            <div className="mt-3 font-semibold text-[18px]">松开即可导入到云端书库</div>
          </div>
        </div>
      )}

      {/* Book Detail Drawer / Modal */}
      {detailBook && (
        <BookDetailModal
          book={detailBook}
          groups={groups}
          onClose={() => setDetailBook(null)}
          onOpen={() => {
            const target = detailBook;
            setDetailBook(null);
            handleOpenBook(target);
          }}
          onSave={(patch) => patchBookMut.mutate({ bookKey: detailBook.bookKey, patch })}
        />
      )}
    </div>
  );
}

function BookDetailModal({
  book,
  groups,
  onClose,
  onOpen,
  onSave,
}: {
  book: CloudBook;
  groups: Array<{ groupKey: string; name: string }>;
  onClose: () => void;
  onOpen: () => void;
  onSave: (patch: { title?: string; author?: string; groupKey?: string; rating?: number }) => void;
}) {
  const [title, setTitle] = useState(book.title);
  const [author, setAuthor] = useState(book.author);
  const [groupKey, setGroupKey] = useState(book.groupKey);

  return (
    <div
      className="fixed inset-0 z-50 flex items-center justify-center bg-black/45 p-4 backdrop-blur-xs"
      onClick={onClose}
    >
      <div
        className="anx-panel w-full max-w-lg p-5 shadow-2xl"
        onClick={(e) => e.stopPropagation()}
      >
        <div className="mb-4 flex items-center justify-between">
          <h2 className="font-semibold text-[18px]">书籍详情</h2>
          <button type="button" onClick={onClose} className="p-1">
            <X size={18} />
          </button>
        </div>

        <div className="space-y-3 text-[14px]">
          <div>
            <label className="mb-1 block text-[12px] opacity-75">书名</label>
            <input
              value={title}
              onChange={(e) => setTitle(e.target.value)}
              className="h-10 w-full rounded-xl border px-3 outline-none"
              style={{
                borderColor: 'var(--anx-outline-variant)',
                backgroundColor: 'var(--anx-surface)',
              }}
            />
          </div>
          <div>
            <label className="mb-1 block text-[12px] opacity-75">作者</label>
            <input
              value={author}
              onChange={(e) => setAuthor(e.target.value)}
              className="h-10 w-full rounded-xl border px-3 outline-none"
              style={{
                borderColor: 'var(--anx-outline-variant)',
                backgroundColor: 'var(--anx-surface)',
              }}
            />
          </div>
          <div>
            <label className="mb-1 block text-[12px] opacity-75">所在文件夹</label>
            <select
              value={groupKey}
              onChange={(e) => setGroupKey(e.target.value)}
              className="h-10 w-full rounded-xl border px-3 outline-none"
              style={{
                borderColor: 'var(--anx-outline-variant)',
                backgroundColor: 'var(--anx-surface)',
              }}
            >
              <option value="group:root">根目录</option>
              {groups.map((g) => (
                <option key={g.groupKey} value={g.groupKey}>
                  {g.name}
                </option>
              ))}
            </select>
          </div>
          <div
            className="rounded-xl p-3 text-[12.5px]"
            style={{
              backgroundColor: 'var(--anx-surface)',
              color: 'var(--anx-on-surface-variant)',
            }}
          >
            <div>格式：{book.format.toUpperCase()} · 进度：{Math.round(book.readingPercentage * 100)}%</div>
            <div className="mt-0.5">
              累计阅读：{formatDuration(book.totalReadingSeconds)} · 笔记与想法：{book.noteCount} 条
            </div>
            <div className="mt-0.5 truncate">Book Key：{book.bookKey}</div>
          </div>
        </div>

        <div className="mt-5 flex flex-wrap justify-between gap-2">
          <div className="flex gap-2">
            {book.hasFile && (
              <a
                href={bookFileUrl(book)}
                download
                className="rounded-xl border px-3.5 py-2 text-[13.5px]"
                style={{ borderColor: 'var(--anx-outline-variant)' }}
              >
                下载原件
              </a>
            )}
            {book.format === 'epub' && (
              <button
                type="button"
                onClick={onOpen}
                className="rounded-xl border px-3.5 py-2 text-[13.5px]"
                style={{ borderColor: 'var(--anx-outline-variant)' }}
              >
                打开阅读
              </button>
            )}
          </div>
          <button
            type="button"
            onClick={() => {
              onSave({ title, author, groupKey });
              onClose();
            }}
            className="rounded-xl px-4 py-2 font-medium text-[14px]"
            style={{
              backgroundColor: 'var(--anx-primary)',
              color: 'var(--anx-on-primary)',
            }}
          >
            保存修改
          </button>
        </div>
      </div>
    </div>
  );
}
