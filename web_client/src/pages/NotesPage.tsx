import { notify } from '../components/Notifications';
import { PreferenceConflicts } from '../components/PreferenceConflicts';
import type { ThreadRow } from '../api/threads';
import { ReplyTarget } from '../reader/ReplyTarget';
import { useEffect, useLayoutEffect, useMemo, useRef, useState } from 'react';
import { useQuery, useQueryClient } from '@tanstack/react-query';
import { useLocation, useSearchParams } from 'react-router-dom';
import { notePosition, rememberNotes } from '../reader/readerReturn';
import { BookOpen, Download, Edit3, Search, Share2, SlidersHorizontal, Trash2 } from 'lucide-react';
import { api } from '../api/client';
import type { CloudNote, CloudBook } from '../api/types';
import { useTextDraft } from '../api/useReadingDraft';
import { useSharedPreferences } from '../theme/sharedPreferences';
import { usePendingThoughts } from '../reader/usePendingThoughts';
import { draftVersion } from '../reader/AnnotationDrafts';
import { ThoughtThreadPanel } from '../reader/ThoughtThreadPanel';
import { PdfRegionThumbnail } from '../reader/PdfRegionThumbnail';
import { ReadingMarkdown } from '../components/ReadingMarkdown';
import { ExcerptShareModal } from '../components/ExcerptShareModal';
import { ShelfCover } from '../components/BookCard';
import { NoteConflict } from '../components/NoteConflict';
import { choice, pill, primary, ShelfDialog } from '../components/ShelfDialogs';
import { formatLocalDateIso, isIndependentNote, triggerDownload } from '../reader/locators';
import { bookmarkLabel } from '../reader/bookmarkProgress';
import { HIGHLIGHT_COLORS } from '../reader/readerStyle';
import {
  describeNoteLocation,
  exportNotesAsCsv,
  exportNotesAsJson,
  exportNotesAsMarkdown,
} from '../utils/notesExport';
import { categories, discussionRows, isCategory, sortNotes, type Category } from '../utils/noteList';
import { DeleteSelection, ImportNotes } from '../components/NoteActions';
import { ThoughtReference, PassagePicker, type OpenReference } from '../reader/ThoughtReference';
import { parseReference, type NoteReference } from '../reader/noteReference';
import { useReaderBack } from '../reader/useReaderBack';
import { NotePreview } from '../components/NotePreview';
import { onDemand } from '../components/onDemand';

