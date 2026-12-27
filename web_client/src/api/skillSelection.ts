import { libraryStorageKey } from './client';

const storageKey = () => libraryStorageKey('enabled-skills-v1');

// A definition arriving from another client is never an instruction to run it.
// A revision change also requires local review of the new text.
export function enabledSkills(): Record<string, string> {
  try {
    const value = JSON.parse(localStorage.getItem(storageKey()) ?? '{}');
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
  localStorage.setItem(storageKey(), JSON.stringify(values));
}
