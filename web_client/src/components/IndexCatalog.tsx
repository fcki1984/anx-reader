import { useMemo, useState } from 'react';
import type { Catalog, IndexBook, IndexKind, IndexState } from '../api/indexCatalog';
import type { SemanticModelStatus } from '../api/types';
import { inShelf } from '../utils/shelf';
import { PdfIndexReview } from './PdfIndexReview';

const labels: Record<IndexState, string> = {
  current: '已就绪',
  missing: '未建',
  stale: '已过期',
  partial: '待继续',
  failed: '失败',
  unavailable: '缺原件',
  empty: '无可用正文',
  limited: '提取受限',
  unsupported: '不适用',
};
const actions: Partial<Record<IndexState, string>> = {
  missing: '建立',
  stale: '更新',
  partial: '继续',
  failed: '重试',
};
const tabs = {
  pending: '待处理',
  missing: '未建',
  stale: '已过期',
  partial: '待继续',
  pdf: 'PDF 核对',
  all: '全部',
};
const more: IndexState[] = ['failed', 'limited', 'empty', 'unavailable', 'unsupported', 'current'];
type Filter = keyof typeof tabs | IndexState;
const button = 'rounded-full border px-3 py-2 text-xs disabled:opacity-45';
const primary =
  'rounded-full bg-[var(--anx-primary)] px-3 py-2 text-sm text-[var(--anx-on-primary)] disabled:opacity-45';
const link = 'py-1 text-[var(--anx-primary)] underline underline-offset-2 disabled:opacity-45';
const indexLabels = { keywords: '关键词', semantic: '语义' };

// The previous index can still find text inside a block. It needs a manual
// update to distinguish wrapped lines from real paragraph boundaries.
function indexState(book: IndexBook, kind: IndexKind) {
  return kind === 'keywords' && book.keywords === 'current' && book.boundaryGaps ? 'partial' : book[kind];
}

function updateAction(book: IndexBook, kind: IndexKind) {
  const state = indexState(book, kind);
  if (kind === 'keywords' && book.boundaryGaps && state === 'limited') return '更新';
  return state && actions[state];
}

function canUpdate(book: IndexBook, kind: IndexKind) {
  if (!book.fileSha256 || !updateAction(book, kind)) return false;
  return !(kind === 'semantic' && book.format !== 'epub' && book.keywords === 'failed');
}

function matches(book: IndexBook, filter: Filter) {
  if (filter === 'pdf') return !!book.gapPages;
  if (filter === 'all') return true;
  return [indexState(book, 'keywords'), book.semantic].some((s) =>
    filter === 'pending' ? !!s && s !== 'current' && s !== 'unsupported' : s === filter,
  );
}

function counted(state?: IndexState) {
  return !!state && state !== 'unavailable' && state !== 'unsupported';
}

function summary(books: IndexBook[], kind: IndexKind) {
  const available = books.filter((b) => counted(b[kind]));
  return `${indexLabels[kind]} ${available.filter((b) => indexState(b, kind) === 'current').length} / ${available.length} 本`;
}

function ScopeNote({
  books,
  names,
  reason,
}: {
  books: IndexBook[];
  names: Map<string, string>;
  reason: string;
}) {
  const [open, setOpen] = useState(false);
  if (!books.length) return null;
  const title = (book: IndexBook) => '《' + names.get(book.bookKey) + '》（' + book.format.toUpperCase() + '）';
  if (books.length === 1) return <p>{title(books[0]) + reason}</p>;
  const formats = new Map<string, number>();
  for (const book of books) {
    const format = book.format.toUpperCase();
    formats.set(format, (formats.get(format) ?? 0) + 1);
  }
  return (
    <details onToggle={(event) => setOpen(event.currentTarget.open)}>
      <summary className="cursor-pointer py-1">
        {[...formats].map(([format, count]) => count + ' 本 ' + format).join('、')} {reason}
      </summary>
      {open && (
        <ul className="max-h-[35dvh] list-disc overflow-y-auto pl-5">
          {books.map((book) => (
            <li key={book.bookKey}>{[title(book), book.author].filter(Boolean).join(' · ')}</li>
          ))}
        </ul>
      )}
    </details>
  );
}

