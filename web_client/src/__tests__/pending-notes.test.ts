import { afterEach, beforeEach, expect, it, vi } from 'vitest';
import { api, outbox } from '../api/client';
import type { CloudNote } from '../api/types';
import { readingOutbox } from '../api/readingOutbox';
import { overlayNotes } from '../reader/usePendingThoughts';
import { discussionRows } from '../utils/noteList';
import { exportNotesAsCsv, exportNotesAsJson, exportNotesAsMarkdown } from '../utils/notesExport';

const mark = {
  type: 'highlight',
  content: '选文',
  chapter: '章节',
  color: 'EE0000',
  cfi: 'pdf-sel:v1:p=2&s=4&e=7',
};
const bookmark = { ...mark, type: 'bookmark', cfi: 'epubcfi(/6/4)' };
const cloud = {
  ...mark,
  noteKey: 'cloud',
  bookKey: 'b',
  serverSeq: 7,
  readerNote: '已有想法',
  referenceJson: 'ref',
  updateTimeIso: '2025-01-03',
} as CloudNote;
let online = false;
beforeEach(async () => {
  online = false;
  vi.spyOn(navigator, 'onLine', 'get').mockImplementation(() => online);
  vi.stubGlobal(
    'fetch',
    vi.fn().mockResolvedValueOnce(Response.json({ deviceId: 'web', libraryId: 'notes', generation: '1' })),
  );
  await api.me();
});
afterEach(async () => {
  await outbox.flush();
  localStorage.clear();
  vi.restoreAllMocks();
  vi.unstubAllGlobals();
});

it('cancels both directions of an unsent bookmark toggle, scoped by book, after reopening', async () => {
  await api.createNote('b', bookmark);
  await api.createNote('b', bookmark);
  await api.createNote('a', bookmark);
  const local = overlayNotes([], outbox.pending(), 'b');
  expect(local).toHaveLength(1);
  await api.deleteNote(local[0].noteKey, local[0].serverSeq, local);
  expect(overlayNotes([], outbox.pending(), 'b')).toEqual([]);
  expect(overlayNotes([], outbox.pending(), 'a')).toHaveLength(1);
  const saved = { ...cloud, ...bookmark };
  await api.deleteNote(saved.noteKey, 7, [saved]);
  expect(overlayNotes([saved], outbox.pending(), 'b')).toEqual([]);
  await api.createNote('b', bookmark);
  expect(overlayNotes([saved], outbox.pending(), 'b')).toEqual([saved]);
  expect(outbox.pending()).toHaveLength(1);
  expect(fetch).toHaveBeenCalledTimes(1);
});

it('changes only the versioned mark color offline, keeps cloud text and refuses to mask a newer version', async () => {
  await api.createNote('b', mark, [cloud]);
  expect(outbox.pending()).toHaveLength(0);
  for (const color of ['EE2222', '00FF00']) {
    await api.createNote('b', { ...mark, color }, overlayNotes([cloud], outbox.pending(), 'b'));
  }
  expect(outbox.pending()).toHaveLength(1);
  expect(outbox.pending()[0]).toMatchObject({ kind: 'edit', key: 'cloud', base: 7 });
  expect(outbox.pending()[0].body).toEqual({ bookKey: 'b', color: '00FF00' });
  expect(overlayNotes([], outbox.pending(), 'b')[0]).toMatchObject({
    color: '00FF00',
    readerNote: '已有想法',
    referenceJson: 'ref',
  });
  const newer = { ...cloud, serverSeq: 8, color: '0000AA' };
  expect(overlayNotes([newer], outbox.pending(), 'b')).toEqual([newer]);
  expect(overlayNotes([], outbox.pending(), 'a')).toEqual([]);
});

it('merges unsent mark colors, preserves two identical replies, and deduplicates a delayed receipt by thought id', async () => {
  await api.createNote('b', mark);
  await api.createNote('b', { ...mark, color: '112233' }, overlayNotes([], outbox.pending()));
  expect(outbox.pending()).toHaveLength(1);
  expect(outbox.pending()[0].body?.color).toBe('112233');
  const root = { ...cloud, isThought: true, thoughtId: 'floor', type: 'thought:v1:me:floor' };
  for (let i = 0; i < 2; i++)
    await api.createNote('b', { ...mark, type: 'thought', readerNote: '两条相同的回复', replyTo: 'floor' });
  const notes = overlayNotes([root], outbox.pending());
  const rows = discussionRows(notes);
  expect(rows).toHaveLength(2);
  expect(rows[0].replies).toHaveLength(2);
  const reply = { ...rows[0].replies[0], noteKey: 'reply', serverSeq: 99, pendingId: undefined };
  const reread = overlayNotes([root, reply], outbox.pending());
  expect(reread).toHaveLength(4);
  const books = new Map();
  for (const exported of [
    exportNotesAsJson(reread, books),
    exportNotesAsMarkdown(reread, books),
    exportNotesAsCsv(reread, books),
  ]) {
    expect(exported.match(/两条相同的回复/g)).toHaveLength(2);
    expect(exported).toContain('已有想法');
  }
});

it('after a lost POST, replays the same operation before canceling the saved bookmark by confirmed version', async () => {
  const calls: { method?: string; id: string | null; base: string | null; url: string }[] = [];
  const send = async (url: string, init: RequestInit) => {
    const headers = new Headers(init.headers);
    calls.push({
      url,
      method: init.method,
      id: headers.get('X-Anx-Operation'),
      base: headers.get('X-Anx-Base-Seq'),
    });
    if (calls.length === 1) {
      online = false;
      throw Error('lost');
    }
    return { ...bookmark, bookKey: 'b', noteKey: 'cloud', serverSeq: 7 };
  };
  online = true;
  const first = readingOutbox(() => 'lost', send);
  const id = await first.saveWithId({ kind: 'notes', key: 'b', body: bookmark });
  await first.flush();
  const next = readingOutbox(() => 'lost', send);
  await next.reviseMark(id);
  expect(overlayNotes([], next.pending())).toEqual([]);
  online = true;
  await next.flush();
  expect(calls.map((c) => c.method)).toEqual(['POST', 'POST', 'DELETE']);
  expect(calls[0].id).toBe(calls[1].id);
  expect(calls[2]).toMatchObject({ url: '/api/notes/cloud', base: '7' });
  expect(calls[2].id).not.toBe(id);
  expect(next.pending()).toEqual([]);
});

it('does not send DELETE when a replayed bookmark now contains another device’s annotation', async () => {
  online = true;
  const send = vi
    .fn(async () => ({ ...cloud, ...bookmark }))
    .mockImplementationOnce(async () => {
      online = false;
      throw Error('lost');
    });
  const queue = readingOutbox(() => 'late', send);
  const id = await queue.saveWithId({ kind: 'notes', key: 'b', body: bookmark });
  await queue.flush();
  await queue.reviseMark(id);
  online = true;
  await queue.flush();
  expect(send).toHaveBeenCalledTimes(2);
  expect(queue.rejected.has(id)).toBe(true);
  expect(queue.pending()).toHaveLength(1);
});
