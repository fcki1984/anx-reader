import { act } from 'react';
import { createRoot } from 'react-dom/client';
import { QueryClient, QueryClientProvider, useQuery } from '@tanstack/react-query';
import { afterEach, beforeEach, expect, it, vi } from 'vitest';
import { api, libraryStorageKey } from '../api/client';
import { memoryDefaults, saveMemorySettings } from '../api/personalMemory';
import { endCloudVisit, resumeCloud } from '../api/cloudConnection';
import { cloudState, resetCloudState } from '../api/cloudState';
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
const progress: ToolReceipt = { name: 'assistant_progress', status: 'success', text: '我再对照一条批注。' };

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
      if (url.startsWith('/api/ai/turns')) return Response.json({ turns: [] });
      if (url === '/api/books/book/notes') {
        if (init.method === 'GET')
          return Response.json({ notes: records, latestSeq: Math.max(...records.map((n) => n.serverSeq)) });
        throw Error('A separate thought write is not atomic');
      }
      if (url === '/api/ai/chat/stream') {
        const payload = JSON.parse(String(init.body));
        sent.push(payload);
        const body = payload.thoughtWrite;
        if (body) {
        writes++;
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
        }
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
  await act(async () => packet('started', { requestId: 'request-1', submissionId: sent[0].submissionId, thoughtNote: records[1] }));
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

it('reclassifies streamed text on a real SSE reset and retains public progress in the thread but outside the answer', async () => {
  await submit(true);
  const timeline = [steps[0], progress, steps[1]];
  await act(async () => {
    packet('toolSteps', { steps: [steps[0]] });
    packet('delta', { text: progress.text });
  });
  expect(panel()?.textContent).toContain(progress.text);
  expect(panel()?.querySelector('[data-assistant-progress]')).toBeNull();
  await act(async () => details()!.querySelector('summary')!.click());
  await act(async () => {
    packet('toolSteps', { resetText: true, steps: [steps[0], progress, { ...steps[1], status: 'pending' }] });
  });
  expect(panel()?.textContent?.split(progress.text!)).toHaveLength(2);
  expect(panel()?.querySelector('[data-assistant-progress]')?.textContent).toBe(progress.text);
  expect(panel()?.textContent).toContain('正在查笔记…');
  await act(async () => {
    packet('toolSteps', { steps: timeline });
    packet('delta', { text: '最后的判断。' });
  });
  const groups = panel()!.querySelectorAll<HTMLDetailsElement>('details[aria-label="工具过程"]');
  expect(groups).toHaveLength(2);
  expect(groups[0].open).toBe(true);
  expect(groups[1].open).toBe(false);
  expect(groups[0].nextElementSibling?.textContent).toBe(progress.text);
  expect(groups[1].nextElementSibling?.textContent).toBe('最后的判断。');
  const answer = save('最后的判断。', undefined, timeline);
  await complete(answer);
  expect(details()?.open).toBe(true);
  await mount('progress-history');
  expect(el.querySelectorAll('[data-assistant-progress]')).toHaveLength(1);
  expect(el.querySelectorAll('details[aria-label="工具过程"]')).toHaveLength(2);
  expect(el.textContent?.split('最后的判断。')).toHaveLength(2);
  expect(exportNotesAsJson([answer], new Map())).not.toContain(progress.text);
  expect(exportNotesAsMarkdown([answer], new Map())).not.toContain(progress.text);
});

it.each(['error', 'stopped'])('retains a successful call and public update after %s with no final text', async (event) => {
  await submit(true);
  await act(async () => {
    packet('delta', { text: progress.text });
    packet('toolSteps', { resetText: true, steps: [progress, steps[0]] });
    packet(event, event === 'error'
      ? { code: 'model_empty', message: '模型未返回正文。' }
      : { interruption: 'stopped', text: '' });
    controller.close();
  });
  expect(panel()).toBeNull();
  expect(el.querySelectorAll('[data-assistant-progress]')).toHaveLength(1);
  expect(details()?.textContent).toContain('已查正文 · 1 次');
  expect(el.textContent).toContain(event === 'error' ? '模型未返回正文。' : '已停止，尚未生成回复正文。');
  expect(records).toHaveLength(2);
});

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

it.each([
  ['failed', true], ['stopped', true], ['failed', false], ['stopped', false],
] as const)('hands the preview to the %s snapshot exactly once, received reset=%s', async (status, receivedReset) => {
  await submit(true);
  const toolSteps = [progress, ...steps];
  await act(async () => {
    packet('delta', { text: progress.text });
    if (receivedReset) packet('toolSteps', { resetText: true, steps: toolSteps });
    controller.close();
  });
  expect(panel()?.textContent).toContain('保存待确认');
  expect(panel()?.textContent?.split(progress.text!)).toHaveLength(2);
  const post = records[1];
  const turn = {
    submissionId: String(sent[0].submissionId), requestId: 'request-1', status,
    operationId: (sent[0].thought as { operationId: string }).operationId,
    bookKey: 'book', thoughtId: post.thoughtId!, cfi: post.cfi, toolSteps, text: '断线后又收到一段',
    seq: 3, updatedAtMs: 2, unread: false, canStop: false,
  };
  vi.spyOn(api, 'listAiTurns').mockResolvedValue({ turns: [turn] });
  await act(async () => {
    await qc.invalidateQueries({ queryKey: ['aiTurns'] });
    await new Promise(resolve => setTimeout(resolve, 10));
  });
  expect(panel()).toBeNull();
  expect(el.textContent).not.toContain('保存待确认');
  expect(el.textContent?.split(progress.text!)).toHaveLength(2);
  expect(el.textContent?.match(/断线后又收到一段/g)).toHaveLength(1);
  expect(el.querySelector('[data-thread-note="mine"]')?.textContent).toContain('重新回答');
  expect(records).toHaveLength(2);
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

it('uses the local error and tool steps only while the matching thought receipt is hidden', async () => {
  await submit(true);
  const error = { stage: 'tool', code: 'tool_denied', message: '该工具未获得授权。', traceId: 'trace-1' };
  const toolSteps = [{ name: 'search_book', status: 'failed' as const, code: error.code }];
  const turn = {
    submissionId: String(sent[0].submissionId), requestId: 'request-1', status: 'failed' as const,
    operationId: (sent[0].thought as { operationId: string }).operationId,
    bookKey: 'book', thoughtId: records[1].thoughtId!, cfi: 'anchor',
    seq: 2, updatedAtMs: 1, unread: false, canStop: false, error, toolSteps,
  };
  vi.spyOn(api, 'listAiTurns').mockResolvedValue({ turns: [turn] });
  await act(async () => {
    packet('toolSteps', { steps: toolSteps });
    packet('error', { message: error.message });
    controller.close();
    await qc.invalidateQueries({ queryKey: ['aiTurns'] });
  });
  await refresh();
  const question = () => el.querySelector('[data-thread-note="mine"]');
  const fallback = () => el.querySelector('form p[role="status"]');
  const count = () => el.querySelectorAll('details[aria-label="工具过程"]').length;
  expect(question()?.textContent).toContain(error.message);
  expect(question()?.textContent).toContain('重新回答');
  expect(fallback()).toBeNull();
  expect(count()).toBe(1);
  await act(async () => button('收起 1 条回复')!.click());
  expect(question()).toBeNull();
  expect(fallback()?.textContent).toBe(error.message);
  expect(count()).toBe(1);
  await act(async () => button('展开 1 条回复')!.click());
  expect(question()?.textContent).toContain('排查编号 trace-1');
  expect(fallback()).toBeNull();
  expect(count()).toBe(1);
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

it('restores a running floor on reopen, then shows the saved error and retries the same floor', async () => {
  await submit(true);
  const post = records[1];
  const operationId = (sent[0].thought as { operationId: string }).operationId;
  const turn = {
    submissionId: String(sent[0].submissionId), operationId, requestId: 'request-1',
    seq: 2, updatedAtMs: 1, unread: false, canStop: true, status: 'running' as const,
    bookKey: 'book', thoughtId: post.thoughtId!, cfi: post.cfi, text: '另一设备已接收', toolSteps: steps,
  };
  const lookup = vi.spyOn(api, 'listAiTurns').mockResolvedValue({ turns: [turn] });
  await mount('re-open');
  expect(stops).toEqual([]);
  expect(panel()?.textContent).toContain('另一设备已接收');
  expect(details()?.textContent).toContain('已查正文和笔记');
  expect(sent).toHaveLength(1);
  lookup.mockResolvedValue({ turns: [{ ...turn, text: '', status: 'failed', canStop: false, retryToolNames: ['search_book'],
    error: { code: 'agent_401', stage: 'agent', message: '请检查凭据。' }, canRetryReadOnly: true }] });
  await act(async () => {
    packet('error', { message: '请检查凭据。' });
    controller.close();
    await qc.invalidateQueries({ queryKey: ['aiTurns'] });
    await new Promise(resolve => setTimeout(resolve, 10));
  });
  const row = el.querySelector('[data-thread-note="mine"]')!;
  expect(row.textContent).toContain('检索子代理 · 请检查凭据。');
  expect(row.textContent).toContain('重查失败项');
  expect(panel()).toBeNull();
  const input = el.querySelector<HTMLTextAreaElement>('[data-testid=thought-input]')!;
  await act(async () => {
    Object.getOwnPropertyDescriptor(HTMLTextAreaElement.prototype, 'value')!.set!.call(input, '@AI 下一份草稿');
    input.dispatchEvent(new Event('input', { bubbles: true }));
  });
  const notes = () => el.querySelector<HTMLInputElement>('[aria-label="搜索笔记"]')!;
  await act(async () => notes().click());
  const ask = vi.spyOn(window, 'confirm').mockReturnValueOnce(false).mockReturnValue(true);
  await act(async () => button('重查失败项')!.click());
  expect(ask.mock.calls[0][0]).toContain('仅本次允许使用书内搜索');
  expect(ask.mock.calls[0][0]).not.toContain('搜索笔记');
  expect(sent).toHaveLength(1);
  await act(async () => button('重查失败项')!.click());
  expect(sent).toHaveLength(2);
  expect(sent[1]).toMatchObject({
    retryReadOnlyOf: turn.submissionId, thought: { operationId },
    searchBook: true, searchNotes: false, useSkills: false,
    messages: [{ role: 'user', content: '@AI 请讨论' }],
  });
  expect(sent[1].submissionId).not.toBe(turn.submissionId);
  expect(sent[1].thoughtWrite).toBeUndefined();
  expect(writes).toBe(1);
  await act(async () => {
    packet('started', { requestId: 'request-2', submissionId: sent[1].submissionId, thoughtNote: post });
    packet('stopped', { text: '', interruption: 'stopped' });
    controller.close();
  });
  expect(input.value).toBe('@AI 下一份草稿');
  expect(notes().checked).toBe(true);
});

it('does not reauthorize a disabled query when retrying a previous @AI floor', async () => {
  await submit(true);
  const turn = {
    submissionId: String(sent[0].submissionId), requestId: 'request-1', status: 'failed' as const,
    operationId: (sent[0].thought as { operationId: string }).operationId,
    bookKey: 'book', thoughtId: records[1].thoughtId!, cfi: 'anchor',
    seq: 2, updatedAtMs: 1, unread: false, canStop: false, canRetryReadOnly: true,
    toolSteps: [{ name: 'search_notes', status: 'failed' as const }],
  };
  vi.spyOn(api, 'listAiTurns').mockResolvedValue({ turns: [turn] });
  await act(async () => {
    packet('error', { message: '本次检索失败。' });
    controller.close();
  });
  cloudState.setItem(libraryStorageKey('tool-defaults-v1'), JSON.stringify({ search_notes: false }));
  await mount('revoked-retry');
  const ask = vi.spyOn(window, 'confirm').mockReturnValue(true);
  await act(async () => button('重查失败项')!.click());
  expect(ask).not.toHaveBeenCalled();
  expect(el.textContent).toContain('工具已在云库禁用');
  expect(sent).toHaveLength(1);
});

it('loads a new question from a sibling tab before its first reply is saved', async () => {
  const post = { ...rootPost, serverSeq: 2, noteKey: 'sibling', thoughtId: 'other', readerNote: '@AI 另一楼' };
  const turn = {
    submissionId: 'first', requestId: 'first-request', seq: 2, updatedAtMs: 1,
    unread: false, canStop: true, status: 'running' as const,
    bookKey: 'book', thoughtId: post.thoughtId, cfi: post.cfi, text: '另一标签收到的进度',
  };
  records = [...records, post];
  vi.spyOn(api, 'listAiTurns').mockResolvedValue({ turns: [turn] });
  // Only the ai-turns event reaches the same device. There is no note
  // sync event and no remount to force the parent question to load.
  await act(async () => {
    await qc.invalidateQueries({ queryKey: ['aiTurns'] });
    await new Promise(resolve => setTimeout(resolve, 10));
  });
  await act(async () => { await new Promise(resolve => setTimeout(resolve, 10)); });
  expect(el.querySelector('[data-thread-note="sibling"]')?.textContent).toContain('@AI 另一楼');
  expect(panel()?.textContent).toContain(turn.text);
  expect(sent).toHaveLength(0);
});

it('restores two running questions at one passage and stops only the selected floor', async () => {
  records.push({ ...rootPost, serverSeq: 2, noteKey: 'second', thoughtId: 'other', readerNote: '@AI 另一楼' });
  const first = {
    submissionId: 'first', requestId: 'first-request', seq: 2, updatedAtMs: 1,
    unread: false, canStop: true, status: 'running' as const,
    bookKey: 'book', thoughtId: rootPost.thoughtId!, cfi: rootPost.cfi, text: '第一处进度',
  };
  const second = { ...first, thoughtId: 'other', text: '另一处进度', submissionId: 'next', requestId: 'other-request' };
  const lookup = vi.spyOn(api, 'listAiTurns').mockResolvedValue({ turns: [first, second] });
  await mount('both');
  expect(el.querySelectorAll('[data-live-reply]')).toHaveLength(2);
  const target = el.querySelector('[data-thread-note="stream:second"]')!;
  expect(target.textContent).toContain('另一处进度');
  await act(async () => target.querySelector<HTMLButtonElement>('button')!.click());
  expect(stops).toEqual(['other-request']);
  lookup.mockResolvedValue({ turns: [first, { ...second, status: 'interrupted', canStop: false }] });
  await mount('restart');
  expect(el.querySelectorAll('[data-live-reply]')).toHaveLength(1);
  expect(panel()?.textContent).toContain('第一处进度');
  expect(el.querySelector('[data-thread-note="second"]')?.textContent).toContain('中断前的部分回复');
  expect(el.textContent?.match(/另一处进度/g)).toHaveLength(1);
  expect(sent).toHaveLength(0);
});

it.each(['skipped', 'failed'] as const)('asks again only by consent, keeping the completed answer with a %s tool', async status => {
  await submit();
  const post = records[1];
  const operationId = (sent[0].thought as { operationId: string }).operationId;
  const text = status === 'failed' ? '模型给出的原答案' : '我无法访问网页。';
  const original = save(text, undefined, [{ name: 'search_web', status }]);
  await complete(original);
  const turn = {
    submissionId: String(sent[0].submissionId), operationId, requestId: 'original-ask',
    seq: 2, updatedAtMs: 1, unread: false, canStop: false, status: 'done' as const,
    bookKey: 'book', thoughtId: post.thoughtId!, cfi: post.cfi, messageId: original.thoughtId,
  };
  const lookup = vi.spyOn(api, 'listAiTurns').mockResolvedValue({ turns: [turn] });
  await mount('old-reply');
  expect(sent).toHaveLength(1);
  expect(button('重新回答')).toBeUndefined();
  expect(button('重查失败项')).toBeUndefined();
  const confirm = vi.spyOn(window, 'confirm').mockReturnValueOnce(false).mockReturnValue(true);
  await act(async () => button('再问一次')!.click());
  expect(confirm.mock.calls[0][0]).toContain('保留原回复，再次请求 AI 服务');
  expect(sent).toHaveLength(1);
  const again = button('再问一次')!;
  await act(async () => { again.click(); again.click(); });
  expect(sent).toHaveLength(2);
  expect(sent[1]).toMatchObject({
    thought: { operationId, cfi: 'anchor', askAgainOf: turn.submissionId },
    messages: sent[0].messages,
  });
  expect(sent[1].thoughtWrite).toBeUndefined();
  expect(sent[1].retryReadOnlyOf).toBeUndefined();
  expect(sent[1].submissionId).not.toBe(turn.submissionId);
  expect(writes).toBe(1);
  await act(async () => packet('started', {
    requestId: 'next-ask', submissionId: sent[1].submissionId, thoughtNote: post,
  }));
  const answer = Object.assign(save('新增答复'), {
    noteKey: 'second', serverSeq: 4, thoughtId: 'second-id', updateTimeIso: '2026-01-04',
  });
  lookup.mockResolvedValue({ turns: [turn, { ...turn, requestId: 'next-ask',
    messageId: answer.thoughtId, updatedAtMs: 2, submissionId: String(sent[1].submissionId) }] });
  await complete(answer);
  await mount('reopened');
  expect(button('再问一次')).toBeUndefined();
  expect(el.textContent).toContain(text);
  expect(el.textContent).toContain('新增答复');
  expect(sent).toHaveLength(2);
});

it('keeps the original failed query after a blocked retry until a new reply arrives', async () => {
  await submit(true);
  const post = records[1];
  const operationId = (sent[0].thought as { operationId: string }).operationId;
  const original = save('原答复', undefined, [{ name: 'search_book', status: 'failed' }]);
  await complete(original);
  const first = {
    submissionId: String(sent[0].submissionId), operationId, requestId: 'original-ask',
    seq: 2, updatedAtMs: 1, unread: false, canStop: false, status: 'done' as const,
    bookKey: 'book', thoughtId: post.thoughtId!, cfi: post.cfi, messageId: original.thoughtId,
    canRetryReadOnly: true, retryToolNames: ['search_book'],
  };
  const lookup = vi.spyOn(api, 'listAiTurns').mockResolvedValue({ turns: [first] });
  await mount('original');
  const confirm = vi.spyOn(window, 'confirm').mockReturnValue(true);
  await act(async () => button('重查失败项')!.click());
  expect(sent[1].retryReadOnlyOf).toBe(first.submissionId);
  const blocked = {
    ...first, submissionId: String(sent[1].submissionId), updatedAtMs: 2, requestId: 'blocked',
    status: 'failed' as const, canRetryReadOnly: false, messageId: undefined, retryToolNames: undefined,
    error: { code: 'permission_changed', stage: 'settings', message: '授权已变动。' },
  };
  lookup.mockResolvedValue({ turns: [blocked, first] });
  await act(async () => {
    packet('started', { requestId: blocked.requestId, submissionId: blocked.submissionId, thoughtNote: post });
    packet('error', blocked.error);
    controller.close();
  });
  const defaults = libraryStorageKey('tool-defaults-v1');
  cloudState.setItem(defaults, JSON.stringify({ search_book: false }));
  await mount('blocked');
  expect(el.textContent).toContain(blocked.error.message);
  expect(button('重查失败项')).toBeDefined();
  await act(async () => button('重查失败项')!.click());
  expect(confirm).toHaveBeenCalledOnce();
  expect(sent).toHaveLength(2);
  cloudState.setItem(defaults, JSON.stringify({ search_book: true }));
  await mount('authorized');
  expect(button('重新回答')).toBeUndefined();
  expect(button('再问一次')).toBeUndefined();
  await act(async () => button('重查失败项')!.click());
  expect(confirm).toHaveBeenCalledTimes(2);
  expect(sent[2]).toMatchObject({
    retryReadOnlyOf: first.submissionId, thought: { operationId },
    searchBook: true, searchNotes: false, messages: sent[0].messages,
  });
  await act(async () => packet('started', {
    requestId: 'accepted', submissionId: sent[2].submissionId, thoughtNote: post,
  }));
  const answer = Object.assign(save('重查成功'), {
    noteKey: 'second', serverSeq: 4, thoughtId: 'second-id', updateTimeIso: '2026-01-04',
  });
  const done = { ...first, submissionId: String(sent[2].submissionId), updatedAtMs: 3,
    messageId: answer.thoughtId, canRetryReadOnly: false, retryToolNames: undefined };
  lookup.mockResolvedValue({ turns: [first, blocked, done] });
  await complete(answer);
  await mount('reopened');
  expect(el.textContent).toContain('原答复');
  expect(el.textContent).toContain('重查成功');
  expect(button('重查失败项')).toBeUndefined();
  lookup.mockResolvedValue({ turns: [first, done, { ...blocked, updatedAtMs: 4, submissionId: 'later-error' }] });
  await mount('newer-failure');
  expect(el.textContent).toContain(blocked.error.message);
  expect(button('重查失败项')).toBeUndefined();
  expect(sent).toHaveLength(3);
  expect(writes).toBe(1);
});

it('does not infer an error from text or duplicate an available read-only retry', async () => {
  await submit();
  const post = records[1];
  const operationId = (sent[0].thought as { operationId: string }).operationId;
  const original = save('模型没有返回回复正文。', undefined, [{ name: 'search_notes', status: 'success' }]);
  await complete(original);
  const turn = {
    submissionId: String(sent[0].submissionId), operationId, requestId: 'original-ask',
    seq: 2, updatedAtMs: 1, unread: false, canStop: false, status: 'done' as const,
    bookKey: 'book', thoughtId: post.thoughtId!, cfi: post.cfi, messageId: original.thoughtId,
  };
  const lookup = vi.spyOn(api, 'listAiTurns').mockResolvedValue({ turns: [turn] });
  await mount('success');
  expect(button('再问一次')).toBeUndefined();
  records = [rootPost, post, { ...original, toolSteps: [{ name: 'search_notes', status: 'failed' }] }];
  lookup.mockResolvedValue({ turns: [{ ...turn, canRetryReadOnly: true }] });
  await refresh();
  await mount('recheck');
  expect(button('重查失败项')).toBeDefined();
  expect(button('再问一次')).toBeUndefined();
  expect(sent).toHaveLength(1);
});

it.each(['interrupted', 'done'] as const)('retries the interrupted floor while preserving existing replies, stored turn status %s', async (oldStatus) => {
  await submit();
  const post = records[1];
  const operationId = (sent[0].thought as { operationId: string }).operationId;
  await complete(save('上次中断的内容', 'interrupted'));
  const turn = {
    submissionId: String(sent[0].submissionId), operationId, requestId: 'request-1',
    seq: 2, updatedAtMs: 1, unread: false, canStop: false, status: oldStatus,
    bookKey: 'book', thoughtId: post.thoughtId!, cfi: post.cfi, messageId: 'ai-id',
  };
  const lookup = vi.spyOn(api, 'listAiTurns').mockResolvedValue({ turns: [turn] });
  cloudState.setItem(libraryStorageKey('tool-defaults-v1'), JSON.stringify({ thought_search_notes: true }));
  await mount('retry');
  expect(el.querySelector('[data-thread-note="mine"]')?.textContent).toContain('回答中断');
  const input = el.querySelector<HTMLTextAreaElement>('[data-testid=thought-input]')!;
  await act(async () => {
    Object.getOwnPropertyDescriptor(HTMLTextAreaElement.prototype, 'value')!.set!.call(input, '@AI 下一条问题');
    input.dispatchEvent(new Event('input', { bubbles: true }));
  });
  const search = () => el.querySelector<HTMLInputElement>('[aria-label="书内搜索"]')!;
  await act(async () => search().click());
  const confirm = vi.spyOn(window, 'confirm').mockReturnValue(true);
  await act(async () => button('重新回答')!.click());
  expect(confirm.mock.calls[0][0]).toContain('按 @AI 常用设置允许使用搜索笔记');
  expect(confirm.mock.calls[0][0]).not.toContain('书内搜索');
  expect(sent[1]).toMatchObject({ thought: { operationId }, searchNotes: true, searchBook: false });
  expect(sent[1].thoughtWrite).toBeUndefined();
  expect(sent[1].submissionId).not.toBe(turn.submissionId);
  await act(async () => {
    packet('started', { requestId: 'request-2', submissionId: sent[1].submissionId, thoughtNote: post });
    packet('delta', { text: '第二条回复' });
  });
  expect(panel()?.textContent).toContain('第二条回复');
  expect(input.value).toBe('@AI 下一条问题');
  expect(search().checked).toBe(true);
  expect(el.textContent?.match(/上次中断的内容/g)).toHaveLength(1);
  const answer = Object.assign(save('第二条回复'), {
    noteKey: 'new', serverSeq: 4, thoughtId: 'new-id', updateTimeIso: '2026-01-04',
  });
  lookup.mockResolvedValue({ turns: [turn, { ...turn, requestId: 'request-2',
    messageId: 'new-id', updatedAtMs: 2, status: 'done', canRetryReadOnly: true,
    submissionId: String(sent[1].submissionId) }] });
  await complete(answer);
  await mount('finished');
  expect(button('重新回答')).toBeUndefined();
  expect(button('重查失败项')).toBeDefined();
  expect(el.textContent?.match(/上次中断的内容/g)).toHaveLength(1);
  expect(el.textContent?.match(/第二条回复/g)).toHaveLength(1);
  expect(writes).toBe(1);
});

it('applies the cloud favorites only to invitations and records the attached count without sending memory text', async () => {
  const key = libraryStorageKey('tool-defaults-v1');
  act(() => {
    cloudState.setItem(key, JSON.stringify({
      thought_search_book: true, thought_search_notes: true, thought_load_reading_skill: true,
    }));
    saveMemorySettings({ ...memoryDefaults, enabled: true, attachAll: true });
  });
  await mount('favorites');
  expect(el.querySelector('[aria-label="本次调整"]')).toBeNull();
  const input = el.querySelector<HTMLTextAreaElement>('[data-testid=thought-input]')!;
  async function type(text: string) {
    await act(async () => {
      Object.getOwnPropertyDescriptor(HTMLTextAreaElement.prototype, 'value')!.set!.call(input, text);
      input.dispatchEvent(new Event('input', { bubbles: true }));
    });
  }
  await type('普通想法');
  expect(sent).toHaveLength(0);
  expect(el.querySelector('[aria-label="本次调整"]')).toBeNull();
  await type('@AI 首次邀请');
  await refresh();
  const check = () => el.querySelector<HTMLInputElement>('[aria-label="搜索笔记"]')!;
  expect(check().checked).toBe(true);
  await act(async () => check().click());
  expect(check().checked).toBe(false);
  await type('取消邀请');
  expect(el.querySelector('[aria-label="本次调整"]')).toBeNull();
  await type('@AI 再次邀请');
  expect(check().checked).toBe(true);
  await act(async () => check().click());
  await act(async () => { input.form!.dispatchEvent(new Event('submit', { bubbles: true, cancelable: true })); });
  expect(sent[0]).toMatchObject({ searchBook: true, searchNotes: false, useSkills: true, memoryEnabled: true });
  expect(el.querySelector('[aria-label="记忆"]')).toBeNull();
  expect(el.textContent).not.toMatch(/本轮将附带|查看生效记忆/);
  expect(sent[0]).not.toHaveProperty('memoryAgent');
  expect(JSON.parse(cloudState.getItem(key)!).thought_search_notes).toBe(true);
  await act(async () => packet('started', {
    requestId: 'request-1', submissionId: sent[0].submissionId, thoughtNote: records[1],
  }));
  const answer = save('模拟回答');
  Object.assign(answer, { memoryCount: 1 });
  await complete(answer);
  await mount('reopen');
  expect(el.textContent).toContain('已附带 1 条记忆');
});
