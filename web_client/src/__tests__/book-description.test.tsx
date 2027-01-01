import { act } from 'react';
import { createRoot } from 'react-dom/client';
import { afterEach, beforeEach, expect, it, vi } from 'vitest';
import { BookDescription } from '../components/BookDescription';

let host: HTMLElement;
let root: ReturnType<typeof createRoot>;
let field: HTMLTextAreaElement;
let value: string;
const copy = vi.fn();

beforeEach(() => {
  vi.stubGlobal('IS_REACT_ACT_ENVIRONMENT', true);
  Object.defineProperty(navigator, 'clipboard', { configurable: true, value: { writeText: copy } });
  host = document.createElement('main');
  root = createRoot(host);
});
afterEach(() => {
  act(() => root.unmount());
  Reflect.deleteProperty(navigator, 'clipboard');
  vi.resetAllMocks();
  vi.unstubAllGlobals();
});

function open(initial: string) {
  value = initial;
  act(() => root.render(<BookDescription initial={initial} onChange={(s) => (value = s)} className="" />));
  field = host.querySelector('textarea')!;
}
function click(label: string) {
  const b = [...host.querySelectorAll('button')].find((item) => item.textContent === label);
  expect(b).toBeDefined();
  act(() => b?.click());
}
function paste(text: string) {
  const e = new Event('paste', { bubbles: true, cancelable: true });
  Object.defineProperty(e, 'clipboardData', { value: { getData: () => text } });
  act(() => { field.dispatchEvent(e); });
  return e.defaultPrevented;
}

it('keeps ordinary typing native and replaces only the selected range on a large paste', () => {
  open('第一段旧内容。');
  field.setSelectionRange(3, 6);
  expect(paste('短文')).toBe(false);
  const added = '甲'.repeat(16380) + '🪶\r\n' + '第一行\r\n'.repeat(85000) + '尾部';
  expect(paste(added)).toBe(true);
  expect(value).toBe('第一段' + added.replaceAll('\r\n', '\n') + '。');
  expect(field.value.endsWith('尾部。')).toBe(true);
  expect(field.selectionStart).toBe(field.value.length - 1);
  click('开头');
  expect(field.value.endsWith('甲')).toBe(true);
  click('下一段');
  expect(field.value.startsWith('🪶')).toBe(true);
  click('撤销本次粘贴');
  expect(value).toBe('第一段旧内容。');
  expect(host.querySelector('button')).toBeNull();
});

it('edits the last window of an existing description without dropping previous windows', async () => {
  const original = '行\n'.repeat(85000) + '尾标';
  open(original);
  expect(field.value.length).toBeLessThan(original.length);
  click('末尾');
  const set = Object.getOwnPropertyDescriptor(HTMLTextAreaElement.prototype, 'value')!.set!;
  act(() => {
    set.call(field, field.value.replace('尾标', '新尾标'));
    field.dispatchEvent(new Event('input', { bubbles: true }));
  });
  const expected = original.replace('尾标', '新尾标');
  expect(value).toBe(expected);
  await act(async () => click('复制完整简介'));
  expect(copy).toHaveBeenCalledWith(expected);
  click('清空简介');
  expect(value).toBe('');
  click('撤销本次清空');
  expect(value).toBe(expected);
  expect(field.value.endsWith('新尾标')).toBe(true);
});