const EpubSourcePreview = onDemand(
  () => import('../reader/EpubSourcePreview').then((m) => m.EpubSourcePreview),
  '原文参考窗',
);
// Keep the edition shown when an edit or discussion began, even if the
// shelf lookup refreshes while its dialog is still open.
type OpenNote = CloudNote & { edition?: CloudBook };
const empty: CloudNote[] = [];
const normalize = (color: string) => color.replace(/^#/, '').toUpperCase();
export function NotesPage() {
  const client = useQueryClient();
  const [params] = useSearchParams();
  const { key } = useLocation();
  const [saved] = useState(() => notePosition(key));
  const pendingReturn = useRef(saved);
  const list = useRef<HTMLDivElement>(null);
  const [query, setQuery] = useState(saved?.query ?? ''),
    [category, setCategory] = useState<Category>(saved?.category ?? 'all');
  const [bookKey, setBook] = useState(saved?.bookKey ?? params.get('book') ?? ''),
    [byBook, setByBook] = useState(saved?.byBook ?? false);
  const [tag, setTag] = useState(saved?.tag ?? ''),
    [color, setColor] = useState(saved?.color ?? new Set<string>()),
    [filters, setFilters] = useState(saved?.filters ?? false);
  const [edit, setEdit] = useState<OpenNote>(),
    [resolve, setResolve] = useState<OpenNote>(),
    [share, setShare] = useState<CloudNote>();
  const [preview, setPreview] = useState<{ note: CloudNote; book?: CloudBook }>(),
    [thread, setThread] = useState<OpenNote>();
  const [exporting, setExporting] = useState<CloudNote[]>(),
    [deleting, setDeleting] = useState<CloudNote[]>(),
    [importing, setImporting] = useState<number>(),
    [selecting, setSelecting] = useState(false),
    [checked, setChecked] = useState(new Set<string>()),
    [excluded, setExcluded] = useState(new Set<string>()),
    [limit, setLimit] = useState(saved?.limit ?? 40);
  const [draft, setDraft, clear] = useTextDraft(
    edit?.readerNote ?? '',
    'edit',
    edit?.bookKey ?? '',
    edit?.noteKey ?? '',
    String(edit?.serverSeq),
  );
  const prefs = useSharedPreferences('notes');
  const { values } = prefs;
  const layout = String(values.notesLayout ?? 'cards');
  const [recent, setRecent] = useState<boolean | undefined>(saved?.recent);
  const newest =
    recent ??
    (!byBook && !bookKey && values.notesViewSortField == null && values.notesViewSortDirection == null);
  const locked = (field: string) => !prefs.ready || prefs.saving || prefs.conflicts.includes(field);
  const conflicts = prefs.conflicts.filter((f) => f.startsWith('notes'));
  const sort = newest ? 'updated' : String(values.notesViewSortField ?? 'createdTime');
  const desc = newest || values.notesViewSortDirection !== 'asc';
  const save = (patch: Record<string, unknown>) =>
    void prefs.save(patch).catch(() => notify('未能保存笔记偏好，请检查连接。'));
  const notesQuery = useQuery({ queryKey: ['notes', 'all'], queryFn: () => api.listAllNotes({}), refetchOnMount: params.has('thought') ? 'always' : true });
  const booksQuery = useQuery({ queryKey: ['books', 'lookup'], queryFn: () => api.listBooks({}) });
  const tagsQuery = useQuery({ queryKey: ['tags'], queryFn: () => api.listTags() });
  const notes = usePendingThoughts(notesQuery.data?.notes ?? empty);
  const books = useMemo(() => new Map(booksQuery.data?.books.map((b) => [b.bookKey, b])), [booksQuery.data]);
  const openNote = (note: CloudNote): OpenNote => ({ ...note, edition: books.get(note.bookKey) });
  const followed = useRef('');
  const focusThought = params.get('thought');
  useEffect(() => {
    if (!focusThought || followed.current === key || !notesQuery.isSuccess || notesQuery.isFetching || !booksQuery.data) return;
    const floor = notes.find(n => n.bookKey === params.get('book') && n.thoughtId === focusThought && !n.isDeleted);
    if (!floor) return;
    followed.current = key;
    setThread(openNote(floor));
  }, [key, focusThought, notes, notesQuery.isSuccess, notesQuery.isFetching, booksQuery.data]);
  const [source, setSource] = useState<{ book: CloudBook; passage: NoteReference }>();
  const sourceBack = useRef<() => void>(null);
  const closeLayer = useReaderBack(
    source && (() => (sourceBack.current ? sourceBack.current() : setSource(undefined))),
    thread && (() => setThread(undefined)),
  );
  const openSource: OpenReference = (book, passage) => setSource({ book, passage });
  const [picking, setPicking] = useState(false);
  const [editSource, changeEditSource, clearSource] = useTextDraft(
    edit?.referenceJson ?? '',
    'edit-reference',
    edit?.bookKey ?? '',
    draftVersion(edit?.edition),
    edit?.noteKey ?? '',
    String(edit?.serverSeq),
  );
  const editPassage = parseReference(editSource);
  const conflictCount = notes.filter((n) => n.hasConflict).length;
  const colors = useMemo(
    () => [
      ...new Set([
        ...HIGHLIGHT_COLORS.map((c) => c.hex),
        ...notes
          .filter((n) => n.type !== 'bookmark')
          .map((n) => normalize(n.color))
          .filter((c) => /^[\dA-F]{6}$/.test(c)),
      ]),
    ],
    [notes],
  );
  const matched = useMemo(() => {
    const q = query.trim().toLowerCase();
    return sortNotes(
      notes.filter((n) => {
        const book = books.get(n.bookKey);
        return (
          isCategory(n, category) &&
          (n.type === 'bookmark' || !color.size || color.has(normalize(n.color))) &&
          (!tag || book?.tagKeys.includes(tag)) &&
          (!q ||
            [
              n.content,
              n.readerNote,
              n.chapter,
              book?.title,
              book?.author,
              ...(n.conflictHeads ?? []).map((h) => h.text),
            ].some((t) => t?.toLowerCase().includes(q)))
        );
      }),
      books,
      sort,
      desc,
    );
  }, [notes, query, books, sort, desc, color, tag, category]);
  const counts = useMemo(() => {
    const m = new Map<string, number>();
    for (const n of matched) m.set(n.bookKey, (m.get(n.bookKey) ?? 0) + 1);
    return m;
  }, [matched]);
  const filtered = useMemo(
    () => (bookKey ? matched.filter((n) => n.bookKey === bookKey) : matched),
    [matched, bookKey],
  );
  const { rows, positions } = useMemo(() => {
    const positions = new Map<string, ThreadRow>();
    return { rows: discussionRows(filtered, positions), positions };
  }, [filtered]);
  const selection = filtered.filter((n) => checked.has(n.noteKey));
  const exportingNotes = exporting?.filter((n) => !excluded.has(n.noteKey)) ?? [];
  function toggle(keys: Set<string>, key: string) {
    const next = new Set(keys);
    if (!next.delete(key)) next.add(key);
    return next;
  }
  function beginExport(entries: CloudNote[]) {
    setExcluded(new Set());
    setExporting(entries);
  }
  function beginDeletion() {
    if (selection.some((n) => n.pendingId || n.hasConflict)) {
      notify('请先完成或撤销正在修改的笔记，并核对冲突。');
      return;
    }
    const ids = new Set(
      selection.filter((n) => n.thoughtId).map((n) => JSON.stringify([n.bookKey, n.cfi, n.thoughtId])),
    );
    if (
      notes.some(
        (n) => n.replyTo && ids.has(JSON.stringify([n.bookKey, n.cfi, n.replyTo])) && !checked.has(n.noteKey),
      )
    ) {
      notify('选中楼层还有未选的回复。请展开筛选，核对并选中全部关联回复后再删除。');
      return;
    }
    setDeleting(selection);
  }
  useEffect(() => {
    setChecked(new Set());
  }, [query, category, color, tag, bookKey]);
  const limitKey = JSON.stringify([query, category, [...color], tag, bookKey, sort, desc]);
  const lastLimitKey = useRef(limitKey);
  useEffect(() => {
    if (!pendingReturn.current && lastLimitKey.current !== limitKey) setLimit(40);
    lastLimitKey.current = limitKey;
  }, [limitKey]);
  useLayoutEffect(() => {
    const position = pendingReturn.current;
    const container = list.current;
    if (!position || !container || !notesQuery.data || !booksQuery.data || !prefs.ready) return;
    const index = rows.findIndex(({ note }) => note.noteKey === position.noteKey);
    if (index >= limit) {
      setLimit(Math.ceil((index + 1) / 40) * 40);
      return;
    }
    const card = container.querySelectorAll('article[data-note-card]')[index];
    container.scrollTop = card
      ? container.scrollTop + card.getBoundingClientRect().top - position.top
      : position.scrollTop;
    lastLimitKey.current = limitKey;
    pendingReturn.current = undefined;
  }, [rows, limit, limitKey, notesQuery.data, booksQuery.data, prefs.ready]);
  function refresh() {
    for (const key of ['notes', 'bookNotes', 'books', 'statistics'])
      void client.invalidateQueries({ queryKey: [key] });
  }
  function reset() {
    setBook('');
    setTag('');
    setColor(new Set());
    setCategory('all');
    setQuery('');
  }
  async function handleExport(fmt: 'md' | 'json' | 'csv' | 'copy' | 'txt') {
    const entries = sortNotes(
      exportingNotes,
      books,
      String(values.notesExportSortField ?? 'cfi'),
      values.notesExportSortDirection === 'desc',
    );
    const md = () =>
      exportNotesAsMarkdown(entries, books, values.notesExportMergeChapters !== false, fmt === 'txt');
    try {
      if (fmt === 'copy') await navigator.clipboard.writeText(md());
      else
        triggerDownload(
          'anx-notes-' + formatLocalDateIso() + '.' + fmt,
          fmt === 'md' || fmt === 'txt'
            ? md()
            : fmt === 'csv'
              ? exportNotesAsCsv(entries, books)
              : exportNotesAsJson(entries, books),
          (fmt === 'json'
            ? 'application/json'
            : fmt === 'csv'
              ? 'text/csv'
              : fmt === 'txt'
                ? 'text/plain'
                : 'text/markdown') + ';charset=utf-8',
        );
      notify((fmt === 'copy' ? '已复制 ' : '已导出 ') + entries.length + ' 条笔记。');
      setExporting(undefined);
    } catch {
      notify('未能复制或下载，请检查浏览器权限。');
      setExporting(undefined);
    }
  }
  async function update(
    key: string,
    text: string,
    seq: number,
    book: string,
    fileSha256: string | undefined,
    color?: string,
    referenceJson?: string | null,
  ) {
    const original = notes.find((n) => n.noteKey === key);
    if (original && text === (original.readerNote ?? '')) {
      // A color change never replaces text, removes replies or loses sources.
      if ((color && normalize(original.color) !== color) || referenceJson !== undefined)
        await api.updateNote(key, { bookKey: book, fileSha256, color, referenceJson }, seq, notes);
    } else await api.updateNote(key, { bookKey: book, fileSha256, readerNote: text, color, referenceJson }, seq, notes);
    refresh();
  }
  async function remove(key: string, seq: number, entireNote = false) {
    const note = notes.find((n) => n.noteKey === key);
    if (entireNote && (note?.type === 'highlight' || note?.type === 'underline') && note.readerNote?.trim() &&
        !window.confirm('删除整条笔记？标注和附带的手记都会删除。')) return;
    await api.deleteNote(key, seq, notes, entireNote);
    refresh();
  }
  function showPreview(note: CloudNote) {
    setPreview({ note, book: books.get(note.bookKey) });
  }
  const grouped = byBook && bookKey;
  const compact = layout === 'compact';
  const failed = notesQuery.isError || booksQuery.isError || tagsQuery.isError;
  const selected = books.get(bookKey);
  return (
    <div
      ref={list}
      data-return-loading={notesQuery.isLoading || booksQuery.isLoading || (!prefs.ready && !prefs.failed) || undefined}
      className="h-full overflow-y-auto px-4 pb-8 text-sm sm:px-6"
    >
      <header className="space-y-3 py-4">
        <div className="flex flex-wrap items-center justify-between gap-2">
          <h1 className="text-2xl font-semibold">笔记中心</h1>
          <div className="flex flex-wrap gap-2">
            <button
              className={choice(!byBook)}
              onClick={() => {
                setByBook(false);
                setRecent(true);
                setBook('');
              }}
            >
              最近
            </button>
            <button
              className={choice(byBook)}
              onClick={() => {
                setByBook(true);
                setRecent(false);
              }}
            >
              按书
            </button>
            <button
              className={pill}
              disabled={!books.size || notesQuery.data?.latestSeq == null}
              onClick={() => setImporting(notesQuery.data?.latestSeq)}
            >
              导入 JSON
            </button>
            <button
              className={choice(selecting)}
              onClick={() => {
                setSelecting(!selecting);
                setChecked(new Set());
              }}
            >
              {selecting ? '退出多选' : '多选'}
            </button>
            <button
              className={primary}
              disabled={!(selecting ? selection : filtered).length}
              onClick={() => beginExport(selecting ? selection : filtered)}
            >
              <Download size={15} />
              导出
            </button>
          </div>
        </div>
        <div className="flex flex-wrap items-center gap-2">
          <label className={pill + ' min-w-0 flex-1'}>
            <Search size={16} />
            <input
              className="min-w-0 flex-1 bg-transparent outline-none"
              type="search"
              value={query}
              onChange={(e) => setQuery(e.target.value)}
              placeholder="搜索摘录、想法、书名或章节…"
            />
          </label>
          <button className={choice(filters || !!tag || !!color.size)} onClick={() => setFilters(!filters)}>
            <SlidersHorizontal size={16} />
            筛选与排序
          </button>
          {(bookKey || tag || color.size || query || category !== 'all') && (
            <button className={pill} onClick={reset}>
              清除筛选
            </button>
          )}
        </div>
        {filters && (
          <div className="anx-panel flex flex-wrap gap-2 p-3">
            <select
              aria-label="按书籍筛选"
              className={pill + ' max-w-full'}
              value={bookKey}
              onChange={(e) => setBook(e.target.value)}
            >
              <option value="">全部书籍</option>
              {[...books.values()].map((b) => (
                <option key={b.bookKey} value={b.bookKey}>
                  {b.title}（{counts.get(b.bookKey) ?? 0}）
                </option>
              ))}
            </select>
            <select
              aria-label="按标签筛选"
              className={pill + ' max-w-full'}
              value={tag}
              onChange={(e) => setTag(e.target.value)}
            >
              <option value="">全部标签</option>
              {tagsQuery.data?.tags.map((t) => (
                <option key={t.tagKey} value={t.tagKey}>
                  #{t.name}
                </option>
              ))}
            </select>
            <select
              aria-label="排序方式"
              disabled={locked('notesViewSortField')}
              className={pill}
              value={sort}
              onChange={(e) => {
                setRecent(e.target.value === 'updated');
                if (e.target.value !== 'updated') save({ notesViewSortField: e.target.value });
              }}
            >
              <option value="updated">最近更新</option>
              <option value="createdTime">创建时间</option>
              <option value="cfi">按书与页序</option>
            </select>
            {!newest && (
              <button
                className={pill}
                disabled={locked('notesViewSortDirection')}
                onClick={() => save({ notesViewSortDirection: desc ? 'asc' : 'desc' })}
              >
                {desc ? '降序' : '升序'}
              </button>
            )}
            <select
              aria-label="笔记布局"
              disabled={locked('notesLayout')}
              className={pill}
              value={layout}
              onChange={(e) => save({ notesLayout: e.target.value })}
            >
              <option value="cards">卡片</option>
              <option value="compact">紧凑</option>
              <option value="journal">日记</option>
            </select>
            <div className="flex flex-wrap items-center gap-1">
              <button className={choice(!color.size)} onClick={() => setColor(new Set())}>
                全色
              </button>
              {colors.map((c) => (
                <button
                  key={c}
                  title={HIGHLIGHT_COLORS.find((h) => h.hex === c)?.label ?? c}
                  data-testid={'notes-color-' + c}
                  aria-pressed={color.has(c)}
                  className="p-2"
                  onClick={() => setColor(toggle(color, c))}
                >
                  <span
                    className="grid h-6 w-6 place-items-center rounded-full border border-black/20 text-black"
                    style={{ background: '#' + c }}
                  >
                    {color.has(c) ? '✓' : ''}
                  </span>
                </button>
              ))}
            </div>
          </div>
        )}
        <div className="flex flex-wrap gap-1.5">
          {(Object.keys(categories) as Category[]).map((k) => (
            <button
              className={choice(category === k)}
              key={k}
              data-testid={'notes-filter-' + k}
              onClick={() => setCategory(k)}
            >
              {categories[k]}
              {k === 'conflicts' && conflictCount ? ' (' + conflictCount + ')' : ''}
            </button>
          ))}
        </div>
        <p className="text-xs opacity-70">
          {selected && '《' + selected.title + '》 · '}当前匹配 {filtered.length} 条
          {category === 'all' ? ' · 书签单独列出' : ''}
        </p>
        {selecting && (
          <div className="flex flex-wrap items-center gap-2">
            <span>已选 {selection.length} 条</span>
            <button className={pill} onClick={() => setChecked(new Set(filtered.map((n) => n.noteKey)))}>
              全选匹配的 {filtered.length} 条
            </button>
            <button className={pill} onClick={() => setChecked(new Set())}>
              清空选择
            </button>
            <button className={pill} disabled={!selection.length} onClick={beginDeletion}>
              删除选中
            </button>
          </div>
        )}
        <PreferenceConflicts group="notes" fields={prefs.conflicts} />
        {failed && (
          <button
            className={pill}
            onClick={() => {
              refresh();
              void tagsQuery.refetch();
            }}
          >
            未能完整读取笔记，点击重试
          </button>
        )}
      </header>
      <div className={byBook ? 'grid gap-4 min-[900px]:grid-cols-[minmax(240px,32%)_1fr]' : ''}>
        {byBook && (
          <div className={(grouped ? 'hidden min-[900px]:block ' : '') + 'min-w-0 space-y-2'}>
            {[...counts].map(([key, count]) => {
              const b = books.get(key);
              return (
                <button
                  key={key}
                  className={
                    'anx-panel flex w-full items-center gap-3 p-3 text-left ' +
                    (bookKey === key ? 'ring-2 ring-[var(--anx-primary)]' : '')
                  }
                  onClick={() => setBook(key)}
                >
                  {b && (
                    <span className="h-16 w-11 shrink-0 overflow-hidden rounded">
                      <ShelfCover book={b} small />
                    </span>
                  )}
                  <span className="min-w-0">
                    <span className="block truncate font-semibold">{b?.title ?? key}</span>
                    <span className="line-clamp-1 text-xs opacity-70">{b?.author}</span>
                    {count} 条笔记
                  </span>
                </button>
              );
            })}
          </div>
        )}
        <div className={'min-w-0 space-y-3 ' + (byBook && !bookKey ? 'hidden min-[900px]:block' : '')}>
          {grouped && (
            <button className={pill} onClick={() => setBook('')}>
              返回全部书籍
            </button>
          )}
          {rows.slice(0, limit).map(({ note: n, replies }, i) => {
            const book = books.get(n.bookKey);
            const day = new Date(n.updateTimeIso).toLocaleDateString();
            const isEditing = edit?.noteKey === n.noteKey;
            return (
              <div key={n.noteKey}>
                {layout === 'journal' &&
                  (!i || new Date(rows[i - 1].note.updateTimeIso).toLocaleDateString() !== day) && (
                    <h3 className="mb-2 font-semibold">{day}</h3>
                  )}
                <article
                  data-note-card={n.noteKey}
                  data-testid={'note-card-' + n.noteKey}
                  className={
                    '[overflow-wrap:anywhere] ' +
                    (compact ? 'border-b border-[var(--anx-outline-variant)] pb-2' : 'anx-panel p-4')
                  }
                >
                  <div className="mb-2 flex flex-wrap items-center justify-between gap-1">
                    {selecting && replies.length > 0 && (
                      <button
                        className={pill}
                        onClick={() => {
                          const keys = [n, ...replies].map((post) => post.noteKey);
                          const all = keys.every((key) => checked.has(key));
                          const next = new Set(checked);
                          for (const key of keys) all ? next.delete(key) : next.add(key);
                          setChecked(next);
                        }}
                      >
                        选择或取消这组 {replies.length + 1} 条
                      </button>
                    )}
                    <button
                      data-testid={'note-jump-' + n.noteKey}
                      className="flex min-h-10 items-center gap-1.5 text-left text-xs font-medium text-[var(--anx-primary)]"
                      onClick={() => showPreview(n)}
                    >
                      <BookOpen size={15} className="shrink-0" />
                      {book?.title ?? n.bookKey} · {describeNoteLocation(n, book) || '出处预览'}
                      {n.type === 'bookmark' && ' · ' + bookmarkLabel(n.color)}
                    </button>
                    <div className="flex items-center gap-1">
                      <small className="opacity-60">{day}</small>
                      {!n.pendingId && !n.hasConflict && n.type !== 'bookmark' && (
                        <button
                          className="p-2.5"
                          title="编辑想法与颜色"
                          onClick={() => setEdit(isEditing ? undefined : openNote(n))}
                        >
                          <Edit3 size={15} />
                        </button>
                      )}
                      {n.content && (
                        <button className="p-2.5" title="生成摘录分享卡" onClick={() => setShare(n)}>
                          <Share2 size={15} />
                        </button>
                      )}
                      {!n.hasConflict && (!n.pendingId || n.type === 'bookmark') && (
                        <button
                          className="p-2.5"
                          title="删除笔记"
                          onClick={() =>
                            void remove(n.noteKey, n.serverSeq, true).catch((e) => { if (e.message !== '已取消') notify(e.message); })
                          }
                        >
                          <Trash2 size={15} />
                        </button>
                      )}
                    </div>
                  </div>
                  <button
                    className="block w-full border-l-4 pl-3 text-left leading-relaxed"
                    style={{
                      borderColor: n.type === 'bookmark' ? 'var(--anx-primary)' : '#' + normalize(n.color),
                    }}
                    onClick={() => showPreview(n)}
                  >
                    <PdfRegionThumbnail bookKey={n.bookKey} cfi={n.cfi} />
                    <span className={compact ? 'line-clamp-2' : 'whitespace-pre-wrap'}>
                      {n.content || n.chapter || '查看出处'}
                    </span>
                  </button>
                  {isEditing && (
                    <div className="mt-3 space-y-2">
                      <div className="flex gap-2">
                        {HIGHLIGHT_COLORS.map((c) => (
                          <button
                            key={c.hex}
                            title={c.label}
                            className="h-8 w-8 rounded-full text-black"
                            style={{ background: '#' + c.hex }}
                            onClick={() => setEdit({ ...edit, color: c.hex })}
                          >
                            {normalize(edit.color) === c.hex ? '✓' : ''}
                          </button>
                        ))}
                      </div>
                      {editPassage && <ThoughtReference passage={editPassage} onOpen={openSource} />}
                      <div className="flex flex-wrap gap-2">
                        <button className={pill} onClick={() => setPicking(true)}>
                          {editPassage ? '更换出处' : '添加出处'}
                        </button>
                        {editPassage && (
                          <button className={pill} onClick={() => changeEditSource('')}>
                            移除出处
                          </button>
                        )}
                      </div>
                      {picking && (
                        <PassagePicker
                          bookKey={edit.bookKey}
                          cfi={edit.cfi}
                          onClose={() => setPicking(false)}
                          onChoose={(p) => {
                            changeEditSource(JSON.stringify(p));
                            setPicking(false);
                          }}
                        />
                      )}
                      <textarea
                        aria-label="编辑想法"
                        rows={3}
                        className="w-full rounded-xl border p-3"
                        value={draft}
                        onChange={(e) => setDraft(e.target.value)}
                      />
                      <div className="flex justify-end gap-2">
                        <button
                          className={pill}
                          onClick={() => {
                            clear();
                            clearSource();
                            setEdit(undefined);
                          }}
                        >
                          取消
                        </button>
                        <button
                          className={primary}
                          onClick={() =>
                            void update(
                              edit.noteKey,
                              draft,
                              edit.serverSeq,
                              edit.bookKey,
                              edit.edition?.fileSha256 || undefined,
                              normalize(edit.color),
                              editSource === (edit.referenceJson ?? '') ? undefined : editSource || null,
                            )
                              .then(() => {
                                clear();
                                clearSource();
                                setEdit(undefined);
                              })
                              .catch((e) => notify(e.message))
                          }
                        >
                          保存修改
                        </button>
                      </div>
                    </div>
                  )}
                  {[n, ...replies].map((post) => (
                    <div
                      key={post.noteKey}
                      tabIndex={post.isThought ? -1 : undefined}
                      data-thread-note={post.isThought ? post.noteKey : undefined}
                      className={post !== n ? 'mt-2 ml-3 rounded-xl bg-[var(--anx-surface)] p-3' : 'mt-2'}
                    >
                      {selecting && (
                        <label className={pill + ' mr-2'}>
                          <input
                            type="checkbox"
                            data-testid={'select-note-' + post.noteKey}
                            checked={checked.has(post.noteKey)}
                            onChange={() => setChecked(toggle(checked, post.noteKey))}
                          />
                          {post.replyTo ? '选择回复' : post.isThought ? '选择楼层' : '选择笔记'}
                        </label>
                      )}
                      {(!isEditing || post !== n) && parseReference(post.referenceJson) && (
                        <ThoughtReference passage={parseReference(post.referenceJson)!} onOpen={openSource} />
                      )}
                      {post.pendingId && <small className="mr-2">撤销期内</small>}
                      {post.isThought && (
                        <small className="opacity-70">
                          {post.isAiThought ? 'AI' : '我'}
                          {post.replyTo ? ' · 回复 ' + (positions.get(post.noteKey)?.number ?? '') : ''}
                        </small>
                      )}
                      {positions.get(post.noteKey)?.target && (
                        <ReplyTarget list={list} target={positions.get(post.noteKey)!.target!} />
                      )}
                      {post.readerNote && (!isEditing || post !== n) && (
                        <ReadingMarkdown text={post.readerNote} />
                      )}
                      {post.hasConflict && (
                        <button className={pill} onClick={() => setResolve(openNote(post))}>
                          核对冲突版本
                        </button>
                      )}
                    </div>
                  ))}
                  {!n.hasConflict && !n.pendingId && !isEditing && !selecting && n.readerNote?.trim() &&
                    !isIndependentNote(n.cfi) && (n.type === 'highlight' || n.type === 'underline') && (
                      <button
                        className={pill + ' mt-2'}
                        onClick={() => void remove(n.noteKey, n.serverSeq).catch((e) => notify(e.message))}
                      >
                        移除{n.type === 'highlight' ? '高亮' : '划线'}，保留手记为想法
                      </button>
                    )}
                  {n.isThought && (
                    <button className={pill + ' mt-2'} onClick={() => setThread(openNote(n))}>
                      {replies.length ? replies.length + ' 条楼中楼回复 · ' : ''}展开讨论
                    </button>
                  )}
                </article>
              </div>
            );
          })}
          {rows.length > limit && (
            <button className={pill + ' w-full'} onClick={() => setLimit(limit + 40)}>
              显示更多
            </button>
          )}
        </div>
      </div>
      {!rows.length && !failed && (
        <div className="anx-panel p-6 text-center">
          {notesQuery.isLoading ? '正在读取笔记…' : '暂无匹配的笔记'}
        </div>
      )}
      {resolve && <NoteConflict note={resolve} fileSha256={resolve.edition?.fileSha256 || undefined} refresh={refresh} close={() => setResolve(undefined)} />}
      {thread && (
        <div
          role="dialog"
          aria-label="这段的讨论"
          data-reader-discussion
          className="fixed inset-0 z-40 grid place-items-center bg-black/40"
        >
          <div className="anx-panel h-[90dvh] w-[min(96vw,38rem)] overflow-hidden">
            <ThoughtThreadPanel
              bookKey={thread.bookKey}
              focusThought={focusThought ?? undefined}
              version={draftVersion(thread.edition)}
              fileSha256={thread.edition?.fileSha256 || undefined}
              anchorCfi={thread.cfi}
              anchorQuote={thread.content}
              chapterTitle={thread.chapter}
              notes={notes}
              onClose={() => setThread(undefined)}
              onJumpToCfi={() => showPreview(thread)}
              onOpenReference={openSource}
              onUpdateThought={(k, t, s, referenceJson) =>
                update(k, t, s, thread.bookKey, thread.edition?.fileSha256 || undefined, undefined, referenceJson)
              }
              onDeleteThought={remove}
              onResolveConflict={async (k) => {
                const note = notes.find((n) => n.noteKey === k);
                if (note) setResolve({ ...note, edition: thread.edition });
              }}
            />
          </div>
        </div>
      )}
      {source && (
        <EpubSourcePreview
          {...source}
          loadExit={{ label: '返回笔记', leave: () => setSource(undefined) }}
          backRef={sourceBack}
          onBack={closeLayer}
          onClose={() => setSource(undefined)}
        />
      )}
      {preview && (
        <NotePreview
          {...preview}
          close={() => setPreview(undefined)}
          onContinue={() => {
            const { noteKey, bookKey: book, cfi, content } = preview.note;
            const card = Array.from(list.current!.querySelectorAll<HTMLElement>('[data-note-card]')).find(
              (el) => el.dataset.noteCard === noteKey,
            );
            return rememberNotes(key, {
              query,
              category,
              bookKey,
              byBook,
              tag,
              color,
              filters,
              recent,
              limit,
              noteKey,
              top: card?.getBoundingClientRect().top ?? 0,
              scrollTop: list.current!.scrollTop,
              // A page bookmark stores nearby text, not an exact quotation.
              passage: { bookKey: book, cfi, content: preview.note.type === 'bookmark' ? '' : content },
            });
          }}
        />
      )}
      {share && (
        <ExcerptShareModal
          quote={share.content}
          bookTitle={books.get(share.bookKey)?.title ?? share.bookKey}
          author={books.get(share.bookKey)?.author ?? ''}
          chapter={describeNoteLocation(share, books.get(share.bookKey))}
          onClose={() => setShare(undefined)}
        />
      )}
      {importing != null && (
        <ImportNotes
          books={books}
          initial={bookKey}
          latestSeq={importing}
          notes={notes}
          close={() => {
            setImporting(undefined);
            refresh();
          }}
          complete={(message) => {
            setImporting(undefined);
            notify(message);
            refresh();
          }}
        />
      )}
      {deleting && (
        <DeleteSelection
          books={books}
          selected={deleting}
          close={() => {
            setDeleting(undefined);
            refresh();
          }}
          complete={(message) => {
            setDeleting(undefined);
            setSelecting(false);
            setChecked(new Set());
            notify(message);
            refresh();
          }}
        />
      )}
      {exporting && (
        <ShelfDialog
          title={'导出 ' + exportingNotes.length + ' 条笔记'}
          close={() => setExporting(undefined)}
        >
          {conflicts.some((f) => f.startsWith('notesExport')) && (
            <PreferenceConflicts group="notes" fields={conflicts.filter((f) => f.startsWith('notesExport'))} />
          )}
          {exportingNotes.some((n) => n.pendingId) && (
            <p className="mb-3">
              包含当前列表中 {exportingNotes.filter((n) => n.pendingId).length} 条仍在撤销期内的笔记。
            </p>
          )}
          {new Set(exportingNotes.map((n) => n.bookKey)).size > 1 ||
          !books.has(exportingNotes[0]?.bookKey) ? (
            <p className="mb-2">跨书或缺书目的 JSON 仅供归档。请单选一本书导出用于回导的文件。</p>
          ) : (
            exportingNotes.some((n) => n.hasConflict) && (
              <p>包含冲突版本，仅供归档。回导前请先核对冲突并重新导出。</p>
            )
          )}
          {exporting.some((n) => n.isThought) && (
            <details className="mb-3">
              <summary className="cursor-pointer">逐楼选择讨论（已排除 {excluded.size} 条）</summary>
              <div className="max-h-[35dvh] overflow-auto">
                {exporting
                  .filter((n) => n.isThought)
                  .map((n) => (
                    <label key={n.noteKey} className="flex items-start gap-2 py-2 [overflow-wrap:anywhere]">
                      <input
                        type="checkbox"
                        data-testid={'export-floor-' + n.noteKey}
                        checked={!excluded.has(n.noteKey)}
                        onChange={() => setExcluded(toggle(excluded, n.noteKey))}
                      />
                      {n.isAiThought ? 'AI' : '我'}
                      {n.replyTo ? ' · 回复' : ''} · {n.readerNote || n.content}
                    </label>
                  ))}
              </div>
            </details>
          )}
          <div className="flex flex-wrap gap-2">
            <select
              className={pill}
              aria-label="导出排序"
              disabled={locked('notesExportSortField')}
              value={String(values.notesExportSortField ?? 'cfi')}
              onChange={(e) => save({ notesExportSortField: e.target.value })}
            >
              <option value="cfi">按书与页序</option>
              <option value="createdTime">创建时间</option>
            </select>
            <button
              className={pill}
              disabled={locked('notesExportSortDirection')}
              onClick={() =>
                save({
                  notesExportSortDirection: values.notesExportSortDirection === 'desc' ? 'asc' : 'desc',
                })
              }
            >
              {values.notesExportSortDirection === 'desc' ? '降序' : '升序'}
            </button>
            <label className="flex items-center gap-2">
              <input
                type="checkbox"
                disabled={locked('notesExportMergeChapters')}
                checked={values.notesExportMergeChapters !== false}
                onChange={(e) => save({ notesExportMergeChapters: e.target.checked })}
              />
              合并章节标题（Markdown、TXT）
            </label>
          </div>
          <div className="mt-4 flex flex-wrap gap-2">
            {(['md', 'json', 'csv', 'copy', 'txt'] as const).map((fmt, i) => (
              <button
                className={pill}
                key={fmt}
                data-testid={'notes-export-' + fmt}
                disabled={prefs.saving || !exportingNotes.length}
                onClick={() => void handleExport(fmt)}
              >
                {['Markdown', 'JSON', 'CSV', '复制 Markdown', 'TXT'][i]}
              </button>
            ))}
          </div>
        </ShelfDialog>
      )}
    </div>
  );
}
