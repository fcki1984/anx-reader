import { act } from 'react';
import { createRoot } from 'react-dom/client';
import { afterEach, expect, it, vi } from 'vitest';
import { forgetChatParts, useChatParts } from '../api/chatDraftParts';
import { AttachedImage, ChatImage, useChatImage } from '../components/ChatImage';
import type { CapturePage, PageSnapshot } from '../reader/pageCapture';

afterEach(() => {
  forgetChatParts();
  vi.unstubAllGlobals();
  vi.restoreAllMocks();
});

function Composer({ capture, page, scope }: { capture: CapturePage; page: string; scope: string }) {
  const draft = useChatImage(scope, useChatParts(scope));
  return (
    <>
      <AttachedImage draft={draft} disabled={false} />
      <details className="anx-chat-add">
        <summary>添加</summary>
        <ChatImage key={scope} draft={draft} capturePage={capture} pageKey={page} disabled={false} />
      </details>
    </>
  );
}

it('discards late captures after cancellation, page changes and switching conversations', async () => {
  vi.stubGlobal('IS_REACT_ACT_ENVIRONMENT', true);
  const target = document.createElement('div');
  const root = createRoot(target);
  const dialog = Object.getPrototypeOf(document.createElement('dialog'));
  const previous = [dialog.showModal, dialog.close];
  dialog.showModal = dialog.close = vi.fn();
  const render = (page: string, scope: string) =>
    act(async () => root.render(<Composer capture={capture} page={page} scope={scope} />));
  let finish!: (value: PageSnapshot) => void;
  let signal!: AbortSignal;
  const capture: CapturePage = (s) => {
    signal = s;
    return new Promise((resolve) => {
      finish = resolve;
    });
  };
  const picture = { url: 'data:image/png;base64,dGVzdA==', description: '正文' };
  const menu = () => target.querySelector('details')!;
  const open = () =>
    act(async () => {
      menu().open = true;
      target.querySelector<HTMLButtonElement>('[aria-label="截取当前页"]')!.click();
    });
  const click = (button: string) =>
    act(async () =>
      Array.from(target.querySelectorAll('button'))
        .find((b) => b.textContent === button)!
        .click(),
    );
  try {
    await render('1', 'a');
    await open();
    await click('放弃');
    expect(menu().open).toBe(false);
    expect(signal.aborted).toBe(true);
    await act(async () => finish(picture));
    expect(target.querySelector('img')).toBeNull();
    await open();
    await render('2', 'a');
    expect(signal.aborted).toBe(true);
    await act(async () => finish(picture));
    expect(target.querySelector('dialog')).toBeNull();
    await open();
    await act(async () => finish(picture));
    await click('用作附图');
    expect(menu().open).toBe(false);
    expect(target.querySelector('img')?.src).toBe(picture.url);
    await open();
    await render('2', 'b');
    expect(signal.aborted).toBe(true);
    await act(async () => finish(picture));
    expect(target.querySelector('img')).toBeNull();
    expect(target.querySelector('dialog')).toBeNull();
    await render('2', 'a');
    expect(target.querySelector('img')?.src).toBe(picture.url);
  } finally {
    await act(async () => root.unmount());
    [dialog.showModal, dialog.close] = previous;
  }
});
