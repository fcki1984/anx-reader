import { cloudState, resetCloudState } from '../api/cloudState';
import {
  uniqueSource,
  parseReference,
  matchesSource,
  notePassage,
  stagePassage,
  stagedPassages,
} from '../reader/noteReference';
import { afterEach, expect, it, vi } from 'vitest';
import { api } from '../api/client';
import type { CloudBook } from '../api/types';
import { availableEpub, availableReference, referencePair, referencePosition, sameEdition } from '../reader/referencePosition';

const book = {
  bookKey: 'book',
  filePath: 'book.epub',
  fileSha256: 'v1',
  format: 'EPUB',
  hasFile: true,
  isDeleted: false,
} as CloudBook;
const cfi = 'epubcfi(/6/2!/4/2,/1:10,/1:30)';

afterEach(() => {
  resetCloudState();
  localStorage.clear();
  vi.unstubAllGlobals();
  vi.restoreAllMocks();
});

it('accepts available Foliate books, comics and PDFs while keeping their reader and edition checks distinct', () => {
  for (const format of ['epub', 'mobi', 'azw3', 'fb2', 'fb2.zip', 'txt', 'MD', 'markdown', 'PDF', 'CBZ']) {
    const current = { ...book, format };
    expect(availableReference(current)).toBe(true);
    expect(availableEpub(current)).toBe(!['PDF', 'CBZ'].includes(format));
    expect(sameEdition(current, { ...current, format: format.toLowerCase() })).toBe(true);
    expect(availableReference({ ...current, hasFile: false })).toBe(false);
    expect(availableReference({ ...current, isDeleted: true })).toBe(false);
  }
  expect(availableReference({ ...book, format: 'unknown' })).toBe(false);
  expect(availableEpub(book)).toBe(true);
  for (const change of [{ format: 'pdf' }, { format: 'cbz' }, { isDeleted: true }, { hasFile: false }]) {
    expect(availableEpub({ ...book, ...change })).toBe(false);
    expect(sameEdition(book, { ...book, ...change })).toBe(false);
  }
  for (const change of [{ fileSha256: 'v2' }, { filePath: 'replacement.epub' }, { bookKey: 'other' }])
    expect(sameEdition(book, { ...book, ...change })).toBe(false);
  expect(sameEdition(book, { ...book, title: 'Renamed' })).toBe(true);
});

it('isolates a comic reference by edition and rejects malformed or unrelated positions', () => {
  const comic = { ...book, format: 'cbz', filePath: 'strip.cbz' };
  const pos = referencePosition(comic);
  pos.save('cbz:1:3:8:500000');
  for (const value of ['cbz:1:10:8:0', 'cbz:1:3x:8:0', 'cbz:1:3:8:1234567', cfi, 'pdf-page:2']) {
    pos.save(value);
    expect(referencePosition(comic).read('')).toBe('cbz:1:3:8:500000');
  }
  expect(referencePosition({ ...comic, fileSha256: 'changed' }).read('cbz:1:1:8:0')).toBe('cbz:1:1:8:0');
});

it('shares reference positions by edition, rejecting messages after switching libraries', async () => {
  let libraryId = 'a',
    generation = '1';
  vi.stubGlobal('fetch', async (url: string) => Response.json(url === '/api/auth/logout' ? { ok: true } : { deviceId: 'web', libraryId, generation }));
  await api.me();
  const first = referencePosition(book);
  first.save(cfi);
  expect(referencePosition(book).read('')).toBe(cfi);
  for (const change of [{ fileSha256: 'v2' }, { filePath: 'replacement.epub' }, { bookKey: 'other' }])
    expect(referencePosition({ ...book, ...change }).read('')).toBe('');
  await api.logout();
  libraryId = 'b';
  await api.me();
  expect(referencePosition(book).read('')).toBe('');
  await api.logout();
  libraryId = 'a';
  generation = '2';
  await api.me();
  first.save('epubcfi(/6/4)');
  expect(referencePosition(book).read('')).toBe('');
  expect(first.read('')).not.toBe('epubcfi(/6/4)');
  await api.logout();
});

it('ignores malformed cursors, and storage failure never writes reading progress', () => {
  const pos = referencePosition(book);
  const write = vi.spyOn(api, 'updateProgress');
  localStorage.setItem(pos.key, 'epubcfi(/6/10)');
  cloudState.setItem(pos.key, 'invalid');
  expect(pos.read(cfi)).toBe(cfi);
  pos.save(cfi);
  pos.save('');
  expect(pos.read('')).toBe(cfi);
  vi.spyOn(cloudState, 'setItem').mockImplementation(() => {
    throw Error('Disconnected');
  });
  expect(() => pos.save(cfi)).not.toThrow();
  expect(write).not.toHaveBeenCalled();
});

