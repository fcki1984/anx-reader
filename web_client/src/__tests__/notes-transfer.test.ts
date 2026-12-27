import { expect, it } from 'vitest';
import type { CloudBook, CloudNote } from '../api/types';
import {
  exportNotesAsCsv,
  exportNotesAsJson,
  exportNotesAsMarkdown,
  matchNoteFile,
} from '../utils/notesExport';

const book = {
  bookKey: 'b',
  fileMd5: '1234',
  title: '山居',
  author: 'A',
  filePath: 'a/sample.epub',
} as CloudBook;
const reference = {
  v: 1,
  bookKey: 'other',
  bookTitle: '笔记',
  chapter: '第一',
  cfi: 'epubcfi(/6/2)',
  content: '参考',
};
const note = {
  bookKey: 'b',
  noteKey: 'test',
  type: 'thought',
  thoughtId: 'abc',
  isAiThought: true,
  isThought: true,
  replyTo: 'def',
  referenceJson: JSON.stringify(reference),
  pendingId: 'draft',
  chapter: '序',
  content: '正文',
  readerNote: '第一条\n第二行',
  createTimeIso: '2025-01-01',
  updateTimeIso: '2025-01-02',
  cfi: 'epubcfi(/6/4)',
} as CloudNote;
const books = new Map([['b', book]]);

it('round trips the native V1 fingerprint, original reference and stable pending floor identity', () => {
  const text = exportNotesAsJson([note], books);
  const payload = matchNoteFile(text, book);
  expect(payload).toMatchObject({
    exact: true,
    version: 1,
    book: { fileMd5: '1234', author: 'A', title: '山居', fileName: 'sample.epub' },
  });
  expect(payload.notes[0]).toMatchObject({
    reference,
    type: 'thought:v1:ai:abc:def',
    pending: true,
    createTime: '2025-01-01',
    updateTime: '2025-01-02',
  });
  expect(payload.notes[0]).not.toHaveProperty('pendingId');
  expect(matchNoteFile(text, { ...book, fileMd5: 'abc', author: ' a ' })).toMatchObject({ exact: false });
  expect(() => matchNoteFile(text, { ...book, fileMd5: 'abc', author: 'B' })).toThrow('不匹配');
});
it('does not re-import a mixed library or unresolved conflict as one book', () => {
  for (const rows of [[note, { ...note, bookKey: 'other' }], [{ ...note, hasConflict: true }]])
    expect(() => matchNoteFile(exportNotesAsJson(rows, books), book)).toThrow();
});
it('renders plain text without inserting Markdown in the excerpt or removing reply IDs', () => {
  const txt = exportNotesAsMarkdown([note], books, true, true);
  expect(txt).not.toContain('> 正文');
  expect(txt).not.toContain('### 序');
  expect(txt).toContain('回复 #def');
  expect(txt).toContain(note.readerNote);
});

it('keeps the native fractional bookmark position in JSON and CSV', () => {
  const bookmark = { ...note, type: 'bookmark', isThought: false, color: '0.25' };
  expect(matchNoteFile(exportNotesAsJson([bookmark], books), book).notes[0].color).toBe('0.25');
  expect(exportNotesAsCsv([bookmark], books)).toContain(',0.25,');
});
