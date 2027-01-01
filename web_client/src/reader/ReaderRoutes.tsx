import { useLayoutEffect, useRef, useState, type ReactNode } from 'react';
import { flushSync } from 'react-dom';
import { Routes, useLocation, useNavigate } from 'react-router-dom';
import { useAnxTheme } from '../theme/ThemeContext';
import { ChatToolResult } from '../components/ChatToolResult';
import { ReadingPausedContext } from './useReadingClock';

// Keep the outgoing reader in place until the browser has captured it.
// Both the in-app button and history navigation follow the same path.
export function ReaderRoutes({ children, chatSettings }: { children: ReactNode; chatSettings?: ReactNode }) {
  const { reduceMotion, prefs, tokens } = useAnxTheme();
  const destination = useLocation();
  const [shown, show] = useState(destination);
  const fromChat = destination.state?.chatReturn === shown.key &&
    (shown.pathname === '/ai' || shown.pathname.startsWith('/read/'));
  const configure = fromChat && !!chatSettings && destination.pathname === '/settings';
  const inspect = fromChat && destination.pathname === '/ai' && !!destination.state?.chatHit;
  const paused = configure || inspect;
  const host = useRef<HTMLDivElement>(null);
  const returning =
    shown.pathname.startsWith('/read/') &&
    (destination.pathname === '/' || destination.pathname === '/notes') &&
    innerWidth < 840 &&
    !tokens.isDark &&
    !reduceMotion &&
    prefs.openBookAnimation;

  useLayoutEffect(() => {
    if (paused) return;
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
  }, [destination, paused]);

  return (
    <div ref={host} className="relative min-h-0 flex-1">
      <ReadingPausedContext.Provider value={paused}>
        <Routes location={returning || paused ? shown : destination}>{children}</Routes>
      </ReadingPausedContext.Provider>
      {configure && <ChatDestination label="对话所需设置">{chatSettings}</ChatDestination>}
      {inspect && <ChatDestination label="历史对话">
        <ChatToolResult target={destination.state.chatHit} />
      </ChatDestination>}
    </div>
  );
}

// Keep the same mounted composer, branch and reader while the user
// configures a service or checks a message. Browser Back and Escape agree.
function ChatDestination({ label, children }: { label: string; children: ReactNode }) {
  const navigate = useNavigate();
  const dialog = useRef<HTMLDialogElement>(null);
  useLayoutEffect(() => {
    const node = dialog.current!;
    node.showModal();
    return () => node.close();
  }, []);
  return (
    <dialog
      ref={dialog}
      aria-label={label}
      className="anx-surface fixed inset-0 m-0 h-dvh max-h-none w-full max-w-none overflow-hidden p-0"
      onKeyDown={(event) => event.stopPropagation()}
      onCancel={(event) => {
        if (event.target !== event.currentTarget) return;
        event.preventDefault();
        navigate(-1);
      }}
    >
      {children}
    </dialog>
  );
}

function darkPaper(color: string) {
  if (!/^#[a-f0-9]{6}$/i.test(color)) return false;
  const [r, g, b] = [1, 3, 5].map((i) => parseInt(color.slice(i, i + 2), 16));
  return 0.2126 * r + 0.7152 * g + 0.0722 * b < 128;
}
