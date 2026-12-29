import { cancelSessionCompression } from './compaction';
import { cloudState } from './cloudState';
import { libraryStorageKey } from './client';
import type { AiSession } from './types';

// An empty selection explicitly starts a new conversation in this library.
function key(bookKey: string) {
  return libraryStorageKey('chat.last.' + JSON.stringify(bookKey));
}

export function rememberChat(bookKey: string, id: string) {
  cloudState.setItem(key(bookKey), id);
}

export function resumeChat(bookKey: string, sessions: AiSession[]): AiSession | undefined {
  const id = cloudState.getItem(key(bookKey));
  const eligible = sessions.filter((s) => !s.archived && (s.bookKey ?? '') === bookKey);
  if (id !== null) return eligible.find((s) => s.id === id);
  return eligible.sort((a, b) => (b.updatedAtMs ?? 0) - (a.updatedAtMs ?? 0))[0];
}

export function rememberAiTab(id: string, bookKey: string) {
  cloudState.setItem(libraryStorageKey('chat.active-tab'), JSON.stringify({ id, bookKey }));
}

export function aiTabChoice() {
  try {
    const item = JSON.parse(cloudState.getItem(libraryStorageKey('chat.active-tab')) ?? 'null');
    if (typeof item?.id === 'string' && typeof item.bookKey === 'string')
      return { id: item.id as string, bookKey: item.bookKey as string };
  } catch {}
  return { id: '', bookKey: '' };
}

export const sessionsRemoved = 'anx:chat-sessions-removed';

// The server also removes these rows when another client deletes a session.
// Drop this page's copies now, including pending scroll and compression work.
export function forgetSessionSettings(ids: string[]) {
  const deleted = new Set(ids.filter(Boolean));
  if (!deleted.size) return;
  for (const id of deleted) {
    cancelSessionCompression(id);
    for (const prefix of [
      'chat-tools-v1.',
      'chat-choice-v1.',
      'localChatPins.',
      'personal-memory-last.',
      'autoCompact-session-v1.',
      'autoCompact-result-v1.',
    ])
      cloudState.removeItem(libraryStorageKey(prefix + id));
  }
  for (const key of cloudState.keys()) {
    if (!key.startsWith('["chat.') && !key.startsWith('["chat-materials-v1.')) continue;
    try {
      const [name] = JSON.parse(key);
      if (libraryStorageKey(name) !== key) continue;
      if (name.startsWith('chat.last.') && deleted.has(cloudState.getItem(key) ?? ''))
        cloudState.setItem(key, '');
      const prefix = ['chat.position.', 'chat-materials-v1.'].find((p) => name.startsWith(p));
      if (prefix && deleted.has(JSON.parse(name.slice(prefix.length))[0])) cloudState.removeItem(key);
    } catch {
      // Ignore malformed, unrelated keys when deleting this session.
    }
  }
  const last = aiTabChoice();
  if (deleted.has(last.id)) rememberAiTab('', last.bookKey);
  window.dispatchEvent(new CustomEvent(sessionsRemoved, { detail: deleted }));
}
