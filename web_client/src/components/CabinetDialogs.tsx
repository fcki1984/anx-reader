import { useState } from 'react';
import { useQueryClient } from '@tanstack/react-query';
import { LibraryBig, Plus } from 'lucide-react';
import type { CloudBook } from '../api/types';
import {
  cabinetError,
  saveCabinets,
  useCabinets,
  type Cabinet,
  type CabinetLibrary,
  type CabinetSeries,
  type CabinetChange,
} from '../api/cabinets';
import { bookChanges, memberChanges, type CabinetDraft } from '../utils/cabinets';
import { shelfViews, type ShelfView } from '../utils/shelf';
import { ShelfDialog, pill, primary } from './ShelfDialog';
import { notify } from './Notifications';

type BookRef = Pick<CloudBook, 'bookKey' | 'title' | 'format'>;
const inputClass =
  'min-w-0 rounded-xl border border-[var(--anx-outline-variant)] bg-[var(--anx-surface)] p-2 text-base';
const checkClass = 'size-4 shrink-0 accent-[var(--anx-primary)]';
const rowClass = 'flex min-h-11 items-center gap-2 py-1 [overflow-wrap:anywhere]';
type AfterSave = (next: CabinetLibrary & { created?: string }) => void;

function useSave(revision: number) {
  const client = useQueryClient();
  const [busy, setBusy] = useState(false);
  const [error, setError] = useState('');
  async function submit(change: CabinetChange, done: AfterSave) {
    if (busy) return;
    setBusy(true);
    setError('');
    try {
      done(await saveCabinets(client, revision, change));
    } catch (e) {
      setError(cabinetError(e));
    } finally {
      setBusy(false);
    }
  }
  return {
    busy,
    submit,
    warning: error && (
      <p role="alert" className="my-2">
        {error}
      </p>
    ),
  };
}

interface Target {
  revision: number;
  cabinet: Cabinet;
  series?: CabinetSeries;
}

export type CabinetEditor =
  | { action: 'createCabinet'; revision: number; view: ShelfView; books?: string[] }
  | ({ action: 'createSeries'; books?: string[] } & Target)
  | ({ action: 'rename' | 'remove' } & Target);

export function CabinetEdit({
  editor,
  close,
  done,
}: {
  editor: CabinetEditor;
  close: () => void;
  done: AfterSave;
}) {
  const { busy, warning, submit } = useSave(editor.revision);
  const series = editor.action !== 'createCabinet' && (editor.action === 'createSeries' || !!editor.series);
  const label = series ? '丛书文件夹' : '书柜';
  const [name, setName] = useState(
    editor.action === 'createCabinet' || editor.action === 'createSeries'
      ? ''
      : (editor.series ?? editor.cabinet).name,
  );
  if (editor.action === 'remove') {
    const { cabinet, series } = editor;
    const action = series ? '解散文件夹' : '移除书柜';
    return (
      <ShelfDialog title={action + '「' + name + '」？'} close={close} busy={busy}>
        <p>{series ? '里面的书回到本柜，其他书柜保持原样。' : '原书、笔记、进度及其他书柜的归类均保留。'}</p>
        {warning}
        <div className="mt-4 flex justify-end gap-2">
          <button type="button" className={pill} disabled={busy} onClick={close}>
            取消
          </button>
          <button
            type="button"
            className={primary}
            disabled={busy}
            onClick={() =>
              void submit(
                series
                  ? { action: 'removeSeries', cabinetId: cabinet.id, seriesId: series.id }
                  : { action: 'removeCabinet', cabinetId: cabinet.id },
                done,
              )
            }
          >
            {series ? '确认解散' : '确认移除'}
          </button>
        </div>
      </ShelfDialog>
    );
  }
  const editing = editor.action === 'rename';
  function save() {
    const value = name.trim();
    if (!value) return;
    if (editor.action === 'createCabinet') {
      void submit({ action: editor.action, name: value, shelf: editor.view, books: editor.books }, done);
    } else if (editor.action === 'createSeries') {
      void submit({ action: editor.action, name: value, cabinetId: editor.cabinet.id, books: editor.books }, done);
    } else {
      const cabinetId = editor.cabinet.id;
      void submit(
        editor.series
          ? { action: 'renameSeries', name: value, cabinetId, seriesId: editor.series.id }
          : { action: 'renameCabinet', name: value, cabinetId },
        done,
      );
    }
  }
  return (
    <ShelfDialog title={(editing ? '重命名' : '新建') + label} close={close} busy={busy}>
      {'books' in editor && !!editor.books?.length && (
        <p className="mb-3">
          同时将所选的 {editor.books.length} 本书放入新{label}。
        </p>
      )}
      <div className="flex items-center gap-2">
        <input
          aria-label={label + '名称'}
          placeholder={series ? '例如 海岸文丛' : '例如 研读、已读、未读'}
          autoFocus
          required
          className={inputClass + ' flex-1'}
          value={name}
          disabled={busy}
          onChange={(e) => setName(e.target.value)}
          onKeyDown={(e) => {
            if (e.key !== 'Enter' || e.nativeEvent.isComposing) return;
            e.preventDefault();
            save();
          }}
        />
        <button type="button" className={primary} disabled={busy || !name.trim()} onClick={save}>
          {editing ? '保存' : '创建'}
        </button>
      </div>
      {warning}
    </ShelfDialog>
  );
}

