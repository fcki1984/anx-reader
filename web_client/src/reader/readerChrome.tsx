import { ChevronLeft, ChevronRight, Pin, ChevronUp } from 'lucide-react';
import { useCallback, useEffect, useRef, useState, type PointerEvent, type FocusEvent } from 'react';
import './readerChrome.css';

// A transient toolbar isn't a navigation layer. Let useReaderBack handle
// dialogs, menus and panels first, without writing history on mouse movement.
export function useReaderChrome({ blocked, defaultVisible = true, label = '' }: {
  blocked: boolean;
  defaultVisible?: boolean;
  label?: string;
}) {
  const [visible, setVisible] = useState(defaultVisible);
  const [pinned, setPinned] = useState(false);
  const [focused, setFocused] = useState(false);
  const active = useRef(false);
  const timer = useRef<number | undefined>(undefined);
  const cancel = useCallback(() => window.clearTimeout(timer.current), []);
  const show = useCallback(() => {
    cancel();
    setVisible(true);
  }, [cancel]);
  const hide = useCallback(() => {
    cancel();
    setVisible(false);
    setPinned(false);
    setFocused(false);
    active.current = false;
  }, [cancel]);
  const locked = blocked || pinned || focused;
  const leave = useCallback(() => {
    active.current = false;
    cancel();
    if (!locked && visible) timer.current = window.setTimeout(hide, 380);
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
    if (!visible || blocked) return;
    const escape = (e: KeyboardEvent) => {
      if (e.key !== 'Escape' || e.defaultPrevented || e.isComposing || document.querySelector('dialog[open]')) return;
      e.preventDefault();
      hide();
    };
    window.addEventListener('keydown', escape);
    return () => window.removeEventListener('keydown', escape);
  }, [visible, blocked, hide]);

  const rootProps = {
    onPointerMove(e: PointerEvent<HTMLElement>) {
      if (e.pointerType === 'touch' || e.buttons || (e.target as Element).closest('.reader-toolbar-handle')) return;
      if (e.clientY - e.currentTarget.getBoundingClientRect().top <= 20) enter();
      else if (!(e.target as Element).closest('[data-reader-toolbar]') && active.current) leave();
    },
    onPointerLeave: leave,
  };
  const toolbarProps = {
    'data-reader-toolbar': '',
    onPointerEnter: enter,
    onPointerLeave: leave,
    onFocusCapture(e: FocusEvent<HTMLElement>) {
      setFocused(e.target.matches(':focus-visible'));
    },
    onBlurCapture() { setFocused(false); },
  };
  const title = label + (pinned ? '收起工具栏' : visible ? '固定工具栏' : '显示并固定工具栏');
  const handle = (
    <button
      type="button" className="reader-toolbar-handle" title={title} aria-label={title}
      aria-expanded={visible} aria-pressed={pinned}
      onPointerEnter={e => {
        if (e.pointerType === 'touch') return;
        if (visible) enter();
        else {
          // A quick click should still hit the handle before it moves.
          cancel();
          timer.current = window.setTimeout(enter, 180);
        }
      }}
      onPointerLeave={visible ? leave : cancel}
      onClick={() => {
        if (pinned) hide();
        else {
          setPinned(true);
          show();
        }
      }}
    >
      {visible ? pinned ? <ChevronUp size={16} /> : <Pin size={13} /> : <span />}
    </button>
  );
  return { visible, pinned, show, hide, rootProps, toolbarProps, handle, enter, leave };
}

type Side = 'left' | 'right';
export function PageArrows({
  onPrevious, onNext, rtl, previousDisabled, nextDisabled,
  alwaysVisible, leftInset = 6, rightInset = 6, edge, label = '',
}: {
  onPrevious: () => void;
  onNext: () => void;
  rtl?: boolean;
  previousDisabled?: boolean;
  nextDisabled?: boolean;
  alwaysVisible?: boolean;
  leftInset?: number | string;
  rightInset?: number | string;
  edge?: Side | null;
  label?: string;
}) {
  return (['left', 'right'] as const).map(side => {
    const isLeft = side === 'left';
    const previous = isLeft !== !!rtl;
    const title = label + (previous ? '上一页' : '下一页');
    return (
      <button
        key={side}
        type="button" aria-label={title} title={title}
        className="reader-page-arrow" data-side={side}
        data-visible={!!alwaysVisible || edge === side}
        style={isLeft ? { left: leftInset } : { right: rightInset }}
        disabled={previous ? previousDisabled : nextDisabled}
        onClick={(event) => {
          event.stopPropagation();
          if (previous) onPrevious();
          else onNext();
        }}
      >
        {isLeft ? <ChevronLeft size={24} /> : <ChevronRight size={24} />}
      </button>
    );
  });
}
