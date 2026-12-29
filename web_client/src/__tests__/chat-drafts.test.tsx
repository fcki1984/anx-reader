import { act } from 'react';
import { createRoot } from 'react-dom/client';
import { afterEach, expect, it, vi } from 'vitest';
import { api, ApiError, authChangeKey, libraryStorageKey } from '../api/client';
import { draftBranch, forgetChatParts, imageModelIssue, useChatParts } from '../api/chatDraftParts';
import { aiTabChoice, rememberAiTab, rememberChat, resumeChat } from '../api/sessionChoice';
import { deleteChatDrafts, useChatDraft } from '../api/useChatDraft';
import { useChatReferences } from '../components/ChatReferences';
import type { AiChatMessage, AiSession, CloudServicesConfig } from '../api/types';
import { useChatImage } from '../components/ChatImage';

afterEach(() => {
  forgetChatParts();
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
  let parts!: ReturnType<typeof useChatParts>, image!: ReturnType<typeof useChatImage>;
  function Panel({ session, book, tip }: { session: string; book: string; tip?: number }) {
    draft = useChatDraft(session, book);
    parts = useChatParts(draft.slot, tip?.toString(), book);
    refs = useChatReferences(session, book, [], parts, tip);
    image = useChatImage(refs.scope, parts);
    return draft.alternatives(false, () => {});
  }
  return {
    render: async (session: string, book = 'a', tip?: number) =>
      act(async () => root.render(<Panel session={session} book={book} tip={tip} />)),
    stop: async () => act(async () => root.unmount()),
    get parts() {
      return parts;
    },
    get image() {
      return image;
    },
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
    await act(async () => pending([first]));
    expect(app.refs.items).toEqual([second]);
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
    vi.fn(async (url: string) => Response.json(url === '/api/auth/logout' ? { ok: true } : { deviceId: 'web', libraryId, generation: 'gen' })),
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
    await act(async () => {
      await api.logout();
    });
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
    expect(app.refs.items).toEqual([]);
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

const snapshot = { url: 'data:image/png;base64,ZW1wdHk=', description: '合成页' };
const reference = { label: '读书摘录', text: '不应写入网站储存的文字' };
const quote = { text: '仅留当前页的选文', cfi: 'synthetic-cfi' };

it('shares unsent images, references and selected text only within this conversation, edition and branch', async () => {
  const app = mount();
  try {
    await app.render('saved');
    await act(async () => {
      app.image.attach(snapshot);
      app.refs.choose([reference]);
      app.parts.update({ quote });
    });
    for (const [session, book, tip] of [
      ['saved', 'b'],
      ['other', 'a'],
      ['saved', 'a', 2],
    ] as const) {
      await app.render(session, book, tip);
      expect(app.parts.value).toEqual({});
    }
    await app.render('saved');
    expect(app.parts.value).toEqual({ image: snapshot.url, references: [reference], quote });
    const serialized = JSON.stringify([localStorage, sessionStorage]);
    for (const text of [snapshot.url, reference.text, quote.text, quote.cfi])
      expect(serialized).not.toContain(text);
  } finally {
    await app.stop();
  }
  const reopened = mount();
  try {
    await reopened.render('saved');
    expect(reopened.image.image).toBe(snapshot.url);
    expect(reopened.refs.items).toEqual([reference]);
    const submitted = reopened.parts;
    await reopened.render('other');
    await reopened.render('saved');
    await act(async () => reopened.image.attach({ ...snapshot, url: 'newer' }));
    await act(async () => submitted.consumed());
    expect(reopened.image.image).toBe('newer');
    await act(async () => reopened.parts.consumed());
    expect(reopened.parts.value).toEqual({});
  } finally {
    await reopened.stop();
  }
});

it('restores a rejected image to the newly created thread without overwriting a follow-up', async () => {
  const app = mount();
  try {
    await app.render('');
    await act(async () => {
      app.image.attach(snapshot);
      app.refs.choose([reference]);
      app.draft.setDraft('模型拒绝的这条');
    });
    const draft = app.draft,
      parts = app.parts;
    await act(async () => {
      draft.clearSubmitted('new');
      parts.consumed();
    });
    await app.render('new');
    await act(async () => {
      expect(draft.restoreRejected('new', parts.restore)).toBe(true);
    });
    expect(app.draft.draft).toBe('模型拒绝的这条');
    expect(app.image.image).toBe(snapshot.url);
    expect(app.refs.items).toEqual([reference]);
    await act(async () => app.draft.setDraft('后来输入'));
    await act(async () => {
      expect(draft.restoreRejected('new', parts.restore)).toBe(false);
    });
    expect(app.draft.draft).toBe('后来输入');
  } finally {
    await app.stop();
  }
});

it('deletion removes all saved branches, rejects delayed writes and leaves a different thread intact', async () => {
  const app = mount();
  try {
    await app.render('keep');
    await act(async () => app.image.attach(snapshot));
    await app.render('delete');
    await act(async () => {
      app.draft.setDraft('待删除');
      app.image.attach(snapshot);
    });
    const old = app.parts;
    await app.render('delete', 'a', 3);
    await act(async () => app.refs.choose([reference]));
    await act(async () => {
      deleteChatDrafts(['delete']);
      old.update({ quote });
      expect(old.restore(app.draft.slot)).toBe(false);
    });
    expect(app.parts.value).toEqual({});
    await app.render('delete');
    expect(app.parts.value).toEqual({});
    expect(app.draft.draft).toBe('');
    await app.render('keep');
    expect(app.image.image).toBe(snapshot.url);
  } finally {
    await app.stop();
  }
});

it('library replacement, expired authentication and login in another tab discard pending images', async () => {
  const app = mount();
  try {
    await app.render('saved');
    for (const clear of [
      () => new ApiError(409, 'library_changed', 'changed'),
      () => new ApiError(401, 'unauthorized', 'expired'),
      () => window.dispatchEvent(new StorageEvent('storage', { key: authChangeKey })),
    ]) {
      await act(async () => app.image.attach(snapshot));
      expect(app.image.image).toBe(snapshot.url);
      const old = app.parts;
      await act(async () => {
        clear();
        old.update({ image: 'late' });
      });
      expect(app.parts.value).toEqual({});
    }
  } finally {
    await app.stop();
  }
});

it('keeps the original and regenerated paths separate even after a later continuation', () => {
  const messages: AiChatMessage[] = [
    { id: 'q', role: 'user', content: 'Q' },
    { id: 'a1', role: 'assistant', content: 'A' },
    { id: 'a2', role: 'assistant', content: 'B', parent: 0 },
    { id: 'b', role: 'user', content: 'follow B' },
    { id: 'a', role: 'user', content: 'follow A', parent: 1 },
  ];
  expect(draftBranch(messages, 1)).toBeUndefined();
  expect(draftBranch(messages, 2)).toBe('a2');
  expect(draftBranch(messages, 3)).toBe('a2');
  expect(draftBranch(messages)).toBeUndefined();
});

it('checks the actual chat route, an explicit override and an unavailable provider before accepting images', () => {
  const config = {
    ai: {
      activeProviderId: 'site',
      scenes: { chat: { id: 'site', model: 'gpt-4' } },
      providers: [{ id: 'site', model: 'my-vision', models: ['gpt-4', 'o3-mini'] }],
    },
  } as CloudServicesConfig;
  expect(imageModelIssue({}, config)).toContain('无法处理图片');
  expect(imageModelIssue({ providerId: 'site', model: 'my-vision' }, config)).toBeUndefined();
  expect(imageModelIssue({ providerId: 'site', model: 'o3-mini' }, config)).toContain('无法处理图片');
  expect(imageModelIssue({ providerId: 'removed' }, config)).toContain('请先选择');
  config.ai.providers[0].enabled = false;
  expect(imageModelIssue({ providerId: 'site', model: 'my-vision' }, config)).toContain('请先选择');
});

it('isolates an image-only draft from a different tab writing to the same conversation', async () => {
  const app = mount();
  try {
    await app.render('saved');
    await act(async () => app.image.attach(snapshot));
    const key = app.draft.slot;
    localStorage.setItem(key, '另一页的文字');
    await act(async () => {
      window.dispatchEvent(new StorageEvent('storage', { key, newValue: '另一页的文字' }));
    });
    expect(app.draft.slot).not.toBe(key);
    await app.render('different');
    await app.render('saved');
    expect(app.draft.draft).toBe('');
    expect(app.image.image).toBe(snapshot.url);
    expect(app.el.textContent).toContain('切换草稿 · 另一页的文字');
    await act(async () => app.el.querySelector('button')!.click());
    expect(app.draft.draft).toBe('另一页的文字');
    expect(app.image.image).toBeUndefined();
    expect(app.el.textContent).toContain('切换草稿 · 附图或引用');
    await act(async () => app.el.querySelector('button')!.click());
    expect(app.image.image).toBe(snapshot.url);
  } finally {
    await app.stop();
  }
});

it('drops private draft parts if the authenticated web identity changes within one library', async () => {
  let deviceId = 'account-a';
  vi.stubGlobal(
    'fetch',
    vi.fn(async (url: string) => Response.json(url === '/api/auth/logout' ? { ok: true } : { libraryId: 'bookcase', generation: 'same', deviceId })),
  );
  await api.me();
  const app = mount();
  try {
    await app.render('saved');
    await act(async () => {
      app.image.attach(snapshot);
      app.refs.choose([reference]);
      app.parts.update({ quote });
    });
    const old = app.parts;
    deviceId = 'account-b';
    await act(async () => {
      await api.me();
      old.update({ image: 'late' });
    });
    expect(app.parts.value).toEqual({});
    deviceId = 'account-a';
    await act(async () => {
      await api.me();
    });
    expect(app.parts.value).toEqual({});
  } finally {
    await app.stop();
    await api.logout();
  }
});
