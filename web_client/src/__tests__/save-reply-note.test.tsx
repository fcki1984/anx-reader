import { act } from 'react';
import { createRoot } from 'react-dom/client';
import { QueryClient, QueryClientProvider } from '@tanstack/react-query';
import { afterEach, beforeEach, expect, it, vi } from 'vitest';
import { api, outbox } from '../api/client';
import { endCloudVisit, resumeCloud } from '../api/cloudConnection';
import { resetCloudState } from '../api/cloudState';
import { editedSelection } from '../api/selectionSource';
import type { AiChatMessage, AiSession, CloudNote } from '../api/types';
import { SaveReplyNote } from '../components/SaveReplyNote';
import { useReplyView } from '../components/useReplyView';

const book = { bookKey: 'book', fileSha256: 'a'.repeat(64), title: '渡口' };
const text = '字'.repeat(259) + '🌙「嵌套引文」\n' + '渡船'.repeat(5000) + '完整末字';
const selection = {
  bookKey: book.bookKey, fileSha256: book.fileSha256, chapter: '原章节',
  locator: 'epubcfi(/6/2[part]!/4/2/4/1:1)', text,
};
const note = {
  noteKey: 'mark', bookKey: book.bookKey, cfi: selection.locator, content: text,
  type: 'highlight', serverSeq: 7, color: 'FFE699', chapter: selection.chapter,
  readerNote: '已有手记  ',
} as CloudNote;
const reply: AiChatMessage = {
  id: 'a', role: 'assistant', content: '完整答复', quotedSelection: true,
  selection,
  citations: [{
    index: 1, bookKey: book.bookKey, bookTitle: book.title, locator: selection.locator,
    excerpt: '字'.repeat(259) + '…', chapter: selection.chapter,
  }],
};

let client: QueryClient;
let root: ReturnType<typeof createRoot>;
let el: HTMLElement;
const prior = [HTMLDialogElement.prototype.showModal, HTMLDialogElement.prototype.close];
beforeEach(async () => {
  vi.stubGlobal('IS_REACT_ACT_ENVIRONMENT', true);
  HTMLDialogElement.prototype.showModal = HTMLDialogElement.prototype.close = vi.fn();
  el = document.createElement('main');
  document.body.append(el);
  root = createRoot(el);
  client = new QueryClient({ defaultOptions: { queries: { retry: false, staleTime: Infinity } } });
  vi.stubGlobal('fetch', vi.fn(async () => Response.json({
    deviceId: 'web', libraryId: 'selection-notes', generation: '1',
  })));
  await api.me();
});
afterEach(async () => {
  await act(async () => root.unmount());
  el.remove();
  client.clear();
  [HTMLDialogElement.prototype.showModal, HTMLDialogElement.prototype.close] = prior;
  vi.restoreAllMocks();
  vi.unstubAllGlobals();
  resetCloudState();
  resumeCloud();
  endCloudVisit();
  localStorage.clear();
});

const checkbox = () => el.querySelector<HTMLInputElement>('input[type=checkbox]');
const submit = () => el.querySelector<HTMLButtonElement>('button[type=submit]')!;
async function open(message = reply, notes = [note], edition = book.fileSha256) {
  const snapshot = { notes, bookKey: book.bookKey, latestSeq: 7 };
  client.setQueryData(['bookNotes', book.bookKey], snapshot);
  const read = vi.spyOn(api, 'listBookNotes').mockResolvedValue(snapshot);
  const save = vi.spyOn(outbox, 'save').mockResolvedValue();
  await act(async () => root.render(
    <QueryClientProvider client={client}>
      <SaveReplyNote message={message} book={{ ...book, fileSha256: edition }} disabled={false} />
    </QueryClientProvider>,
  ));
  await act(async () => el.querySelector('button')!.click());
  return { read, save, snapshot };
}

it('opens an uncut new note from the original question even when the preview is short', async () => {
  const { save } = await open();
  expect(el.querySelector('textarea')!.value).toBe(text);
  expect(checkbox()?.checked).toBe(false);
  await act(async () => submit().click());
  expect(save).toHaveBeenCalledExactlyOnceWith(expect.objectContaining({
    kind: 'notes', key: book.bookKey,
    body: expect.objectContaining({ fileSha256: book.fileSha256, chapter: selection.chapter, content: text }),
  }));
});

it('appends only after confirmation, with the original handwriting and exact target', async () => {
  const { save } = await open();
  await act(async () => checkbox()!.click());
  expect(save).not.toHaveBeenCalled();
  expect(el.querySelector('blockquote')!.textContent).toContain(text);
  await act(async () => submit().click());
  expect(save).toHaveBeenCalledExactlyOnceWith({
    key: note.noteKey, original: note, kind: 'edit', base: 7,
    body: {
      bookKey: book.bookKey, fileSha256: book.fileSha256,
      appendSelection: { text, locator: selection.locator },
      readerNote: '已有手记  \n\n---\n完整答复',
    },
  });
});

