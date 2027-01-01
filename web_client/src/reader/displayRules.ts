import { orderedRules, ruleEnabled } from './ruleSelection';
import type { ReadingDataItem } from '../api/types';
import { api } from '../api/client';
import { digest } from '../theme/fonts';
import { replacementBudget, type DisplayEdit, type DisplayRule } from './replaceNodes';
import type { RuleResult } from './displayRules.worker';

export async function ruleScope(key: string, known?: { replacementScope?: string }) {
  if (globalThis.crypto?.subtle) return digest(JSON.stringify(key));
  const scope = (known ?? await api.getBook(key)).replacementScope;
  if (!scope) throw Error('未能识别本书的替换规则。');
  return scope;
}

export async function displayEdits(
  input: unknown,
  items: ReadingDataItem<DisplayRule>[],
  key: string,
  translation = false,
  report?: (message: string) => void,
  retry = false,
): Promise<DisplayEdit[]> {
  if (!Array.isArray(input) || !input.length || !items.length || !input.every((x) => typeof x === 'string'))
    return [];
  let scope: string | undefined;
  if (items.some(({ data }) => data.translation === translation && data.book)) {
    try {
      scope = await ruleScope(key);
    } catch {
      report?.('未能读取本书的替换规则，暂时只应用全库规则。');
    }
  }
  return previewEdits(input, activeDisplayRules(items, scope, translation), report, retry);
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

export function previewEdits(
  input: string[],
  rules: DisplayRule[],
  report?: (message: string) => void,
  retry = false,
): Promise<DisplayEdit[]> {
  if (!rules.length || !input.length) return Promise.resolve([]);
  const text = [...input];
  const maps = new Map<number, number[][]>();
  const issues: string[] = [];
  let budget = replacementBudget(input);
  let index = 0;
  return new Promise((resolve) => {
    const finish = () => {
      if (issues.length) report?.('已跳过' + issues.join('、') + '。');
      const edits: DisplayEdit[] = [];
      text.forEach((value, i) => {
        if (value !== input[i]) edits.push([i, value, maps.get(i) ?? []]);
      });
      resolve(edits);
    };
    const start = () => {
      let worker: Worker;
      try {
        worker = new Worker(new URL('./displayRules.worker.ts', import.meta.url), { type: 'module' });
      } catch {
        issues.push('未执行的替换规则（无法启动后台处理）');
        return finish();
      }
      let timer: ReturnType<typeof setTimeout>;
      const stop = () => {
        clearTimeout(timer);
        worker.onmessage = worker.onerror = worker.onmessageerror = null;
        worker.terminate();
      };
      const arm = () => {
        clearTimeout(timer);
        timer = setTimeout(() => {
          stop();
          issues.push('第' + (++index) + '条替换规则（处理超时）');
          if (index < rules.length) start();
          else finish();
        }, retry ? 8000 : 2000);
      };
      worker.onmessage = ({ data }: MessageEvent<RuleResult | null>) => {
        if (data === null) return arm();
        index++;
        if ('error' in data) issues.push('第' + index + '条替换规则（' + data.error + '）');
        else {
          budget = data.budget;
          for (const [i, value, passes] of data.edits) {
            text[i] = value;
            if (passes.length) maps.set(i, [...(maps.get(i) ?? []), ...passes]);
          }
        }
        if (index < rules.length) return arm();
        stop();
        finish();
      };
      const failed = () => {
        stop();
        issues.push('未执行的替换规则（后台处理失败）');
        finish();
      };
      worker.onerror = worker.onmessageerror = failed;
      arm();
      try {
        worker.postMessage({ input: text, rules: rules.slice(index), budget });
      } catch {
        failed();
      }
    };
    start();
  });
}
