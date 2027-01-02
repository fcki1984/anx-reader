import { cancelSessionCompression } from './compaction';
import { cloudState } from './cloudState';
import { libraryStorageKey } from './client';
// Legacy clients stored a selected chat here. Clean it up on deletion only.
// Navigating to the AI page always starts a fresh, unlinked conversation.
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
      if (name === 'chat.active-tab' && deleted.has(JSON.parse(cloudState.getItem(key) ?? 'null')?.id))
        cloudState.removeItem(key);
      const prefix = ['chat.position.', 'chat-materials-v1.'].find((p) => name.startsWith(p));
      if (prefix && deleted.has(JSON.parse(name.slice(prefix.length))[0])) cloudState.removeItem(key);
    } catch {
      // Ignore malformed, unrelated keys when deleting this session.
    }
  }
  window.dispatchEvent(new CustomEvent(sessionsRemoved, { detail: deleted }));
}