export type MembersDraft = Target & { books: CloudBook[] };
export function CabinetMembers({ draft, close }: { draft: MembersDraft; close: () => void }) {
  const { cabinet, series, books } = draft;
  const { busy, warning, submit } = useSave(draft.revision);
  const [selected, setSelected] = useState(
    () =>
      new Set(
        books
          .filter(({ bookKey }) =>
            series ? cabinet.places[bookKey] === series.id : Object.hasOwn(cabinet.places, bookKey),
          )
          .map((b) => b.bookKey),
      ),
  );
  const [query, setQuery] = useState('');
  const [limit, setLimit] = useState(100);
  const shown = query.trim()
    ? books.filter((b) => (b.title + ' ' + b.author).toLowerCase().includes(query.trim().toLowerCase()))
    : books;
  const all = shown.length > 0 && shown.every((b) => selected.has(b.bookKey));
  function check(keys: string[], checked: boolean) {
    const next = new Set(selected);
    for (const key of keys) checked ? next.add(key) : next.delete(key);
    setSelected(next);
  }
  function save() {
    const changes = memberChanges(cabinet, series, books, selected);
    if (!changes.length) return close();
    void submit({ action: 'place', changes }, () => {
      notify('已更新「' + (series ?? cabinet).name + '」的书目。');
      close();
    });
  }
  return (
    <ShelfDialog title={(series ?? cabinet).name + ' · 选书'} close={close} busy={busy}>
      <input
        type="search"
        aria-label="在可选书目中搜索"
        placeholder="搜书名或作者…"
        disabled={busy}
        className={inputClass + ' w-full'}
        value={query}
        onChange={(e) => {
          setQuery(e.target.value);
          setLimit(100);
        }}
      />
      <div className="flex flex-wrap items-center justify-between gap-1">
        <button
          className="py-3 text-[var(--anx-primary)]"
          type="button"
          disabled={!shown.length || busy}
          onClick={() =>
            check(
              shown.map((b) => b.bookKey),
              !all,
            )
          }
        >
          {all ? '取消全选' : '全选'} {shown.length} 本
        </button>
        <span>已选 {selected.size} 本</span>
      </div>
      <div className="max-h-[45dvh] divide-y divide-[var(--anx-outline-variant)] overflow-y-auto overscroll-contain">
        {shown.slice(0, limit).map((book) => {
          const position = cabinet.series.find((s) => s.id === cabinet.places[book.bookKey]);
          return (
            <label key={book.bookKey} className={rowClass}>
              <input
                className={checkClass}
                type="checkbox"
                checked={selected.has(book.bookKey)}
                disabled={busy}
                aria-label={book.title}
                onChange={(e) => check([book.bookKey], e.target.checked)}
              />
              <span className="min-w-0">
                <span className="block font-medium">{book.title}</span>
                <small className="opacity-75">
                  {[book.author, book.format.toUpperCase(), position?.name].filter(Boolean).join(' · ')}
                </small>
              </span>
            </label>
          );
        })}
        {shown.length > limit && (
          <button type="button" className={pill} onClick={() => setLimit(limit + 100)}>
            显示更多
          </button>
        )}
        {!shown.length && (
          <p className="py-6 text-center">{books.length ? '没有符合条件的书。' : '本架还没有书。'}</p>
        )}
      </div>
      {warning}
      <div className="mt-3 flex items-center justify-between gap-2">
        <small>{series ? '勾选会移入此丛书，取消勾选会移回本柜根目录。' : '移出书柜仍保留原书。'}</small>
        <button type="button" className={primary + ' shrink-0'} disabled={busy} onClick={save}>
          完成
        </button>
      </div>
    </ShelfDialog>
  );
}

interface BookPickerProps {
  books: BookRef[];
  close: () => void;
  done: () => void;
}

