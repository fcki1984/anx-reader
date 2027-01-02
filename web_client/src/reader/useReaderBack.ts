import { useCallback, useLayoutEffect, useReducer, useRef } from 'react';

type Layer = false | null | undefined | '' | (() => void);

// Keep one same-URL entry while the reader has a dismissible layer. Copy
// BrowserRouter's state so consuming this entry never changes the book,
// query, location key or router index. A cancelled swipe emits no popstate.
export function useReaderBack(...layers: Layer[]) {
  const close = useRef<() => void>(undefined);
  const leaving = useRef(false);
  const [, refresh] = useReducer((n: number) => n + 1, 0);
  const dismiss = useCallback(() => {
    // Native dialogs in a panel (citation, visualization, reference TOC)
    // already implement cancel. Let that owner decide how to close them.
    const dialogs = document.querySelectorAll<HTMLDialogElement>('dialog[open]');
    const dialog = dialogs[dialogs.length - 1];
    if (dialog) {
      if (dialog.requestClose) dialog.requestClose();
      else dialog.dispatchEvent(new Event('cancel', { cancelable: true }));
    } else {
      const menu = document.querySelector<HTMLDetailsElement>('details.anx-chat-menu[open]');
      if (menu) {
        menu.open = false;
        menu.querySelector('summary')?.focus();
        return;
      }
      const field = document.activeElement;
      if (field instanceof HTMLTextAreaElement &&
          field.closest(':is([data-reader-overlay="sheet"], [data-reader-discussion])[data-keyboard="true"]')) {
        field.blur();
      } else {
        const collapse = document.querySelector<HTMLButtonElement>('[data-book-chat-collapse]');
        if (collapse) collapse.click();
        else close.current?.();
      }
    }
  }, []);

  useLayoutEffect(() => {
    close.current = layers.find((layer) => typeof layer === 'function');
    // A settings link overlays the existing reader without unmounting it.
    // The router owns that entry until the user gets back to this book.
    if (leaving.current || history.state?.usr?.chatReturn) return;
    if (close.current && !history.state?.anxReaderLayer) {
      history.pushState({ ...history.state, anxReaderLayer: true }, '');
    } else if (!close.current && history.state?.anxReaderLayer) {
      // The X button, Escape, or a panel action already dismissed it.
      leaving.current = true;
      history.back();
    }
  });

  useLayoutEffect(() => {
    const pop = (event: PopStateEvent) => {
      if (leaving.current) leaving.current = false;
      else if (!event.state?.anxReaderLayer && !event.state?.usr?.chatReturn && close.current) dismiss();
      refresh();
    };
    const escape = (event: KeyboardEvent) => {
      if (event.key !== 'Escape' || event.isComposing || event.defaultPrevented || !close.current) return;
      if (document.querySelector('dialog[open], .anx-reply-usage')) return;
      event.preventDefault();
      dismiss();
    };
    window.addEventListener('popstate', pop);
    window.addEventListener('keydown', escape, true);
    return () => {
      window.removeEventListener('popstate', pop);
      window.removeEventListener('keydown', escape, true);
    };
  }, [dismiss]);
  return dismiss;
}
