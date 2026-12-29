import { cloudState, resetCloudState } from '../api/cloudState';
import React, { act, type ComponentProps } from 'react';
import { createRoot } from 'react-dom/client';
import { afterEach, beforeEach, expect, it, vi } from 'vitest';
import { libraryStorageKey } from '../api/client';
import { EpubSelectionMenu } from '../reader/EpubSelectionMenu';
import { SelectionSearch } from '../reader/SelectionSearch';
import * as explain from '../reader/explainText';
import * as translators from '../reader/translationPreferences';

const host = document.createElement('div');
let root: ReturnType<typeof createRoot>;
beforeEach(() => {
  vi.stubGlobal('IS_REACT_ACT_ENVIRONMENT', true);
  root = createRoot(host);
});
afterEach(() => {
  act(() => root.unmount());
  vi.restoreAllMocks();
  vi.unstubAllGlobals();
  resetCloudState();
  localStorage.clear();
});
const click = async (label: string) => {
  const button = host.querySelector<HTMLButtonElement>('button[title="' + label + '"]');
  expect(button).not.toBeNull();
  await act(async () => button!.click());
};
const original = {
  text: 'line',
  contextText: 'context',
  cfi: 'epubcfi(/6/2)',
  left: 0.1,
  right: 0.2,
  top: 0.4,
  bottom: 0.45,
};
function menu(patch: Partial<ComponentProps<typeof EpubSelectionMenu>> = {}) {
  const props: ComponentProps<typeof EpubSelectionMenu> = {
    original,
    bookKey: 'book',
    rules: async () => [],
    marks: {
      markType: 'underline',
      color: '143556',
      values: {},
      error: '',
      rememberColor: vi.fn(),
      setMarkType: vi.fn(),
    },
    bridge: null,
    close: vi.fn(),
    mark: vi.fn(),
    ask: vi.fn(),
    thought: vi.fn(),
    share: vi.fn(),
    stage: vi.fn(),
    ...patch,
  };
  act(() => root.render(<EpubSelectionMenu {...props} />));
  return props;
}

it('keeps the active explanation when the earlier translation resolves late', async () => {
  let complete!: (text: string) => void;
  let stillActive!: () => boolean;
  vi.spyOn(translators, 'translateSelection').mockImplementation((_text, _book, current) => {
    stillActive = current;
    return new Promise((resolve) => {
      complete = resolve;
    });
  });
  const explainText = vi.spyOn(explain, 'explainText').mockResolvedValue('new reply');
  const props = menu();
  await click('翻译');
  expect(stillActive()).toBe(true);
  await click('解释');
  expect(stillActive()).toBe(false);
  await act(async () => complete('late reply'));
  expect(explainText).toHaveBeenCalledWith('line', 'book', 'context');
  expect(host.textContent).toContain('new reply');
  expect(host.textContent).not.toContain('late reply');
  await click('关闭结果');
  await click('标记');
  expect(props.mark).toHaveBeenCalledWith(original, '143556');
  expect(props.marks.rememberColor).not.toHaveBeenCalled();
});
it('keeps a failed mark available for retry and hides anchor actions in footnotes', async () => {
  const mark = vi.fn().mockRejectedValueOnce(new Error('offline'));
  const props = menu({ mark });
  await click('标记');
  expect(host.querySelector('[role=alert]')?.textContent).toContain('无法保存');
  expect(props.close).not.toHaveBeenCalled();
  await click('标记');
  expect(mark).toHaveBeenCalledTimes(2);
  act(() =>
    root.render(<EpubSelectionMenu {...props} key="note" original={{ ...original, footnote: true }} />),
  );
  expect(host.textContent).not.toMatch(/写想法|标记|撤销/);
  await click('更多');
  expect(host.textContent).not.toMatch(/暂存为出处|标记样式/);
  expect(host.textContent).toContain('网页搜索');
});
it('ignores malformed engine IDs, remembers only the selected ID, and opens an encoded query explicitly', async () => {
  const open = vi.spyOn(window, 'open').mockReturnValue(null);
  const key = libraryStorageKey('selection-search-engine');
  localStorage.setItem(key, '必应');
  cloudState.setItem(key, 'constructor');
  act(() => root.render(<SelectionSearch text="A&B / 1?" labels={false} />));
  const select = host.querySelector('select')!;
  expect(select.value).toBe('Google');
  act(() => {
    select.value = 'DuckDuckGo';
    select.dispatchEvent(new Event('change', { bubbles: true }));
  });
  expect(open).not.toHaveBeenCalled();
  expect(cloudState.getItem(key)).toBe('DuckDuckGo');
  expect(localStorage.getItem(key)).toBe('必应');
  expect(host.querySelector('a')).toBeNull();
  await click('在新标签页搜索');
  expect(open).toHaveBeenCalledWith(
    'https://duckduckgo.com/?q=A%26B%20%2F%201%3F',
    '_blank',
    'noopener,noreferrer',
  );
});