it('accepts native v1 note references and refuses stale, ambiguous or non-book locators', () => {
  const native = {
    v: 1,
    bookKey: 'md5:abc',
    bookTitle: 'Original',
    cfi,
    chapter: 'First',
    content: 'Line',
  };
  const passage = parseReference(JSON.stringify(native))!;
  expect(passage.author).toBe('');
  const current = { ...book, bookKey: native.bookKey, title: 'Renamed' };
  expect(matchesSource(passage, current)).toBe(true);
  for (const key of ['title:abc', 'other'])
    expect(matchesSource({ ...passage, bookKey: key }, { ...current, bookKey: key })).toBe(false);
  for (const locator of ['https://example.test/', 'epubcfi(', 'pdf:1'])
    expect(matchesSource({ ...passage, cfi: locator }, current)).toBe(false);
  const old = { ...passage, bookKey: 'path:book.epub', author: 'A' };
  const byPath = { ...book, bookKey: old.bookKey, title: old.bookTitle, author: old.author };
  expect(matchesSource(old, byPath)).toBe(true);
  const migrated = { ...byPath, bookKey: 'md5:new', filePath: 'local/BOOK.epub' };
  expect(uniqueSource(old, [migrated])).toBe(migrated);
  expect(uniqueSource(old, [migrated, byPath])).toBeUndefined();
  expect(matchesSource(passage, { ...current, fileMd5: 'different' })).toBe(false);
  expect(matchesSource(old, { ...byPath, author: 'B' })).toBe(false);
  expect(matchesSource(old, { ...byPath, title: 'New' })).toBe(false);
  const attached = notePassage(current, passage);
  expect(matchesSource(attached, { ...current, fileSha256: 'v2' })).toBe(false);
  for (const raw of [
    '{',
    null,
    JSON.stringify({ ...native, v: 2 }),
    JSON.stringify({ ...native, content: '' }),
  ])
    expect(parseReference(raw)).toBeUndefined();
});

it('stages the newest snapshot once per book and locator without writing it to site storage', () => {
  const original = notePassage(book, { chapter: 'One', cfi, content: 'Line' });
  stagePassage(original);
  stagePassage({ ...original, bookKey: 'other' });
  stagePassage({ ...original, content: 'Updated' });
  expect(stagedPassages().map((p) => p.content)).toEqual(['Updated', 'Line']);
  expect(localStorage.length).toBe(0);
});

it('accepts available PDF page, text and rectangle sources only in the cited edition', () => {
  const pdf = { ...book, format: 'PDF', filePath: 'book.pdf' };
  const passage = notePassage(pdf, { chapter: 'Two', cfi: 'pdf-sel:v1:p=2&s=4&e=8', content: '海上明月' });
  expect(matchesSource(passage, pdf)).toBe(true);
  for (const change of [
    { fileSha256: 'changed' },
    { hasFile: false },
    { isDeleted: true },
    { format: 'epub' },
  ])
    expect(matchesSource(passage, { ...pdf, ...change })).toBe(false);
  for (const cfi of ['pdf-rect:v1:p=2&r=0.1,0.2,0.5,0.7', 'epubcfi(/6/4)', 'pdf-page:2'])
    expect(matchesSource({ ...passage, cfi }, pdf)).toBe(true);
  for (const cfi of ['pdf-sel:v1:p=0&s=4&e=8', 'pdf-rect:v1:p=2&r=0.1', 'https://test.invalid'])
    expect(matchesSource({ ...passage, cfi }, pdf)).toBe(false);
});

it('never overlays a saved reference with unacknowledged edits from an obsolete offline queue', async () => {
  const { overlayNotes } = await import('../reader/usePendingThoughts');
  const note = {
    noteKey: 'note',
    bookKey: 'book',
    serverSeq: 5,
    referenceJson: 'saved',
  } as import('../api/types').CloudNote;
  for (const referenceJson of [undefined, 'new', null]) {
    const [result] = overlayNotes(
      [note],
      [
        {
          id: 'id',
          created: 1,
          kind: 'edit',
          key: 'note',
          base: 5,
          body: { referenceJson },
        },
      ],
    );
    expect(result.referenceJson).toBe('saved');
    expect(note.referenceJson).toBe('saved');
  }
});

it('keeps the last chosen pair and both reading positions separate, scoped to the library and original', () => {
  const other = { ...book, format: 'pdf', bookKey: 'second', filePath: 'paper.pdf', fileSha256: 'v2',
    lastReadPosition: 'epubcfi(/6/2)', title: 'Private title' };
  const writes = vi.spyOn(api, 'updateProgress');
  const pair = referencePair(book);
  pair.save(other);
  referencePosition(other).save('epubcfi(/6/12)');
  referencePosition(book).save(cfi);
  expect(referencePair(book).read()).toEqual({
    bookKey: 'second', filePath: 'paper.pdf', fileSha256: 'v2', format: 'pdf',
  });
  expect(referencePair(other).read()).toBeUndefined();
  expect(referencePair({ ...book, fileSha256: 'v3' }).read()).toBeUndefined();
  expect(referencePosition(book).read('')).toBe(cfi);
  expect(referencePosition(other).read('')).toBe('epubcfi(/6/12)');
  expect(referencePosition({ ...other, fileSha256: 'changed' }).read('pdf-page:3')).toBe('pdf-page:3');
  expect(other.lastReadPosition).toBe('epubcfi(/6/2)');
  expect(writes).not.toHaveBeenCalled();
  expect(localStorage.length).toBe(0);
});

it('does not save a new pair without both edition digests or when a write fails', () => {
  const unknown = { ...book, fileSha256: '' };
  referencePair(unknown).save(book);
  referencePair(book).save(unknown);
  expect(referencePair(book).read()).toBeUndefined();
  expect(referencePair(unknown).read()).toBeUndefined();
  vi.spyOn(cloudState, 'setItem').mockImplementation(() => { throw Error('Disconnected'); });
  expect(() => referencePair(book).save(book)).not.toThrow();
  expect(referencePair(book).read()).toBeUndefined();
});
