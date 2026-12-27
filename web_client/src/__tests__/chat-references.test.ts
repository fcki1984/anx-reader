import { expect, it } from 'vitest';
import {
  chatReferences,
  noteReferences,
  parseReferences,
  referenceBlock,
} from '../components/ChatReferences';
import type { AiSession, CloudBook, CloudNote } from '../api/types';

const books = [
  { bookKey: 'book', title: '海边' },
  { bookKey: 'deleted', title: '回收站', isDeleted: true },
] as CloudBook[];

it('round trips the native multiline quote envelope and stops before reader text', () => {
  const block = referenceBlock({ label: '海边\r\n第一章', text: '  第一段\r\n\r\n下一段  ' });
  expect(block).toBe('> 【海边 第一章】\n> 第一段\n> \n> 下一段');
  const next = referenceBlock({ label: '会话', text: '问\n\n答' });
  const blocks = parseReferences([block, next, '问题', next].join('\n\n'));
  expect(blocks.map(referenceBlock)).toEqual([block, next]);
  expect(parseReferences('> 【标题】\n未引用')).toEqual([]);
});

it('picks unique passages and only the reader’s own thoughts from active books', () => {
  const base = { bookKey: 'book', content: '选文', chapter: '一', readerNote: '我的想法', type: 'thought' };
  const notes = [
    base,
    base,
    { ...base, type: 'bookmark', readerNote: '书签' },
    { ...base, isAiThought: true, readerNote: '自动回复' },
    { ...base, bookKey: 'deleted', readerNote: '旧书' },
    { ...base, isDeleted: true, readerNote: '旧想法' },
  ] as CloudNote[];
  expect(noteReferences(books, notes, true)).toEqual([{ label: '海边 · 一', text: '我的想法' }]);
  expect(noteReferences(books, notes, false)).toEqual([{ label: '海边 · 一', text: '选文' }]);
});

it('follows the actual question on branches and skips hidden turns and images', () => {
  const sessions = [
    {
      bookKey: 'book',
      title: '对话',
      messages: [
        { role: 'user', content: '同一个问题' },
        { role: 'assistant', content: '一' },
        { role: 'assistant', parent: 0, content: '二' },
        { role: 'user', content: '附图', missingImage: true },
        { role: 'assistant', content: '旧图回答' },
        { role: 'user', content: '附图', images: [{}] },
        { role: 'assistant', content: '图片回答' },
        { role: 'user', content: '工具' },
        { role: 'assistant', internal: true, content: '不可见' },
        { role: 'assistant', content: '工具输出' },
      ],
    },
  ] as AiSession[];
  expect(chatReferences(books, sessions)).toEqual([
    { label: '海边 · 对话', text: '同一个问题\n\n二' },
    { label: '海边 · 对话', text: '同一个问题\n\n一' },
  ]);
});