function explanation(book: IndexBook, kind: IndexKind) {
  const state = indexState(book, kind);
  if (kind === 'semantic' && book.format !== 'epub' && book.keywords === 'failed')
    return '请先重试关键词提取。';
  switch (state) {
    case 'empty':
      return book.format === 'pdf' ? '请核对 PDF 页文字。' : '请检查原件中的正文。';
    case 'unavailable':
      return '补齐原件后再建立。';
    case 'limited': {
      const reason = book.reason || '部分内容无法读取或超出上限。';
      const count = kind === 'keywords'
        ? `已收录 ${book.passages} 段正文。`
        : `已编码 ${book.done ?? 0} 段，未参加语义检索。`;
      return count + reason;
    }
    case 'failed':
      return kind === 'keywords' && book.reason ? book.reason : '检查原件和模型后重试。';
    case 'partial':
      if (kind === 'keywords' && book.boundaryGaps) return `已收录 ${book.passages} 段正文。`;
      return book.total ? `${book.done ?? 0} / ${book.total} 段` : '';
    case 'unsupported':
      return kind === 'semantic' ? '当前索引不支持此格式。' : '此格式不支持正文索引。';
    case 'current':
      return kind === 'keywords' ? `${book.passages} 段` : book.total ? `${book.total} 段` : '';
    default:
      return '';
  }
}

interface Props {
  data: Catalog;
  model?: SemanticModelStatus;
  busy: boolean;
  update: (kind: IndexKind, books: IndexBook[]) => void;
  clear: (book: IndexBook, name: string) => void;
}

