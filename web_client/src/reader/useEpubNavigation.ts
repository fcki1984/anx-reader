import { useCallback, useLayoutEffect, useRef, useState, type MouseEvent, type RefObject } from 'react';
import { type FoliateBridge, type EpubPointer } from './foliateBridge';
import { useReaderChrome } from './readerChrome';
import { pageWheel, pageStrip, type PageWheel } from './pageGestures';

export function epubEdge(point: EpubPointer) {
  const { x, left, right, width, em } = point;
  const side = x < width / 2 ? 'left' : 'right';
  const size = pageStrip(side === 'left' ? left : right, em);
  if (size > 0 && (side === 'left' ? x : width - x) <= size) return { side, size };
}


export function epubPageKey(key: string, rtl: boolean) {
  switch (key) {
    case 'ArrowRight': return rtl ? 'prev' : 'next';
    case 'ArrowLeft': return rtl ? 'next' : 'prev';
    case 'ArrowDown': case 'PageDown': case ' ': return 'next';
    case 'ArrowUp': case 'PageUp': return 'prev';
  }
}

export function acceptsPageKey(e: KeyboardEvent) {
  return !e.defaultPrevented && !e.isComposing && !e.altKey && !e.ctrlKey && !e.metaKey && !e.shiftKey &&
    !(e.target instanceof Element && e.target.closest(
      'button:not(.reader-page-arrow),input,select,textarea,a,[contenteditable=true],[role=slider],dialog,aside',
    )) && !(e.key === ' ' && e.target instanceof HTMLButtonElement);
}

// Both panes keep their own bridge, direction, chrome and hover position.
// The bridge survives relocation and must always see the current UI state.
export function useEpubNavigation(options: {
  bridge: RefObject<FoliateBridge | null>;
  swap: boolean;
  locked: boolean;
  blocked: boolean;
  reference?: boolean;
  dismiss?: () => void;
  dismissSelection?: () => void;
  activeSelection?: RefObject<(() => void) | null>;
}) {
  const { bridge, swap, locked, reference } = options;
  const chrome = useReaderChrome({ blocked: locked, label: reference ? '参考' : '' });
  const [bookRtl, setBookRtl] = useState(false);
  const rtl = swap !== bookRtl;
  const pointer = useRef<HTMLDivElement>(null);
  const [wheel] = useState(pageWheel);
  const [word, setWord] = useState(false);
  const ui = useRef({ ...options, chrome, rtl, word });
  ui.current = { ...options, chrome, rtl, word };
  // Share only the dismissal callback. Each pane keeps its own text,
  // annotation destination, history and wheel navigation.
  const { activeSelection, dismissSelection } = options;
  const hasSelection = !!dismissSelection;
  useLayoutEffect(() => {
    if (!activeSelection || !hasSelection) return;
    activeSelection.current?.();
    const dismiss = () => ui.current.dismissSelection?.();
    activeSelection.current = dismiss;
    return () => {
      if (activeSelection.current === dismiss) activeSelection.current = null;
    };
  }, [activeSelection, hasSelection]);
  const clearWord = useCallback(() => {
    setWord(false);
    void bridge.current?.clearSelection().catch(() => {});
  }, [bridge]);
  const turn = useCallback((direction: 'prev' | 'next') => {
    const current = ui.current;
    if (current.blocked || document.querySelector('dialog[open]')) return;
    if (current.word) return clearWord();
    if (current.dismissSelection) return current.dismissSelection();
    if (current.dismiss) return current.dismiss();
    if (direction === 'next') void bridge.current?.nextPage();
    else void bridge.current?.prevPage();
  }, [bridge, clearWord]);
  const keyDown = useCallback((key: string) => {
    const direction = epubPageKey(key, ui.current.rtl);
    if (!direction) return false;
    turn(direction);
    return true;
  }, [turn]);
  const clearEdge = useCallback(() => {
    if (pointer.current) delete pointer.current.dataset.side;
  }, []);
  const onReaderPointer = useCallback((position: EpubPointer) => {
    const current = ui.current;
    const edge = epubEdge(position);
    const indicator = pointer.current;
    if (current.blocked || position.touch || document.querySelector('dialog[open]')) return clearEdge();
    const previous = (edge?.side === 'left') !== current.rtl;
    const unavailable = previous ? position.atStart : position.atEnd;
    if (indicator && edge && !unavailable && !current.word && !current.dismiss && !current.dismissSelection) {
      indicator.dataset.side = edge.side;
      indicator.style.width = edge.size + 'px';
      indicator.style.setProperty('--reader-pointer-y', position.y + 'px');
    } else clearEdge();
    if (!edge && position.y <= 24) current.chrome.enter();
    else current.chrome.leave();
  }, [clearEdge]);
  const onClick = useCallback((position?: EpubPointer) => {
    if (position?.touch) clearEdge();
    const current = ui.current;
    if (current.blocked || document.querySelector('dialog[open]')) return;
    if (current.word) return clearWord();
    if (current.dismissSelection) return current.dismissSelection();
    if (current.activeSelection?.current) return current.activeSelection.current();
    if (current.dismiss) return current.dismiss();
    const edge = position && epubEdge(position);
    if (edge) turn((edge.side === 'left') !== current.rtl ? 'prev' : 'next');
    else if (position?.touch && position.y <= 44) current.chrome.show();
    else if (position?.touch && !current.locked) current.chrome.hide();
  }, [clearEdge, clearWord, turn]);
  const onReaderWheel = useCallback((sample: PageWheel) => {
    const current = ui.current;
    const direction = wheel(sample);
    if (direction && !current.word && !current.dismissSelection && !current.dismiss)
      turn(direction > 0 ? 'next' : 'prev');
  }, [wheel, turn]);
  return {
    ...chrome, rtl, word, clearWord, keyDown, pointer,
    events: { onReaderPointer, onReaderWheel, onClick, onBookDirection: setBookRtl, onWordSelection: setWord },
    rootProps: {
      ...chrome.rootProps,
      onClickCapture(e: MouseEvent<HTMLElement>) {
        const clear = word ? clearWord : options.dismissSelection;
        if (!clear || !(e.target as Element).closest('[data-reader-toolbar]')) return;
        e.preventDefault();
        e.stopPropagation();
        clear();
      },
      onPointerLeave() {
        chrome.leave();
        clearEdge();
      },
    },
    prev: () => turn('prev'),
    next: () => turn('next'),
  };
}
