import { useEffect, useState } from 'react';
import { useQueryClient, type QueryFilters } from '@tanstack/react-query';
import { libraryStorageKey, libraryUrl, outbox, readingCache } from './client';
import { deleteChatDrafts } from './useChatDraft';
import { refreshWebState } from './webStateApi';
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
    // Cover edits between /me and the first SSE connection without
    // opening another stream on every focus check. Last-Event-ID handles
    // subsequent reconnects of the same stream.
    const since = queryClient.getQueryData<{ latestSeq?: number }>(['auth', 'me'])?.latestSeq;
    const endpoint = Number.isSafeInteger(since) ? '/api/events?since=' + since : '/api/events';
    const es = new EventSource(libraryUrl(endpoint), { withCredentials: true });

    let interrupted = false;
    const onState = (event: Event) => {
      try {
        const { revision, sourceTab } = JSON.parse((event as MessageEvent).data);
        if (sourceTab !== readingTab) void refreshWebState(revision);
      } catch {
        void refreshWebState();
      }
    };
    const refreshCabinets = async (revision?: number) => {
      if (chatLibrary !== libraryStorageKey('chat-maintenance')) return;
      const filters: QueryFilters = {
        queryKey: ['cabinets'],
        predicate: q => revision === undefined || !Number.isSafeInteger(revision) ||
          ((q.state.data as { revision?: number } | undefined)?.revision ?? -1) < revision,
      };
      // Invalidation alone reuses a still-pending initial GET. Cancel that
      // request first so a delayed stale response cannot swallow this event.
      await queryClient.cancelQueries(filters);
      if (chatLibrary === libraryStorageKey('chat-maintenance'))
        await queryClient.invalidateQueries(filters);
    };
    const onReady = (event: Event) => {
      const data = (event as MessageEvent).data;
      if (data) {
        try {
          const { webRevision } = JSON.parse(data);
          if (interrupted || webRevision != null) void refreshWebState(webRevision);
        } catch { void refreshWebState(); }
      } else if (interrupted) void refreshWebState();
      // The Web cabinet event does not advance the replay cursor.
      // Cover changes made between the initial GET and SSE subscription.
      void refreshCabinets();
      setConnected(true);
      if (interrupted) {
        // The stream may have missed an edit, even when no replay was sent.
        void queryClient.invalidateQueries({ predicate: (q) => q.queryKey[0] !== 'auth' });
        interrupted = false;
      }
    };
    const check = () => {
      if (!interrupted) void refreshWebState();
      void queryClient
        .refetchQueries({ queryKey: ['auth', 'me'], type: 'active' }, { cancelRefetch: false })
        .catch(() => {});
    };
    const onError = () => {
      interrupted = true;
      setConnected(false);
      check();
    };
    const onVisible = () => {
      if (document.visibilityState === 'visible') check();
    };
    window.addEventListener('pageshow', check);
    document.addEventListener('visibilitychange', onVisible);
    window.addEventListener('focus', check);
    const imports = new Set<string>();
    let importSeq = 0;
    let importTimer: number | undefined;
    const refreshImports = () => {
      importTimer = undefined;
      if (chatLibrary !== libraryStorageKey('chat-maintenance')) return;
      // The upload queue may already have fetched this batch by the time
      // its SSE echo arrives. Background imports never restart a reader.
      const refetchType = window.location.pathname.startsWith('/read/') ? 'none' : 'active';
      for (const key of ['books', 'statistics', 'globalSearch', 'searchStatus', 'cloudStorage']) {
        void queryClient.invalidateQueries({
          queryKey: [key], refetchType,
          predicate: (q) => ((q.state.data as { latestSeq?: number } | undefined)?.latestSeq ?? -1) < importSeq,
        }, { cancelRefetch: false });
      }
      for (const key of imports) {
        void queryClient.invalidateQueries({ queryKey: ['book', key], refetchType }, { cancelRefetch: false });
      }
      imports.clear();
      importSeq = 0;
    };
    const onSync = (ev: MessageEvent) => {
      try {
        if (chatLibrary !== libraryStorageKey('chat-maintenance')) return;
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
            (change) => !['book.progress', 'book.opened', 'reading_time.updated'].includes(change.type)
              || change.sourceTab !== readingTab || change.metadataChanged,
          );
        }
        // Apply complete reading deltas without invalidating the whole
        // bookshelf, other books, replacement rules or private conversations.
        parsed.changes = parsed.changes.filter((change) => {
          const key = change.bookKey;
          if (change.type === 'pdf.ocr') {
            void queryClient.invalidateQueries({ queryKey: key ? ['pdf-corrections', key] : ['pdf-corrections'] });
            void queryClient.invalidateQueries({ queryKey: ['pdf-ocr-cache'] });
            return false;
          }
          if (!key || change.metadataChanged) return true;
          if (change.type === 'book.imported') {
            imports.add(key);
            importSeq = Math.max(importSeq, parsed.seq);
            importTimer ??= window.setTimeout(refreshImports, 450);
            return false;
          }
          if (change.type === 'book.opened' && change.lastReadAtIso) {
            readingCache.confirm(key, { lastReadAtIso: change.lastReadAtIso });
            return false;
          }
          if (change.type === 'reading_time.updated') {
            if (change.totalReadingSeconds != null) {
              readingCache.confirm(key, { seq: parsed.seq, totalReadingSeconds: change.totalReadingSeconds });
            } else {
              // Old servers and replay summaries may omit the total.
              void readingCache.settleTime(queryClient, key);
            }
            return false;
          }
          if (change.type !== 'book.progress' || !change.progressHlc ||
            !change.lastReadPosition || change.readingPercentage == null) return true;
          const progress = {
            fileSha256: change.fileSha256,
            title: change.title, lastReadPosition: change.lastReadPosition, readingPercentage: change.readingPercentage,
            progressHlc: change.progressHlc, serverSeq: parsed.seq,
          };
          outbox.observeProgress(key, progress);
          readingCache.confirm(key, {
            ...progress, progressUpdateTimeIso: change.progressUpdateTimeIso,
            lastReadAtIso: change.lastReadAtIso ?? change.progressUpdateTimeIso,
          });
          return false;
        });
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
            const definitions = parsed.changes.filter((change) => change.type === 'reading_data.updated');
            void queryClient.invalidateQueries({
              queryKey: ['readingData'],
              predicate: (q) => q.queryKey[1] !== 'replacements' ||
                definitions.some((change) => !change.kind || change.kind === 'replacements'),
            });
            for (const key of [
              'globalSearch',
              'searchStatus',
              'notes',
              'statistics',
              'aiSessions',
              'aiTurns',
              'groups',
              'tags',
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
                  fileSha256: change.fileSha256,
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

    const onTurns = (event: Event) => {
      if (chatLibrary !== libraryStorageKey('chat-maintenance')) return;
      void queryClient.invalidateQueries({ queryKey: ['aiTurns'] });
      if ((event as MessageEvent).data !== 'read')
        void queryClient.invalidateQueries({ queryKey: ['aiSessions'] });
    };
    const onCabinets = (event: Event) => {
      void refreshCabinets(Number((event as MessageEvent).data));
    };
    es.addEventListener('cabinets', onCabinets);
    es.addEventListener('ai-turns', onTurns);
    es.addEventListener('web-state', onState);
    es.addEventListener('ready', onReady);
    es.addEventListener('sync', onSync as EventListener);
    es.addEventListener('error', onError);

    return () => {
      window.clearTimeout(importTimer);
      es.removeEventListener('cabinets', onCabinets);
      es.removeEventListener('ai-turns', onTurns);
      es.removeEventListener('web-state', onState);
      es.removeEventListener('ready', onReady);
      es.removeEventListener('sync', onSync as EventListener);
      es.removeEventListener('error', onError);
      window.removeEventListener('pageshow', check);
      document.removeEventListener('visibilitychange', onVisible);
      window.removeEventListener('focus', check);
      es.close();
      setConnected(false);
    };
  }, [opts.enabled, opts.currentDeviceId, queryClient]);

  return { connected };
}
