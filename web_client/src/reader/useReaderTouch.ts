import { useLayoutEffect, useRef } from 'react';

export function useReaderTouch(active: boolean) {
  // If a finger outlives the animation, removing its target lets Chromium
  // synthesize pointerup and click in the book iframe. Keep the invisible
  // cover until that touch ends. A scroll can fire pointercancel much earlier
  // than touchend, so pointer capture alone would release it too soon.
  const held = useRef(false);
  const release = useRef<(event: Event) => void>(null);
  useLayoutEffect(() => {
    if (!active) return;
    const start = () => {
      held.current = true;
    };
    const end = (event: Event) => {
      if ((event as TouchEvent).touches?.length) return;
      held.current = false;
      release.current?.(event);
    };
    document.addEventListener('touchstart', start, { capture: true, passive: true });
    document.addEventListener('touchend', end, { capture: true, passive: false });
    document.addEventListener('touchcancel', end, true);
    window.addEventListener('blur', end);
    return () => {
      held.current = false;
      release.current = null;
      document.removeEventListener('touchstart', start, true);
      document.removeEventListener('touchend', end, true);
      document.removeEventListener('touchcancel', end, true);
      window.removeEventListener('blur', end);
    };
  }, [active]);
  return { held, release };
}
