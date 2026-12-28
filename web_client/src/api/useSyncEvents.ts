import { useEffect, useState } from 'react';
import { useQueryClient } from '@tanstack/react-query';
import { api, authChangeKey, libraryStorageKey, libraryUrl, outbox } from './client';
import { deleteChatDrafts } from './useChatDraft';
import { readingTab } from './readingOutbox';
import type { CloudSyncEvent } from './types';

export function useSyncEvents(opts: {
  enabled: boolean;
  currentDeviceId?: string;
}) {
  const queryClient = useQueryClient();
  const [connected, setConnected] = useState(false);

  useEffect(() => {
    if (!opts.enabled) {
      setConnected(false);
      return;
    }

    const chatLibrary = libraryStorageKey('chat-maintenance');
    const es = new EventSource(libraryUrl('/api/events'), { withCredentials: true });

    const onReady = () => setConnected(true);
    const check = () => {
      void queryClient
        .fetchQuery({ queryKey: ['auth', 'me'], queryFn: api.me, staleTime: 0, retry: false })
        .catch(() => {});
    };
    const onError = () => {
      setConnected(false);
      check();
    };
    const onStorage = (event: StorageEvent) => {
      if (event.key === authChangeKey) check();
    };
    const onVisible = () => {
      if (document.visibilityState === 'visible') check();
    };
    window.addEventListener('storage', onStorage);
    window.addEventListener('pageshow', check);
    document.addEventListener('visibilitychange', onVisible);
    window.addEventListener('focus', check);
    const onSync = (ev: MessageEvent) => {
      try {
        const parsed = JSON.parse(ev.data) as CloudSyncEvent;
        if (parsed.changes.some((change) => change.type === 'sync.reconcile')) {
          // After a long gap, refetch mounted views. api.getBook offers the
          // authoritative position through the same gate as ordinary events.
          void queryClient.invalidateQueries({ predicate: (q) => q.queryKey[0] !== 'auth' });
          return;
        }
        // Another browser tab may use the same device id. Refresh non-progress
        // changes even for that device, but never offer this tab its own jump.
        const sameDevice = opts.currentDeviceId && parsed.sourceDevice === opts.currentDeviceId;
        if (sameDevice) {
          parsed.changes = parsed.changes.filter(
            (change) => change.type !== 'book.progress' || change.sourceTab !== readingTab,
          );
        }
        if (parsed.changes.length) {
          const progressOnly = parsed.changes.every(
            (change) => change.type === 'book.progress' && !change.metadataChanged,
          );
          for (const kind of ['font', 'bgimg']) {
            if (parsed.changes.some((change) => change.type === 'asset.updated' && change.kind === kind)) {
              void queryClient.invalidateQueries({ queryKey: ['assets', kind] });
            }
          }
          if (parsed.changes.some((change) => change.type.startsWith('preference'))) {
            void queryClient.invalidateQueries({ queryKey: ['preferences'] });
            void queryClient.invalidateQueries({ queryKey: ['servicesConfig'] });
          }
          void queryClient.invalidateQueries({ queryKey: ['books'] });
          if (!progressOnly) {
            for (const key of [
              'globalSearch',
              'searchStatus',
              'notes',
              'statistics',
              'aiSessions',
              'groups',
              'tags',
              'readingData',
              'pdf-corrections',
            ]) {
              void queryClient.invalidateQueries({ queryKey: [key] });
            }
          }
          for (const change of parsed.changes) {
            if (change.type === 'ai.deleted' && typeof change.sessionId === 'string' &&
              chatLibrary === libraryStorageKey('chat-maintenance')) {
              deleteChatDrafts([change.sessionId]);
            }
            if (change.bookKey) {
              // Record the offered cloud version before the book refresh.
              if (
                change.type === 'book.progress' &&
                change.progressHlc &&
                change.lastReadPosition &&
                change.readingPercentage != null
              ) {
                outbox.observeProgress(change.bookKey, {
                  title: change.title,
                  lastReadPosition: change.lastReadPosition,
                  readingPercentage: change.readingPercentage,
                  progressHlc: change.progressHlc,
                  serverSeq: parsed.seq,
                });
              }
              void queryClient.invalidateQueries({
                queryKey: ['book', change.bookKey],
              });
              if (!progressOnly) {
                void queryClient.invalidateQueries({ queryKey: ['bookNotes', change.bookKey] });
              }
            }
          }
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
      window.removeEventListener('storage', onStorage);
      window.removeEventListener('pageshow', check);
      document.removeEventListener('visibilitychange', onVisible);
      window.removeEventListener('focus', check);
      es.close();
      setConnected(false);
    };
  }, [opts.enabled, opts.currentDeviceId, queryClient]);

  return { connected };
}
