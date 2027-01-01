import { act } from 'react';
import { createRoot, type Root } from 'react-dom/client';
import { afterEach, beforeEach, expect, it, vi } from 'vitest';
import { bindCloudState, cloudState, resetCloudState, snapshotReceiver, type StateEdit } from '../api/cloudState';
import { libraryStorageKey } from '../api/client';
import type { CloudBook } from '../api/types';
import { activeDisplayRules } from '../reader/displayRules';
import { replaceNodes } from '../reader/replaceNodes';
import { enableRule, saveRuleOrder } from '../reader/ruleSelection';
import { saveSelectionPreferences, selectionPreferences } from '../reader/selectionPreferences';
import { chooseEngine, chosenEngine, customEngines, saveCustomEngines } from '../reader/selectionEngines';
import { referencePosition } from '../reader/referencePosition';
import { browserVoice, saveBrowserVoice } from '../reader/TtsControlBar';
import { speechLimit, speechLimitKey } from '../reader/speechMemory';
import { useBookOutline } from '../reader/useBookOutline';
import { useBookTranslation } from '../reader/useBookTranslation';
import type { FoliateBridge } from '../reader/foliateBridge';

const library = vi.hoisted(() => ({ libraryId: 'books', generation: 'v1', deviceId: 'writer' }));
const target = vi.hoisted(() => ({
  provider: 'custom', scope: 'edition-language-glossary', host: 'synthetic.invalid', model: '',
  sourceLang: 'en', targetLang: 'zh-CN',
}));
const layout = vi.hoisted(() => ({
  values: null as null | { mode: string; stacked: boolean },
  enabled: true, unverified: false,
  save: vi.fn(async (_patch: { mode: string; stacked: boolean }) => true),
}));
vi.mock('../api/client', () => ({
  libraryStorageKey: (name: string) => JSON.stringify([name, library.libraryId, library.generation]),
  api: {},
}));
vi.mock('../reader/useBookPreferences', () => ({
  useBookPreferences: () => ({ ...layout, ready: true, conflicts: [] }),
}));
vi.mock('../theme/sharedPreferences', () => ({
  useSharedPreferences: () => ({ checked: true, values: {}, conflicts: [] }),
}));
vi.mock('../reader/translationPreferences', () => ({
  serviceName: () => '', languageOverrides: () => ({}), translationTarget: async () => ({ ...target }),
}));

const book = { bookKey: 'book', fileSha256: 'sha', filePath: 'book.epub' } as CloudBook;
const remote: Record<string, string> = {};
const writes: StateEdit[] = [];
const saved = async (edits: StateEdit[]) => {
  writes.push(...edits);
  for (const { key, value } of edits) {
    if (value === null) delete remote[key];
    else remote[key] = value;
  }
  return Object.fromEntries(edits.map(({ key, value }) => [key, value]));
};
let root: Root;
const host = document.createElement('main');
const report = vi.fn();
const translate = vi.fn(async () => {});
const bridge = { current: { setTranslationMode: translate } as unknown as FoliateBridge };
let reader: ReturnType<typeof useBookTranslation>;
let outline: ReturnType<typeof useBookOutline>;
function Reader({ edition = book, menu = false }) {
  reader = useBookTranslation(edition, bridge, true, menu, report);
  outline = useBookOutline(edition);
  return null;
}
async function open(edition = book, menu = false) {
  await act(async () => root.render(<Reader edition={edition} menu={menu} />));
}
async function switchBrowser() {
  await cloudState.flush();
  act(() => root.unmount());
  resetCloudState();
  localStorage.clear();
  library.deviceId = 'new-reader';
  bindCloudState(library, remote, saved);
  root = createRoot(host);
}
beforeEach(() => {
  vi.stubGlobal('IS_REACT_ACT_ENVIRONMENT', true);
  root = createRoot(host);
  writes.length = 0;
  Object.keys(remote).forEach((key) => delete remote[key]);
  library.deviceId = 'writer';
  library.generation = 'v1';
  bindCloudState(library, remote, saved);
  layout.values = null;
  layout.enabled = true;
  layout.unverified = false;
  layout.save.mockImplementation(async (next) => {
    layout.values = next;
    return true;
  });
});
afterEach(() => {
  act(() => root.unmount());
  resetCloudState();
  localStorage.clear();
  vi.unstubAllGlobals();
  vi.restoreAllMocks();
  vi.clearAllMocks();
});

it('restores rule order, dictionary, selection authorization, narration and a separate reference cursor', async () => {
  const rules = [
    { id: 'a', data: { find: '甲', replacement: '乙', regex: false, book: null, translation: false } },
    { id: 'b', data: { find: '乙', replacement: '丙', regex: false, book: null, translation: false } },
  ];
  const render = () => replaceNodes(['甲'], activeDisplayRules(rules, '', false))[0]?.[1];
  const voiceKey = libraryStorageKey('speech.voice');
  localStorage.setItem(voiceKey, 'obsolete');
  localStorage.setItem(libraryStorageKey('display-rule:a'), '1');
  expect(browserVoice()).toBe('');
  expect(render()).toBeUndefined();
  enableRule('a', true);
  enableRule('b', true);
  saveRuleOrder(['b', 'a']);
  expect(render()).toBe('乙');
  const template = { name: '合成词典', id: 'custom-one', template: 'https://dict.invalid/?q={query}' };
  saveCustomEngines([template]);
  chooseEngine(template.id);
  const preferences = { mark: true, translation: { destination: 'a'.repeat(64), label: 'synthetic' } };
  saveSelectionPreferences(preferences);
  saveBrowserVoice('selected-system-voice');
  cloudState.setItem(speechLimitKey(), '2');
  const ref = referencePosition(book);
  ref.save('epubcfi(/6/4)');
  expect(localStorage.getItem(voiceKey)).toBe('obsolete');
  await switchBrowser();
  expect(render()).toBe('乙');
  expect(chosenEngine(customEngines())).toBe(template.id);
  expect(customEngines()).toEqual([template]);
  expect(selectionPreferences()).toEqual(preferences);
  expect(browserVoice()).toBe('selected-system-voice');
  expect(speechLimit()).toBe(2);
  expect(referencePosition(book).read('')).toBe('epubcfi(/6/4)');
  expect(referencePosition({ ...book, fileSha256: 'other' }).read('')).toBe('');
  expect(localStorage.length).toBe(0);
  saveRuleOrder(['a', 'b']);
  await switchBrowser();
  expect(render()).toBe('丙');
  enableRule('a', false);
  await switchBrowser();
  expect(render()).toBeUndefined();
});

