// The cloud has no offline editing mode. Every response and deferred UI
// action belongs to one uninterrupted visit, even after re-login to the same library.
let epoch = 0;
let lifecycle = new AbortController();
export function visitSignal(signal?: AbortSignal | null) {
  return signal ? AbortSignal.any([lifecycle.signal, signal]) : lifecycle.signal;
}
let pause = '';
const listeners = new Set<() => void>();
export const cloudAvailable = () => !pause;
export const connectionEpoch = () => epoch;
export const pauseReason = () => pause;

export function observeConnection(notify: () => void) {
  listeners.add(notify);
  return () => { listeners.delete(notify); };
}

export function endCloudVisit() {
  epoch++;
  const previous = lifecycle;
  lifecycle = new AbortController();
  previous.abort();
  window.dispatchEvent(new Event('anx:cloud-paused'));
}

export function reportConnectionLoss(reason = '暂时连不上云书库') {
  if (pause) return;
  pause = reason;
  endCloudVisit();
  listeners.forEach((notify) => notify());
}

export function resumeCloud() {
  if (!pause) return;
  pause = '';
  listeners.forEach((notify) => notify());
}
