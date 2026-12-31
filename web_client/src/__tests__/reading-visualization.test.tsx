import { act } from 'react';
import { createRoot } from 'react-dom/client';
import { afterEach, expect, it, vi } from 'vitest';
import { ReadingVisualization } from '../components/ReadingVisualization';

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

async function renderView() {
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
          view={{ ...view, available }}
          citations={citations}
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

it('keeps bounded, deduplicated evidence and text without loading code until opened', async () => {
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
