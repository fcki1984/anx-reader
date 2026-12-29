import { useCallback, useRef } from 'react';
import { useMutation, useMutationState, useQuery, useQueryClient } from '@tanstack/react-query';
import { requestJson } from '../api/client';
import { cloudAvailable, connectionEpoch } from '../api/cloudConnection';
import type { CloudBook } from '../api/types';

type Fields = Record<string, unknown>;
type Edit = { patch: Fields | null; generation: number };
interface Snapshot {
  verified: boolean;
  conflict?: boolean;
  revision?: string;
  values?: Fields | null;
}

// A native book preference is one versioned register per verified original.
// Keep sparse field patches separate from the library defaults.
export function useBookPreferences(book: CloudBook) {
  const client = useQueryClient();
  const epoch = connectionEpoch();
  const active = () => cloudAvailable() && epoch === connectionEpoch();
  const url =
    '/api/books/' +
    encodeURIComponent(book.bookKey) +
    '/preferences?sha=' +
    encodeURIComponent(book.fileSha256 ?? '');
  const key = ['preferences', 'books', url, epoch];
  const query = useQuery({
    queryKey: key,
    queryFn: ({ signal }) => requestJson<Snapshot>(url, { signal }),
    refetchOnMount: 'always',
    retry: false,
  });
  const generation = useRef(0);
  const pending = useMutationState({
    filters: { mutationKey: key, exact: true, status: 'pending' },
    select: (mutation) => (mutation.state.variables as Edit).patch,
  });
  const mutation = useMutation({
    mutationKey: key,
    networkMode: 'always',
    retry: false,
    scope: { id: JSON.stringify(key) },
    mutationFn: async ({ patch, generation: from }: Edit) => {
      // Consecutive slider edits use their predecessor's acknowledged version.
      // An external revision racing a PATCH is rejected by the server.
      if (!active() || from !== generation.current) throw Error('请先核对云端设置。');
      const current = client.getQueryData<Snapshot>(key);
      if (!current?.verified || current.conflict) throw Error('无法核对原件或单书设置。');
      const result = await requestJson<Snapshot>(url, {
        method: 'PATCH',
        body: JSON.stringify({ patch, revision: current.revision }),
      });
      if (!active() || !result.verified || result.conflict) throw Error('未能确认本书设置。');
      await client.cancelQueries({ queryKey: key });
      if (!active()) throw Error('本次连接已结束。');
      client.setQueryData(key, result);
    },
    onError: (_, edit) => {
      // A newer edit queued during a failed write was based on that same
      // optimistic view. Do not replay it on top of a different cloud version.
      if (!active() || edit.generation !== generation.current) return;
      generation.current++;
      void client.invalidateQueries({ queryKey: key });
    },
  });
  const enabled = query.isFetchedAfterMount && !!query.data?.verified && !query.data.conflict && !query.isError;
  const save = useCallback(
    async (patch: Fields | null): Promise<boolean> => {
      if (!enabled || !active()) return false;
      try {
        await mutation.mutateAsync({ patch, generation: generation.current });
        return true;
      } catch {
        return false;
      }
    },
    [enabled, mutation.mutateAsync, epoch],
  );
  const message = query.data?.conflict
    ? '本书设置有不同版本，核对后可继续同步。'
    : mutation.isError
      ? '本书设置未能保存，请核对后重试。'
      : query.isError || query.data?.verified === false
        ? '无法核对原件，已暂停保存本书设置。'
        : mutation.isPending
          ? '正在同步本书设置…'
          : enabled
            ? '本书的阅读设置在同一云库共享。'
            : '正在核对本书设置…';
  return {
    conflicts: query.data?.conflict ? [book.bookKey] : [],
    values: pending.reduce<Fields | null | undefined>(
      (values, patch) => patch ? { ...values, ...patch } : null,
      query.data?.values,
    ),
    revision: query.data?.revision,
    ready: query.isFetchedAfterMount || query.isError,
    enabled,
    save,
    message,
    saving: pending.length > 0,
    refresh: query.refetch,
    unverified: query.isSuccess && query.isFetchedAfterMount && query.data?.verified === false,
  };
}
