import React, { useEffect, useState } from 'react';
import {
  BarChart3,
  BookOpen,
  Search,
  Settings,
  Sparkles,
  StickyNote,
  Wifi,
  WifiOff,
} from 'lucide-react';
import { NavLink, Outlet } from 'react-router-dom';
import { useAnxTheme } from '../theme/ThemeContext';
import { GlobalSearchModal } from './GlobalSearchModal';

interface AppShellProps {
  sseConnected: boolean;
}

/**
 * 1:1 responsive replication of `lib/page/home_page.dart`:
 * - Wide (`>= 600px`): floating 20px-radius left NavigationRail (`margin: 16px`,
 *   `surfaceContainer` fill, top Anx mark, bottom-aligned tabs).
 * - Narrow (`< 600px`): Material 3 bottom NavigationBar.
 */
export function AppShell({ sseConnected }: AppShellProps) {
  const { prefs } = useAnxTheme();
  const [searchOpen, setSearchOpen] = useState(false);

  useEffect(() => {
    const onKey = (e: KeyboardEvent) => {
      if ((e.metaKey || e.ctrlKey) && e.key.toLowerCase() === 'k') {
        e.preventDefault();
        setSearchOpen((v) => !v);
      }
    };
    window.addEventListener('keydown', onKey);
    return () => window.removeEventListener('keydown', onKey);
  }, []);

  const items = [
    { to: '/', label: '书架', icon: BookOpen, end: true },
    ...(prefs.showStatisticsTab
      ? [{ to: '/statistics', label: '统计', icon: BarChart3, end: false }]
      : []),
    ...(prefs.showAiTab
      ? [{ to: '/ai', label: 'AI', icon: Sparkles, end: false }]
      : []),
    ...(prefs.showNotesTab
      ? [{ to: '/notes', label: '笔记', icon: StickyNote, end: false }]
      : []),
    { to: '/settings', label: '设置', icon: Settings, end: false },
  ];

  return (
    <div className="anx-surface flex h-screen w-screen overflow-hidden">
      {/* Desktop / Tablet NavigationRail (matches HomePage > 600px layout) */}
      <aside className="hidden md:flex md:shrink-0 md:p-4">
        <nav className="anx-rail flex w-[84px] flex-col items-center justify-between py-4">
          <div className="flex flex-col items-center gap-2">
            <div
              className="flex h-10 w-10 items-center justify-center rounded-xl font-bold text-[18px]"
              style={{
                backgroundColor: 'var(--anx-primary-container)',
                color: 'var(--anx-primary)',
              }}
              title="Anx Reader Cloud"
            >
              A
            </div>
            <div
              className="flex items-center gap-1 rounded-full px-2 py-0.5 text-[10px]"
              style={{ color: 'var(--anx-on-surface-variant)' }}
              title={sseConnected ? '云端实时连接正常' : '云端实时通道重连中'}
            >
              {sseConnected ? (
                <Wifi size={12} style={{ color: 'var(--anx-primary)' }} />
              ) : (
                <WifiOff size={12} className="text-amber-500" />
              )}
            </div>
            <button
              type="button"
              data-testid="global-search-btn"
              onClick={() => setSearchOpen(true)}
              className="mt-1 flex h-10 w-10 items-center justify-center rounded-xl border transition-opacity hover:opacity-85"
              style={{
                backgroundColor: 'var(--anx-surface)',
                borderColor: 'var(--anx-outline-variant)',
                color: 'var(--anx-on-surface)',
              }}
              title="全库 FTS5 检索 (Ctrl+K)"
            >
              <Search size={17} />
            </button>
          </div>

          <div className="flex w-full flex-col items-center gap-2 px-2">
            {items.map((item) => {
              const Icon = item.icon;
              return (
                <NavLink
                  key={item.to}
                  to={item.to}
                  end={item.end}
                  className="group flex w-full flex-col items-center gap-1 rounded-2xl py-2 text-[12px] font-medium transition-colors"
                  style={({ isActive }) => ({
                    color: isActive
                      ? 'var(--anx-on-primary-container)'
                      : 'var(--anx-on-surface-variant)',
                  })}
                >
                  {({ isActive }) => (
                    <>
                      <span
                        className="flex h-8 w-14 items-center justify-center rounded-full transition-colors"
                        style={{
                          backgroundColor: isActive
                            ? 'var(--anx-primary-container)'
                            : 'transparent',
                        }}
                      >
                        <Icon size={22} />
                      </span>
                      <span>{item.label}</span>
                    </>
                  )}
                </NavLink>
              );
            })}
          </div>
        </nav>
      </aside>

      {/* Main Content Area */}
      <main className="flex min-w-0 flex-1 flex-col overflow-hidden pb-16 md:pb-0">
        <Outlet />
      </main>

      {/* Mobile Bottom NavigationBar (< 600px) */}
      <nav
        className="fixed inset-x-0 bottom-0 z-30 flex h-16 items-center justify-around border-t md:hidden"
        style={{
          backgroundColor: 'var(--anx-surface-container)',
          borderColor: 'var(--anx-outline-variant)',
        }}
      >
        {items.map((item) => {
          const Icon = item.icon;
          return (
            <NavLink
              key={item.to}
              to={item.to}
              end={item.end}
              className="flex flex-1 flex-col items-center justify-center gap-0.5 py-1 text-[11px] font-medium"
              style={({ isActive }) => ({
                color: isActive
                  ? 'var(--anx-on-primary-container)'
                  : 'var(--anx-on-surface-variant)',
              })}
            >
              {({ isActive }) => (
                <>
                  <span
                    className="flex h-7 w-12 items-center justify-center rounded-full"
                    style={{
                      backgroundColor: isActive
                        ? 'var(--anx-primary-container)'
                        : 'transparent',
                    }}
                  >
                    <Icon size={20} />
                  </span>
                  <span>{item.label}</span>
                </>
              )}
            </NavLink>
          );
        })}
      </nav>

      <GlobalSearchModal open={searchOpen} onClose={() => setSearchOpen(false)} />
    </div>
  );
}
