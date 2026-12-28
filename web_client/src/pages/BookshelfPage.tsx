import { PreferenceConflicts } from '../components/PreferenceConflicts';
import { useAnxTheme } from '../theme/ThemeContext';
import { useEffect, useLayoutEffect, useMemo, useRef, useState } from 'react';
import { useQuery, useQueryClient } from '@tanstack/react-query';
import {
  ArrowDown,
  ArrowUp,
  BookOpen,
  Folder,
  FolderPlus,
  LayoutGrid,
  List,
  Pencil,
  Search,
  SlidersHorizontal,
  Tag,
  Trash2,
  Upload,
  X,
} from 'lucide-react';
import { useLocation, useNavigate } from 'react-router-dom';
import { rememberShelf, shelfPosition } from '../reader/readerReturn';
import { api, requestJson } from '../api/client';
import type { CloudBook, CloudGroup } from '../api/types';
import { coverWidth } from '../components/ShelfAppearance';
import { BookCard, FolderCover, ShelfCover, formatDuration } from '../components/BookCard';
import {
  BookDetail,
  FolderOrder,
  TaxonEditor,
  TagChoice,
  choice,
  pill,
  primary,
  shelfError,
  patchDetails,
  saveOrder,
  type Taxon,
} from '../components/ShelfDialogs';
import {
  hasTags,
  inShelf,
  manualKeys,
  orderedBooks,
  readable,
  root,
  shelfPercent,
  pageLabel,
  shelfStatus,
  shelfHome,
  shelfViews,
  type ShelfView,
  toggleKey,
} from '../utils/shelf';
import { useSharedPreferences } from '../theme/sharedPreferences';

