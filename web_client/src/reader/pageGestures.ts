// Keep two em next to the text. On narrow margins reserve half for the
// reader's fingers/selection and leave the outer half clickable.
export function pageStrip(margin: number, em: number) {
  return Math.max(0, margin - Math.min(2 * em, margin / 2));
}

export type PageWheel = Pick<WheelEvent, 'deltaMode' | 'deltaY'>;
export function isPageWheel(event: WheelEvent) {
  return !event.defaultPrevented && !event.buttons && !event.ctrlKey && !event.metaKey && !event.altKey && !event.shiftKey &&
    !!event.deltaY && Math.abs(event.deltaY) > Math.abs(event.deltaX);
}

// Browsers provide deltas, not gesture boundaries. A wheel notch can be a
// line/page unit or 100/120 CSS pixels. Accumulate smaller trackpad samples
// once, then consume their momentum until a pause or deliberate reversal.
export function pageWheel() {
  let lastTime = -Infinity, lastSize = 0, direction = 0, amount = 0, latched = false;
  return ({ deltaMode, deltaY }: PageWheel, now = performance.now(), scrolling = false) => {
    const next = Math.sign(deltaY);
    const size = Math.abs(deltaY);
    if (!size) return 0;
    const gap = now - lastTime;
    const notch = deltaMode !== 0 || size === 100 || size === 120;
    if (gap > 160 || direction !== next || notch && (size === lastSize || gap > 42) ||
        latched && size > 30 && lastSize < 7 && gap > 42) {
      amount = 0;
      latched = false;
    }
    direction = next;
    lastTime = now;
    lastSize = size;
    amount += size;
    if (scrolling) latched = true;
    if (latched || !notch && amount < 36) return 0;
    latched = true;
    return direction;
  };
}
