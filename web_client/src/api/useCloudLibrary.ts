import { useCallback, useEffect, useState, useSyncExternalStore } from 'react';
import { useQueryClient } from '@tanstack/react-query';
import { observeConnection, pauseReason, reportConnectionLoss, resumeCloud } from './cloudConnection';
import { recoverReading } from './client';
import { closeWebState, openWebState } from './webStateApi';
import type { WebIdentity } from './cloudState';

export function useCloudLibrary(me: WebIdentity | null | undefined, recheck: () => void) {
  const qc = useQueryClient();
  const [opened, setOpened] = useState('');
  const paused = useSyncExternalStore(observeConnection, pauseReason);
  const { deviceId, libraryId, generation } = me ?? {};
  const identity = me ? JSON.stringify([libraryId, generation, deviceId]) : '';
  const reconnect = useCallback(() => {
    // Drop the previous page and re-read /me before admitting any actions.
    // In particular, do not replay mutations when the network returns.
    setOpened('');
    recheck();
    resumeCloud();
  }, [recheck]);

  useEffect(() => {
    if (!deviceId || !libraryId || !generation || paused) {
      setOpened('');
      return;
    }
    const controller = new AbortController();
    const offline = () => reportConnectionLoss('网络已断开');
    window.addEventListener('offline', offline);
    if (!navigator.onLine) offline();
    else void openWebState({ deviceId, libraryId, generation }, controller.signal).then(async () => {
      if (!controller.signal.aborted) await recoverReading();
      if (!controller.signal.aborted) setOpened(identity);
    }).catch(() => {
      if (!controller.signal.aborted) reportConnectionLoss('暂时无法读取云端设置');
    });
    return () => {
      controller.abort();
      window.removeEventListener('offline', offline);
      closeWebState();
    };
  }, [deviceId, libraryId, generation, identity, paused]);

  useEffect(() => {
    if (!paused) return;
    qc.removeQueries({ predicate: (q) => q.queryKey[0] !== 'auth' });
    window.addEventListener('online', reconnect);
    return () => window.removeEventListener('online', reconnect);
  }, [paused, qc, reconnect]);
  return { ready: !paused && !!identity && identity === opened, paused, reconnect };
}
