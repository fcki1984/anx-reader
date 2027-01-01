import { act } from 'react';
import { createRoot } from 'react-dom/client';
import { MemoryRouter } from 'react-router-dom';
import { QueryClient, QueryClientProvider } from '@tanstack/react-query';
import { afterEach, expect, it, vi } from 'vitest';
import { api } from '../api/client';
import type { AiSession, ChatSelection } from '../api/types';
import { chatMatches, chatParams, jumpToHit } from '../components/conversationSearch';
import { discussionMatches, overlaps } from '../reader/passageDiscussions';
import { EpubSelectionMenu } from '../reader/EpubSelectionMenu';
import { PdfSelectionMenu } from '../reader/PdfSelectionMenu';

const cfi = (start: number, end: number, spine = 2) => `epubcfi(/6/${spine}[id^,x]!/4/2,/1:${start},/1:${end})`;
const selection: ChatSelection = { bookKey: 'book', fileSha256: 'sha', text: 'repeat', locator: cfi(5, 11), chapter: '1' };
const session: AiSession = {
  id: 's', bookKey: 'book', activeTip: 5, leaves: [4, 5], messages: [
    { id: 'q', role: 'user', content: 'first question', selection },
    { id: 'hidden', role: 'assistant', content: '2026', internal: true },
    { id: 'old', role: 'assistant', content: '🍎**2026** and 2026' },
    { id: 'q2', role: 'user', content: 'next question', selections: [{ ...selection, locator: cfi(40, 46) }] },
    { id: 'a2', role: 'assistant', content: '2026' },
    { id: 'new', role: 'assistant', content: '2026', parent: 0 },
  ],
};

afterEach(() => {
  vi.restoreAllMocks();
  vi.unstubAllGlobals();
});

it('locates both numeric occurrences, hidden envelopes, sibling versions and formatted text offsets', () => {
  const rows = [...chatMatches(session, '2026')];
  expect(rows.map(m => m.target.messageId)).toEqual(['old', 'old', 'a2', 'new']);
  expect(rows.map(m => m.label)).toEqual(['第 1 轮 · 回答 v1', '第 1 轮 · 回答 v1', '第 2 轮 · 回答 v1', '第 1 轮 · 回答 v2']);
  expect(chatParams(session, rows[1].target).toString())
    .toBe('session=s&message=old&answer=old&hitStart=15&hitEnd=19');
  const current = document.createElement('div');
  current.innerHTML = '<div data-chat-row="old"><div data-chat-content>🍎<b>2026</b> and 2026</div></div>';
  const jump = vi.fn();
  jumpToHit({ jump, content: { current } } as unknown as Parameters<typeof jumpToHit>[0], session.messages, rows[1].target);
  expect(jump).toHaveBeenCalledWith('old', '2026', 11);
  expect([...chatMatches(session, '**')]).toHaveLength(2);
});

const question = {
  sessionId: 's', messageId: 'q', turn: 1, version: 1, snippet: 'first question',
  locators: [selection.locator],
  answers: [{answerId:'old', version:1, locators:[]}, {answerId:'new', version:2, locators:[cfi(40,46)]}],
};
it('groups overlapping sources by question and offers only answers using the other passage', () => {
  const find = (locator: string, text = '在天愿作比翼鸟，在地愿为连理枝') =>
    discussionMatches([question], [{ locator, text }]).flatMap(q=>q.answers.map(a=>a.answerId));
  expect(find(cfi(8, 18))).toEqual(['old','new']);
  expect(find(cfi(42, 45))).toEqual(['new']);
  expect(find(cfi(42, 43), '一')).toEqual([]);
  expect(find(cfi(9, 15), '，。另外一句')).toEqual([]);
  expect(find(cfi(10, 15))).toEqual([]);
  expect(find(cfi(11, 40))).toEqual([]);
  expect(find(cfi(5, 11, 4))).toEqual([]);
  expect(discussionMatches([question], [cfi(6, 8), cfi(7, 9), cfi(40, 44)]
    .map(locator=>({locator,text:'原文相交'})))).toHaveLength(1);
  expect(find('epubcfi(/6/2)')).toEqual([]);
  expect(find('epubcfi(/6/2!/4/2,/1:11,/1:5)')).toEqual([]);
  expect(find('epubcfi(/6/2!/4,/2/1:7,/4/1:3)')).toEqual(['old','new']);
});

it('requires identical anchored ranges for single glyphs, excluding accidental overlap and punctuation', () => {
  expect(overlaps(cfi(4, 5), '渡')!(cfi(4, 5))).toBe(true);
  expect(overlaps(cfi(4, 5), '渡')!(cfi(4, 5, 4))).toBe(false);
  expect(overlaps(cfi(4, 5), '渡')!(cfi(3, 5))).toBe(false);
  expect(overlaps(cfi(4, 5), '。')!(cfi(4, 5))).toBe(false);
  expect(overlaps(cfi(4, 6), '𠀀')!(cfi(4, 6))).toBe(true);
  const pdf = 'pdf-sel:v1:p=2&s=4&e=5';
  expect(overlaps(pdf, '渡')!(pdf)).toBe(true);
  expect(overlaps(pdf, '渡')!('pdf-sel:v1:p=2&s=4&e=6')).toBe(false);
  const box = 'pdf-rect:v1:p=3&r=0,0,0.3,0.2';
  expect(overlaps(box, '渡')!(box)).toBe(true);
  expect(overlaps(box, '渡')!('pdf-rect:v1:p=3&r=0,0,0.4,0.2')).toBe(false);
});

