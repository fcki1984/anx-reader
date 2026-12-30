import { useLayoutEffect, useState, type RefObject } from 'react';

// Only visible buttons turn a page. Measure the clipped slots, not the
// untrimmed canvas (which may extend far beyond the paper's visible edge).
export function pdfArrowPosition(width: number, left: number, right: number) {
  const space = Math.min(left, width - right);
  // A full-size side button belongs exclusively in the outer margin. When
  // it won't fit, use the permanent footer clearance instead of the text.
  if (space < 48) return { inset: 4, footer: true };
  return { inset: Math.max(2, Math.floor(space - 54)), footer: false };
}

export function usePdfArrows(viewport: RefObject<HTMLElement | null>, pages: number[], enabled: boolean) {
  const [position, setPosition] = useState({ inset: 4, footer: true });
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
      setPosition((previous) => previous.inset === next.inset && previous.footer === next.footer ? previous : next);
    };
    const observer = new ResizeObserver(update);
    observer.observe(el);
    slots.forEach((slot) => observer.observe(slot));
    update();
    return () => observer.disconnect();
  }, [enabled, viewport, pages]);
  return position;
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
