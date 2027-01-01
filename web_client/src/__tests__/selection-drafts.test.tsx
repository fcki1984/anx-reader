import { act, useEffect } from 'react';
import { createRoot } from 'react-dom/client';
import { QueryClient, QueryClientProvider } from '@tanstack/react-query';
import { afterEach, beforeEach, expect, it, vi } from 'vitest';
import { api, libraryStorageKey } from '../api/client';
import { cloudAvailable, reportConnectionLoss, resumeCloud } from '../api/cloudConnection';
import { bindCloudState, cloudState, resetCloudState, snapshotReceiver, type StateEdit } from '../api/cloudState';
import { chatPartSlots, forgetChatParts, pausedDrafts, useConversationParts, type DraftQuote } from '../api/chatDraftParts';
import { useChatDraft } from '../api/useChatDraft';
import { useChatRecovery } from '../api/useChatRecovery';
import type { AiSession } from '../api/types';

const identity = { libraryId: 'selection', generation: 'one', deviceId: 'web' };
const book = 'book';
const selection = {
  text: '第一行\n第二行🌱', chapter: '原来那一章', href: 'text/chapter-02.xhtml',
  cfi: 'epubcfi(/6/8!/4/6:12)', currentCfi: 'epubcfi(/6/8!/4/4:3)',
};
const extras = { image: 'data:image/png;base64,ZW1wdHk=', references: [{ label: '旧引用', text: '私有资料', pin: 'p' }] };
const chapter = (id: string, branch = 1): AiSession => ({
  id, bookKey: book, activeTip: branch,
  messages: [
    { id: 'q-' + id, role: 'user', content: 'Q' },
    { id: 'a-' + id, role: 'assistant', content: 'A' },
    { id: 'b-' + id, role: 'assistant', content: 'B', parent: 0 },
  ],
});
const a = chapter('a');
const b = chapter('b', 2);
const c = chapter('c');
const name = (id: string, kind = 'ai') => 'draft.' + JSON.stringify([kind, id, id ? '' : book]);
const base = (id: string) => libraryStorageKey(name(id));
let saved: Record<string, string>;
let writes: StateEdit[];
let root: ReturnType<typeof createRoot>;
let host: HTMLElement;
let qc: QueryClient;
let visit: object;
let chat: ReturnType<typeof useChatDraft>;
let parts: ReturnType<typeof useConversationParts>;
let recovery: ReturnType<typeof useChatRecovery>;
let edition: string;
let target: string;
let activeBook: string;

function bind(auth = identity) {
  bindCloudState(auth, saved, async (updates) => {
    for (const edit of updates) {
      writes.push(edit);
      if (edit.value === null) delete saved[edit.key];
      else saved[edit.key] = edit.value;
    }
    return Object.fromEntries(updates.map(({ key, value }) => [key, value]));
  });
}

function Panel({ session, incoming }: { session?: AiSession; incoming?: DraftQuote }) {
  chat = useChatDraft(session?.id ?? '', activeBook, visit);
  parts = useConversationParts(chat.slot, activeBook, edition, 0, session?.messages ?? [], session?.activeTip, []);
  recovery = useChatRecovery(parts, chat.draft, undefined, {
    options: {}, setOptions: vi.fn(),
  } as unknown as Parameters<typeof useChatRecovery>[3], {
    turns: [], session, query: { isSuccess: true, isFetching: false },
  } as unknown as Parameters<typeof useChatRecovery>[4], target, true);
  useEffect(() => {
    if (incoming) chat.startSelection(parts, incoming);
  }, [incoming]);
  return chat.alternatives(false, () => {});
}

async function open(session?: AiSession, incoming?: DraftQuote) {
  await act(async () => root.render(<QueryClientProvider client={qc}><Panel session={session} incoming={incoming} /></QueryClientProvider>));
}
const close = () => act(async () => root.render(null));
const type = (text: string) => act(async () => chat.setDraft(text));
const attach = () => act(async () => parts.update(extras));
const start = () => act(async () => { expect(chat.startSelection(parts, selection)).toBe(true); });
async function move(target?: AiSession) {
  await act(async () => { expect(chat.moveSelection(parts, target)).toBe(true); });
  await open(target);
}
async function choose(label: string) {
  const button = [...host.querySelectorAll('button')].find((item) => item.textContent?.includes(label));
  expect(button).toBeDefined();
  await act(async () => button!.click());
}

