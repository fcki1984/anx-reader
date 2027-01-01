import type { DraftQuote } from '../api/chatDraftParts';
import { indexedPassage, useSearchPassages } from './SearchPassages';
import { useState, type ReactNode } from 'react';
import { MoreSemanticResults, resultId, useSemanticResults } from './SemanticResults';
import { useSearchSource } from './SearchSource';
import type { SearchHit } from '../api/types';
import { PdfOriginalPages } from '../reader/PdfOriginalPages';
import { pdfSearchTarget } from '../reader/pdfSearch';
import { SearchPreview } from '../reader/BookNavigation';
import { useSemanticIndex } from './SemanticIndex';
import { SearchCoverage, useSemanticGap } from './SearchCoverage';

const choice = 'rounded-full px-3 py-2 aria-pressed:bg-[var(--anx-primary-container)] aria-pressed:text-[var(--anx-on-primary-container)] disabled:opacity-45';

type Props = {
  bookKey: string;
  sha?: string | null;
  query: string;
  change: (text: string) => void;
  search: () => void;
  disabled?: boolean;
  placeholder: string;
  autoFocus?: boolean;
  open: (hit: SearchHit, pageLocator?: string) => void;
  matchCount: number;
  ask?: (quotes: DraftQuote[]) => void;
  resolve?: (hit: SearchHit, term: string) => Promise<DraftQuote | undefined>;
  children: (compact: boolean, checkbox: ReturnType<typeof useSearchPassages>['checkbox']) => ReactNode;
};

// Search the open edition directly in Foliate or PDF.js, even if the cloud
// index is missing. A semantic query only supplements those literal results.
export function SemanticBookSearch({
  bookKey, sha, query, change, search, disabled, placeholder, autoFocus, open, matchCount, children, ask, resolve,
}: Props) {
  const selection = useSearchPassages((quotes) => ask?.(quotes));
  const semantic = useSemanticIndex(bookKey);
  const [encoder, setEncoder] = useState<string>();
  const [term, setTerm] = useState('');
  const [preview, setPreview] = useState<SearchHit>();
  const [expanded, setExpanded] = useState(false);
  const byMeaning = encoder !== undefined;
  const text = query.trim();
  const submitted = !!term && term === text;
  const enabled = submitted && !!encoder && encoder === semantic.ready?.key && !!sha;
  const submit = (meaning: boolean) => {
    setExpanded(false);
    setPreview(undefined);
    if (meaning) setEncoder(semantic.model?.key ?? '');
    if (disabled || !text) return;
    setTerm(text);
    search();
  };
  const results = useSemanticResults(term, encoder, enabled, bookKey, sha);
  const gap = useSemanticGap(semantic, encoder ?? '', results.error);
  const related = results.hits;
  // Some frequent phrases have thousands of exact matches. Keep the
  // supplementary results within reach without discarding the full list.
  const fold = !!related?.length && matchCount > 2;
  const current = preview && related.find((hit) => resultId(hit) === resultId(preview));
  const source = useSearchSource(current, term);
  return (
    <>
      {(semantic.status?.books !== 0 || byMeaning) && (
        <div role="group" aria-label="书内检索方式" className="flex items-center gap-1 px-2 pt-1 text-xs">
          <button type="button" className={choice} aria-pressed={!byMeaning} onClick={() => {
            setEncoder(undefined);
            setPreview(undefined);
          }}>
            关键词
          </button>
          <button
            type="button"
            className={choice}
            aria-pressed={byMeaning}
            disabled={semantic.query.isLoading}
            onClick={() => {
              // Changing mode with text is an explicit search. Keep an
              // existing literal run intact while the related results load.
              if (!submitted) return submit(true);
              setEncoder(semantic.model?.key ?? '');
              setExpanded(false);
              setPreview(undefined);
            }}
          >
            语义
          </button>
        </div>
      )}
      <form className="flex gap-2 p-2" onSubmit={(event) => {
        event.preventDefault();
        submit(byMeaning);
      }}>
        <input
          className="min-h-10 min-w-0 flex-1 rounded-xl border border-[var(--anx-outline-variant)] bg-[var(--anx-surface)] px-3 text-sm"
          autoFocus={autoFocus}
          aria-label={byMeaning ? '书内语义问题' : '书内关键词'}
          placeholder={byMeaning ? '用自己的话查找正文…' : placeholder}
          value={query}
          onChange={(event) => {
            setTerm('');
            setPreview(undefined);
            change(event.target.value);
          }}
        />
        <button type="submit" className="shrink-0 rounded-xl bg-[var(--anx-primary)] px-3 text-sm text-[var(--anx-on-primary)] disabled:opacity-45"
          disabled={disabled || !text}>
          搜索
        </button>
      </form>
      <div className="min-h-0 flex-1 space-y-2 overflow-auto px-2 pb-3 text-sm [overflow-wrap:anywhere]">
        {byMeaning && submitted && (
          <>
            <SearchCoverage reason={sha ? gap : '无法核对原书版本，暂时不能查找相关段落'} />
            <h3 className="font-semibold">精确匹配</h3>
          </>
        )}
        {children(fold && !expanded, selection.checkbox)}
        {fold && (
          <button type="button" className="py-2 text-xs text-[var(--anx-primary)] underline"
            aria-expanded={expanded} onClick={() => setExpanded(!expanded)}>
            {expanded ? '收起原句' : `查看全部 ${matchCount} 处原句`}
          </button>
        )}
        {enabled && (
          <>
            <h3 className="font-semibold">相关段落</h3>
            {results.isLoading && <p>正在查找相关段落…</p>}
            {results.isError && !results.isFetchNextPageError && <p role="alert">无法查找相关段落。
              <button type="button" className="p-2 underline" onClick={() => void results.refetch()}>重试</button>
            </p>}
            {results.isSuccess && !related.length && <p>未找到当前版本的相关段落。</p>}
            {related.map((hit) => {
              const choice = ask && resolve && indexedPassage(hit);
              return <div key={resultId(hit)} className="flex min-w-0 items-stretch">
              {choice && resolve && selection.checkbox({ ...choice, read: () => resolve(hit, term) })}
              <button
                type="button"
                className="block w-full rounded-xl border border-[var(--anx-outline-variant)] bg-[var(--anx-surface)] p-2.5 text-left text-[13px]"
                onClick={() => setPreview(hit)}
              >
                <strong className="mb-1 block text-xs text-[var(--anx-primary)]">{hit.chapter}</strong>
                {hit.preview}
              </button>
              </div>;
            })}
            <MoreSemanticResults results={results} />
            {current && (
              <SearchPreview title={current.chapter || current.title} onClose={() => setPreview(undefined)}
                onRead={source.locator ? () => open({ ...current, locator: source.locator! }) : undefined}>
                {source.before}
                {current.preview}
                {source.after}
                {current.format?.toLowerCase() === 'pdf' && source.locator && (
                  <PdfOriginalPages bookKey={bookKey} sha={sha} locator={source.locator}
                    content={current.preview} match={pdfSearchTarget(current)}
                    onRead={(cfi) => {
                      setPreview(undefined);
                      open(current, cfi);
                    }} />
                )}
              </SearchPreview>
            )}
          </>
        )}
      </div>
      {selection.bar}
    </>
  );
}
