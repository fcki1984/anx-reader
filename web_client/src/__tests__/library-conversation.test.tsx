import { resetCloudState } from '../api/cloudState';
import React, { act } from 'react';
import { createRoot } from 'react-dom/client';
import { QueryClient, QueryClientProvider } from '@tanstack/react-query';
import { afterEach, expect, it, vi } from 'vitest';
import {
  api,
  ApiError,
  bookCoverUrl,
  bookFileUrl,
  comicPageUrl,
  libraryChangeEvent,
  libraryStorageKey,
  libraryUrl,
} from '../api/client';
import type { AiSession, CloudBook, CloudServicesConfig } from '../api/types';
import { rememberChat, resumeChat } from '../api/sessionChoice';
import { compressBranch } from '../api/context';
import { InBookAiPanel } from '../reader/InBookAiPanel';

const cloud = {
  ai: {
    activeProviderId: 'site',
    providers: [{ id: 'site', name: 'test', model: 'chat', protocol: 'openai', baseUrl: 'https://unused.invalid' }],
  },
} as CloudServicesConfig;

const first: AiSession = {
  id: 'saved',
  bookKey: 'a',
  updatedAtMs: 1,
  title: 'Earlier',
  revision: 42,
  scope: 'whole_book',
  messages: [
    { role: 'user', id: 'x', content: 'Where?' },
    { role: 'assistant', id: 'y', content: 'On the hill.' },
  ],
  contextSummary: { throughId: 'y', text: 'They went up the hill.' },
};
const newer: AiSession = { ...first, id: 'recent', updatedAtMs: 2, title: 'Later', messages: [] };

afterEach(() => {
  resetCloudState();
  vi.restoreAllMocks();
  vi.unstubAllGlobals();
});

it('scopes the remembered chat, keeps a deliberate new conversation and never follows a deleted chat', () => {
  const sessions = [first, newer, { ...newer, id: 'old', archived: true, updatedAtMs: 5 }];
  expect(resumeChat('a', sessions)?.id).toBe('recent');
  rememberChat('a', 'saved');
  expect(resumeChat('a', sessions)?.id).toBe('saved');
  expect(resumeChat('b', sessions)).toBeUndefined();
  expect(resumeChat('a', [newer])).toBeUndefined();
  rememberChat('a', '');
  expect(resumeChat('a', sessions)).toBeUndefined();
});

it('reopens a selected book thread and keeps old messages while sending a shorter prompt', async () => {
  vi.stubGlobal('IS_REACT_ACT_ENVIRONMENT', true);
  Object.defineProperty(Element.prototype, 'scrollIntoView', { value: vi.fn(), configurable: true });
  rememberChat('a', 'saved');
  vi.spyOn(api, 'listAiSessions').mockResolvedValue({ sessions: [newer, first] });
  vi.spyOn(api, 'getServicesConfig').mockResolvedValue(cloud);
  vi.spyOn(api, 'listReadingData').mockResolvedValue({ kind: 'roles', items: [] });
  const save = vi.spyOn(api, 'upsertAiSession').mockResolvedValue({ ok: true, seq: 43, session: first });
  const stream = vi.spyOn(api, 'streamAiChat').mockResolvedValue(undefined);
  const target = document.createElement('div');
  const root = createRoot(target);
  const client = new QueryClient({ defaultOptions: { queries: { retry: false } } });
  const panel = (
    <QueryClientProvider client={client}>
      <InBookAiPanel
        bookKey="a"
        bookTitle="A"
        chapterTitle="Chapter One"
        currentCfi="cfi"
        getChapterText={async () => ''}
        onJumpToLocator={() => {}}
        onClose={() => {}}
      />
    </QueryClientProvider>
  );
  try {
    await act(async () => root.render(panel));
    const input = target.querySelector('textarea')!;
    for (let i = 0; i < 30 && input.disabled; i++)
      await act(async () => {
        await new Promise((resolve) => setTimeout(resolve, 10));
      });
    expect(input.disabled).toBe(false);
    expect(target.textContent).toContain('On the hill.');
    await act(async () => {
      Object.getOwnPropertyDescriptor(HTMLTextAreaElement.prototype, 'value')!.set!.call(input, 'Then?');
      input.dispatchEvent(new Event('input', { bubbles: true }));
    });
    await act(async () => {
      target.querySelector('form')!.dispatchEvent(new Event('submit', { bubbles: true, cancelable: true }));
    });
    expect(save.mock.calls[0][0]).toBe('saved');
    expect(save.mock.calls[0][1].revision).toBe(42);
    const turn = stream.mock.calls[0][0];
    expect(turn.revision).toBe(43);
    expect(turn.persistMessages).toHaveLength(3);
    expect(turn.messages.map((m) => m.content)).toEqual([
      '上文摘要\nThey went up the hill.\n\n当前问题\nThen?',
    ]);
    const choose = target.querySelector<HTMLSelectElement>('select[aria-label="本书对话"]')!;
    await act(async () => {
      choose.value = '';
      choose.dispatchEvent(new Event('change', { bubbles: true }));
    });
    expect(resumeChat('a', [newer, first])).toBeUndefined();
    expect(target.textContent).not.toContain('On the hill.');
  } finally {
    await act(async () => root.unmount());
    client.clear();
    Reflect.deleteProperty(Element.prototype, 'scrollIntoView');
  }
});

