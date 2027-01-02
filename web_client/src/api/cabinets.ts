import { useQuery, type QueryClient } from '@tanstack/react-query';
import { ApiError, libraryStorageKey, requestJson } from './client';
import { connectionEpoch } from './cloudConnection';
import type { ShelfView } from '../utils/shelf';

export interface CabinetSeries {
  id: string;
  name: string;
  order: string[];
}

export interface Cabinet {
  id: string;
  name: string;
  shelf: ShelfView;
  series: CabinetSeries[];
  // Absent means outside this cabinet. An empty string is its root.
  places: Record<string, string>;
}

export interface CabinetLibrary {
  revision: number;
  cabinets: Cabinet[];
}

export interface Placement {
  cabinetId: string;
  bookKey: string;
  seriesId: string | null;
}

export type CabinetChange =
  | { action: 'createCabinet'; shelf: ShelfView; name: string; books?: string[] }
  | { action: 'createSeries'; cabinetId: string; name: string; books?: string[] }
  | { action: 'renameCabinet'; cabinetId: string; name: string }
  | { action: 'renameSeries'; cabinetId: string; seriesId: string; name: string }
  | { action: 'removeCabinet'; cabinetId: string }
  | { action: 'removeSeries'; cabinetId: string; seriesId: string }
  | { action: 'orderSeries'; cabinetId: string; seriesId: string; books: string[] }
  | { action: 'place'; changes: Placement[] };

const libraryKey = () => ['cabinets', libraryStorageKey('cabinets')];
export function useCabinets(enabled: boolean) {
  return useQuery({
    queryKey: libraryKey(),
    queryFn: ({ signal }) => requestJson<CabinetLibrary>('/api/cabinets', { signal }),
    enabled,
    retry: false,
    staleTime: 0,
    // A read started before another device's SSE or our write may finish last.
    structuralSharing: (oldValue, incoming) => {
      const current = oldValue as CabinetLibrary | undefined;
      const next = incoming as CabinetLibrary;
      return current && current.revision > next.revision ? current : next;
    },
  });
}

export async function saveCabinets(client: QueryClient, revision: number, change: CabinetChange) {
  const queryKey = libraryKey();
  const visit = connectionEpoch();
  try {
    const next = await requestJson<CabinetLibrary & { created?: string }>('/api/cabinets', {
      method: 'POST',
      body: JSON.stringify({ revision, ...change }),
    });
    if (visit !== connectionEpoch()) throw Error();
    client.setQueryData<CabinetLibrary>(queryKey, (old) => (old && old.revision > next.revision ? old : next));
    return next;
  } catch (e) {
    if (visit === connectionEpoch()) {
      void client.invalidateQueries({ queryKey });
      if (e instanceof ApiError && e.code === 'cabinet_changed')
        void client.invalidateQueries({ queryKey: ['books'] });
    }
    throw e;
  }
}

export function cabinetError(error: unknown) {
  if (error instanceof ApiError) {
    if (error.code === 'cabinet_duplicate') return '名称已使用，请换个名字。';
    if (error.code === 'cabinet_changed') return '书柜或书目已变动，请关闭后重新打开核对。';
    if (error.code === 'invalid_cabinet') return '请检查名称、所属书架和所选书目。';
    if (error.status === 413) return '本次选择过多，请分批整理。';
  }
  return '未能保存书柜，请检查云库连接后重新核对。';
}
