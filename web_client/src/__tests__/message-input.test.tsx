import { resetCloudState } from '../api/cloudState';
import { act, useState } from 'react';
import { createRoot } from 'react-dom/client';
import { afterEach, expect, it, vi } from 'vitest';
import { MessageInput, MessageInputSetting } from '../components/MessageInput';

afterEach(() => {
  resetCloudState();
  vi.unstubAllGlobals();
});

it('preserves the input across conversation changes, but never replays undo or source from a previous draft', async () => {
  vi.stubGlobal('IS_REACT_ACT_ENVIRONMENT', true);
  const el = document.createElement('div');
  document.body.append(el);
  const root = createRoot(el);
  const sent = vi.fn();
  function App({ scope }: { scope: string }) {
    const [values, set] = useState<Record<string, string>>({ b: '# B' });
    const draft = values[scope] ?? '';
    return (
      <>
        <MessageInputSetting />
        <form
          onSubmit={(event) => {
            event.preventDefault();
            sent(draft);
          }}
        >
          <MessageInput scope={scope} value={draft} onChange={(v) => set({ ...values, [scope]: v })} />
          <button type="submit" disabled={!draft}>
            发送
          </button>
        </form>
      </>
    );
  }
  try {
    await act(async () => root.render(<App scope="a" />));
    const input = el.querySelector('textarea')!;
    const press = async (key: string, extras: KeyboardEventInit = {}) =>
      act(async () => {
        input.dispatchEvent(
          new KeyboardEvent('keydown', { key, ...extras, bubbles: true, cancelable: true }),
        );
        input.dispatchEvent(new KeyboardEvent('keyup', { key, ...extras, bubbles: true }));
      });
    const insert = async (value: string) =>
      act(async () => {
        input.dispatchEvent(
          new InputEvent('beforeinput', { bubbles: true, cancelable: true, inputType: 'insertText' }),
        );
        Object.getOwnPropertyDescriptor(HTMLTextAreaElement.prototype, 'value')!.set!.call(input, value);
        input.dispatchEvent(new InputEvent('input', { bubbles: true }));
      });
    await insert('# A');
    expect(input.value).toBe('A');
    await press('Enter', { shiftKey: true, isComposing: true });
    await press('Enter', { shiftKey: true, repeat: true });
    await press('Enter');
    expect(sent).not.toHaveBeenCalled();
    await press('Enter', { shiftKey: true });
    expect(sent.mock.calls).toEqual([['# A']]);
    await act(async () => el.querySelector<HTMLButtonElement>('.anx-source-toggle')!.click());
    expect(input.value).toBe('# A');
    await act(async () => root.render(<App scope="b" />));
    expect(el.querySelector('textarea')).toBe(input);
    await press('z', { ctrlKey: true });
    expect(input.value).toBe('B');
    await act(async () => el.querySelector<HTMLInputElement>('[aria-label="回车发送"]')!.click());
    expect(input.enterKeyHint ?? input.getAttribute('enterkeyhint')).toBe('send');
    await press('Enter', { keyCode: 229 });
    await press('Enter', { altKey: true });
    expect(sent).toHaveBeenCalledTimes(1);
    await act(async () => {
      input.dispatchEvent(
        new InputEvent('beforeinput', { bubbles: true, cancelable: true, inputType: 'insertLineBreak' }),
      );
    });
    expect(sent.mock.calls).toEqual([['# A'], ['# B']]);
  } finally {
    await act(async () => root.unmount());
    el.remove();
  }
});
