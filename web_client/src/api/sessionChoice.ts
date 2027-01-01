import { cancelSessionCompression } from './compaction';
import { cloudState } from './cloudState';
import { libraryStorageKey } from './client';
import type { AiSession } from './types';

const tabKey = () => libraryStorageKey('chat.active-tab');
const globalKey = () => libraryStorageKey('chat.last.""');

export function rememberAiTab(id: string) {
  cloudState.setItem(tabKey(), JSON.stringify({ id, bookKey: '' }));
  // A 2.1.12 client can still overwrite the active tab with a book.
  cloudState.setItem(globalKey(), id);
}

function savedTab() {
  try {
    const item = JSON.parse(cloudState.getItem(tabKey()) ?? 'null');
    if (typeof item?.id === 'string' && typeof item.bookKey === 'string')
      return { id: item.id as string, bookKey: item.bookKey as string };
  } catch {}
}

// 2.1.12 kept a separate choice for each book, including the empty book
// key for unlinked chats. An explicitly empty global tab takes precedence.
export function aiTabChoice() {
  const tab = savedTab();
  return { id: tab && !tab.bookKey ? tab.id : cloudState.getItem(globalKey()) ?? '', bookKey: '' };
}

export function globalChat(session: AiSession) {
  return !session.bookKey && !session.archived && session.messages.some(m => m.role === 'user' && !m.internal);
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
  const last = savedTab();
  if (last && deleted.has(last.id)) {
    if (last.bookKey) cloudState.removeItem(tabKey());
    else rememberAiTab('');
  }
  window.dispatchEvent(new CustomEvent(sessionsRemoved, { detail: deleted }));
}
