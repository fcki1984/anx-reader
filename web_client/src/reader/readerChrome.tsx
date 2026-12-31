import { ChevronLeft, ChevronRight } from 'lucide-react';
import { useCallback, useEffect, useRef, useState, type PointerEvent, type FocusEvent, type MouseEvent, type RefObject } from 'react';
import './readerChrome.css';

function clearArrow(button: HTMLElement) {
  delete button.dataset.hover;
  button.style.removeProperty('--reader-pointer-y');
}

// A transient toolbar isn't a navigation layer. Let useReaderBack handle
// dialogs, menus and panels first, without writing history on mouse movement.
export function useReaderChrome({ blocked, defaultVisible = true, label = '' }: {
  blocked: boolean;
  defaultVisible?: boolean;
  label?: string;
}) {
  const [visible, setVisible] = useState(defaultVisible);
  const [focused, setFocused] = useState(false);
  const [dragging, setDragging] = useState(false);
  const active = useRef(false);
  const timer = useRef<number | undefined>(undefined);
  const leaving = useRef(false);
  const cancel = useCallback(() => {
    window.clearTimeout(timer.current);
    leaving.current = false;
  }, []);
  const show = useCallback(() => {
    cancel();
    setVisible(true);
  }, [cancel]);
  const hide = useCallback(() => {
    cancel();
    setVisible(false);
    setFocused(false);
    active.current = false;
  }, [cancel]);
  const locked = blocked || focused || dragging;
  const leave = useCallback(() => {
    active.current = false;
    if (leaving.current || locked || !visible) return;
    cancel();
    leaving.current = true;
    timer.current = window.setTimeout(hide, 450);
  }, [cancel, hide, locked, visible]);
  const enter = useCallback(() => {
    active.current = true;
    show();
  }, [show]);

  useEffect(() => {
    if (!locked && visible && !active.current) timer.current = window.setTimeout(hide, 3000);
    return cancel;
  }, [locked, visible, hide, cancel]);
  useEffect(() => {
    if (!dragging) return;
    const end = () => setDragging(false);
    window.addEventListener('pointerup', end, true);
    window.addEventListener('pointercancel', end, true);
    window.addEventListener('blur', end);
    return () => {
      window.removeEventListener('pointerup', end, true);
      window.removeEventListener('pointercancel', end, true);
      window.removeEventListener('blur', end);
    };
  }, [dragging]);
  useEffect(() => {
    if (!visible || blocked) return;
    const escape = (e: KeyboardEvent) => {
      if (e.key !== 'Escape' || e.defaultPrevented || e.isComposing || document.querySelector('dialog[open]')) return;
      e.preventDefault();
      hide();
    };
    window.addEventListener('keydown', escape);
    return () => window.removeEventListener('keydown', escape);
  }, [visible, blocked, hide]);

  const touch = useRef(false);
  const rootProps = {
    onPointerMove(e: PointerEvent<HTMLElement>) {
      if (e.pointerType === 'touch' || e.buttons || (e.target as Element).closest('.reader-page-arrow')) return;
      if (e.clientY - e.currentTarget.getBoundingClientRect().top <= 24) enter();
      else if (!(e.target as Element).closest('[data-reader-toolbar]') && active.current) leave();
    },
    onPointerDownCapture(e: PointerEvent<HTMLElement>) {
      touch.current = e.isPrimary && e.pointerType === 'touch';
      // A finger can land anywhere on the page while a mouse remains
      // stationary on the edge. That mouse will not get a pointerleave.
      if (touch.current)
        e.currentTarget.querySelectorAll<HTMLElement>('.reader-page-arrow[data-hover]').forEach(clearArrow);
    },
    onClickCapture(e: MouseEvent<HTMLElement>) {
      if (!touch.current || !e.detail || blocked ||
          (e.target as Element).closest('button,input,textarea,select,a,dialog,[data-reader-toolbar],[data-pdf-selection]')) return;
      if (!visible && e.clientY - e.currentTarget.getBoundingClientRect().top <= 44) show();
      else if (visible) hide();
    },
    onPointerLeave: leave,
  };
  const toolbarProps = {
    'data-reader-toolbar': '',
    onPointerEnter(e: PointerEvent<HTMLElement>) { if (e.pointerType !== 'touch') enter(); },
    onPointerLeave(e: PointerEvent<HTMLElement>) { if (e.pointerType !== 'touch') leave(); },
    onPointerDownCapture() { setDragging(true); },
    onFocusCapture(e: FocusEvent<HTMLElement>) { setFocused(e.target.matches(':focus-visible')); },
    onBlurCapture() { setFocused(false); },
  };

  // A keyboard-only entry remains in the tab order. There is no permanent
  // visual or pointer target over the page.
  const reveal = (
    <button type="button" className="reader-keyboard-tools" tabIndex={visible ? -1 : 0}
      onFocus={() => { setFocused(true); show(); }} onBlur={() => setFocused(false)}
      onClick={show} aria-expanded={visible}>{label}显示阅读工具栏</button>
  );
  return { visible, show, hide, rootProps, toolbarProps, reveal, enter, leave };
}

type Side = 'left' | 'right';
export type EdgeSize = { left: number; right: number; scrollbar?: number };
export function PageArrows({
  onPrevious, onNext, rtl, previousDisabled, nextDisabled, sizes, label = '',
}: {
  onPrevious: () => void;
  onNext: () => void;
  rtl?: boolean;
  previousDisabled?: boolean;
  nextDisabled?: boolean;
  sizes: EdgeSize;
  label?: string;
}) {
  const clear = (e: PointerEvent<HTMLButtonElement>) => clearArrow(e.currentTarget);
  const move = (e: PointerEvent<HTMLButtonElement>) => {
    // A touch tap can leave :hover latched until the next tap, including
    // on a laptop with a mouse attached. Track the actual pointer instead.
    if (e.pointerType === 'touch' || e.buttons) return clear(e);
    const button = e.currentTarget;
    button.dataset.hover = '';
    button.style.setProperty('--reader-pointer-y', (e.clientY - button.getBoundingClientRect().top) + 'px');
  };
  return (['left', 'right'] as Side[]).map(side => {
    if (!sizes[side]) return null;
    const isLeft = side === 'left';
    const previous = isLeft !== !!rtl;
    const title = label + (previous ? '上一页' : '下一页');
    return (
      <button key={side} type="button" aria-label={title} className="reader-page-arrow" data-side={side}
        style={{ width: sizes[side], [side]: isLeft ? 0 : sizes.scrollbar ?? 0 }}
        disabled={previous ? previousDisabled : nextDisabled}
        onPointerMove={move} onPointerLeave={clear} onPointerCancel={clear}
        onClick={(event) => {
          event.stopPropagation();
          if (previous) onPrevious();
          else onNext();
        }}
      >
        {isLeft ? <ChevronLeft size={28} /> : <ChevronRight size={28} />}
      </button>
    );
  });
}


// The EPUB chapter owns clicks and swipes. This overlay only paints the arrow.
export function EpubEdge({ pointerRef }: { pointerRef: RefObject<HTMLDivElement | null> }) {
  return <div ref={pointerRef} className="reader-edge-indicator" aria-hidden="true">
    <ChevronLeft size={28} /><ChevronRight size={28} />
  </div>;
}
