import { useEffect, useRef, useState } from 'react';

function applyEdits<T extends object>(draft: T, previous: T, latest: T) {
  const next = { ...latest };
  for (const name of Object.keys(draft) as (keyof T)[]) {
    if (draft[name] !== previous[name]) next[name] = draft[name];
  }
  return next;
}

// Only edited fields belong to this form. If another reader changes a
// different field while the form is open, keep the newer cloud value.
export function useAiSettings<T extends object>(key: string, read: () => T) {
  const [values, set] = useState(read);
  const base = useRef(values);
  const merge = (draft: T) => applyEdits(draft, base.current, read());
  useEffect(() => {
    function refresh(event: Event) {
      if (!(event as CustomEvent<string[]>).detail.includes(key)) return;
      const previous = base.current;
      const latest = read();
      base.current = latest;
      set((draft) => applyEdits(draft, previous, latest));
    }
    window.addEventListener('anx:cloud-state', refresh);
    return () => window.removeEventListener('anx:cloud-state', refresh);
  }, [key, read]);
  const saved = () => {
    base.current = read();
    set(base.current);
  };
  return { values, set, saved, merge };
}
