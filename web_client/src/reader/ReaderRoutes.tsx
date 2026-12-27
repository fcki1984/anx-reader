import { useLayoutEffect, useRef, useState, type ReactNode } from 'react';
import { flushSync } from 'react-dom';
import { Routes, useLocation } from 'react-router-dom';
import { useAnxTheme } from '../theme/ThemeContext';

// Keep the outgoing reader in place until the browser has captured it.
// Both the in-app button and history navigation follow the same path.
export function ReaderRoutes({ children }: { children: ReactNode }) {
  const { reduceMotion, prefs, tokens } = useAnxTheme();
  const destination = useLocation();
  const [shown, show] = useState(destination);
  const host = useRef<HTMLDivElement>(null);
  const returning =
    shown.pathname.startsWith('/read/') &&
    (destination.pathname === '/' || destination.pathname === '/notes') &&
    innerWidth < 840 &&
    !tokens.isDark &&
    !reduceMotion &&
    prefs.openBookAnimation;

  useLayoutEffect(() => {
    const node = host.current!;
    const paper = returning
      ? node.querySelector<HTMLElement>('[data-reader-paper]')?.dataset.readerPaper
      : undefined;
    if (!paper || !darkPaper(paper)) {
      show(destination);
      return;
    }
    node.style.backgroundColor = paper;
    const native = typeof document.startViewTransition === 'function';
    node.dataset.readerReturn = native ? 'native' : 'fade';
    let active = true;
    let timer: number | undefined;
    function clear() {
      delete node.dataset.readerReturn;
      node.style.removeProperty('background-color');
    }
    // A cold shelf may arrive after the initial navigation. Restore its
    // anchor before revealing it and stop observing once it is usable.
    const ready = new MutationObserver(() => {
      if (!node.querySelector('.anx-home') || node.querySelector('[data-return-loading]')) return;
      ready.disconnect();
      timer = window.setTimeout(clear, 300);
    });
    ready.observe(node, { childList: true, subtree: true, attributeFilter: ['data-return-loading'] });
    const transition = native
      ? document.startViewTransition(() => {
          if (!active) return;
          flushSync(() => show(destination));
        })
      : undefined;
    if (!transition) show(destination);
    // A replacement navigation or a hidden tab can skip the snapshot.
    void transition?.ready.catch(() => {});
    return () => {
      active = false;
      transition?.skipTransition();
      ready.disconnect();
      window.clearTimeout(timer);
      clear();
    };
  }, [destination]);

  return (
    <div ref={host} className="relative min-h-0 flex-1">
      <Routes location={returning ? shown : destination}>{children}</Routes>
    </div>
  );
}

function darkPaper(color: string) {
  if (!/^#[a-f0-9]{6}$/i.test(color)) return false;
  const [r, g, b] = [1, 3, 5].map((i) => parseInt(color.slice(i, i + 2), 16));
  return 0.2126 * r + 0.7152 * g + 0.0722 * b < 128;
}
