import { act } from 'react';
import { createRoot } from 'react-dom/client';
import { QueryClient, QueryClientProvider, useQuery } from '@tanstack/react-query';
import { afterEach, beforeEach, expect, it, vi } from 'vitest';
import { api } from '../api/client';
import { endCloudVisit, resumeCloud } from '../api/cloudConnection';
import { resetCloudState } from '../api/cloudState';
import type { CloudNote, ToolReceipt } from '../api/types';
import { ReadingSyncStatus } from '../components/ReadingSyncStatus';
import { ThoughtThreadPanel } from '../reader/ThoughtThreadPanel';
import { exportNotesAsJson, exportNotesAsCsv, exportNotesAsMarkdown } from '../utils/notesExport';

const edition = 'a'.repeat(64);
const rootPost = {
  bookKey: 'book',
  noteKey: 'root',
  cfi: 'anchor',
  chapter: '合成章节',
  content: '选段',
  readerNote: '第一楼',
  thoughtId: 'original',
  type: 'thought:v1:me:original',
  isThought: true,
  isAiThought: false,
  serverSeq: 1,
  updateTimeIso: '2026-01-01',
} as CloudNote;
const steps: ToolReceipt[] = [
  {
    name: 'search_book',
    status: 'success',
    returned: 1,
    details: [{ kind: 'passage', bookTitle: '合成书', chapter: '沿河', excerpt: '仅供展开的片段' }],
  },
  {
    name: 'search_notes',
    status: 'success',
    returned: 1,
    details: [{ kind: 'reply', excerpt: '旧的讨论内容' }],
  },
];

let qc: QueryClient;
let el: HTMLElement;
let root: ReturnType<typeof createRoot>;
let records: CloudNote[];
let controller: ReadableStreamDefaultController<Uint8Array>;
let sent: Record<string, unknown>[];
let stops: string[];
let writes: number;
const encoder = new TextEncoder();
const button = (text: string) =>
  Array.from(el.querySelectorAll('button')).find((b) => b.textContent === text);
const details = () => el.querySelector<HTMLDetailsElement>('details[aria-label="工具过程"]');
const panel = () => el.querySelector<HTMLElement>('[data-live-reply]');
const refresh = async () => {
  await act(async () => {
    await qc.invalidateQueries({ queryKey: ['bookNotes', 'book'] });
    await new Promise((resolve) => setTimeout(resolve, 5));
  });
};
const packet = (event: string, value: Record<string, unknown>) => {
  const bytes = encoder.encode('event: ' + event + '\ndata: ' + JSON.stringify(value) + '\n\n');
  // Exercise the real SSE decoder, including split UTF-8 characters and lines.
  for (let i = 0; i < bytes.length; i += 5) controller.enqueue(bytes.slice(i, i + 5));
};

function Discussion() {
  const notes = useQuery({ queryKey: ['bookNotes', 'book'], queryFn: () => api.listBookNotes('book') });
  const noop = async () => {};
  return (
    <ThoughtThreadPanel
      bookKey="book"
      version="v1"
      fileSha256={edition}
      initialReplyTo="original"
      anchorCfi="anchor"
      anchorQuote="选段"
      chapterTitle="合成章节"
      notes={notes.data?.notes ?? []}
      onClose={noop}
      onJumpToCfi={noop}
      onDeleteThought={noop}
      onUpdateThought={noop}
      onResolveConflict={noop}
    />
  );
}
async function mount(key: string) {
  await act(async () =>
    root.render(
      <QueryClientProvider client={qc}>
        <ReadingSyncStatus reading>
          <Discussion key={key} />
        </ReadingSyncStatus>
      </QueryClientProvider>,
    ),
  );
  await refresh();
}

