import type { RuleResult } from '../reader/displayRules.worker';
import { useReaderRules } from '../reader/useReaderRules';
import { cloudState, resetCloudState } from '../api/cloudState';
import { QueryClient, QueryClientProvider } from '@tanstack/react-query';
import { act, useEffect } from 'react';
import { createRoot } from 'react-dom/client';
import { afterEach, beforeEach, expect, it, vi } from 'vitest';
import { api, libraryStorageKey } from '../api/client';
import type { ReadingDataItem } from '../api/types';
import { activeDisplayRules, displayEdits, previewEdits, ruleScope } from '../reader/displayRules';
import { nextChapterHref, outlinePreviewRows, type Outline } from '../reader/epubOutline';
import { useEpubLocation } from '../reader/useEpubLocation';
import type { FoliateBridge } from '../reader/foliateBridge';
import { ReadingRulesPanel } from '../reader/ReadingRulesPanel';
import { replaceNodes, type DisplayRule, type ReplacementBudget } from '../reader/replaceNodes';
import { enableRule, orderedRules, ruleEnabled, saveRuleOrder, swapRules } from '../reader/ruleSelection';

const first: ReadingDataItem<DisplayRule> = {
  id: 'a',
  data: { find: '甲', replacement: '乙', regex: false, book: null, translation: false },
};
const second = { id: 'b', data: { ...first.data, find: '乙', replacement: '丙' } };
const hidden = { id: 'other', data: { ...second.data, book: 'another', replacement: '错' } };
const conflict = { id: 'conflict', data: { ...first.data, replacement: '错' }, hasConflict: true };
const translated = { id: 'translated', data: { ...first.data, translation: true, replacement: '译' } };
const host = document.createElement('div');
let root: ReturnType<typeof createRoot>, client: QueryClient;
const button = (label: string) =>
  Array.from(host.querySelectorAll('button')).find(
    (el) => (el.getAttribute('aria-label') ?? el.textContent) === label,
  )!;
const click = (label: string) => act(async () => button(label).click());
beforeEach(() => {
  vi.stubGlobal('IS_REACT_ACT_ENVIRONMENT', true);
  root = createRoot(host);
  client = new QueryClient({ defaultOptions: { queries: { retry: false, staleTime: Infinity } } });
  client.setQueryData(['ruleBooks'], []);
});
afterEach(async () => {
  await act(async () => root.unmount());
  client.clear();
  vi.restoreAllMocks();
  vi.unstubAllGlobals();
  resetCloudState();
  localStorage.clear();
});

it('keeps hidden slots and new server definitions while ignoring removed, duplicate or corrupt saved IDs', () => {
  const items = [first, hidden, conflict, second];
  swapRules(items, 'a', 'b');
  expect(orderedRules(items)).toEqual([second, hidden, conflict, first]);
  expect(items).toEqual([first, hidden, conflict, second]);
  const updated = { id: 'a', data: { ...first.data, replacement: '改' } };
  expect(orderedRules([translated, updated, second])).toEqual([second, updated, translated]);
  saveRuleOrder(['gone', 'b', 'b']);
  expect(orderedRules(items)).toEqual([second, first, hidden, conflict]);
  cloudState.setItem(libraryStorageKey('display-rule-order'), 'broken');
  expect(orderedRules(items)).toEqual(items);
});

it('shares priority, scope and conflict filtering across source, translation and a trial without enabling it', () => {
  const items = [conflict, first, hidden, second, translated];
  for (const item of items) enableRule(item.id, true);
  const run = (book: string, translation = false, trial?: string) =>
    replaceNodes(['甲'], activeDisplayRules(items, book, translation, trial))[0]?.[1];
  expect(run('mine')).toBe('丙');
  expect(run('another')).toBe('错');
  expect(run('mine', true)).toBe('译');
  swapRules(items, 'a', 'b');
  expect(run('mine')).toBe('乙');
  enableRule('a', false);
  expect(run('mine')).toBeUndefined();
  expect(run('mine', false, 'a')).toBe('乙');
  expect(ruleEnabled('a')).toBe(false);
  expect(run('mine', false, 'conflict')).toBeUndefined();
});

