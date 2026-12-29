import { useCallback } from 'react';
import { useMutation, useQuery, useQueryClient } from '@tanstack/react-query';
import { requestJson } from '../api/client';
import { cloudAvailable, connectionEpoch } from '../api/cloudConnection';

type Group = 'appearance' | 'reading' | 'shelf' | 'notes' | 'comicPdf' | 'narration' | 'translation' | 'ai';
type Values = Record<string, unknown>;
interface Snapshot {
  values: Values;
  conflicts: string[];
}
const empty: Values = {};

/** Never echo the initial snapshot. Only an explicit user edit sends a patch. */
export function useSharedPreferences(group: Group) {
  const client = useQueryClient();
  const queryKey = ['preferences', group];
  const query = useQuery({
    queryKey,
    queryFn: () => requestJson<Snapshot>('/api/preferences/values/' + group),
    staleTime: 0,
  });
  const epoch = connectionEpoch();
  const mutation = useMutation({
    networkMode: 'always',
    retry: false,
    scope: { id: 'preferences.' + group },
    mutationFn: ({ patch, visit }: { patch: Values; visit: number }) => {
      if (!cloudAvailable() || visit !== connectionEpoch()) throw Error('云库连接已变化，请重新读取。');
      return requestJson<Snapshot>('/api/preferences/' + group, {
        method: 'PATCH',
        body: JSON.stringify(patch),
      });
    },
    onSuccess: async (data, { visit }) => {
      if (visit !== connectionEpoch()) return;
      await client.cancelQueries({ queryKey });
      if (visit === connectionEpoch()) client.setQueryData(queryKey, data);
    },
    onError: (_, { visit }) => {
      if (visit === connectionEpoch()) void client.invalidateQueries({ queryKey });
    },
  });
  const saveSnapshot = useCallback(
    (patch: Values) => mutation.mutateAsync({ patch, visit: epoch }),
    [mutation.mutateAsync, epoch],
  );
  const save = useCallback(async (patch: Values) => { await saveSnapshot(patch); }, [saveSnapshot]);
  return {
    values: query.data?.values ?? empty,
    conflicts: query.data?.conflicts ?? [],
    ready: query.isSuccess,
    checked: query.isSuccess && query.isFetchedAfterMount,
    failed: query.isError || mutation.isError,
    saving: mutation.isPending,
    save,
    saveSnapshot,
    refresh: query.refetch,
  };
}
