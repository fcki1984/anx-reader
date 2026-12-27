import { webcrypto, createHash } from 'node:crypto';
import { afterEach, expect, it, vi } from 'vitest';
import { bundled, fontWire, selectedFont } from '../components/ExcerptShareModalAssets';
import { firstHref, tocId, taggedCfi, tocThoughtId } from '../reader/tocThought';
import { discussionIndex } from '../reader/ChapterDiscussion';
import type { CloudNote } from '../api/types';

afterEach(() => vi.unstubAllGlobals());

it('round trips the native built-in family and never interprets a private path as a font', () => {
  const name =
    'anxFont_' + createHash('sha1').update('SourceHanSerifSC-Regular.otf').digest('hex').slice(0, 12);
  expect(bundled).toBe(name);
  expect(selectedFont(undefined)).toBe(name);
  expect(selectedFont(fontWire(name))).toBe(name);
  expect(JSON.parse(fontWire(name))).toEqual({ name });
  expect(selectedFont(fontWire('system'))).toBe('system');
  expect(selectedFont(JSON.stringify({ name: 'file:///tmp/one.ttf', path: 'local.ttf' }))).toBe(name);
});

it('keeps homonymous chapters and containers independent, including a CFI with a final assertion', async () => {
  vi.stubGlobal('crypto', webcrypto);
  const a = { label: ' 渡口 ', href: 'part.xhtml#a', level: 1 };
  const b = { ...a, href: 'part.xhtml#b' };
  const volume = { label: '第一卷', level: 0, href: '', subitems: [a, b] };
  expect(firstHref(volume)).toBe(a.href);
  const ids = await Promise.all([[volume], [volume, a], [volume, b]].map(tocThoughtId));
  expect(new Set(ids).size).toBe(3);
  const cfi = taggedCfi('epubcfi(/6/2!/4/6[b])', ids[1]);
  expect(cfi).toBe('epubcfi(/6/2!/4/6[b;vnd.anx.toc=' + ids[1] + '])');
  expect(tocId(cfi)).toBe(ids[1]);
  const post = { type: 'thought:v1:user:first', cfi, readerNote: 'text' } as CloudNote;
  expect(
    discussionIndex([
      post,
      { ...post, type: 'thought:v1:ai:second:first' },
      { ...post, isDeleted: true },
      { ...post, type: 'bookmark' },
      { ...post, readerNote: ' ' },
      { ...post, cfi: taggedCfi('epubcfi(/6/2!/4/6[b])', ids[0]) },
    ]),
  ).toEqual(
    new Map([
      [ids[1], { count: 2, cfi }],
      [ids[0], { count: 1, cfi: taggedCfi('epubcfi(/6/2!/4/6[b])', ids[0]) }],
    ]),
  );
});
