import { useCallback, useEffect, useLayoutEffect, useState } from 'react';
import { useQuery, useQueryClient } from '@tanstack/react-query';
import { ApiError, api, authChangeKey, libraryChangeEvent, notifyOtherTabs, sessionCheckEvent } from './client';
import { cloudAvailable, endCloudVisit, reportConnectionLoss } from './cloudConnection';
import { clearReaderResources } from '../reader/readerResources';
import { clearShelfImports } from './shelfImports';

// Only the application's own response can ask for a password. Intermediaries
// may send an HTML login page, an arbitrary error status, or no body at all.
export async function readIdentity(signal: AbortSignal) {
  const request = new AbortController();
  const cancel = () => request.abort();
  signal.throwIfAborted();
  signal.addEventListener('abort', cancel, { once: true });
  const timeout = window.setTimeout(cancel, 10000);
  try {
    return await api.me(request.signal);
  } catch (error) {
    if (error instanceof ApiError && error.status === 401 && error.code === 'unauthorized') return null;
    throw error;
  } finally {
    clearTimeout(timeout);
    signal.removeEventListener('abort', cancel);
  }
}

export function useWebIdentity() {
  const qc = useQueryClient();
  const [blocked, setBlocked] = useState(false);
  const [login, setLogin] = useState<{ deviceId: string; libraryId: string; generation: string } | null>();
  const check = useQuery({
    queryKey: ['auth', 'me'],
    queryFn: ({ signal }) => readIdentity(signal),
    enabled: !blocked,
    networkMode: 'always',
    retry: (count, error) => count < 2 && !(error instanceof ApiError && error.status === 409),
    retryDelay: (index) => index === 0 ? 350 : 1000,
    // Focus and SSE reconnection are handled together in useSyncEvents.
    refetchOnWindowFocus: false,
  });
  const release = useCallback(() => {
    if (cloudAvailable()) endCloudVisit();
    clearShelfImports(qc);
    clearReaderResources();
    qc.removeQueries({ predicate: (q) => q.queryKey[0] !== 'auth' });
  }, [qc]);

  // A cookie change is a new trust boundary. Clear the previous result before
  // rechecking. A failed background check pauses the visit without logging out.
  const recheck = useCallback((issued?: typeof login) => {
    setLogin(issued);
    release();
    void qc.resetQueries({ queryKey: ['auth', 'me'], exact: true });
  }, [qc, release]);
  useEffect(() => {
    const stop = () => setBlocked(true);
    const changed = (event: StorageEvent) => {
      if (event.key === authChangeKey || event.key === null) recheck();
    };
    const expired = () => {
      if (qc.getQueryData(['auth', 'me'])) recheck();
    };
    window.addEventListener(libraryChangeEvent, stop);
    window.addEventListener('storage', changed);
    window.addEventListener(sessionCheckEvent, expired);
    return () => {
      window.removeEventListener(libraryChangeEvent, stop);
      window.removeEventListener('storage', changed);
      window.removeEventListener(sessionCheckEvent, expired);
    };
  }, [qc, recheck]);

  const me = check.data;
  const changed = blocked || (check.error instanceof ApiError && check.error.code === 'library_changed') ||
    !!(me && login && (me.libraryId !== login.libraryId || me.generation !== login.generation || me.deviceId !== login.deviceId));
  useEffect(() => {
    if (!changed && me && check.isError && !check.isFetching) reportConnectionLoss();
  }, [changed, me, check.isError, check.isFetching]);
  // If another tab changed the shared cookie while storage notifications
  // were unavailable, unmount the old reader before admitting the new one.
  const [device, setDevice] = useState<string>();
  const switching = !!me && device !== me.deviceId;
  useLayoutEffect(() => {
    if (changed || (device && device !== me?.deviceId)) release();
    setDevice(me?.deviceId);
  }, [device, me?.deviceId, changed, release]);
  useEffect(() => {
    if (login !== undefined && me && !changed) {
      // Only the tab recovering an interrupted login may notify its peers.
      if (login === null) notifyOtherTabs();
      setLogin(undefined);
    }
  }, [me, login, changed]);
  return {
    me: switching ? undefined : me,
    changed,
    loading: switching || check.isPending || (me === undefined && check.isFetching),
    uncertain: login === null && me === null && !check.isFetching,
    cookieMissing: !!login && me === null && !check.isFetching,
    retry: () => void check.refetch(),
    recheck,
  };
}
