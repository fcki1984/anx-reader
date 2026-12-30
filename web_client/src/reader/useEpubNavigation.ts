import { useCallback, useRef, useState, type MouseEvent, type RefObject } from 'react';
import { type FoliateBridge, type EpubPointer } from './foliateBridge';
import { useReaderChrome } from './readerChrome';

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
}) {
  const { bridge, swap, locked, reference } = options;
  const chrome = useReaderChrome({ blocked: locked, label: reference ? '参考' : '' });
  const [bookRtl, setBookRtl] = useState(false);
  const rtl = swap !== bookRtl;
  const [pointer, setPointer] = useState<EpubPointer>();
  const [word, setWord] = useState(false);
  const ui = useRef({ ...options, chrome, rtl, word });
  ui.current = { ...options, chrome, rtl, word };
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
  const onReaderPointer = useCallback((position: EpubPointer) => {
    const current = ui.current;
    if (current.blocked) return;
    setPointer(position);
    if (position.top) current.chrome.enter();
    else current.chrome.leave();
  }, []);
  return {
    ...chrome, rtl, word, clearWord, keyDown, edge: pointer?.edge ?? null,
    events: { onReaderPointer, onBookDirection: setBookRtl, onWordSelection: setWord },
    rootProps: {
      ...chrome.rootProps,
      'data-epub-arrow-shifted': pointer?.shifted || undefined,
      onClickCapture(e: MouseEvent<HTMLElement>) {
        const clear = word ? clearWord : options.dismissSelection;
        if (!clear || !(e.target as Element).closest('.reader-toolbar-handle,.reader-page-arrow,[data-reader-toolbar]')) return;
        e.preventDefault();
        e.stopPropagation();
        clear();
      },
      onPointerLeave() {
        chrome.leave();
        setPointer(undefined);
      },
    },
    prev: () => turn('prev'),
    next: () => turn('next'),
  };
}
