import { ReaderRoutes } from './reader/ReaderRoutes';
import { ReadingSyncStatus } from './components/ReadingSyncStatus';
import React, { useState } from 'react';
import { QueryClient, QueryClientProvider, useQuery, useQueryClient } from '@tanstack/react-query';
import {
  BrowserRouter,
  Navigate,
  Route,
  useMatch,
  useLocation,
  useNavigationType,
} from 'react-router-dom';
import { LibraryBig } from 'lucide-react';
import { ApiError, api, libraryChangeEvent } from './api/client';
import type { CloudSyncEvent } from './api/types';
import { useSyncEvents } from './api/useSyncEvents';
import { AppShell } from './components/AppShell';
import { AiPage } from './pages/AiPage';
import { BookshelfPage } from './pages/BookshelfPage';
import { LoginPage } from './pages/LoginPage';
import { NotesPage } from './pages/NotesPage';
import { ReaderPage } from './pages/ReaderPage';
import { SettingsPage } from './pages/SettingsPage';
import { onDemand } from './components/onDemand';
import { ThemeProvider } from './theme/ThemeContext';

const StatisticsPage = onDemand(() => import('./pages/StatisticsPage').then((m) => m.StatisticsPage), '阅读统计');

const queryClient = new QueryClient({
  defaultOptions: {
    queries: {
      staleTime: 15_000,
      retry: (count, err) => {
        if (err instanceof ApiError && (err.status === 401 || err.status === 404 || err.status === 409)) {
          return false;
        }
        return count < 1;
      },
    },
  },
});

// Animate only a fresh shelf navigation. Don't transform the actual
// reading frame or replay the animation on refresh, history or sync.
function ReaderRoute({ event, animate }: { event: CloudSyncEvent | null; animate: boolean }) {
  return (
    <div className={animate ? 'h-full anx-opening' : 'h-full'}>
      <ReaderPage latestRemoteEvent={event} />
    </div>
  );
}

function AuthenticatedApp() {
  const qc = useQueryClient();
  const [latestRemoteEvent, setLatestRemoteEvent] = useState<CloudSyncEvent | null>(null);

  const meQuery = useQuery({
    queryKey: ['auth', 'me'],
    queryFn: () => api.me(),
    retry: false,
  });

  const [blocked, setBlocked] = useState(false);
  React.useEffect(() => {
    const stop = () => setBlocked(true);
    window.addEventListener(libraryChangeEvent, stop);
    return () => window.removeEventListener(libraryChangeEvent, stop);
  }, []);
  const changed = blocked || (meQuery.error instanceof ApiError && meQuery.error.status === 409);
  const revoked = meQuery.error instanceof ApiError && meQuery.error.status === 401;
  const authenticated = Boolean(meQuery.data) && !changed && !revoked;

  const reader = useMatch('/read/:bookKey');
  const { state } = useLocation();
  const animate = useNavigationType() === 'PUSH' && state?.animateOpen === true;
  const { connected: sseConnected } = useSyncEvents({
    enabled: authenticated,
    currentDeviceId: meQuery.data?.deviceId,
    onRemoteEvent: (ev) => {
      // Multiple messages can share one React render during reconnection.
      // An unrelated book or a statistics receipt must not hide this update.
      if (
        reader?.params.bookKey &&
        ev.changes.some(
          (change) => change.type === 'book.progress' && change.bookKey === reader.params.bookKey,
        )
      ) {
        setLatestRemoteEvent(ev);
      }
    },
  });

  if (meQuery.isLoading) {
    return (
      <div className="anx-surface flex h-screen items-center justify-center text-[14px] opacity-70">
        正在连接 Anx Cloud…
      </div>
    );
  }

  if (changed) {
    return (
      <main className="anx-surface grid min-h-dvh place-items-center p-6">
        <section className="anx-panel w-full max-w-sm p-6 shadow-sm" role="alert">
          <LibraryBig aria-hidden className="mb-4" size={28} color="var(--anx-primary)" />
          <h1 className="text-xl font-semibold">云书库已切换</h1>
          <p className="mt-2 mb-6 leading-relaxed" style={{ color: 'var(--anx-on-surface-variant)' }}>
            此页面已停止同步。重新打开后，将显示当前登录的书库。
          </p>
          <button
            type="button"
            className="w-full rounded-xl px-4 py-3 font-medium"
            style={{ background: 'var(--anx-primary)', color: 'var(--anx-on-primary)' }}
            onClick={() => window.location.assign('/')}
          >
            打开当前书架
          </button>
        </section>
      </main>
    );
  }
  if (!authenticated) {
    return (
      <LoginPage
        onLoggedIn={() => {
          window.location.reload();
        }}
      />
    );
  }

  return (
    <ThemeProvider key={meQuery.data?.generation}>
      <div className="flex h-dvh flex-col overflow-hidden">
        <ReadingSyncStatus />
        <ReaderRoutes>
          <Route element={<AppShell sseConnected={sseConnected} />}>
            <Route path="/" element={<BookshelfPage />} />
            <Route path="/statistics" element={<StatisticsPage />} />
            <Route path="/ai" element={<AiPage />} />
            <Route path="/notes" element={<NotesPage />} />
            <Route
              path="/settings"
              element={
                <SettingsPage
                  onLoggedOut={() => {
                    qc.clear();
                    window.location.reload();
                  }}
                />
              }
            />
          </Route>
          <Route path="/read/:bookKey" element={<ReaderRoute event={latestRemoteEvent} animate={animate} />} />
          <Route path="*" element={<Navigate to="/" replace />} />
        </ReaderRoutes>
      </div>
    </ThemeProvider>
  );
}

export function App() {
  return (
    <QueryClientProvider client={queryClient}>
      <BrowserRouter>
        <AuthenticatedApp />
      </BrowserRouter>
    </QueryClientProvider>
  );
}