it('refreshes only the current book for a local edit and all readers when narrowing a library rule', async () => {
  const local = { ...first, data: { ...first.data, book: 'scope' }, revision: '1' };
  const global = { ...second, revision: '2' };
  const saved = { kind: 'replacements', items: [local, global] };
  client.setQueryData(['readingData', 'replacements'], saved);
  client.setQueryData(['ruleScope', 'mine'], 'scope');
  vi.spyOn(api, 'listReadingData').mockResolvedValue(saved);
  const write = vi.spyOn(api, 'upsertReadingData').mockResolvedValue({
    ok: true, seq: 3, kind: 'replacements', id: 'b', data: second.data,
  });
  const refresh = vi.fn();
  await act(async () => root.render(
    <QueryClientProvider client={client}>
      <ReadingRulesPanel bookKey="mine" onRefresh={refresh} />
    </QueryClientProvider>,
  ));
  await act(async () => host.querySelector<HTMLInputElement>('[aria-label="启用 甲"]')!.click());
  expect(refresh).toHaveBeenLastCalledWith('mine');
  await act(async () => host.querySelector<HTMLInputElement>('[aria-label="启用 乙"]')!.click());
  expect(refresh).toHaveBeenLastCalledWith(null);
  await click('下移 甲');
  expect(refresh).toHaveBeenLastCalledWith(null);
  await click('编辑');
  const select = host.querySelector<HTMLSelectElement>('[aria-label="替换范围"]')!;
  expect(select.value).toBe('');
  await act(async () => {
    select.value = 'scope';
    select.dispatchEvent(new Event('change', { bubbles: true }));
  });
  expect(refresh).toHaveBeenCalledTimes(3);
  await click('保存规则');
  expect(write).toHaveBeenCalledWith('replacements', 'b', { ...second.data, book: 'scope' }, '2');
  expect(refresh).toHaveBeenCalledTimes(4);
  expect(refresh).toHaveBeenLastCalledWith(null);
});

it('moves from a proposal without pinning its rule to the top or writing cloud data, with identical live and trial output', async () => {
  const items = [first, conflict, second];
  for (const item of items) enableRule(item.id, true);
  client.setQueryData(['readingData', 'replacements'], { kind: 'replacements', items });
  const save = vi.spyOn(api, 'upsertReadingData');
  const refresh = vi.fn();
  const call = vi.fn().mockResolvedValue(['甲']);
  stubWorker();
  await act(async () =>
    root.render(
      <QueryClientProvider client={client}>
        <ReadingRulesPanel targetId="b" bridge={{ call } as unknown as FoliateBridge} onRefresh={refresh} />
      </QueryClientProvider>,
    ),
  );
  expect(button('上移 甲').disabled).toBe(true);
  expect(button('下移 乙').disabled).toBe(true);
  expect(button('上移 乙').closest('[aria-current=true]')).not.toBeNull();
  await click('预览当前顺序');
  expect(host.textContent).toContain('甲 → 丙');
  await click('上移 乙');
  expect(refresh).toHaveBeenCalledOnce();
  expect(button('上移 乙').disabled).toBe(true);
  expect(host.textContent).not.toContain('甲 → 丙');
  await click('预览当前顺序');
  expect(host.querySelectorAll('[role=status]')[1].textContent).toContain('甲 → 乙');
  expect(await displayEdits(['甲'], items, 'book')).toEqual([[0, '乙', []]]);
  await click('下移 乙');
  expect(await displayEdits(['甲'], items, 'book')).toEqual([[0, '丙', []]]);
  expect(save).not.toHaveBeenCalled();
});

