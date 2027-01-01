import { act } from 'react';
import { createRoot } from 'react-dom/client';
import { expect, it, vi } from 'vitest';
import { InteractiveReply } from '../components/InteractiveReply';
import { cardExport, citationNumbers, replyBlocks, type ListBlock } from '../components/replyBlocks';

const pick = '```pick\n- One\n- Two\n```';

it('parses four inline blocks in order and leaves ordinary code alone', () => {
  const all = [
    'Introduction',
    pick,
    '```compare\n- A [1]\n```',
    '```mindmap\n# Notes\n- A\n  - B\n```',
    '```cards\n- Q => A\n```',
    'End',
  ].join('\n');
  expect(replyBlocks(all.replaceAll('\n', '\r\n')).map((b) => b.kind)).toEqual([
    'markdown',
    'pick',
    'compare',
    'mindmap',
    'cards',
    'markdown',
  ]);
  for (const fence of ['````', '~~~', '`````']) {
    const code = fence + 'md\n' + pick + '\n' + fence;
    expect(replyBlocks(code)).toEqual([{ kind: 'markdown', text: code }]);
  }
});

it('rejects malformed and truncated blocks as a unit', () => {
  for (const body of [
    'pick\n- A',
    'cards\n- Q =>\n```',
    'pick\n- A\n<script>bad()</script>\n```',
    'mindmap\n- Root\n    - Jumped\n```',
    'pick\n- A\n - B\n```',
  ]) {
    expect(replyBlocks('```' + body)).toMatchObject([{ kind: 'text' }]);
  }
});

it('uses only numbered references in the answer, never links, images or inline code', () => {
  expect(citationNumbers('[1] [来源：2、3（卷一，2）] [Source: 5,2] [2]')).toEqual([1, 2, 3, 5]);
  expect(citationNumbers('![1](image) [2](link) [3]: ref `[4]` \\[5] [0] [6a]')).toEqual([]);
});

it('resolves a sparse seven-digit citation under a long title without rounding unsafe IDs', async () => {
  const marker = '[来源：1000001（' + '卷一'.repeat(300) + '），9007199254740991、9007199254740993、' +
    '9'.repeat(100000) + '、7]';
  expect(citationNumbers(marker)).toEqual([1000001, Number.MAX_SAFE_INTEGER, 7]);
  const source = { index: 1000001, bookKey: 'book', bookTitle: '标题', chapter: '卷一', locator: '', excerpt: '原文' };
  const message = { id: 'm', role: 'assistant' as const, citations: [
    { ...source, index: 1 }, { ...source, index: 9007199254740992 }, source,
  ], content: '```compare\n- [来源：1000001（' + '卷一'.repeat(300) + '），9007199254740993]\n```' };
  vi.stubGlobal('IS_REACT_ACT_ENVIRONMENT', true);
  const target = document.createElement('main');
  const root = createRoot(target);
  const onCite = vi.fn();
  try {
    await act(async () => root.render(<InteractiveReply message={message} onCite={onCite} />));
    const links = [...target.querySelectorAll('button')].filter(b => b.textContent?.startsWith('【'));
    expect(links.map(b => b.textContent)).toEqual(['【1000001】']);
    await act(async () => links[0].click());
    expect(onCite).toHaveBeenCalledExactlyOnceWith(source);
    const ambiguous = { ...message, citations: [source, { ...source, chapter: '另一章' }],
      content: '```compare\n- 结论 [1000001]\n```' };
    await act(async () => root.render(<InteractiveReply message={ambiguous} onCite={onCite} />));
    expect(target.textContent).toContain('[1000001] 出处不可用');
    expect(target.querySelector('[data-turn-part="0"]')!.tagName).not.toBe('BUTTON');
  } finally {
    await act(async () => root.unmount());
    vi.unstubAllGlobals();
  }
});

it('preserves the full study deck in the same Markdown and Anki CSV formats as native', () => {
  const deck = replyBlocks('```cards\n# Quick Quiz\n- "A"? => B, C\n- D? => E\n```')[0] as ListBlock;
  expect(cardExport(deck, false)).toBe(
    '# Quick Quiz\n\n## 1. "A"?\n\n**Answer:** B, C\n\n## 2. D?\n\n**Answer:** E',
  );
  expect(cardExport(deck, true)).toBe('Front,Back,Tags\n"""A""?","B, C","Quick_Quiz"\n"D?","E","Quick_Quiz"');
});

it('never enables a selection on a user example, stopped answer or read-only reply', async () => {
  vi.stubGlobal('IS_REACT_ACT_ENVIRONMENT', true);
  const target = document.createElement('main');
  const root = createRoot(target);
  const message = { role: 'assistant' as const, id: 'm', content: pick };
  try {
    for (const change of [{ role: 'user' as const }, { interruption: 'stopped' as const }]) {
      await act(async () =>
        root.render(
          <InteractiveReply message={{ ...message, ...change }} onPick={vi.fn()} onCite={vi.fn()} />,
        ),
      );
      expect(target.querySelector('input')).toBeNull();
      expect(target.textContent).toContain('One');
    }
    await act(async () => root.render(<InteractiveReply message={message} onCite={vi.fn()} />));
    expect(target.querySelector('input')?.disabled).toBe(true);
    await act(async () =>
      root.render(<InteractiveReply message={message} onPick={vi.fn()} onCite={vi.fn()} />),
    );
    await act(async () => target.querySelector('input')!.click());
    expect(target.querySelector('input')?.checked).toBe(true);
    await act(async () =>
      root.render(
        <InteractiveReply
          message={{ ...message, content: pick.replace('One', 'Changed') }}
          onPick={vi.fn()}
          onCite={vi.fn()}
        />,
      ),
    );
    expect(target.querySelector('input')?.checked).toBe(false);
  } finally {
    await act(async () => root.unmount());
    vi.unstubAllGlobals();
  }
});

it('retains long and deep blocks and every source through export', () => {
  const block = (body: string) => replyBlocks('```' + body + '\n```')[0] as ListBlock;
  const long = '说明'.repeat(20000) + '末字';
  const picks = block('pick\n- ' + long);
  expect(picks.items[0].text).toBe(long);
  const links = block('compare\n- [1,2,3,4,5,6,7,8,9,1000000]');
  expect(citationNumbers(links.items[0].text)).toEqual([1,2,3,4,5,6,7,8,9,1000000]);
  const cards = block('cards\n' + '- Q => A\n'.repeat(80) + '- Q => 最后一张');
  expect(cardExport(cards, false)).toContain('最后一张');
  const map = block('mindmap\n' + Array.from({length: 100}, (_, i) => '  '.repeat(i) + '- A').join('\n'));
  expect(map.items.at(-1)?.depth).toBe(99);
});
