import { ThoughtPreview } from '../components/ThoughtPreview';
import { notify } from '../components/Notifications';
import { Highlighter, MessageSquare, Trash2, X } from 'lucide-react';
import { useMemo, useState } from 'react';
import { useQueryClient } from '@tanstack/react-query';
import { api } from '../api/client';
import type { CloudBook, CloudNote } from '../api/types';
import { PreferenceConflicts } from '../components/PreferenceConflicts';
import { useSharedPreferences } from '../theme/sharedPreferences';
import { categories, discussionRows, isCategory, sortNotes, type Category } from '../utils/noteList';
import { describeNoteLocation } from '../utils/notesExport';
import { bookmarkLabel, recoverPdfBookmark } from './bookmarkProgress';
import { decodePdfRegionAnchor, extractPdfPageNumber, isIndependentNote } from './locators';
import { PdfOriginalPages } from './PdfOriginalPages';
import { PdfRegionThumbnail } from './PdfRegionThumbnail';
import { useBookNoteScroll } from './readerReturn';
import { ReferenceDialog } from './ReferenceDialog';

const pageSize = 60;
const defaults = { query: '', category: 'all' as Category, bookmarks: true, colors: [] as string[] };
const colorOf = (note: CloudNote) => note.color.replace(/^#/, '').toUpperCase();

// Keep the drawer's filters, loaded rows and offset with this edition while
// reading or editing a thought. Never put the query or excerpt in history.
export function useBookNotesView() {
  const [filter, setFilter] = useState(defaults);
  const [limit, setLimit] = useState(pageSize);
  const { scrollRef, reset } = useBookNoteScroll();
  function change(patch: Partial<typeof defaults>) {
    reset();
    setLimit(pageSize);
    setFilter((previous) => ({ ...previous, ...patch }));
  }
  return { filter, change, limit, more: () => setLimit((n) => n + pageSize), scrollRef };
}

const control =
  'min-w-0 rounded-lg border border-[var(--anx-outline-variant)] bg-[var(--anx-surface)] p-1.5 disabled:opacity-50';

export function BookmarkDeleteButton({ note }: { note: CloudNote }) {
  const client = useQueryClient();
  async function remove() {
    // Use this row's revision, never the reader's current page or CFI.
    const label = [note.chapter, bookmarkLabel(note.color), note.content.slice(0, 100)]
      .filter(Boolean)
      .join(' · ');
    if (!window.confirm('删除这条书签？\n' + label)) return;
    try {
      await api.deleteNote(note.noteKey, note.serverSeq, [note]);
      void client.invalidateQueries({ queryKey: ['bookNotes', note.bookKey] });
    } catch {
      notify('未能删除书签，请重试。');
    }
  }
  return (
    <button type="button" className="shrink-0 p-2" title="删除书签" onClick={remove}>
      <Trash2 size={16} />
    </button>
  );
}

export function BookNotesPanel({
  book,
  notes,
  view,
  onClose,
  onRead,
  onDiscuss,
  pdf,
}: {
  book: CloudBook;
  notes: CloudNote[];
  view: ReturnType<typeof useBookNotesView>;
  onClose?: () => void;
  onRead: (note: CloudNote) => void;
  onDiscuss: (note: CloudNote) => void;
  pdf?: {
    pages: number;
    remove: (note: CloudNote) => Promise<void>;
    recover: (note: CloudNote, fraction: number) => void;
  };
}) {
  const prefs = useSharedPreferences('notes');
  const { filter, change } = view;
  const [previewKey, setPreviewKey] = useState('');
  const locked = (field: string) => !prefs.ready || prefs.saving || prefs.conflicts.includes(field);
  const sort = String(prefs.values.notesViewSortField ?? 'createdTime');
  const desc = prefs.values.notesViewSortDirection !== 'asc';
  const save = (patch: Record<string, unknown>) => {
    change({});
    void prefs.save(patch).catch(() => {});
  };
  const active = useMemo(
    () => notes.filter((n) => !n.isDeleted && n.bookKey === book.bookKey),
    [book.bookKey, notes],
  );
  const colors = useMemo(
    () => [
      ...new Set(
        active
          .filter((n) => n.type !== 'bookmark')
          .map(colorOf)
          .filter((color) => /^[\dA-F]{6}$/.test(color)),
      ),
    ],
    [active],
  );
  const matched = useMemo(() => {
    const q = filter.query.trim().toLowerCase();
    return sortNotes(
      active.filter((n) => {
        if (n.type === 'bookmark' && filter.category === 'all') {
          if (!filter.bookmarks) return false;
        } else if (!isCategory(n, filter.category)) return false;
        if (n.type !== 'bookmark' && filter.colors.length && !filter.colors.includes(colorOf(n)))
          return false;
        return (
          !q ||
          [n.content, n.readerNote, n.chapter, ...(n.conflictHeads ?? []).map((h) => h.text)].some((s) =>
            s?.toLowerCase().includes(q),
          )
        );
      }),
      new Map([[book.bookKey, book]]),
      sort,
      desc,
    );
  }, [active, book, filter, sort, desc]);
  const rows = useMemo(() => discussionRows(matched, active, filter.query), [matched, active, filter.query]);
  const preview = previewKey && active.find((n) => n.noteKey === previewKey);
  const page = preview && pdf ? extractPdfPageNumber(preview.cfi) : null;
  const readable =
    preview && !isIndependentNote(preview.cfi) && (pdf ? page && page <= pdf.pages : !!preview.cfi);

  return (
    <div className="flex h-full min-h-0 flex-col text-[13px]">
      {onClose && (
        <div className="flex items-center justify-between border-b border-[var(--anx-outline-variant)] px-4 py-3">
          <div className="flex items-center gap-2">
            <Highlighter size={18} style={{ color: 'var(--anx-primary)' }} />
            <span className="text-[16px] font-semibold">本书笔记 ({active.length})</span>
          </div>
          <button type="button" aria-label="关闭本书笔记" onClick={onClose}>
            <X size={18} />
          </button>
        </div>
      )}
      <div className="flex max-h-[50%] shrink-0 flex-col gap-2 overflow-y-auto p-3">
        <input
          type="search"
          aria-label="搜索本书笔记"
          placeholder="搜索摘录、想法或章节"
          className={control}
          value={filter.query}
          onChange={(e) => change({ query: e.target.value })}
        />
        <div className="flex flex-wrap gap-1">
          <select
            aria-label="笔记内容"
            className={control}
            value={filter.category}
            onChange={(e) => change({ category: e.target.value as Category })}
          >
            {Object.entries(categories).map(
              ([key, label]) =>
                (pdf || key !== 'regions') && (
                  <option key={key} value={key}>
                    {label}
                  </option>
                ),
            )}
          </select>
          <select
            aria-label="笔记排序"
            className={control}
            value={sort}
            disabled={locked('notesViewSortField')}
            onChange={(e) => save({ notesViewSortField: e.target.value })}
          >
            <option value="createdTime">创建时间</option>
            <option value="cfi">{pdf ? '按页码' : '按章节'}</option>
          </select>
          <button
            className={control}
            disabled={locked('notesViewSortDirection')}
            onClick={() => save({ notesViewSortDirection: desc ? 'asc' : 'desc' })}
          >
            {desc ? '降序' : '升序'}
          </button>
        </div>
        <div className="flex flex-wrap items-center gap-x-3 gap-y-1">
          {filter.category === 'all' && (
            <label className="flex items-center gap-1">
              <input
                type="checkbox"
                checked={filter.bookmarks}
                onChange={(e) => change({ bookmarks: e.target.checked })}
              />
              含书签
            </label>
          )}
          {!pdf && (
            <label className="flex items-center gap-1">
              <input
                type="checkbox"
                checked={prefs.values.showThoughtCounts !== false}
                disabled={locked('showThoughtCounts')}
                onChange={(e) => void prefs.save({ showThoughtCounts: e.target.checked }).catch(() => {})}
              />
              显示想法数
            </label>
          )}
          <span className="ml-auto opacity-70">{matched.length} 条</span>
        </div>
        {filter.category !== 'bookmarks' && (colors.length > 0 || filter.colors.length > 0) && (
          <div className="flex flex-wrap items-center gap-1">
            <button
              type="button"
              className="mr-1 py-1"
              aria-pressed={!filter.colors.length}
              onClick={() => change({ colors: [] })}
            >
              全部颜色
            </button>
            {colors.map((color) => {
              const selected = filter.colors.includes(color);
              return (
                <button
                  type="button"
                  key={color}
                  aria-label={'颜色 #' + color}
                  aria-pressed={selected}
                  className="grid size-8 place-items-center rounded-full aria-pressed:ring-2 aria-pressed:ring-current"
                  onClick={() =>
                    change({
                      colors: selected ? filter.colors.filter((v) => v !== color) : [...filter.colors, color],
                    })
                  }
                >
                  <span
                    className="size-6 rounded-full border border-black/20"
                    style={{ backgroundColor: '#' + color }}
                  />
                </button>
              );
            })}
          </div>
        )}
        <PreferenceConflicts group="notes" fields={prefs.conflicts} />
        {prefs.failed && <p role="alert">笔记偏好暂不可用，请检查网络。</p>}
      </div>
      <div
        ref={view.scrollRef}
        data-testid="book-note-list"
        className="min-h-0 flex-1 space-y-2.5 overflow-y-auto overscroll-contain px-3 pb-3"
      >
        {!matched.length && (
          <div className="p-6 text-center opacity-70">
            {active.length ? (
              <button className={control} onClick={() => change(defaults)}>
                没有匹配的笔记，清除筛选
              </button>
            ) : (
              '选中正文即可划线或记录想法。'
            )}
          </div>
        )}
        {rows.slice(0, view.limit).map(({ note: n, hits, total }) => {
          const p = pdf && extractPdfPageNumber(n.cfi);
          const region = !!pdf && !!decodePdfRegionAnchor(n.cfi);
          const recovered = pdf && recoverPdfBookmark(book, n, pdf.pages);
          const bookmark = n.type === 'bookmark';
          const kind = isIndependentNote(n.cfi)
            ? '独立笔记'
            : bookmark
              ? '书签'
              : region
                ? '区域批注'
                : n.isThought
                  ? '想法'
                  : n.type === 'underline'
                    ? '文本划线'
                    : '文本高亮';
          return (
            <div
              key={n.noteKey}
              data-book-note={n.noteKey}
              className="rounded-xl border p-3"
              style={{
                borderColor: n.hasConflict ? '#d97706' : 'var(--anx-outline-variant)',
                backgroundColor: 'var(--anx-surface)',
              }}
            >
              <div className="flex items-center gap-1">
                <button
                  className="min-w-0 flex-1 truncate text-left text-xs font-semibold text-[var(--anx-primary)]"
                  onClick={() => setPreviewKey(n.noteKey)}
                >
                  {kind}
                  {p ? ' · 第 ' + p + ' 页' : n.chapter ? ' · ' + n.chapter : ''}
                  {bookmark && ' · ' + bookmarkLabel(n.color)}
                </button>
                {!bookmark && sort === 'createdTime' && (
                  <small className="shrink-0 opacity-60">
                    {new Date(n.createTimeIso || n.updateTimeIso).toLocaleDateString()}
                  </small>
                )}
                {!bookmark && (
                  <button className="p-2" title="查看/编辑想法" onClick={() => onDiscuss(n)}>
                    <MessageSquare size={15} />
                  </button>
                )}
                {bookmark ? (
                  <BookmarkDeleteButton note={n} />
                ) : (
                  pdf && !n.isThought && (
                    <button
                      className="p-2"
                      title="删除"
                      disabled={!!n.pendingId}
                      onClick={() => void pdf.remove(n).catch((e) => {
                        if (e?.message !== '已取消') notify('未能删除，请重试。');
                      })}
                    >
                      <Trash2 size={15} />
                    </button>
                  )
                )}
              </div>
              <button onClick={() => n.isThought ? onDiscuss(n) : setPreviewKey(n.noteKey)} className="block w-full text-left">
                {region && <PdfRegionThumbnail bookKey={book.bookKey} cfi={n.cfi} />}
                <span
                  className="line-clamp-3 border-l-3 pl-2 leading-relaxed"
                  style={{
                    borderLeftColor: bookmark ? 'var(--anx-primary)' : '#' + (colorOf(n) || '66CCFF'),
                  }}
                >
                  {n.content}
                </span>
                {!n.isThought && n.readerNote && (
                  <span className="mt-1.5 line-clamp-3 whitespace-pre-wrap font-medium">{n.readerNote}</span>
                )}
                {n.hasConflict && <span className="text-amber-600">存在冲突</span>}
              </button>
              {n.isThought && (
                <ThoughtPreview note={n} hits={hits} total={total} query={filter.query} open={onDiscuss}/>
              )}
              {pdf && recovered !== undefined && (
                <button
                  className="mt-1 p-1 text-xs text-[var(--anx-primary)]"
                  onClick={() => pdf.recover(n, recovered)}
                >
                  按原页恢复书签进度为 {bookmarkLabel(String(recovered))}
                </button>
              )}
            </div>
          );
        })}
        {rows.length > view.limit && (
          <button className={control} onClick={view.more}>
            加载更多笔记
          </button>
        )}
      </div>
      {preview && (
        <ReferenceDialog title="笔记预览" onClose={() => setPreviewKey('')}>
          <div className="min-h-0 overflow-y-auto whitespace-pre-wrap break-words py-3">
            <p className="mb-2 opacity-70">
              {isIndependentNote(preview.cfi) ? '独立笔记' : describeNoteLocation(preview, book)}
              {' · '}
              {new Date(preview.createTimeIso || preview.updateTimeIso).toLocaleString()}
            </p>
            {pdf && <PdfRegionThumbnail bookKey={book.bookKey} cfi={preview.cfi} />}
            {preview.content && <blockquote className="border-l-2 pl-3">{preview.content}</blockquote>}
            {preview.readerNote && <p className="mt-3">{preview.readerNote}</p>}
          </div>
          <div className="flex flex-wrap justify-end gap-3">
            {pdf && readable && (
              <PdfOriginalPages bookKey={book.bookKey} sha={book.fileSha256} locator={preview.cfi}
                content={preview.content} onRead={(cfi) => {
                  setPreviewKey('');
                  onRead({ ...preview, cfi });
                }} />
            )}
            {preview.type !== 'bookmark' && (
              <button className={control} onClick={() => onDiscuss(preview)}>
                查看/编辑想法
              </button>
            )}
            {readable && (
              <button
                className={control}
                onClick={() => {
                  setPreviewKey('');
                  onRead(preview);
                }}
              >
                从此处阅读
              </button>
            )}
          </div>
        </ReferenceDialog>
      )}
    </div>
  );
}
