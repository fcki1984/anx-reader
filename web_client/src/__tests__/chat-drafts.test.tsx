import { act } from 'react';
import { createRoot } from 'react-dom/client';
import { afterEach, expect, it, vi } from 'vitest';
import { api, ApiError, authChangeKey, libraryStorageKey } from '../api/client';
import { draftBranch, forgetChatParts, imageModelIssue, useChatParts } from '../api/chatDraftParts';
import { forgetSessionSettings } from '../api/sessionChoice';
import { deleteChatDrafts, useChatDraft } from '../api/useChatDraft';
import { useChatReferences } from '../components/ChatReferences';
import type { AiChatMessage, CloudServicesConfig } from '../api/types';
import { useChatImage } from '../components/ChatImage';
import { bindCloudState, cloudState, resetCloudState, saveReviewReceiver, saveIssues, snapshotReceiver } from '../api/cloudState';
import { cloudAvailable, reportConnectionLoss, resumeCloud } from '../api/cloudConnection';

afterEach(() => {
  forgetChatParts();
  resetCloudState();
  resumeCloud();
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

it('restores only cloud text and acknowledges only the exact submitted copy', async () => {
  const key = libraryStorageKey('draft.' + JSON.stringify(['ai', 'same', '']));
  localStorage.setItem(key, '过时的浏览器草稿');
  sessionStorage.setItem(key, key + ':old');
  cloudState.setItem(key, '旧稿');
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
    cloudState.setItem(key, '其他页继续写');
    await act(async () => old.clearSubmitted('same'));
    expect(app.draft.draft).toBe('另一个话题');
    await app.render('same');
    expect(app.draft.draft).toBe('其他页继续写');
    expect(localStorage.getItem(key)).toBe('过时的浏览器草稿');
    expect(sessionStorage.getItem(key)).toBe(key + ':old');
  } finally {
    await app.stop();
  }
});

it('a second editor preserves both copies before the cloud notification arrives', async () => {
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
    expect(cloudState.getItem(key)).toBe('甲');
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
    vi.fn(async (url: string) =>
      Response.json(
        url === '/api/auth/logout' ? { ok: true } : { deviceId: 'web', libraryId, generation: 'gen' },
      ),
    ),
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
    expect(cloudState.getItem(app.draft.slot)).toBeNull();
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

it('cleans up only deleted legacy session references', () => {
  const tab = libraryStorageKey('chat.active-tab');
  const legacyBook = JSON.stringify({ id: 'a', bookKey: 'a' });
  cloudState.setItem(libraryStorageKey('chat.last."a"'), 'a');
  cloudState.setItem(tab, legacyBook);
  forgetSessionSettings(['other']);
  expect(cloudState.getItem(tab)).toBe(legacyBook);
  expect(cloudState.getItem(libraryStorageKey('chat.last."a"'))).toBe('a');
  forgetSessionSettings(['a']);
  expect(cloudState.getItem(tab)).toBeNull();
  expect(cloudState.getItem(libraryStorageKey('chat.last."a"'))).toBe('');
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

it('does not need browser storage to restore a cloud draft after switching conversations', async () => {
  const app = mount();
  try {
    await app.render('quota');
    const browserWrite = vi.spyOn(Storage.prototype, 'setItem').mockImplementation(() => {
      throw Error('quota');
    });
    await act(async () => app.draft.setDraft('云库文字'));
    await app.render('other');
    expect(app.draft.draft).toBe('');
    await app.render('quota');
    expect(app.draft.draft).toBe('云库文字');
    expect(cloudState.getItem(app.draft.slot)).toBe('云库文字');
    expect(browserWrite).not.toHaveBeenCalled();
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
    expect(cloudState.keys()).toEqual([]);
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
    const pins = libraryStorageKey('localChatPins.delete');
    const keepPins = libraryStorageKey('localChatPins.keep');
    cloudState.setItem(pins, '["delete-pin"]');
    cloudState.setItem(keepPins, '["keep-pin"]');
    cloudState.setItem(libraryStorageKey('chat.active-tab'), JSON.stringify({ id: 'delete', bookKey: '' }));
    cloudState.setItem(libraryStorageKey('chat.last.""'), 'delete');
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
    expect(cloudState.getItem(pins)).toBeNull();
    expect(cloudState.getItem(keepPins)).toBe('["keep-pin"]');
    expect(cloudState.getItem(libraryStorageKey('chat.active-tab'))).toBeNull();
    expect(cloudState.getItem(libraryStorageKey('chat.last.""'))).toBe('');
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

it('connection loss, library replacement, expired authentication and another login discard pending images', async () => {
  const app = mount();
  try {
    await app.render('saved');
    for (const clear of [
      () => window.dispatchEvent(new Event('anx:cloud-paused')),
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
    cloudState.setItem(key, '另一页的文字');
    await act(async () => {
      window.dispatchEvent(new CustomEvent('anx:cloud-state', { detail: [key] }));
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
    vi.fn(async (url: string) =>
      Response.json(
        url === '/api/auth/logout' ? { ok: true } : { libraryId: 'bookcase', generation: 'same', deviceId },
      ),
    ),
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

it('adopts idle remote edits and does not erase the new cloud draft when an older send completes', async () => {
  const app = mount();
  try {
    await app.render('ongoing');
    const key = app.draft.slot;
    const remote = (text: string) => {
      cloudState.setItem(key, text);
      window.dispatchEvent(new CustomEvent('anx:cloud-state', { detail: [key] }));
    };
    await act(async () => remote('第一稿'));
    const submitted = app.draft;
    await act(async () => remote('另一浏览器续写'));
    await act(async () => submitted.clearSubmitted('ongoing'));
    expect(app.draft.draft).toBe('另一浏览器续写');
    expect(cloudState.getItem(key)).toBe('另一浏览器续写');
    expect(cloudState.keys()).toEqual([key]);
  } finally {
    await app.stop();
  }
});

it('isolates pending pictures if another browser edits a conversation while this editor is closed', async () => {
  const app = mount();
  try {
    await app.render('inactive');
    const key = app.draft.slot;
    await act(async () => app.image.attach(snapshot));
    await act(async () => app.draft.setDraft('给图配的文字'));
    await app.render('elsewhere');
    cloudState.setItem(key, '另一浏览器的新稿');
    await act(async () => {
      window.dispatchEvent(new CustomEvent('anx:cloud-state', { detail: [key] }));
    });
    await app.render('inactive');
    expect(app.draft.slot).not.toBe(key);
    expect(app.draft.draft).toBe('给图配的文字');
    expect(app.image.image).toBe(snapshot.url);
    expect(cloudState.getItem(key)).toBe('另一浏览器的新稿');
    expect(cloudState.getItem(app.draft.slot)).toBe('给图配的文字');
    await act(async () => app.el.querySelector('button')!.click());
    expect(app.draft.draft).toBe('另一浏览器的新稿');
    expect(app.image.image).toBeUndefined();
  } finally {
    await app.stop();
  }
});

it('does not queue text while unavailable or accept acknowledgements from a previous connection', async () => {
  const app = mount();
  try {
    await app.render('interrupted');
    await act(async () => app.draft.setDraft('已保存文字'));
    const submitted = app.draft;
    await act(async () => reportConnectionLoss());
    const set = vi.spyOn(cloudState, 'setItem');
    const remove = vi.spyOn(cloudState, 'removeItem');
    await act(async () => {
      submitted.setDraft('失联后尝试输入');
      submitted.clearSubmitted('interrupted');
    });
    expect(set).not.toHaveBeenCalled();
    expect(remove).not.toHaveBeenCalled();
    resumeCloud();
    cloudState.setItem(submitted.slot, '已保存文字');
    await act(async () => {
      submitted.clearSubmitted('interrupted');
      submitted.setDraft('旧窗口迟到的修改');
    });
    expect(cloudState.getItem(submitted.slot)).toBe('已保存文字');
    expect(cloudState.keys()).toEqual([submitted.slot]);
  } finally {
    await app.stop();
  }
});

it('keeps the original question intact if later typing reaches the cloud before acceptance', async () => {
  const app = mount();
  try {
    await app.render('', 'book');
    await act(async () => app.draft.setDraft('原问题'));
    const sent = app.draft;
    const release = sent.beginSubmission();
    await act(async () => app.draft.setDraft('正在准备下一条'));
    expect(app.draft.slot).not.toBe(sent.slot);
    expect(cloudState.getItem(sent.slot)).toBe('原问题');
    expect(cloudState.getItem(app.draft.slot)).toBe('正在准备下一条');
    release?.();
    await act(async () => sent.clearSubmitted('accepted', true, true));
    expect(cloudState.getItem(sent.slot)).toBeNull();
    await app.render('accepted', 'book');
    expect(app.draft.draft).toBe('正在准备下一条');
    await app.render('', 'book');
    expect(app.draft.draft).toBe('');
  } finally {
    await app.stop();
  }
});

it('applies atomic draft receipts only to their own copy and never issues a second cloud deletion', async () => {
  const identity = { deviceId: 'web', libraryId: 'bookcase', generation: 'gen' };
  vi.stubGlobal('fetch', vi.fn(async (url: string) => Response.json(url === '/api/auth/logout' ? { ok: true } : identity)));
  await api.me();
  const key = 'draft.["ai","thread",""]';
  const suffix = ':5-6-7-8';
  const save = vi.fn(async (updates: import('../api/cloudState').StateEdit[]) =>
    Object.fromEntries(updates.map(({ key, value }) => [key, value])));
  bindCloudState(identity, { [key]: '主稿', [key + suffix]: '  副稿\n第二行  ' }, save);
  const app = mount();
  try {
    await app.render('thread');
    await act(async () => app.el.querySelector('button')!.click());
    expect(app.draft.submittedDraft).toEqual({ key: key + suffix, previous: '  副稿\n第二行  ' });
    const oldRead = snapshotReceiver();
    await act(async () => app.draft.clearSubmitted('thread', true, true));
    await cloudState.flush();
    expect(oldRead({ [key + suffix]: '旧副本' })).toBe(false);
    expect(app.draft.draft).toBe('');
    expect(cloudState.getItem(libraryStorageKey(key) + suffix)).toBeNull();
    expect(cloudState.getItem(libraryStorageKey(key))).toBe('主稿');
    expect(save.mock.calls.flatMap(([updates]) => updates).some((edit) => edit.key === key + suffix)).toBe(false);
    await app.render('other');
    await app.render('thread');
    const before = app.draft;
    await act(async () => app.draft.setDraft('后来输入'));
    await act(async () => before.clearSubmitted('thread', true, true));
    expect(app.draft.draft).toBe('后来输入');
    expect(cloudState.getItem(app.draft.slot)).toBe('后来输入');
  } finally {
    await app.stop();
    resetCloudState();
    await api.logout();
  }
});

it('reloads the server-consumed first draft after losing the acceptance response, without replay or stale deletion', async () => {
  const identity = { deviceId: 'web', libraryId: 'bookcase', generation: 'gen' };
  const key = 'draft.["ai","","book"]';
  const server: Record<string, string> = {};
  const requests: Record<string, unknown>[] = [];
  const save = vi.fn(async (updates: import('../api/cloudState').StateEdit[]) => {
    for (const edit of updates) {
      if (edit.value !== null) server[edit.key] = edit.value;
      else delete server[edit.key];
    }
    return Object.fromEntries(updates.map(({ key, value }) => [key, value]));
  });
  vi.stubGlobal('fetch', vi.fn(async (url: string, init?: RequestInit) => {
    if (url === '/api/auth/me') return Response.json(identity);
    if (url === '/api/auth/logout') return Response.json({ ok: true });
    expect(url).toBe('/api/ai/chat/stream');
    expect(new Headers(init?.headers).get('X-Anx-Tab')).toMatch(/^[a-f0-9]{32}$/);
    const body = JSON.parse(String(init?.body));
    requests.push(body);
    expect(body.submittedDraft).toEqual({ key, previous: '  原稿\n下一行  ' });
    expect(server[key]).toBe(body.submittedDraft.previous);
    delete server[key];
    throw new TypeError('connection lost before first event');
  }));
  await api.me();
  bindCloudState(identity, server, save);
  const app = mount();
  try {
    await app.render('', 'book');
    await act(async () => app.draft.setDraft('  原稿\n下一行  '));
    const sent = app.draft;
    const messages = [{ role: 'user' as const, id: 'm', content: '「选文」\n原稿\n下一行' }];
    await expect(api.streamAiChat({
      sessionId: 'first', sessionWrite: { id: 'first', messages }, submissionId: 'first-submission',
      submittedDraft: sent.submittedDraft, messages,
    }, {})).rejects.toThrow('connection lost');
    expect(cloudAvailable()).toBe(false);
    resetCloudState();
    resumeCloud();
    bindCloudState(identity, server, save);
    await app.render('', 'book');
    expect(app.draft.draft).toBe('');
    await act(async () => app.draft.setDraft('别的浏览器接着写'));
    await act(async () => sent.clearSubmitted('first', true, true));
    await cloudState.flush();
    expect(server[key]).toBe('别的浏览器接着写');
    expect(requests).toHaveLength(1);
    expect(save.mock.calls.flatMap(([updates]) => updates).some((edit) => edit.value === null)).toBe(false);
  } finally {
    await app.stop();
    resetCloudState();
    resumeCloud();
    await api.logout();
  }
});

it('restores a deliberately selected text copy across editor lifetimes and clears that choice after sending', async () => {
  const app = mount();
  const key = libraryStorageKey('draft.' + JSON.stringify(['ai', 'many', '']));
  const choice = libraryStorageKey('draft.' + JSON.stringify(['ai-choice', 'many', '']));
  const suffix = ':5-6-7-8';
  cloudState.setItem(key, '主稿');
  cloudState.setItem(key + suffix, '副稿');
  try {
    await app.render('many');
    await act(async () => app.el.querySelector('button')!.click());
    expect(app.draft.draft).toBe('副稿');
    expect(cloudState.getItem(choice)).toBe(suffix);
    await app.render('other');
    await app.render('many');
    expect(app.draft.draft).toBe('副稿');
    await act(async () => app.draft.clearSubmitted('many'));
    expect(cloudState.getItem(choice)).toBeNull();
    expect(cloudState.getItem(key)).toBe('主稿');
    expect(cloudState.getItem(key + suffix)).toBeNull();
  } finally {
    await app.stop();
  }
});

it('sends only typed text in a cloud draft and isolates the other browser’s version on a live update', async () => {
  const identity = { deviceId: 'web', libraryId: 'bookcase', generation: 'gen' };
  vi.stubGlobal(
    'fetch',
    vi.fn(async (url: string) => Response.json(url === '/api/auth/logout' ? { ok: true } : identity)),
  );
  await api.me();
  const key = 'draft.' + JSON.stringify(['ai', 'handoff', '']);
  const server = new Map<string, string>([[key, '原稿']]);
  const save = vi.fn(async (updates: import('../api/cloudState').StateEdit[]) => {
    for (const edit of updates) {
      expect(server.get(edit.key) ?? null).toBe(edit.previous);
      if (edit.value === null) server.delete(edit.key);
      else server.set(edit.key, edit.value);
    }
    return Object.fromEntries(updates.map(({ key, value }) => [key, value]));
  });
  bindCloudState(identity, Object.fromEntries(server), save);
  const app = mount();
  try {
    await app.render('handoff');
    await act(async () => {
      app.image.attach(snapshot);
      app.parts.update({ quote, references: [reference] });
      await cloudState.flush();
    });
    expect(save).not.toHaveBeenCalled();
    server.set(key, '另一浏览器续写');
    await act(async () => {
      expect(snapshotReceiver()(Object.fromEntries(server), true)).toBe(true);
      await cloudState.flush();
    });
    expect(app.draft.draft).toBe('原稿');
    expect(app.image.image).toBe(snapshot.url);
    const fork = [...server.keys()].find((name) => name.startsWith(key + ':'))!;
    expect(fork).toMatch(/:\d+-\d+-\d+-\d+$/);
    expect(server.get(fork)).toBe('原稿');
    expect(server.get(key)).toBe('另一浏览器续写');
    expect(save).toHaveBeenCalledExactlyOnceWith([{ key: fork, previous: null, value: '原稿' }]);
    await act(async () => {
      app.draft.setDraft('给图配的追问');
      await cloudState.flush();
    });
    expect(server.get(fork)).toBe('给图配的追问');
    const sent = JSON.stringify(save.mock.calls);
    for (const text of [snapshot.url, reference.text, quote.text, quote.cfi])
      expect(sent).not.toContain(text);
  } finally {
    await app.stop();
    resetCloudState();
    await api.logout();
  }
});

it('isolates a rejected stale deletion and adopts the other browser’s edit without another delete', async () => {
  const identity = { deviceId: 'web', libraryId: 'bookcase', generation: 'gen' };
  vi.stubGlobal(
    'fetch',
    vi.fn(async (url: string) => Response.json(url === '/api/auth/logout' ? { ok: true } : identity)),
  );
  await api.me();
  const key = 'draft.' + JSON.stringify(['ai', 'late', '']);
  const save = vi.fn(async () => {
    throw new ApiError(409, 'web_state_changed', '另一窗口已续写');
  });
  bindCloudState(identity, { [key]: '送出的文字' }, save);
  const app = mount();
  try {
    await app.render('late');
    const submitted = app.draft;
    await act(async () => {
      submitted.clearSubmitted('late');
      await expect(cloudState.flush()).rejects.toThrow('未确认保存');
    });
    expect(save).toHaveBeenCalledExactlyOnceWith([{ key, previous: '送出的文字', value: null }]);
    expect(cloudAvailable()).toBe(true);
    expect(saveIssues()).toMatchObject([{ key, value: null, reason: 'conflict' }]);
    await act(async () => saveReviewReceiver(saveIssues()[0])!('另一窗口已续写', false));
    await act(async () => {
      submitted.clearSubmitted('late');
      await cloudState.flush();
    });
    expect(app.draft.draft).toBe('另一窗口已续写');
    expect(save).toHaveBeenCalledTimes(1);
  } finally {
    await app.stop();
    resetCloudState();
    resumeCloud();
    await api.logout();
  }
});

it('consumes only the submitted picture when a remote edit moves it to a new draft slot in flight', async () => {
  const app = mount();
  try {
    await app.render('move');
    await act(async () => {
      app.image.attach(snapshot);
      app.draft.setDraft('随图发出');
    });
    const submitted = app.draft,
      attachment = app.parts;
    await act(async () => {
      cloudState.setItem(submitted.slot, '另一浏览器继续写');
      window.dispatchEvent(new CustomEvent('anx:cloud-state', { detail: [submitted.slot] }));
    });
    expect(app.draft.slot).not.toBe(submitted.slot);
    expect(app.image.image).toBe(snapshot.url);
    await act(async () => {
      attachment.consumed();
      submitted.clearSubmitted('move');
    });
    expect(app.image.image).toBeUndefined();
    expect(cloudState.getItem(submitted.slot)).toBe('另一浏览器继续写');
    await act(async () => {
      expect(submitted.restoreRejected('move', attachment.restore)).toBe(true);
    });
    expect(app.draft.draft).toBe('随图发出');
    expect(app.image.image).toBe(snapshot.url);
    expect(cloudState.getItem(submitted.slot)).toBe('另一浏览器继续写');
    await act(async () => {
      app.parts.consumed();
      app.draft.clearSubmitted('move');
    });
    await app.render('other');
    await app.render('move');
    expect(app.draft.draft).toBe('另一浏览器继续写');
    expect(app.image.image).toBeUndefined();
  } finally {
    await app.stop();
  }
});

it('unblocks a separately preserved draft if a remote deletion is followed by new writing', async () => {
  const app = mount();
  try {
    await app.render('replaced');
    await act(async () => app.draft.setDraft('这边的文字'));
    const key = app.draft.slot;
    await act(async () => {
      cloudState.removeItem(key);
      window.dispatchEvent(new CustomEvent('anx:cloud-state', { detail: [key] }));
    });
    expect(app.draft.stale).toBe(true);
    await act(async () => {
      cloudState.setItem(key, '另一浏览器的新稿');
      window.dispatchEvent(new CustomEvent('anx:cloud-state', { detail: [key] }));
    });
    expect(app.draft.stale).toBe(false);
    expect(app.draft.slot).not.toBe(key);
    expect(app.draft.draft).toBe('这边的文字');
    expect(cloudState.getItem(key)).toBe('另一浏览器的新稿');
  } finally {
    await app.stop();
  }
});

it.each([true, false])('discarding an unsaved draft never revives it under a pending image, editor open %s', async (open) => {
  const identity = { deviceId: 'web', libraryId: 'bookcase', generation: 'gen' };
  vi.stubGlobal('fetch', vi.fn(async (url: string) => Response.json(url === '/api/auth/logout' ? { ok: true } : identity)));
  await api.me();
  const key = 'draft.["ai","rejected",""]';
  const save = vi.fn(async () => { throw new ApiError(413, 'request_failed', '拒绝'); });
  bindCloudState(identity, { [key]: '旧文字' }, save);
  const app = mount();
  try {
    await app.render('rejected');
    await act(async () => {
      app.image.attach(snapshot);
      app.draft.setDraft('本页将丢弃的未保存文字');
      await expect(cloudState.flush()).rejects.toThrow('未确认保存');
    });
    if (!open) await app.render('elsewhere');
    await act(async () => saveReviewReceiver(saveIssues()[0])!('另一窗口的文字', false));
    if (!open) await app.render('rejected');
    await cloudState.flush();
    expect(app.draft.draft).toBe('');
    expect(app.image.image).toBe(snapshot.url);
    expect(app.el.textContent).toContain('切换草稿 · 另一窗口的文字');
    expect(cloudState.getItem(libraryStorageKey(key))).toBe('另一窗口的文字');
    expect(save).toHaveBeenCalledTimes(1);
  } finally {
    await app.stop();
    resetCloudState();
    await api.logout();
  }
});
