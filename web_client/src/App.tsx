import { useEffect } from 'react';
import { useNativeCloudHost } from './nativeHost';
import { Notifications } from './components/Notifications';
import { CloudSaveWarning } from './components/CloudSaveWarning';
import { hasPendingSaves } from './api/cloudState';
import { ReadingVisitContext, useReadingSlot } from './reader/readingVisit';
import { ReaderRoutes } from './reader/ReaderRoutes';
import { ReadingSyncStatus } from './components/ReadingSyncStatus';
import { QueryClient, QueryClientProvider } from '@tanstack/react-query';
import { BrowserRouter, Navigate, Route, useMatch, useLocation, useNavigate, useNavigationType } from 'react-router-dom';
import { CloudOff, LibraryBig } from 'lucide-react';
import { ApiError, outbox } from './api/client';
import { useCloudLibrary } from './api/useCloudLibrary';
import { useWebIdentity } from './api/useWebIdentity';
import { useSyncEvents } from './api/useSyncEvents';
import { AppShell } from './components/AppShell';
import { BookshelfPage } from './pages/BookshelfPage';
import { LoginPage } from './pages/LoginPage';
import { ReaderPage } from './pages/ReaderPage';
import { onDemand } from './components/onDemand';
import { ThemeProvider } from './theme/ThemeContext';

const AiPage = onDemand(() => import('./pages/AiPage').then((m) => m.AiPage), 'AI 会话');
const NotesPage = onDemand(() => import('./pages/NotesPage').then((m) => m.NotesPage), '笔记');
const SettingsPage = onDemand(() => import('./pages/SettingsPage').then((m) => m.SettingsPage), '设置');
const StatisticsPage = onDemand(
  () => import('./pages/StatisticsPage').then((m) => m.StatisticsPage),
  '阅读统计',
);

const queryClient = new QueryClient({
  defaultOptions: {
    mutations: { networkMode: 'always', retry: false },
    queries: {
      networkMode: 'always',
      refetchOnReconnect: false,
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
function ReaderRoute({ animate }: { animate: boolean }) {
  return (
    <div className={animate ? 'h-full anx-opening' : 'h-full'}>
      <ReaderPage />
    </div>
  );
}

function AuthenticatedApp() {
  const { me, changed, loading, cookieMissing, uncertain, retry, recheck } = useWebIdentity();
  const { ready, paused, reconnect } = useCloudLibrary(changed ? undefined : me, recheck);
  const readingSlot = useReadingSlot(me, changed);
  const waitingForHost = useNativeCloudHost(me, ready, loading, changed, !!paused);
  const reader = useMatch('/read/:bookKey');
  const { state } = useLocation();
  const navigate = useNavigate();
  useEffect(() => {
    const view = (event: Event) => {
      const link = (event as CustomEvent<string>).detail;
      if (ready && /^\/(ai|notes)\?/.test(link)) navigate(link);
    };
    window.addEventListener('anx:view-turn', view);
    return () => window.removeEventListener('anx:view-turn', view);
  }, [ready, navigate]);
  const animate = useNavigationType() === 'PUSH' && state?.animateOpen === true;
  const { connected: sseConnected } = useSyncEvents({
    enabled: ready,
    currentDeviceId: me?.deviceId,
  });

  if (waitingForHost || (!changed && !paused && (loading || (me && !ready)))) {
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
  if (paused) {
    return (
      <main className="anx-surface grid min-h-dvh place-items-center p-6">
        <section className="anx-panel w-full max-w-sm p-6 shadow-sm" role="alert">
          <CloudOff aria-hidden className="mb-4" size={28} color="var(--anx-primary)" />
          <h1 className="text-xl font-semibold">{paused}</h1>
          <p className="mt-2 mb-6 leading-relaxed">操作已暂停。重新连接后将读取云端保存的内容。</p>
          {outbox.hasInterrupted() && <p className="mb-4">阅读计时已暂停。请保留此页面，重连后将核对并补记断线前的阅读记录。关闭或刷新页面会丢失未确认的记录。</p>}
          {hasPendingSaves() && <p className="mb-4">有修改尚未确认，请先保留此页面。重连后会核对云端版本。</p>}
          <button type="button" className="anx-save w-full" onClick={reconnect}>重新连接</button>
        </section>
      </main>
    );
  }
  if (me === undefined) {
    return (
      <main className="anx-surface grid min-h-dvh place-items-center p-6">
        <section className="anx-panel w-full max-w-sm p-6 shadow-sm" role="alert">
          <CloudOff aria-hidden className="mb-4" size={28} color="var(--anx-primary)" />
          <h1 className="text-xl font-semibold">暂时连不上书库</h1>
          <p className="mt-2 mb-6 leading-relaxed">还没能确认登录状态。请检查网络后重试，无需重新输入密码。</p>
          <button type="button" className="anx-save w-full" onClick={retry}>重试连接</button>
        </section>
      </main>
    );
  }
  if (!me) return <LoginPage onLoggedIn={recheck} cookieMissing={cookieMissing} uncertain={uncertain} />;
  const settings = (
    <SettingsPage
      onLoggedOut={() => recheck()}
      loadExit={state?.chatReturn ? {
        label: state.parentTitle === '阅读' ? '返回阅读' : '返回对话',
        leave: () => navigate(-1),
      } : undefined}
    />
  );

  return (
    <ThemeProvider key={me.deviceId}>
      <div className="flex h-dvh flex-col overflow-hidden">
        <Notifications key={reader ? 'reading' : 'home'} />
        <CloudSaveWarning />
        <ReadingSyncStatus connected={sseConnected} reading={!!reader}>
          <ReaderRoutes chatSettings={settings}>
            <Route element={<AppShell />}>
              <Route path="/" element={<BookshelfPage />} />
              <Route path="/statistics" element={<StatisticsPage />} />
              <Route path="/ai" element={<AiPage />} />
              <Route path="/notes" element={<NotesPage />} />
              <Route path="/settings" element={settings} />
            </Route>
            <Route path="/read/:bookKey" element={
              <ReadingVisitContext.Provider value={readingSlot}>
                <ReaderRoute animate={animate} />
              </ReadingVisitContext.Provider>
            } />
            <Route path="*" element={<Navigate to="/" replace />} />
          </ReaderRoutes>
        </ReadingSyncStatus>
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
