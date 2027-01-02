import { BookCabinetButton } from './CabinetDialogs';
import { indexedPassage, useSearchPassages } from './SearchPassages';
import { newSearchDraft } from '../api/useChatDraft';
import { PdfOriginalPages } from '../reader/PdfOriginalPages';
import { pdfSearchTarget } from '../reader/pdfSearch';
import { highlightedExcerpt, isTextEdition, useSearchSource } from './SearchSource';
import { MoreSemanticResults, resultId, searchPageSize as PAGE_SIZE, useSemanticResults } from './SemanticResults';
import { useSemanticIndex } from './SemanticIndex';
import { keywordGap, SearchCoverage, useSemanticGap } from './SearchCoverage';
import { useEffect, useRef, useState } from 'react';
import { useQuery } from '@tanstack/react-query';
import { ArrowLeft, BookOpen, FileText, Search, Sparkles, StickyNote, X } from 'lucide-react';
import { useNavigate } from 'react-router-dom';
import { api, bookCoverUrl } from '../api/client';
import type { SearchHit } from '../api/types';
import { extractPdfPageNumber, parseComicProgress, pdfReadingLocator } from '../reader/locators';

const SCOPES = [
  ['all', '全部'],
  ['books', '书目'],
  ['passages', '正文'],
  ['notes', '笔记与想法'],
  ['ai', 'AI 对话'],
] as const;
const BADGES = {
  book: [BookOpen, '书目'],
  passage: [FileText, '正文'],
  note: [StickyNote, '笔记'],
  ai_session: [Sparkles, 'AI 对话'],
} as const;

export function searchDestination(hit: SearchHit, verifiedCfi?: string) {
  if (hit.entityType === 'ai_session') {
    const params = new URLSearchParams({ session: hit.entityKey });
    if (hit.messageId) params.set('message', hit.messageId);
    if (hit.answerId) params.set('answer', hit.answerId);
    if (hit.messageId && hit.start != null && hit.end != null) {
      params.set('hitStart', String(hit.start));
      params.set('hitEnd', String(hit.end));
    }
    return '/ai?' + params;
  }
  const format = hit.format?.toLowerCase();
  if (
    !hit.bookKey ||
    !hit.fileSha256 ||
    !format ||
    (!['pdf', 'epub', 'cbz'].includes(format) && !isTextEdition(format))
  )
    return;
  const params = new URLSearchParams({ sha: hit.fileSha256 });
  if (hit.entityType !== 'book') {
    const cfi = (verifiedCfi ?? hit.locator).trim();
    if (!cfi) return;
    if (format === 'pdf') {
      if (!extractPdfPageNumber(cfi)) return;
    } else if (format === 'cbz') {
      if (!parseComicProgress(cfi).total) return;
    } else if (format !== 'epub') {
      if ((!verifiedCfi && hit.entityType !== 'note') || !/^epubcfi\(\/6\/\d+[^\r\n]*\)$/.test(cfi)) return;
    } else if (
      /^(?:[a-z][a-z0-9+.-]*:|[\\/])/i.test(cfi) ||
      (hit.entityType === 'note' && !cfi.startsWith('epubcfi('))
    )
      return;
    params.set('cfi', format === 'pdf' ? pdfReadingLocator(cfi) : cfi);
  }
  return '/read/' + encodeURIComponent(hit.bookKey) + '?' + params;
}

export function useSearchShortcut(open?: () => void) {
  useEffect(() => {
    if (!open) return;
    const onKey = (event: KeyboardEvent) => {
      if (event.defaultPrevented || event.isComposing || event.repeat || event.altKey || event.shiftKey ||
          !(event.ctrlKey || event.metaKey) || event.key.toLowerCase() !== 'k' ||
          document.querySelector('dialog[open]')) return;
      event.preventDefault();
      open();
    };
    window.addEventListener('keydown', onKey);
    return () => window.removeEventListener('keydown', onKey);
  }, [open]);
}

type SearchProps = { onClose: () => void; initialQuery?: string; rememberShelf?: () => string };

export function GlobalSearchModal({ open, ...props }: SearchProps & { open: boolean }) {
  return open ? <SearchDialog {...props} /> : null;
}