const rows = [
  ['上卷', 'one', 1],
  ['同名', 'start', 3],
  ['小节', 'child', 4],
  ['别名', 'start', 3],
  ['其下', 'nested', 4],
  ['结尾', 'end', 3],
  ['下卷', 'two', 1],
  ['同名', 'other', 3],
].map(([label, href, rank], index) => ({
  label: String(label),
  href: String(href),
  rank: Number(rank),
  fraction: index / 8,
}));

it('updates both current chapter labels without navigation and restores each original despite a late reply', async () => {
  type Heading = { chapterTitle: string; chapterHref: string };
  const pending: Array<(heading: Heading) => void> = [];
  const frames = ['first', 'second'].map((name) => {
    const call = vi.fn(async (_command: string, chapters: Outline['rows']) => {
      if (!chapters.length) return null;
      if (chapters[0].label === 'late') return new Promise<Heading>((resolve) => pending.push(resolve));
      return { chapterTitle: 'new-' + name, chapterHref: 'new-href-' + name };
    });
    return { name, call, bridge: { current: { call } as unknown as FoliateBridge } };
  });
  const error = vi.fn();
  function Pane({ index, outline }: { index: number; outline?: Outline }) {
    const { name, bridge } = frames[index];
    const [location, relocate] = useEpubLocation(bridge, true, outline, error);
    useEffect(() => {
      relocate({ cfi: 'anchor-' + name, percentage: 0, chapterTitle: name, chapterHref: 'href-' + name });
    }, [name, relocate]);
    return <span>{[location?.cfi, location?.chapterTitle, location?.chapterHref].join('/')}</span>;
  }
  const render = (outline?: Outline) => act(async () =>
    root.render(<><Pane index={0} outline={outline} /><Pane index={1} outline={outline} /></>),
  );
  await render();
  const before = host.textContent;
  await render({ name: 'applied', rows });
  for (const { name } of frames) expect(host.textContent).toContain('anchor-' + name + '/new-' + name + '/new-href-' + name);
  await render({ name: 'old', rows: [{ ...rows[0], label: 'late' }] });
  await render();
  expect(pending).toHaveLength(2);
  await act(async () => pending.forEach((resolve) => resolve({ chapterTitle: 'stale', chapterHref: 'stale' })));
  expect(host.textContent).toBe(before);
  for (const { name, call } of frames) {
    expect(host.textContent).toContain('anchor-' + name + '/' + name + '/href-' + name);
    expect(call.mock.calls.map(([method]) => method)).toEqual(Array(4).fill('__anxChapters'));
    expect(call).toHaveBeenLastCalledWith('__anxChapters', []);
  }
  expect(error).not.toHaveBeenCalled();
});

it('bounds volumes at their sibling and chapters at the next distinct link, including ancestor siblings', () => {
  const entries = outlinePreviewRows(rows);
  expect(entries.map((r) => r.parent)).toEqual([
    '',
    '上卷',
    '上卷 › 同名',
    '上卷',
    '上卷 › 别名',
    '上卷',
    '',
    '下卷',
  ]);
  expect(entries.map((_, i) => nextChapterHref(entries, i))).toEqual([
    'two',
    'end',
    'start',
    'end',
    'end',
    'two',
    null,
    null,
  ]);
});

