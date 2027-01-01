import { createContext, useCallback, useContext, useEffect, useRef } from 'react';
import { inspectProgressEvent, storageWarning } from '../api/readingOutbox';
import { cloudAvailable, connectionEpoch } from '../api/cloudConnection';
import { api } from '../api/client';
import { formatLocalDateIso } from './locators';
import { ReadingVisitContext } from './readingVisit';

// The settings dialog covers an otherwise mounted reader, even while the
// browser itself is focused. Its keyboard and wheel events are not reading.
export const ReadingPausedContext = createContext(false);
const idleLimit = 180000;

// Match the native ForegroundReadingTime stopwatch. Each foreground visit
// qualifies once at five seconds. Checkpointing never starts another visit.
export function useReadingClock(
  bookKey: string,
  ready: boolean,
  onLeave: () => void,
  narrating?: { current: boolean },
  fileSha256?: string,
) {
  const visitSlot = useContext(ReadingVisitContext);
  useEffect(() => {
    if (ready && visitSlot) visitSlot.targetRead = true;
  }, [ready, visitSlot]);
  const paused = useContext(ReadingPausedContext);
  const active = ready && !paused;
  const opened = useRef<string | null>(null);
  useEffect(() => {
    // All three primary readers set ready only after a readable location.
    // Layout changes and a retried frame remain part of the same visit.
    const edition = JSON.stringify([bookKey, fileSha256]);
    if (!active || !cloudAvailable() || opened.current === edition) return;
    const epoch = connectionEpoch();
    opened.current = edition;
    const visit = fileSha256 ? api.recordReadingOpen(bookKey, fileSha256) : api.recordReadingOpen(bookKey);
    void visit.catch(() => {
      if (epoch === connectionEpoch() && cloudAvailable()) storageWarning();
    });
  }, [bookKey, active, fileSha256]);

  const frameInput = useRef<(() => void) | null>(null);
  const leave = useRef(onLeave);
  useEffect(() => {
    leave.current = onLeave;
  });
  useEffect(() => {
    if (!active || !cloudAvailable()) return;
    const epoch = connectionEpoch();
    let disconnected = false;
    const live = () => !disconnected && epoch === connectionEpoch() && cloudAvailable();
    let activity = Date.now();
    let start: number | undefined;
    let wallStart = 0;
    let reported = 0;
    let away = false;
    let playingInHost = false;
    const visibleOrPlaying = () => (playingInHost && narrating?.current) ||
      (!document.hidden && document.hasFocus());
    let left = false;
    const touch = () => {
      activity = Date.now();
    };
    const resume = () => {
      if (!live() || away || !visibleOrPlaying() || start !== undefined) return;
      left = false;
      start = performance.now();
      wallStart = Date.now();
      reported = 0;
      touch();
    };
    const checkpoint = (finish: boolean) => {
      if (!live() || start === undefined) return;
      const idle = narrating?.current ? 0 : Math.max(0, Date.now() - activity - idleLimit);
      const elapsed = Math.floor((performance.now() - start - idle) / 1000);
      if (elapsed >= 5 && (finish || idle || elapsed - reported >= 30)) {
        // Count complete seconds at each local midnight, including DST days.
        while (reported < elapsed) {
          const day = new Date(wallStart + 1000 * (reported + 1) - 1);
          const next = new Date(day.getFullYear(), day.getMonth(), day.getDate() + 1);
          const end = Math.min(elapsed, Math.floor((next.getTime() - wallStart) / 1000));
          const count = end - reported;
          const date = formatLocalDateIso(day);
          void api.addReadingTime(bookKey, { deltaSeconds: count, date, fileSha256 }).catch(() => {
            if (live()) storageWarning();
          });
          reported += count;
        }
      }
      if (finish || idle) start = undefined;
    };
    const pause = () => {
      if (left || !live()) return;
      left = true;
      checkpoint(true);
      leave.current();
    };
    const visibility = () => (visibleOrPlaying() ? resume() : pause());
    const playback = () => {
      playingInHost = !!narrating?.current;
      if (playingInHost) touch();
      visibility();
    };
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
      if (!visibleOrPlaying()) pause();
    };
    const input = () => {
      // A throttled interval might not have closed an idle visit yet.
      if (Date.now() - activity > idleLimit) checkpoint(false);
      touch();
      resume();
    };
    // Iframe events don't bubble to the shell. Resume on the actual turn,
    // even if the next timer callback comes more than a second later.
    // A turn may still be inside the debounce window when the user asks
    // to choose between devices. Capture it before opening the dialog.
    const savePosition = () => {
      if (live()) leave.current();
    };
    const stop = () => {
      disconnected = true;
      start = undefined;
    };
    window.addEventListener('anx:cloud-paused', stop);
    window.addEventListener('offline', stop);
    window.addEventListener(inspectProgressEvent, savePosition);
    frameInput.current = input;
    resume();
    const tick = window.setInterval(() => {
      if (!visibleOrPlaying()) return pause();
      // Only audio actually playing in this reader counts as activity. A
      // stalled request, paused sentence or voice audition does not.
      if (narrating?.current) input();
      checkpoint(false);
    }, 1000);
    for (const name of ['pointerdown', 'keydown', 'wheel']) window.addEventListener(name, input);
    document.addEventListener('visibilitychange', visibility);
    window.addEventListener('pagehide', hide);
    window.addEventListener('anx:native-leave', hide);
    window.addEventListener('anx:native-narrating', playback);
    window.addEventListener('anx:native-resume', show);
    window.addEventListener('pageshow', show);
    window.addEventListener('blur', blur);
    window.addEventListener('focus', resume);
    return () => {
      window.removeEventListener('anx:cloud-paused', stop);
      window.removeEventListener('offline', stop);
      window.removeEventListener(inspectProgressEvent, savePosition);
      frameInput.current = null;
      window.clearInterval(tick);
      for (const name of ['pointerdown', 'keydown', 'wheel']) window.removeEventListener(name, input);
      document.removeEventListener('visibilitychange', visibility);
      window.removeEventListener('pagehide', hide);
      window.removeEventListener('anx:native-leave', hide);
      window.removeEventListener('anx:native-narrating', playback);
      window.removeEventListener('anx:native-resume', show);
      window.removeEventListener('pageshow', show);
      window.removeEventListener('blur', blur);
      window.removeEventListener('focus', resume);
      pause();
    };
  }, [active, bookKey, narrating, fileSha256]);
  return useCallback(() => frameInput.current?.(), []);
}
