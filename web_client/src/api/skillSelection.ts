import { cloudState } from './cloudState';
import { libraryStorageKey } from './client';

const storageKey = () => libraryStorageKey('enabled-skills-v1');
export const skillEvent = 'anx:skills-changed';

// A definition arriving from another client is never an instruction to run it.
// The new text must be enabled again after a revision change.
export function enabledSkills(): Record<string, string> {
  try {
    const value = JSON.parse(cloudState.getItem(storageKey()) ?? '{}');
    if (!value || Array.isArray(value) || typeof value !== 'object') return {};
    return Object.fromEntries(
      Object.entries(value).filter(
        (e): e is [string, string] => typeof e[1] === 'string' && /^[a-f0-9]{64}$/.test(e[1]),
      ),
    );
  } catch {
    return {};
  }
}
export function enableSkill(id: string, revision?: string) {
  const values = enabledSkills();
  if (revision) values[id] = revision;
  else delete values[id];
  cloudState.setItem(storageKey(), JSON.stringify(values));
  window.dispatchEvent(new Event(skillEvent));
}

const previousKey = (kind: string, id: string) => libraryStorageKey('catalog-previous.' + kind + '.' + id);
export function savePrevious(
  kind: string,
  id: string,
  revision?: string,
  data?: { name?: string; body?: string },
) {
  const key = previousKey(kind, id);
  if (revision && data?.name && data.body)
    cloudState.setItem(key, JSON.stringify({ revision, name: data.name, body: data.body }));
  else cloudState.removeItem(key);
}
export function previousDraft(kind: string, id: string, revision: string) {
  try {
    const value = JSON.parse(cloudState.getItem(previousKey(kind, id)) ?? 'null');
    if (value?.revision === revision && typeof value.name === 'string' && typeof value.body === 'string')
      return { name: value.name as string, body: value.body as string };
  } catch {
    /* The previous revision is unavailable. */
  }
}
