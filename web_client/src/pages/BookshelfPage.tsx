import { useMedia } from '../theme/useMedia';
import { ReadingAlert } from '../components/ReadingSyncStatus';
import { GlobalSearchModal, useSearchShortcut } from '../components/GlobalSearchModal';
import { PreferenceConflicts } from '../components/PreferenceConflicts';
import { useAnxTheme } from '../theme/ThemeContext';
import { useEffect, useLayoutEffect, useMemo, useRef, useState } from 'react';
import { useQuery, useQueryClient } from '@tanstack/react-query';
import {
  ArrowDown,
  ArrowUp,
  BookOpen,
  ArrowLeft,
  ArrowRight,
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
import { notify } from '../components/Notifications';
import { useShelfImport } from '../components/ShelfImport';
import { TrashActions, type TrashSelection } from '../components/TrashActions';
import { api } from '../api/client';
import type { CloudBook, CloudGroup } from '../api/types';
import { coverWidth } from '../components/ShelfAppearance';
import { BookCard, FolderCover, ShelfCover, formatDuration } from '../components/BookCard';
import {
  BookDetail,
  ShelfDialog,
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
  folderKeys,
  lastReadTime,
  shelfCells,
  shelfFolders,
  orderedBooks,
  reorderSlots,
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
  const narrow = useMedia('(max-width: 600px)');
  const { prefs: theme, reduceMotion } = useAnxTheme();
  const navigate = useNavigate(),
    client = useQueryClient();
  const { key, state } = useLocation();
  const [saved] = useState(() => shelfPosition(key));
  const pendingReturn = useRef(saved);
  const shelf = useRef<HTMLDivElement>(null);
  const filterInput = useRef<HTMLInputElement>(null);
  const [libraryOpen, setLibraryOpen] = useState(false);
  const [trashAction, setTrashAction] = useState<TrashSelection>();
  const rootScroll = useRef(saved?.rootScroll ?? 0);
  const lastLocation = useRef(key);
  const pendingScroll = useRef<number | null>(null);
  const [trash, setTrash] = useState(false),
    [category, setCategory] = useState<ShelfView | undefined>(saved && shelfHome(saved.format)),
    [trashCategory, setTrashCategory] = useState<ShelfView>('book'),
    [query, setQuery] = useState(saved?.query ?? ''),
    [status, setStatus] = useState(saved?.status ?? '');
  const [group, setGroup] = useState(saved?.group ?? ''),
    [tags, setTags] = useState<string[]>(saved?.tags ?? []),
    [more, setMore] = useState(saved?.more ?? false);

  const [orderDraft, setOrderDraft] = useState<{
    folder: CloudGroup;
    books: CloudBook[];
    view: ShelfView;
    manual: boolean;
  }>();
  const [menu, setMenu] = useState<CloudBook>();
  const [manageTags, setManageTags] = useState(false);
  const [detail, setDetail] = useState<CloudBook | null>(null),
    [editor, setEditor] = useState<Taxon | null>(null);
  const [selection, setSelection] = useState<CloudBook[] | null>(null),
    [busy, setBusy] = useState(false);
  const [drag, setDrag] = useState(''),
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
  const format = trash ? trashCategory : (category ?? home);
  const setFormat = trash ? setTrashCategory : setCategory;
  useEffect(() => {
    if (prefs.checked || prefs.failed) setCategory((current) => current ?? home);
  }, [home, prefs.checked, prefs.failed]);
  const sort = String(prefs.values.sortField ?? 'lastReadTime'),
    asc = prefs.values.sortOrder === 'ascending',
    list = prefs.values.bookshelfListView === true;
  const savePrefs = (patch: Record<string, unknown>) =>
    void prefs.save(patch).catch(() => notify('未能保存书架偏好，请检查连接。'));
  const allTags = tagsQuery.data?.tags ?? [];
  const books = booksQuery.data?.books ?? empty;
  const sorted = useMemo(() => orderedBooks(books.filter((b) => inShelf(b, format)), sort, asc),
    [books, format, sort, asc]);
  const { visible: groups, unassigned } = useMemo(() =>
    shelfFolders(groupsQuery.data?.groups ?? [], books, format), [groupsQuery.data, books, format]);
  const folder = groups.find((g) => g.groupKey === group);
  const active = folder?.groupKey ?? '';
  useEffect(() => {
    if (group && !folder && groupsQuery.isSuccess && !groupsQuery.isFetching && booksQuery.isSuccess && !booksQuery.isFetching) setGroup('');
  }, [group, folder, groupsQuery.isSuccess, groupsQuery.isFetching, booksQuery.isSuccess, booksQuery.isFetching]);
  const imports = useShelfImport(
    format,
    active || root,
    folder?.name ?? '根目录',
    books,
    busy || trash || (!!group && !folder) || groupsQuery.isError || groupsQuery.isLoading || booksQuery.isLoading || booksQuery.isError,
    folder?.createTimeIso,
  );
  const chosen = tags.filter((k) => k === 'none' || allTags.some((t) => t.tagKey === k));
  const filtered = !!(status || chosen.length || query.trim());
  const live = new Set(allTags.map((t) => t.tagKey));
  const members = useMemo(() => {
    const byFolder = new Map<string, CloudBook[]>();
    for (const book of sorted) {
      if (book.groupKey === root || book.isDeleted) continue;
      const items = byFolder.get(book.groupKey) ?? [];
      items.push(book);
      byFolder.set(book.groupKey, items);
    }
    return byFolder;
  }, [sorted]);
  const defaultOrder = members.get(active) ?? empty;
  const manual = folder ? folderKeys(folder, format, defaultOrder) : [];
  const shelfOrder = manual.length ? orderedBooks(defaultOrder, sort, asc, manual) : defaultOrder;
  const shown = (active ? shelfOrder : sorted).filter(
    (b) =>
      (!status || (status === '缺原件' ? !b.hasFile : shelfStatus(b) === status)) &&
      hasTags(b, chosen, live) &&
      (b.title + ' ' + b.author).toLowerCase().includes(query.trim().toLowerCase()),
  );
  const folded = !active && !trash && !filtered && !selection;
  const cells = folded ? shelfCells(shown, groups) : shown;
  const selected = new Set(selection?.map((b) => b.bookKey));
  const allSelected = shown.length > 0 && shown.every((b) => selected.has(b.bookKey));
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
            lastReadTime(b) !== null &&
            shelfStatus(b) !== '已读完',
        )
      : undefined;
  const waiting =
    booksQuery.isLoading || groupsQuery.isLoading || tagsQuery.isLoading || (!prefs.ready && !prefs.failed);
  useLayoutEffect(() => {
    const saved = pendingReturn.current;
    const container = shelf.current;
    if (!saved || !container || waiting) return;
    const card = Array.from(container.querySelectorAll<HTMLElement>('[data-book]')).find(
      (el) => el.dataset.book === saved.bookKey,
    );
    // A book sorted by recent reading may have moved to the first row.
    // In that case preserve the part of the shelf that was being browsed.
    const top =
      card && saved.top != null
        ? container.scrollTop + card.getBoundingClientRect().top - saved.top
        : saved.scrollTop;
    container.scrollTop = Math.abs(top - saved.scrollTop) < container.clientHeight ? top : saved.scrollTop;
    pendingReturn.current = undefined;
  }, [waiting]);
  // Folder navigation participates in browser history. The actual contents,
  // query and parent scroll position stay in the library-scoped return cache.
  useLayoutEffect(() => {
    if (lastLocation.current === key) return;
    lastLocation.current = key;
    const position =
      shelfPosition(key) ??
      (typeof state?.shelfFolder === 'string' ? shelfPosition(state.shelfFolder) : undefined);
    if (!position) return;
    setGroup(position.group);
    setCategory(shelfHome(position.format));
    setQuery(position.query);
    setTags(position.tags);
    setStatus(position.status);
    setMore(position.more);
    setLimit(position.limit);
    lastFilter.current = JSON.stringify([
      false,
      position.group,
      position.status,
      shelfHome(position.format),
      position.query,
      position.tags,
    ]);
    setTrash(false);
    setSelection(null);
    pendingScroll.current = position.scrollTop;
    rootScroll.current = position.rootScroll ?? position.scrollTop;
  }, [key]);
  useLayoutEffect(() => {
    if (pendingScroll.current != null && shelf.current && !waiting) {
      shelf.current.scrollTop = pendingScroll.current;
      pendingScroll.current = null;
    }
  }, [group, waiting]);
  function enterFolder(next: CloudGroup) {
    if (active) {
      pendingScroll.current = 0;
      setGroup(next.groupKey);
      setMore(false);
      return;
    }
    rootScroll.current = shelf.current?.scrollTop ?? 0;
    rememberShelf(key, {
      status,
      format,
      query,
      group: '',
      tags,
      more: false,
      limit,
      scrollTop: rootScroll.current,
      bookKey: '',
    });
    const shelfFolder = rememberShelf(key + '.folder', {
      status: '',
      format,
      query: '',
      group: next.groupKey,
      tags: [],
      more: false,
      limit: 72,
      scrollTop: 0,
      rootScroll: rootScroll.current,
      bookKey: '',
    });
    navigate('/', { state: { shelfFolder } });
  }
  function leaveFolder() {
    rememberShelf(key, {
      status,
      format,
      query,
      group,
      tags,
      more: false,
      limit,
      rootScroll: rootScroll.current,
      scrollTop: shelf.current?.scrollTop ?? 0,
      bookKey: '',
    });
    if (state?.shelfFolder) navigate(-1);
    else {
      pendingScroll.current = rootScroll.current;
      setGroup('');
    }
  }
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
    setMore(false);
    setSelection(null);
  }
  function refresh() {
    for (const key of ['books', 'book', 'groups', 'tags', 'notes', 'statistics'])
      void client.invalidateQueries({ queryKey: [key] });
  }
  function done(msg: string) {
    notify(msg);
    setEditor(null);
    setDetail(null);
    refresh();
  }
  async function run(task: () => Promise<string>) {
    if (busy) return;
    setBusy(true);
    try {
      notify(await task());
    } catch (e) {
      notify(shelfError(e));
    } finally {
      setBusy(false);
      refresh();
    }
  }
  useSearchShortcut(() => {
    if (trash) {
      filterInput.current?.focus();
      filterInput.current?.select();
    } else setLibraryOpen(true);
  });
  function rememberPosition(bookKey = '') {
    const container = shelf.current!;
    const card = bookKey ? Array.from(container.querySelectorAll<HTMLElement>('[data-book]'))
      .find((el) => el.dataset.book === bookKey)
      ?.getBoundingClientRect() : undefined;
    return rememberShelf(key, {
      status, format, query, group, tags, more, limit,
      scrollTop: container.scrollTop,
      rootScroll: rootScroll.current,
      bookKey,
      top: card && card.bottom > 0 && card.top < innerHeight ? card.top : undefined,
    });
  }
  function open(b: CloudBook) {
    if (selection) {
      setSelection(
        selected.has(b.bookKey) ? selection.filter((item) => item.bookKey !== b.bookKey) : [...selection, b],
      );
      return;
    }
    if (!readable(b)) {
      setDetail(b);
      return;
    }
    const shelfPage = rememberPosition(b.bookKey);
    navigate('/read/' + encodeURIComponent(b.bookKey), {
      state: { shelfPage, animateOpen: theme.openBookAnimation && !reduceMotion },
    });
  }
  function move(keys: string[], to: string) {
    const selectedKeys = new Set(keys);
    const selected = sorted.filter((b) => selectedKeys.has(b.bookKey));
    if (selected.length !== selectedKeys.size ||
        (to !== root && !groups.some((g) => g.groupKey === to) && !allTags.some((t) => t.tagKey === to))) {
      notify('选择的书或文件夹已变动，请重新选择。');
      refresh();
      return;
    }
    void run(async () => {
      const failed: string[] = [];
      for (const book of selected) {
        try {
          await patchDetails(book, to.startsWith('tag_') ? { addTags: [to] } : { groupKey: to });
        } catch {
          failed.push(book.bookKey);
        }
      }
      setSelection(failed.length ? selected.filter((book) => failed.includes(book.bookKey)) : null);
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
      await saveOrder(folder, format, keys);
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
    order(folder, reorderSlots(shelfOrder, keys));
  }
  function dropFolder(target: EventTarget) {
    const key = target instanceof Element ? target.closest<HTMLElement>('[data-folder]')?.dataset.folder : null;
    return key && folded ? groups.find((g) => g.groupKey === key) : folder;
  }
  function folderCard(item: CloudGroup) {
    const items = members.get(item.groupKey) ?? [];
    const sequence = folderKeys(item, format, items);
    const preview = sequence.length ? orderedBooks(items, sort, asc, sequence) : items;
    return (
      <button
        key={item.groupKey}
        data-folder={item.groupKey}
        className={
          'anx-card anx-panel flex w-full min-w-0 items-center gap-2 text-left ' +
          (list ? 'p-2' : 'flex-col overflow-hidden pb-3')
        }
        aria-label={'打开文件夹 ' + item.name + '，' + items.length + ' 本'}
        onDragOver={(e) => {
          if (e.dataTransfer.types.includes(dragType)) {
            e.preventDefault();
            e.dataTransfer.dropEffect = 'move';
          }
        }}
        onDrop={(e) => {
          const from = e.dataTransfer.getData(dragType);
          if (from && !busy && shown.some((book) => book.bookKey === from && book.groupKey !== item.groupKey)) {
            e.preventDefault();
            e.stopPropagation();
            move([from], item.groupKey);
          }
        }}
        onClick={() => enterFolder(item)}
      >
        <span
          className={
            'block aspect-[5/7] shrink-0 rounded-lg bg-[var(--anx-primary-container)] p-[6%] ' +
            (list ? 'w-16 !p-1' : 'w-full')
          }
        >
          <FolderCover books={preview} display={prefs.values} />
        </span>
        <span className="min-w-0 w-full px-2">
          <span className="line-clamp-2 font-semibold [overflow-wrap:anywhere]">{item.name}</span>
          <span className="mt-1 flex items-center gap-1 text-xs opacity-70">
            <Folder size={14} /> {items.length} 本
          </span>
        </span>
      </button>
    );
  }
  return (
    <div
      ref={shelf}
      data-return-loading={waiting || undefined}
      className="h-full overflow-y-auto px-4 pb-8 text-sm sm:px-6"
      onDragOver={(e) => {
        if (e.dataTransfer.types.includes('Files')) {
          e.preventDefault();
          if (!trash) setDrag(dropFolder(e.target)?.name ?? '根目录');
        }
      }}
      onDragLeave={() => setDrag('')}
      onDrop={(e) => {
        e.preventDefault();
        setDrag('');
        const target = dropFolder(e.target);
        imports.upload(e.dataTransfer.files, target);
      }}
    >
      <header className="anx-shelf-header flex flex-wrap items-center justify-between gap-2 py-4">
        <div className="flex min-w-0 flex-wrap items-center gap-2">
          <h1 className="text-2xl font-semibold">{trash ? '回收站' : '书架'}</h1>
          {narrow && <div className="anx-shelf-connection"><ReadingAlert home /></div>}
        </div>
        <div className="flex items-center gap-2">
          <button
            className={pill}
            onClick={() => {
              clear();
              setGroup('');
              setTrashCategory(format);
              setTrash(!trash);
            }}
          >
            {trash ? <ArrowLeft size={16} /> : <Trash2 size={16} />}
            {trash ? '返回书架' : '回收站'}
          </button>
          {!trash && imports.button}
        </div>
      </header>
      <PreferenceConflicts group="shelf" fields={prefs.conflicts} />
      <div className="mb-3 flex flex-wrap items-center gap-2">
        <div className={pill + ' min-w-0 flex-[1_1_18rem] focus-within:outline-2 focus-within:outline-[var(--anx-primary)]' + (libraryOpen ? ' invisible' : '')}>
          <Search size={16} className="shrink-0" />
          {!libraryOpen && (
            <input
              ref={filterInput}
              className="min-w-0 flex-1 bg-transparent py-2 text-base focus-visible:outline-none!"
              type="search"
              aria-label={trash ? '在回收站搜书名或作者' : '在当前书架搜书名或作者'}
              placeholder="搜书名或作者…"
              value={query}
              onChange={(e) => setQuery(e.target.value)}
              onKeyDown={(event) => {
                if (event.key !== 'Enter' || event.nativeEvent.isComposing || trash || !query.trim()) return;
                event.preventDefault();
                setLibraryOpen(true);
              }}
            />
          )}
          {!trash && (
            <button
              type="button"
              data-testid="global-search-btn"
              aria-keyshortcuts="Control+k Meta+k"
              title="在全库查找 (Ctrl+K)"
              className="flex shrink-0 items-center gap-1 py-2 text-[var(--anx-primary)]"
              onClick={() => setLibraryOpen(true)}
            >
              在全库查找 <ArrowRight size={15} />
            </button>
          )}
        </div>
        <button
          className={choice(more || !!status || !!chosen.length)}
          aria-expanded={more}
          onClick={() => setMore(!more)}
        >
          <SlidersHorizontal size={16} />
          {trash ? '筛选与排序' : '书架管理'}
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
              onClick={() => {
                if (f !== format) setGroup('');
                // An explicit choice also wins while the saved home is loading.
                setFormat(f);
              }}
            >
              {shelfViews[f]}
            </button>
          );
        })}
        {trash && !selection && (
          <button className={pill + ' ml-auto'} onClick={() => setSelection([])}>
            批量管理
          </button>
        )}
        {status && (
          <button className={pill} onClick={() => setStatus('')}>
            {status} <X size={14} />
          </button>
        )}
        {chosen.map((key) => (
          <button key={key} className={pill} onClick={() => setTags(chosen.filter((t) => t !== key))}>
            {key === 'none' ? '无标签' : allTags.find((t) => t.tagKey === key)?.name} <X size={14} />
          </button>
        ))}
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
              </span>
            ))}
            {chosen.length > 1 && <small>同时包含所选标签</small>}
          </div>
          {!trash && (
            <>
              <div className="flex flex-wrap gap-2 border-t border-[var(--anx-outline-variant)] pt-3">
                <button className={pill} onClick={() => setEditor({ kind: 'groups' })}>
                  <FolderPlus size={16} /> 新建文件夹
                </button>
                <button className={pill} onClick={() => setManageTags(true)}>
                  <Tag size={15} /> 管理标签
                </button>
                <button
                  className={pill}
                  onClick={() => {
                    setMore(false);
                    setSelection([]);
                  }}
                >
                  批量整理
                </button>
                {imports.results}
              </div>
              {(groups.length > 0 || unassigned.length > 0) && booksQuery.isSuccess && (
                <details>
                  <summary className="cursor-pointer py-2">管理文件夹（含空文件夹）</summary>
                  <div className="max-h-60 overflow-y-auto">
                    {groups.map((g) => (
                      <div key={g.groupKey} className="flex items-center gap-2 py-1">
                        <button
                          className="min-w-0 flex-1 truncate py-2 text-left"
                          onClick={() => enterFolder(g)}
                        >
                          {g.name} · 本架 {members.get(g.groupKey)?.length ?? 0} 本
                          {g.shelf === 'mixed' && ' · 两架共用'}
                        </button>
                        <button className={pill} onClick={() => setEditor({ kind: 'groups', item: g })}>
                          编辑
                        </button>
                      </div>
                    ))}
                    {unassigned.length > 0 && (
                      <>
                        <h3 className="mt-2 font-semibold">未归类空文件夹</h3>
                        <p className="text-xs opacity-70">归类后，只能在所选书架管理和移入。</p>
                        {unassigned.map((g) => (
                          <div key={g.groupKey} className="flex flex-wrap items-center gap-2 py-1">
                            <span className="min-w-0 flex-1 truncate">{g.name}</span>
                            <button className={pill} disabled={busy} onClick={() => void run(async () => {
                              await api.assignGroup(g, format);
                              return '已将「' + g.name + '」归入' + shelfViews[format] + '架。';
                            })}>归入{shelfViews[format]}架</button>
                          </div>
                        ))}
                      </>
                    )}
                  </div>
                </details>
              )}
            </>
          )}
        </section>
      )}
      {selection && (
        <div className="anx-panel sticky top-0 z-10 mb-3 flex flex-wrap items-center gap-2 p-2">
          <button
            className={pill}
            disabled={!shown.length}
            onClick={() => setSelection(allSelected ? [] : [...shown])}
          >
            {allSelected ? '取消全选' : '选中筛选结果 ' + shown.length + ' 本'}
          </button>
          <span>已选 {selection.length} 本</span>
          {!trash && (
            <>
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
                onClick={() =>
                  move(
                    selection.map((b) => b.bookKey),
                    target,
                  )
                }
              >
                应用
              </button>
            </>
          )}
          {trash && (
            <button
              className={pill}
              disabled={!selection.length}
              onClick={() => setTrashAction({ books: selection, action: 'restore' })}
            >
              批量恢复
            </button>
          )}
          <button
            className={pill}
            disabled={!selection.length}
            onClick={() => setTrashAction({ books: selection, action: trash ? 'expire' : 'trash' })}
          >
            {trash ? '批量永久删除' : '移至回收站'}
          </button>
          <button className={pill} onClick={() => setSelection(null)}>
            取消
          </button>
        </div>
      )}
      {folder && (
        <div className="mb-3 flex flex-wrap items-center gap-2">
          <button className={pill + ' max-w-full'} onClick={leaveFolder}>
            <ArrowLeft size={16} /> 返回书架
          </button>
          <strong className="max-w-full truncate">{folder.name}</strong>
          <button className={pill} onClick={() => setEditor({ kind: 'groups', item: folder })}>
            <Pencil size={15} />
            编辑文件夹
          </button>
          <button
            className={pill}
            disabled={busy || !shelfOrder.length}
            onClick={() => setOrderDraft({ folder, books: shelfOrder, view: format, manual: !!manual.length })}
          >
            手动排序
          </button>
          {manual.length > 0 && (
            <button className={pill} disabled={busy} onClick={() => order(folder, [])}>
              恢复书架排序
            </button>
          )}
          <small>
            {manual.length > 0 ? '已按手动顺序显示。' : ''}
            {shown.length > 1 ? '拖动或点箭头立即调整当前结果，手动排序可编辑本架在夹内的顺序。' : ''}
          </small>
        </div>
      )}
      {!trash && imports.panel}
      {(booksQuery.isError || groupsQuery.isError || tagsQuery.isError) && (
        <button className={pill} onClick={refresh}>
          书架未能完整加载，点击重试
        </button>
      )}
      {!waiting && resume && (
        <section className="anx-panel mb-4 flex flex-wrap items-center gap-3 p-3">
          <div className="h-24 w-16 shrink-0 overflow-hidden rounded-lg">
            <ShelfCover book={resume} small display={prefs.values} />
          </div>
          <div className="min-w-0 flex-[1_1_7rem]">
            <small className="text-[var(--anx-primary)]">继续阅读</small>
            <h2 className="truncate text-base font-semibold">{resume.title}</h2>
            <p className="line-clamp-3 text-xs opacity-70 [overflow-wrap:anywhere]">
              {pageLabel(resume)}已读 {shelfPercent(resume)}% · {formatDuration(resume.totalReadingSeconds)}
            </p>
          </div>
          <button className={primary + ' grow whitespace-nowrap sm:grow-0'} onClick={() => open(resume)}>
            <BookOpen size={16} />
            立即续读
          </button>
        </section>
      )}
      {waiting ? (
        <p>正在读取书架…</p>
      ) : !cells.length && !booksQuery.isError ? (
        <div className="anx-panel p-8 text-center">
          {filtered || active
            ? '没有符合条件的书。'
            : trash
              ? '回收站为空'
              : format === 'comic'
                ? '还没有漫画，可以导入 CBZ 文件。'
                : '把书籍拖到这里，或点击「导入」。'}
        </div>
      ) : (
        <div
          className={list ? 'space-y-2' : 'grid gap-3 sm:gap-4'}
          style={
            list
              ? undefined
              : { gridTemplateColumns: `repeat(auto-fill,minmax(min(100%,max(6rem,${coverWidth(prefs.values.bookCoverWidth)}px)),1fr))` }
          }
        >
          {cells.slice(0, limit).map((b, i) => 'bookKey' in b ? (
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
                selected={selection ? selected.has(b.bookKey) : undefined}
                path={
                  !active && (filtered || !!selection || trash)
                    ? groups.find((g) => g.groupKey === b.groupKey)?.name
                    : undefined
                }
                onOpen={open}
                onShowDetail={setMenu}
                onDelete={(b) => setTrashAction({ books: [b], action: 'expire' })}
                onRestore={(b) => setTrashAction({ books: [b], action: 'restore' })}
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
          ) : folderCard(b))}
        </div>
      )}
      {cells.length > limit && (
        <button className={pill + ' mt-4 w-full'} onClick={() => setLimit(limit + 72)}>
          显示更多（还有 {cells.length - limit} 项）
        </button>
      )}
      <GlobalSearchModal
        open={libraryOpen && !trash}
        initialQuery={query}
        rememberShelf={() => rememberPosition()}
        onClose={() => {
          setLibraryOpen(false);
          requestAnimationFrame(() => filterInput.current?.focus({ preventScroll: true }));
        }}
      />
      {drag && (
        <div className="pointer-events-none fixed inset-0 z-50 grid place-items-center bg-black/40">
          <div className="anx-panel max-w-full p-6 [overflow-wrap:anywhere]">松开导入到{drag}</div>
        </div>
      )}
      {menu && (
        <ShelfDialog title={menu.title} close={() => setMenu(undefined)}>
          <div className="flex flex-wrap gap-2">
            <button
              className={pill}
              onClick={() => {
                setDetail(menu);
                setMenu(undefined);
              }}
            >
              书籍详情
            </button>
            <button
              className={pill}
              onClick={() => {
                setTrashAction({ books: [menu], action: 'trash' });
                setMenu(undefined);
              }}
            >
              移至回收站
            </button>
          </div>
        </ShelfDialog>
      )}
      {manageTags && (
        <ShelfDialog title="管理标签" close={() => setManageTags(false)}>
          <button className={primary} onClick={() => setEditor({ kind: 'tags' })}>
            新建标签
          </button>
          {allTags.map((tag) => (
            <div key={tag.tagKey} className="mt-2 flex items-center gap-2">
              <span className="min-w-0 flex-1 truncate">{tag.name}</span>
              <button
                className={pill}
                aria-label={'编辑标签 ' + tag.name}
                onClick={() => setEditor({ kind: 'tags', item: tag })}
              >
                <Pencil size={14} /> 编辑
              </button>
            </div>
          ))}
        </ShelfDialog>
      )}
      {trashAction && (
        <TrashActions
          selection={trashAction}
          close={() => setTrashAction(undefined)}
          done={() => {
            setTrashAction(undefined);
            setSelection(null);
          }}
        />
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
          view={format}
          choices={
            editor.kind === 'groups' && !editor.item ? sorted : undefined
          }
          close={() => setEditor(null)}
          done={(msg) => {
            setManageTags(false);
            if (editor.item) {
              clear();
              if (editor.kind === 'groups') setGroup('');
            }
            done(msg);
          }}
        />
      )}
    </div>
  );
}