it('pins the authenticated library and separates local preferences across restores', async () => {
  let generation = 'A';
  const fetcher = vi.fn(
    async (url: string) => Response.json(url === '/api/auth/logout' ? { ok: true } : { deviceId: 'web', libraryId: 'same', generation }),
  );
  vi.stubGlobal('fetch', fetcher);
  await api.me();
  const scope = libraryStorageKey('style');
  generation = 'B';
  await expect(api.me()).rejects.toMatchObject({ status: 409 });
  expect(libraryStorageKey('style')).toBe(scope);
  await api.logout();
  await api.me();
  expect(libraryStorageKey('style')).not.toBe(scope);
  await api.logout();
});

it('binds media and events to the tab and distinguishes a chat conflict from a different library', async () => {
  const request = vi.fn(async (url: string) => Response.json(url === '/api/auth/logout' ? { ok: true } : { deviceId: 'web', libraryId: 'library-A', generation: 'backup-1' }));
  vi.stubGlobal('fetch', request);
  const changed = vi.fn();
  window.addEventListener(libraryChangeEvent, changed);
  try {
    await api.me();
    const book = { bookKey: 'id/a', filePath: 'a.epub', coverSha256: 'cover' } as CloudBook;
    for (const url of [
      bookCoverUrl(book),
      bookFileUrl(book),
      comicPageUrl('id/a', 1),
      libraryUrl('/api/events'),
    ]) {
      const params = new URL(url, 'https://reader.test').searchParams;
      expect(params.get('libraryId')).toBe('library-A');
      expect(params.get('generation')).toBe('backup-1');
    }
    expect(new URL(bookCoverUrl(book), 'https://reader.test').searchParams.get('v')).toBe('cover');
    for (const error of ['conversation_changed', 'library_changed']) {
      request.mockResolvedValueOnce(Response.json({ error }, { status: 409 }));
      const failure = await api
        .streamAiChat({ messages: [{ role: 'user', content: 'hi' }] }, {})
        .catch((e) => e);
      expect(failure).toBeInstanceOf(ApiError);
      expect(failure).toMatchObject({ status: 409, code: error });
      expect(changed).toHaveBeenCalledTimes(error === 'library_changed' ? 1 : 0);
    }
  } finally {
    window.removeEventListener(libraryChangeEvent, changed);
    await api.logout();
  }
});

