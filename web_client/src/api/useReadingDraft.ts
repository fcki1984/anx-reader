import { useState } from 'react';
import { libraryStorageKey } from './client';
import { storageWarning } from './readingOutbox';

// Write at the keystroke, including on mobile where pagehide is not guaranteed.
// An async completion belongs to the composer which started the request.
export function useReadingDraft(...parts: string[]) {
  return useTextDraft('', ...parts);
}

export function useTextDraft(initial: string, ...parts: string[]) {
  const key = libraryStorageKey('draft.' + JSON.stringify(parts));
  const [values, setValues] = useState<Record<string, string>>({});
  let value = values[key];
  if (value === undefined) {
    try {
      value = localStorage.getItem(key) ?? initial;
    } catch {
      value = initial;
    }
  }
  function change(text: string) {
    setValues((previous) => ({ ...previous, [key]: text }));
    try {
      if (text !== initial) localStorage.setItem(key, text);
      else localStorage.removeItem(key);
    } catch {
      storageWarning();
    }
  }
  function clearSubmitted() {
    // Only acknowledge the exact draft shown at submit. The same conversation
    // can remain open in another tab, or accept typing while the request runs.
    setValues((previous) =>
      (previous[key] ?? value) === value ? { ...previous, [key]: initial } : previous,
    );
    try {
      if (localStorage.getItem(key) === value) localStorage.removeItem(key);
    } catch {
      storageWarning();
    }
  }
  return [value, change, clearSubmitted] as const;
}
