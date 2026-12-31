import { ManageSemantic, useSemanticIndex } from './SemanticIndex';
import { useEffect, useRef, useState } from 'react';
import { useMutation, useQuery, useQueryClient } from '@tanstack/react-query';
import { ArrowLeft, BookOpen, FileText, RefreshCw, Search, Sparkles, StickyNote, X } from 'lucide-react';
import { useNavigate } from 'react-router-dom';
import { api, bookCoverUrl, libraryUrl } from '../api/client';
import type { SearchHit } from '../api/types';
import { extractPdfPageNumber, parseComicProgress } from '../reader/locators';

const SCOPES = [
  ['all', '全部'],
  ['passages', '正文'],
  ['books', '书目'],
  ['notes', '笔记与想法'],
  ['ai', 'AI 对话'],
] as const;
const BADGES = {
  book: [BookOpen, '书目'],
  passage: [FileText, '正文'],
  note: [StickyNote, '笔记'],
  ai_session: [Sparkles, 'AI 对话'],
} as const;
const PAGE_SIZE = 20;

export function searchDestination(hit: SearchHit) {
  if (hit.entityType === 'ai_session') return '/ai?session=' + encodeURIComponent(hit.entityKey);
  const format = hit.format?.toLowerCase();
  if (
    !hit.bookKey ||
    !hit.fileSha256 ||
    !format ||
    !['pdf', 'epub', 'cbz', 'mobi', 'azw3', 'fb2'].includes(format)
  )
    return;
  const params = new URLSearchParams({ sha: hit.fileSha256 });
  if (hit.entityType !== 'book') {
    const cfi = hit.locator.trim();
    if (!cfi) return;
    if (format === 'pdf') {
      if (!extractPdfPageNumber(cfi)) return;
      if (hit.entityType === 'passage' && hit.snippet.match) params.set('quote', hit.snippet.match);
    } else if (format === 'cbz') {
      if (!parseComicProgress(cfi).total) return;
    } else if (format !== 'epub') {
      if (hit.entityType !== 'note' || !/^epubcfi\(\/6\/\d+[^\r\n]*\)$/.test(cfi)) return;
    } else if (
      /^(?:[a-z][a-z0-9+.-]*:|[\\/])/i.test(cfi) ||
      (hit.entityType === 'note' && !cfi.startsWith('epubcfi('))
    )
      return;
    params.set('cfi', cfi);
  }
  return '/read/' + encodeURIComponent(hit.bookKey) + '?' + params;
}

function highlight(hit: SearchHit) {
  const text = hit.preview || Object.values(hit.snippet).join('');
  const word = hit.snippet.match;
  const i = word ? text.indexOf(word) : -1;
  return i < 0 ? (
    text
  ) : (
    <>
      {text.slice(0, i)}
      <mark className="rounded bg-amber-300 px-0.5 text-black">{word}</mark>
      {text.slice(i + word.length)}
    </>
  );
}

export function GlobalSearchModal({ open, onClose }: { open: boolean; onClose: () => void }) {
  return open ? <SearchDialog onClose={onClose} /> : null;
}

