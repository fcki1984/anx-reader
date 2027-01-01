import { createContext, useCallback, useContext, useEffect, useRef } from 'react';
import { captureInterruptedReading, inspectProgressEvent, interruptReadingEvent, storageWarning } from '../api/readingOutbox';
import { cloudAvailable, connectionEpoch } from '../api/cloudConnection';
import { api } from '../api/client';
import { formatLocalDateIso } from './locators';
import { ReadingVisitContext } from './readingVisit';

// The settings dialog covers an otherwise mounted reader, even while the
// browser itself is focused. Its keyboard and wheel events are not reading.
export const ReadingPausedContext = createContext(false);

// A readable, focused page remains a reading surface while the reader is
// still. Hidden playback counts only with a live signal from the native host.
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

  // A settings or history overlay leaves the reader and its player mounted.
  // Pause the same interval so subsecond credit and native play/pause events
  // survive the overlay, without counting the time it covered the page.
  const covered = useRef(paused);
  const checkVisibility = useRef<(() => void) | null>(null);
  useEffect(() => {
    covered.current = paused;
    checkVisibility.current?.();
  }, [paused]);
  const frameInput = useRef<(() => void) | null>(null);
  const leave = useRef(onLeave);
  useEffect(() => {
    leave.current = onLeave;
  });
  useEffect(() => {
    if (!ready || !cloudAvailable()) return;
    const epoch = connectionEpoch();
    let disconnected = false;
    const live = () => !disconnected && epoch === connectionEpoch() && cloudAvailable();
    let remainder = 0;
    let start: number | undefined;
    let wallStart = 0;
    let reported = 0;
    let away = false;
    let playingInHost = false;
    const visibleOrPlaying = () => !covered.current && (
      (playingInHost && narrating?.current) || (!document.hidden && document.hasFocus()));
    let left = false;
    const resume = () => {
      if (!live() || away || !visibleOrPlaying() || start !== undefined) return;
      left = false;
      // Keep sub-second audio fragments, excluding the gap between sentences.
      start = performance.now() - remainder;
      wallStart = Date.now() - remainder;
      reported = 0;
    };
    const checkpoint = (finish: boolean) => {
      if (start === undefined) return;
      const milliseconds = Math.max(0, performance.now() - start);
      const elapsed = Math.floor(milliseconds / 1000);
      if (finish || elapsed - reported >= 30) {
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
      if (finish) {
        remainder = milliseconds % 1000;
        start = undefined;
      }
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
    // A turn may still be inside the debounce window when the user asks
    // to choose between devices. Capture it before opening the dialog.
    const savePosition = () => {
      if (live()) leave.current();
    };
    const stop = (event: Event) => {
      if (disconnected) return;
      disconnected = true;
      // Finalize the last readable turn before the outbox drops this visit.
      // An explicit session change must never carry over to another login.
      if (!left && (event.type === interruptReadingEvent || !cloudAvailable())) {
        captureInterruptedReading(() => {
          checkpoint(true);
          leave.current();
        });
      }
      start = undefined;
    };
    window.addEventListener('anx:cloud-paused', stop);
    window.addEventListener(interruptReadingEvent, stop);
    window.addEventListener(inspectProgressEvent, savePosition);
    checkVisibility.current = visibility;
    frameInput.current = resume;
    resume();
    const tick = window.setInterval(() => {
      if (!visibleOrPlaying()) return pause();
      if (live()) checkpoint(false);
    }, 1000);
    for (const name of ['pointerdown', 'keydown', 'wheel']) window.addEventListener(name, resume);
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
      window.removeEventListener(interruptReadingEvent, stop);
      window.removeEventListener(inspectProgressEvent, savePosition);
      checkVisibility.current = null;
      frameInput.current = null;
      window.clearInterval(tick);
      for (const name of ['pointerdown', 'keydown', 'wheel']) window.removeEventListener(name, resume);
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
  }, [ready, bookKey, narrating, fileSha256]);
  return useCallback(() => frameInput.current?.(), []);
}
