import React, { act } from 'react';
import { createRoot } from 'react-dom/client';
import { expect, it, vi, afterEach } from 'vitest';
import { replaceNodes, type DisplayRule } from '../reader/replaceNodes';
import { threadRows, branchOf } from '../api/threads';
import { readingOutbox } from '../api/readingOutbox';
import type { CloudNote } from '../api/types';
import { TocPanel } from '../pages/ReaderPage';
import { api } from '../api/client';
import { selectionPreview } from '../api/selectionSource';
import { CitationPreview, canOpenCitation } from '../components/CitationPreview';

afterEach(() => {
  vi.useRealTimers();
  vi.restoreAllMocks();
  vi.unstubAllGlobals();
  localStorage.clear();
});
const rule: DisplayRule = {
  find: 'old.',
  book: null,
  translation: false,
  replacement: 'longer',
  regex: false,
};

it('tracks original UTF-16 boundaries through multiple rules including surrogate pairs', () => {
  expect(
    replaceNodes(
      ['nothing', '😀old. old.'],
      [rule, { ...rule, regex: true, find: '(long)er', replacement: '$1$$' }],
    ),
  ).toEqual([
    [
      1,
      '😀long$ long$',
      [
        [2, 6, 2, 8, 7, 11, 9, 15],
        [2, 8, 2, 7, 9, 15, 8, 13],
      ],
    ],
  ]);
  expect(replaceNodes(['old! old.'], [rule])[0][1]).toBe('old! longer');
  expect(() => replaceNodes(['old.'], [{ ...rule, regex: true, replacement: '$9' }])).toThrow();
});

it('keeps children with their floor and selects only descendants on the exact anchor and edition', () => {
  const make = (key: string, replyTo?: string) =>
    ({
      thoughtId: key,
      replyTo,
      noteKey: key,
      isThought: true,
      cfi: 'same',
      bookKey: 'a',
      serverSeq: 1,
    }) as CloudNote;
  const rows = [make('a'), make('b'), make('c', 'a'), make('d', 'c'), make('e', 'missing')];
  expect(threadRows(rows).map((r) => [r.note.noteKey, r.child, r.floor])).toEqual([
    ['a', false, 1],
    ['c', true, 1],
    ['d', true, 1],
    ['b', false, 2],
    ['e', false, 3],
  ]);
  expect(
    branchOf('a', [...rows, { ...make('f', 'a'), bookKey: 'b' }, { ...make('g', 'a'), cfi: 'other' }]),
  ).toEqual({ c: 1, d: 1 });
  expect(branchOf('c', rows)).toEqual({ d: 1 });
  expect(threadRows([make('x', 'y'), make('y', 'x')])).toHaveLength(2);
});

it('limits undo to the originating live session, then waits for a real delete receipt', async () => {
  vi.useFakeTimers();
  const send = vi.fn().mockResolvedValue({ ok: true, noteKey: 'a', seq: 13 });
  const make = () => readingOutbox(() => 'test:notes', send);
  const original = make();
  const mutation = { kind: 'delete' as const, key: 'a', base: 12, body: { branch: {} } };
  const cancel = expect(original.save(mutation)).rejects.toThrow('已取消');
  await vi.advanceTimersByTimeAsync(9999);
  expect(make().pending()).toEqual([]);
  expect(send).not.toHaveBeenCalled();
  original.discard(original.pending()[0].id);
  await cancel;
  await vi.advanceTimersByTimeAsync(1000);
  expect(send).not.toHaveBeenCalled();
  const write = original.save(mutation);
  await vi.advanceTimersByTimeAsync(10010);
  await write;
  expect(send).toHaveBeenCalledTimes(1);
  expect(original.pending()).toEqual([]);
});

it('navigates a three-level TOC with empty group links and same-file anchors', async () => {
  vi.stubGlobal('IS_REACT_ACT_ENVIRONMENT', true);
  const target = document.createElement('div'),
    root = createRoot(target);
  const jump = vi.fn();
  const toc = [
    {
      label: '卷',
      level: 0,
      href: '',
      subitems: [{ label: '章', level: 1, href: 'a#c', subitems: [{ label: '节', level: 2, href: 'a#s' }] }],
    },
  ];
  await act(async () =>
    root.render(
      <TocPanel
        toc={toc}
        currentHref="a#s"
        bookmarks={[]}
        onClose={() => {}}
        onJumpCfi={() => {}}
        onJumpHref={jump}
      />,
    ),
  );
  const click = (label: string) =>
    act(async () => {
      Array.from(target.querySelectorAll('button'))
        .find((b) => b.textContent === label)!
        .click();
    });
  try {
    expect(target.querySelectorAll('[aria-current]')).toHaveLength(1);
    expect(target.querySelector('[aria-current]')?.textContent).toBe('节');
    await click('卷');
    expect(target.textContent).not.toContain('节');
    expect(jump).not.toHaveBeenCalled();
    await click('卷');
    await click('节');
    expect(jump).toHaveBeenCalledWith('a#s');
  } finally {
    await act(async () => root.unmount());
  }
});
it('does not navigate non-book or external evidence', () => {
  const c = {
    bookKey: 'book',
    chapter: '',
    bookTitle: '',
    excerpt: '',
    index: 1,
    locator: 'volume/1.xhtml#s',
  };
  expect(canOpenCitation(c)).toBe(true);
  for (const locator of ['pdf-sel:v1:p=3&s=5&e=8', 'pdf-sel:v1:p=1&s=10&ep=2&e=4',
    'pdf-rect:v1:p=2&r=0.1000,0.2000,0.3000,0.5000']) {
    expect(canOpenCitation({ ...c, locator })).toBe(true);
  }
  for (const locator of [
    'pdf-sel:v1:p=3&s=9&e=8', 'pdf-sel:v1:p=3&s=5&e=8&other=yes',
    'pdf-rect:v1:p=2&r=0.1000,0.2000,1.3000,0.5000',
    '', 'https://example.test', '//example.test', 'anx-note:item', 'txt:section:3',
    ' https://example.test', 'http\ns://example.test', '\\\\example.test',
  ]) {
    expect(canOpenCitation({ ...c, locator })).toBe(false);
  }
});

