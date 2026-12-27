import { libraryStorageKey } from '../api/client';
import type { CloudBook, CloudNote } from '../api/types';
import { extractPdfPageNumber } from './locators';
import { availableEpub } from './referencePosition';

// Native NoteReference v1. The optional digest adds an edition check on the web.
export interface NoteReference {
  v: 1;
  bookKey: string;
  bookTitle: string;
  author: string;
  chapter: string;
  cfi: string;
  content: string;
  fileSha256?: string;
}

export function parseReference(raw?: string | null): NoteReference | undefined {
  if (!raw) return;
  try {
    const p = JSON.parse(raw);
    if (
      p?.v !== 1 ||
      typeof p.bookKey !== 'string' ||
      !p.bookKey ||
      typeof p.bookTitle !== 'string' ||
      typeof p.chapter !== 'string' ||
      typeof p.cfi !== 'string' ||
      !p.cfi.trim() ||
      typeof p.content !== 'string' ||
      !p.content.trim()
    )
      return;
    return { ...p, author: typeof p.author === 'string' ? p.author : '' };
  } catch {
    return;
  }
}

export function notePassage(
  book: CloudBook,
  { cfi, content, chapter }: Pick<CloudNote, 'content' | 'chapter' | 'cfi'>,
): NoteReference {
  return {
    v: 1,
    bookKey: book.bookKey,
    bookTitle: book.title,
    author: book.author,
    chapter,
    cfi,
    content,
    fileSha256: book.fileSha256 || undefined,
  };
}

export function validSourceAnchor(book: CloudBook, cfi: string) {
  if (availableEpub(book)) return /^epubcfi\(\/[^\r\n]+\)$/.test(cfi);
  return (
    book.hasFile && !book.isDeleted && book.format.toLowerCase() === 'pdf' && !!extractPdfPageNumber(cfi)
  );
}

export function matchesSource(p: NoteReference, book: CloudBook) {
  if (!validSourceAnchor(book, p.cfi)) return false;
  if (p.fileSha256 && p.fileSha256 !== book.fileSha256) return false;
  if (p.bookKey.startsWith('path:')) {
    const name = book.filePath.replaceAll('\\', '/').trim().split('/').pop()?.toLowerCase();
    return 'path:' + name === p.bookKey && p.bookTitle === book.title && p.author === book.author;
  }
  if (p.bookKey.startsWith('md5:') && book.fileMd5)
    return 'md5:' + book.fileMd5.trim().toLowerCase() === p.bookKey;
  return p.bookKey === book.bookKey && (!!p.fileSha256 || p.bookKey.startsWith('md5:'));
}

export function uniqueSource(passage: NoteReference, books: CloudBook[]) {
  const matches = books.filter((book) => matchesSource(passage, book));
  return matches.length === 1 ? matches[0] : undefined;
}

// A temporary selection belongs only to this page session. Never read or
// write the clipboard, or persist the passage until it is attached to a draft.
let staged: { scope: string; passages: NoteReference[] } | undefined;
export function stagedPassages() {
  const scope = libraryStorageKey('staged-passages');
  if (staged?.scope !== scope) staged = { scope, passages: [] };
  return staged.passages;
}

export function stagePassage(p: NoteReference) {
  const list = stagedPassages();
  const index = list.findIndex((old) => old.bookKey === p.bookKey && old.cfi === p.cfi);
  if (index >= 0) list.splice(index, 1);
  list.unshift(p);
}
