import { useCallback, useState } from 'react';
import { useInfiniteQuery, useQuery } from '@tanstack/react-query';
import { api } from '../api/client';
import type { SearchHit } from '../api/types';
import { resultId } from './SemanticResults';
import { onDemand } from './onDemand';

const Original = onDemand(() => import('../reader/CitationBook').then(m => m.EpubCitation), '原书');
type Context = Awaited<ReturnType<typeof api.previewSearchEpub>>;
export const isTextEdition = (format?: string | null) =>
  ['mobi', 'azw3', 'fb2', 'fb2.zip', 'txt', 'md', 'markdown'].includes(format?.toLowerCase() ?? '');

export function highlightedExcerpt(text: string, word?: string, at?: number) {
  if (!word) return text;
  const i = at != null && text.startsWith(word, at) ? at : text.indexOf(word);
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

function ContextSide({ first, hit, term, before }: {
  first: Context; hit: SearchHit; term: string; before: boolean;
}) {
  const offset = (page: Context) => before ? page.nextBeforeOffset : page.nextAfterOffset;
  const text = (page: Context) => before ? page.before : page.after;
  const more = useInfiniteQuery({
    queryKey: ['globalSearch', 'context', resultId(hit), term, before],
    initialPageParam: offset(first) ?? 0,
    enabled: false,
    gcTime: 0,
    retry: false,
    queryFn: ({ pageParam, signal }) =>
      api.previewSearchEpub(hit, term, signal, before ? { beforeOffset: pageParam } : { afterOffset: pageParam }),
    getNextPageParam: offset,
  });
  const pages = [first, ...(more.data?.pages ?? [])];
  const next = offset(pages.at(-1)!);
  if (!text(first) && next == null) return null;
  const button = next != null && (
    <button className="py-2 text-[var(--anx-primary)] underline" disabled={more.isFetching}
      onClick={() => void more.fetchNextPage()}>
      {more.isFetching ? '正在读取…' : more.isError ? '读取失败，重试' : before ? '继续向前读' : '继续向后读'}
    </button>
  );
  return (
    <details className="my-2 text-sm">
      <summary className="cursor-pointer">查看{before ? '上' : '下'}文</summary>
      {before && button}
      <p className="whitespace-pre-wrap">{(before ? pages.reverse() : pages).map(text).join('\n')}</p>
      {!before && button}
    </details>
  );
}

// Only an original-reader CFI is a navigation target. A converted chapter,
// search-row number or index offset must never be treated as a Foliate href.
export function useSearchSource(hit: SearchHit | undefined, term: string, direct = false) {
  const passage = hit?.entityType === 'passage';
  const original = passage && isTextEdition(hit.format);
  const check = original || (passage && hit.format?.toLowerCase() === 'epub' &&
    (direct || !!hit.anchor));
  const context = useQuery({
    queryKey: ['globalSearch', 'source', hit && resultId(hit), term],
    queryFn: ({ signal }) => api.previewSearchEpub(hit!, term, signal),
    enabled: check,
    gcTime: 0,
    retry: false,
    networkMode: 'always',
  });
  const source = check && !context.isError ? context.data : undefined;
  const book = useQuery({
    queryKey: ['globalSearch', 'original', hit?.bookKey, hit?.fileSha256],
    queryFn: () => api.getBook(hit!.bookKey),
    enabled: original && !!source?.quote,
    gcTime: 0,
    retry: false,
  });
  const edition = original && !book.isError && book.data?.bookKey === hit.bookKey && book.data.hasFile &&
    !book.data.isDeleted && book.data.fileSha256 && book.data.fileSha256 === hit.fileSha256 &&
    book.data.format.toLowerCase() === hit.format?.toLowerCase() ? book.data : undefined;
  const [verified, setVerified] = useState<{ source?: Context; cfi?: string; error?: string }>();
  const onTarget = useCallback((cfi: string) => setVerified({ source, cfi }), [source]);
  const onError = useCallback((error: string) => setVerified({ source, error }), [source]);
  const target = verified?.source === source ? verified : undefined;
  const locator = !check ? hit?.locator : original ? edition && target?.cfi : source?.cfi;
  const loading = context.isLoading || book.isLoading;
  const frame = source && edition && !target?.error;
  return {
    locator,
    before: source && hit && <ContextSide hit={hit} first={source} term={term} before />,
    after: check && <>
      {source && hit && <ContextSide hit={hit} first={source} term={term} before={false} />}
      {frame && <Original key={resultId(hit!)} book={edition} locator="" source={source}
        onTarget={onTarget} onError={onError} />}
      {!locator && !frame && <p role="status" className="mt-3 text-xs">
        {loading ? '正在核对原文位置…' : target?.error || '未能确认原文位置，保留当前阅读进度。'}
      </p>}
    </>,
  };
}
