import { useCallback } from 'react';
import { useMutation, useQuery, useQueryClient } from '@tanstack/react-query';
import { requestJson } from '../api/client';
import type { CloudBook } from '../api/types';

type Fields = Record<string, unknown>;
interface Snapshot {
  verified: boolean;
  conflict?: boolean;
  revision?: string;
  values?: Fields | null;
}

// A native book preference is one versioned register per original. Keep
// transport details and browser-only state (zoom, auto-send) out of it.
export function useBookPreferences(book: CloudBook) {
  const client = useQueryClient();
  const url =
    '/api/books/' +
    encodeURIComponent(book.bookKey) +
    '/preferences?sha=' +
    encodeURIComponent(book.fileSha256 ?? '');
  const key = ['preferences', 'books', url];
  const query = useQuery({
    queryKey: key,
    queryFn: ({ signal }) => requestJson<Snapshot>(url, { signal }),
    refetchOnMount: 'always',
    retry: false,
  });
  const mutation = useMutation({
    scope: { id: url },
    mutationFn: async (patch: Fields | null) => {
      // Consecutive slider edits use their predecessor's acknowledged version.
      // An external revision racing a PATCH is rejected by the server.
      const current = client.getQueryData<Snapshot>(['preferences', 'books', url]);
      if (!current?.verified || current.conflict) throw Error('无法核对原件或单书设置。');
      const result = await requestJson<Snapshot>(url, {
        method: 'PATCH',
        body: JSON.stringify({ patch, revision: current.revision }),
      });
      const queryKey = ['preferences', 'books', url];
      await client.cancelQueries({ queryKey });
      client.setQueryData(queryKey, result);
    },
    onError: () => void client.invalidateQueries({ queryKey: key }),
  });
  const enabled = !!query.data?.verified && !query.data.conflict && !query.isError;
  const save = useCallback(
    (patch: Fields | null) => {
      if (enabled) mutation.mutate(patch);
    },
    [enabled, mutation.mutate],
  );
  const message = query.data?.conflict
    ? '本书设置有不同版本，核对后可继续同步。'
    : mutation.isError
      ? '本书设置未能保存，请核对后重试。'
      : query.isError || query.data?.verified === false
        ? '无法核对原件，本次调整仅在此浏览器生效。'
        : mutation.isPending
          ? '正在同步本书设置…'
          : enabled
            ? '本书的阅读设置在同一云库共享。'
            : '正在核对本书设置…';
  return {
    conflicts: query.data?.conflict ? [book.bookKey] : [],
    values: query.data?.values,
    revision: query.data?.revision,
    ready: query.isFetchedAfterMount || query.isError,
    enabled,
    save,
    message,
    saving: mutation.isPending,
  };
}
