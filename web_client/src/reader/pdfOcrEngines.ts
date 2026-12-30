import { useSyncExternalStore } from 'react';
import { cloudState } from '../api/cloudState';
import { useQuery } from '@tanstack/react-query';
import { libraryStorageKey, requestJson } from '../api/client';
import { requireScene, useSceneEnabled } from '../api/scenePermissions';

export type Engine = { name: string; label: string; scope: string };
export const engineNames = ['rapid', 'vision', 'mineru'];
export const defaultKey = () => libraryStorageKey('pdf-ocr-default');
export function defaultEngine() {
  const saved = cloudState.getItem(defaultKey());
  return saved && engineNames.includes(saved) ? saved : 'rapid';
}
const engineChanged = 'anx:ocr-default';
export async function saveDefaultEngine(name: string) {
  if (!engineNames.includes(name)) return;
  cloudState.setItem(defaultKey(), name);
  window.dispatchEvent(new Event(engineChanged));
  await cloudState.flush();
}
function subscribeDefault(notify: () => void) {
  const shared = (e: Event) => {
    if ((e as CustomEvent<string[]>).detail.includes(defaultKey())) notify();
  };
  window.addEventListener('anx:cloud-state', shared);
  window.addEventListener(engineChanged, notify);
  return () => {
    window.removeEventListener('anx:cloud-state', shared);
    window.removeEventListener(engineChanged, notify);
  };
}
export function useDefaultEngine() {
  return useSyncExternalStore(subscribeDefault, defaultEngine);
}
export const isRemote = (name: string) => name === 'vision' || name === 'mineru';
export function engineLabel(engine: Engine) {
  return engine.name === 'vision' ? 'AI 文字识别 · ' + engine.label : engine.label;
}
// Keep the local choice visible even when only paid services are ready.
// An unavailable option can be saved as a preference but cannot run a job.
export function engineOptions(engines: Engine[], current: string, checking: boolean) {
  const options = engines.map((e) => ({ name: e.name, label: engineLabel(e), disabled: false }));
  if (!options.some((o) => o.name === 'rapid')) {
    options.unshift({
      name: 'rapid',
      label: checking ? 'RapidOCR · 正在检查…' : 'RapidOCR · 未就绪',
      disabled: false,
    });
  }
  if (!options.some((o) => o.name === current)) {
    options.push({ name: current, label: '上次选择的方式暂不可用', disabled: true });
  }
  return options;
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
  const engines = (providers.data?.engines ?? []).filter(
    (e) => engineNames.includes(e.name) && (vision || e.name !== 'vision'),
  );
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
    extract?: 'text' | 'formula' | 'table';
    proofPage?: { source: string; revision: string; base?: string; boxes?: number[][]; single: boolean };
    proofread?: string;
    revision?: string;
  },
) {
  if (!engineNames.includes(body.engine)) throw new Error('请选择可用的文字识别方式。');
  if (body.engine === 'vision') requireScene('ocr');
  return requestJson<T>('/api/pdf/' + encodeURIComponent(bookKey) + '/ocr/' + page, {
    method: 'POST',
    body: JSON.stringify(body),
  });
}
