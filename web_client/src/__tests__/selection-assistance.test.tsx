import { act, StrictMode } from 'react';
import { createRoot } from 'react-dom/client';
import { afterEach, beforeEach, expect, it, vi } from 'vitest';
import { resetCloudState } from '../api/cloudState';
import { SelectionResult } from '../reader/SelectionResult';
import { explainText } from '../reader/explainText';

const requests: Record<string, unknown>[] = [];
let scope = 'original';
const source = '甲乙丙';
const host = document.createElement('main');
let root: ReturnType<typeof createRoot>;

beforeEach(() => {
  root = createRoot(host);
  scope = 'original';
  vi.stubGlobal('IS_REACT_ACT_ENVIRONMENT', true);
  vi.stubGlobal('fetch', async (url: string, init?: RequestInit) => {
    if (url.startsWith('/api/translate/profile')) {
      return Response.json({ provider: 'microsoft', scope, destination: 'fixture', sourceLang: 'zh-CN', targetLang:'en-US' });
    }
    if (!init?.body) return Response.json({ values: {}, conflicts: [] });
    requests.push(JSON.parse(String(init.body)));
    if (url.endsWith('explain')) return Response.json({ explanation: 'meaning' });
    return Response.json(requests.length === 1 ? {
      translation: '', translations: [''], failedIndices: [0],
      parts: [{ source: '甲', translation: 'A' }, { source: '乙', translation: '' }, { source: '丙', translation: 'C' }],
    } : { translation: 'B', translations: ['B'] });
  });
});
afterEach(() => {
  act(() => root.unmount());
  requests.length = 0;
  resetCloudState();
  vi.restoreAllMocks();
  vi.unstubAllGlobals();
});

const show = () => act(async () => root.render(<StrictMode>
  <SelectionResult bookKey="book" source={source} explain={false} rules={async () => []} onClose={vi.fn()} />
</StrictMode>));
const retry = () => act(async () => [...host.querySelectorAll('button')]
  .find(el => el.textContent === '仅重试未译段落')!.click());

it('shows missing positions with their sources and resends only the missing part', async () => {
  await show();
  expect(requests).toHaveLength(1);
  expect(requests[0].texts).toEqual([source]);
  expect(host.querySelector('ol')?.textContent).toContain('未译，以下为原文乙');
  expect(host.querySelector('ol')?.textContent).toContain('译文A');
  expect(host.querySelector('ol')?.textContent).toContain('译文C');
  expect(host.querySelector('[title="试听译文"]')).toBeNull();
  await retry();
  expect(requests).toHaveLength(2);
  expect(requests[1].texts).toEqual(['乙']);
  expect(host.querySelector('ol')).toBeNull();
  expect(host.textContent).toContain('ABC');
  expect(host.querySelector('[title="试听译文"]')).toBeTruthy();
});

it('does not combine translations across a changed profile', async () => {
  await show();
  scope = 'new-glossary';
  await retry();
  expect(requests).toHaveLength(1);
  expect(host.querySelector('[role=alert]')?.textContent).toContain('已变更');
  expect(host.querySelector('ol')?.textContent).toContain('译文C');
});

it('keeps the original selected text once and passes exact PDF neighbours even with identical words', async () => {
  const text = '𠮷\n' + '很'.repeat(40000);
  await explainText(text, 'book', '前 ' + text.replace('\n', ' ') + ' 后');
  expect(requests[0]).toMatchObject({ text, context: { before: '前', after: '后' } });
  await explainText('the', 'book', {before: 'the dog and', after: 'bird'});
  expect(requests[1]).toMatchObject({ text: 'the', context: { before: 'the dog and', after: 'bird' } });
});

it('retries display rules locally on an incomplete translation without another provider call', async () => {
  const rules = vi.fn().mockRejectedValueOnce(Error('offline')).mockResolvedValue([]);
  await act(async () => root.render(<SelectionResult bookKey="book" source={source} explain={false}
    rules={rules} onClose={vi.fn()} />));
  expect(host.querySelector('ol')?.textContent).toContain('译文A');
  expect(host.textContent).toContain('未能读取替换规则');
  await act(async () => [...host.querySelectorAll('button')].find(el => el.textContent === '重试替换')!.click());
  expect(rules).toHaveBeenCalledTimes(2);
  expect(requests).toHaveLength(1);
  expect(host.textContent).not.toContain('未能读取替换规则');
  expect(host.querySelector('ol')?.textContent).toContain('译文C');
  await retry();
  expect(requests[1].texts).toEqual(['乙']);
  expect(host.textContent).toContain('ABC');
});