export function IndexCatalog({ data, model, busy, update, clear }: Props) {
  // The catalog can also come from an older cloud server.
  const books = useMemo(() => data.books.filter((book) => inShelf(book, 'book')), [data.books]);
  const [filter, setFilter] = useState<Filter>('pending');
  const [search, setSearch] = useState('');
  const [picked, setPicked] = useState<Map<string, string>>(new Map());
  const [limit, setLimit] = useState(40);
  const [review, setReview] = useState('');
  const semantic = data.selected !== 'off';
  const modelReady = model?.key === data.selected && model.available;
  const kinds: IndexKind[] = semantic ? ['keywords', 'semantic'] : ['keywords'];
  const missing = books.filter((b) => b.keywords === 'unavailable').length;
  const pages = books.reduce((total, b) => total + (b.gapPages ?? 0), 0);
  // Compare eligibility, not completion. An outdated or failed book still
  // belongs to the denominator, and PDF page review is independent of it.
  const keywordOnly = semantic
    ? books.filter((book) => counted(book.keywords) && book.semantic === 'unsupported')
    : [];
  const unsupported = books.filter(
    (book) => book.keywords === 'unsupported' && (!semantic || book.semantic === 'unsupported'),
  );
  const visible = useMemo(() => {
    const term = search.trim().toLowerCase();
    return books.filter((b) => matches(b, filter) && (b.title + ' ' + b.author + ' ' + b.format).toLowerCase().includes(term));
  }, [books, filter, search]);
  const names = useMemo(() => {
    const identity = (b: IndexBook) => JSON.stringify([b.title, b.author, b.format]);
    const counts = new Map<string, number>();
    for (const book of books) {
      const id = identity(book);
      counts.set(id, (counts.get(id) ?? 0) + 1);
    }
    return new Map(
      books.map((b) => [
        b.bookKey,
        (b.title || '未命名') +
          (counts.get(identity(b))! > 1 && b.fileSha256 ? ' · ' + b.fileSha256.slice(0, 8) : ''),
      ]),
    );
  }, [books]);
  const tasks = data.tasks.flatMap((task) => {
    const failures = task.failures.filter((item) => names.has(item.bookKey));
    return task.failures.length && !failures.length ? [] : [{ ...task, failures }];
  });
  const allows = (b: IndexBook, kind: IndexKind) =>
    (kind === 'keywords' || modelReady) &&
    canUpdate(b, kind) &&
    (filter === 'pending' || filter === 'all' || indexState(b, kind) === filter);
  const selectable = visible.filter((b) => kinds.some((kind) => allows(b, kind)));
  const selection = picked.size
    ? selectable.filter((b) => picked.get(b.bookKey) === b.fileSha256)
    : selectable;
  const stale =
    picked.size > 0 && books.filter((b) => picked.get(b.bookKey) === b.fileSha256).length !== picked.size;
  const modelName = model?.key === data.selected ? model.id.toUpperCase() : '当前模型';
  const reset = () => {
    setLimit(40);
    setPicked(new Map());
    setReview('');
  };
  const changeFilter = (next: Filter) => {
    setFilter(next);
    reset();
  };
  const columns = semantic ? 'sm:grid-cols-[minmax(0,1.35fr)_minmax(0,1fr)_minmax(0,1fr)]' : 'sm:grid-cols-2';
  return (
    <div className="min-w-0 space-y-3 [overflow-wrap:anywhere]">
      <div className="flex flex-wrap items-baseline gap-x-4 gap-y-1" role="status" aria-label="完整索引">
        {kinds.map((kind) => (
          <strong key={kind}>{summary(books, kind)}</strong>
        ))}
        <span>待处理 {books.filter((book) => matches(book, 'pending')).length} 本</span>
        {!!missing && <span>另有 {missing} 本缺原件</span>}
        {!!pages && <span>PDF 待核对 {pages} 页</span>}
      </div>
      <p className="text-xs leading-relaxed opacity-80">
        上方只统计有原件且支持该索引的书，显示完整就绪数和适用总数。搜索统计还包括缺原件的书，关键词可查数也包括部分收录的书。
      </p>
      {!!(keywordOnly.length || unsupported.length || pages) && (
        <div className="space-y-1 text-[13px] leading-relaxed text-[var(--anx-on-surface-variant)]">
          <ScopeNote books={keywordOnly} names={names} reason="仅计入关键词，当前语义索引不支持此格式。" />
          <ScopeNote books={unsupported} names={names} reason="不支持正文索引，未计入统计。" />
          {!!pages && <p>PDF 待核对表示页面文字较少或为空，不代表整本书未建索引。</p>}
        </div>
      )}
      {semantic && !modelReady && <p role="alert">当前语义模型不可用或已变更，请在下方核对模型。</p>}
      <div className="flex flex-wrap items-center gap-1">
        {Object.entries(tabs).map(([id, label]) => (
          <button
            type="button"
            key={id}
            className="rounded-full px-2.5 py-2 aria-pressed:bg-[var(--anx-primary-container)] aria-pressed:font-semibold"
            aria-pressed={filter === id}
            onClick={() => changeFilter(id as Filter)}
          >
            {label}
          </button>
        ))}
        <select
          className="max-w-full rounded-lg border bg-[var(--anx-surface)] p-1.5 text-xs"
          aria-label="更多索引状态"
          value={filter in tabs ? '' : filter}
          onChange={(e) => changeFilter((e.target.value || 'pending') as Filter)}
        >
          <option value="">更多状态</option>
          {more.filter((id) => id !== 'unsupported' || keywordOnly.length > 0 || unsupported.length > 0).map((id) => (
            <option key={id} value={id}>
              {labels[id]}
            </option>
          ))}
        </select>
      </div>
      <input
        type="search"
        aria-label="按书名、作者或格式筛选索引"
        placeholder="筛选书名、作者或格式"
        className="w-full min-w-0 rounded-lg border p-2"
        value={search}
        onChange={(e) => {
          setSearch(e.target.value);
          reset();
        }}
      />
      {filter === 'pdf' ? (
        <p className="text-xs leading-relaxed">
          少于 10 个文字或数字的页会列在这里，短标题仍可被索引。点页码预览原页，确认后从这里移除。
        </p>
      ) : (
        <>
          <div className="flex flex-wrap items-center gap-2 text-xs">
            <span>
              {visible.length} 本{picked.size ? ` · 已选 ${picked.size} 本` : ''}
            </span>
            <button
              type="button"
              className={link}
              disabled={busy || !selectable.length}
              onClick={() => setPicked(new Map(selectable.map((b) => [b.bookKey, b.fileSha256!])))}
            >
              全选可更新（{selectable.length}）
            </button>
            {!!picked.size && (
              <button type="button" className={link} onClick={() => setPicked(new Map())}>
                清空选择
              </button>
            )}
          </div>
          {stale && <p role="alert">所选书籍或版本已变化，请清空选择后重选。</p>}
          <div className="flex flex-wrap items-center gap-2">
            {kinds.map((kind) => {
              const targets = selection.filter((b) => allows(b, kind));
              return (
                <button
                  type="button"
                  key={kind}
                  className={kind === 'keywords' ? primary : button}
                  data-testid={kind === 'keywords' ? 'settings-reindex-btn' : 'settings-semantic-btn'}
                  disabled={busy || stale || !targets.length}
                  onClick={() => update(kind, targets)}
                >
                  更新{picked.size ? '所选' : ''}
                  {indexLabels[kind]}（{targets.length}）
                </button>
              );
            })}
          </div>
          <p className="text-xs leading-relaxed opacity-75">
            未勾选时只更新筛选范围内的缺项，已就绪的书会跳过。
            {semantic && 'EPUB 可只建语义索引，其他格式会先更新所需的关键词索引。'}
          </p>
        </>
      )}
      {visible.length === 0 ? (
        <p className="py-2 text-sm opacity-75">
          {search.trim()
            ? '没有匹配的书。'
            : filter === 'pdf'
              ? '暂无需要核对的 PDF 页。'
              : filter === 'pending'
                ? '暂无待处理的索引。'
                : '该状态下没有书籍。'}
        </p>
      ) : (
        <div className="max-h-[55dvh] overflow-y-auto overscroll-contain">
          <div
            className={`sticky top-0 z-10 hidden gap-x-3 bg-[var(--anx-surface)] px-1 py-2 text-xs sm:grid ${columns}`}
          >
            <span>书名</span>
            <span>关键词</span>
            {semantic && <span>语义 · {modelName}</span>}
          </div>
          {visible.slice(0, limit).map((book) => (
            <article
              key={book.bookKey + ':' + book.fileSha256}
              aria-label={names.get(book.bookKey) + ' 索引状态'}
              className={`grid grid-cols-2 gap-2 border-b border-[var(--anx-outline-variant)] px-1 py-3 sm:gap-3 ${columns}`}
            >
              <div className="col-span-full min-w-0 sm:col-span-1">
                <label className="flex items-start gap-2">
                  {kinds.some((kind) => allows(book, kind)) && (
                    <input
                      type="checkbox"
                      className="mt-1 shrink-0 accent-[var(--anx-primary)]"
                      aria-label={'选择《' + names.get(book.bookKey) + '》'}
                      disabled={busy}
                      checked={picked.get(book.bookKey) === book.fileSha256}
                      onChange={(e) => {
                        const next = new Map(picked);
                        if (e.target.checked) next.set(book.bookKey, book.fileSha256!);
                        else next.delete(book.bookKey);
                        setPicked(next);
                      }}
                    />
                  )}
                  <span>
                    <strong className="font-medium">{names.get(book.bookKey)}</strong>
                    <small className="block opacity-70">
                      {[book.author, book.format.toUpperCase()].filter(Boolean).join(' · ')}
                    </small>
                  </span>
                </label>
                {!!book.gapPages &&
                  (filter === 'pdf' ? (
                    <small>{book.gapPages} 页待核对</small>
                  ) : (
                    <button
                      type="button"
                      className={link + ' text-xs'}
                      aria-expanded={review === book.bookKey}
                      onClick={() => setReview(review === book.bookKey ? '' : book.bookKey)}
                    >
                      PDF 核对（{book.gapPages} 页）
                    </button>
                  ))}
              </div>
              {kinds.map((kind) => {
                const state = indexState(book, kind)!;
                const action = updateAction(book, kind);
                return (
                  <div key={kind} className={`min-w-0 ${!semantic ? 'col-span-full sm:col-span-1' : ''}`}>
                    <p className="mb-1 text-xs opacity-75 sm:hidden">
                      {indexLabels[kind]}
                      {kind === 'semantic' && ' · ' + modelName}
                    </p>
                    <span
                      className={
                        state === 'current' || state === 'unsupported'
                          ? 'opacity-75'
                          : state === 'failed'
                            ? 'font-medium text-[var(--anx-error)]'
                            : 'font-medium'
                      }
                    >
                      {labels[state]}
                    </span>
                    {allows(book, kind) && (
                      <button
                        type="button"
                        className={link + ' ml-2'}
                        disabled={busy}
                        aria-label={
                          action + '《' + names.get(book.bookKey) + '》' + indexLabels[kind] + '索引'
                        }
                        onClick={() => update(kind, [book])}
                      >
                        {action}
                      </button>
                    )}
                    <small className="block opacity-75">{explanation(book, kind)}</small>
                    {kind === 'keywords' && book.boundaryGaps && (
                      <small className="block">旧版索引可能漏掉长文或跨段内容，请更新。</small>
                    )}
                    {kind === 'semantic' &&
                      filter !== 'pdf' &&
                      model?.key === data.selected &&
                      ['current', 'stale', 'partial'].includes(state) && (
                        <details className="text-xs">
                          <summary className="cursor-pointer py-1 opacity-70">管理</summary>
                          <button
                            type="button"
                            className={link}
                            disabled={busy}
                            onClick={() => clear(book, names.get(book.bookKey)!)}
                          >
                            清除本书语义索引
                          </button>
                        </details>
                      )}
                  </div>
                );
              })}
              {(filter === 'pdf' || review === book.bookKey) && <PdfIndexReview book={book} />}
            </article>
          ))}
          {visible.length > limit && (
            <button className={button} type="button" onClick={() => setLimit(limit + 40)}>
              显示更多书籍
            </button>
          )}
        </div>
      )}
      {tasks.map((task) => (
        <details key={task.kind} className="text-xs leading-relaxed">
          <summary className="cursor-pointer py-1">
            {task.kind === 'keywords' ? '关键词' : '语义'}任务记录 · {task.failures.length} 本需核对 ·{' '}
            {new Date(task.atMs).toLocaleString()}
          </summary>
          {task.failures.map((item) => (
            <p key={item.bookKey}>
              《{names.get(item.bookKey) || '未命名'}》 · {item.reason}
            </p>
          ))}
        </details>
      ))}
    </div>
  );
}
