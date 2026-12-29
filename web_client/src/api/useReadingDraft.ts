import { useCallback, useSyncExternalStore } from 'react';
import { libraryStorageKey } from './client';
import { cloudState } from './cloudState';
import { cloudAvailable, connectionEpoch } from './cloudConnection';

const localChange = 'anx:reading-draft';

export function subscribeDrafts(onChange: (keys: string[]) => void) {
  const changed = (event: Event) => onChange((event as CustomEvent<string[]>).detail);
  window.addEventListener('anx:cloud-state', changed);
  window.addEventListener(localChange, changed);
  return () => {
    window.removeEventListener('anx:cloud-state', changed);
    window.removeEventListener(localChange, changed);
  };
}

export function useReadingDraft(...parts: string[]) {
  return useTextDraft('', ...parts);
}

export function useTextDraft(initial: string, ...parts: string[]) {
  const name = 'draft.' + JSON.stringify(parts);
  const key = libraryStorageKey(name);
  const epoch = connectionEpoch();
  const subscribe = useCallback(
    (notify: () => void) =>
      subscribeDrafts((keys) => {
        if (keys.includes(key)) notify();
      }),
    [key],
  );
  const stored = useSyncExternalStore(subscribe, () => cloudState.getItem(key));
  function change(text: string) {
    // A save callback can outlive the book, the library or this edit. Apply it
    // only to the exact draft shown when the operation began.
    if (!cloudAvailable() || connectionEpoch() !== epoch || libraryStorageKey(name) !== key) return;
    if (cloudState.getItem(key) !== stored) return;
    if (text !== initial) cloudState.setItem(key, text);
    else cloudState.removeItem(key);
    window.dispatchEvent(new CustomEvent(localChange, { detail: [key] }));
  }
  return [stored ?? initial, change, () => change(initial)] as const;
}