beforeEach(async () => {
  vi.stubGlobal('IS_REACT_ACT_ENVIRONMENT', true);
  el = document.createElement('main');
  document.body.append(el);
  root = createRoot(el);
  qc = new QueryClient({ defaultOptions: { queries: { retry: false, staleTime: Infinity } } });
  records = [rootPost];
  writes = 0;
  stops = [];
  sent = [];
  vi.stubGlobal(
    'fetch',
    vi.fn(async (url: string, init: RequestInit) => {
      if (url === '/api/auth/me')
        return Response.json({ deviceId: 'web', libraryId: 'stream-ui', generation: '1' });
      if (url === '/api/services/config') return Response.json({ ai: { providers: [] } });
      if (url === '/api/books/book/notes') {
        if (init.method === 'GET')
          return Response.json({ notes: records, latestSeq: Math.max(...records.map((n) => n.serverSeq)) });
        writes++;
        const body = JSON.parse(String(init.body));
        const note = {
          ...rootPost,
          serverSeq: 2,
          noteKey: 'mine',
          thoughtId: body.clientThoughtId,
          readerNote: body.readerNote,
          replyTo: body.replyTo,
          updateTimeIso: '2026-01-02',
        };
        records = [...records, note];
        return Response.json(note);
      }
      if (url === '/api/ai/chat/stream') {
        sent.push(JSON.parse(String(init.body)));
        return new Response(
          new ReadableStream({
            start(c) {
              controller = c;
            },
          }),
        );
      }
      if (url === '/api/ai/chat/stop') {
        stops.push(JSON.parse(String(init.body)).requestId);
        return Response.json({ ok: true });
      }
      throw Error('Unexpected request ' + url);
    }),
  );
  await api.me();
  await mount('start');
});
afterEach(async () => {
  await act(async () => root.unmount());
  el.remove();
  qc.clear();
  vi.restoreAllMocks();
  vi.unstubAllGlobals();
  resetCloudState();
  resumeCloud();
  endCloudVisit();
  localStorage.clear();
});
async function submit(tools = false) {
  const input = el.querySelector<HTMLTextAreaElement>('[data-testid=thought-input]')!;
  await act(async () => {
    Object.getOwnPropertyDescriptor(HTMLTextAreaElement.prototype, 'value')!.set!.call(input, '@AI 请讨论');
    input.dispatchEvent(new Event('input', { bubbles: true }));
  });
  if (tools)
    for (const name of ['搜索笔记', '书内搜索'])
      await act(async () => el.querySelector<HTMLInputElement>('input[aria-label="' + name + '"]')!.click());
  await act(async () => {
    input.form!.dispatchEvent(new Event('submit', { bubbles: true, cancelable: true }));
  });
  await refresh();
  expect(sent).toHaveLength(1);
  expect(sent[0]).toMatchObject({
    bookKey: 'book',
    fileSha256: edition,
    scope: 'thought',
    searchBook: tools,
    searchNotes: tools,
    thought: { cfi: 'anchor' },
    messages: [{ role: 'user', content: '@AI 请讨论' }],
  });
  expect(sent[0]).not.toHaveProperty('discussionGrant');
  expect(sent[0]).not.toHaveProperty('replyGrant');
  await act(async () => packet('started', { requestId: 'request-1' }));
  expect(panel()?.textContent).toContain('1-2 · AI 伴读');
  expect(panel()?.querySelector('button[title="删除"]')).toBeNull();
}
function save(text: string, interruption?: CloudNote['interruption'], toolSteps?: ToolReceipt[]) {
  const answer = {
    ...rootPost,
    noteKey: 'saved',
    serverSeq: 3,
    thoughtId: 'ai-id',
    isAiThought: true,
    replyTo: records[1].thoughtId,
    readerNote: text,
    updateTimeIso: '2026-01-03',
    interruption,
    toolSteps,
  };
  records = [...records, answer];
  return answer;
}
async function complete(answer: CloudNote) {
  await act(async () => {
    packet(answer.interruption ? 'stopped' : 'done', {
      text: answer.readerNote,
      interruption: answer.interruption,
      thoughtReply: answer,
    });
    controller.close();
    await new Promise((resolve) => setTimeout(resolve, 5));
  });
  await refresh();
}

