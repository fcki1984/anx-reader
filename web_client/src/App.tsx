import React, { useState } from 'react';
import { QueryClient, QueryClientProvider, useQuery, useQueryClient } from '@tanstack/react-query';
import { BrowserRouter, Navigate, Route, Routes } from 'react-router-dom';
import { ApiError, api } from './api/client';
import type { CloudSyncEvent } from './api/types';
import { useSyncEvents } from './api/useSyncEvents';
import { AppShell } from './components/AppShell';
import { AiPage } from './pages/AiPage';
import { BookshelfPage } from './pages/BookshelfPage';
import { LoginPage } from './pages/LoginPage';
import { NotesPage } from './pages/NotesPage';
import { ReaderPage } from './pages/ReaderPage';
import { SettingsPage } from './pages/SettingsPage';
import { StatisticsPage } from './pages/StatisticsPage';
import { ThemeProvider } from './theme/ThemeContext';

const queryClient = new QueryClient({
  defaultOptions: {
    queries: {
      staleTime: 15_000,
      retry: (count, err) => {
        if (err instanceof ApiError && (err.status === 401 || err.status === 404)) {
          return false;
        }
        return count < 1;
      },
    },
  },
});

function AuthenticatedApp() {
  const qc = useQueryClient();
  const [latestRemoteEvent, setLatestRemoteEvent] = useState<CloudSyncEvent | null>(null);

  const meQuery = useQuery({
    queryKey: ['auth', 'me'],
    queryFn: () => api.me(),
    retry: false,
  });

  const authenticated = Boolean(meQuery.data);

  const { connected: sseConnected } = useSyncEvents({
    enabled: authenticated,
    currentDeviceId: meQuery.data?.deviceId,
    onRemoteEvent: (ev) => setLatestRemoteEvent(ev),
  });

  if (meQuery.isLoading) {
    return (
      <div className="anx-surface flex h-screen items-center justify-center text-[14px] opacity-70">
        正在连接 Anx Cloud…
      </div>
    );
  }

  if (!authenticated) {
    return (
      <LoginPage
        onLoggedIn={() => {
          void qc.invalidateQueries({ queryKey: ['auth', 'me'] });
        }}
      />
    );
  }

  return (
    <Routes>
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
                void qc.invalidateQueries({ queryKey: ['auth', 'me'] });
              }}
            />
          }
        />
      </Route>
      <Route
        path="/read/:bookKey"
        element={<ReaderPage latestRemoteEvent={latestRemoteEvent} />}
      />
      <Route path="*" element={<Navigate to="/" replace />} />
    </Routes>
  );
}

export function App() {
  return (
    <QueryClientProvider client={queryClient}>
      <ThemeProvider>
        <BrowserRouter>
          <AuthenticatedApp />
        </BrowserRouter>
      </ThemeProvider>
    </QueryClientProvider>
  );
}
