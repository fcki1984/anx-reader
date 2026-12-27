import { act } from 'react';
import { createRoot } from 'react-dom/client';
import { afterEach, expect, it, vi } from 'vitest';
import { api, libraryStorageKey } from '../api/client';
import { aiTabChoice, rememberAiTab, rememberChat, resumeChat } from '../api/sessionChoice';
import { useChatDraft } from '../api/useChatDraft';
import { useChatReferences } from '../components/ChatReferences';
import type { AiSession } from '../api/types';

afterEach(() => {
  localStorage.clear();
  sessionStorage.clear();
  vi.unstubAllGlobals();
  vi.restoreAllMocks();
});

function mount() {
  vi.stubGlobal('IS_REACT_ACT_ENVIRONMENT', true);
  const el = document.createElement('div'),
    root = createRoot(el);
  let draft!: ReturnType<typeof useChatDraft>, refs!: ReturnType<typeof useChatReferences>;
  function Panel({ session, book, tip }: { session: string; book: string; tip?: number }) {
    draft = useChatDraft(session, book);
    refs = useChatReferences(session, book, [], tip);
    return draft.alternatives(false, () => {});
  }
  return {
    render: async (session: string, book = 'a', tip?: number) =>
      act(async () => root.render(<Panel session={session} book={book} tip={tip} />)),
    stop: async () => act(async () => root.unmount()),
    get draft() {
      return draft;
    },
    get refs() {
      return refs;
    },
    el,
  };
}

it('restores text from old keys, but a delayed acknowledgement only consumes the submitted copy', async () => {
  const key = libraryStorageKey('draft.' + JSON.stringify(['ai', 'same', '']));
  localStorage.setItem(key, '旧稿');
  const app = mount();
  try {
    await app.render('same');
    expect(app.draft.draft).toBe('旧稿');
    const before = app.draft;
    await act(async () => app.draft.setDraft('下一条'));
    await act(async () => before.clearSubmitted('same'));
    expect(app.draft.draft).toBe('下一条');
    const old = app.draft;
    await app.render('another');
    await act(async () => app.draft.setDraft('另一个话题'));
    localStorage.setItem(key, '其他页继续写');
    await act(async () => old.clearSubmitted('same'));
    expect(app.draft.draft).toBe('另一个话题');
    await app.render('same');
    expect(app.draft.draft).toBe('其他页继续写');
  } finally {
    await app.stop();
  }
});

it('a second editor preserves both copies even when a storage event has not arrived yet', async () => {
  const app = mount(),
    other = mount();
  try {
    await app.render('same');
    await other.render('same');
    await act(async () => app.draft.setDraft('甲'));
    await act(async () => other.draft.setDraft('乙'));
    expect(other.el.textContent).toContain('切换草稿 · 甲');
    expect(app.draft.slot).not.toBe(other.draft.slot);
    const key = app.draft.slot;
    await act(async () => other.draft.clearSubmitted('same'));
    expect(localStorage.getItem(key)).toBe('甲');
    expect(other.el.textContent).toContain('切换草稿 · 甲');
  } finally {
    await app.stop();
    await other.stop();
  }
});

it('a selection or acknowledgement arriving after another picker cannot replace the new items', async () => {
  const app = mount();
  const first = { label: '一', text: '早先', pin: 'old-pin' },
    second = { label: '二', text: '后来' };
  try {
    await app.render('s');
    const old = app.refs;
    await act(async () => app.refs.choose([first]));
    const submitted = app.refs;
    await act(async () => app.refs.choose([second]));
    await act(async () => {
      old.choose([first]);
      submitted.committed('s');
    });
    expect(app.refs.items).toEqual([second]);
    expect(app.refs.pinIds).toEqual(['old-pin']);
    const pending = app.refs.choose;
    await app.render('s', 'a', 2);
    expect(app.refs.items).toEqual([]);
    await app.render('s');
    await act(async () => pending([second]));
    expect(app.refs.items).toEqual([]);
    expect(app.refs.pinIds).toEqual(['old-pin']);
    await app.render('different');
    expect(app.refs.pinIds).toBeUndefined();
  } finally {
    await app.stop();
  }
});

it('library change during a first write does not copy a follow-up or a pin to the new library', async () => {
  let libraryId = 'a';
  vi.stubGlobal(
    'fetch',
    vi.fn(async () => Response.json({ libraryId, generation: 'gen' })),
  );
  await api.me();
  const app = mount();
  try {
    await app.render('');
    await act(async () => {
      app.draft.setDraft('第一条');
      app.refs.choose([{ label: '来源', text: '摘录', pin: 'private' }]);
    });
    const old = app.draft,
      refs = app.refs;
    await act(async () => app.draft.setDraft('旧库追问'));
    await api.logout();
    libraryId = 'b';
    await api.me();
    await app.render('created');
    await act(async () => {
      old.clearSubmitted('created');
      refs.committed('created');
    });
    expect(app.draft.draft).toBe('');
    expect(localStorage.getItem(app.draft.slot)).toBeNull();
    expect(app.refs.pinIds).toBeUndefined();
    await api.logout();
    libraryId = 'a';
    await api.me();
    await app.render('');
    expect(app.draft.draft).toBe('旧库追问');
  } finally {
    await app.stop();
    await api.logout();
  }
});

it('explicit blank choices in one tab survive a different tab updating the fallback', () => {
  const book = { id: 'a', bookKey: 'a', messages: [] } as AiSession;
  rememberChat('a', '');
  rememberAiTab('', 'a');
  localStorage.setItem(libraryStorageKey('chat.last.' + JSON.stringify('a')), 'a');
  localStorage.setItem(libraryStorageKey('chat.active-tab'), JSON.stringify({ id: 'a', bookKey: 'a' }));
  expect(resumeChat('a', [book])).toBeUndefined();
  expect(aiTabChoice()).toEqual({ id: '', bookKey: 'a' });
  sessionStorage.clear();
  expect(resumeChat('a', [book])).toEqual(book);
  expect(aiTabChoice()).toEqual({ id: 'a', bookKey: 'a' });
});

it('a same-tab delayed reply clears a reopened copy but does not move new text after leaving', async () => {
  const app = mount();
  try {
    await app.render('');
    await act(async () => app.draft.setDraft('首条'));
    const old = app.draft;
    await app.render('another');
    await app.render('');
    expect(app.draft.draft).toBe('首条');
    await act(async () => old.clearSubmitted('created', false));
    expect(app.draft.draft).toBe('');
    await act(async () => app.draft.setDraft('发送'));
    const sent = app.draft;
    await act(async () => app.draft.setDraft('另一条'));
    await act(async () => sent.clearSubmitted('created', false));
    expect(app.draft.draft).toBe('另一条');
    await app.render('created');
    expect(app.draft.draft).toBe('');
  } finally {
    await app.stop();
  }
});

it('a failed storage write keeps text while switching away and back within this page', async () => {
  const app = mount();
  try {
    await app.render('quota');
    vi.spyOn(Storage.prototype, 'setItem').mockImplementation(() => {
      throw Error('quota');
    });
    await act(async () => app.draft.setDraft('仅本页'));
    await app.render('other');
    expect(app.draft.draft).toBe('');
    await app.render('quota');
    expect(app.draft.draft).toBe('仅本页');
    vi.restoreAllMocks();
    await act(async () => app.draft.setDraft(''));
  } finally {
    await app.stop();
  }
});
