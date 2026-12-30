import { act } from 'react';
import { createRoot } from 'react-dom/client';
import { QueryClient, QueryClientProvider } from '@tanstack/react-query';
import { afterEach, beforeEach, expect, it, vi } from 'vitest';
import { api, outbox } from '../api/client';
import { endCloudVisit, resumeCloud } from '../api/cloudConnection';
import { resetCloudState } from '../api/cloudState';
import type { CloudBook, CloudNote } from '../api/types';
import { ImportNotes } from '../components/NoteActions';
import { ReadingSyncStatus } from '../components/ReadingSyncStatus';
import { SaveReplyNote } from '../components/SaveReplyNote';
import { ThoughtThreadPanel } from '../reader/ThoughtThreadPanel';
import { useThoughtActions } from '../reader/useThoughtActions';
import { usePendingThoughts } from '../reader/usePendingThoughts';
import { exportNotesAsJson } from '../utils/notesExport';

vi.mock('../components/ReadingTools', () => ({ ReadingTools: () => null }));

const edition = 'a'.repeat(64);
const book = { bookKey: 'book', fileMd5: 'abc', title: '合成书', metaHlc: 'm1' } as CloudBook;
const mark = {
  noteKey: 'mark',
  bookKey: 'book',
  readerNote: '第一份手记',
  cfi: 'epubcfi(/6/2)',
  content: '引用',
  type: 'highlight',
  serverSeq: 5,
  chapter: '章',
  updateTimeIso: '2026-01-01',
  color: 'FF9900',
} as CloudNote;
const rootPost = {
  ...mark,
  isThought: true,
  thoughtId: 'root',
  type: 'thought:v1:me:root',
  noteKey: 'original',
  readerNote: '独立想法',
};
const reply = { ...rootPost, noteKey: 'reply', thoughtId: 'next', replyTo: 'root', readerNote: '回复内容' };

let qc: QueryClient;
let el: HTMLElement;
let root: ReturnType<typeof createRoot>;
const button = (text: string) =>
  Array.from(el.querySelectorAll('button')).find((b) => b.textContent?.includes(text))!;
const prior = [HTMLDialogElement.prototype.showModal, HTMLDialogElement.prototype.close];
beforeEach(async () => {
  vi.stubGlobal('IS_REACT_ACT_ENVIRONMENT', true);
  HTMLDialogElement.prototype.showModal = HTMLDialogElement.prototype.close = vi.fn();
  el = document.createElement('main');
  document.body.append(el);
  root = createRoot(el);
  qc = new QueryClient({ defaultOptions: { queries: { retry: false, staleTime: Infinity } } });
  vi.stubGlobal(
    'fetch',
    vi.fn(async () => Response.json({ deviceId: 'web', libraryId: 'notes-ui', generation: '1' })),
  );
  await api.me();
});
afterEach(async () => {
  await act(async () => root.unmount());
  el.remove();
  qc.clear();
  [HTMLDialogElement.prototype.showModal, HTMLDialogElement.prototype.close] = prior;
  vi.useRealTimers();
  vi.restoreAllMocks();
  vi.unstubAllGlobals();
  resetCloudState();
  resumeCloud();
  endCloudVisit();
  localStorage.clear();
});
function Discussion({ records }: { records: CloudNote[] }) {
  const notes = usePendingThoughts(records, 'book');
  const handlers = useThoughtActions('book', notes, edition);
  return (
    <ThoughtThreadPanel
      bookKey="book"
      version="v1"
      fileSha256={edition}
      anchorCfi={mark.cfi}
      anchorQuote="引用"
      chapterTitle="章"
      notes={notes}
      onClose={() => {}}
      onJumpToCfi={() => {}}
      onOpenReference={() => {}}
      {...handlers}
    />
  );
}
async function mount(records: CloudNote[]) {
  await act(async () =>
    root.render(
      <QueryClientProvider client={qc}>
        <ReadingSyncStatus reading>
          <Discussion records={records} />
        </ReadingSyncStatus>
      </QueryClientProvider>,
    ),
  );
}

