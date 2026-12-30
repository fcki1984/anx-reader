import { Maximize2, Minimize2 } from 'lucide-react';
import { useLayoutEffect, useRef, useState, type PointerEvent } from 'react';
import type { useChatDisplay } from '../components/ChatDisplay';
import './bookChat.css';

type Display = ReturnType<typeof useChatDisplay>;

// Keep the reader's split pane in the layout while its conversation covers the
// screen. The same DOM also owns the composer, live reply and scroll anchor.
export function BookChatControls({
  display,
  expanded,
  setExpanded,
}: {
  display: Display;
  expanded: boolean;
  setExpanded: (expanded: boolean) => void;
}) {
  const {
    values: { font },
    update,
  } = display;
  const label = expanded ? '收起书内对话' : '展开书内对话';
  return (
    <>
      <button
        type="button"
        aria-label="减小会话字号"
        title={'减小会话字号 · ' + font + ' px'}
        disabled={font <= 10}
        onClick={() => update({ font: font - 1 })}
      >
        A−
      </button>
      <button
        type="button"
        aria-label="增大会话字号"
        title={'增大会话字号 · ' + font + ' px'}
        disabled={font >= 24}
        onClick={() => update({ font: font + 1 })}
      >
        A+
      </button>
      <button
        type="button"
        aria-label={label}
        title={label}
        aria-expanded={expanded}
        data-book-chat-collapse={expanded || undefined}
        onClick={() => setExpanded(!expanded)}
      >
        {expanded ? <Minimize2 size={17} /> : <Maximize2 size={17} />}
      </button>
    </>
  );
}

type Drag = { id: number; pane: HTMLElement; start: number; size: number; next?: number };

export function BookChatDivider({ display }: { display: Display }) {
  const {
    values: { edge, mode, width, height },
    update,
  } = display;
  const bottom = edge === 'bottom';
  const min = bottom ? 320 : 280;
  const [bounds, setBounds] = useState({ now: min, max: 800 });
  const divider = useRef<HTMLDivElement>(null);
  const drag = useRef<Drag | null>(null);
  const save = (size: number) => update(bottom ? { height: size } : { width: size });
  const clamp = (size: number) => Math.min(bounds.max, Math.max(min, Math.round(size / 10) * 10));
  const coordinate = (event: PointerEvent) => (bottom ? event.clientY : event.clientX);

  // Preview locally. A click, a cancelled gesture or a screen rotation must
  // never turn adaptive sizing into an explicit cloud preference.
  function finish(commit = false) {
    const current = drag.current;
    if (!current) return;
    drag.current = null;
    const { pane, id, next, size } = current;
    pane.style.removeProperty('--anx-chat-size');
    if (divider.current?.hasPointerCapture(id)) divider.current.releasePointerCapture(id);
    if (commit && next !== undefined && next !== size && pane.dataset.chatLayout === edge) save(next);
  }
  useLayoutEffect(() => {
    const el = divider.current;
    const pane = el?.closest<HTMLElement>('aside[data-chat-layout]');
    const parent = pane?.parentElement;
    if (!el || !pane || !parent) return;
    const measure = () => {
      const room = bottom ? parent.clientHeight : parent.clientWidth;
      const limit = Math.min(800, room * (bottom ? 0.6 : 0.65), room - (bottom ? 260 : 320));
      const max = Math.max(min, Math.floor(limit / 10) * 10);
      const now = Math.max(min, Math.min(max, bottom ? pane.offsetHeight : pane.offsetWidth));
      setBounds((old) => (old.max === max && old.now === now ? old : { max, now }));
    };
    const observer = typeof ResizeObserver === 'undefined' ? null : new ResizeObserver(measure);
    observer?.observe(pane);
    observer?.observe(parent);
    measure();
    const cancel = () => finish();
    window.addEventListener('blur', cancel);
    window.addEventListener('resize', cancel);
    return () => {
      observer?.disconnect();
      window.removeEventListener('blur', cancel);
      window.removeEventListener('resize', cancel);
      finish();
    };
  }, [edge, mode, width, height]);
  const label = bottom ? '调整书内对话高度' : '调整书内对话宽度';
  return (
    <div
      ref={divider}
      role="separator"
      tabIndex={0}
      className="anx-book-chat-divider"
      aria-orientation={bottom ? 'horizontal' : 'vertical'}
      aria-label={label}
      aria-valuenow={bounds.now}
      aria-valuemin={min}
      aria-valuemax={bounds.max}
      aria-valuetext={bounds.now + ' 像素'}
      title={label + ' · ' + bounds.now + ' px'}
      onKeyDown={(event) => {
        const { key } = event;
        let next;
        if (key === 'Home') next = min;
        else if (key === 'End') next = bounds.max;
        else if (key === (bottom ? 'ArrowUp' : 'ArrowLeft')) next = clamp(bounds.now + 10);
        else if (key === (bottom ? 'ArrowDown' : 'ArrowRight')) next = clamp(bounds.now - 10);
        else return;
        event.preventDefault();
        event.stopPropagation();
        if (next !== bounds.now) save(next);
      }}
      onPointerDown={(event) => {
        const pane = event.currentTarget.closest<HTMLElement>('aside[data-chat-layout]');
        if (!event.isPrimary || event.button !== 0 || !pane || pane.dataset.chatLayout !== edge) return;
        event.preventDefault();
        event.stopPropagation();
        event.currentTarget.setPointerCapture(event.pointerId);
        drag.current = { id: event.pointerId, pane, start: coordinate(event), size: bounds.now };
      }}
      onPointerMove={(event) => {
        const current = drag.current;
        if (!current || event.pointerId !== current.id) return;
        const next = clamp(current.size + current.start - coordinate(event));
        if (next === current.next) return;
        current.next = next;
        current.pane.style.setProperty('--anx-chat-size', next + 'px');
      }}
      onPointerUp={(event) => {
        if (drag.current?.id === event.pointerId) finish(true);
      }}
      onPointerCancel={() => finish()}
      onLostPointerCapture={() => finish()}
    />
  );
}
