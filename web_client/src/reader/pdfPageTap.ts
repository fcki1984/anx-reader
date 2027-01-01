import { useLayoutEffect, useRef, useState, type RefObject } from 'react';
import { isPageWheel, pageWheel } from './pageGestures';

// Measure each side independently. Use the clipped slots, not the original
// canvas, and never put a click target over the browser's scrollbar.
export function pdfArrowPosition(width: number, left: number, right: number) {
  return { left: Math.max(0, left), right: Math.max(0, width - right) };
}

export function usePdfArrows(viewport: RefObject<HTMLElement | null>, pages: number[], enabled: boolean) {
  const [position, setPosition] = useState({ left: 0, right: 0, scrollbar: 0 });
  useLayoutEffect(() => {
    const el = viewport.current;
    if (!el || !enabled) return;
    const slots = [...el.querySelectorAll<HTMLElement>('[data-pdf-slot]')];
    if (!slots.length) return;
    const update = () => {
      const start = el.getBoundingClientRect().left;
      const bounds = slots.map((slot) => slot.getBoundingClientRect());
      const next = pdfArrowPosition(el.clientWidth,
        Math.min(...bounds.map((rect) => rect.left)) - start,
        Math.max(...bounds.map((rect) => rect.right)) - start);
      const scrollbar = el.offsetWidth - el.clientWidth;
      setPosition(old => old.left === next.left && old.right === next.right && old.scrollbar === scrollbar
        ? old : { ...next, scrollbar });
    };
    const observer = new ResizeObserver(update);
    observer.observe(el);
    slots.forEach((slot) => observer.observe(slot));
    el.addEventListener('scroll', update, { passive: true });
    update();
    return () => {
      observer.disconnect();
      el.removeEventListener('scroll', update);
    };
  }, [enabled, viewport, pages]);
  return position;
}

export function hasPdfSelection(viewport: HTMLElement | null) {
  const range = window.getSelection();
  return !!(range && !range.isCollapsed && viewport?.contains(range.anchorNode));
}

export function clearPdfSelection(viewport: HTMLElement | null) {
  if (hasPdfSelection(viewport)) window.getSelection()?.removeAllRanges();
}

export function usePdfWheel(
  viewport: RefObject<HTMLElement | null>, enabled: boolean, spread: boolean, step: (delta: number) => void,
  parallel = false,
) {
  const move = useRef(step);
  move.current = step;
  useLayoutEffect(() => {
    const el = viewport.current, pane = el?.parentElement;
    if ((!enabled && !parallel) || !el || !pane) return;
    const wheel = pageWheel();
    const onWheel = (e: WheelEvent) => {
      if (!(e.target instanceof Element) || !isPageWheel(e) ||
          !e.target.closest('[data-pdf-viewport],.reader-page-arrow') ||
          e.target.closest('input,textarea,select,dialog,[data-pdf-selection],[data-reader-toolbar]') ||
          document.querySelector('dialog[open]') || hasPdfSelection(el)) return;
      if (parallel && document.activeElement !== el) el.focus({ preventScroll: true });
      if (!enabled) return;
      // Never change a spread or overflow page on a wheel notch, even
      // after pausing at its edge. Let the browser pan the paper normally.
      if (spread || el.scrollHeight > el.clientHeight || el.scrollWidth > el.clientWidth) {
        if (!el.contains(e.target)) {
          // The margin buttons sit beside the scroller in the DOM.
          e.preventDefault();
          el.scrollTop += e.deltaY * (e.deltaMode === 1 ? 16 : e.deltaMode === 2 ? el.clientHeight : 1);
        }
        return;
      }
      e.preventDefault();
      const delta = wheel(e);
      if (delta) move.current(delta);
    };
    pane.addEventListener('wheel', onWheel, { passive: false });
    return () => pane.removeEventListener('wheel', onWheel);
  }, [viewport, enabled, spread, parallel]);
}

export function pdfStep(current: number, total: number, delta: number, spread: boolean, separateCover: boolean) {
  if (total <= 0) return current;
  if (!spread) return Math.max(1, Math.min(total, current + delta));
  if (separateCover && current === 1) return delta > 0 && total > 1 ? 2 : 1;
  const first = current - ((current + (separateCover ? 0 : 1)) % 2);
  if (delta > 0) return first + 2 <= total ? first + 2 : current;
  return first === 1 ? current : Math.max(1, first - 2);
}

export function pdfShortcutBlocked(event: KeyboardEvent) {
  return event.isComposing || event.defaultPrevented || event.altKey || event.ctrlKey || event.metaKey ||
    !!document.querySelector('dialog[open]') ||
    (event.target instanceof Element && !!event.target.closest(
      'input,textarea,select,[contenteditable="true"],[role="textbox"],[role="slider"],.anx-pdf-panel,[data-pdf-selection]',
    ));
}