beforeEach(async () => {
  vi.stubGlobal('IS_REACT_ACT_ENVIRONMENT', true);
  vi.stubGlobal('fetch', vi.fn(async (url: string) => {
    if (url === '/api/auth/logout') return Response.json({ ok: true });
    expect(url).toBe('/api/auth/me');
    return Response.json(identity);
  }));
  await api.me();
  saved = {};
  writes = [];
  visit = {};
  edition = 'original-file';
  target = 'target';
  activeBook = book;
  host = document.createElement('main');
  root = createRoot(host);
  qc = new QueryClient();
  bind();
});

afterEach(async () => {
  await act(async () => root.unmount());
  qc.clear();
  forgetChatParts();
  resetCloudState();
  resumeCloud();
  await api.logout();
  vi.unstubAllGlobals();
  vi.restoreAllMocks();
});

it('moves only the selected passage and its question through existing and new conversations', async () => {
  for (const [session, original] of [[a, '来源旧稿'], [b, '目标旧稿'], [undefined, '未启动旧稿']] as const) {
    await open(session);
    await type(original);
    await attach();
  }
  await open(a);
  await start();
  expect(chat.draft).toBe('');
  expect(parts.value).toEqual({ quote: selection });
  expect(host.textContent).toContain('来源旧稿');
  const question = '  准确的提问\n保留末字  ';
  await type(question);
  for (const [target, old] of [[b, '目标旧稿'], [undefined, '未启动旧稿'], [a, '来源旧稿'], [b, '目标旧稿']] as const) {
    await move(target);
    expect(chat.draft).toBe(question);
    expect(parts.value).toEqual({ quote: selection });
    expect(host.textContent).toContain(old);
    expect(chat.slot).not.toBe(base(target?.id ?? ''));
    expect(Object.values(saved).filter((value) => value === question)).toHaveLength(1);
    expect(saved[name('a')]).toBe('来源旧稿');
    expect(saved[name('b')]).toBe('目标旧稿');
    expect(saved[name('')]).toBe('未启动旧稿');
  }
  expect(parts.branch).toBe('b-b');
  const submitted = chat.submittedDraft!;
  expect(submitted.key).toMatch(/^draft\.\["ai","b",""\]:\d+-\d+-\d+-\d+$/);
  expect(submitted.previous).toBe(question);
  const release = chat.beginSubmission();
  expect(chat.moveSelection(parts, c)).toBe(false);
  recovery.recordDispatch('one-request', false);
  release?.();
  expect(chat.moveSelection(parts, c)).toBe(false);
  delete saved[submitted.key];
  await act(async () => {
    parts.consumed();
    chat.clearSubmitted('b', true, true);
    await cloudState.flush();
  });
  expect(chat.moveSelection(parts, c)).toBe(false);
  expect(parts.value).toEqual({});
  expect(chat.draft).toBe('');
  for (const [session, original] of [[a, '来源旧稿'], [b, '目标旧稿'], [undefined, '未启动旧稿']] as const) {
    await open(session);
    expect(chat.draft).toBe(original);
    expect(parts.value).toEqual(extras);
  }
  for (const secret of [selection.text, selection.cfi, selection.chapter, selection.href, selection.currentCfi, extras.image, extras.references[0].text])
    expect(JSON.stringify(writes)).not.toContain(secret);
  expect(writes.every((edit) => edit.key.startsWith('draft.'))).toBe(true);
});

