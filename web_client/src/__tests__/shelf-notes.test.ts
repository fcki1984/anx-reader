import { expect, it, vi } from 'vitest';
import { api } from '../api/client';
import type { CloudBook, CloudNote } from '../api/types';
import { hasTags, inShelf, manualKeys, orderedBooks, readable, shelfHome, shelfPercent, shelfProgressLabel, shelfStatus } from '../utils/shelf';
import { discussionRows, isCategory, sortNotes } from '../utils/noteList';
import { exportNotesAsCsv, exportNotesAsJson, exportNotesAsMarkdown } from '../utils/notesExport';

const book = {
  bookKey: 'b',
  title: '山居',
  format: 'epub',
  hasFile: true,
  tagKeys: ['a', 'b'],
  readingPercentage: 0.979,
  createTimeIso: '2025-01-01',
} as CloudBook;
const note = {
  bookKey: 'b',
  noteKey: 'n',
  isThought: true,
  thoughtId: 'post',
  type: 'thought:v1:user:post',
  readerNote: '笔记',
  content: '=1+1',
  color: '66CCFF',
  cfi: 'epubcfi(/6/10)',
  updateTimeIso: '2026-01-01',
} as CloudNote;
it('opens books for an unconfigured library and keeps comics even with no original', () => {
  for (const raw of [undefined, null, '', 'bad', 1, 'book']) expect(shelfHome(raw)).toBe('book');
  const items = [book, { ...book, format: 'pdf' }, { ...book, format: 'CBZ', hasFile: false }];
  const selected = (value: string) => items.filter((b) => inShelf(b, shelfHome(value)));
  expect(selected('book')).toEqual(items.slice(0, 2));
  expect(selected('comic')).toEqual([items[2]]);
  expect(selected('all')).toEqual(items.slice(0, 2));
});
it('requires actual completion and keeps small positive progress or a saved location in reading', () => {
  expect(shelfStatus(book)).toBe('在读');
  expect(shelfPercent(book)).toBe(98);
  expect(shelfStatus({ ...book, readingPercentage: 0.98 })).toBe('在读');
  expect(shelfStatus({ ...book, readingPercentage: 0.02 })).toBe('在读');
  expect(shelfStatus({ ...book, readingPercentage: 1 })).toBe('已读完');
  expect(shelfPercent({ ...book, readingPercentage: .9999 })).toBe(99);
  expect(shelfProgressLabel({ ...book, readingPercentage: .0001 })).toBe('<1%');
  expect(shelfStatus({ ...book, readingPercentage: 0, lastReadPosition: 'epubcfi(/6/2)' })).toBe('在读');
  expect(shelfStatus({ ...book, readingPercentage: 0, lastReadPosition: '  ', lastReadAtIso: '2025-01-01' })).toBe('未读');
  expect(shelfStatus({ ...book, format: 'CBZ', lastReadPosition: '', readingPercentage: .01 })).toBe('在读');
  expect(shelfStatus({ ...book, format: 'CBZ', lastReadPosition: '', readingPercentage: 1 })).toBe('在读');
  expect(shelfStatus({ ...book, format: 'cbz', lastReadPosition: 'cbz:1:100:100:0' })).toBe('在读');
  expect(shelfStatus({ ...book, format: 'cbz', readingPercentage: 1, lastReadPosition: 'cbz:1:100:100:0' })).toBe('已读完');
  expect(
    shelfPercent({ ...book, format: 'cbz', readingPercentage: 1, lastReadPosition: 'cbz:1:99:100:0' }),
  ).toBe(99);
  for (const format of ['epub', 'pdf', 'cbz', 'azw3', 'fb2', 'mobi', 'txt', 'MD', 'markdown']) {
    expect(readable({ ...book, format })).toBe(true);
    expect(readable({ ...book, format, hasFile: false })).toBe(false);
    expect(readable({ ...book, format, isDeleted: true })).toBe(false);
  }
});
it('combines tags and ignores links to deleted tags, preserves manual folder order', () => {
  const live = new Set(['a', 'b', 'c']);
  expect(hasTags(book, ['a', 'b'], live)).toBe(true);
  expect(hasTags(book, ['a', 'c'], live)).toBe(false);
  expect(hasTags(book, ['none'], new Set(['c']))).toBe(true);
  const second = { ...book, bookKey: 'c', title: '一' };
  expect(orderedBooks([book, second], 'title', true, manualKeys('["c","b"]'))).toEqual([second, book]);
  expect(manualKeys('[')).toEqual([]);
  expect(manualKeys('["a",null]')).toEqual([]);
});
it('streams File directly, pins repair to the selected edition and handles missing metadata', async () => {
  const file = new File(['fixture'], '1.cbz');
  const fetchMock = vi.fn().mockResolvedValue(Response.json({ bookKey: 'md5:abc', hasFile: true }));
  vi.stubGlobal('fetch', fetchMock);
  try {
    await api.importBookFile(file, undefined, 'md5:abc');
    expect(fetchMock.mock.calls[0][0]).toBe('/api/books/import?repairKey=md5%3Aabc');
    expect(fetchMock.mock.calls[0][1].body).toBe(file);
  } finally {
    vi.unstubAllGlobals();
  }
});
it('never silently drops replies with matching text, orphan matches or another book', () => {
  const a = { ...note, noteKey: 'a', thoughtId: 'a', replyTo: 'post', isAiThought: true };
  const b = { ...a, noteKey: 'other', thoughtId: 'other', replyTo: 'a' };
  const other = { ...a, noteKey: 'b', bookKey: 'b2' };
  const rows = discussionRows([a, b, other, note]);
  expect(rows.map(r => r.messages)).toEqual([[note, a, b], [other]]);
  const search = discussionRows([b], [a, b, note, other], '笔记');
  expect(search).toEqual([{ note: b, messages: [b], total: 3, hits: [b] }]);
  const all = rows.flatMap(r => r.messages);
  const books = new Map([['b', book]]);
  expect(JSON.parse(exportNotesAsJson(all, books)).notes).toHaveLength(4);
  expect(exportNotesAsMarkdown(all, books)).not.toContain('回复 #post');
  expect(exportNotesAsCsv(all, books)).toContain("'=1+1");
});
it('treats commented highlights separately and compares numbered locators numerically', () => {
  const mark = { ...note, type: 'highlight', isThought: false };
  expect(isCategory(mark, 'highlights')).toBe(false);
  expect(isCategory(mark, 'thoughts')).toBe(true);
  expect(isCategory({ ...mark, readerNote: null }, 'highlights')).toBe(true);
  expect(isCategory({ ...mark, type: 'bookmark' }, 'all')).toBe(false);
  const earlier = { ...note, cfi: 'epubcfi(/6/2)' };
  expect(sortNotes([note, earlier], new Map(), 'cfi', false)[0]).toBe(earlier);
});

