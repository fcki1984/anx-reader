import { libraryStorageKey } from './client';
import type { AiSession } from './types';

// A tab keeps its own choice. A newly opened page can still resume the last
// selection when it has no local history. Empty means an explicit new chat.
function remember(key: string, raw: string) {
  try {
    sessionStorage.setItem(key, raw);
  } catch {}
  try {
    localStorage.setItem(key, raw);
  } catch {}
}

function previous(key: string) {
  try {
    const last = sessionStorage.getItem(key);
    if (last !== null) return last;
  } catch {}
  try {
    return localStorage.getItem(key);
  } catch {
    return '';
  }
}

function key(bookKey: string) {
  return libraryStorageKey('chat.last.' + JSON.stringify(bookKey));
}

export function rememberChat(bookKey: string, id: string) {
  remember(key(bookKey), id);
}

export function resumeChat(bookKey: string, sessions: AiSession[]): AiSession | undefined {
  const id = previous(key(bookKey));
  const eligible = sessions.filter((s) => !s.archived && (s.bookKey ?? '') === bookKey);
  if (id !== null) return eligible.find((s) => s.id === id);
  return eligible.sort((a, b) => (b.updatedAtMs ?? 0) - (a.updatedAtMs ?? 0))[0];
}

export function rememberAiTab(id: string, bookKey: string) {
  remember(libraryStorageKey('chat.active-tab'), JSON.stringify({ id, bookKey }));
}

export function aiTabChoice() {
  try {
    const item = JSON.parse(previous(libraryStorageKey('chat.active-tab')) ?? 'null');
    if (typeof item?.id === 'string' && typeof item.bookKey === 'string')
      return { id: item.id as string, bookKey: item.bookKey as string };
  } catch {}
  return { id: '', bookKey: '' };
}
