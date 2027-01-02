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
  ArrowLeft,
  Plus,
  Folder,
  FolderPlus,
  LayoutGrid,
  List,
  Pencil,
  Search,
  SlidersHorizontal,
  Tag,
  Trash2,
  LibraryBig,
  X,
} from 'lucide-react';
import { useLocation, useNavigate, useNavigationType } from 'react-router-dom';
import { rememberShelf, shelfPosition } from '../reader/readerReturn';
import { notify } from '../components/Notifications';
import { useShelfImport } from '../components/ShelfImport';
import { TrashActions, type TrashSelection } from '../components/TrashActions';
import { api } from '../api/client';
import type { CloudBook, CloudGroup } from '../api/types';
import { coverWidth, RecentCountSetting } from '../components/ShelfAppearance';
import { CabinetTabs, SeriesCard, ViewSwitcher } from '../components/CabinetNavigation';
import { BookCabinets, CabinetEdit, CabinetMembers, type CabinetEditor, type MembersDraft } from '../components/CabinetDialogs';
import { saveCabinets, useCabinets, type CabinetSeries, type CabinetLibrary } from '../api/cabinets';
import { cabinetPosition, cabinetView, modePatch, recentCount, shelfMode, type ShelfMode } from '../utils/cabinets';
import { RecentBooks } from '../components/RecentBooks';
import { BookCard, FolderCover } from '../components/BookCard';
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
  const navigation = useNavigationType();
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
    books: CloudBook[];
    view: ShelfView;
    manual: boolean;
  } & ({ folder: CloudGroup; save?: undefined } | {
    folder: CabinetSeries; save: (keys: string[]) => Promise<unknown>;
  })>();
  const [view, setView] = useState<ShelfMode | undefined>(saved?.mode);
  const [paths, setPaths] = useState<Partial<Record<ShelfView, string>>>(() =>
    saved?.cabinetPath !== undefined ? { [shelfHome(saved.format)]: saved.cabinetPath } : {});
  const [cabinetEditor, setCabinetEditor] = useState<CabinetEditor>();
  const [memberDraft, setMemberDraft] = useState<MembersDraft>();
  const [filing, setFiling] = useState<CloudBook[]>();
  const [recentSettings, setRecentSettings] = useState(false);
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
  const mode = view ?? shelfMode(prefs.values);
  const cabinetMode = !trash && mode === 'cabinet';
  const positionKey = cabinetPosition(format);
  const requestedPath = cabinetMode ? paths[format] ?? String(prefs.values[positionKey] ?? '') : '';
  const cabinetQuery = useCabinets(cabinetMode);
  const sort = String(prefs.values.sortField ?? 'lastReadTime'),
    asc = prefs.values.sortOrder === 'ascending',
    list = trash ? prefs.values.bookshelfListView === true : mode === 'list';
  // Mirror the initial cloud location once. Another tab may update the
  // memberships, but must not move this tab while somebody is browsing.
  useEffect(() => {
    if (!prefs.checked) return;
    setView(current => current ?? shelfMode(prefs.values));
    setPaths(current => current.book !== undefined && current.comic !== undefined ? current : {
      book: current.book ?? String(prefs.values.webShelfBookCabinet ?? ''),
      comic: current.comic ?? String(prefs.values.webShelfComicCabinet ?? ''),
    });
  }, [prefs.checked, prefs.values]);
  const savePrefs = (patch: Record<string, unknown>) =>
    void prefs.save(patch).catch(() => notify('未能保存书架偏好，请检查连接。'));
  const allTags = tagsQuery.data?.tags ?? [];
  const tagNames = new Map(allTags.map((tag) => [tag.tagKey, tag.name.trim()]));
  const books = booksQuery.data?.books ?? empty;
  const sorted = useMemo(() => orderedBooks(books.filter((b) => inShelf(b, format)), sort, asc),
    [books, format, sort, asc]);
  const { visible: groups, unassigned } = useMemo(() =>
    shelfFolders(groupsQuery.data?.groups ?? [], books, format), [groupsQuery.data, books, format]);
  const location = useMemo(() => cabinetView(cabinetMode ? cabinetQuery.data : undefined, format, requestedPath, sorted),
    [cabinetMode, cabinetQuery.data, format, requestedPath, sorted]);
  const { cabinets, cabinet, series, unfiled } = location;
  const cabinetRevision = cabinetQuery.data?.revision ?? 0;
  const folder = cabinetMode ? undefined : groups.find((g) => g.groupKey === group);
  const active = folder?.groupKey ?? '';
  useEffect(() => {
    if (group && !folder && groupsQuery.isSuccess && !groupsQuery.isFetching && booksQuery.isSuccess && !booksQuery.isFetching) setGroup('');
  }, [group, folder, groupsQuery.isSuccess, groupsQuery.isFetching, booksQuery.isSuccess, booksQuery.isFetching]);
  const cabinetLabel = cabinet ? cabinet.name + (series ? ' / ' + series.name : '') : undefined;
  const imports = useShelfImport(
    format,
    active || root,
    cabinetLabel ?? folder?.name ?? '根目录',
    books,
    busy || trash || (!!group && !folder) || groupsQuery.isError || groupsQuery.isLoading || booksQuery.isLoading || booksQuery.isError ||
      (cabinetMode && !cabinetQuery.isSuccess),
    folder?.createTimeIso,
    cabinet ? location.path : undefined,
  );
  const chosen = tags.filter((k) => k === 'none' || allTags.some((t) => t.tagKey === k));
  const filtered = !!(status || chosen.length || query.trim());
  const live = new Set(tagNames.keys());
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
  const folded = !active && !trash && !filtered && !selection;
  const cabinetRoot = !!cabinet && !series && folded;
  const defaultOrder = cabinetMode
    ? cabinetRoot ? location.bySeries.get('') ?? empty : location.members
    : active ? members.get(active) ?? empty : sorted;
  const manual = folder ? folderKeys(folder, format, defaultOrder) : series?.order ?? [];
  const shelfOrder = manual.length ? orderedBooks(defaultOrder, sort, asc, manual) : defaultOrder;
  const shown = shelfOrder.filter(
    (b) =>
      (!status || (status === '缺原件' ? !b.hasFile : shelfStatus(b) === status)) &&
      hasTags(b, chosen, live) &&
      (b.title + ' ' + b.author).toLowerCase().includes(query.trim().toLowerCase()),
  );
  const cells = cabinetMode ? (cabinetRoot ? [...cabinet!.series, ...shown] : shown)
    : folded ? shelfCells(shown, groups) : shown;
  const selected = new Set(selection?.map((b) => b.bookKey));
  const allSelected = shown.length > 0 && shown.every((b) => selected.has(b.bookKey));
  const recentLimit = recentCount(prefs.values.webShelfRecentCount);
  const recent = useMemo(() => {
    if (trash || recentLimit === 0) return [];
    const candidates = sorted.filter((book) =>
      readable(book) && lastReadTime(book) !== null && shelfStatus(book) === '在读');
    const ordered = sort === 'lastReadTime' && !asc ? candidates : orderedBooks(candidates, 'lastReadTime', false);
    return recentLimit === undefined ? ordered : ordered.slice(0, recentLimit);
  }, [sorted, sort, asc, trash, recentLimit]);
  const waiting =
    booksQuery.isLoading || groupsQuery.isLoading || tagsQuery.isLoading || (!prefs.ready && !prefs.failed)
    || (cabinetMode && cabinetQuery.isLoading);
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
    const previous = lastLocation.current;
    lastLocation.current = key;
    if (navigation === 'POP' && cabinetMode && shelf.current) rememberPosition('', previous);
    const position =
      shelfPosition(key) ??
      (typeof state?.shelfFolder === 'string' ? shelfPosition(state.shelfFolder) : undefined);
    if (!position) {
      // After a full reload the in-memory parent slot is gone. A browser
      // back gesture out of a series can still resolve its actual cabinet.
      if (navigation === 'POP' && series && cabinet)
        showCabinet(cabinet.id);
      return;
    }
    setGroup(position.group);
    setCategory(shelfHome(position.format));
    if (position.mode) setView(position.mode);
    if (position.cabinetPath !== undefined) {
      setPaths(current => ({ ...current, [shelfHome(position.format)]: position.cabinetPath }));
      savePrefs({ [cabinetPosition(shelfHome(position.format))]: position.cabinetPath || null });
    }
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
      position.mode === 'cabinet' ? position.cabinetPath ?? '' : '',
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
  }, [group, requestedPath, waiting]);
  function enterFolder(next: CloudGroup) {
    if (active) {
      pendingScroll.current = 0;
      setGroup(next.groupKey);
      setMore(false);
      return;
    }
    rootScroll.current = shelf.current?.scrollTop ?? 0;
    rememberShelf(key, {
      mode,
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
      mode,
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
      mode,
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
    if (state?.shelfFolder && shelfPosition(state.shelfFolder)?.group) navigate(-1);
    else {
      pendingScroll.current = rootScroll.current;
      setGroup('');
    }
  }
  const filterKey = JSON.stringify([trash, group, status, format, query, tags, requestedPath]);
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
    for (const key of ['books', 'book', 'groups', 'tags', 'notes', 'statistics', 'cabinets'])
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
  function openSearch() {
    if (trash) {
      filterInput.current?.focus();
      filterInput.current?.select();
    } else setLibraryOpen(true);
  }
  useSearchShortcut(openSearch);
  useEffect(() => {
    window.addEventListener('anx:open-shelf-search', openSearch);
    return () => window.removeEventListener('anx:open-shelf-search', openSearch);
  }, [trash]);
  function rememberPosition(bookKey = '', slot = key) {
    const container = shelf.current!;
    const card = bookKey ? Array.from(container.querySelectorAll<HTMLElement>('[data-book]'))
      .find((el) => el.dataset.book === bookKey)
      ?.getBoundingClientRect() : undefined;
    return rememberShelf(slot, {
      status, format, query, group, tags, more, limit, mode,
      cabinetPath: cabinetMode ? location.path : undefined,
      scrollTop: container.scrollTop,
      rootScroll: rootScroll.current,
      bookKey,
      top: card && card.bottom > 0 && card.top < innerHeight ? card.top : undefined,
    });
  }
  function changeView(next: ShelfMode) {
    clear();
    setGroup('');
    setLimit(72);
    setView(next);
    savePrefs(modePatch(next));
  }
  function showCabinet(path: string) {
    clear();
    setPaths(current => ({ ...current, [format]: path }));
    savePrefs({ [positionKey]: path || null });
    if (shelf.current) shelf.current.scrollTop = 0;
  }
  function enterSeries(item: CabinetSeries) {
    if (!cabinet) return;
    const path = cabinet.id + '/' + item.id;
    rootScroll.current = shelf.current?.scrollTop ?? 0;
    rememberPosition();
    const shelfFolder = rememberShelf(key + '.series', {
      mode: 'cabinet', cabinetPath: path, format, group: '', tags: [], status: '',
      query: '', more: false, limit: 72, scrollTop: 0, rootScroll: rootScroll.current, bookKey: '',
    });
    navigate('/', { state: { shelfFolder } });
  }
  function leaveSeries() {
    if (!cabinet) return;
    // A hard reload retains the router key, but not the in-document return map.
    const entered = state?.shelfFolder && shelfPosition(state.shelfFolder);
    if (entered?.cabinetPath === location.path && entered.format === format) {
      rememberPosition();
      navigate(-1);
    } else showCabinet(cabinet.id);
  }
  function chooseMembers() {
    if (cabinet) setMemberDraft({ cabinet, series, books: sorted, revision: cabinetRevision });
  }
  function editedCabinet(next: CabinetLibrary & { created?: string }) {
    const editor = cabinetEditor!;
    setCabinetEditor(undefined);
    if (editor.action === 'remove') {
      showCabinet(editor.series ? editor.cabinet.id : '');
      notify(editor.series ? '丛书已解散，书籍已放回本柜。' : '已移除书柜，原书已保留。');
    } else if (editor.action === 'rename') {
      notify('已保存名称。');
    } else if (next.created) {
      const current = next.cabinets.find(c => c.id === (editor.action === 'createCabinet' ? next.created : editor.cabinet.id));
      if (!current) return;
      const folder = current.series.find(f => f.id === next.created);
      if (folder) enterSeries(folder);
      else showCabinet(current.id);
      if (!('books' in editor) || !editor.books?.length)
        setMemberDraft({ cabinet: current, series: folder, books: sorted, revision: next.revision });
      else notify('已移入「' + (folder ?? current).name + '」。');
    }
  }
  function orderSeries(keys: string[]) {
    return saveCabinets(client, cabinetRevision, {
      action: 'orderSeries', cabinetId: cabinet!.id, seriesId: series!.id, books: keys,
    });
  }
  function seriesCard(item: CabinetSeries) {
    const items = location.bySeries.get(item.id) ?? [];
    const preview = item.order.length ? orderedBooks(items, sort, asc, item.order) : items;
    return <SeriesCard key={item.id} folder={item} books={preview} display={prefs.values} dragType={dragType}
      open={() => enterSeries(item)} onMove={bookKey => {
        if (!cabinet || busy || !shown.some(b => b.bookKey === bookKey)) return;
        void run(async () => {
          await saveCabinets(client, cabinetRevision, {
            action: 'place', changes: [{ cabinetId: cabinet.id, bookKey, seriesId: item.id }],
          });
          return '已移入「' + item.name + '」。';
        });
      }} />;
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
    if ((!folder && !series) || !from || from === to) return;
    const keys = shown.map((b) => b.bookKey),
      a = keys.indexOf(from),
      b = keys.indexOf(to);
    if (a < 0 || b < 0) return;
    keys.splice(a, 1);
    keys.splice(b, 0, from);
    const sequence = reorderSlots(shelfOrder, keys);
    if (folder) order(folder, sequence);
    else void run(async () => {
      await orderSeries(sequence);
      return '已保存丛书顺序。';
    });
  }
  function dropFolder(target: EventTarget) {
    if (cabinetMode) {
      const id = target instanceof Element ? target.closest<HTMLElement>('[data-series]')?.dataset.series : undefined;
      const to = cabinet?.series.find(s => s.id === id);
      return cabinet && to ? { cabinetPath: cabinet.id + '/' + to.id, groupKey: root, name: cabinet.name + ' / ' + to.name } : undefined;
    }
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
          if (!trash) setDrag(dropFolder(e.target)?.name ?? cabinetLabel ?? '根目录');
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
        </div>
        {narrow && (
          <div className="anx-page-actions">
            {!trash && <button type="button" data-testid="global-search-btn" className="anx-search"
              aria-label="在全库查找" title="在全库查找 (Ctrl+K)" onClick={() => setLibraryOpen(true)}>
              <Search size={20} />
            </button>}
            <ReadingAlert home />
          </div>
        )}
        <div className="flex flex-wrap items-center gap-2 max-[600px]:w-full">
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
      {trash && <p className="mb-3 text-sm">回收站保留 30 天。过期或确认永久删除后，无法再从这里恢复。永久删除不会立即释放存储空间。</p>}
      <PreferenceConflicts group="shelf" fields={prefs.conflicts} />
      {prefs.failed && !prefs.ready && (
        <button type="button" className={pill + ' mb-3'} onClick={() => void prefs.refresh()}>
          书架偏好未能加载，点击重试
        </button>
      )}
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
        </div>
        <button
          className={choice(more || !!status || !!chosen.length)}
          aria-expanded={more}
          onClick={() => setMore(!more)}
        >
          <SlidersHorizontal size={16} />
          {trash ? '筛选与排序' : '书架管理'}
        </button>
        {trash ? (
          <button className={pill} title={list ? '切换网格' : '切换列表'}
            onClick={() => savePrefs({ bookshelfListView: !list })}>
            {list ? <LayoutGrid size={16} /> : <List size={16} />}
          </button>
        ) : (
          <ViewSwitcher mode={mode} change={changeView} disabled={busy || !prefs.ready ||
            prefs.conflicts.some(k => k === 'webShelfCabinetMode' || k === 'bookshelfListView')} />
        )}
      </div>
      {cabinetMode && cabinetQuery.data && (
        <CabinetTabs cabinets={cabinets} current={cabinet?.id ?? (unfiled ? 'unfiled' : '')}
          change={showCabinet} create={() => setCabinetEditor({ action: 'createCabinet', view: format, revision: cabinetRevision })} />
      )}
      <div className="mb-3 flex flex-wrap items-center gap-2 empty:hidden">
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
                {!cabinetMode && (
                  <button className={pill} onClick={() => setEditor({ kind: 'groups' })}>
                    <FolderPlus size={16} /> 新建文件夹
                  </button>
                )}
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
              {!cabinetMode && (groups.length > 0 || unassigned.length > 0) && booksQuery.isSuccess && (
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
              <button type="button" className={primary} disabled={busy || !selection.length} onClick={() => setFiling(selection)}>
                <LibraryBig size={16}/> 放入书柜
              </button>
              <select
                aria-label="批量整理"
                value={target}
                onChange={(e) => setTarget(e.target.value)}
                className={pill + ' max-w-full'}
              >
                <option value="">{cabinetMode ? '加标签' : '移动或加标签'}</option>
                {!cabinetMode && <option value={root}>移到根目录</option>}
                {!cabinetMode && groups.map((g) => (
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
      {(booksQuery.isError || groupsQuery.isError || tagsQuery.isError || (cabinetMode && cabinetQuery.isError)) && (
        <button className={pill} onClick={refresh}>
          书架未能完整加载，点击重试
        </button>
      )}
      {!waiting && folded && !cabinet && !unfiled && recent.length > 0 && (
        <RecentBooks key={format + '-' + recentLimit} books={recent} view={format} display={prefs.values}
          onRead={open} onSettings={() => setRecentSettings(true)} />
      )}
      {cabinetMode && cabinetQuery.data && !waiting && (
        <div className="mb-3 flex flex-wrap items-center justify-between gap-2">
          <div className="flex min-w-0 max-w-full items-center gap-2">
            {series && cabinet && (
              <button className={pill + ' max-w-[48%]'} onClick={leaveSeries}>
                <ArrowLeft size={16} className="shrink-0"/> <span className="truncate">{cabinet.name}</span>
              </button>
            )}
            <h2 className="min-w-0 truncate text-base font-semibold" title={series?.name ?? cabinet?.name}>
              {series?.name ?? cabinet?.name ?? (unfiled ? '未分柜' : '全部' + shelfViews[format])}
            </h2>
            <small className="shrink-0 opacity-75">{filtered ? shown.length : location.members.length} 本</small>
          </div>
          {cabinet && !selection && (
            <div className="flex flex-wrap items-center gap-1">
              <button className={pill} disabled={busy || booksQuery.isError} onClick={chooseMembers}><Plus size={15}/> 选书</button>
              {!series ? (
                <button className={pill} disabled={busy} onClick={() =>
                  setCabinetEditor({ action: 'createSeries', revision: cabinetRevision, cabinet })}>
                  <FolderPlus size={15}/> 建文件夹
                </button>
              ) : (
                <button className={pill} disabled={busy || !shelfOrder.length} onClick={() =>
                  setOrderDraft({ folder: series, books: shelfOrder, view: format, manual: !!manual.length, save: orderSeries })}>
                  手动排序
                </button>
              )}
              <button className="p-3" disabled={busy} aria-label={series ? '重命名文件夹' : '重命名书柜'}
                title={series ? '重命名文件夹' : '重命名书柜'} onClick={() =>
                  setCabinetEditor({ action: 'rename', revision: cabinetRevision, cabinet, series })}><Pencil size={16}/></button>
              <button className="p-3" disabled={busy} aria-label={series ? '解散文件夹' : '移除书柜'}
                title={series ? '解散文件夹' : '移除书柜'} onClick={() =>
                  setCabinetEditor({ action: 'remove', revision: cabinetRevision, cabinet, series })}><Trash2 size={16}/></button>
            </div>
          )}
        </div>
      )}
      {waiting ? (
        <p>正在读取书架…</p>
      ) : cabinetMode && !cabinetQuery.data ? null : !cells.length && !booksQuery.isError ? (
        <div className="anx-panel p-8 text-center">
          {filtered || active
            ? '没有符合条件的书。'
            : cabinet
              ? <div className="space-y-3"><p>这里还没有书</p>
                  <button className={pill} onClick={chooseMembers}>从书架选书</button>
                </div>
            : unfiled && sorted.length ? '每本书都已放进书柜'
            : trash
              ? '回收站为空'
              : format === 'comic'
                ? '还没有漫画，可以导入 CBZ 文件。'
                : '把书籍拖到这里，或点击「导入」。'}
        </div>
      ) : (
        <div
          className={list ? 'space-y-2' : 'grid auto-rows-fr gap-3 sm:gap-4'}
          style={
            list
              ? undefined
              : { gridTemplateColumns: `repeat(auto-fill,minmax(min(100%,max(6rem,${coverWidth(prefs.values.bookCoverWidth)}px)),1fr))` }
          }
        >
          {cells.slice(0, limit).map((b, i) => 'bookKey' in b ? (
            <div
              key={b.bookKey}
              className={list ? undefined : 'flex min-w-0 flex-col'}
              onDragOver={(e) => {
                if (!trash && !busy && !selection && e.dataTransfer.types.includes(dragType))
                  e.preventDefault();
              }}
              onDrop={(e) => {
                const from = e.dataTransfer.getData(dragType);
                if (trash || busy || selection || !from || from === b.bookKey) return;
                e.preventDefault();
                if (folder || series) return reorder(from, b.bookKey);
                const source = shown.find((item) => item.bookKey === from);
                if (!source) return;
                if (cabinetMode) {
                  if (cabinet && cabinetRoot) setCabinetEditor({ action: 'createSeries', revision: cabinetRevision,
                    cabinet, books: [from, b.bookKey] });
                  return;
                }
                setEditor({ kind: 'groups', books: [source, b] });
              }}
            >
              <BookCard
                display={prefs.values}
                list={list}
                canDrag={!cabinetMode || cabinetRoot || !!series}
                book={b}
                selected={selection ? selected.has(b.bookKey) : undefined}
                path={
                  cabinetMode ? cabinet && !series && !cabinetRoot
                    ? cabinet.series.find(f => f.id === cabinet.places[b.bookKey])?.name : undefined
                  : !active && (filtered || !!selection || trash)
                    ? groups.find((g) => g.groupKey === b.groupKey)?.name
                    : undefined
                }
                onOpen={open}
                tags={b.tagKeys?.flatMap((key) => tagNames.get(key) || [])}
                onShowDetail={setDetail}
                onDelete={(b) => setTrashAction({ books: [b], action: 'expire' })}
                onRestore={(b) => setTrashAction({ books: [b], action: 'restore' })}
              />
              {(folder || series) && !selection && shown.length > 1 && (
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
          ) : 'groupKey' in b ? folderCard(b) : seriesCard(b))}
        </div>
      )}
      {cells.length > limit && (
        <button className={pill + ' mt-4 w-full'} onClick={() => setLimit(limit + 72)}>
          显示更多（还有 {cells.length - limit} 项）
        </button>
      )}
      {cabinetEditor && <CabinetEdit editor={cabinetEditor} close={() => setCabinetEditor(undefined)} done={editedCabinet}/>}
      {memberDraft && <CabinetMembers draft={memberDraft} close={() => setMemberDraft(undefined)} />}
      {filing && <BookCabinets books={filing} close={() => setFiling(undefined)}
        done={() => { setFiling(undefined); setSelection(null); }}/>}
      {recentSettings && (
        <ShelfDialog title="设置最近阅读数量" close={() => setRecentSettings(false)}>
          <form onSubmit={event => { event.preventDefault(); if (!prefs.saving) setRecentSettings(false); }}>
            <RecentCountSetting prefs={prefs} />
            {prefs.failed && <p role="alert">书架外观未同步，请检查网络或核对冲突。</p>}
            <div className="mt-4 flex justify-end">
              <button type="submit" className={primary} disabled={prefs.saving}>完成</button>
            </div>
          </form>
        </ShelfDialog>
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