it('reopens a quote-only copy over an older chosen draft, allows switching back, and stops on removal', async () => {
  const suffix = ':5-6-7-8';
  cloudState.setItem(base('b'), '目标主稿');
  cloudState.setItem(base('b') + suffix, '目标选中的旧稿');
  cloudState.setItem(libraryStorageKey(name('b', 'ai-choice')), suffix);
  await cloudState.flush();
  writes.length = 0;
  await open(a);
  await start();
  await move(b);
  expect(chat.draft).toBe('');
  expect(parts.value.quote).toEqual(selection);
  expect(writes).toHaveLength(0);
  await close();
  await open(b);
  expect(parts.value.quote).toEqual(selection);
  await choose('目标选中的旧稿');
  expect(chat.draft).toBe('目标选中的旧稿');
  expect(parts.value.quote).toBeUndefined();
  expect(chat.moveSelection(parts, c)).toBe(false);
  await choose('选文 · 第一行');
  await type('本次提问');
  await move(c);
  expect(parts.value.quote).toEqual(selection);
  expect(chat.draft).toBe('本次提问');
  await act(async () => parts.update({ quote: undefined }));
  expect(chat.moveSelection(parts, a)).toBe(false);
  await open(a);
  expect(chat.draft).toBe('');
  expect(parts.value).toEqual({});
  await open(c);
  expect(chat.draft).toBe('本次提问');
  expect(parts.value.quote).toBeUndefined();
});

it('keeps new images and references at the source without mixing them into the transferred question', async () => {
  await open(a);
  await start();
  await type('随选文走');
  await attach();
  const old = parts;
  await move(b);
  expect(chat.draft).toBe('随选文走');
  expect(parts.value).toEqual({ quote: selection });
  await act(async () => old.consumed());
  expect(parts.value).toEqual({ quote: selection });
  await open(a);
  expect(chat.draft).toBe('');
  expect(parts.value).toEqual(extras);
});

it('never carries an ordinary quote, a stale callback, or a selection from another reading, branch or book', async () => {
  await open(a);
  await act(async () => parts.update({ quote: selection }));
  expect(chat.moveSelection(parts, b)).toBe(false);
  await start();
  await type('只在当前草稿');
  const from = { chat, parts };
  await open(chapter('a', 2));
  expect(parts.value.quote).toBeUndefined();
  expect(from.chat.moveSelection(from.parts, b)).toBe(false);
  expect(chat.moveSelection(parts, b)).toBe(false);
  await open(b);
  expect(chat.draft).toBe('');
  expect(parts.value).toEqual({});
  await open(a);
  expect(parts.value.quote).toEqual(selection);
  expect(chat.moveSelection(parts, { ...b, bookKey: 'other' })).toBe(false);
  expect(chat.moveSelection(parts, { ...b, archived: true })).toBe(false);
  expect(chat.moveSelection(parts, { ...b, readOnly: true })).toBe(false);
  const earlier = { chat, parts };
  await close();
  expect(earlier.chat.moveSelection(earlier.parts, b)).toBe(false);
  visit = {};
  await open(a);
  expect(chat.moveSelection(parts, b)).toBe(false);
  expect(saved[name('b')]).toBeUndefined();
});

it('keeps a competing browser’s draft when a selected local copy forks and moves', async () => {
  await open(a);
  await start();
  await type('自己的问题');
  saved[name('a')] = '另一窗口继续写';
  await act(async () => {
    expect(snapshotReceiver()({ ...saved }, true)).toBe(true);
    await cloudState.flush();
  });
  expect(chat.slot).not.toBe(base('a'));
  expect(chat.draft).toBe('自己的问题');
  await close();
  await open(a);
  await move(b);
  expect(parts.value.quote).toEqual(selection);
  expect(chat.draft).toBe('自己的问题');
  expect(saved[name('a')]).toBe('另一窗口继续写');
  expect(Object.values(saved).filter((text) => text === '自己的问题')).toHaveLength(1);
});

it.each(['', '断线前的问题'])('recovers the exact selected copy after verifying a reconnect, question %j', async (text) => {
  await open(b);
  await type('目标原稿');
  await open(a);
  await start();
  if (text) await type(text);
  await move(b);
  const old = { chat, parts };
  await act(async () => reportConnectionLoss());
  expect(cloudAvailable()).toBe(false);
  expect(old.chat.moveSelection(old.parts, c)).toBe(false);
  await close();
  resetCloudState();
  resumeCloud();
  await api.me();
  bind();
  await open(b);
  expect(chat.draft).toBe(text);
  expect(parts.value.quote).toEqual(selection);
  await move(c);
  expect(chat.draft).toBe(text);
  expect(parts.value.quote).toEqual(selection);
  expect(saved[name('b')]).toBe('目标原稿');
});