it('uses the cloud outline in a new browser and clears only this edition on reset', async () => {
  const edition = { ...book, fileSha256: 'other' };
  const rows = [{ label: '第一章', href: 'ch1.xhtml', rank: 1, fraction: 0 }];
  const applied = { name: '分章', rows };
  await open();
  act(() => outline[1](applied));
  await switchBrowser();
  const count = writes.length;
  await open();
  expect(outline[0]).toEqual(applied);
  await open(edition);
  expect(outline[0]).toBeUndefined();
  await open();
  expect(outline[0]).toEqual(applied);
  expect(writes).toHaveLength(count);
  const changes = snapshotReceiver();
  act(() => { changes({ 'epub-outline:["book","sha"]': null }); });
  expect(outline[0]).toBeUndefined();
  expect(writes).toHaveLength(count);
});

it('only saves the resume grant beside an existing book layout, restores cached-only and never echoes hydration', async () => {
  await open(book, true);
  await act(async () => { await reader.choose('sentence'); });
  act(() => reader.setResume('cached'));
  await switchBrowser();
  expect(remote['epub-translation:["book","sha"]']).toBe(JSON.stringify({
    resume: 'cached', scope: target.scope, active: true,
  }));
  const count = writes.length;
  await open();
  expect(reader.session).toMatchObject({ mode: 'sentence', cachedOnly: true, resume: 'cached' });
  expect(translate).toHaveBeenLastCalledWith('sentence', expect.anything(), expect.objectContaining({ cachedOnly: true }));
  expect(writes).toHaveLength(count);
  expect(layout.save).toHaveBeenCalledTimes(1);
  await switchBrowser();
  await open({ ...book, fileSha256: 'different' });
  expect(reader.session.mode).toBe('off');
  expect(writes).toHaveLength(count);
});

it('needs confirmation for automatic use and never activates an old grant after a destination change', async () => {
  const confirm = vi.spyOn(window, 'confirm').mockReturnValueOnce(false).mockReturnValueOnce(true);
  await open(book, true);
  await act(async () => { await reader.choose('parallel'); });
  act(() => reader.setResume('automatic'));
  expect(reader.session.resume).toBe('manual');
  act(() => reader.setResume('automatic'));
  expect(confirm).toHaveBeenCalledTimes(2);
  await switchBrowser();
  await open();
  expect(reader.session).toMatchObject({ mode: 'parallel', resume: 'automatic' });
  await switchBrowser();
  const before = target.scope;
  target.scope = 'other-glossary';
  try {
    await open();
    expect(reader.session).toMatchObject({ mode: 'off', resume: 'manual' });
  } finally {
    target.scope = before;
  }
  await switchBrowser();
  await open();
  expect(reader.session).toMatchObject({ mode: 'off', resume: 'manual' });
  expect(remote['epub-translation:["book","sha"]']).toBeUndefined();
});

it('only stores fallback layout for confirmed converted files, never on a failed lookup', async () => {
  layout.enabled = false;
  await open(book, true);
  await act(async () => { await reader.choose('sentence'); });
  expect(writes).toHaveLength(0);
  expect(reader.session.mode).toBe('off');
  layout.unverified = true;
  await open(book, true);
  await act(async () => { await reader.choose('sentence'); });
  await act(async () => { await reader.setStacked(true); });
  await switchBrowser();
  await open();
  expect(reader.preferred).toBe('sentence');
  expect(reader.session.stacked).toBe(true);
  expect(reader.session.mode).toBe('off');
  expect(layout.save).not.toHaveBeenCalled();
});

it('does not bind outlines or grants to an unknown edition', async () => {
  const unknown = { ...book, fileSha256: null };
  await open(unknown, true);
  expect(() => outline[1]({ name: '分章', rows: [] })).toThrow(/原件版本/);
  await act(async () => { await reader.choose('sentence'); });
  referencePosition(unknown).save('epubcfi(/6/4)');
  expect(referencePosition(unknown).read('')).toBe('');
  await cloudState.flush();
  expect(layout.save).not.toHaveBeenCalled();
  expect(writes).toHaveLength(0);
});

it('restores an outline larger than a MiB with all long titles in a new browser', async () => {
  const rows = Array.from({ length: 4200 }, (_, i) => ({
    label: '第' + i + '章 ' + '题'.repeat(230), href: 'ch' + i + '.xhtml', rank: 1, fraction: i / 4200,
  }));
  expect(JSON.stringify(rows).length).toBeGreaterThan(1048576);
  await open();
  act(() => outline[1]({ name: '大书', rows }));
  await switchBrowser();
  await open();
  expect(outline[0]?.rows).toEqual(rows);
});
