import { libraryStorageKey } from '../api/client';

// A rule definition travels with the library. Activation stays on this device.
export function ruleEnabled(id: string) {
  try {
    return localStorage.getItem(libraryStorageKey('display-rule:' + id)) === '1';
  } catch {
    return false;
  }
}
export function enableRule(id: string, enabled: boolean) {
  const key = libraryStorageKey('display-rule:' + id);
  if (enabled) localStorage.setItem(key, '1');
  else localStorage.removeItem(key);
}