it('a second passage starts clean and a late acceptance consumes only the first question', async () => {
  await open(a);
  await start();
  await type('已经提交的原问题');
  await attach();
  const submitted = { chat, parts };
  const release = chat.beginSubmission();
  recovery.recordDispatch('earlier-send', false);
  const next = { text: '另一处原文', chapter: '第二章', cfi: 'second-cfi' };
  await act(async () => { expect(chat.startSelection(parts, next)).toBe(true); });
  expect(chat.draft).toBe('');
  expect(parts.value).toEqual({ quote: next });
  await type('刚写完的新问题');
  delete saved[submitted.chat.submittedDraft!.key];
  await act(async () => {
    release?.();
    submitted.parts.consumed();
    submitted.chat.clearSubmitted('a', true, true);
    await cloudState.flush();
  });
  expect(chat.draft).toBe('刚写完的新问题');
  expect(parts.value).toEqual({ quote: next });
  expect(cloudState.getItem(submitted.chat.slot)).toBeNull();
  expect(host.textContent).not.toContain('已经提交的原问题');
  await move(c);
  expect(chat.draft).toBe('刚写完的新问题');
  expect(parts.value).toEqual({ quote: next });
});

it('can keep two pending selections separate when explicitly choosing a different draft', async () => {
  await open(a);
  await start();
  await type('问题甲');
  await attach();
  const next = { text: '不同段落', cfi: 'other-cfi', chapter: '另一章' };
  await act(async () => { expect(chat.startSelection(parts, next)).toBe(true); });
  await type('问题乙');
  await choose('问题甲');
  expect(chat.draft).toBe('问题甲');
  expect(parts.value).toEqual({ ...extras, quote: selection });
  await choose('问题乙');
  await move(b);
  expect(chat.draft).toBe('问题乙');
  expect(parts.value).toEqual({ quote: next });
  await open(a);
  expect(chat.draft).toBe('问题甲');
  expect(parts.value).toEqual({ ...extras, quote: selection });
});

it('starts clean if another browser changed an older private draft while the panel was closed', async () => {
  await open(a);
  await type('旧稿配图');
  await attach();
  await close();
  saved[name('a')] = '另一个窗口写下的文字';
  expect(snapshotReceiver()({ ...saved }, true)).toBe(true);
  await open(a, selection);
  expect(chat.draft).toBe('');
  expect(parts.value).toEqual({ quote: selection });
  await choose('旧稿配图');
  expect(chat.draft).toBe('旧稿配图');
  expect(parts.value).toEqual(extras);
  await choose('另一个窗口写下的文字');
  expect(chat.draft).toBe('另一个窗口写下的文字');
  expect(parts.value).toEqual({});
});

it('keeps private drafts without text on both ends when the quote moves', async () => {
  await open(a);
  await attach();
  await open(b);
  await attach();
  await start();
  await move(a);
  expect(chat.draft).toBe('');
  expect(parts.value).toEqual({ quote: selection });
  await choose('附图或引用');
  expect(parts.value).toEqual(extras);
  await open(b);
  expect(parts.value).toEqual(extras);
  expect(writes).toHaveLength(0);
});

it('a late attachment never reactivates a selection whose question was already accepted', async () => {
  await open(a);
  await start();
  await type('已收到的问题');
  const sent = { chat, parts };
  const release = sent.chat.beginSubmission();
  recovery.recordDispatch('sent-before-picker', false);
  await attach();
  delete saved[sent.chat.submittedDraft!.key];
  await act(async () => {
    release?.();
    sent.parts.consumed();
    sent.chat.clearSubmitted('a', true, true);
  });
  expect(chat.draft).toBe('');
  expect(parts.value).toEqual(extras);
  expect(chat.moveSelection(parts, b)).toBe(false);
  await close();
  await open(a);
  expect(chat.draft).toBe('');
  expect(parts.value).toEqual(extras);
  expect(Object.values(saved)).not.toContain('已收到的问题');
});

it('restores a newer attachment without replaying the submitted quote after losing its receipt', async () => {
  await open(a);
  await start();
  recovery.recordDispatch('lost-receipt', false);
  await attach();
  expect(chat.moveSelection(parts, b)).toBe(false);
  await act(async () => reportConnectionLoss());
  await close();
  resetCloudState();
  resumeCloud();
  await api.me();
  bind();
  await open(a);
  expect(parts.value).toEqual(extras);
  expect(chat.moveSelection(parts, b)).toBe(false);
  expect(writes).toHaveLength(0);
});

