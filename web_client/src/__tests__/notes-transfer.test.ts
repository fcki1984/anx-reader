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
it('renders plain text without inserting Markdown in the excerpt or adding reply links', () => {
  const txt = exportNotesAsMarkdown([note], books, true, true);
  expect(txt).not.toContain('> 正文');
  expect(txt).not.toContain('### 序');
  expect(txt).not.toContain('回复 #def');
  expect(txt).toContain(note.readerNote);
});

it('keeps the native fractional bookmark position in JSON and CSV', () => {
  const bookmark = { ...note, type: 'bookmark', isThought: false, color: '0.25' };
  expect(matchNoteFile(exportNotesAsJson([bookmark], books), book).notes[0].color).toBe('0.25');
  expect(exportNotesAsCsv([bookmark], books)).toContain(',0.25,');
});

it('exports exact passage positions, flat messages and readable references without fetching an omitted parent', () => {
  const root = {
    ...note,
    thoughtId: 'root',
    replyTo: undefined,
    isAiThought: false,
    readerNote: '根帖',
    referenceJson: undefined,
  };
  const child = {
    ...note,
    thoughtId: 'child',
    replyTo: 'root',
    readerNote: '子帖',
    referenceJson: undefined,
  };
  const grandchild = { ...note, thoughtId: 'grandchild', replyTo: 'child', readerNote: '孙帖' };
  const markdown = exportNotesAsMarkdown([grandchild, root, child], books, true);
  expect(markdown).toContain('> `epubcfi(/6/4)`');
  expect(markdown.match(/> 正文/g)).toHaveLength(1);
  expect(markdown).toContain('\n- **我** · #root');
  expect(markdown).toContain('\n- **AI** · #child');
  expect(markdown).toContain('\n- **AI** · #grandchild');
  expect(markdown.indexOf('#root')).toBeLessThan(markdown.indexOf('#child'));
  expect(markdown.indexOf('#child')).toBeLessThan(markdown.indexOf('#grandchild'));
  expect(markdown).toContain('出处 · 笔记 · 第一');
  expect(markdown).toContain('> 参考\n  > `epubcfi(/6/2)`');
  expect(markdown).not.toContain('bookKey');
  const detached = exportNotesAsMarkdown([grandchild], books);
  expect(detached).not.toContain('回复 #child');
  expect(detached).not.toContain('根帖');
  expect(detached).not.toContain('子帖');
});

it('does not lose cycles, duplicated IDs, changed quotes, orphan conflicts or matches in another book', () => {
  const records = [
    { ...note, thoughtId: 'a', replyTo: 'b', readerNote: '甲回帖' },
    { ...note, thoughtId: 'b', replyTo: 'a', readerNote: '乙回帖', content: '另一段引文' },
    { ...note, thoughtId: 'd', replyTo: undefined, readerNote: '丙回帖' },
    { ...note, thoughtId: 'd', replyTo: undefined, readerNote: '丁回帖' },
    {
      ...note,
      bookKey: 'other',
      thoughtId: 'c',
      replyTo: 'a',
      readerNote: '戊回帖',
      hasConflict: true,
      conflictHeads: [{ nodeId: 'test', hlc: 'synthetic', wallTimeMs: 1, text: '冲突版本' }],
    },
  ];
  const md = exportNotesAsMarkdown(records, books);
  for (const n of records) expect(md.split(n.readerNote)).toHaveLength(2);
  expect(md).toContain('另一段引文');
  expect(md).not.toContain('回复 #a');
  expect(md).toContain('冲突版本');
  expect(md).not.toContain('pendingId');
});

it('appends creation, chapter and reference fields after the original CSV columns, neutralizing formula cells', () => {
  const row = {
    ...note,
    color: '33ff66',
    readerNote: '\t=calc',
    referenceJson: JSON.stringify({
      ...reference,
      bookTitle: ' =payload',
      author: '@A',
      chapter: '-2',
      content: '＋SUM(1,2)',
    }),
  };
  const csv = exportNotesAsCsv([row], books);
  const [header, data] = csv.split('\r\n');
  expect(header).toBe(
    '\uFEFFBook Title,Author,Type,Location,Color,Highlight,Thought,CFI,Updated At,Book Key,Note Key,Identity,Thought ID,Reply To,Reference,Conflict Versions,Created At,Chapter,Related Book,Related Author,Related Chapter,Related Content,Related Position',
  );
  expect(data).toContain(",'\t=calc,");
  expect(data).toContain("2025-01-01,序,' =payload,'@A,'-2,\"'＋SUM(1,2)\",epubcfi(/6/2)");
  expect(data).not.toContain('draft');
  expect(data).toContain('2025-01-02');
  const old = { ...note, referenceJson: 'unreadable', createTimeIso: null, readerNote: '原文' };
  expect(exportNotesAsCsv([old], books)).toContain(',unreadable,,,序,,,,,');
  expect(exportNotesAsMarkdown([old], books)).toContain('出处 unreadable');
});
