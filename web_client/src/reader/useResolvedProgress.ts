import { useEffect, useRef, useState } from 'react';
import { resolvedProgressEvent } from '../api/readingOutbox';

export function useResolvedProgress(
  bookKey: string,
  onResolve: (cfi: string, percentage: number) => void,
  ready = true,
) {
  const callback = useRef(onResolve);
  callback.current = onResolve;
  // The sync panel can be used before PDF.js or Foliate finishes loading.
  const [choice, setChoice] = useState<{ cfi: string; percentage: number }>();
  useEffect(() => {
    if (ready && choice) {
      callback.current(choice.cfi, choice.percentage);
      setChoice(undefined);
    }
  }, [ready, choice]);
  useEffect(() => {
    const resolve = (event: Event) => {
      const { bookKey: key, lastReadPosition, readingPercentage } = (event as CustomEvent).detail;
      if (key === bookKey) setChoice({ cfi: lastReadPosition, percentage: readingPercentage });
    };
    window.addEventListener(resolvedProgressEvent, resolve);
    return () => window.removeEventListener(resolvedProgressEvent, resolve);
  }, [bookKey]);
}
