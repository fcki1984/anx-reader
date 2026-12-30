import { useLayoutEffect, useRef, useState, type RefObject } from 'react';
import { isPageWheel, pageStrip, pageWheel } from './pageGestures';

// Measure each side independently. Use the clipped slots, not the original
// canvas, and never put a click target over the browser's scrollbar.
export function pdfArrowPosition(width: number, left: number, right: number, em = 16) {
  return { left: pageStrip(left, em), right: pageStrip(width - right, em) };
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
        Math.max(...bounds.map((rect) => rect.right)) - start,
        parseFloat(getComputedStyle(el).fontSize) || 16);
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

export function usePdfWheel(
  viewport: RefObject<HTMLElement | null>, enabled: boolean, step: (delta: number) => void,
) {
  const move = useRef(step);
  move.current = step;
  useLayoutEffect(() => {
    const el = viewport.current, pane = el?.parentElement;
    if (!enabled || !el || !pane) return;
    const wheel = pageWheel();
    const onWheel = (e: WheelEvent) => {
      if (!(e.target instanceof Element) || !isPageWheel(e) ||
          !e.target.closest('[data-pdf-viewport],.reader-page-arrow') ||
          e.target.closest('input,textarea,select,dialog,[data-pdf-selection],[data-reader-toolbar]') ||
          document.querySelector('dialog[open]') || window.getSelection()?.isCollapsed === false) return;
      // A gesture begun on a tall page must not skip it when the last
      // few pixels of its momentum reach the edge.
      const scrolling = e.deltaY > 0 ? el.scrollTop + el.clientHeight < el.scrollHeight - 1 : el.scrollTop > 1;
      const delta = wheel(e, performance.now(), scrolling);
      if (scrolling && el.contains(e.target)) return;
      e.preventDefault();
      if (scrolling) {
        // The margin buttons sit beside the scroller in the DOM.
        el.scrollTop += e.deltaY * (e.deltaMode === 1 ? 16 : e.deltaMode === 2 ? el.clientHeight : 1);
      } else if (delta) move.current(delta);
    };
    pane.addEventListener('wheel', onWheel, { passive: false });
    return () => pane.removeEventListener('wheel', onWheel);
  }, [viewport, enabled]);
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
