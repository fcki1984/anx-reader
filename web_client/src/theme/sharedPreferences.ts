import { useCallback } from 'react';
import { useMutation, useQuery, useQueryClient } from '@tanstack/react-query';
import { requestJson } from '../api/client';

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
  const mutation = useMutation({
    scope: { id: 'preferences.' + group },
    mutationFn: (patch: Values) =>
      requestJson<Snapshot>('/api/preferences/' + group, {
        method: 'PATCH',
        body: JSON.stringify(patch),
      }),
    onSuccess: async (data) => {
      await client.cancelQueries({ queryKey });
      client.setQueryData(queryKey, data);
    },
    onError: () => void client.invalidateQueries({ queryKey }),
  });
  const save = useCallback(
    async (patch: Values) => {
      await mutation.mutateAsync(patch);
    },
    [mutation.mutateAsync],
  );
  return {
    values: query.data?.values ?? empty,
    conflicts: query.data?.conflicts ?? [],
    ready: query.isSuccess,
    checked: query.isSuccess && query.isFetchedAfterMount,
    failed: query.isError || mutation.isError,
    saving: mutation.isPending,
    save,
    refresh: query.refetch,
  };
}
