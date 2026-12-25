import { useEffect, useRef, useState } from 'react';
import { useQueryClient } from '@tanstack/react-query';
import type { CloudSyncEvent } from './types';

export function useSyncEvents(opts: {
  enabled: boolean;
  currentDeviceId?: string;
  onRemoteEvent?: (event: CloudSyncEvent) => void;
}) {
  const queryClient = useQueryClient();
  const [connected, setConnected] = useState(false);
  const callbackRef = useRef(opts.onRemoteEvent);
  callbackRef.current = opts.onRemoteEvent;

  useEffect(() => {
    if (!opts.enabled) {
      setConnected(false);
      return;
    }

    const es = new EventSource('/api/events', { withCredentials: true });

    const onReady = () => setConnected(true);
    const onError = () => setConnected(false);
    const onSync = (ev: MessageEvent) => {
      try {
        const parsed = JSON.parse(ev.data) as CloudSyncEvent;
        // Refresh cached bookshelf / notes / stats on any remote mutation
        if (!opts.currentDeviceId || parsed.sourceDevice !== opts.currentDeviceId) {
          void queryClient.invalidateQueries({ queryKey: ['books'] });
          void queryClient.invalidateQueries({ queryKey: ['notes'] });
          void queryClient.invalidateQueries({ queryKey: ['statistics'] });
          for (const change of parsed.changes) {
            if (change.bookKey) {
              void queryClient.invalidateQueries({
                queryKey: ['book', change.bookKey],
              });
              void queryClient.invalidateQueries({
                queryKey: ['bookNotes', change.bookKey],
              });
            }
          }
          callbackRef.current?.(parsed);
        }
      } catch {
        // ignore malformed frames
      }
    };

    es.addEventListener('ready', onReady);
    es.addEventListener('sync', onSync as EventListener);
    es.addEventListener('error', onError);

    return () => {
      es.removeEventListener('ready', onReady);
      es.removeEventListener('sync', onSync as EventListener);
      es.removeEventListener('error', onError);
      es.close();
      setConnected(false);
    };
  }, [opts.enabled, opts.currentDeviceId, queryClient]);

  return { connected };
}
