import type { Cabinet, CabinetLibrary, CabinetSeries, Placement } from '../api/cabinets';
import type { CloudBook } from '../api/types';
import type { ShelfView } from './shelf';

export const shelfModes = { grid: '网格', list: '列表', cabinet: '书柜' };
export type ShelfMode = keyof typeof shelfModes;
export function shelfMode(values: Record<string, unknown>): ShelfMode {
  return values.webShelfCabinetMode === true ? 'cabinet' : values.bookshelfListView === true ? 'list' : 'grid';
}
export function modePatch(mode: ShelfMode) {
  return mode === 'cabinet'
    ? { webShelfCabinetMode: true }
    : { webShelfCabinetMode: false, bookshelfListView: mode === 'list' };
}

export function recentCount(value: unknown): number | undefined {
  return typeof value === 'number' && Number.isSafeInteger(value) && value >= 0 ? value : undefined;
}

export function cabinetPosition(view: ShelfView) {
  return view === 'comic' ? 'webShelfComicCabinet' : 'webShelfBookCabinet';
}

export function cabinetView(data: CabinetLibrary | undefined, view: ShelfView, path: unknown, books: CloudBook[]) {
  const cabinets = data?.cabinets.filter((c) => c.shelf === view) ?? [];
  const [id, folder] = typeof path === 'string' ? path.split('/') : [];
  const cabinet = cabinets.find((c) => c.id === id);
  const series = cabinet?.series.find((f) => f.id === folder);
  const unfiled = id === 'unfiled';
  const bySeries = new Map<string, CloudBook[]>();
  let members = books;
  if (unfiled) {
    const filed = new Set(cabinets.flatMap((c) => Object.keys(c.places)));
    members = books.filter((b) => !filed.has(b.bookKey));
  } else if (cabinet) {
    members = books.filter((b) => {
      if (!Object.hasOwn(cabinet.places, b.bookKey)) return false;
      const place = cabinet.places[b.bookKey];
      const items = bySeries.get(place) ?? [];
      items.push(b);
      bySeries.set(place, items);
      return true;
    });
  }
  return {
    cabinets,
    cabinet,
    series,
    unfiled,
    bySeries,
    members: series ? (bySeries.get(series.id) ?? []) : members,
    // A dissolved series returns to its parent, a removed cabinet to All.
    path: unfiled ? 'unfiled' : cabinet ? cabinet.id + (series ? '/' + series.id : '') : '',
  };
}

export function memberChanges(
  cabinet: Cabinet,
  series: CabinetSeries | undefined,
  books: CloudBook[],
  selected: Set<string>,
): Placement[] {
  return books.flatMap(({ bookKey }) => {
    const member = series ? cabinet.places[bookKey] === series.id : Object.hasOwn(cabinet.places, bookKey);
    const include = selected.has(bookKey);
    if (member === include) return [];
    return [{ cabinetId: cabinet.id, bookKey, seriesId: include ? (series?.id ?? '') : series ? '' : null }];
  });
}

// Touching one mixed checkbox must not erase the other books' folder choices.
export type CabinetDraft = Record<string, 'keep' | null | string>;
export function bookChanges(cabinets: Cabinet[], keys: string[], draft: CabinetDraft): Placement[] {
  return cabinets.flatMap((c) => {
    if (!Object.hasOwn(draft, c.id)) return [];
    const target = draft[c.id];
    return keys.flatMap((bookKey) => {
      const previous = Object.hasOwn(c.places, bookKey) ? c.places[bookKey] : null;
      const seriesId = target === 'keep' ? (previous ?? '') : target;
      return seriesId === previous ? [] : [{ cabinetId: c.id, bookKey, seriesId }];
    });
  });
}
