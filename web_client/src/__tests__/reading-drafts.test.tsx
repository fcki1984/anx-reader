import { act } from 'react';
import { createRoot } from 'react-dom/client';
import { afterEach, beforeEach, expect, it, vi } from 'vitest';
import { libraryStorageKey } from '../api/client';
import { cloudState, resetCloudState } from '../api/cloudState';
import { useTextDraft } from '../api/useReadingDraft';
import { AnnotationDrafts, useAnnotationDraft } from '../reader/AnnotationDrafts';

beforeEach(() => {
  vi.stubGlobal('IS_REACT_ACT_ENVIRONMENT', true);
});
afterEach(() => {
  vi.unstubAllGlobals();
  resetCloudState();
  localStorage.clear();
  sessionStorage.clear();
});

const keyFor = (...parts: string[]) => libraryStorageKey('draft.' + JSON.stringify(parts));
const main = ['annotation', 'book', 'edition', 'thought', 'cfi', ''];
const initial = { text: '', chapter: '第一章', quote: '书中原句' };

function remote(key: string, value: string | null) {
  if (value === null) cloudState.removeItem(key);
  else cloudState.setItem(key, value);
  window.dispatchEvent(new CustomEvent('anx:cloud-state', { detail: [key] }));
}

it('restores text from the cloud only, scoped to the book, edition, reply and editor', async () => {
  const root = createRoot(document.createElement('div'));
  let draft!: ReturnType<typeof useTextDraft>;
  function Composer({ parts }: { parts: string[] }) {
    draft = useTextDraft('', ...parts);
    return null;
  }
  localStorage.setItem(keyFor(...main), '仅旧设备');
  try {
    await act(async () => root.render(<Composer parts={main} />));
    expect(draft[0]).toBe('');
    await act(async () => draft[1]('未提交'));
    expect(cloudState.getItem(keyFor(...main))).toBe('未提交');
    expect(localStorage.getItem(keyFor(...main))).toBe('仅旧设备');
    expect(sessionStorage.length).toBe(0);
    for (const parts of [
      ['annotation', 'book', 'edition', 'thought', 'cfi', 'reply'],
      ['annotation', 'book2', 'edition', 'thought', 'cfi', ''],
      ['annotation', 'book', 'edition2', 'thought', 'cfi', ''],
      ['ai', 'session', ''],
    ]) {
      await act(async () => root.render(<Composer parts={parts} />));
      expect(draft[0]).toBe('');
    }
    localStorage.clear();
    await act(async () => root.render(<Composer key="reopen" parts={main} />));
    expect(draft[0]).toBe('未提交');
  } finally {
    await act(async () => root.unmount());
  }
});

it('a late acknowledgement or edit reset cannot erase newer local or remote typing', async () => {
  const root = createRoot(document.createElement('div'));
  const parts = ['edit', 'book', 'note', '3'];
  const key = keyFor(...parts);
  let draft!: ReturnType<typeof useTextDraft>;
  function Composer() {
    draft = useTextDraft('原文', ...parts);
    return null;
  }
  try {
    await act(async () => root.render(<Composer />));
    await act(async () => draft[1]('第一稿'));
    const [, reset, acknowledge] = draft;
    await act(async () => draft[1]('第二稿'));
    await act(async () => acknowledge());
    expect(draft[0]).toBe('第二稿');
    const beforeRemote = draft[2];
    await act(async () => remote(key, '另一浏览器的新稿'));
    await act(async () => {
      reset('原文');
      beforeRemote();
    });
    expect(draft[0]).toBe('另一浏览器的新稿');
    expect(cloudState.getItem(key)).toBe('另一浏览器的新稿');
    await act(async () => draft[1](''));
    expect(cloudState.getItem(key)).toBe('');
    await act(async () => draft[2]());
    expect(cloudState.getItem(key)).toBeNull();
    expect(draft[0]).toBe('原文');
  } finally {
    await act(async () => root.unmount());
  }
});

it('lists only valid cloud annotations of this edition and opens the original quote or PDF region', async () => {
  const el = document.createElement('div');
  const root = createRoot(el);
  const onThought = vi.fn(),
    onRegion = vi.fn();
  const thought = keyFor(...main);
  const region = keyFor('annotation', 'book', 'edition', 'pdf-region', 'region-cfi', '');
  const reply = keyFor('annotation', 'book', 'edition', 'thought', 'cfi', 'reply-id');
  const data = (text: string) => JSON.stringify({ ...initial, text });
  const list = (fileSha256 = 'edition') => (
    <AnnotationDrafts book={{ bookKey: 'book', fileSha256 }} onThought={onThought} onRegion={onRegion} />
  );
  localStorage.setItem(thought, data('浏览器私有草稿'));
  cloudState.setItem(keyFor('thought', 'book', 'cfi', ''), '过时格式');
  cloudState.setItem(keyFor('annotation', 'book', 'edition', 'thought', 'broken', ''), '{');
  cloudState.setItem(keyFor('ai', 'book', '') + ':1-2-3-4', '会话的另一份草稿');
  cloudState.setItem(region, data('框内文字'));
  cloudState.setItem(reply, data('回复内容'));
  try {
    await act(async () => root.render(list()));
    expect(el.querySelectorAll('button')).toHaveLength(2);
    expect(el.textContent).not.toContain('过时格式');
    expect(el.textContent).not.toContain('浏览器私有草稿');
    for (const button of el.querySelectorAll('button')) button.click();
    expect(onRegion).toHaveBeenCalledWith('region-cfi');
    expect(onThought).toHaveBeenCalledWith({
      cfi: 'cfi',
      chapter: initial.chapter,
      quote: initial.quote,
      legacyDraftId: 'reply-id',
    });
    await act(async () => remote(thought, data('刚写的想法')));
    expect(el.textContent).toContain('刚写的想法');
    await act(async () => remote(thought, null));
    expect(el.textContent).not.toContain('刚写的想法');
    await act(async () => root.render(list('replacement')));
    expect(el.textContent).toBe('');
  } finally {
    await act(async () => root.unmount());
  }
});

it('retains the selection, color and reference as one draft and clears only a submitted copy', async () => {
  const root = createRoot(document.createElement('div'));
  let draft!: ReturnType<typeof useAnnotationDraft>;
  function Composer() {
    draft = useAnnotationDraft('book', 'edition', 'thought', 'cfi', initial);
    return null;
  }
  try {
    await act(async () => root.render(<Composer />));
    const patch = { text: '笔记', color: 'abcdef', referenceJson: '{"cfi":"出处"}' };
    await act(async () => draft[1](patch));
    const key = keyFor(...main);
    expect(JSON.parse(cloudState.getItem(key)!)).toEqual({ ...initial, ...patch });
    const submitted = draft[2];
    await act(async () => remote(key, JSON.stringify({ ...initial, ...patch, text: '别处续写' })));
    await act(async () => submitted());
    expect(draft[0].text).toBe('别处续写');
    await act(async () => draft[2]());
    expect(draft[0]).toEqual(initial);
    expect(draft[3]).toBe(false);
  } finally {
    await act(async () => root.unmount());
  }
});