it('requests detached text only on demand, ignores stale replies and preserves the outline until explicitly applied', async () => {
  client.setQueryData(['readingData', 'chapters'], { kind: 'chapters', items: [] });
  let resolve!: (value: string) => void;
  const call = vi
    .fn()
    .mockResolvedValueOnce(JSON.stringify(rows))
    .mockImplementationOnce(
      () =>
        new Promise<string>((done) => {
          resolve = done;
        }),
    )
    .mockResolvedValueOnce('下卷正文')
    .mockResolvedValueOnce('  ')
    .mockRejectedValueOnce(Error('failed'));
  const onOutline = vi.fn();
  await act(async () =>
    root.render(
      <QueryClientProvider client={client}>
        <ReadingRulesPanel
          start="chapters"
          onOutline={onOutline}
          bridge={{ call } as unknown as FoliateBridge}
        />
      </QueryClientProvider>,
    ),
  );
  await click('预览目录');
  expect(call).toHaveBeenCalledOnce();
  await click('预览章头 · 上卷 › 同名');
  expect(call).toHaveBeenLastCalledWith('getChapterContentByHref', 'start', {
    maxChars: 802,
    nextHref: 'end',
  });
  await click('预览章头 · 下卷 › 同名');
  expect(call).toHaveBeenLastCalledWith('getChapterContentByHref', 'other', {
    maxChars: 802,
    nextHref: null,
  });
  await act(async () => resolve('迟到的上卷正文'));
  expect(host.textContent).toContain('下卷正文');
  expect(host.textContent).not.toContain('迟到');
  await click('预览章头 · 上卷');
  expect(host.textContent).toContain('没有可预览的文字');
  await click('预览章头 · 下卷');
  expect(host.textContent).toContain('无法读取章头');
  await click('关闭章头预览');
  expect(host.querySelector('[aria-label="章头预览"]')).toBeNull();
  expect(call.mock.calls.map(([method]) => method)).toEqual([
    'scanEpubOutline',
    ...Array(4).fill('getChapterContentByHref'),
  ]);
  expect(onOutline).not.toHaveBeenCalled();
  await click('应用到本书');
  expect(onOutline).toHaveBeenCalledWith({ name: '补齐目录', rows });
});

function stubWorker(stall?: string) {
  vi.stubGlobal('Worker', class {
    onmessage!: (event: { data: RuleResult }) => void;
    postMessage(job: { input: string[]; rules: DisplayRule[]; budget: ReplacementBudget }) {
      const input = [...job.input];
      let budget = job.budget;
      for (const rule of job.rules) {
        if (rule.find === stall) return;
        try {
          const next = { ...budget };
          const edits = replaceNodes(input, [rule], next);
          budget = next;
          edits.forEach(([i, value]) => { input[i] = value; });
          this.onmessage({ data: { edits, budget } });
        } catch (e) {
          this.onmessage({ data: { error: (e as Error).message } });
        }
      }
    }
    terminate() {}
  });
}

it('keeps large ordinary replacements and rolls back only a failing rule with its budget', async () => {
  stubWorker();
  const input = ['甲'.repeat(100001)];
  const report = vi.fn();
  expect(await previewEdits(input, [first.data, second.data], report)).toEqual([[0, '丙'.repeat(100001), []]]);
  expect(input[0]).toHaveLength(100001);
  expect(report).not.toHaveBeenCalled();
  const edits = await previewEdits(['甲'], [
    { ...first.data, replacement: '乙乙' },
    { ...second.data, regex: true, find: '[' },
    { ...second.data, regex: true, replacement: '$9' },
    { ...second.data, replacement: '新'.repeat(1000002) },
    { ...second.data, find: '乙乙', replacement: '丙' },
  ], report);
  expect(edits).toEqual([[0, '丙', [[0, 1, 0, 2], [0, 2, 0, 1]]]]);
  expect(report).toHaveBeenCalledWith(expect.stringMatching(/第2条.*第3条.*捕获组.*第4条.*过大/));
});

it('terminates a stalled rule and starts its successor from the last successful output', async () => {
  vi.useFakeTimers();
  try {
    stubWorker('slow');
    const report = vi.fn();
    const result = previewEdits(['甲'], [first.data, { ...first.data, find: 'slow' }, second.data], report);
    await vi.advanceTimersByTimeAsync(2001);
    expect(await result).toEqual([[0, '丙', []]]);
    expect(report).toHaveBeenCalledWith(expect.stringContaining('第2条替换规则（处理超时）'));
    const retry = previewEdits(['甲'], [{ ...first.data, find: 'slow' }, first.data], report, true);
    await vi.advanceTimersByTimeAsync(2001);
    expect(report).toHaveBeenCalledOnce();
    await vi.advanceTimersByTimeAsync(6000);
    expect(await retry).toEqual([[0, '乙', []]]);
  } finally {
    vi.useRealTimers();
  }
});

