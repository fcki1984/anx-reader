import { expect, it } from 'vitest';
import type { CloudBook, CloudNote } from '../api/types';
import {
  bookmarkFraction,
  bookmarkLabel,
  compareBookmarks,
  recoverPdfBookmark,
} from '../reader/bookmarkProgress';
import { toFoliateAnnotations } from '../reader/useEpubAnnotations';

const book = {
  bookKey: 'md5:abc',
  fileMd5: 'abc',
  fileSha256: 'v1',
  format: 'pdf',
  hasFile: true,
} as CloudBook;
const old = { bookKey: book.bookKey, type: 'bookmark', cfi: 'epubcfi(/6/4)', color: '66CCFF' } as CloudNote;

it('formats a fraction exactly once, sorts unknown last and never supplies a CSS fraction to Foliate', () => {
  expect(bookmarkLabel('0.25')).toBe('25.00%');
  expect(bookmarkLabel('0')).toBe('0.00%');
  expect(bookmarkLabel('1.0')).toBe('100.00%');
  expect(bookmarkFraction('2.5e-7')).toBe(2.5e-7);
  for (const raw of [null, '', '0x00', '#000001', '66CCFF', '000000', '000001', '-0.1', '1.1', Infinity, NaN])
    expect(bookmarkFraction(raw)).toBeUndefined();
  const notes = ['66CCFF', '1', '0.5', '0'].map((color) => ({ ...old, color }));
  expect(notes.sort(compareBookmarks).map((n) => n.color)).toEqual(['0', '0.5', '1', '66CCFF']);
  expect(toFoliateAnnotations(notes).every((mark) => !mark.color)).toBe(true);
});

it('recovers only an old PDF bookmark attached to an exact available file and valid physical page', () => {
  expect(recoverPdfBookmark(book, old, 3)).toBe(2 / 3);
  for (const change of [
    { fileSha256: null },
    { fileMd5: 'other' },
    { bookKey: 'path:x' },
    { format: 'epub' },
    { hasFile: false },
  ])
    expect(recoverPdfBookmark({ ...book, ...change }, old, 3)).toBeUndefined();
  for (const change of [
    { cfi: 'epubcfi(/6/4!/4)' },
    { cfi: 'epubcfi(/6/10)' },
    { cfi: 'epubcfi(/6/3)' },
    { bookKey: 'other' },
    { type: 'highlight' },
    { color: '0' },
    { color: '0.9' },
    { color: 'FF0000' },
    { pendingId: 'w' },
  ])
    expect(recoverPdfBookmark(book, { ...old, ...change }, 3)).toBeUndefined();
  for (const total of [0, 1, NaN, 9.5]) expect(recoverPdfBookmark(book, old, total)).toBeUndefined();
});

it('retains the same rendered bookmark across the server receipt and separates other anchors', () => {
  const local = { ...old, noteKey: 'pending:1' };
  const saved = { ...old, noteKey: 'note_1' };
  const [before, after, other] = toFoliateAnnotations([local, saved, { ...old, cfi: 'epubcfi(/6/6)' }]);
  expect(before.id).toBe(after.id);
  expect(other.id).not.toBe(after.id);
});
