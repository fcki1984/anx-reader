import { orderedRules, ruleEnabled } from './ruleSelection';
import type { ReadingDataItem } from '../api/types';
import type { DisplayEdit, DisplayRule } from './replaceNodes';

export async function displayEdits(
  input: unknown,
  items: ReadingDataItem<DisplayRule>[],
  key: string,
  translation = false,
): Promise<DisplayEdit[]> {
  if (!Array.isArray(input) || !input.length || !items.length || !input.every((x) => typeof x === 'string'))
    return [];
  const hash =
    crypto.subtle &&
    Array.from(
      new Uint8Array(await crypto.subtle.digest('SHA-256', new TextEncoder().encode(JSON.stringify(key)))),
      (b) => b.toString(16).padStart(2, '0'),
    ).join('');
  const rules = activeDisplayRules(items, hash, translation);
  if (!rules.length) return [];
  return previewEdits(input, rules).catch(() => []);
}

export function activeDisplayRules(
  items: ReadingDataItem<DisplayRule>[],
  hash: string | undefined,
  translation: boolean,
  previewId?: string,
) {
  return orderedRules(items)
    .filter((item) => !item.hasConflict && (item.id === previewId || ruleEnabled(item.id)))
    .map((item) => item.data)
    .filter(
      (r) =>
        r.enabled !== false &&
        r.find &&
        (r.book === null || (!!hash && r.book === hash)) &&
        r.translation === translation,
    );
}

export function previewEdits(input: string[], rules: DisplayRule[]): Promise<DisplayEdit[]> {
  // A malformed or slow rule cannot stall the reader.
  return new Promise((resolve, reject) => {
    const worker = new Worker(new URL('./displayRules.worker.ts', import.meta.url), { type: 'module' });
    const finish = (edits: DisplayEdit[] | null) => {
      clearTimeout(timer);
      worker.terminate();
      if (edits) resolve(edits);
      else reject(Error('规则无效、耗时过长或替换结果过大。'));
    };
    const timer = setTimeout(() => finish(null), 2000);
    worker.onmessage = (e) => finish(e.data);
    worker.onerror = () => finish(null);
    worker.postMessage({ input, rules });
  });
}