it('expands only the selected source to the full quote and correct edition', () => {
  const citation = { index: 1, bookKey: 'book', bookTitle: '合成书', chapter: '',
    locator: 'pdf-sel:v1:p=3&s=5&e=605', excerpt: '摘要' };
  const selection = { bookKey: 'book', fileSha256: 'edition', chapter: '第 3 页',
    locator: citation.locator, text: '长文'.repeat(300) };
  const answer = { id: 'a', role: 'assistant' as const, content: '回答' };
  const question = { id: 'q', role: 'user' as const, content: '看看这段', selection };
  expect(selectionPreview(citation, answer, question)).toEqual({
    citation: { ...citation, chapter: selection.chapter, excerpt: selection.text }, sha: 'edition',
  });
  for (const other of [{ index: 2 }, { locator: 'another' }, { bookKey: 'different' }])
    expect(selectionPreview({ ...citation, ...other }, answer, question)).toBeUndefined();
});

it('separates a stopped partial reply from a complete response', async () => {
  const events =
    'event: started\ndata: {"requestId":"req1"}\n\nevent: stopped\ndata: {"text":"partial","revision":4,"interruption":"stopped"}\n\n';
  vi.stubGlobal('fetch', vi.fn().mockResolvedValue(new Response(events)));
  const onStarted = vi.fn(),
    onDone = vi.fn();
  await api.streamAiChat({ messages: [] }, { onStarted, onDone });
  expect(onStarted).toHaveBeenCalledWith('req1');
  expect(onDone).toHaveBeenCalledWith(
    expect.objectContaining({ text: 'partial', revision: 4, interruption: 'stopped' }),
  );
});

it('checks the edition before offering to move and waits for an explicit click', async () => {
  vi.stubGlobal('IS_REACT_ACT_ENVIRONMENT', true);
  const proto = HTMLDialogElement.prototype;
  const original = Object.getOwnPropertyDescriptors(proto);
  Object.defineProperties(proto, {
    showModal: { configurable: true, value: vi.fn() },
    close: { configurable: true, value: vi.fn() },
  });
  const host = document.createElement('div');
  const root = createRoot(host);
  const c = {
    index: 1,
    bookKey: 'ed',
    bookTitle: 'title',
    chapter: 'chapter',
    locator: '',
    excerpt: '',
    nativeRef: { sessionId: 's', revision: 3, position: 1, number: 1 },
  };
  const result = { ...c, excerpt: 'resolved evidence', locator: 'epubcfi(/6/2)' };
  vi.spyOn(api, 'resolveCitation').mockResolvedValue(result);
  const move = vi.fn(),
    close = vi.fn();
  const ui = (book: string) => (
    <CitationPreview currentBook={book} citation={c} onContinue={move} onClose={close} />
  );
  try {
    await act(async () => root.render(ui('other')));
    expect(host.textContent).toContain('resolved evidence');
    expect(host.textContent).not.toContain('从这里继续读');
    await act(async () => root.render(ui('ed')));
    expect(move).not.toHaveBeenCalled();
    const jump = [...host.querySelectorAll('button')].find((btn) => btn.textContent === '从这里继续读')!;
    await act(async () => jump.click());
    expect(move).toHaveBeenCalledWith(result);
    expect(close).toHaveBeenCalledOnce();
  } finally {
    await act(async () => root.unmount());
    for (const k of ['showModal', 'close'] as const) {
      if (original[k]) Object.defineProperty(proto, k, original[k]);
      else Reflect.deleteProperty(proto, k);
    }
  }
});

it('requires a standalone @AI and renders GFM without loading remote content', async () => {
  vi.stubGlobal('IS_REACT_ACT_ENVIRONMENT', true);
  const { invitesAi } = await import('../reader/ThoughtThreadPanel');
  const { ReadingMarkdown } = await import('../components/ReadingMarkdown');
  expect(invitesAi('@AI 为什么')).toBe(true);
  expect(invitesAi('我想问 @ai，为什么')).toBe(true);
  for (const text of ['a@ai.org', '@airport', '@ai_x', '@ai.com', '这个词'])
    expect(invitesAi(text)).toBe(false);
  const host = document.createElement('div');
  const root = createRoot(host);
  await act(async () =>
    root.render(
      <ReadingMarkdown
        text={
          '# 标题\n\n**观点**\n\n|概念|\n|---|\n|读书|\n\n![illustration](https://example.test/a.png) <img src=x> [link](javascript:alert(1))'
        }
      />,
    ),
  );
  expect(host.querySelector('h1')?.textContent).toBe('标题');
  expect(host.querySelector('strong')?.textContent).toBe('观点');
  expect(host.querySelector('td')?.textContent).toBe('读书');
  expect(host.querySelector('img,script,a')).toBeNull();
  await act(async () => root.unmount());
});
