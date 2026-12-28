import { useEffect, useRef, useState } from 'react';
import { useQueryClient } from '@tanstack/react-query';
import { api, authChangeKey, libraryStorageKey, libraryUrl, outbox } from './client';
import { deleteChatDrafts } from './useChatDraft';
import { readingTab } from './readingOutbox';
import type { CloudSyncEvent, CloudBook } from './types';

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

    const chatLibrary = libraryStorageKey('chat-maintenance');
    const es = new EventSource(libraryUrl('/api/events'), { withCredentials: true });

    let disposed = false;
    const visibleAtDisconnect = new Map<string, CloudBook>();
    const rememberReader = () => {
      for (const [key, book] of queryClient.getQueriesData<CloudBook>({
        queryKey: ['book'],
        type: 'active',
      })) {
        if (book && typeof key[1] === 'string' && !visibleAtDisconnect.has(key[1]))
          visibleAtDisconnect.set(key[1], book);
      }
    };
    const onReady = () => setConnected(true);
    const check = () => {
      void queryClient
        .fetchQuery({ queryKey: ['auth', 'me'], queryFn: api.me, staleTime: 0, retry: false })
        .catch(() => {});
    };
    const onError = () => {
      rememberReader();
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
    // A long disconnection is represented by one reconcile event instead
    // of a truncated list of old positions. Fetch only mounted books. A
    // revalidation on window focus may already have populated the cache.
    const reconcile = async (event: CloudSyncEvent) => {
      rememberReader();
      const previous = new Map(visibleAtDisconnect);
      visibleAtDisconnect.clear();
      void queryClient.invalidateQueries({
        predicate: (q) => !['book', 'auth'].includes(String(q.queryKey[0])),
      });
      await queryClient.invalidateQueries({ queryKey: ['book'] });
      if (disposed) return;
      for (const [bookKey, before] of previous) {
        const after = queryClient.getQueryData<CloudBook>(['book', bookKey]);
        if (
          !after ||
          after.isDeleted ||
          !after.lastReadPosition ||
          after.progressHlc === before.progressHlc ||
          after.serverSeq > event.seq
        )
          continue;
        callbackRef.current?.({
          ...event,
          changes: [
            {
              type: 'book.progress',
              bookKey,
              progressHlc: after.progressHlc,
              lastReadPosition: after.lastReadPosition,
              readingPercentage: after.readingPercentage,
            },
          ],
        });
      }
    };

    const onSync = (ev: MessageEvent) => {
      try {
        const parsed = JSON.parse(ev.data) as CloudSyncEvent;
        if (parsed.changes.some((change) => change.type === 'sync.reconcile')) {
          void reconcile(parsed);
          return;
        }
        visibleAtDisconnect.clear();
        // Another browser tab may use the same device id. Refresh non-progress
        // changes even for that device, but never offer this tab its own jump.
        const sameDevice = opts.currentDeviceId && parsed.sourceDevice === opts.currentDeviceId;
        if (sameDevice) {
          parsed.changes = parsed.changes.filter(
            (change) => change.type !== 'book.progress' || change.sourceTab !== readingTab,
          );
          parsed.sourceName = '其他标签页';
        }
        if (parsed.changes.length) {
          const progressOnly = parsed.changes.every(
            (change) => change.type === 'book.progress' && !change.metadataChanged,
          );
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
              // Keep/undo must use the version that was offered. The book GET
              // can arrive after the click, and offline edits keep their base.
              if (
                change.type === 'book.progress' &&
                change.progressHlc &&
                change.lastReadPosition &&
                change.readingPercentage != null
              ) {
                outbox.observeProgress(change.bookKey, {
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
      disposed = true;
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
