import { useEffect, useRef, useState } from 'react';
import { outbox } from '../api/client';
import { outboxEvent, resolvedProgressEvent } from '../api/readingOutbox';

export function useResolvedProgress(
  bookKey: string,
  onResolve: (cfi: string, percentage: number) => void,
  ready = true,
) {
  const callback = useRef(onResolve);
  callback.current = onResolve;
  const [conflict, setConflict] = useState(false);
  // The sync panel can be used before PDF.js or Foliate finishes loading.
  const [choice, setChoice] = useState<{ cfi: string; percentage: number }>();
  useEffect(() => {
    if (ready && choice) {
      callback.current(choice.cfi, choice.percentage);
      setChoice(undefined);
    }
  }, [ready, choice]);
  useEffect(() => {
    const refresh = () => {
      try {
        setConflict(outbox.pending().some((row) => row.key === bookKey && row.conflict != null));
      } catch {
        // ReadingSyncStatus reports inaccessible storage.
      }
    };
    const resolve = (event: Event) => {
      const { bookKey: key, lastReadPosition, readingPercentage } = (event as CustomEvent).detail;
      if (key === bookKey) setChoice({ cfi: lastReadPosition, percentage: readingPercentage });
    };
    refresh();
    window.addEventListener('storage', refresh);
    window.addEventListener(outboxEvent, refresh);
    window.addEventListener(resolvedProgressEvent, resolve);
    return () => {
      window.removeEventListener('storage', refresh);
      window.removeEventListener(outboxEvent, refresh);
      window.removeEventListener(resolvedProgressEvent, resolve);
    };
  }, [bookKey]);
  return conflict || !!choice;
}