it.each([
  ['same preview but changed last character', [{ ...note, content: text.slice(0, -1) + '错' }]],
  ['two marks at the same location', [note, { ...note, type: 'underline', noteKey: 'other' }]],
  ['another location', [{ ...note, cfi: 'elsewhere' }]],
  ['an unresolved conflict', [{ ...note, hasConflict: true }]],
  ['a write still awaiting confirmation', [{ ...note, pendingId: 'pending' }]],
] as const)('does not offer append for %s', async (_label, marks) => {
  const { save } = await open(reply, [...marks]);
  expect(checkbox()).toBeNull();
  expect(el.querySelector('textarea')!.value).toBe(text);
  expect(save).not.toHaveBeenCalled();
});

it('does not offer a matching mark from a newer edition, even in a populated cache', async () => {
  const { read, save } = await open(reply, [note], 'b'.repeat(64));
  expect(checkbox()).toBeNull();
  expect(read).not.toHaveBeenCalled();
  expect(el.textContent).toContain('另一版本');
  expect(el.querySelector('textarea')!.value).toBe(text);
  expect(save).not.toHaveBeenCalled();
});

it('refreshes the original mark before dispatch and does not overwrite a concurrent edit', async () => {
  const { read, save, snapshot } = await open();
  await act(async () => checkbox()!.click());
  read.mockResolvedValue({ ...snapshot, notes: [{ ...note, readerNote: '另一设备已改', serverSeq: 8 }] });
  await act(async () => submit().click());
  expect(save).not.toHaveBeenCalled();
  expect(el.textContent).toContain('原标注已变更');
});

it('keeps exact old quotes available only after visible review and explicit choice', async () => {
  const { save } = await open({
    ...reply, selection: undefined, quotedSelection: undefined, legacySelectionText: text,
  });
  expect(el.textContent).toContain('旧对话未记录书籍版本');
  expect(checkbox()?.checked).toBe(false);
  await act(async () => checkbox()!.click());
  expect(save).not.toHaveBeenCalled();
  await act(async () => submit().click());
  expect(save).toHaveBeenCalledExactlyOnceWith(expect.objectContaining({
    kind: 'edit', key: note.noteKey, base: 7,
  }));
});

it('does not use a search citation as a passage from the question', async () => {
  await open({
    ...reply, selection: undefined, quotedSelection: undefined,
    citations: [{ ...reply.citations![0], excerpt: text }],
  });
  expect(checkbox()).toBeNull();
  expect(el.querySelector('textarea')!.value).toBe(book.title);
});

it('keeps an edited source only when the complete quote still leads this question in this edition', () => {
  const content = '> 【固定引用】\n> 另一段\n\n> 【多段】\n> 更多\n\n「' + text + '」\n改问另一件事';
  const keep = (q: string, key = book.bookKey, sha = book.fileSha256) =>
    editedSelection(selection, q, key, sha);
  expect(keep(content)).toBe(selection);
  expect(keep(content.replace(/\n/g, '\r\n'))).toBe(selection);
  expect(keep(content, 'other-book')).toBeUndefined();
  expect(keep(content, book.bookKey, 'b'.repeat(64))).toBeUndefined();
  expect(keep(content.replace('完整末字', '改过末字'))).toBeUndefined();
  expect(keep('随便提到「' + text + '」\n也不算选文')).toBeUndefined();
  expect(keep('已移除')).toBeUndefined();
});

it('keeps the original source on the live reply, a delayed history read, and the saved row', async () => {
  const local: AiChatMessage = { id: 'q', role: 'user', content: '「' + text + '」\n提问' };
  const accepted = { ...local, selection };
  let saved: AiSession | undefined = { id: 'chat', revision: 1, messages: [accepted] };
  let state!: ReturnType<typeof useReplyView>;
  let rows: AiChatMessage[] = [];
  function Panel() {
    state = useReplyView();
    rows = state.render(
      saved, saved?.messages ?? [], false,
      { id: 'streaming', role: 'assistant', content: '尚未完成', citations: reply.citations },
      async () => saved,
    ).rows;
    return null;
  }
  await act(async () => root.render(<Panel />));
  await act(async () => {
    state.start('chat', [local], []);
    state.update({ revision: 1 });
  });
  expect(rows.at(-1)?.selection).toEqual(selection);
  saved = { id: 'different-chat', revision: 1, messages: [{ ...accepted, selection: { ...selection, text: '另一会话' } }] };
  await act(async () => root.render(<Panel />));
  expect(rows.at(-1)?.selection).toBeUndefined();
  saved = undefined;
  await act(async () => state.update({
    final: { text: reply.content, messageId: reply.id, citations: reply.citations, selection, revision: 2 },
  }));
  expect(rows.at(-1)?.selection).toEqual(selection);
  expect(rows.at(-1)?.citations).toEqual(reply.citations);
  saved = { id: 'chat', revision: 2, messages: [accepted, reply] };
  await act(async () => root.render(<Panel />));
  expect(rows).toEqual(saved.messages);
});

