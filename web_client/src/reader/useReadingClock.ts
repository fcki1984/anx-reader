import { useEffect, useRef } from 'react';
import { api } from '../api/client';
import { formatLocalDateIso } from './locators';

// Match the native ForegroundReadingTime stopwatch. Each foreground visit
// qualifies once at five seconds. Checkpointing never starts another visit.
export function useReadingClock(bookKey: string, ready: boolean, onLeave: () => void) {
  const activity = useRef(Date.now());
  const leave = useRef(onLeave);
  useEffect(() => {
    leave.current = onLeave;
  });
  useEffect(() => {
    if (!ready) return;
    let start: number | undefined;
    let wallStart = 0;
    let reported = 0;
    let away = false;
    let left = false;
    const touch = () => {
      activity.current = Date.now();
    };
    const resume = () => {
      if (away || document.hidden || !document.hasFocus() || start !== undefined) return;
      left = false;
      start = performance.now();
      wallStart = Date.now();
      reported = 0;
      touch();
    };
    const checkpoint = (finish: boolean) => {
      if (start === undefined) return;
      const idle = Math.max(0, Date.now() - activity.current - 180000);
      const elapsed = Math.floor((performance.now() - start - idle) / 1000);
      if (elapsed >= 5 && (finish || idle || elapsed - reported >= 30)) {
        // Count complete seconds at each local midnight, including DST days.
        while (reported < elapsed) {
          const day = new Date(wallStart + 1000 * (reported + 1) - 1);
          const next = new Date(day.getFullYear(), day.getMonth(), day.getDate() + 1);
          const end = Math.min(elapsed, Math.floor((next.getTime() - wallStart) / 1000));
          const count = end - reported;
          const date = formatLocalDateIso(day);
          void api.addReadingTime(bookKey, { deltaSeconds: count, date }).catch(() => {
            // The outbox already reports storage failures. Unacknowledged
            // network writes retain their original idempotency key.
          });
          reported += count;
        }
      }
      if (finish || idle) start = undefined;
    };
    const pause = () => {
      if (left) return;
      left = true;
      checkpoint(true);
      leave.current();
    };
    const visibility = () => (document.hidden ? pause() : resume());
    const hide = () => {
      away = true;
      pause();
    };
    const show = () => {
      away = false;
      resume();
    };
    const blur = () => {
      // Moving focus into Foliate's same-page iframe also sends window.blur.
      if (!document.hasFocus()) pause();
    };
    const input = () => {
      touch();
      resume();
    };
    resume();
    const tick = window.setInterval(() => {
      if (document.hidden || !document.hasFocus()) return pause();
      // EPUB turns can originate inside an iframe and refresh the shared ref.
      if (start === undefined && Date.now() - activity.current < 1000) resume();
      checkpoint(false);
    }, 1000);
    for (const name of ['pointerdown', 'keydown', 'wheel']) window.addEventListener(name, input);
    document.addEventListener('visibilitychange', visibility);
    window.addEventListener('pagehide', hide);
    window.addEventListener('pageshow', show);
    window.addEventListener('blur', blur);
    window.addEventListener('focus', resume);
    return () => {
      window.clearInterval(tick);
      for (const name of ['pointerdown', 'keydown', 'wheel']) window.removeEventListener(name, input);
      document.removeEventListener('visibilitychange', visibility);
      window.removeEventListener('pagehide', hide);
      window.removeEventListener('pageshow', show);
      window.removeEventListener('blur', blur);
      window.removeEventListener('focus', resume);
      pause();
    };
  }, [ready, bookKey]);
  return activity;
}