it('validates shelf choice, compound extensions, and the original format before sending', async () => {
  const { importError, shelfAccept } = await import('../utils/shelf');
  expect(shelfAccept.comic).toBe('.cbz');
  expect(shelfAccept.book).not.toContain('.cbz');
  for (const ext of ['.epub','.pdf','.FB2.ZIP','.fb2','.MOBI','.AZW3','.txt','.MD','.MarkDown']) {
    expect(importError('卷' + ext, 'book')).toBe('');
    expect(importError('卷' + ext, 'comic')).toContain('书籍');
  }
  expect(importError('卷.CBZ', 'comic')).toBe('');
  expect(importError('卷.CBZ', 'book')).toContain('漫画');
  expect(importError('卷.cbz.tmp', 'comic')).toContain('不受支持');
  expect(importError('卷.pdf', 'book', book)).toContain('相同格式');
  expect(importError('卷.txt', 'book', { ...book, convertedFromTxt: true })).toBe('');
});
it('only rewrites visible slots when sorting or resetting a mixed folder', async () => {
  const { reorderSlots } = await import('../utils/shelf');
  const all = ['c1', 'book2', 'c3', 'book4', 'c5'].map((bookKey) => ({ ...book, bookKey }));
  expect(reorderSlots(all, ['book4', 'book2'])).toEqual(['c1', 'book4', 'c3', 'book2', 'c5']);
  expect(reorderSlots(all, ['c5', 'c1'])).toEqual(['c5', 'book2', 'c3', 'book4', 'c1']);
});
