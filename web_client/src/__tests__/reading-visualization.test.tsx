import { act } from 'react';
import { createRoot } from 'react-dom/client';
import { afterEach, expect, it, vi } from 'vitest';
import { ReadingVisualization } from '../components/ReadingVisualization';
import { TurnResults } from '../components/ConversationDetails';
import type { AiChatMessage } from '../api/types';

const view = {
  title: '借阅关系',
  text: '小舟把书借给阿青。',
  available: true,
  sources: [2, 2, 9, -1, '1'],
  html: '<script>not a trusted source</script>',
};
const citations = [
  { index: 2, bookKey: 'book', bookTitle: '小河', chapter: '桥', locator: 'p', excerpt: '借你读两天。' },
];

async function renderView(saved = view, sources = citations) {
  vi.stubGlobal('IS_REACT_ACT_ENVIRONMENT', true);
  const target = document.createElement('main');
  document.body.append(target);
  const root = createRoot(target);
  const onDraft = vi.fn();
  const request = vi
    .fn()
    .mockResolvedValue(new Response(JSON.stringify({ document: '<p>local</p>', channel: 'issued' })));
  vi.stubGlobal('fetch', request);
  const render = async (available: boolean) => {
    await act(async () =>
      root.render(
        <ReadingVisualization
          sessionId="a&b"
          revision={42}
          position={3}
          view={{ ...saved, available }}
          citations={sources}
          onDraft={onDraft}
        />,
      ),
    );
  };
  await render(true);
  return { target, render, request, onDraft, unmount: () => act(async () => root.unmount()) };
}

afterEach(() => {
  vi.unstubAllGlobals();
  document.body.replaceChildren();
  Reflect.deleteProperty(HTMLDialogElement.prototype, 'showModal');
  Reflect.deleteProperty(HTMLDialogElement.prototype, 'close');
});

async function open(target: HTMLElement) {
  Object.assign(HTMLDialogElement.prototype, { showModal: vi.fn(), close: vi.fn() });
  await act(async () => target.querySelector('button')!.click());
  await act(async () => {
    await new Promise((resolve) => setTimeout(resolve, 10));
  });
  return document.querySelector('dialog')!;
}

it('opens each saved view by its original position, including after a broken entry, and revokes them together', async () => {
  vi.stubGlobal('IS_REACT_ACT_ENVIRONMENT', true);
  const target = document.createElement('main');
  document.body.append(target);
  const root = createRoot(target);
  Object.assign(HTMLDialogElement.prototype, { showModal: vi.fn(), close: vi.fn() });
  const request = vi.fn(async (_url: string) => Response.json({ document: '<p>local</p>', channel: 'issued' }));
  vi.stubGlobal('fetch', request);
  const message: AiChatMessage = {
    id: 'm', role: 'assistant', content: '正文', citations,
    visualization: { ...view, additionalViews: [
      { ...view, title: '第二张图' }, null, { ...view, title: '第四张图', sources: [9] },
    ] },
  };
  const render = (enabled: boolean) => act(async () => root.render(
    <TurnResults
      session={{ id: 'm1', revision: 13, messages: [message] }}
      message={message} grants={enabled ? ['render_visualization'] : []}
      disabled={false} onApplied={() => {}} onDraft={() => {}}
    />,
  ));
  try {
    await render(true);
    expect(target.querySelectorAll('button')).toHaveLength(3);
    expect(target.textContent).toContain('视图 4 · 第四张图');
    expect(target.querySelector('[aria-label="打开交互视图 2 · 第二张图"]')).not.toBeNull();
    expect(request).not.toHaveBeenCalled();
    for (const [i, index, title] of [[2, 3, '第四张图'], [0, 0, '借阅关系'], [1, 1, '第二张图']] as const) {
      await act(async () => target.querySelectorAll('button')[i].click());
      await act(async () => { await new Promise(resolve => setTimeout(resolve, 10)); });
      expect(document.querySelector('dialog')?.getAttribute('aria-label')).toBe(title);
      const params = new URL(request.mock.calls.at(-1)![0], 'https://unused.invalid/').searchParams;
      expect(params.get('sessionId')).toBe('m1');
      expect(params.get('position')).toBe('0');
      expect(Number(params.get('viewIndex'))).toBe(index);
      await render(false);
      expect(document.querySelector('dialog')).toBeNull();
      expect(target.querySelector('button')).toBeNull();
      expect(target.textContent).toContain('第四张图');
      await render(true);
    }
    expect(request).toHaveBeenCalledTimes(3);
  } finally { await act(async () => root.unmount()); }
});

