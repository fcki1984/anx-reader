import { expect, it } from 'vitest';
import { modelContext } from '../api/context';
it('compresses only the prompt, preserving the transcript and its citations', () => {
  const source = [
    { id: '1', role: 'user' as const, content: 'first' },
    { id: '2', role: 'assistant' as const, content: 'second', citations: [] },
    { id: '3', role: 'user' as const, content: 'third' },
  ];
  const original = JSON.stringify(source);
  const prompt = modelContext(source, { throughId: '2', text: 'earlier' });
  expect(prompt).toEqual([{ role: 'user', content: '上文摘要\nearlier\n\n当前问题\nthird' }]);
  expect(JSON.stringify(source)).toEqual(original);
  for (const summary of [
    { throughId: 'gone', text: 'old' },
    { throughId: '2', text: ' ' },
  ]) {
    expect(modelContext(source, summary)).toEqual(modelContext(source));
  }
});