it('uses the dedicated mark route and patches both views only with the preserved cloud thought', async () => {
  const records = [mark, rootPost, reply];
  const preserved = {
    ...rootPost,
    noteKey: 'preserved',
    thoughtId: 'new',
    readerNote: mark.readerNote,
    serverSeq: 6,
  };
  const names = [
    ['bookNotes', 'book'],
    ['notes', 'all'],
  ];
  for (const key of names) qc.setQueryData(key, { notes: records, latestSeq: 5 });
  const send = vi.fn(async (_url: string, _init: RequestInit) =>
    Response.json({
      ok: true,
      noteKey: mark.noteKey,
      seq: 7,
      preserved,
    }),
  );
  vi.stubGlobal('fetch', send);
  await mount(records);
  await act(async () => button('移除高亮，保留手记为想法').click());
  const writes = send.mock.calls.filter(([, init]) => init.method !== 'GET');
  expect(writes).toHaveLength(1);
  expect(writes[0]).toMatchObject(['/api/notes/mark/remove-mark', { method: 'POST' }]);
  expect(new Headers(writes[0][1].headers).get('X-Anx-Base-Seq')).toBe('5');
  for (const key of names)
    expect(qc.getQueryData<{ notes: CloudNote[] }>(key)?.notes).toEqual([preserved, rootPost, reply]);
});

it('cancels a pending branch removal on disconnect without a local write, HTTP DELETE or fake success', async () => {
  vi.useFakeTimers();
  const confirm = vi.spyOn(window, 'confirm').mockReturnValue(true);
  const send = vi.fn(async () => Response.json({}));
  vi.stubGlobal('fetch', send);
  await mount([rootPost, reply]);
  const remove = el.querySelector<HTMLButtonElement>('[data-thread-note="original"] button[title="删除"]')!;
  await act(async () => remove.click());
  expect(confirm.mock.calls[0][0]).toContain('1 条回复');
  expect(el.textContent).toContain('即将删除想法');
  expect(el.textContent).not.toContain('想法已删除');
  expect(button('撤销 (10 秒)')).toBeTruthy();
  await act(async () => {
    endCloudVisit();
    await vi.advanceTimersByTimeAsync(15000);
  });
  expect(el.textContent).toContain('独立想法');
  expect(el.textContent).toContain('回复内容');
  expect(el.textContent).not.toContain('即将删除想法');
  expect(send).not.toHaveBeenCalled();
  expect(outbox.pending()).toEqual([]);
  expect(localStorage.length).toBe(0);
});

it.each(['confirmed', 'lost', 'new-visit'] as const)(
  'invites AI once after the exact floor has been acknowledged, %s',
  async (outcome) => {
    let release!: () => void;
    const gate = new Promise<void>((done) => {
      release = done;
    });
    const ai = vi.spyOn(api, 'streamAiChat').mockResolvedValue();
    const send = vi.fn(async (_url: string, init: RequestInit) => {
      if (init.method === 'GET') return Response.json({});
      await gate;
      if (outcome === 'lost') throw TypeError('lost');
      const sent = JSON.parse(String(init.body));
      return Response.json({ ...rootPost, thoughtId: sent.clientThoughtId, readerNote: sent.readerNote });
    });
    vi.stubGlobal('fetch', send);
    await mount([]);
    const field = el.querySelector<HTMLTextAreaElement>('[data-testid="thought-input"]')!;
    await act(async () => {
      Object.getOwnPropertyDescriptor(HTMLTextAreaElement.prototype, 'value')!.set!.call(field, '@AI 请讨论');
      field.dispatchEvent(new Event('input', { bubbles: true }));
    });
    await act(async () => {
      for (let i = 0; i < 2; i++)
        field.form!.dispatchEvent(new Event('submit', { bubbles: true, cancelable: true }));
    });
    const writes = () => send.mock.calls.filter(([, init]) => init.method === 'POST');
    expect(writes()).toHaveLength(1);
    expect(JSON.parse(String(writes()[0][1].body)).fileSha256).toBe(edition);
    expect(field.value).toBe('@AI 请讨论');
    expect(ai).not.toHaveBeenCalled();
    await act(async () => {
      if (outcome === 'new-visit') endCloudVisit();
      release();
      await gate;
    });
    if (outcome === 'confirmed') {
      expect(ai).toHaveBeenCalledTimes(1);
      expect(ai.mock.calls[0][0].fileSha256).toBe(edition);
      expect(ai.mock.calls[0][0].thought).toEqual({
        operationId: new Headers(writes()[0][1].headers).get('X-Anx-Operation'),
        cfi: mark.cfi,
      });
      expect(field.value).toBe('');
    } else {
      expect(ai).not.toHaveBeenCalled();
      expect(el.textContent).not.toContain('已记录想法');
    }
    await act(async () => {
      resumeCloud();
      window.dispatchEvent(new Event('online'));
    });
    expect(writes()).toHaveLength(1);
    expect(outbox.pending()).toEqual([]);
  },
);

