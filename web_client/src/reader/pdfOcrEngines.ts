import { useQuery } from '@tanstack/react-query';
import { libraryStorageKey, requestJson } from '../api/client';
import { requireScene, useSceneEnabled } from '../api/scenePermissions';

export type Engine = { name: string; label: string; scope: string };
export const engineNames = ['local', 'rapid', 'vision', 'mineru'];
export const defaultKey = () => libraryStorageKey('pdf-ocr-default');
export function defaultEngine() {
  try {
    const saved = localStorage.getItem(defaultKey());
    if (saved && engineNames.includes(saved)) return saved;
  } catch {
    /* Unavailable browser storage. */
  }
  return 'local';
}
export const isRemote = (name: string) => name === 'vision' || name === 'mineru';
export function engineLabel(engine: Engine) {
  return engine.name === 'vision' ? 'AI 文字识别 · ' + engine.label : engine.label;
}
export function useOcrEngines(enabled: boolean) {
  const vision = useSceneEnabled('ocr');
  const providers = useQuery({
    queryKey: ['pdf-ocr-engines'],
    queryFn: () => requestJson<{ engines: Engine[]; locked?: boolean }>('/api/pdf/engines'),
    enabled,
    staleTime: 0,
    retry: false,
  });
  const engines = [
    { name: 'local', label: 'Tesseract · 云库本机', scope: '' },
    ...(providers.data?.engines ?? []).filter((e) => vision || e.name !== 'vision'),
  ];
  return { engines, providers };
}

// Batch jobs, resumed pages, temporary selections and proofreading all use
// this last check, including revocations while a confirmation was open.
export async function requestOcr<T>(
  bookKey: string,
  page: number,
  body: {
    sha?: string | null;
    engine: string;
    scope: string;
    area?: number[];
    extract?: 'text' | 'formula';
    proofread?: string;
  },
) {
  if (body.engine === 'vision') requireScene('ocr');
  return requestJson<T>('/api/pdf/' + encodeURIComponent(bookKey) + '/ocr/' + page, {
    method: 'POST',
    body: JSON.stringify(body),
  });
}
