import { afterEach, beforeEach, expect, it, vi } from 'vitest';
import { api, outbox } from '../api/client';
import type { CloudNote } from '../api/types';
import { noteReceiptEvent, readingOutbox, type Pending } from '../api/readingOutbox';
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
beforeEach(async () => {
  vi.stubGlobal(
    'fetch',
    vi.fn(async () => Response.json({ deviceId: 'web', libraryId: 'notes', generation: '1' })),
  );
  await api.me();
});
afterEach(() => {
  vi.restoreAllMocks();
  vi.unstubAllGlobals();
  localStorage.clear();
});

it('sends a bookmark directly and removes it by acknowledged version without browser state', async () => {
  const saved = { ...cloud, ...bookmark, readerNote: null };
  const fetch = vi.fn(async (_url: string, init: RequestInit) =>
    Response.json(init.method === 'POST' ? saved : { ok: true, noteKey: 'cloud', seq: 8 }),
  );
  vi.stubGlobal('fetch', fetch);
  await api.createNote('b', bookmark);
  await api.deleteNote(saved.noteKey, 7, [saved]);
  expect(fetch.mock.calls.map(([url, init]) => [url, init.method])).toEqual([
    ['/api/books/b/notes', 'POST'],
    ['/api/notes/cloud', 'DELETE'],
  ]);
  expect(new Headers(fetch.mock.calls[1][1].headers).get('X-Anx-Base-Seq')).toBe('7');
  expect(outbox.pending()).toEqual([]);
  expect(localStorage.length).toBe(0);
});

it('keeps recoloring distinct from detaching an annotated mark and deleting it in full', async () => {
  const fetch = vi.fn(async (_url: string, init: RequestInit) =>
    Response.json(
      init.method === 'PUT'
        ? { ...cloud, color: 'EE2222', serverSeq: 8 }
        : {
            ok: true,
            noteKey: cloud.noteKey,
            seq: 9,
            preserved:
              init.method === 'POST'
                ? { ...cloud, noteKey: 'kept', isThought: true, serverSeq: 8 }
                : undefined,
          },
    ),
  );
  vi.stubGlobal('fetch', fetch);
  await api.createNote('b', mark, [cloud]);
  expect(fetch).not.toHaveBeenCalled();
  await api.createNote('b', { ...mark, color: 'EE2222' }, [cloud]);
  expect(JSON.parse(String(fetch.mock.calls[0][1].body))).toEqual({ bookKey: 'b', color: 'EE2222' });
  await api.deleteNote(cloud.noteKey, 7, [cloud]);
  expect(fetch.mock.calls[1]).toMatchObject(['/api/notes/cloud/remove-mark', { method: 'POST' }]);
  await api.deleteNote(cloud.noteKey, 7, [cloud], true);
  expect(fetch.mock.calls[2]).toMatchObject(['/api/notes/cloud', { method: 'DELETE' }]);
  expect(JSON.parse(String(fetch.mock.calls[2][1].body))).toEqual({ deleteHandwriting: true });
  for (const [, init] of fetch.mock.calls) expect(new Headers(init.headers).get('X-Anx-Base-Seq')).toBe('7');
});

it('previews only reversible edits of the exact old floor and never invents a local saved row', () => {
  const entry: Pending = {
    kind: 'edit',
    id: 'pending',
    key: cloud.noteKey,
    created: 0,
    notBefore: 10000,
    base: cloud.serverSeq,
    original: cloud,
    body: { branch: {}, readerNote: '修改中' },
  };
  const newer = { ...cloud, serverSeq: 8, color: '0000AA' };
  expect(overlayNotes([newer], [entry])).toEqual([newer]);
  expect(overlayNotes([], [entry])).toEqual([]);
  expect(overlayNotes([cloud], [entry], 'another')).toEqual([cloud]);
  expect(overlayNotes([cloud], [entry])).toEqual([{ ...cloud, readerNote: '修改中', pendingId: 'pending' }]);
  expect(overlayNotes([], [{ ...entry, kind: 'notes', body: bookmark }])).toEqual([]);
});

it('preserves two distinct, intentionally repeated replies after server confirmation and export', async () => {
  const parent = { ...cloud, isThought: true, thoughtId: 'floor', type: 'thought:v1:me:floor' };
  const confirmed: CloudNote[] = [parent];
  const receive = (e: Event) => {
    confirmed.push((e as CustomEvent).detail.note);
  };
  window.addEventListener(noteReceiptEvent, receive);
  const send = vi.fn(async (_url: string, init: RequestInit) => {
    const row = JSON.parse(String(init.body));
    return {
      ...cloud,
      ...row,
      type: 'thought:v1:me:' + row.clientThoughtId + ':floor',
      isThought: true,
      thoughtId: row.clientThoughtId,
      noteKey: row.clientThoughtId,
      serverSeq: confirmed.length + 8,
    };
  });
  const writer = readingOutbox(() => 'notes', send);
  try {
    for (let i = 0; i < 2; i++)
      await writer.save({
        kind: 'notes',
        key: 'b',
        body: { ...mark, type: 'thought', readerNote: '两条相同的回复', replyTo: 'floor' },
      });
    expect(confirmed).toHaveLength(3);
    expect(confirmed[1].thoughtId).not.toBe(confirmed[2].thoughtId);
    expect(discussionRows(confirmed)[0].messages).toHaveLength(3);
    for (const exported of [exportNotesAsJson, exportNotesAsMarkdown, exportNotesAsCsv]) {
      const raw = exported(confirmed, new Map());
      expect(raw.match(/两条相同的回复/g)).toHaveLength(2);
      expect(raw).toContain('已有想法');
    }
  } finally {
    window.removeEventListener(noteReceiptEvent, receive);
  }
});

it('rejects a stale edit without retrying it or blocking a fresh note', async () => {
  const send = vi.fn(async (_url: string, init: RequestInit) => {
    if (init.method === 'PUT') throw Object.assign(Error('stale'), { status: 409 });
    return cloud;
  });
  const writer = readingOutbox(() => 'same', send);
  await expect(
    writer.save({ kind: 'edit', key: 'cloud', base: 7, body: { color: '001122' } }),
  ).rejects.toThrow('stale');
  await writer.save({ kind: 'notes', key: 'b', body: mark });
  expect(send).toHaveBeenCalledTimes(2);
  expect(writer.pending()).toEqual([]);
});

it('does not claim a mark with handwriting was removed when its text was not acknowledged', async () => {
  const receive = vi.fn();
  window.addEventListener(noteReceiptEvent, receive);
  try {
    vi.stubGlobal('fetch', async () =>
      Response.json({
        ok: true,
        noteKey: cloud.noteKey,
        seq: 9,
        preserved: { ...cloud, noteKey: 'kept', isThought: true, serverSeq: 8, readerNote: '其他文字' },
      }),
    );
    await expect(api.deleteNote(cloud.noteKey, 7, [cloud])).rejects.toThrow('未能确认手记已保留');
    expect(receive).not.toHaveBeenCalled();
    expect(outbox.pending()).toEqual([]);
  } finally {
    window.removeEventListener(noteReceiptEvent, receive);
  }
});
