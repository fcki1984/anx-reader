import { expect, it } from 'vitest';
import type { AiSession } from '../api/types';
import { chatMarkdown, taggedChats } from '../components/SessionManagement';
import { visibleMessages } from '../api/context';

it('treats a deliberate empty override as untagged and separates a literal untagged label', () => {
  const gen: AiSession = { id: 'one', messages: [], generatedTags: ['River', '汉字'] };
  const manual = { ...gen, id: 'two', customTags: ['未打标签', 'river'] };
  const cleared = { ...gen, id: 'three', customTags: [] };
  const all = [gen, manual, cleared];
  expect(taggedChats(all, 'tag:river')).toEqual([gen, manual]);
  expect(taggedChats(all, 'tag:汉字')).toEqual([gen]);
  expect(taggedChats(all, 'tag:未打标签')).toEqual([manual]);
  expect(taggedChats(all, 'untagged')).toEqual([cleared]);
  expect(taggedChats(all, '')).toEqual(all);
});

it('exports the chosen branch with labels, references and image markers but no internal payload', () => {
  const s: AiSession = {
    id: 'test',
    title: '原名',
    customTitle: '新名',
    customTags: ['海'],
    leaves: [2, 3],
    messages: [
      {
        role: 'user',
        id: 'q',
        content: '问题',
        images: [{ sessionId: 'private', position: 0, revision: 1, part: 0 }],
      },
      { role: 'system', id: 'tool', internal: true, content: '内部步骤' },
      { role: 'assistant', id: 'a', content: '旧回答' },
      {
        role: 'assistant',
        id: 'b',
        parent: 0,
        content: '另一答复',
        interruption: 'interrupted',
        citations: [
          { index: 1, bookKey: 'id', bookTitle: '书名', chapter: '第一章', locator: 'x', excerpt: '摘录' },
        ],
      },
    ],
  };
  const out = chatMarkdown(s, visibleMessages(s.messages, 3));
  for (const text of ['# 新名', '标签：海', '附图 1 张', '另一答复', '回答已中断', '《书名》· 第一章：摘录'])
    expect(out).toContain(text);
  for (const text of ['原名', 'private', '内部步骤', '旧回答']) expect(out).not.toContain(text);
});
