import type { QueryClient } from '@tanstack/react-query';
import type { AiSession } from './types';

// The same invalidation prefix also covers projected passage discussions.
// Patch only session lists that still contain the version we edited.
export function updateSessionLists(client: QueryClient, before: AiSession, saved: AiSession) {
  client.setQueriesData<{ sessions: AiSession[] }>(
    {
      queryKey: ['aiSessions'],
      predicate: (query) => Array.isArray((query.state.data as { sessions?: unknown } | undefined)?.sessions),
    },
    (data) => {
      if (!data) return;
      const index = data.sessions.findIndex((s) => s.id === before.id && s.revision === before.revision);
      if (index < 0) return;
      const sessions = data.sessions.slice();
      sessions[index] = saved;
      return { ...data, sessions };
    },
  );
}