it.each([false, true])(
  'renders before the final packet without a false tool row, enabled=%s',
  async (enabled) => {
    await submit(enabled);
    await act(async () => packet('delta', { text: '第一段' }));
    expect(panel()?.textContent).toContain('第一段');
    expect(details()).toBeNull();
    expect(records).toHaveLength(2);
    await act(async () => packet('delta', { text: '第二段' }));
    expect(panel()?.textContent).toContain('第一段第二段');
    await complete(save('第一段第二段'));
    expect(el.querySelectorAll('[data-thread-note]')).toHaveLength(3);
    expect(panel()).toBeNull();
    expect(el.textContent?.match(/第一段第二段/g)).toHaveLength(1);
    expect(button('停止生成')).toBeUndefined();
    expect(writes).toBe(1);
  },
);

it('keeps the disclosure open through calls, deltas and stop, then reopens once with a collapsed receipt', async () => {
  await submit(true);
  await act(async () => packet('toolSteps', { steps: [{ name: 'search_book', status: 'pending' }] }));
  expect(details()?.open).toBe(false);
  expect(details()?.textContent).toContain('正在查正文');
  await act(async () => details()!.querySelector('summary')!.click());
  await act(async () =>
    packet('toolSteps', { steps: [steps[0], { name: 'search_notes', status: 'pending' }] }),
  );
  expect(details()?.open).toBe(true);
  expect(details()?.textContent).toContain('正在查笔记');
  await act(async () => {
    packet('toolSteps', { steps });
    packet('delta', { text: '可见的回复' });
  });
  expect(details()?.open).toBe(true);
  expect(details()?.textContent).toContain('已查正文和笔记 · 2 次');
  expect(details()?.textContent).toContain('仅供展开的片段');
  expect(details()?.textContent).toContain('旧的讨论内容');
  expect(details()?.textContent).not.toContain('可见的回复');
  await act(async () => button('停止生成')!.click());
  expect(stops).toEqual(['request-1']);
  expect(button('正在停止…')?.disabled).toBe(true);
  expect(panel()?.textContent).toContain('可见的回复');
  const answer = save('可见的回复', 'stopped', steps);
  await complete(answer);
  expect(details()?.open).toBe(true);
  expect(el.textContent).toContain('已停止生成');
  expect(panel()).toBeNull();
  await mount('reopen');
  expect(details()?.open).toBe(false);
  expect(el.textContent?.match(/可见的回复/g)).toHaveLength(1);
  expect(el.textContent).toContain('已停止生成');
  expect(writes).toBe(1);
  // The notes page also copies the Markdown output to the clipboard.
  for (const data of [
    exportNotesAsJson([answer], new Map()),
    exportNotesAsMarkdown([answer], new Map()),
    exportNotesAsMarkdown([answer], new Map(), true, true),
    exportNotesAsCsv([answer], new Map()),
  ]) {
    expect(data).toContain('可见的回复');
    expect(data).not.toMatch(/仅供展开的片段|旧的讨论内容|toolSteps|interruption/);
  }
});

it('deduplicates an earlier cloud refresh and marks an interrupted reply on reopen', async () => {
  await submit();
  await act(async () => packet('delta', { text: '只收到这一句' }));
  const answer = save('只收到这一句', 'interrupted');
  await refresh();
  expect(panel()).toBeNull();
  expect(el.textContent?.match(/只收到这一句/g)).toHaveLength(1);
  await complete(answer);
  await mount('reopen');
  expect(el.textContent).toContain('回复中断，已保留部分内容');
  expect(el.textContent?.match(/只收到这一句/g)).toHaveLength(1);
});