it('keeps deduplicated evidence and text without loading code until opened', async () => {
  const { target, render, request, unmount } = await renderView();
  try {
    expect(target.innerHTML).not.toContain('not a trusted source');
    expect(target.querySelectorAll('li')).toHaveLength(2);
    expect(target.textContent).toContain('[2] 小河 · 桥');
    expect(target.textContent).toContain('[9] 出处不可用');
    expect(target.querySelector('a')).toBeNull();
    await render(false);
    expect(target.textContent).toContain(view.text);
    expect(target.textContent).toContain('借你读两天。');
    expect(target.querySelector('button')).toBeNull();
    expect(request).not.toHaveBeenCalled();
  } finally {
    await unmount();
  }
});

it('does not reopen automatically after access is revoked and restored', async () => {
  const { target, render, request, unmount } = await renderView();
  try {
    const dialog = await open(target);
    expect(dialog.querySelector('iframe')?.getAttribute('sandbox')).toBe('allow-scripts');
    expect(request.mock.calls[0][0]).toContain('sessionId=a%26b&revision=42&position=3');
    expect(request.mock.calls[0][1].headers.get('X-Anx-Visualization')).toBe('open');
    await render(false);
    await render(true);
    expect(document.querySelector('dialog')).toBeNull();
    expect(request).toHaveBeenCalledTimes(1);
  } finally {
    await unmount();
  }
});

it('ignores forged draft messages and removes a failed frame while retaining the text and citations', async () => {
  const { target, onDraft, unmount } = await renderView();
  try {
    const dialog = await open(target);
    const source = dialog.querySelector('iframe')!.contentWindow;
    const message = (state: string, channel: string, origin = 'null', sender = source) =>
      act(async () => {
        window.dispatchEvent(
          new MessageEvent('message', {
            source: sender,
            origin,
            data: { state, channel, text: 'suggestion' },
          }),
        );
      });
    await message('ready', 'issued');
    await message('draft', 'other');
    await message('draft', 'issued', 'https://example.invalid');
    await message('draft', 'issued', 'null', window);
    expect(dialog.textContent).not.toContain('suggestion');
    await message('draft', 'issued');
    expect(dialog.textContent).toContain('suggestion');
    await message('failed', 'issued');
    expect(dialog.querySelector('iframe')).toBeNull();
    expect(dialog.textContent).not.toContain('suggestion');
    expect(dialog.textContent).toContain(view.text);
    expect(dialog.textContent).toContain('借你读两天。');
    expect(onDraft).not.toHaveBeenCalled();
    await act(async () => {
      window.dispatchEvent(new Event('anx:cloud-paused'));
    });
    expect(document.querySelector('dialog')).toBeNull();
  } finally {
    await unmount();
  }
});

it('retains long labels, alternatives and sources and fills a long draft only on confirmation', async () => {
  const saved = {
    ...view,
    title: '标题'.repeat(90) + '题尾',
    text: '长文字'.repeat(4000) + '尾字',
    sources: Array.from({ length: 101 }, (_, index) => index + 1),
  };
  const { target, request, onDraft, unmount } = await renderView(saved);
  try {
    expect(target.textContent).toContain('题尾');
    expect(target.textContent).toContain('尾字');
    expect(target.textContent).toContain('[101] 出处不可用');
    request.mockResolvedValueOnce(Response.json({ document: 'x'.repeat(1100000), channel: 'issued' }));
    const dialog = await open(target);
    const source = dialog.querySelector('iframe')!.contentWindow;
    const draft = '追问'.repeat(10000) + '末字';
    for (const state of ['ready', 'draft']) {
      await act(async () => {
        window.dispatchEvent(new MessageEvent('message', {
          source, origin: 'null', data: { state, channel: 'issued', text: draft },
        }));
      });
    }
    expect(onDraft).not.toHaveBeenCalled();
    expect(dialog.textContent).toContain(draft);
    const button = [...dialog.querySelectorAll('button')].find((item) => item.textContent === '填入草稿')!;
    await act(async () => button.click());
    expect(onDraft).toHaveBeenCalledExactlyOnceWith(draft);
  } finally { await unmount(); }
});

it('keeps fallback text without choosing between duplicate saved source numbers', async () => {
  const { target, render, unmount } = await renderView(view, [
    citations[0], { ...citations[0], bookTitle: '另一本', excerpt: '冲突出处' },
  ]);
  try {
    await render(false);
    expect(target.textContent).toContain(view.text);
    expect(target.textContent).toContain('[2] 出处不可用');
    expect(target.textContent).not.toContain('冲突出处');
    expect(target.textContent).not.toContain(citations[0].excerpt);
  } finally { await unmount(); }
});