it('sends the chosen passage separately from a prior answer and keeps the final stream source', async () => {
  const request = vi.fn(async (_url: string, _init: RequestInit) =>
    new Response('event: done\ndata: ' + JSON.stringify({
      text: '答复', messageId: 'new', selection, citations: reply.citations,
    }) + '\n\n'),
  );
  vi.stubGlobal('fetch', request);
  const question: AiChatMessage = { id: 'q2', role: 'user', content: '「' + text + '」\n提问' };
  const onDone = vi.fn();
  await api.streamAiChat({
    sessionId: 'chat', bookKey: book.bookKey, fileSha256: book.fileSha256,
    sessionWrite: {
      id: 'chat', messages: [
        { ...reply, selection: { ...selection, text: '前一个回答中已有来源' } },
        { ...reply, id: 'legacy', selection: undefined, legacySelectionText: '已恢复的旧版选文' },
        question,
      ],
    },
    selectedText: text, selectedCfi: selection.locator, selectedChapter: selection.chapter,
    chapterTitle: '翻到的另一章',
    messages: [question],
  }, { onDone });
  expect(request).toHaveBeenCalledTimes(1);
  const sent = JSON.parse(String(request.mock.calls[0][1].body));
  expect(sent.selectedText).toBe(text);
  expect(sent.selectedCfi).toBe(selection.locator);
  expect(sent.selectedChapter).toBe(selection.chapter);
  expect(sent.chapterTitle).toBe('翻到的另一章');
  expect(JSON.stringify(sent)).not.toContain('前一个回答中已有来源');
  expect(JSON.stringify(sent)).not.toContain('已恢复的旧版选文');
  expect(onDone).toHaveBeenCalledExactlyOnceWith(expect.objectContaining({ selection }));
});

it('retains the text without a locator and only offers a standalone note, even after editing', async () => {
  const unlocated = { ...selection, locator: '' };
  expect(editedSelection(unlocated, '「' + text + '」\n改问', book.bookKey, book.fileSha256)).toEqual(unlocated);
  const { read, save } = await open({ ...reply, selection: unlocated });
  expect(checkbox()).toBeNull();
  expect(read).not.toHaveBeenCalled();
  expect(el.textContent).toContain('没有可核对的位置');
  expect(el.querySelector('textarea')!.value).toBe(text);
  await act(async () => submit().click());
  expect(save).toHaveBeenCalledExactlyOnceWith(expect.objectContaining({
    kind: 'notes', body: expect.objectContaining({ content: text, chapter: selection.chapter, cfi: expect.stringMatching(/^ai-note:/) }),
  }));
});

it('saves an explicitly chosen passage among multiple identical quotes to its own annotation', async () => {
  const sources = [{ ...selection, locator: 'different-position' }, selection];
  const { save } = await open({ ...reply, selection: undefined, selections: sources });
  expect(el.querySelector('textarea')).toBeNull();
  const choice = [...el.querySelectorAll<HTMLButtonElement>('dialog button')].find(item => item.textContent?.startsWith('选文 2'))!;
  await act(async () => choice.click());
  expect(el.querySelector('textarea')?.value).toBe(text);
  await act(async () => checkbox()!.click());
  await act(async () => submit().click());
  expect(save).toHaveBeenCalledExactlyOnceWith(expect.objectContaining({
    kind: 'edit', key: note.noteKey, body: expect.objectContaining({ appendSelection: { text, locator: selection.locator } }),
  }));
});

it('posts a group only for the current question and restores every source from the SSE event', async () => {
  const selections = [selection, { ...selection, text: '另一章末句', chapter: '', locator: 'second-position' }];
  const request = vi.fn(async (_url: string, _init: RequestInit) =>
    new Response('event: done\ndata: ' + JSON.stringify({
      text: '答复', messageId: 'new', selections, citations: [],
    }) + '\n\n'),
  );
  vi.stubGlobal('fetch', request);
  const question: AiChatMessage = { id: 'later', role: 'user', content: '「' + text + '」\n「另一章末句」\n比较' };
  const onDone = vi.fn();
  await api.streamAiChat({
    sessionId: 'chat', bookKey: book.bookKey, fileSha256: book.fileSha256, selections,
    sessionWrite: { id: 'chat', messages: [
      { ...reply, selection: undefined, selections: [{ ...selection, text: '不重复提交历史位置' }, selection] },
      question,
    ] },
    messages: [question],
  }, { onDone });
  const sent = JSON.parse(String(request.mock.calls[0][1].body));
  expect(sent.selections).toEqual(selections);
  expect(sent.selectedText).toBeUndefined();
  expect(JSON.stringify(sent)).not.toContain('不重复提交历史位置');
  expect(onDone).toHaveBeenCalledExactlyOnceWith(expect.objectContaining({ selections }));
});
