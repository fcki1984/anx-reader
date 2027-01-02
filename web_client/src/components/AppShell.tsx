import { firstAlert, useAiTurns } from '../api/aiTurns';
import { ReplyBadge } from './BackgroundReply';
import { useNativeHost, leaveNativeHost, nativeManagement } from '../nativeHost';
import { useMedia } from '../theme/useMedia';
import { ReadingAlert } from './ReadingSyncStatus';
import React, { useEffect, useRef, useState } from 'react';
import { ArrowLeft, BarChart3, BookOpen, Search, Settings, Sparkles, StickyNote } from 'lucide-react';
import { NavLink, Outlet, useLocation } from 'react-router-dom';
import { useAnxTheme } from '../theme/ThemeContext';
import { ReaderHelp } from './ReaderHelp';
import { GlobalSearchModal, useSearchShortcut } from './GlobalSearchModal';
import { ImportReportDialog } from './ImportReport';

export function AppShell() {
  const embedded = useNativeHost();
  const narrow = useMedia('(max-width: 600px)');
  const { prefs } = useAnxTheme();
  const { pathname, search } = useLocation();
  const [searchOpen, setSearchOpen] = useState(false);
  const [hidden, setHidden] = useState(false);
  const previous = useRef(new WeakMap<HTMLElement, number>());

  // The shelf owns its shortcut so the current query, folder and trash
  // scope never have to be copied into the navigation shell.
  useSearchShortcut(pathname === '/' ? undefined : () => setSearchOpen(true));
  useEffect(() => setSearchOpen(false), [pathname]);

  useEffect(() => {
    setHidden(false);
    const resize = () => setHidden(false);
    window.addEventListener('resize', resize);
    return () => window.removeEventListener('resize', resize);
  }, [pathname, search, prefs.autoHideBottomBar]);

  const { turns } = useAiTurns();
  const next = firstAlert(turns);
  const items = [
    { to: '/', label: '书架', icon: BookOpen },
    ...(prefs.showStatisticsTab ? [{ to: '/statistics', label: '统计', icon: BarChart3 }] : []),
    ...(prefs.showAiTab ? [{ to: '/ai', label: 'AI 会话', icon: Sparkles }] : []),
    ...(prefs.showNotesTab ? [{ to: '/notes', label: '笔记', icon: StickyNote }] : []),
    { to: '/settings', label: '设置', icon: Settings },
  ];

  const searchButton = (
    <button
      type="button"
      data-testid="global-search-btn"
      className="anx-search"
      title="全库搜索 (Ctrl+K)"
      aria-label={pathname === '/' ? '在全库查找' : '全库搜索'}
      onClick={() => {
        if (pathname === '/') window.dispatchEvent(new Event('anx:open-shelf-search'));
        else setSearchOpen(true);
      }}
    >
      {narrow ? <Search size={22} /> : <span className="anx-nav-icon"><Search size={22} /></span>}
      {!narrow && <span>搜索</span>}
    </button>
  );
  const autoHide = prefs.autoHideBottomBar && pathname !== '/ai';
  return (
    <div
      className="anx-surface anx-home relative flex h-full w-full overflow-hidden"
      data-autohide={autoHide}
    >
      <nav aria-label="主导航" className="anx-rail" data-hidden={hidden} onFocus={() => setHidden(false)}>
        <ReaderHelp logo />
        {!narrow && <div className="anx-cloud-status"><ReadingAlert home /></div>}
        {!narrow && searchButton}
        {items.map(({ to, label, icon: Icon }) => (
          <React.Fragment key={to}>
            {embedded && to === '/' && (!nativeManagement || pathname === '/') ? (
              <button type="button" className="anx-nav-item" aria-label="返回客户端书架"
                onClick={() => void leaveNativeHost()}>
                <span className="anx-nav-icon"><ArrowLeft size={22} /></span>
                返回书架
              </button>
            ) : <NavLink to={to} end className="anx-nav-item">
              <span className="anx-nav-icon relative">
                <Icon size={22} />
                {to === '/ai' && <ReplyBadge turn={next} />}
              </span>
              {label}
            </NavLink>}
          </React.Fragment>
        ))}
      </nav>
      <main
        className="min-w-0 flex-1 overflow-hidden"
        data-page={pathname}
        onScrollCapture={(event) => {
          if (!autoHide || window.innerWidth > 600) return;
          const el = event.target;
          if (
            !(el instanceof HTMLElement) ||
            !el.classList.contains('overflow-y-auto') ||
            // Lists within a page (e.g. daily statistics) and dialogs do
            // not own the main navigation, even when taller than half a phone.
            el.parentElement?.closest('.overflow-y-auto, dialog, [role="dialog"]') ||
            el.clientHeight < event.currentTarget.clientHeight / 2
          )
            return;
          const last = previous.current.get(el) ?? 0;
          const max = el.scrollHeight - el.clientHeight;
          const top = Math.max(0, Math.min(el.scrollTop, max));
          previous.current.set(el, top);
          if (max <= 100 || top <= 24 || top < last) setHidden(false);
          else if (top > last) setHidden(true);
        }}
      >
        <Outlet />
      </main>
      {narrow && pathname !== '/' && (
        <header className="anx-page-actions shrink-0 border-b border-[var(--anx-outline-variant)] px-3">
          <span className="mr-auto text-sm font-semibold">Anx Reader</span>
          {searchButton}
          <ReadingAlert home />
        </header>
      )}
      <GlobalSearchModal open={searchOpen} onClose={() => setSearchOpen(false)} />
      <ImportReportDialog />
    </div>
  );
}
