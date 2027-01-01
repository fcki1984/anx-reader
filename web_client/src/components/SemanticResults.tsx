import { useInfiniteQuery } from '@tanstack/react-query';
import { api } from '../api/client';
import type { SearchHit } from '../api/types';

export const searchPageSize = 20;
export const resultId = (hit: SearchHit) =>
  JSON.stringify([hit.bookKey, hit.fileSha256, hit.entityType, hit.anchor ?? hit.messageId ?? hit.entityKey]);

// Literal pages and semantic ranking have independent cursors. Keep already
// read results visible if the next request fails, without guessing an offset.
export function useSemanticResults(term: string, encoder: string | undefined, enabled: boolean, bookKey?: string, sha?: string | null) {
  const results = useInfiniteQuery({
    queryKey: ['globalSearch', bookKey ? 'semanticResults' : 'related', enabled ? term : '', encoder, bookKey, sha],
    enabled,
    gcTime: 0,
    networkMode: 'always',
    retry: false,
    initialPageParam: 0,
    queryFn: ({ pageParam, signal }) => api.searchLibrary({
      scope: 'passages', bookKey, q: term, semanticModel: encoder, limit: searchPageSize,
      ...(pageParam && { offset: pageParam }),
    }, signal),
    getNextPageParam: (last, _all, offset) => {
      const next = last.nextOffset ?? offset + last.count;
      return last.hasMore && next > offset ? next : undefined;
    },
  });
  const hits = new Map<string, SearchHit>();
  if (enabled && (!results.isError || results.isFetchNextPageError)) {
    for (const page of results.data?.pages ?? []) {
      for (const hit of page.hits) {
        if (hit.entityType === 'passage' && (!bookKey || (hit.bookKey === bookKey && hit.fileSha256 === sha)))
          hits.set(resultId(hit), hit);
      }
    }
  }
  return { ...results, hits: [...hits.values()] };
}

export function MoreSemanticResults({ results }: { results: ReturnType<typeof useSemanticResults> }) {
  if (!results.data) return null;
  const { total, matchedBooks } = results.data.pages.at(-1)!;
  if (!results.hasNextPage && total == null) return null;
  return (
    <div className="text-center text-xs">
      {results.isFetchNextPageError && <p role="alert">未能加载下一页，已保留前面的段落。</p>}
      {results.hasNextPage && <button type="button" className="p-3 text-[var(--anx-primary)] underline"
        disabled={results.isFetching} onClick={() => void results.fetchNextPage()}>
        {results.isFetchingNextPage ? '正在加载…' : results.isFetchNextPageError ? '重试加载相关段落' : '加载更多相关段落'}
      </button>}
      {total != null && <span>已取 {results.hits.length} / {total} 段{matchedBooks != null && `，共涉及 ${matchedBooks} 本书`}</span>}
    </div>
  );
}
