import { useLayoutEffect, useRef, useState, type RefObject } from 'react';

type Point = { x: number; y: number };
export type StripFocus = { page: number; fraction: number; y: number };
type Anchor = Point & { page?: number };
const distance = (a: Point, b: Point) => Math.hypot(a.x - b.x, a.y - b.y);
export const comicZoom = (value: number) => Math.max(0.25, Math.min(5, value));

// A zoom can recycle the tile under the fingers. Translate this image point
// to the same top-edge bookmark that a normal strip scroll would produce.
export function stripBookmark(focus: StripFocus, heightAt: (page: number) => number) {
  let page = focus.page;
  let height = heightAt(page);
  let offset = height * Math.min(focus.fraction, 1) - Math.max(0, focus.y);
  while (offset < 0 && page > 1) {
    height = heightAt(--page);
    offset += height;
  }
  return { page, fraction: Math.max(0, offset / height), second: false };
}

interface Gestures {
  root: RefObject<HTMLDivElement | null>;
  stage: RefObject<HTMLDivElement | null>;
  scope: string;
  strip: boolean;
  disabled: boolean;
  zoom: number;
  saveZoom: (scale: number, focus?: StripFocus) => void;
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

  // The strip is windowed. Adding earlier tiles or changing a letterbox margin
  // shifts the origin, so remember a point on the image, not a scroll ratio.
  const pending = useRef<{ at: Anchor; focus: Point } | null>(null);
  function anchor(point: Point): Anchor {
    const el = root.current!, content = stage.current!;
    const scale = actions.current.zoom;
    const y = el.scrollTop + point.y;
    const tiles = strip ? Array.from(content.querySelectorAll<HTMLElement>('[data-comic-page]')) : [];
    const tile = tiles.find((item) => y < item.offsetTop + item.offsetHeight) ?? tiles.at(-1);
    return {
      page: tile ? Number(tile.dataset.comicPage) : undefined,
      x: (el.scrollLeft + point.x - content.offsetWidth / 2) / scale,
      y: tile ? (y - tile.offsetTop) / tile.offsetHeight : (y - content.offsetHeight / 2) / scale,
    };
  }
  function magnify(value: number, at: Anchor, focus: Point) {
    const next = comicZoom(value);
    if (next === actions.current.zoom) return;
    pending.current = { at, focus };
    const position = at.page ? { page: at.page, fraction: at.y, y: focus.y } : undefined;
    actions.current.saveZoom(next, position);
  }
  function adjustZoom(value: number) {
    const el = root.current!;
    const focus = { x: el.clientWidth / 2, y: el.clientHeight / 2 };
    magnify(value, anchor(focus), focus);
  }
  useLayoutEffect(() => {
    if (!pending.current) return;
    const { at, focus } = pending.current;
    pending.current = null;
    const el = root.current!, content = stage.current!;
    el.scrollLeft = content.offsetWidth / 2 + at.x * zoom - focus.x;
    if (!at.page) el.scrollTop = content.offsetHeight / 2 + at.y * zoom - focus.y;
  }, [zoom, root, stage]);

  useLayoutEffect(() => {
    if (disabled) return;
    const el = root.current!;
    const fingers = new Map<number, Point>();
    let start: Point, previous: Point, tap: Point | undefined;
    let pinch: { span: number; scale: number; anchor: Anchor } | undefined;
    let mode: 'tap' | 'turn' | 'pan';
    let x = 0,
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
      pending.current = null;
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
          scale: actions.current.zoom,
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
          actions.current.zoom <= 1 &&
          el.scrollWidth <= el.clientWidth + 1 &&
          Math.abs(dx) > Math.abs(p.y - start.y)
            ? 'turn'
            : 'pan';
      }
      if (mode === 'turn') {
        const next = Math.max(-el.clientWidth, Math.min(el.clientWidth, origin + dx));
        slide(actions.current.canTurn(-Math.sign(next)) ? next : 0);
      } else if (!strip || actions.current.zoom > 1 || e.pointerType === 'mouse') {
        el.scrollLeft += previous.x - p.x;
        el.scrollTop += previous.y - p.y;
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
      if (mode === 'turn' && x) settle(cancelled);
      if (cancelled || mode !== 'tap') return;
      const p = point(e);
      if (distance(start, p) >= 18) return;
      if (twice) {
        magnify(actions.current.zoom === 1 ? 2 : 1, anchor(p), p);
        return;
      }
      tap = p;
      const ratio = p.x / el.clientWidth;
      const direction = strip || actions.current.zoom > 1 ? 0 : ratio < 0.27 ? -1 : ratio > 0.73 ? 1 : 0;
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
  }, [root, stage, scope, strip, disabled]);
  return { offset, edge, adjustZoom };
}
