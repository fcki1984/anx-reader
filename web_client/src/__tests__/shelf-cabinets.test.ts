import { expect, it } from 'vitest';
import type { Cabinet, CabinetLibrary } from '../api/cabinets';
import type { CloudBook } from '../api/types';
import { bookChanges, cabinetView, memberChanges, modePatch, recentCount, shelfMode } from '../utils/cabinets';

const books = ['one', 'two', 'three', 'four'].map((bookKey) => ({ bookKey }) as CloudBook);
const one: Cabinet = {
  id: 'first',
  shelf: 'book',
  name: '读过',
  places: { one: 'f', two: '', three: 'other', trash: 'f' },
  series: [
    { id: 'f', name: '一', order: [] },
    { id: 'other', name: '二', order: [] },
  ],
};
const two: Cabinet = {
  id: 'second',
  shelf: 'book',
  name: '旅行',
  places: { one: 'another' },
  series: [{ id: 'another', name: '一', order: [] }],
};
const data: CabinetLibrary = {
  revision: 10,
  cabinets: [one, two, { id: 'comic', name: '读过', shelf: 'comic', places: { manga: '' }, series: [] }],
};
const change = (bookKey: string, seriesId: string | null, cabinetId = 'first') => ({
  bookKey,
  cabinetId,
  seriesId,
});

it('preserves classic modes on existing libraries and never toggles the native view when choosing cabinets', () => {
  expect(shelfMode({})).toBe('grid');
  expect(shelfMode({ bookshelfListView: true })).toBe('list');
  expect(modePatch('cabinet')).toEqual({ webShelfCabinetMode: true });
  for (const mode of ['grid', 'list', 'cabinet'] as const) {
    expect(shelfMode({ ...{ bookshelfListView: true, webShelfCabinetMode: true }, ...modePatch(mode) })).toBe(mode);
  }
  for (const invalid of [-1, 0.5, NaN, Infinity, '6', undefined, null, Number.MAX_SAFE_INTEGER + 1])
    expect(recentCount(invalid)).toBeUndefined();
  expect(recentCount(0)).toBe(0);
  expect(recentCount(6000)).toBe(6000);
});

it('counts active books once and restores a deleted series to its cabinet, a missing or foreign cabinet to All', () => {
  const view = (path: string) => cabinetView(data, 'book', path, books);
  expect(view('').members).toEqual(books);
  expect(view('').cabinets).toEqual([one, two]);
  expect(view('unfiled').members).toEqual([books[3]]);
  expect(view('first').members).toEqual(books.slice(0, 3));
  expect(view('first').bySeries.get('')).toEqual([books[1]]);
  expect(view('first/f').members).toEqual([books[0]]);
  expect(view('second/another').members).toEqual([books[0]]);
  expect(view('first/another').path).toBe('first');
  expect(view('first/missing').members).toEqual(books.slice(0, 3));
  expect(view('comic').path).toBe('');
  expect(view('removed').members).toEqual(books);
  expect(cabinetView(data, 'comic', 'first', []).cabinets.map((c) => c.id)).toEqual(['comic']);
});

it('cabinet and series picks have distinct removal semantics and never touch trash or unrelated choices', () => {
  expect(memberChanges(one, undefined, books, new Set(['one', 'three', 'four']))).toEqual([
    change('two', null),
    change('four', ''),
  ]);
  expect(memberChanges(one, one.series[0], books, new Set(['two', 'four']))).toEqual([
    change('one', ''),
    change('two', 'f'),
    change('four', 'f'),
  ]);
  expect(memberChanges(one, one.series[0], books, new Set(['one']))).toEqual([]);
  expect(memberChanges(one, one.series[0], books, new Set(['one', 'three']))).toEqual([change('three', 'f')]);
});

it('bulk changes preserve mixed series positions unless a specific destination is chosen', () => {
  const keys = books.map((b) => b.bookKey);
  expect(bookChanges(data.cabinets, keys, {})).toEqual([]);
  expect(bookChanges(data.cabinets, keys, { first: 'keep' })).toEqual([change('four', '')]);
  expect(bookChanges(data.cabinets, keys, { first: 'f' })).toEqual([
    change('two', 'f'),
    change('three', 'f'),
    change('four', 'f'),
  ]);
  expect(bookChanges(data.cabinets, keys, { first: 'keep', second: null })).toEqual([
    change('four', ''),
    change('one', null, 'second'),
  ]);
  expect(bookChanges(data.cabinets, ['one'], { first: '', second: 'another' })).toEqual([change('one', '')]);
});