function SearchDialog({ onClose }: { onClose: () => void }) {
  const navigate = useNavigate();
  const client = useQueryClient();
  const dialog = useRef<HTMLDialogElement>(null);
  const input = useRef<HTMLInputElement>(null);
  const [query, setQuery] = useState('');
  const [term, setTerm] = useState('');
  const [scope, setScope] = useState('all');
  const semantic = useSemanticIndex();
  const [encoder, setEncoder] = useState('');
  const byMeaning = scope === 'semantic';
  const exact = byMeaning || scope === 'passages';
  const unavailable = byMeaning && (!encoder || encoder !== semantic.ready?.key);
  const [page, setPage] = useState(0);
  const [preview, setPreview] = useState<SearchHit>();
  const [gapOffset, setGapOffset] = useState<number>();
  const [pdfPage, setPdfPage] = useState<{ bookKey: string; sha: string; page: number }>();
  const ready = query.trim() === term && !!term;
  const reset = () => {
    setGapOffset(undefined);
    setPdfPage(undefined);
    setPreview(undefined);
    setPage(0);
  };

  useEffect(() => {
    const el = dialog.current!;
    const viewport = window.visualViewport;
    const resize = () => {
      const top = window.innerWidth >= 640 ? Math.min(40, window.innerHeight * 0.06) : 12;
      el.style.maxHeight = Math.max(100, (viewport?.height ?? window.innerHeight) - top - 12) + 'px';
      el.style.top = (viewport?.offsetTop ?? 0) + top + 'px';
    };
    resize();
    viewport?.addEventListener('resize', resize);
    viewport?.addEventListener('scroll', resize);
    el.showModal();
    input.current?.focus();
    return () => {
      viewport?.removeEventListener('resize', resize);
      viewport?.removeEventListener('scroll', resize);
      el.close();
    };
  }, []);
  useEffect(() => {
    if (byMeaning) return;
    const id = setTimeout(() => setTerm(query.trim()), 180);
    return () => clearTimeout(id);
  }, [query, byMeaning]);
  const rebuild = useMutation({
    mutationFn: () => api.startKeywordIndex(),
    onSettled: () => {
      void client.invalidateQueries({ queryKey: ['searchStatus'] });
      void client.invalidateQueries({ queryKey: ['globalSearch'] });
    },
  });
  const progress = useQuery({
    queryKey: ['searchStatus'],
    queryFn: api.getSearchStatus,
    staleTime: 0,
    enabled: !ready || rebuild.isPending,
    refetchInterval: (q) => (rebuild.isPending || q.state.data?.indexing ? 900 : false),
    retry: false,
  });
  const search = useQuery({
    queryKey: ['globalSearch', term, scope, page, encoder],
    queryFn: ({ signal }) =>
      api.searchLibrary(
        {
          q: term,
          scope: byMeaning ? 'passages' : scope,
          exact: exact || undefined,
          offset: page * PAGE_SIZE,
          limit: PAGE_SIZE,
        },
        signal,
      ),
    enabled: ready,
    gcTime: 0,
    networkMode: 'always',
    retry: false,
    refetchInterval: (q) => (q.state.data?.status.indexing && !q.state.error ? 1100 : false),
  });
  // Keep the inexpensive literal search independent of the model. A failed
  // or incomplete semantic index must not hide direct matches or their CFIs.
  const related = useQuery({
    queryKey: ['globalSearch', 'related', term, encoder],
    queryFn: ({ signal }) =>
      api.searchLibrary({ q: term, scope: 'passages', semanticModel: encoder, limit: 20 }, signal),
    enabled: byMeaning && ready && !unavailable && !page,
    gcTime: 0,
    networkMode: 'always',
    retry: false,
  });
  const [rangeLimit, setRangeLimit] = useState(40);
  const status = ready && !rebuild.isPending ? search.data?.status : progress.data;
  const showGaps = gapOffset != null;
  const gaps = useQuery({
    queryKey: ['searchStatus', 'pdfGaps', gapOffset, status?.lastIndexedAtMs, status?.pdfGapPages],
    queryFn: ({ signal }) => api.getPdfTextGaps(gapOffset ?? 0, signal),
    enabled: showGaps,
    gcTime: 0,
    retry: false,
    networkMode: 'always',
  });
  const selectedPdf = gaps.data?.books.find(
    (book) => book.bookKey === pdfPage?.bookKey && book.fileSha256 === pdfPage.sha,
  );
  const selectedRange = selectedPdf?.ranges.find(
    ([first, last]) => pdfPage && pdfPage.page >= first && pdfPage.page <= last,
  );
  // Deployments predating the exact flag may return scattered words.
  // Never present such results as literal matches.
  const normalize = (value: string) => value.replace(/\s+/g, ' ').trim().toLowerCase();
  const needle = normalize(term);
  const direct = ready && !search.isError
    ? (search.data?.hits ?? []).filter((hit) => !exact ||
        normalize(hit.preview || Object.values(hit.snippet).join('')).includes(needle))
    : [];
  const similar = byMeaning && !page && ready && !unavailable && !related.isError
    ? (related.data?.hits ?? []).filter((hit) => {
        const body = hit.preview?.replace(/\s+/g, ' ').trim();
        return !body || !direct.some((exact) =>
          hit.bookKey === exact.bookKey && hit.fileSha256 === exact.fileSha256 &&
          (hit.format?.toLowerCase() !== 'pdf' || hit.locator === exact.locator) &&
          exact.preview?.replace(/\s+/g, ' ').includes(body));
      })
    : [];
  const hits = [...direct, ...similar];
  const active = hits.find(
    (h) =>
      h.entityType === preview?.entityType &&
      h.entityKey === preview.entityKey &&
      h.fileSha256 === preview.fileSha256 &&
      h.locator === preview.locator &&
      h.preview === preview.preview,
  );
  const epub = active?.entityType === 'passage' && direct.includes(active) && active.format?.toLowerCase() === 'epub';
  const context = useQuery({
    queryKey: ['globalSearch', 'epub', active?.bookKey, active?.fileSha256, active?.entityKey, term],
    queryFn: ({ signal }) => api.previewSearchEpub(active!, term, signal),
    enabled: epub,
    gcTime: 0,
    retry: false,
    networkMode: 'always',
  });
  const link =
    active &&
    (epub
      ? context.data?.cfi && !context.isError && searchDestination({ ...active, locator: context.data.cfi })
      : searchDestination(active));
  const partial =
    (scope === 'all' || scope === 'passages' || byMeaning) &&
    status &&
    (status.indexing || status.indexError || status.indexedBooks < status.totalBooks ||
      !!status.limitedBooks || !!status.pdfGapBooks);
  const pending = rebuild.isPending || status?.indexing;
  const changePage = (offset: number) => {
    setPage((p) => p + offset);
    setPreview(undefined);
  };
  return (
    <dialog
      ref={dialog}
      data-testid="global-search-modal"
      aria-label="全库搜索"
      className="anx-panel fixed bottom-auto mx-auto mt-0 w-[min(96vw,42rem)] max-w-none overflow-hidden shadow-xl backdrop:bg-black/40"
      onCancel={(e) => {
        e.preventDefault();
        if (pdfPage) setPdfPage(undefined);
        else if (showGaps) setGapOffset(undefined);
        else if (preview) setPreview(undefined);
        else onClose();
      }}
      onClick={(e) => {
        if (e.target === e.currentTarget) onClose();
      }}
    >
      <div className="flex max-h-[inherit] flex-col">
        <header className="flex shrink-0 items-center gap-2 border-b border-[var(--anx-outline-variant)] px-3 py-2">
          <Search size={19} className="text-[var(--anx-primary)]" />
          <input
            ref={input}
            value={query}
            data-testid="global-search-input"
            maxLength={256}
            className="min-w-0 flex-1 bg-transparent py-2 text-base outline-none"
            aria-label="全库关键词"
            placeholder={byMeaning ? '用自己的话查找正文…' : '搜书名、作者、正文、笔记或对话'}
            onKeyDown={(e) => {
              if (e.key === 'Enter' && !e.nativeEvent.isComposing) {
                setTerm(query.trim());
                input.current?.blur();
              }
            }}
            onChange={(e) => {
              if (byMeaning) setTerm('');
              setQuery(e.target.value);
              reset();
            }}
          />
          {byMeaning && (
            <button
              type="button"
              className="p-2 text-sm"
              disabled={!query.trim()}
              onClick={() => setTerm(query.trim())}
            >
              搜索
            </button>
          )}
          {query && (
            <button
              type="button"
              className="p-2 text-sm"
              onClick={() => {
                setQuery('');
                reset();
                input.current?.focus();
              }}
            >
              清空
            </button>
          )}
          <button type="button" aria-label="关闭全库搜索" className="rounded-full p-2" onClick={onClose}>
            <X size={20} />
          </button>
        </header>
        <div hidden={showGaps} className="shrink-0 px-3 py-2">
          <div className="flex flex-wrap gap-0.5">
            {SCOPES.map(([id, label]) => (
              <button
                key={id}
                type="button"
                data-testid={'global-search-scope-' + id}
                aria-pressed={id === scope}
                className="rounded-full px-2.5 py-2 text-[13px] aria-pressed:bg-[var(--anx-primary-container)] aria-pressed:text-[var(--anx-on-primary-container)]"
                onClick={() => {
                  setEncoder('');
                  setScope(id);
                  reset();
                }}
              >
                {label}
              </button>
            ))}
            <button
              type="button"
              className="rounded-full px-2.5 py-2 text-[13px] aria-pressed:bg-[var(--anx-primary-container)] disabled:opacity-45"
              disabled={!semantic.ready}
              aria-pressed={byMeaning}
              onClick={() => {
                setScope('semantic');
                setEncoder(semantic.ready!.key);
                setTerm(query.trim());
                reset();
              }}
            >
              语义
            </button>
            <ManageSemantic />
          </div>
          {byMeaning && (
            <p className="text-xs">
              {unavailable
                ? '模型或索引已变化，仍可查看云库精确匹配。'
                : `${semantic.ready?.title} · ${semantic.ready?.readyBooks}/${semantic.status?.books} 本可查相关段落，最多显示 20 段。`}
            </p>
          )}
          {!byMeaning && (
            <div className="mt-1 flex flex-wrap items-center justify-between gap-1 text-xs text-[var(--anx-on-surface-variant)]">
              <span role="status">
                {status
                  ? '云库正文 ' +
                    status.indexedBooks +
                    '/' +
                    status.totalBooks +
                    ' 本' +
                    (pending
                      ? ' · 正在更新'
                      : status.failedBooks
                        ? ' · ' + status.failedBooks + ' 本不可检索'
                        : ' · ' + status.totalPassages + ' 段')
                  : progress.isError
                    ? '无法获取索引状态'
                    : '正在核对索引…'}
              </span>
              <button
                type="button"
                data-testid="global-search-reindex-btn"
                disabled={pending || semantic.status?.running}
                onClick={() => rebuild.mutate()}
                className="flex items-center gap-1 rounded-full px-2 py-2 text-[var(--anx-primary)] disabled:opacity-70"
              >
                <RefreshCw size={13} className={pending ? 'animate-spin' : ''} />
                {pending ? '更新中' : '更新关键词索引'}
              </button>
            </div>
          )}
          {!!status?.pdfGapBooks && !preview && !showGaps && (
            <button
              type="button"
              className="block py-1 text-left text-xs text-[var(--anx-primary)] underline"
              onClick={() => {
                input.current?.blur();
                setRangeLimit(40);
                setGapOffset(0);
              }}
            >
              {status.pdfGapBooks} 本 PDF 有 {status.pdfGapPages} 页文字不足，查看书名和页码
            </button>
          )}
          {!byMeaning && !!status?.limitedBooks && (
            <p className="text-xs">{status.limitedBooks} 本未完整提取，部分正文可能漏搜。</p>
          )}
          {!byMeaning && (rebuild.isError || status?.indexError) && (
            <div role="alert" className="text-xs">
              索引更新失败，请检查云库连接后重试。
            </div>
          )}
        </div>
        <div
          key={term + scope + page}
          hidden={showGaps || (!!preview && !search.isError)}
          className="min-h-0 overflow-y-auto overscroll-contain px-3 pb-3 text-sm [overflow-wrap:anywhere]"
        >
          {byMeaning && !ready ? (
            <p className="p-3">输入问题，按回车或点击搜索。</p>
          ) : !query.trim() ? (
            <p className="p-6 text-center opacity-75">可直接查书名、笔记和会话。要查新书或改过的正文，请先更新关键词索引。</p>
          ) : !ready || search.isLoading ? (
            <p className="p-5 text-center">正在查找…</p>
          ) : search.isError && !similar.length ? (
            <div role="alert" className="p-5 text-center">
              暂时无法搜索。
              <button
                className="p-2 underline"
                onClick={() => {
                  setPreview(undefined);
                  void search.refetch();
                }}
              >
                重试
              </button>
            </div>
          ) : (
            <>
              {partial && (
                <p className="pb-2 text-xs opacity-80">
                  仅检索已更新的正文。
                  {pending
                    ? '完成后会自动更新。'
                    : status?.pdfGapBooks
                      ? 'PDF 缺少文字的部分可能漏搜。'
                      : status?.pendingBooks ? '有未建或过期的索引，请手动更新。' : '请检查原件、文字层或提取上限。'}
                </p>
              )}
              {exact && (
                <h3 className="py-2 font-semibold">
                  精确匹配{status && ` · 云库已索引 ${status.indexedBooks}/${status.totalBooks} 本`}
                </h3>
              )}
              {search.isError && (
                <p role="alert">无法查找精确匹配。
                  <button className="p-2 underline" onClick={() => void search.refetch()}>重试</button>
                </p>
              )}
              {!search.isError && direct.length === 0 && (
                <p className="p-5 text-center">{byMeaning ? '已查正文中没有精确匹配。' :
                  partial ? '已索引内容中暂无匹配。' : '未找到匹配结果。'}</p>
              )}
              {hits.map((h, i) => {
                const [Icon, label] = BADGES[h.entityType];
                return (
                  <div key={h.entityType + h.entityKey}>
                    {byMeaning && i === direct.length && <h3 className="py-2 font-semibold">相关段落</h3>}
                  <button
                    type="button"
                    data-testid={'global-search-hit-' + i}
                    onClick={() => setPreview(h)}
                    className="mb-2 block w-full rounded-xl border border-[var(--anx-outline-variant)] bg-[var(--anx-surface)] p-3 text-left"
                  >
                    <span className="flex min-w-0 items-center gap-2">
                      {h.entityType === 'book' && h.coverSha256 && (
                        <img
                          key={h.coverSha256}
                          src={bookCoverUrl(h)}
                          alt=""
                          loading="lazy"
                          className="h-10 w-7 shrink-0 rounded object-cover"
                          onError={(event) => { event.currentTarget.hidden = true; }}
                        />
                      )}
                      <span className="flex shrink-0 items-center gap-1 text-xs text-[var(--anx-primary)]">
                        <Icon size={14} />
                        {label}
                      </span>
                      <strong className="truncate">{h.title || '未命名'}</strong>
                      <span className="ml-auto max-w-[42%] truncate text-xs opacity-70">{h.chapter}</span>
                    </span>
                    <span className="mt-1.5 line-clamp-2 text-[13px] leading-relaxed">
                      {h.snippet.pre}
                      {h.snippet.match && (
                        <mark className="rounded bg-amber-300 px-0.5 text-black">{h.snippet.match}</mark>
                      )}
                      {h.snippet.post}
                    </span>
                  </button>
                  </div>
                );
              })}
              {byMeaning && !page && !unavailable && !similar.length && (
                <div className="py-2">
                  <h3 className="py-2 font-semibold">相关段落</h3>
                  {related.isError ? (
                    <p role="alert">无法查找相关段落。
                      <button className="p-2 underline" onClick={() => void related.refetch()}>重试</button>
                    </p>
                  ) : related.isLoading ? '正在查找相关段落…' : '没有更多相关段落。'}
                </div>
              )}
              {(page > 0 || search.data?.hasMore) && (
                <footer className="flex items-center justify-center gap-4">
                  <button disabled={!page} className="p-2 disabled:opacity-40" onClick={() => changePage(-1)}>
                    上一页
                  </button>
                  {byMeaning && '精确匹配 · '}第 {page + 1} 页
                  <button
                    disabled={!search.data?.hasMore}
                    className="p-2 disabled:opacity-40"
                    onClick={() => changePage(1)}
                  >
                    下一页
                  </button>
                </footer>
              )}
            </>
          )}
        </div>
        {showGaps && (
          <article
            data-testid="global-search-pdf-gaps"
            className="flex min-h-0 flex-col px-3 pb-3 text-sm [overflow-wrap:anywhere]"
          >
            <div
              key={String(gapOffset) + ':' + pdfPage?.page}
              className="min-h-0 overflow-auto rounded-xl bg-[var(--anx-surface)] p-3"
            >
              {gaps.isError ? (
                <button role="alert" className="p-2 underline" onClick={() => void gaps.refetch()}>
                  无法获取页码，点击重试
                </button>
              ) : !gaps.data ? (
                <p>正在核对文字不足的页面…</p>
              ) : pdfPage ? (
                selectedPdf && selectedRange ? (
                  <PdfGapPreview
                    title={selectedPdf.title}
                    bookKey={pdfPage.bookKey}
                    sha={pdfPage.sha}
                    page={pdfPage.page}
                    range={selectedRange}
                    change={(page) => setPdfPage({ ...pdfPage, page })}
                    key={pdfPage.page}
                  />
                ) : (
                  <p>书籍或文字层已更新，请返回重新选择。</p>
                )
              ) : (
                <>
                  <h3 className="font-semibold">PDF 中可能漏搜的页面</h3>
                  <p className="my-2 text-xs leading-relaxed">
                    每页可提取的字母、汉字和数字不足 10
                    个，可能是扫描页，也可能是空白页或扉页。点页码预览不会改变进度。局部校正不会单独进入正文索引。
                    请在书内使用「识别与校正」补充整页文字。完成识别或保存校正后，手动更新索引，或等待已设置的定时任务。
                  </p>
                  {!gaps.data.books.length && <p>目前没有需要核对的页面。</p>}
                  {gaps.data.books.map((book) => (
                    <section key={book.bookKey} className="border-t border-[var(--anx-outline-variant)] py-2">
                      <strong>{book.title || '未命名'}</strong>
                      <p className="my-1 text-xs opacity-70">
                        {book.gapPages} / {book.totalPages} 页文字不足 · 版本 {book.fileSha256.slice(0, 8)}
                      </p>
                      <div className="flex flex-wrap gap-1">
                        {book.ranges.slice(0, rangeLimit).map(([first, last, kind]) => (
                          <button
                            key={first}
                            className="rounded-lg border border-[var(--anx-outline-variant)] px-2 py-2 text-xs"
                            onClick={() =>
                              setPdfPage({ bookKey: book.bookKey, sha: book.fileSha256, page: first })
                            }
                          >
                            第 {first === last ? first : first + '–' + last} 页 · {gapLabel[kind]}
                          </button>
                        ))}
                        {book.ranges.length > rangeLimit && (
                          <button
                            className="p-2 text-xs underline"
                            onClick={() => setRangeLimit((n) => n + 40)}
                          >
                            显示更多页码
                          </button>
                        )}
                      </div>
                    </section>
                  ))}
                  {(gapOffset > 0 || gaps.data.hasMore) && (
                    <div className="flex justify-around">
                      <button
                        className="p-2 disabled:opacity-40"
                        disabled={!gapOffset}
                        onClick={() => setGapOffset(Math.max(0, gapOffset - 5))}
                      >
                        上一组
                      </button>
                      <button
                        className="p-2 disabled:opacity-40"
                        disabled={!gaps.data.hasMore}
                        onClick={() => setGapOffset(gapOffset + gaps.data.books.length)}
                      >
                        下一组
                      </button>
                    </div>
                  )}
                </>
              )}
            </div>
            <footer className="mt-2 flex shrink-0 flex-wrap items-center justify-between gap-1">
              <button
                className="flex items-center gap-1 p-2"
                onClick={() => (pdfPage ? setPdfPage(undefined) : setGapOffset(undefined))}
              >
                <ArrowLeft size={16} />
                {pdfPage ? '返回页码' : '返回搜索'}
              </button>
              {pdfPage && selectedRange && !gaps.isError && (
                <button
                  className="rounded-full bg-[var(--anx-primary)] px-4 py-2 text-[var(--anx-on-primary)]"
                  onClick={() => {
                    const params = new URLSearchParams({
                      sha: pdfPage.sha,
                      cfi: `epubcfi(/6/${pdfPage.page * 2})`,
                    });
                    onClose();
                    navigate('/read/' + encodeURIComponent(pdfPage.bookKey) + '?' + params);
                  }}
                >
                  从这里继续读
                </button>
              )}
            </footer>
          </article>
        )}
        {preview && !search.isError && (
          <article
            data-testid="global-search-preview"
            className="flex min-h-0 flex-col px-3 pb-3 text-sm [overflow-wrap:anywhere]"
          >
            <div className="min-h-0 overflow-auto rounded-xl bg-[var(--anx-surface)] p-4">
              {active ? (
                <>
                  <h3 className="font-semibold">{active.title || '未命名'}</h3>
                  <p className="mt-1 text-xs opacity-75">
                    {active.chapter} {active.format?.toUpperCase()} {active.fileSha256?.slice(0, 8)}
                  </p>
                  {epub && context.data?.before && (
                    <details className="my-2 text-sm">
                      <summary className="cursor-pointer">查看上文</summary>
                      <p className="whitespace-pre-wrap">
                        {context.data.hasEarlier ? '…' : ''}
                        {context.data.before}
                      </p>
                    </details>
                  )}
                  <blockquote className="mt-3 select-text whitespace-pre-wrap leading-relaxed">
                    {highlight(active)}
                  </blockquote>
                  {epub && context.data?.after && (
                    <details className="my-2 text-sm">
                      <summary className="cursor-pointer">查看下文</summary>
                      <p className="whitespace-pre-wrap">
                        {context.data.after}
                        {context.data.hasLater ? '…' : ''}
                      </p>
                    </details>
                  )}
                  {!link && (
                    <p role="status" className="mt-3 text-xs">
                      {epub && context.isLoading
                        ? '正在核对原文位置…'
                        : epub
                          ? '未能确认原文位置，保留当前阅读进度。'
                          : '缺少可打开的原件或有效位置，当前只能预览。'}
                    </p>
                  )}
                </>
              ) : (
                <p>结果已更新，请返回列表重新选择。</p>
              )}
            </div>
            <footer className="mt-2 flex shrink-0 flex-wrap items-center justify-between gap-1">
              <button className="flex items-center gap-1 p-2" onClick={() => setPreview(undefined)}>
                <ArrowLeft size={16} />
                返回结果
              </button>
              {active && link && (
                <button
                  type="button"
                  data-testid="global-search-continue"
                  className="rounded-full bg-[var(--anx-primary)] px-4 py-2 text-[var(--anx-on-primary)]"
                  onClick={() => {
                    onClose();
                    // Related text comes from the book, so pass it only in
                    // navigation state, without adding it to a request URL.
                    const quote = active.format?.toLowerCase() === 'pdf' && similar.includes(active)
                      ? active.preview?.trim().split(/\n/)[0]?.slice(0, 100) : undefined;
                    navigate(link, quote ? { state: { pdfSearchQuote: quote } } : undefined);
                  }}
                >
                  {active.entityType === 'ai_session'
                    ? '打开对话'
                    : active.entityType === 'book'
                      ? '打开书籍'
                      : '从这里继续读'}
                </button>
              )}
            </footer>
          </article>
        )}
      </div>
    </dialog>
  );
}

