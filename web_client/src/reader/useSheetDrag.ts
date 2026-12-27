import { useLayoutEffect, useRef, type PointerEvent } from 'react';

// Only the non-interactive header owns a downward drag. The browser keeps
// selection, text scrolling, pinch zoom and horizontal navigation gestures.
export function useSheetDrag(enabled: boolean, close: () => void) {
  const shade = useRef<HTMLDivElement>(null);
  const sheet = useRef<HTMLElement>(null);
  const gesture = useRef<{
    panel: HTMLElement;
    id: number;
    x: number;
    y: number;
    distance: number;
    height: number;
  }>(null);

  function finish(dismiss = false) {
    const current = gesture.current;
    if (!current) return;
    gesture.current = null;
    const { panel, id } = current;
    if (panel.hasPointerCapture(id)) panel.releasePointerCapture(id);
    delete panel.dataset.dragging;
    panel.style.removeProperty('--anx-sheet-drag');
    if (shade.current) {
      delete shade.current.dataset.dragging;
      shade.current.style.removeProperty('opacity');
    }
    if (dismiss) {
      panel.dataset.swipeExit = 'true';
      close();
    }
  }

  useLayoutEffect(() => {
    if (!enabled) return;
    if (sheet.current) delete sheet.current.dataset.swipeExit;
    const cancel = () => finish();
    const another = (event: globalThis.PointerEvent) => {
      if (gesture.current && event.pointerId !== gesture.current.id) cancel();
    };
    document.addEventListener('pointerdown', another, true);
    window.addEventListener('blur', cancel);
    window.addEventListener('resize', cancel);
    return () => {
      cancel();
      document.removeEventListener('pointerdown', another, true);
      window.removeEventListener('blur', cancel);
      window.removeEventListener('resize', cancel);
    };
  }, [enabled]);

  const props = enabled
    ? {
        ref: sheet,
        onPointerDown(event: PointerEvent<HTMLElement>) {
          const target = event.target as Element;
          if (
            event.pointerType !== 'touch' ||
            !event.isPrimary ||
            event.clientX < 22 ||
            event.clientX > innerWidth - 22 ||
            !target.closest('[data-reader-grip]') ||
            target.closest('button, input, select, textarea, a, [role="button"]')
          )
            return;
          const panel = event.currentTarget;
          const id = event.pointerId;
          gesture.current = {
            panel,
            id,
            x: event.clientX,
            y: event.clientY,
            distance: 0,
            height: panel.offsetHeight,
          };
          panel.setPointerCapture(id);
        },
        onPointerMove(event: PointerEvent<HTMLElement>) {
          const current = gesture.current;
          if (!current || event.pointerId !== current.id) return;
          const { panel, x, y, height } = current;
          const distance = Math.max(0, event.clientY - y);
          if (!current.distance) {
            if (Math.abs(event.clientX - x) > Math.max(6, distance)) return finish();
            if (distance < 6) return;
          }
          current.distance = distance;
          panel.dataset.dragging = 'true';
          panel.style.setProperty('--anx-sheet-drag', distance + 'px');
          if (shade.current) {
            shade.current.dataset.dragging = 'true';
            shade.current.style.opacity = String(Math.max(0, 1 - distance / height));
          }
        },
        onPointerUp(event: PointerEvent<HTMLElement>) {
          const current = gesture.current;
          if (current && current.id === event.pointerId)
            finish(current.distance >= Math.min(96, current.height * 0.24));
        },
        onPointerCancel: () => finish(),
        onLostPointerCapture: () => finish(),
      }
    : {};
  return { shade, props };
}