it('uses the server scope without Web Crypto and never widens a missing scope to all books', async () => {
  vi.stubGlobal('crypto', {});
  stubWorker();
  const get = vi.spyOn(api, 'getBook').mockResolvedValue(
    { replacementScope: 'another' } as Awaited<ReturnType<typeof api.getBook>>,
  );
  expect(await ruleScope('mine', { replacementScope: 'mine' })).toBe('mine');
  await expect(ruleScope('mine', {})).rejects.toThrow('本书');
  expect(get).not.toHaveBeenCalled();
  enableRule(first.id, true);
  enableRule(hidden.id, true);
  const items = [first, hidden];
  expect(await displayEdits(['甲'], items, 'another')).toEqual([[0, '错', []]]);
  get.mockRejectedValueOnce(Error('offline'));
  const report = vi.fn();
  expect(await displayEdits(['甲'], items, 'mine', false, report)).toEqual([[0, '乙', []]]);
  expect(report).toHaveBeenCalledWith(expect.stringContaining('只应用全库'));
});

it('offers a live retry that refreshes the rules and re-renders even if definitions did not change', async () => {
  stubWorker();
  const bad = { id: 'bad', data: { ...second.data, regex: true, replacement: '$9' } };
  const saved = { kind: 'replacements', items: [first, bad, second] };
  for (const { id } of saved.items) enableRule(id, true);
  client.setQueryData(['readingData', 'replacements'], saved);
  const get = vi.spyOn(api, 'listReadingData').mockResolvedValue(saved);
  let reader!: ReturnType<typeof useReaderRules>;
  function Probe() { reader = useReaderRules('mine'); return null; }
  let notice!: { message: string; label: string; onClick: () => void };
  window.addEventListener('anx:notice', (e) => { notice = (e as CustomEvent).detail; }, { once: true });
  await act(async () => root.render(<QueryClientProvider client={client}><Probe /></QueryClientProvider>));
  const signature = reader.signature;
  expect(await reader.edit(['甲'])).toEqual([[0, '丙', []]]);
  expect(notice.message).toContain('捕获组');
  expect(notice.label).toBe('重试');
  await act(async () => notice.onClick());
  expect(get).toHaveBeenCalledOnce();
  expect(reader.signature).not.toBe(signature);
});

it('keeps an explicitly chosen volume preview distinct from the opening chapter at the same link', () => {
  const entries = outlinePreviewRows([
    { ...rows[0], href: 'shared' }, { ...rows[1], href: 'shared' }, rows[5], rows[6],
  ]);
  expect(nextChapterHref(entries, 0)).toBe('two');
  expect(nextChapterHref(entries, 1)).toBe('end');
});

it('extends a chapter preview on demand, without splitting an emoji or navigating', async () => {
  client.setQueryData(['readingData', 'chapters'], { kind: 'chapters', items: [] });
  const start = '甲'.repeat(799);
  const call = vi.fn().mockResolvedValueOnce(JSON.stringify(rows))
    .mockResolvedValueOnce(start + '🙂续').mockResolvedValueOnce(start + '🙂续至最后一行');
  await act(async () => root.render(
    <QueryClientProvider client={client}>
      <ReadingRulesPanel start="chapters" bridge={{ call } as unknown as FoliateBridge} />
    </QueryClientProvider>,
  ));
  await click('预览目录');
  await click('预览章头 · 上卷');
  expect(host.querySelector('[aria-label="章头预览"] [role=status]')?.textContent).toBe(start);
  await click('查看整章');
  expect(call).toHaveBeenLastCalledWith('getChapterContentByHref', 'one', { nextHref: 'two' });
  expect(host.textContent).toContain('🙂续至最后一行');
  expect(button('查看整章')).toBeUndefined();
});