it('matches only a unique complete quotation in the native PDF text layer on the recorded page', () => {
  const find = (nativePage: string, page = 2, start = 6) => discussionMatches(
    [{...question, locators:[{page,text:'白 露为霜'}]}],
    [{nativePage, locator:'pdf-sel:v1:p=2&s=' + start + '&e=' + (start + 3), text:'露为霜'}]);
  expect(find('蒹葭苍苍，白露\n为霜。')).toHaveLength(1);
  expect(find('蒹葭苍苍，白露为霜。白露为霜')).toHaveLength(0);
  expect(find('蒹葭苍苍，白露为霜。', 3)).toHaveLength(0);
  expect(find('蒹葭苍苍，白露为霜。', 2, 1)).toHaveLength(0);
});

it('intersects PDF selections by their offsets or OCR geometry, never just the page', () => {
  const text = overlaps('pdf-sel:v1:p=2&s=4&ep=3&e=5')!;
  expect(text('pdf-sel:v1:p=3&s=4&e=7')).toBe(true);
  expect(text('pdf-sel:v1:p=2&s=1&e=4')).toBe(false);
  expect(text('pdf-sel:v1:p=3&s=5&e=9')).toBe(false);
  expect(text('pdf-page:2')).toBe(false);
  const rect = overlaps('pdf-rect:v1:p=3&r=0,0,0.3,0.2')!;
  expect(rect('pdf-rect:v1:p=3&r=0.1,0.1,0.5,0.8')).toBe(true);
  expect(rect('pdf-rect:v1:p=3&r=0.3,0,0.5,0.2')).toBe(false);
  expect(rect('pdf-rect:v1:p=3&r=0,0.199,0.3,0.4')).toBe(false);
  expect(rect('pdf-rect:v1:p=3&r=0.1,0.02,0.2,0.06')).toBe(true);
  const clipped = overlaps('pdf-sel:v1:p=2&s=4&ep=3&e=5', '第一页甲乙，。丙')!;
  expect(clipped('pdf-sel:v1:p=3&s=2&e=5')).toBe(false);
  expect(clipped('pdf-sel:v1:p=3&s=0&e=5')).toBe(true);
  expect(rect('pdf-rect:v1:p=4&r=0,0,0.3,0.2')).toBe(false);
});

it.each(['epub', 'pdf'])('opens archived discussions from the %s menu using only stable identifiers', async format => {
  vi.stubGlobal('IS_REACT_ACT_ENVIRONMENT', true);
  const pdf = format === 'pdf';
  const stored = pdf ? 'pdf-sel:v1:p=2&s=5&e=11' : selection.locator;
  const list = vi.spyOn(api, 'listAiSessions');
  const fetch = vi.fn(async () => Response.json({
    questions: [{...question, locators:[stored], archived:true}],
  }));
  vi.stubGlobal('fetch', fetch);
  const shared = {
    bookKey: 'book', fileSha256: 'sha', backRef: null,
    marks: { markType: 'underline' as const, color: '143556', values: {}, error: '', rememberColor: vi.fn(), setMarkType: vi.fn() },
    close: vi.fn(), mark: vi.fn(), ask: vi.fn(), thought: vi.fn(), share: vi.fn(), stage: vi.fn(),
  };
  const host = document.createElement('div');
  const root = createRoot(host);
  const client = new QueryClient();
  const proto = HTMLDialogElement.prototype;
  const before = { showModal: proto.showModal, close: proto.close };
  proto.showModal = proto.close = vi.fn();
  try {
    await act(async () => root.render(<MemoryRouter><QueryClientProvider client={client}>
      {pdf
        ? <PdfSelectionMenu {...shared} allowCopy={false} narrate={vi.fn()}
            selection={{ text: 'different', cfi: 'pdf-sel:v1:p=2&s=4&e=8', pageNumber: 2, x: 30, y: 30 }} />
        : <EpubSelectionMenu {...shared} bridge={null} rules={async () => []}
            original={{ text: 'different', cfi: cfi(4, 8), left: 0, right: 1, top: 0.1, bottom: 0.2 }} />}
    </QueryClientProvider></MemoryRouter>));
    expect(list).not.toHaveBeenCalled();
    const related = () => [...host.querySelectorAll('button')].find(b => b.textContent === '相关讨论 1');
    for (let i = 0; i < 30 && !related(); i++)
      await act(async () => { await new Promise(resolve => setTimeout(resolve, 10)); });
    expect(fetch).toHaveBeenCalledWith('/api/ai/passage-discussions?bookKey=book&fileSha256=sha', expect.anything());
    await act(async () => related()!.click());
    expect(shared.ask).not.toHaveBeenCalled();
    expect(list).not.toHaveBeenCalled();
    expect(host.querySelector('dialog')?.textContent).toContain('已归档');
    expect([...host.querySelectorAll('a')].map(a => a.getAttribute('href'))).toEqual([
      '/ai?session=s&message=q&answer=old', '/ai?session=s&message=q&answer=new',
    ]);
    await act(async () => {
      client.setQueryData(['aiSessions','passageDiscussions','book','sha',undefined], {questions:[]});
      await new Promise(resolve=>setTimeout(resolve,10));
    });
    expect(host.textContent).not.toContain('相关讨论');
    await act(async () => {
      // A stale server or proxy can return a successful but unrelated payload.
      client.setQueryData(['aiSessions','passageDiscussions','book','sha',undefined], {sessions:[]});
      await new Promise(resolve=>setTimeout(resolve,10));
    });
    expect(host.textContent).not.toContain('相关讨论');
  } finally {
    await act(async () => root.unmount());
    client.clear();
    Object.assign(proto, before);
  }
});
