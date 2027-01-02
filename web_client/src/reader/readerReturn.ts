import { useCallback, useRef } from 'react';
import { useLocation, useNavigate } from 'react-router-dom';
import { libraryStorageKey } from '../api/client';
import type { Category } from '../utils/noteList';

export type NoteReturn = {
  query: string;
  category: Category;
  bookKey: string;
  byBook: boolean;
  tag: string;
  color: Set<string>;
  filters: boolean;
  recent?: boolean;
  limit: number;
  top: number;
  scrollTop: number;
  noteKey: string;
  passage: { bookKey: string; cfi: string; content: string };
};

// Only a router key goes into browser history. The search, excerpt and list
// position stay in this document and are scoped to this library generation.
const positions = new Map<string, NoteReturn>();
export function rememberNotes(key: string, value: NoteReturn) {
  positions.set(libraryStorageKey(key), value);
  return key;
}

export function notePosition(key: string) {
  return positions.get(libraryStorageKey(key));
}

export type ShelfReturn = {
  cabinetPath?: string;
  mode?: 'grid' | 'list' | 'cabinet';
  rootScroll?: number;
  status: string;
  format: string;
  query: string;
  group: string;
  tags: string[];
  more: boolean;
  limit: number;
  scrollTop: number;
  bookKey: string;
  top?: number;
};

const shelves = new Map<string, ShelfReturn>();
export function rememberShelf(key: string, value: ShelfReturn) {
  shelves.set(libraryStorageKey(key), value);
  return key;
}

export function shelfPosition(key: string) {
  return shelves.get(libraryStorageKey(key));
}

// Keep the session id in this document, just like shelf and note return state.
// An empty id opens this book’s unsent draft. An archived chat is read-only here.
const conversations = new Map<string, { bookKey: string; sessionId?: string; answerId?: string; draftScope?: string }>();
export function rememberConversation(key: string, bookKey: string, sessionId?: string, answerId?: string, draftScope?: string) {
  conversations.set(libraryStorageKey(key), { bookKey, sessionId, answerId, draftScope });
  return key;
}

export function useReaderExit() {
  const { state } = useLocation();
  const navigate = useNavigate();
  const source = typeof state?.notesPage === 'string' ? notePosition(state.notesPage) : undefined;
  const shelf = typeof state?.shelfPage === 'string' ? shelfPosition(state.shelfPage) : undefined;
  const chat = typeof state?.aiPage === 'string' ? conversations.get(libraryStorageKey(state.aiPage)) : undefined;
  return {
    chat,
    passage: source?.passage,
    label: source ? '返回笔记' : chat ? '返回对话' : '返回书架',
    leave: () => (source || shelf || chat ? navigate(history.state?.anxReaderLayer ? -2 : -1) : navigate('/')),
  };
}

// The per-book drawer is unmounted while reading or editing a thought. Its
// offset belongs to this copy of the book, independently of the notes page.
export function useBookNoteScroll() {
  const top = useRef(0);
  const current = useRef<HTMLDivElement | null>(null);
  const scrollRef = useCallback((list: HTMLDivElement | null) => {
    if (!list) return;
    current.current = list;
    list.scrollTop = top.current;
    // During unmount the PDF header may already be gone, increasing the
    // list height and clamping its offset. Track the scroll while visible.
    const remember = () => {
      top.current = list.scrollTop;
    };
    list.addEventListener('scroll', remember);
    return () => {
      list.removeEventListener('scroll', remember);
      current.current = null;
    };
  }, []);
  return {
    scrollRef,
    reset() {
      top.current = 0;
      if (current.current) current.current.scrollTop = 0;
    },
  };
}
