import { useLayoutEffect, useRef, useState, type RefObject } from 'react';

type Point = { x: number; y: number };
const distance = (a: Point, b: Point) => Math.hypot(a.x - b.x, a.y - b.y);
export const comicZoom = (value: number) => Math.max(1, Math.min(5, value));

interface Gestures {
  root: RefObject<HTMLDivElement | null>;
  stage: RefObject<HTMLDivElement | null>;
  scope: string;
  strip: boolean;
  disabled: boolean;
  zoom: number;
  saveZoom: (scale: number) => void;
  canTurn: (direction: number) => boolean;
  turn: (direction: number) => void;
  toggle: () => void;
}

// Directions here are physical edges. Only ComicReaderView maps them to pages,
// including RTL, the other half of a spread and the next pair of portraits.
export function useComicGestures(options: Gestures) {
  const { root, stage, scope, strip, disabled, zoom } = options;
  const actions = useRef(options);
  actions.current = options;
  const [offset, setOffset] = useState(0);
  const [edge, setEdge] = useState(0);

  useLayoutEffect(() => {
    if (disabled) return;
    const el = root.current!;
    const content = stage.current!;
    content.style.scale = String(zoom);
    const fingers = new Map<number, Point>();
    let start: Point, previous: Point, tap: Point | undefined;
    let pinch: { span: number; scale: number; anchor: Point } | undefined;
    let mode: 'tap' | 'turn' | 'pan';
    let scale = zoom,
      x = 0,
      origin = 0,
      timer = 0,
      frame = 0;
    let twice = false;

    function clearTap() {
      window.clearTimeout(timer);
      tap = undefined;
      setEdge(0);
    }
    function slide(value: number) {
      x = value;
      setOffset(value);
    }
    function reset() {
      clearTap();
      cancelAnimationFrame(frame);
      slide(0);
      fingers.clear();
      pinch = undefined;
      content.style.scale = String(zoom);
      scale = zoom;
    }
    function settle(cancel: boolean) {
      const direction = !cancel && Math.abs(x) > 40 ? -Math.sign(x) : 0;
      const from = x,
        end = -direction * el.clientWidth;
      const duration = 75 + (130 * Math.abs(end - from)) / el.clientWidth;
      const begin = performance.now();
      function tick(now: number) {
        const t = Math.max(0, (now - begin) / duration);
        if (
          t >= 1 ||
          document.documentElement.dataset.reduceMotion === 'true' ||
          window.matchMedia('(prefers-reduced-motion: reduce)').matches
        ) {
          slide(0);
          if (direction) actions.current.turn(direction);
        } else {
          slide(end + (from - end) * (1 - t) ** 3);
          frame = requestAnimationFrame(tick);
        }
      }
      tick(begin);
    }
    function anchor(point: Point) {
      return { x: (el.scrollLeft + point.x) / scale, y: (el.scrollTop + point.y) / scale };
    }
    function magnify(value: number, at: Point, focus: Point) {
      scale = comicZoom(value);
      content.style.scale = String(scale);
      el.scrollLeft = at.x * scale - focus.x;
      el.scrollTop = at.y * scale - focus.y;
    }
    function point(e: PointerEvent) {
      const rect = el.getBoundingClientRect();
      return { x: e.clientX - rect.left, y: e.clientY - rect.top };
    }
    function down(e: PointerEvent) {
      if (e.button !== 0 || (e.target as Element).closest('button')) return;
      el.setPointerCapture(e.pointerId);
      const p = point(e);
      twice = !!tap && distance(tap, p) <= 100;
      clearTap();
      cancelAnimationFrame(frame);
      fingers.set(e.pointerId, p);
      if (fingers.size === 1) {
        start = previous = p;
        origin = x;
        mode = x ? 'turn' : 'tap';
      } else {
        // A second finger owns the rest of the gesture, even after lifting.
        slide(0);
        mode = 'pan';
        const [a, b] = fingers.values();
        pinch = {
          span: Math.max(1, distance(a, b)),
          scale,
          anchor: anchor({ x: (a.x + b.x) / 2, y: (a.y + b.y) / 2 }),
        };
      }
    }
    function move(e: PointerEvent) {
      if (!fingers.has(e.pointerId)) return;
      const p = point(e);
      fingers.set(e.pointerId, p);
      if (pinch) {
        const [a, b] = fingers.values();
        magnify((pinch.scale * distance(a, b)) / pinch.span, pinch.anchor, {
          x: (a.x + b.x) / 2,
          y: (a.y + b.y) / 2,
        });
        return;
      }
      const dx = p.x - start.x;
      if (mode === 'tap') {
        if (distance(p, start) < 18) return;
        mode =
          !strip &&
          scale === 1 &&
          el.scrollWidth <= el.clientWidth + 1 &&
          Math.abs(dx) > Math.abs(p.y - start.y)
            ? 'turn'
            : 'pan';
      }
      if (mode === 'turn') {
        const next = Math.max(-el.clientWidth, Math.min(el.clientWidth, origin + dx));
        slide(actions.current.canTurn(-Math.sign(next)) ? next : 0);
      } else if (!strip || scale > 1 || e.pointerType === 'mouse') {
        el.scrollLeft += previous.x - p.x;
        const scroll = strip && scale === 1 ? content : el;
        scroll.scrollTop += previous.y - p.y;
      }
      previous = p;
    }
    function end(e: PointerEvent) {
      if (!fingers.delete(e.pointerId)) return;
      const cancelled = e.type !== 'pointerup';
      if (fingers.size) {
        if (fingers.size === 1) {
          pinch = undefined;
          [previous] = fingers.values();
        }
        return;
      }
      if (scale !== zoom) actions.current.saveZoom(scale);
      if (mode === 'turn' && x) settle(cancelled);
      if (cancelled || mode !== 'tap') return;
      const p = point(e);
      if (distance(start, p) >= 18) return;
      if (twice) {
        magnify(scale > 1 ? 1 : 2, anchor(p), p);
        actions.current.saveZoom(scale);
        return;
      }
      tap = p;
      const ratio = p.x / el.clientWidth;
      const direction = strip || scale > 1 ? 0 : ratio < 0.27 ? -1 : ratio > 0.73 ? 1 : 0;
      if (direction && actions.current.canTurn(direction)) setEdge(direction);
      timer = window.setTimeout(
        () => {
          clearTap();
          if (direction) actions.current.turn(direction);
          else actions.current.toggle();
        },
        direction ? 300 : 200,
      );
    }
    el.addEventListener('pointerdown', down);
    el.addEventListener('pointermove', move);
    el.addEventListener('pointerup', end);
    el.addEventListener('pointercancel', end);
    el.addEventListener('lostpointercapture', end);
    window.addEventListener('blur', reset);
    window.addEventListener('pagehide', reset);
    return () => {
      reset();
      el.removeEventListener('pointerdown', down);
      el.removeEventListener('pointermove', move);
      el.removeEventListener('pointerup', end);
      el.removeEventListener('pointercancel', end);
      el.removeEventListener('lostpointercapture', end);
      window.removeEventListener('blur', reset);
      window.removeEventListener('pagehide', reset);
    };
  }, [root, stage, scope, strip, disabled, zoom]);
  return { offset, edge };
}