async function reconnect(auth = identity) {
  await act(async () => reportConnectionLoss());
  await close();
  resetCloudState();
  resumeCloud();
  vi.mocked(fetch).mockResolvedValueOnce(Response.json(auth));
  await api.me();
  bind(auth);
}

const second = { ...selection, text: '第二处选文', cfi: 'second-cfi' };

it.each(['quote', 'image', 'image selected'] as const)(
  'reopens all private copies after reconnect with no saved text, older copy %s', async (kind) => {
    await open(a);
    const imageOnly = { image: extras.image };
    if (kind === 'quote') await start();
    else await act(async () => parts.update(imageOnly));
    await act(async () => { expect(chat.startSelection(parts, second)).toBe(true); });
    const firstLabel = kind === 'quote' ? '选文 · 第一行' : '附图或引用';
    const older = kind === 'quote' ? { quote: selection } : imageOnly;
    expect(host.textContent).toContain(firstLabel);
    if (kind === 'image selected') await choose(firstLabel);
    const original = chat.slot;
    await reconnect();
    await open(a);
    expect(chat.slot).toBe(original);
    if (kind === 'image selected') {
      expect(parts.value).toEqual(older);
      await choose('选文 · 第二处选文');
    }
    expect(parts.value).toEqual({ quote: second });
    await choose(firstLabel);
    expect(parts.value).toEqual(older);
    await reconnect();
    await open(a);
    expect(parts.value).toEqual(older);
    await choose('选文 · 第二处选文');
    expect(parts.value).toEqual({ quote: second });
    await move(b);
    expect(parts.value).toEqual({ quote: second });
    await open(a);
    expect(parts.value).toEqual(older);
    expect(writes).toHaveLength(0);
  },
);

it.each(['libraryId', 'generation'] as const)('keeps every copy locked when /me rejects a changed %s', async (key) => {
  await open(a);
  await start();
  const firstSlot = chat.slot;
  await act(async () => { expect(chat.startSelection(parts, second)).toBe(true); });
  const secondSlot = chat.slot;
  await expect(reconnect({ ...identity, [key]: 'other' })).rejects.toMatchObject({ status: 409, code: 'library_changed' });
  expect(pausedDrafts(firstSlot)).toEqual([]);
  expect(pausedDrafts(secondSlot)).toEqual([]);
  expect(chatPartSlots(base('a')).size).toBe(0);
  expect(writes).toHaveLength(0);
});

it.each(['deviceId', 'book', 'edition', 'session', 'branch', 'leaf', 'model'] as const)(
  'does not reveal any suspended private copy on a different %s', async (change) => {
    await open(a);
    await start();
    await act(async () => { expect(chat.startSelection(parts, second)).toBe(true); });
    if (change === 'book') activeBook = 'other-book';
    if (change === 'edition') edition = 'changed-file';
    if (change === 'model') target = 'different-recipient';
    await reconnect(change === 'deviceId' ? { ...identity, deviceId: 'other' } : identity);
    const reopened = chapter(change === 'session' ? 'c' : a.id, change === 'branch' ? 2 : 1);
    if (change === 'leaf') reopened.messages[1].id = 'replacement';
    await open(reopened);
    expect(parts.value).toEqual({});
    expect(host.querySelector('button')).toBeNull();
    expect(host.textContent).toBe('');
    expect(writes).toHaveLength(0);
  },
);

it('checks each inactive private copy against its own cloud text before recovery', async () => {
  await open(a);
  await start();
  await act(async () => { expect(chat.startSelection(parts, second)).toBe(true); });
  await type('属于第二段的提问');
  saved[name('a')] = '另一个浏览器接着写';
  await reconnect();
  await open(a);
  expect(parts.value).toEqual({ quote: second });
  expect(chat.draft).toBe('属于第二段的提问');
  await choose('另一个浏览器接着写');
  expect(chat.draft).toBe('另一个浏览器接着写');
  expect(parts.value).toEqual({});
  expect(host.textContent).not.toContain('第一行');
});

