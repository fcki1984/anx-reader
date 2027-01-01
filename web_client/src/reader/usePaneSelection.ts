import { useLayoutEffect, useRef, type RefObject } from 'react';

// Only share dismissal. Text, actions and the annotation target stay in their own pane.
export function usePaneSelection(
  active: RefObject<(() => void) | null> | undefined,
  dismiss: (() => void) | undefined,
) {
  const close = useRef(dismiss);
  close.current = dismiss;
  const selected = !!dismiss;
  useLayoutEffect(() => {
    if (!active || !selected) return;
    active.current?.();
    const clear = () => close.current?.();
    active.current = clear;
    return () => {
      if (active.current === clear) active.current = null;
    };
  }, [active, selected]);
}