it('selecting a branch keeps all records on disk but hides sibling replies, images and tools from the request', async () => {
  vi.stubGlobal('IS_REACT_ACT_ENVIRONMENT', true);
  Object.defineProperty(Element.prototype, 'scrollIntoView', { value: vi.fn(), configurable: true });
  const first: AiSession = {
    id: 'saved',
    bookKey: 'a',
    title: 'Branches',
    revision: 42,
    leaves: [2, 3],
    messages: [
      {
        role: 'user',
        id: 'question',
        content: 'Where?',
        images: [{ sessionId: 'saved', revision: 42, position: 0, part: 0 }],
      },
      { role: 'assistant', id: 'hidden', content: 'private-tool', internal: true },
      {
        role: 'assistant',
        id: 'left',
        content: 'left answer',
        usage: { inputTokens: 40, cacheReadTokens: 30, outputTokens: 4 },
      },
      { role: 'assistant', id: 'right', content: 'right answer', parent: 0 },
    ],
    contextSummary: { throughId: 'right', text: 'private summary' },
  };
  rememberChat('a', 'saved');
  vi.spyOn(api, 'listAiSessions').mockResolvedValue({ sessions: [newer, first] });
  vi.spyOn(api, 'getServicesConfig').mockResolvedValue(cloud);
  vi.spyOn(api, 'listReadingData').mockResolvedValue({ kind: 'roles', items: [] });
  const save = vi.spyOn(api, 'upsertAiSession').mockResolvedValue({ ok: true, seq: 43, session: first });
  const stream = vi.spyOn(api, 'streamAiChat').mockResolvedValue(undefined);
  const target = document.createElement('div');
  const root = createRoot(target);
  const client = new QueryClient({ defaultOptions: { queries: { retry: false } } });
  const panel = (
    <QueryClientProvider client={client}>
      <InBookAiPanel
        bookKey="a"
        bookTitle="A"
        chapterTitle="Chapter One"
        currentCfi="cfi"
        getChapterText={async () => ''}
        onJumpToLocator={() => {}}
        onClose={() => {}}
      />
    </QueryClientProvider>
  );
  try {
    await act(async () => root.render(panel));
    const input = target.querySelector('textarea')!;
    for (let i = 0; i < 30 && input.disabled; i++)
      await act(async () => {
        await new Promise((resolve) => setTimeout(resolve, 10));
      });
    const picker = target.querySelector<HTMLSelectElement>('[aria-label="对话分支"]')!;
    expect(picker.value).toBe('3');
    await act(async () => {
      picker.value = '2';
      picker.dispatchEvent(new Event('change', { bubbles: true }));
    });
    expect(target.querySelector('img')?.src).toContain('sessionId=saved&revision=42&position=0');
    expect(target.querySelector('details[aria-label="模型用量"]')?.textContent).toContain('75.0%');
    expect(target.textContent).not.toContain('private-tool');
    expect(target.textContent).not.toContain('private summary');
    await act(async () => {
      Object.getOwnPropertyDescriptor(HTMLTextAreaElement.prototype, 'value')!.set!.call(input, 'Then?');
      input.dispatchEvent(new Event('input', { bubbles: true }));
    });
    await act(async () => {
      target.querySelector('form')!.dispatchEvent(new Event('submit', { bubbles: true, cancelable: true }));
    });
    expect(save.mock.calls[0][1]).toMatchObject({ revision: 42, activeTip: 2 });
    const write = save.mock.calls[1][1];
    expect(write.continueFrom).toBe(2);
    expect(write.messages).toHaveLength(5);
    expect(stream.mock.calls[0][0].messages).toEqual([
      { role: 'user', content: 'Where?' },
      { role: 'assistant', content: 'left answer' },
      { role: 'user', content: 'Then?' },
    ]);
  } finally {
    await act(async () => root.unmount());
    client.clear();
    Reflect.deleteProperty(Element.prototype, 'scrollIntoView');
  }
});

it('keeps the branch and the exact revision until the compression is saved', async () => {
  const session: AiSession = {
    ...first,
    messages: [...first.messages, { id: 'z', role: 'assistant', content: 'Other', parent: 0 }],
  };
  const summarize = vi
    .spyOn(api, 'compressAiContext')
    .mockResolvedValue({ ok: true, throughId: 'y', summary: 'Earlier answer' });
  const write = vi.spyOn(api, 'upsertAiSession').mockRejectedValue(new Error('stale'));
  const model = { providerId: 'second', model: 'chosen' };
  await expect(compressBranch(session, 1, model)).rejects.toThrow('stale');
  expect(summarize).toHaveBeenCalledWith('saved', 42, 1, undefined, model);
  expect(write).toHaveBeenCalledWith('saved', {
    ...session,
    contextSummary: { throughId: 'y', text: 'Earlier answer' },
  });
  expect(write).toHaveBeenCalledTimes(1);
  expect(session.contextSummary?.text).toBe('They went up the hill.');
});
