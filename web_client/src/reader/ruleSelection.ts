import { cloudState } from '../api/cloudState';
import { libraryStorageKey } from '../api/client';

export const ruleSelectionEvent = 'anx:rule-selection';
export const ruleSelectionChanged = (keys: string[]) => keys.some((key) => key.startsWith('["display-rule'));

// Definitions use the reading-data API. Selection and order belong to the same library.
export function ruleEnabled(id: string) {
  try {
    return cloudState.getItem(libraryStorageKey('display-rule:' + id)) === '1';
  } catch {
    return false;
  }
}
export function enableRule(id: string, enabled: boolean) {
  const key = libraryStorageKey('display-rule:' + id);
  if (enabled) cloudState.setItem(key, '1');
  else cloudState.removeItem(key);
  window.dispatchEvent(new Event(ruleSelectionEvent));
}

const orderKey = () => libraryStorageKey('display-rule-order');

export function orderedRules<T extends { id: string }>(items: readonly T[]): T[] {
  try {
    const saved: unknown = JSON.parse(cloudState.getItem(orderKey()) ?? 'null');
    if (Array.isArray(saved)) {
      const byId = new Map(items.map((item) => [item.id, item]));
      const ordered: T[] = [];
      for (const id of saved) {
        const item = byId.get(id);
        if (item) {
          ordered.push(item);
          byId.delete(id);
        }
      }
      return [...ordered, ...byId.values()];
    }
  } catch {
    // A malformed order does not hide any rules.
  }
  return [...items];
}

export function saveRuleOrder(ids: string[]) {
  cloudState.setItem(orderKey(), JSON.stringify(ids));
  window.dispatchEvent(new Event(ruleSelectionEvent));
}

// Swap only the two visible slots. A different book's rules keep their places.
export function swapRules(items: readonly { id: string }[], first: string, second: string) {
  const ids = orderedRules(items).map((item) => item.id);
  const a = ids.indexOf(first);
  const b = ids.indexOf(second);
  if (a < 0 || b < 0) return;
  [ids[a], ids[b]] = [ids[b], ids[a]];
  saveRuleOrder(ids);
}