function SearchDialog({ onClose, initialQuery = '', rememberShelf }: SearchProps) {
  const navigate = useNavigate();
  const dialog = useRef<HTMLDialogElement>(null);
  const input = useRef<HTMLInputElement>(null);
  const [query, setQuery] = useState(initialQuery);
  const [term, setTerm] = useState(initialQuery.trim());
  const [scope, setScope] = useState('all');
  const semantic = useSemanticIndex();
  const [encoder, setEncoder] = useState('');
  const byMeaning = scope === 'semantic';
  const exact = byMeaning || scope === 'passages';
  const unavailable = byMeaning && (!encoder || encoder !== semantic.ready?.key);
  const [offsets, setOffsets] = useState([0]);
  const page = offsets.length - 1;
  const offset = offsets[page];
  const [expanded, setExpanded] = useState(false);
  const [preview, setPreview] = useState<SearchHit>();
  const ready = query.trim() === term && !!term;
  const submit = () => {
    if (byMeaning) setEncoder(semantic.model?.key ?? '');
    setTerm(query.trim());
  };
  const reset = () => {
    setExpanded(false);
    setPreview(undefined);
    setOffsets([0]);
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
  const search = useQuery({
    queryKey: ['globalSearch', ready ? term : '', exact ? 'passages' : scope, offset],
    queryFn: ({ signal }) =>
      api.searchLibrary(
        {
          q: term,
          scope: byMeaning ? 'passages' : scope,
          exact: exact || undefined,
          offset,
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
  const related = useSemanticResults(term, encoder, byMeaning && ready && !unavailable);
  const status = ready ? search.data?.status : undefined;
  // Deployments predating the exact flag may return scattered words.
  // Never present such results as literal matches.
  const normalize = (value: string) => value.replace(/\s+/g, ' ').trim().toLowerCase();
  const needle = normalize(term);
  const direct = ready && !search.isError
    ? (search.data?.hits ?? []).filter((hit) => !exact || !!hit.anchor ||
        normalize(hit.preview || Object.values(hit.snippet).join('')).includes(needle))
    : [];
  const similar = related.hits.filter((hit) => {
    // Older indexes did not return anchors. Compare text only for those
    // responses so repeated paragraphs with distinct positions stay visible.
    if (hit.anchor) return !direct.some((exact) => resultId(exact) === resultId(hit));
    const body = hit.preview?.replace(/\s+/g, ' ').trim();
    return !body || !direct.some((exact) =>
      hit.bookKey === exact.bookKey && hit.fileSha256 === exact.fileSha256 &&
      (hit.format?.toLowerCase() !== 'pdf' || hit.locator === exact.locator) &&
      exact.preview?.replace(/\s+/g, ' ').includes(body));
  });
  const fold = direct.length > 2 && similar.length > 0;
  const originals = fold && !expanded ? direct.slice(0, 2) : direct;
  const hits = [...originals, ...similar];
  const active = preview && [...direct, ...similar].find(
    (h) => resultId(h) === resultId(preview) && h.locator === preview.locator && h.preview === preview.preview,
  );
  const source = useSearchSource(active, term, !!active && direct.includes(active));
  const link = active && (active.entityType !== 'passage' || source.locator)
    && searchDestination(active, source.locator ?? undefined);
  const gap = useSemanticGap(semantic, encoder, related.error);
  const keywordCoverage = (scope === 'all' || exact) && keywordGap(status);
  const coverage = [
    keywordCoverage,
    byMeaning && ready && gap,
  ].filter(Boolean).join('，');
  const leaveSearch = () => {
    const shelfPage = rememberShelf?.();
    onClose();
    return shelfPage;
  };
  const selection = useSearchPassages((quotes) => {
    const searchSlot = newSearchDraft(quotes);
    if (!searchSlot) throw Error();
    const shelfPage = leaveSearch();
    navigate('/ai?session=', { state: { searchSlot, shelfPage } });
  });
  const quote = active?.format?.toLowerCase() === 'pdf' && active.entityType === 'passage'
    ? pdfSearchTarget(active) : undefined;
  const readResult = (locator?: string) => {
    if (!active || !link) return;
    const destination = locator ? searchDestination(active, locator) : link;
    if (!destination) return;
    const shelfPage = leaveSearch();
    // Never replay the original match on a neighbouring page.
    const focused = quote && (!locator || locator === pdfReadingLocator(active.locator));
    navigate(destination, {
      state: { ...(shelfPage && { shelfPage }), ...(focused && { pdfSearchQuote: quote }) },
    });
  };
  const changePage = (direction: number) => {
    setExpanded(false);
    const next = search.data?.nextOffset ?? offset + (search.data?.count || PAGE_SIZE);
    setOffsets(direction > 0 ? [...offsets, next] : offsets.slice(0, -1));
    setPreview(undefined);
  };
  return (
    <dialog
      ref={dialog}
      data-testid="global-search-modal"
      aria-label="全库搜索"
      className="anx-panel fixed bottom-auto mx-auto mt-0 w-[min(96vw,42rem)] max-w-none overflow-hidden shadow-xl backdrop:bg-black/40"
      onCancel={(e) => {
        if (e.target !== e.currentTarget) return;
        e.preventDefault();
        if (preview) setPreview(undefined);
        else onClose();
      }}
      onClick={(e) => {
        if (e.target === e.currentTarget) onClose();
      }}
    >
      <div className="flex max-h-[inherit] flex-col">
        <header className="flex shrink-0 items-center gap-2 border-b border-[var(--anx-outline-variant)] px-3 py-2">
          {rememberShelf ? (
            <button type="button" aria-label="返回书架" title="返回书架" className="flex shrink-0 items-center gap-1 py-2 text-sm text-[var(--anx-primary)]" onClick={onClose}>
              <ArrowLeft size={18} /><span className="hidden sm:inline">返回书架</span>
            </button>
          ) : <Search size={19} className="shrink-0 text-[var(--anx-primary)]" />}
          <span className="shrink-0 text-sm font-medium text-[var(--anx-primary)]">全库</span>
          <input
            ref={input}
            value={query}
            data-testid="global-search-input"
            className="min-w-0 flex-1 rounded-lg bg-[var(--anx-surface)] px-2 py-2 text-base"
            aria-label="全库关键词"
            placeholder={byMeaning ? '用自己的话查找正文…' : '搜书名、作者、正文、笔记或对话'}
            onKeyDown={(e) => {
              if (e.key === 'Enter' && !e.nativeEvent.isComposing) {
                submit();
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
              className="shrink-0 px-1 py-2 text-sm"
              disabled={!query.trim()}
              onClick={submit}
            >
              搜索
            </button>
          )}
          {query && (
            <button
              type="button"
              className="shrink-0 px-1 py-2 text-sm"
              onClick={() => {
                setQuery('');
                reset();
                input.current?.focus();
              }}
            >
              清空
            </button>
          )}
          <button type="button" aria-label="关闭全库搜索" className="shrink-0 rounded-full p-2" onClick={onClose}>
            <X size={20} />
          </button>
        </header>
        <div className="shrink-0 px-3 py-1">
          <div className="flex flex-wrap gap-0.5">
            {SCOPES.map(([id, label]) => (
              <button
                key={id}
                type="button"
                data-testid={'global-search-scope-' + id}
                aria-pressed={id === scope || (id === 'passages' && byMeaning)}
                className="rounded-full px-1.5 py-2 text-[13px] sm:px-2.5 aria-pressed:bg-[var(--anx-primary-container)] aria-pressed:text-[var(--anx-on-primary-container)]"
                onClick={() => {
                  setEncoder('');
                  setScope(id);
                  reset();
                }}
              >
                {label}
              </button>
            ))}
          </div>
          {exact && (
            <div className="flex gap-1 text-xs" role="group" aria-label="正文检索方式">
              <button
                type="button"
                className="rounded-xl px-3 py-2 aria-pressed:bg-[var(--anx-primary-container)] aria-pressed:text-[var(--anx-on-primary-container)]"
                aria-pressed={!byMeaning}
                onClick={() => {
                  setEncoder('');
                  setScope('passages');
                  reset();
                }}
              >
                关键词
              </button>
              <button
                type="button"
                className="rounded-xl px-3 py-2 aria-pressed:bg-[var(--anx-primary-container)] aria-pressed:text-[var(--anx-on-primary-container)] disabled:opacity-45"
                disabled={semantic.query.isLoading}
                aria-pressed={byMeaning}
                onClick={() => {
                  setScope('semantic');
                  setEncoder(semantic.model?.key ?? '');
                  setTerm(query.trim());
                  reset();
                }}
              >
                语义
              </button>
            </div>
          )}
        </div>
        <div
          key={term + scope + page}
          hidden={!!preview}
          className="min-h-0 overflow-y-auto overscroll-contain px-3 pb-3 text-sm [overflow-wrap:anywhere]"
        >
          {byMeaning && !ready ? (
            <p className="p-3">输入问题，按回车或点击搜索。</p>
          ) : !query.trim() ? (
            <p className="p-6 text-center opacity-75">输入关键词，在全库查找。</p>
          ) : !ready || search.isLoading ? (
            <p className="p-5 text-center">正在查找…</p>
          ) : search.isError && !byMeaning ? (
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
              {status && (scope === 'all' || exact) && !keywordCoverage &&
                <p className="text-xs opacity-80">关键词可查 {status.indexedBooks} / {status.totalBooks} 本</p>}
              {byMeaning && semantic.ready && !gap &&
                <p className="text-xs opacity-80">语义可查 {semantic.ready.readyBooks} / {semantic.status?.books} 本</p>}
              <SearchCoverage reason={coverage} leave={leaveSearch} />
              {search.data?.total != null && <p className="text-xs opacity-80">
                {exact ? '精确匹配' : '命中'} {search.data.total} 处
                {search.data.matchedBooks != null && `，分布在 ${search.data.matchedBooks} 本书中`}
              </p>}
              {exact && <h3 className="py-2 font-semibold">精确匹配</h3>}
              {search.isError && (
                <p role="alert">无法查找精确匹配。
                  <button className="p-2 underline" onClick={() => void search.refetch()}>重试</button>
                </p>
              )}
              {!search.isError && direct.length === 0 && (
                <p className="p-5 text-center">
                  {exact && status && !status.indexedBooks
                    ? '当前没有可查原句的正文。'
                    : byMeaning ? '已查正文中没有精确匹配。'
                    : coverage ? '已索引内容中暂无匹配。' : '未找到匹配结果。'}
                </p>
              )}
              {hits.map((h, i) => {
                const [Icon, label] = BADGES[h.entityType];
                return (
                  <div key={(i < originals.length ? 'direct:' : 'related:') + resultId(h)}>
                    {byMeaning && i === originals.length && (
                      <>
                        {fold && (
                          <button type="button" className="py-2 text-xs text-[var(--anx-primary)] underline"
                            aria-expanded={expanded} onClick={() => setExpanded(!expanded)}>
                            {expanded ? '收起原句' : `查看本页全部 ${direct.length} 处原句`}
                          </button>
                        )}
                        <h3 className="py-2 font-semibold">相关段落</h3>
                      </>
                    )}
                    <div className="flex min-w-0 items-stretch">
                    {selection.checkbox(indexedPassage(h))}
                    <button
                      type="button"
                      data-testid={'global-search-hit-' + i}
                      onClick={() => setPreview(h)}
                      className="mb-2 block min-w-0 flex-1 rounded-xl border border-[var(--anx-outline-variant)] bg-[var(--anx-surface)] p-3 text-left"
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
                        <span className="ml-auto max-w-[42%] truncate text-xs opacity-70">{h.chapter}
                          {h.turn != null && ` · 第 ${h.turn} 轮`}
                          {h.version != null && ` · ${h.role === 'user' ? '提问' : '回答'} ${h.version}`}
                        </span>
                      </span>
                      <span className="mt-1.5 line-clamp-2 text-[13px] leading-relaxed">
                        {h.snippet.pre}
                        {h.snippet.match && (
                          <mark className="rounded bg-amber-300 px-0.5 text-black">{h.snippet.match}</mark>
                        )}
                        {h.snippet.post}
                      </span>
                    </button>
                    {h.entityType === 'book' && h.format && (
                      <div className="mb-2 ml-1 flex shrink-0 items-center">
                        <BookCabinetButton compact book={{ bookKey: h.bookKey, title: h.title, format: h.format }} />
                      </div>
                    )}
                    </div>
                  </div>
                );
              })}
              {byMeaning && !unavailable && !similar.length && (
                <div className="py-2">
                  <h3 className="py-2 font-semibold">相关段落</h3>
                  {related.isError ? (
                    <p role="alert">无法查找相关段落。
                      <button className="p-2 underline" onClick={() => void related.refetch()}>重试</button>
                    </p>
                  ) : related.isLoading ? '正在查找相关段落…' : '没有更多相关段落。'}
                </div>
              )}
              {byMeaning && !unavailable && <MoreSemanticResults results={related} />}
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
        {!preview && selection.bar}
        {preview && (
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
                  {source.before}
                  <blockquote className="mt-3 select-text whitespace-pre-wrap leading-relaxed">
                    {highlightedExcerpt(active.preview || Object.values(active.snippet).join(''),
                      active.snippet.match, active.matchOffset)}
                  </blockquote>
                  {source.after}
                  {!link && !source.after && (
                    <p role="status" className="mt-3 text-xs">缺少可打开的原件或有效位置，当前只能预览。</p>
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
              {active && link && active.format?.toLowerCase() === 'pdf' && active.entityType !== 'book' && (
                <PdfOriginalPages bookKey={active.bookKey} sha={active.fileSha256}
                  locator={active.locator} content={active.preview} match={quote} onRead={readResult} />
              )}
              {active && link && (
                <button
                  type="button"
                  data-testid="global-search-continue"
                  className="rounded-full bg-[var(--anx-primary)] px-4 py-2 text-[var(--anx-on-primary)]"
                  onClick={() => readResult()}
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