it('previews deleted marks without importing and sends only the restore version selected by the reader', async () => {
  const books = new Map([[book.bookKey, book]]);
  const exported = exportNotesAsJson(
    [mark, { ...mark, noteKey: 'm2', type: 'underline', readerNote: '另一份手记' }],
    books,
  );
  const complete = vi.fn();
  const send = vi.fn(async (url: string, _init: RequestInit) =>
    Response.json(
      url.endsWith('import-preview')
        ? {
            unlocated: 0,
            deleted: 2,
            recoverable: [
              { index: 0, key: 'mark', version: 7 },
              { index: 1, key: 'm2', version: 8 },
            ],
          }
        : { added: 0, updated: 0, restored: 1, duplicates: 0, unlocated: 0, deleted: 1 },
    ),
  );
  vi.stubGlobal('fetch', send);
  await act(async () =>
    root.render(
      <ImportNotes
        books={books}
        initial="book"
        notes={[]}
        latestSeq={8}
        complete={complete}
        close={() => {}}
      />,
    ),
  );
  const file = el.querySelector<HTMLInputElement>('input[type=file]')!;
  await act(async () => {
    Object.defineProperty(file, 'files', { value: [{ text: async () => exported }] });
    file.dispatchEvent(new Event('change', { bubbles: true }));
  });
  expect(send.mock.calls.map(([url]) => url)).toEqual(['/api/books/book/notes/import-preview']);
  expect(el.textContent).toContain('默认全部跳过');
  expect(el.textContent).toContain('另一份手记');
  const options = el.querySelectorAll<HTMLInputElement>('input[type=checkbox]');
  expect(Array.from(options).map((input) => input.checked)).toEqual([false, false]);
  await act(async () => options[1].click());
  await act(async () => button('确认导入').click());
  expect(send.mock.calls[1][0]).toBe('/api/books/book/notes/import');
  expect(JSON.parse(String(send.mock.calls[1][1].body)).restoreMarks).toEqual({ m2: 8 });
  expect(complete.mock.calls[0][0]).toContain('恢复带手记标注 1 条');
});

it.each([false, true])('pins the AI note editor to the file shown when opened, append=%s', async (append) => {
  const snapshot = { notes: [mark], latestSeq: 5, bookKey: book.bookKey };
  qc.setQueryData(['bookNotes', book.bookKey], snapshot);
  vi.spyOn(api, 'listBookNotes').mockResolvedValue(snapshot);
  const save = vi.spyOn(outbox, 'save').mockResolvedValue();
  const render = (fileSha256: string) => act(async () => root.render(
    <QueryClientProvider client={qc}>
      <SaveReplyNote
        book={{ ...book, fileSha256 }}
        disabled={false}
        message={{
          id: 'm', role: 'assistant', content: '合成回复', quotedSelection: true,
          citations: [{
            index: 1, bookKey: book.bookKey, bookTitle: book.title, locator: mark.cfi,
            excerpt: mark.content, chapter: mark.chapter,
          }],
        }}
      />
    </QueryClientProvider>,
  ));
  await render(edition);
  await act(async () => button('存为笔记').click());
  if (append) await act(async () => el.querySelector<HTMLInputElement>('input[type=checkbox]')!.click());
  await render('b'.repeat(64));
  await act(async () => el.querySelector<HTMLButtonElement>('button[type=submit]')!.click());
  expect(save).toHaveBeenCalledExactlyOnceWith(expect.objectContaining({
    kind: append ? 'edit' : 'notes',
    body: expect.objectContaining({ fileSha256: edition }),
  }));
});