function BookPicker({ data, books, close, done }: BookPickerProps & { data: CabinetLibrary }) {
  // Keep the draft pinned to the snapshot the user actually saw. A changed
  // revision is rejected as a whole; no concurrent edits get overwritten.
  const [base, setBase] = useState(data);
  const [create, setCreate] = useState(false);
  const [draft, setDraft] = useState<CabinetDraft>({});
  const { busy, warning, submit } = useSave(base.revision);
  const view = books[0].format.toLowerCase() === 'cbz' ? 'comic' : 'book';
  const cabinets = base.cabinets.filter((c) => c.shelf === view);
  const keys = books.map((b) => b.bookKey);
  const rows = cabinets.map((cabinet) => {
    const current = keys.map((k) => (Object.hasOwn(cabinet.places, k) ? cabinet.places[k] : null));
    const target = draft[cabinet.id];
    const places = target === undefined ? current : current.map((p) => (target === 'keep' ? (p ?? '') : target));
    const count = places.filter((place) => place !== null).length;
    return { cabinet, count, position: new Set(places).size === 1 ? (places[0] ?? '') : 'keep' };
  });
  const selected = rows.filter((r) => r.count === books.length).length;
  function change(c: Cabinet, value: string | null) {
    setDraft({ ...draft, [c.id]: value });
  }
  function save() {
    const changes = bookChanges(cabinets, keys, draft);
    if (!changes.length) return done();
    void submit({ action: 'place', changes }, () => {
      notify('已更新 ' + books.length + ' 本书的归类。');
      done();
    });
  }
  return (
    <ShelfDialog title="放入书柜" close={close} busy={busy}>
      <p className="mb-1 font-medium [overflow-wrap:anywhere]">
        {books.length === 1 ? '《' + books[0].title + '》' : '已选 ' + books.length + ' 本' + shelfViews[view]}
      </p>
      <p className="mb-2 text-xs opacity-75">
        {books.length === 1 ? '已选 ' : '全部放入 '}
        {selected} 个书柜 · 共用进度与笔记
      </p>
      <div className="max-h-[52dvh] divide-y divide-[var(--anx-outline-variant)] overflow-y-auto overscroll-contain">
        {rows.map(({ cabinet: c, count, position }) => (
          <div key={c.id} className="flex flex-wrap items-center gap-x-2 py-1">
            <label className={rowClass + ' min-w-0 flex-1 basis-32'}>
              <input
                type="checkbox"
                className={checkClass}
                checked={count === keys.length}
                disabled={busy}
                ref={(node) => {
                  if (node) node.indeterminate = count > 0 && count < keys.length;
                }}
                aria-label={c.name}
                onChange={(e) => change(c, e.target.checked ? 'keep' : null)}
              />
              <span>
                {c.name}
                {keys.length > 1 && (
                  <small className="ml-1 opacity-70">
                    ({count}/{keys.length})
                  </small>
                )}
              </span>
            </label>
            {!!count && c.series.length > 0 && (
              <select
                aria-label={c.name + '中的位置'}
                className={inputClass + ' max-w-full sm:max-w-[55%]'}
                value={position}
                disabled={busy}
                onChange={(e) => change(c, e.target.value)}
              >
                {position === 'keep' && (
                  <option value="keep" disabled>
                    位置不同
                  </option>
                )}
                <option value="">柜内根目录</option>
                {c.series.map((s) => (
                  <option key={s.id} value={s.id}>
                    {s.name}
                  </option>
                ))}
              </select>
            )}
          </div>
        ))}
        {!rows.length && <p className="py-4">还没有{view === 'comic' ? '漫画' : '书籍'}书柜，可以先新建一个。</p>}
      </div>
      {warning}
      <div className="mt-3 flex items-center justify-between gap-2">
        <button type="button" className={pill} disabled={busy} onClick={() => setCreate(true)}>
          <Plus size={16} /> 新书柜
        </button>
        <button type="button" className={primary} disabled={busy} onClick={save}>
          完成
        </button>
      </div>
      {create && (
        <CabinetEdit
          editor={{ revision: base.revision, action: 'createCabinet', view, books: keys }}
          close={() => setCreate(false)}
          done={(next) => {
            setBase(next);
            setCreate(false);
          }}
        />
      )}
    </ShelfDialog>
  );
}

export function BookCabinets(props: BookPickerProps) {
  const query = useCabinets(true);
  // A dormant query can still contain the last visit's snapshot. Do not
  // freeze a new draft until the cloud read for this opening has completed.
  if (query.isFetchedAfterMount && query.data) return <BookPicker {...props} data={query.data} />;
  return (
    <ShelfDialog title="放入书柜" close={props.close}>
      {query.isError ? (
        <button className={pill} type="button" onClick={() => void query.refetch()}>
          书柜未能加载，点击重试
        </button>
      ) : (
        <p>正在读取书柜…</p>
      )}
    </ShelfDialog>
  );
}

export function BookCabinetButton({
  book,
  compact = false,
  disabled,
}: {
  book: BookRef;
  compact?: boolean;
  disabled?: boolean;
}) {
  const [open, setOpen] = useState(false);
  return (
    <>
      <button
        type="button"
        className={compact ? 'inline-flex min-h-10 shrink-0 items-center justify-center px-2' : pill}
        disabled={disabled}
        title="放入书柜"
        aria-label={compact ? '将《' + book.title + '》放入书柜' : undefined}
        onClick={() => setOpen(true)}
      >
        <LibraryBig size={17} />
        {!compact && '放入书柜'}
      </button>
      {open && <BookCabinets books={[book]} close={() => setOpen(false)} done={() => setOpen(false)} />}
    </>
  );
}