const empty: CloudBook[] = [];
const acceptedBooks = '.epub,.pdf,.mobi,.azw3,.cbz,.fb2,.fb2.zip,.txt';
type ImportItem = { file: File; destination: string; folder: string };
type ImportFailure = ImportItem & { reason: string };
const dragType = 'application/x-anx-book';
const statuses = ['未读', '在读', '已读完', '缺原件'];
const fields: Record<string, string> = {
  lastReadTime: '最近阅读',
  title: '按书名',
  author: '按作者',
  progress: '按进度',
  importTime: '导入时间',
};
export function BookshelfPage() {
  const { prefs: theme, reduceMotion } = useAnxTheme();
  const navigate = useNavigate(),
    client = useQueryClient();
  const { key } = useLocation();
  const [saved] = useState(() => shelfPosition(key));
  const pendingReturn = useRef(saved);
  const shelf = useRef<HTMLDivElement>(null);
  const fileInput = useRef<HTMLInputElement>(null);
  const [trash, setTrash] = useState(false),
    [category, setCategory] = useState<ShelfView | undefined>(
      saved && shelfHome(saved.format),
    ),
    [trashCategory, setTrashCategory] = useState<ShelfView>('all'),
    [query, setQuery] = useState(saved?.query ?? ''),
    [status, setStatus] = useState(saved?.status ?? '');
  const [group, setGroup] = useState(saved?.group ?? ''),
    [tags, setTags] = useState<string[]>(saved?.tags ?? []),
    [more, setMore] = useState(saved?.more ?? false);
  const [failures, setFailures] = useState<ImportFailure[]>([]);
  const [orderDraft, setOrderDraft] = useState<{ folder: CloudGroup; books: CloudBook[] }>();
  const [detail, setDetail] = useState<CloudBook | null>(null),
    [editor, setEditor] = useState<Taxon | null>(null);
  const [selection, setSelection] = useState<string[] | null>(null),
    [message, setMessage] = useState(''),
    [busy, setBusy] = useState(false);
  const [drag, setDrag] = useState(false),
    [limit, setLimit] = useState(saved?.limit ?? 72),
    [target, setTarget] = useState('');
  const booksQuery = useQuery({
    queryKey: ['books', { showTrash: trash }],
    queryFn: () => api.listBooks({ deleted: trash }),
  });
  const groupsQuery = useQuery({ queryKey: ['groups'], queryFn: () => api.listGroups() });
  const tagsQuery = useQuery({ queryKey: ['tags'], queryFn: () => api.listTags() });
  const prefs = useSharedPreferences('shelf');
  // The preference is a starting point, never a remote instruction to switch
  // the shelf someone is browsing. Returning from a reader takes precedence.
  const home = shelfHome(prefs.values.webShelfHome);
  const format = trash ? trashCategory : category ?? home;
  const setFormat = trash ? setTrashCategory : setCategory;
  useEffect(() => {
    if (prefs.checked || prefs.failed) setCategory((current) => current ?? home);
  }, [home, prefs.checked, prefs.failed]);
  const sort = String(prefs.values.sortField ?? 'lastReadTime'),
    asc = prefs.values.sortOrder === 'ascending',
    list = prefs.values.bookshelfListView === true;
  const savePrefs = (patch: Record<string, unknown>) =>
    void prefs.save(patch).catch(() => setMessage('未能保存书架偏好，请检查连接。'));
  const groups = (groupsQuery.data?.groups ?? []).filter((g) => g.groupKey !== root);
  const allTags = tagsQuery.data?.tags ?? [];
  const books = booksQuery.data?.books ?? empty;
  const folder = groups.find((g) => g.groupKey === group);
  const active = folder?.groupKey ?? (group === root ? root : '');
  const manual = manualKeys(folder?.manualOrder);
  const chosen = tags.filter((k) => k === 'none' || allTags.some((t) => t.tagKey === k));
  const filtered = !!(status || chosen.length || query.trim());
  const sorted = useMemo(() => orderedBooks(books, sort, asc), [books, sort, asc]);
  const live = new Set(allTags.map((t) => t.tagKey));
  const matches = sorted.filter(
    (b) =>
      inShelf(b, format) &&
      (!status || (status === '缺原件' ? !b.hasFile : shelfStatus(b) === status)) &&
      hasTags(b, chosen, live) &&
      (b.title + ' ' + b.author).toLowerCase().includes(query.trim().toLowerCase()),
  );
  const members = new Map<string, CloudBook[]>();
  for (const b of matches) {
    const groupBooks = members.get(b.groupKey) ?? [];
    groupBooks.push(b);
    members.set(b.groupKey, groupBooks);
  }
  // Folder buttons are filters. A change of start view must not hide the
  // books already filed away or change the positions of mixed-folder items.
  const inGroup = active ? members.get(active) ?? empty : matches;
  const shown = manual.length ? orderedBooks(inGroup, sort, asc, manual) : inGroup;
  const resume =
    !list &&
    sort === 'lastReadTime' &&
    !asc &&
    !trash &&
    !query &&
    !status &&
    !chosen.length &&
    !active &&
    !selection
      ? sorted.find(
          (b) =>
            readable(b) &&
            (b.format === 'cbz'
              ? shelfStatus(b) === '在读'
              : shelfStatus(b) !== '已读完' && !!(b.lastReadPosition || b.readingPercentage > 0)) &&
            inShelf(b, format),
        )
      : undefined;
  const waiting = booksQuery.isLoading || groupsQuery.isLoading || tagsQuery.isLoading ||
    (!prefs.ready && !prefs.failed);
  useLayoutEffect(() => {
    const saved = pendingReturn.current;
    const container = shelf.current;
    if (!saved || !container || waiting) return;
    const card = Array.from(container.querySelectorAll<HTMLElement>('[data-book]'))
      .find((el) => el.dataset.book === saved.bookKey);
    // A book sorted by recent reading may have moved to the first row.
    // In that case preserve the part of the shelf that was being browsed.
    const top = card && saved.top != null
      ? container.scrollTop + card.getBoundingClientRect().top - saved.top
      : saved.scrollTop;
    container.scrollTop = Math.abs(top - saved.scrollTop) < container.clientHeight ? top : saved.scrollTop;
    pendingReturn.current = undefined;
  }, [waiting]);
  const filterKey = JSON.stringify([trash, group, status, format, query, tags]);
  const lastFilter = useRef(filterKey);
  useEffect(() => {
    if (filterKey === lastFilter.current) return;
    lastFilter.current = filterKey;
    pendingReturn.current = undefined;
    setLimit(72);
    setSelection(null);
    setTarget('');
  }, [filterKey]);
  function clear() {
    setQuery('');
    setStatus('');
    setTags([]);
    setGroup('');
    setMore(false);
    setSelection(null);
  }
  function refresh() {
    for (const key of ['books', 'book', 'groups', 'tags', 'notes', 'statistics'])
      void client.invalidateQueries({ queryKey: [key] });
  }
  function done(msg: string) {
    setMessage(msg);
    setEditor(null);
    setDetail(null);
    refresh();
  }
  async function run(task: () => Promise<string>) {
    if (busy) return;
    setBusy(true);
    setMessage('');
    try {
      setMessage(await task());
    } catch (e) {
      setMessage(shelfError(e));
    } finally {
      setBusy(false);
      refresh();
    }
  }
  function open(b: CloudBook) {
    if (selection) {
      setSelection(toggleKey(selection, b.bookKey));
      return;
    }
    if (!readable(b)) {
      setDetail(b);
      return;
    }
    const container = shelf.current!;
    const card = Array.from(container.querySelectorAll<HTMLElement>('[data-book]'))
      .find((el) => el.dataset.book === b.bookKey)?.getBoundingClientRect();
    const shelfPage = rememberShelf(key, {
      status, format, query, group, tags, more, limit,
      scrollTop: container.scrollTop, bookKey: b.bookKey,
      top: card && card.bottom > 0 && card.top < innerHeight ? card.top : undefined,
    });
    navigate('/read/' + encodeURIComponent(b.bookKey), {
      state: { shelfPage, animateOpen: theme.openBookAnimation && !reduceMotion },
    });
  }
  function change(b: CloudBook) {
    if (
      !b.isDeleted &&
      !window.confirm('将《' + b.title + '》移至最近删除？所有联网设备都会移除这本书，30 天内可恢复。')
    )
      return;
    if (b.isDeleted && !b.hasFile && !window.confirm('缺少原件，只恢复书目、进度和笔记？')) return;
    void run(async () => {
      if (b.isDeleted) {
        await api.restoreBook(b.bookKey, b.deleteHlc);
        return '《' + b.title + '》已恢复到书架。';
      }
      await api.deleteBook(b.bookKey, b.deleteHlc);
      return '《' + b.title + '》已移至最近删除，可在 30 天内恢复。';
    });
  }
  function upload(input: FileList) {
    submitFiles(Array.from(input, (file) => ({ file, destination: active || root, folder: folder?.name ?? '根目录' })));
  }
  function submitFiles(files: ImportItem[], retrying: ImportFailure[] = []) {
    if (!files.length || trash) return;
    void run(async () => {
      let ok = 0,
        skipped = 0,
        deleted = 0,
        repaired = 0;
      const failed: ImportFailure[] = [];
      const imported = new Set<ShelfView>();
      for (const [index, item] of files.entries()) {
        const { file, destination } = item;
        setMessage('正在导入 ' + (index + 1) + ' / ' + files.length + ' · ' + file.name);
        try {
          const result = await api.importBookFile(file, destination);
          if (result.isDeleted) deleted++;
          else if (result.alreadyExists) skipped++;
          else {
            if (books.some((b) => b.bookKey === result.bookKey && !b.hasFile)) repaired++;
            else ok++;
            imported.add(/\.cbz$/i.test(file.name) ? 'comic' : 'book');
          }
        } catch (e) {
          failed.push({ ...item, reason: shelfError(e) });
        }
      }
      // Each selection has its own file handle and destination. Matching by
      // name would remove a different book with the same name.
      const retried = new Set(retrying);
      setFailures((old) => [...old.filter((item) => !retried.has(item)), ...failed]);
      return [
        '已导入 ' + ok + ' 本',
        repaired && '已补齐 ' + repaired + ' 本原件，保留原进度和笔记',
        skipped && '跳过重复 ' + skipped + ' 本',
        deleted && deleted + ' 本仍在最近删除，可从那里恢复',
        failed.length && failed.length + ' 本导入失败',
        format === 'book' && imported.has('comic') && '漫画请在「漫画」中查看',
        format === 'comic' && imported.has('book') && '电子书请在「书籍」中查看',
      ]
        .filter(Boolean)
        .join('，');
    });
  }
  function move(keys: string[], to: string) {
    const selectedKeys = new Set(keys);
    const selected = books.filter((b) => selectedKeys.has(b.bookKey));
    void run(async () => {
      const failed = [];
      for (const book of selected) {
        try {
          await patchDetails(book, to.startsWith('tag_') ? { addTags: [to] } : { groupKey: to });
        } catch {
          failed.push(book.bookKey);
        }
      }
      setSelection(failed.length ? failed : null);
      return (
        '已整理 ' +
        (selected.length - failed.length) +
        ' 本' +
        (failed.length ? '，' + failed.length + ' 本未保存，请核对后重试。' : '。')
      );
    });
  }
  function order(folder: CloudGroup, keys: string[]) {
    void run(async () => {
      await saveOrder(folder, keys);
      return keys.length ? '已保存文件夹顺序。' : '已恢复书架排序。';
    });
  }
  function reorder(from: string, to: string) {
    if (!folder || !from || from === to) return;
    const keys = shown.map((b) => b.bookKey),
      a = keys.indexOf(from),
      b = keys.indexOf(to);
    if (a < 0 || b < 0) return;
    keys.splice(a, 1);
    keys.splice(b, 0, from);
    // A filtered view may contain only one format of a mixed folder.
    // Replace those slots only, preserving every hidden volume and its order.
    const all = orderedBooks(
      books.filter((b) => b.groupKey === folder.groupKey),
      sort,
      asc,
      manual,
    );
    const changed = new Set(keys);
    let next = 0;
    order(
      folder,
      all.map((b) => (changed.has(b.bookKey) ? keys[next++] : b.bookKey)),
    );
  }
  const folderButton = (key: string, name: string, item?: CloudGroup) => {
    const items = members.get(key) ?? [];
    const sequence = manualKeys(item?.manualOrder);
    const preview = sequence.length ? orderedBooks(items, sort, asc, sequence) : items;
    return (
      <button
        key={key}
        className={choice(active === key) + ' max-w-full'}
        aria-pressed={active === key}
        onDragOver={(e) => {
          if (key && e.dataTransfer.types.includes(dragType)) {
            e.preventDefault();
            e.dataTransfer.dropEffect = 'move';
          }
        }}
        onDrop={(e) => {
          const from = e.dataTransfer.getData(dragType);
          if (key && from) {
            e.preventDefault();
            move([from], key);
          }
        }}
        onClick={() => setGroup(key)}
      >
        {item && items.length ? <FolderCover books={preview} display={prefs.values} /> : <Folder size={15} />}
        <span className="truncate">{name}</span> {key ? items.length : matches.length}
      </button>
    );
  };
  return (
    <div
      ref={shelf}
      data-return-loading={waiting || undefined}
      className="h-full overflow-y-auto px-4 pb-8 text-sm sm:px-6"
      onDragOver={(e) => {
        if (e.dataTransfer.types.includes('Files')) {
          e.preventDefault();
          setDrag(!trash);
        }
      }}
      onDragLeave={() => setDrag(false)}
      onDrop={(e) => {
        e.preventDefault();
        setDrag(false);
        upload(e.dataTransfer.files);
      }}
    >
      <header className="flex flex-wrap items-center justify-between gap-2 py-4">
        <h1 className="text-2xl font-semibold">{trash ? '最近删除' : '书架'}</h1>
        <div className="flex items-center gap-2">
          <button
            className={pill}
            onClick={() => {
              clear();
              setMessage('');
              setTrashCategory('all');
              setTrash(!trash);
            }}
          >
            <Trash2 size={16} />
            {trash ? '返回书架' : '最近删除'}
          </button>
          {!trash && (
            <button disabled={busy} className={primary} onClick={() => fileInput.current?.click()}>
              <Upload size={16} />
              导入电子书
            </button>
          )}
          <input
            ref={fileInput}
            className="hidden"
            type="file"
            multiple
            accept={acceptedBooks}
            onChange={(e) => {
              if (e.target.files) upload(e.target.files);
              e.target.value = '';
            }}
          />
        </div>
      </header>
      <PreferenceConflicts group="shelf" fields={prefs.conflicts} />
      <div className="mb-3 flex flex-wrap items-center gap-2">
        <div className={pill + ' min-w-0 flex-1'}>
          <Search size={16} />
          <input
            className="min-w-24 flex-1 bg-transparent outline-none"
            type="search"
            placeholder="搜书名或作者…"
            value={query}
            onChange={(e) => setQuery(e.target.value)}
          />
        </div>
        <button
          className={choice(more || !!status || !!chosen.length)}
          aria-expanded={more}
          onClick={() => setMore(!more)}
        >
          <SlidersHorizontal size={16} />
          筛选与排序
        </button>
        <button
          className={pill}
          title={list ? '切换网格' : '切换列表'}
          onClick={() => savePrefs({ bookshelfListView: !list })}
        >
          {list ? <LayoutGrid size={16} /> : <List size={16} />}
        </button>
      </div>
      <div className="mb-3 flex flex-wrap items-center gap-2">
        {(Object.keys(shelfViews) as ShelfView[]).map((f) => {
          return (
            <button
              key={f}
              aria-pressed={format === f}
              className={choice(format === f)}
              onClick={() => setFormat(f)}
            >
              {shelfViews[f]}
            </button>
          );
        })}
        {!trash && (
          <button className={pill + ' ml-auto'} onClick={() => setSelection(selection ? null : [])}>
            {selection ? '取消整理' : '整理'}
          </button>
        )}
        {filtered && (
          <button className={pill} onClick={clear}>
            清除筛选
          </button>
        )}
      </div>
      {more && (
        <section className="anx-panel mb-3 space-y-3 p-3">
          <div className="flex flex-wrap items-center gap-2">
            <select
              aria-label="排序方式"
              className={pill}
              value={sort}
              onChange={(e) => savePrefs({ sortField: e.target.value })}
            >
              {Object.entries(fields).map(([v, n]) => (
                <option key={v} value={v}>
                  {n}
                </option>
              ))}
            </select>
            <button
              className={pill}
              onClick={() => savePrefs({ sortOrder: asc ? 'descending' : 'ascending' })}
            >
              {asc ? <ArrowUp size={15} /> : <ArrowDown size={15} />}
              {asc ? '升序' : '降序'}
            </button>
            {statuses.map((s) => (
              <button
                key={s}
                className={choice(s === status)}
                aria-pressed={s === status}
                onClick={() => setStatus(status === s ? '' : s)}
              >
                {s}
              </button>
            ))}
          </div>
          <div className="flex flex-wrap items-center gap-2">
            <button
              className={choice(chosen.includes('none'))}
              onClick={() => setTags(chosen.includes('none') ? [] : ['none'])}
            >
              无标签
            </button>
            {allTags.map((t) => (
              <span className="inline-flex max-w-full items-center" key={t.tagKey}>
                <TagChoice
                  tag={t}
                  selected={chosen.includes(t.tagKey)}
                  click={() =>
                    setTags(
                      toggleKey(
                        chosen.filter((k) => k !== 'none'),
                        t.tagKey,
                      ),
                    )
                  }
                />
                {!trash && (
                  <button
                    title={'编辑标签 ' + t.name}
                    className="p-2.5"
                    onClick={() => setEditor({ kind: 'tags', item: t })}
                  >
                    <Pencil size={14} />
                  </button>
                )}
              </span>
            ))}
            {!trash && (
              <button className={pill} onClick={() => setEditor({ kind: 'tags' })}>
                <Tag size={15} />
                新建标签
              </button>
            )}
            {chosen.length > 1 && <small>同时包含所选标签</small>}
          </div>
        </section>
      )}
      {!trash && (
        <div className="mb-4 flex max-h-36 flex-wrap gap-2 overflow-auto">
          {groups.length > 0 && (
            <>
              {folderButton('', '全部文件夹')}
              {folderButton(root, '根目录')}
              {groups.map((g) => folderButton(g.groupKey, g.name, g))}
            </>
          )}
          <button className={pill} onClick={() => setEditor({ kind: 'groups' })}>
            <FolderPlus size={16} />
            新建文件夹
          </button>
          {!more && (
            <button
              className={pill}
              onClick={() => {
                setMore(true);
                setEditor({ kind: 'tags' });
              }}
            >
              <Tag size={15} />
              新建标签
            </button>
          )}
        </div>
      )}
      {selection && (
        <div className="anx-panel sticky top-0 z-10 mb-3 flex flex-wrap items-center gap-2 p-2">
          <button
            className={pill}
            onClick={() => setSelection(selection.length === shown.length ? [] : shown.map((b) => b.bookKey))}
          >
            全选（已选 {selection.length}）
          </button>
          <select
            aria-label="批量整理"
            value={target}
            onChange={(e) => setTarget(e.target.value)}
            className={pill + ' max-w-full'}
          >
            <option value="">移动或加标签</option>
            <option value={root}>移到根目录</option>
            {groups.map((g) => (
              <option key={g.groupKey} value={g.groupKey}>
                移到 {g.name}
              </option>
            ))}
            {allTags.map((t) => (
              <option key={t.tagKey} value={t.tagKey}>
                添加 #{t.name}
              </option>
            ))}
          </select>
          <button
            className={primary}
            disabled={busy || !target || !selection.length}
            onClick={() => move(selection, target)}
          >
            应用
          </button>
        </div>
      )}
      {folder && (
        <div className="mb-3 flex flex-wrap items-center gap-2">
          <button className={pill} onClick={() => setEditor({ kind: 'groups', item: folder })}>
            <Pencil size={15} />
            编辑文件夹
          </button>
          <button
            className={pill}
            disabled={busy || !books.some((b) => b.groupKey === folder.groupKey)}
            onClick={() =>
              setOrderDraft({
                folder,
                books: orderedBooks(
                  books.filter((b) => b.groupKey === folder.groupKey),
                  sort,
                  asc,
                  manual,
                ),
              })
            }
          >
            手动排序
          </button>
          {manual.length > 0 && (
            <button className={pill} onClick={() => order(folder, [])}>
              恢复书架排序
            </button>
          )}
          <small>
            {manual.length > 0 ? '已按手动顺序显示。' : ''}
            {shown.length > 1 ? '拖动或点箭头立即调整当前结果，手动排序可编辑整个文件夹。' : ''}
          </small>
        </div>
      )}
      {message && (
        <div
          role="status"
          className="mb-3 flex items-center justify-between gap-2 rounded-xl bg-[var(--anx-primary-container)] px-3 py-2 [overflow-wrap:anywhere]"
        >
          {message}
          <button aria-label="关闭提示" onClick={() => setMessage('')}>
            <X size={16} />
          </button>
        </div>
      )}
      {!trash && failures.length > 0 && (
        <section className="anx-panel mb-3 space-y-2 p-3" aria-label="导入失败清单">
          <div className="flex flex-wrap items-center gap-2">
            <strong className="min-w-0 flex-1">{failures.length} 本失败</strong>
            <button disabled={busy} className={pill} onClick={() => submitFiles(failures, failures)}>
              重试失败项
            </button>
            <button disabled={busy} aria-label="关闭失败清单" onClick={() => setFailures([])}>
              <X size={16} />
            </button>
          </div>
          <p className="text-xs">重试会放回原文件夹。离开书架或刷新后需要重新选择文件。</p>
          <ol className="max-h-64 list-inside list-decimal overflow-auto text-xs leading-6 [overflow-wrap:anywhere]">
            {failures.map((item, i) => (
              <li key={i} className="border-t border-[var(--anx-outline-variant)] py-2">
                {item.file.name} · {item.folder} · {item.reason}
                <div className="mt-1 flex flex-wrap gap-2">
                  <button disabled={busy} className={pill} aria-label={'重试 ' + item.file.name}
                    onClick={() => submitFiles([item], [item])}>重试这本</button>
                  <label className={pill + ' relative cursor-pointer focus-within:ring-2'}>
                    重新选文件
                    <input type="file" disabled={busy} className="absolute inset-0 w-full cursor-pointer opacity-0"
                      aria-label={'重新选择 ' + item.file.name} accept={acceptedBooks}
                      onChange={(e) => {
                        const file = e.target.files?.[0];
                        if (file) submitFiles([{ ...item, file }], [item]);
                        e.target.value = '';
                      }}
                    />
                  </label>
                </div>
              </li>
            ))}
          </ol>
        </section>
      )}
      {(booksQuery.isError || groupsQuery.isError || tagsQuery.isError) && (
        <button className={pill} onClick={refresh}>
          书架未能完整加载，点击重试
        </button>
      )}
      {!waiting && resume && (
        <section className="anx-panel mb-4 flex items-center gap-4 p-3">
          <div className="h-24 w-16 shrink-0 overflow-hidden rounded-lg">
            <ShelfCover book={resume} small display={prefs.values} />
          </div>
          <div className="min-w-0 flex-1">
            <small className="text-[var(--anx-primary)]">继续阅读</small>
            <h2 className="truncate text-base font-semibold">{resume.title}</h2>
            <p className="line-clamp-3 text-xs opacity-70 [overflow-wrap:anywhere]">
              {pageLabel(resume)}已读 {shelfPercent(resume)}% · {formatDuration(resume.totalReadingSeconds)}
            </p>
          </div>
          <button className={primary} onClick={() => open(resume)}>
            <BookOpen size={16} />
            立即续读
          </button>
        </section>
      )}
      {waiting ? (
        <p>正在读取书架…</p>
      ) : !shown.length && !booksQuery.isError ? (
        <div className="anx-panel p-8 text-center">
          {filtered || active
            ? '没有符合条件的书。'
            : trash
              ? '最近删除为空'
              : format === 'comic'
                ? '还没有漫画，可以导入 CBZ 文件。'
              : format === 'book' && books.length
                ? '还没有电子书。'
              : '把电子书拖到这里，或点击「导入电子书」。'}
          {format !== 'all' && books.some((b) => !inShelf(b, format) && (!active || b.groupKey === active)) && (
            <button type="button" className={pill + ' mt-3 block mx-auto'}
              onClick={() => setFormat('all')}>查看全部类型</button>
          )}
        </div>
      ) : (
        <div
          className={list ? 'space-y-2' : 'grid gap-3 sm:gap-4'}
          style={
            list
              ? undefined
              : { gridTemplateColumns: `repeat(auto-fill,minmax(min(100%,max(6rem,${coverWidth()}px)),1fr))` }
          }
        >
          {shown.slice(0, limit).map((b, i) => (
            <div
              key={b.bookKey}
              onDragOver={(e) => {
                if (!trash && !busy && !selection && e.dataTransfer.types.includes(dragType))
                  e.preventDefault();
              }}
              onDrop={(e) => {
                const from = e.dataTransfer.getData(dragType);
                if (trash || busy || selection || !from || from === b.bookKey) return;
                e.preventDefault();
                if (folder) return reorder(from, b.bookKey);
                const source = shown.find((item) => item.bookKey === from);
                if (source) setEditor({ kind: 'groups', books: [source, b] });
              }}
            >
              <BookCard
                display={prefs.values}
                list={list}
                book={b}
                selected={selection?.includes(b.bookKey)}
                onOpen={open}
                onShowDetail={setDetail}
                onDelete={change}
                onRestore={change}
              />
              {folder && !selection && shown.length > 1 && (
                <div className="flex justify-center gap-3">
                  <button
                    className="p-2.5 disabled:opacity-30"
                    disabled={!i || busy}
                    title="前移"
                    onClick={() => reorder(b.bookKey, shown[i - 1].bookKey)}
                  >
                    <ArrowUp size={16} />
                  </button>
                  <button
                    className="p-2.5 disabled:opacity-30"
                    disabled={i === shown.length - 1 || busy}
                    title="后移"
                    onClick={() => reorder(b.bookKey, shown[i + 1].bookKey)}
                  >
                    <ArrowDown size={16} />
                  </button>
                </div>
              )}
            </div>
          ))}
        </div>
      )}
      {shown.length > limit && (
        <button className={pill + ' mt-4 w-full'} onClick={() => setLimit(limit + 72)}>
          显示更多（还有 {shown.length - limit} 本）
        </button>
      )}
      {drag && (
        <div className="pointer-events-none fixed inset-0 z-50 grid place-items-center bg-black/40">
          <div className="anx-panel p-6">松开导入到{folder?.name ?? '根目录'}</div>
        </div>
      )}
      {orderDraft && (
        <FolderOrder
          {...orderDraft}
          close={() => setOrderDraft(undefined)}
          done={(msg) => {
            setOrderDraft(undefined);
            done(msg);
          }}
        />
      )}
      {detail && (
        <BookDetail
          book={detail}
          books={books}
          groups={groups}
          tags={allTags}
          open={() => open(detail)}
          close={() => setDetail(null)}
          done={done}
        />
      )}
      {editor && (
        <TaxonEditor
          target={editor}
          close={() => setEditor(null)}
          done={(msg) => {
            if (editor.item) clear();
            done(msg);
          }}
        />
      )}
    </div>
  );
}
