import { encodeComicProgress } from './locators';

export type ComicLocation = { page: number; fraction: number; second: boolean };

export function comicPosition(
  location: ComicLocation,
  count: number,
  split: boolean,
  strip: boolean,
  atEnd: boolean,
) {
  const { page, second } = location;
  // Retain the five-field locator. In split mode the two reading stops are
  // the start and midpoint of the same physical page, including RTL books.
  const fraction = strip ? location.fraction : split && second ? 0.5 : 0;
  const read = strip
    ? page === count && atEnd ? count : page - 1 + Math.min(fraction, 0.999999)
    : split && !second ? page - 0.5 : page;
  return { lastReadPosition: encodeComicProgress(page, count, fraction), readingPercentage: read / count };
}

export function stripAtEnd(tile: HTMLElement | null, root: HTMLElement | null) {
  return !!tile && !!root && tile.offsetHeight > 0 && root.clientHeight > 0 &&
    root.scrollTop + root.clientHeight >= tile.offsetTop + tile.offsetHeight - 1;
}
