import { act } from 'react';
import { createRoot } from 'react-dom/client';
import { afterEach, beforeEach, expect, it, vi } from 'vitest';
import { cloudState, resetCloudState } from '../api/cloudState';
import { libraryStorageKey } from '../api/client';
import {
  automaticChatWidth,
  BookChatDisplaySettings,
  useChatDisplay,
  useReaderChatLayout,
} from '../components/ChatDisplay';
import { InteractiveReply } from '../components/InteractiveReply';
import { ReadingMarkdown } from '../components/ReadingMarkdown';
import { BookChatControls, BookChatDivider } from '../reader/BookChatControls';

let el: HTMLElement;
let root: ReturnType<typeof createRoot>;
const key = () => libraryStorageKey('chat.display');
beforeEach(() => {
  vi.stubGlobal('IS_REACT_ACT_ENVIRONMENT', true);
  el = document.createElement('main');
  document.body.append(el);
  root = createRoot(el);
});
afterEach(() => {
  act(() => root.unmount());
  el.remove();
  resetCloudState();
  vi.unstubAllGlobals();
  vi.restoreAllMocks();
});

function Layout({ reference = false }: { reference?: boolean }) {
  const panel = useReaderChatLayout(true, reference);
  const display = useChatDisplay();
  return (
    <aside data-chat-layout={panel.layout} style={panel.style}>
      <BookChatDivider display={display} />
      <BookChatControls display={display} expanded={false} setExpanded={() => {}} />
      <output>{display.values.font}</output>
    </aside>
  );
}

it('keeps auto width across font changes and temporary reference or narrow layouts', () => {
  vi.stubGlobal('innerWidth', 1440);
  act(() => root.render(<Layout />));
  const panel = el.querySelector('aside')!;
  expect(panel.style.width).toContain('480px');
  expect(automaticChatWidth(720)).toBe(280);
  expect(automaticChatWidth(3840)).toBe(800);
  act(() => el.querySelector<HTMLButtonElement>('[aria-label="增大会话字号"]')!.click());
  const saved = JSON.parse(cloudState.getItem(key())!);
  expect(saved).toEqual({ font: 18 });
  act(() => root.render(<Layout reference />));
  expect(panel.dataset.chatLayout).toBe('popup');
  act(() => root.render(<Layout />));
  act(() => {
    vi.stubGlobal('innerWidth', 390);
    window.dispatchEvent(new Event('resize'));
  });
  expect(panel.dataset.chatLayout).toBe('popup');
  act(() => {
    vi.stubGlobal('innerWidth', 1200);
    window.dispatchEvent(new Event('resize'));
  });
  expect(panel.dataset.chatLayout).toBe('right');
  expect(panel.style.width).toContain('400px');
  expect(JSON.parse(cloudState.getItem(key())!)).toEqual(saved);
});

it('preserves an existing 320px choice and changes only the chosen field on restore or remote update', () => {
  vi.stubGlobal('innerWidth', 1440);
  const old = { width: 320, height: 370, font: 24, edge: 'right', sessions: 'single', mode: 'split' };
  cloudState.setItem(key(), JSON.stringify(old));
  act(() =>
    root.render(
      <>
        <Layout />
        <BookChatDisplaySettings />
      </>,
    ),
  );
  const panel = el.querySelector('aside')!;
  expect(panel.style.width).toContain('320px');
  expect(el.querySelector<HTMLButtonElement>('[aria-label="增大会话字号"]')!.disabled).toBe(true);
  act(() => el.querySelector<HTMLButtonElement>('[aria-label="减小会话字号"]')!.click());
  expect(JSON.parse(cloudState.getItem(key())!)).toEqual({ ...old, font: 23 });
  act(() => el.querySelector<HTMLButtonElement>('section button')!.click());
  expect(panel.style.width).toContain('480px');
  expect(JSON.parse(cloudState.getItem(key())!)).not.toHaveProperty('width');
  act(() => {
    cloudState.setItem(key(), JSON.stringify({ ...old, font: 10, width: 510 }));
    window.dispatchEvent(new CustomEvent('anx:cloud-state', { detail: [key()] }));
  });
  expect(el.querySelector<HTMLButtonElement>('[aria-label="减小会话字号"]')!.disabled).toBe(true);
  expect(panel.style.width).toContain('510px');
  expect(el.querySelector<HTMLInputElement>('[aria-label="分屏宽度"]')!.value).toBe('510');
  expect(panel.querySelector('output')!.textContent).toBe('10');
});

it('keeps exact diagram spacing, table alignment and fenced code without activating remote media or changing ordinary Markdown', () => {
  const text = [
    '普通段落。\n第二句。',
    '',
    '┌──────┐',
    '│  A   │',
    '└──────┘',
    '',
    '~~~text',
    'A    B   C',
    '1    2   3',
    '~~~',
    '',
    '| 左 | 右 |',
    '| :--- | ---: |',
    '| a | b |',
    '',
    '![图片](https://unused.invalid/never) [链接](https://unused.invalid)',
  ].join('\n');
  act(() => root.render(<ReadingMarkdown text={text} book />));
  const blocks = el.querySelectorAll('.anx-book-block');
  expect(blocks).toHaveLength(3);
  expect(blocks[0].querySelector('pre')!.textContent).toBe('┌──────┐\n│  A   │\n└──────┘');
  expect(blocks[1].querySelector('code')!.textContent).toBe('A    B   C\n1    2   3\n');
  expect(blocks[2].querySelectorAll('th')[1].style.textAlign).toBe('right');
  expect(el.querySelectorAll('img')).toHaveLength(0);
  expect(el.querySelector('a')?.rel).toBe('noopener noreferrer');
  expect(el.querySelector('p')?.textContent).toContain('第二句。');
  act(() => root.render(<ReadingMarkdown text={text} />));
  expect(el.querySelector('.anx-book-block')).toBeNull();
  expect(el.querySelector('table')).toBeTruthy();
});

it('keeps interactive reply cards usable beside a wide code block', () => {
  const content = ['~~~', 'abc  def', '~~~', '', '```pick', '- 下一步', '```'].join('\n');
  const onPick = vi.fn();
  act(() =>
    root.render(
      <InteractiveReply
        book
        message={{ role: 'assistant', id: 'answer', content }}
        onCite={() => {}}
        onPick={onPick}
      />,
    ),
  );
  expect(el.querySelector('[aria-label="展开代码或字符图"]')).toBeTruthy();
  const panel = el.querySelector('[data-reply="pick"]')!;
  act(() => panel.querySelector('input')!.click());
  act(() => panel.querySelector('button')!.click());
  expect(onPick).toHaveBeenCalledWith('下一步');
});