it('preserves the chosen picture-only fork above both a text draft and a different passage', async () => {
  await open(a);
  await type('普通云端提问');
  await start();
  await act(async () => parts.update({ ...extras, quote: undefined }));
  const imageSlot = chat.slot;
  expect(imageSlot).not.toBe(base('a'));
  await act(async () => { expect(chat.startSelection(parts, second)).toBe(true); });
  await choose('附图或引用');
  await reconnect();
  await open(a);
  expect(chat.slot).toBe(imageSlot);
  expect(parts.value).toEqual(extras);
  expect(chat.draft).toBe('');
  await choose('选文 · 第二处选文');
  expect(parts.value).toEqual({ quote: second });
  await choose('普通云端提问');
  expect(parts.value).toEqual({});
  expect(chat.draft).toBe('普通云端提问');
  await reconnect();
  await open(a);
  expect(chat.draft).toBe('普通云端提问');
  expect(parts.value).toEqual({});
  await choose('附图或引用');
  expect(parts.value).toEqual(extras);
  await choose('选文 · 第二处选文');
  expect(parts.value).toEqual({ quote: second });
  expect(saved).toEqual({ [name('a')]: '普通云端提问' });
});

it('appends only to this visit’s active unsent group and preserves its order across reconnect, drafts and branches', async () => {
  await open(b);
  await type('目标原稿');
  await open(a);
  await type('来源原稿');
  await start();
  await type('比较原文');
  await attach();
  const another = { ...selection, cfi: 'same-words-elsewhere' };
  const append = (item: DraftQuote) => act(async () => { expect(chat.appendSelection(parts, item)).toBe(true); });
  await append(second);
  await append(another);
  await append(second);
  expect(parts.quotes).toEqual([selection, second, another]);
  expect(parts.value).toMatchObject(extras);
  await reconnect();
  await open(a);
  expect(parts.quotes).toEqual([selection, second, another]);
  await act(async () => { expect(parts.removeQuote(1)).toBe(true); });
  expect(parts.quotes).toEqual([selection, another]);
  await move(b);
  expect(parts.quotes).toEqual([selection, another]);
  expect(chat.draft).toBe('比较原文');
  expect(parts.value.image).toBeUndefined();
  await choose('目标原稿');
  expect(parts.quotes).toEqual([]);
  expect(chat.appendSelection(parts, second)).toBe(false);
  await choose('比较原文');
  await open(chapter('b', 1));
  expect(parts.quotes).toEqual([]);
  await open(b);
  expect(parts.quotes).toEqual([selection, another]);
  const release = chat.beginSubmission();
  expect(chat.appendSelection(parts, second)).toBe(false);
  recovery.recordDispatch('multi-question', false);
  release?.();
  expect(parts.removeQuote(0)).toBe(false);
  expect(chat.appendSelection(parts, second)).toBe(false);
  const old = parts;
  await act(async () => { expect(chat.startSelection(parts, second)).toBe(true); });
  await act(async () => old.consumed());
  expect(parts.quotes).toEqual([second]);
  await open(a);
  expect(parts.value).toEqual(extras);
  expect(JSON.stringify(writes)).not.toContain(another.cfi);
});

it('does not append to a quote in another visit even when the original book is reopened', async () => {
  await open(a);
  await start();
  await close();
  visit = {};
  await open(a);
  expect(chat.appendSelection(parts, second)).toBe(false);
  expect(parts.quotes).toEqual([selection]);
  await act(async () => { expect(chat.resumeSelection(parts)).toBe(true); });
  await close();
  await open(a);
  await act(async () => { expect(chat.appendSelection(parts, second)).toBe(true); });
  expect(parts.quotes).toEqual([selection, second]);
});

it('allows editing a restored multi-selection after the model rejected its picture', async () => {
  await open(a);
  await start();
  await act(async () => { expect(chat.appendSelection(parts, second)).toBe(true); });
  await attach();
  const before = parts;
  recovery.recordDispatch('image-rejection', false);
  await act(async () => before.consumed());
  await act(async () => { expect(before.restore(chat.slot)).toBe(true); });
  expect(parts.quotes).toEqual([selection, second]);
  await act(async () => { expect(parts.removeQuote(0)).toBe(true); });
  await move(b);
  expect(parts.quotes).toEqual([second]);
});
