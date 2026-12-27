import React, { useEffect, useRef, useState } from 'react';
import { BarChart3, BookOpen, Search, Settings, Sparkles, StickyNote, Wifi, WifiOff } from 'lucide-react';
import { NavLink, Outlet, useLocation } from 'react-router-dom';
import { useAnxTheme } from '../theme/ThemeContext';
import { ReaderHelp } from './ReaderHelp';
import { GlobalSearchModal } from './GlobalSearchModal';

export function AppShell({ sseConnected }: { sseConnected: boolean }) {
  const { prefs } = useAnxTheme();
  const { pathname } = useLocation();
  const [searchOpen, setSearchOpen] = useState(false);
  const [hidden, setHidden] = useState(false);
  const previous = useRef(new WeakMap<HTMLElement, number>());

  useEffect(() => {
    const onKey = (e: KeyboardEvent) => {
      if (document.querySelector('dialog[open]')) return;
      if ((e.metaKey || e.ctrlKey) && e.key.toLowerCase() === 'k') {
        e.preventDefault();
        setSearchOpen((v) => !v);
      }
    };
    window.addEventListener('keydown', onKey);
    return () => window.removeEventListener('keydown', onKey);
  }, []);

  useEffect(() => {
    setHidden(false);
    const resize = () => setHidden(false);
    window.addEventListener('resize', resize);
    return () => window.removeEventListener('resize', resize);
  }, [pathname, prefs.autoHideBottomBar]);

  const items = [
    { to: '/', label: '书架', icon: BookOpen },
    ...(prefs.showStatisticsTab ? [{ to: '/statistics', label: '统计', icon: BarChart3 }] : []),
    ...(prefs.showAiTab ? [{ to: '/ai', label: 'AI', icon: Sparkles }] : []),
    ...(prefs.showNotesTab ? [{ to: '/notes', label: '笔记', icon: StickyNote }] : []),
    { to: '/settings', label: '设置', icon: Settings },
  ];

  const connection = sseConnected ? '云端已连接' : '正在重新连接云端';
  const Indicator = sseConnected ? Wifi : WifiOff;
  return (
    <div className="anx-surface anx-home flex h-full w-full overflow-hidden">
      <nav aria-label="主导航" className="anx-rail" data-hidden={hidden} onFocus={() => setHidden(false)}>
        <ReaderHelp logo />
        <button
          type="button"
          data-testid="global-search-btn"
          className="anx-search"
          title={'全库搜索 (Ctrl+K) · ' + connection}
          aria-label="全库搜索"
          onClick={() => setSearchOpen(true)}
        >
          <Search size={22} />
          <Indicator className="anx-connection" aria-label={connection} role="img" size={14} />
          <span>搜索</span>
        </button>
        {items.map(({ to, label, icon: Icon }) => (
          <NavLink key={to} to={to} end className="anx-nav-item">
            <span className="anx-nav-icon">
              <Icon size={22} />
            </span>
            {label}
          </NavLink>
        ))}
      </nav>
      <main
        className="min-w-0 flex-1 overflow-hidden"
        data-page={pathname}
        onScrollCapture={(event) => {
          if (!prefs.autoHideBottomBar || window.innerWidth > 600) return;
          const el = event.target;
          if (
            !(el instanceof HTMLElement) ||
            el.scrollHeight - el.clientHeight <= 100 ||
            el.clientHeight < event.currentTarget.clientHeight / 2
          )
            return;
          const last = previous.current.get(el) ?? 0;
          previous.current.set(el, el.scrollTop);
          if (el.scrollTop <= 24 || el.scrollTop < last) setHidden(false);
          else if (el.scrollTop > last) setHidden(true);
        }}
      >
        <Outlet />
      </main>
      <GlobalSearchModal open={searchOpen} onClose={() => setSearchOpen(false)} />
    </div>
  );
}