it.each([true, false])(
  'does not resurrect a deleted reply on late receipt, saw earlier snapshot=%s',
  async (seen) => {
    await submit();
    await act(async () => packet('delta', { text: '已删的回复' }));
    const answer = save('已删的回复');
    if (seen) await refresh();
    records = [{ ...rootPost, serverSeq: 4 }, records[1]];
    await refresh();
    await complete(answer);
    expect(panel()).toBeNull();
    expect(el.textContent).not.toContain('已删的回复');
    expect(el.querySelectorAll('[data-thread-note]')).toHaveLength(2);
    expect(writes).toBe(1);
  },
);

it.each(['edited', 'deleted'])(
  'removes a preview when its parent is %s and never writes a stale reply',
  async (change) => {
    await submit();
    await act(async () => packet('delta', { text: '过时文字' }));
    records =
      change === 'deleted' ? [rootPost] : [rootPost, { ...records[1], serverSeq: 3, readerNote: '新问题' }];
    await refresh();
    expect(panel()).toBeNull();
    expect(el.textContent).not.toContain('过时文字');
    await act(async () => {
      packet('error', { message: '该想法已变动，未插入过时回复。' });
      controller.close();
    });
    expect(el.textContent).toContain('该想法已变动');
    expect(writes).toBe(1);
    expect(records.some((n) => n.isAiThought)).toBe(false);
  },
);

it('keeps an unconfirmed partial during an SSE disconnect only until the server row arrives', async () => {
  await submit();
  await act(async () => {
    packet('delta', { text: '仍在接收' });
    controller.close();
  });
  expect(panel()?.textContent).toContain('仍在接收');
  expect(panel()?.textContent).toContain('保存待确认');
  expect(button('停止生成')).toBeUndefined();
  save('仍在接收，已经完成');
  await refresh();
  expect(panel()).toBeNull();
  expect(el.textContent?.match(/仍在接收/g)).toHaveLength(1);
  expect(writes).toBe(1);
});

it('shows tool failure without creating an empty AI note or losing the question', async () => {
  await submit(true);
  await act(async () => {
    packet('toolSteps', { steps: [steps[0], { name: 'search_notes', status: 'failed' }] });
    packet('error', { message: '工具调用失败，未生成完整回复。请检查工具设置后重试。' });
    controller.close();
  });
  expect(panel()).toBeNull();
  expect(el.textContent).toContain('@AI 请讨论');
  expect(el.textContent).toContain('工具调用失败');
  expect(details()?.textContent).toContain('1 次失败');
  expect(details()?.open).toBe(false);
  expect(records).toHaveLength(2);
  expect(el.querySelectorAll('[data-thread-note]')).toHaveLength(2);
  expect(writes).toBe(1);
});

it('stopping before text neither creates a blank reply nor marks the question interrupted', async () => {
  await submit();
  await act(async () => button('停止生成')!.click());
  await act(async () => {
    packet('stopped', { text: '', interruption: 'stopped' });
    controller.close();
  });
  expect(panel()).toBeNull();
  expect(el.textContent).toContain('已停止，尚未生成回复正文。');
  expect(records).toHaveLength(2);
  expect(records[1].interruption).toBeUndefined();
  expect(stops).toEqual(['request-1']);
});

it('ignores a late SSE result after changing cloud visit, including note-cache receipts', async () => {
  await submit();
  const confirm = vi.fn();
  window.addEventListener('anx:note-receipt', confirm);
  try {
    await act(async () => {
      endCloudVisit();
      const saved = save('旧云库的回答');
      packet('delta', { text: saved.readerNote });
      packet('done', { text: saved.readerNote, thoughtReply: saved });
      controller.close();
    });
    expect(confirm).not.toHaveBeenCalled();
    expect(el.textContent).not.toContain('旧云库的回答');
    expect(panel()).toBeNull();
    expect(button('停止生成')).toBeUndefined();
  } finally {
    window.removeEventListener('anx:note-receipt', confirm);
  }
});