const gapLabel = { empty: '未提取到文字', sparse: '文字较少', partial: '仅局部校正' };

function PdfGapPreview({
  title,
  bookKey,
  sha,
  page,
  range,
  change,
}: {
  title: string;
  bookKey: string;
  sha: string;
  page: number;
  range: [number, number, keyof typeof gapLabel];
  change: (page: number) => void;
}) {
  const [failed, setFailed] = useState(false);
  const [first, last, kind] = range;
  return (
    <>
      <h3 className="font-semibold">{title || '未命名'}</h3>
      <p className="mt-1 text-xs opacity-75">
        第 {page} 页 · {gapLabel[kind]} · 版本 {sha.slice(0, 8)}
      </p>
      <p className="my-2 text-xs">预览不会改变进度。如需补充文字，进入书内使用「识别与校正」，再保存校正。</p>
      {first !== last && (
        <div className="mb-2 flex items-center justify-between">
          <button
            className="p-2 disabled:opacity-40"
            disabled={page === first}
            onClick={() => change(page - 1)}
          >
            上一页
          </button>
          <form
            onSubmit={(event) => {
              event.preventDefault();
              const value = Number(new FormData(event.currentTarget).get('page'));
              if (Number.isInteger(value) && value >= first && value <= last) change(value);
            }}
          >
            <input
              name="page"
              aria-label="预览页码"
              type="number"
              className="w-16 rounded border p-1"
              min={first}
              max={last}
              defaultValue={page}
              required
            />
            <button className="p-2">预览</button>
          </form>
          <button
            className="p-2 disabled:opacity-40"
            disabled={page === last}
            onClick={() => change(page + 1)}
          >
            下一页
          </button>
        </div>
      )}
      {failed ? (
        <p role="alert">无法预览此页，请检查连接或返回核对版本。</p>
      ) : (
        <img
          className="mx-auto max-w-full"
          alt={`第 ${page} 页预览`}
          src={libraryUrl(
            `/api/pdf/${encodeURIComponent(bookKey)}/thumbnail/${page}?sha=${encodeURIComponent(sha)}`,
          )}
          onError={() => setFailed(true)}
        />
      )}
    </>
  );
}
