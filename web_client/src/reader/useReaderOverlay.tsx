import { useLayoutEffect, useRef, useState } from 'react';
import { useSheetDrag } from './useSheetDrag';
import { useReaderTouch } from './useReaderTouch';
import { useAnxTheme } from '../theme/ThemeContext';
import './readerOverlay.css';

// Only a drawer covering the page owns navigation. A desktop split view keeps
// the book interactive. Keep the scrim and the same panel mounted through exit.
export function useReaderOverlay<P extends string>(
  requested: P,
  breakpoint: number,
  popup: boolean,
  close: () => void,
) {
  const { reduceMotion } = useAnxTheme();
  const [narrow, setNarrow] = useState(() => innerWidth < breakpoint);
  useLayoutEffect(() => {
    const resize = () => setNarrow(innerWidth < breakpoint);
    window.addEventListener('resize', resize);
    return () => window.removeEventListener('resize', resize);
  }, [breakpoint]);
  const modal =
    narrow &&
    (requested === 'toc' ||
      requested === 'notes' ||
      requested === 'thought' ||
      (requested === 'ai' && popup));
  const [last, keep] = useState<P>();
  const exiting = requested === 'none' && narrow && last;
  const panel = exiting || requested;
  const active = modal || !!exiting;

  const { held, release } = useReaderTouch(active);
  useLayoutEffect(() => {
    if (!exiting) {
      keep(modal ? requested : undefined);
      return;
    }
    let elapsed = false;
    const finish = () => {
      elapsed = true;
      if (!held.current) keep(undefined);
    };
    release.current = (event) => {
      if (event.cancelable) event.preventDefault();
      if (elapsed) keep(undefined);
    };
    const timeout = reduceMotion ? undefined : window.setTimeout(finish, 160);
    if (reduceMotion) finish();
    return () => {
      window.clearTimeout(timeout);
      release.current = null;
    };
  }, [requested, modal, exiting, reduceMotion, held, release]);
  const blocked = useRef(false);
  blocked.current = active;
  const sheet = active && (panel === 'thought' || panel === 'ai');
  const drag = useSheetDrag(sheet && !exiting, close);
  return {
    panel,
    blocked,
    active,
    sheet,
    props: {
      ...drag.props,
      'data-reader-overlay': active ? (sheet ? 'sheet' : 'drawer') : undefined,
      'data-closing': !!exiting || undefined,
      inert: !!exiting,
    },
    backdrop: active && (
      <div
        ref={drag.shade}
        aria-hidden
        className="anx-reader-backdrop"
        data-closing={!!exiting || undefined}
        onClick={exiting ? undefined : close}
      />
    ),
  };
}

// The speech controller floats above the book. Its visual exit must never
// hold a navigation layer open or let audio continue during the fade.
export function useSpeechBar(open: boolean, breakpoint: number) {
  const { reduceMotion } = useAnxTheme();
  const [leaving, setLeaving] = useState(false);
  useLayoutEffect(() => {
    if (open || reduceMotion || innerWidth >= breakpoint) {
      setLeaving(open && !reduceMotion && innerWidth < breakpoint);
      return;
    }
    if (!leaving) return;
    const timer = window.setTimeout(() => setLeaving(false), 160);
    return () => window.clearTimeout(timer);
  }, [open, leaving, breakpoint, reduceMotion]);
  return open || leaving;
}
