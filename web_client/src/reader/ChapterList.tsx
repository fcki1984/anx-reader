import { memo, useLayoutEffect, useMemo, useRef, useState, type ReactNode } from 'react';

// Keep native scrolling, wrapping and keyboard navigation. Leave a sized
// placeholder for each group that leaves the window, including wrapped titles.
const groupSize = 16;
const estimatedHeight = 44;

type Chapters<T> = {
  items: T[];
  render: (item: T, index: number) => ReactNode;
};

function Group<T>({ items, render, index }: Chapters<T> & { index: number }) {
  const start = index * groupSize;
  return (
    <div data-chapter-group={index}>
      {items.slice(start, start + groupSize).map((item, i) => render(item, start + i))}
    </div>
  );
}

const ChapterGroup = memo(Group) as typeof Group;

export function ChapterList<T>({ items, current, render }: Chapters<T> & { current?: T }) {
  const scroller = useRef<HTMLDivElement>(null);
  const target = useMemo(() => (current == null ? 0 : Math.max(0, items.indexOf(current))), [items, current]);
  const groups = Math.ceil(items.length / groupSize);
  const heights = useMemo(() => new Map<number, number>(), [items]);
  const [center, setCenter] = useState(() => Math.floor(target / groupSize));
  const [radius, setRadius] = useState(2);
  const visible = Math.min(center, groups - 1);

  useLayoutEffect(() => {
    const el = scroller.current!;
    const size = () =>
      setRadius(Math.max(2, Math.ceil(el.clientHeight / (2 * groupSize * estimatedHeight)) + 1));
    size();
    if (typeof ResizeObserver === 'undefined') return;
    const observer = new ResizeObserver(size);
    observer.observe(el);
    return () => observer.disconnect();
  }, []);
  useLayoutEffect(() => {
    const el = scroller.current!;
    for (const group of el.querySelectorAll<HTMLElement>('[data-chapter-group]')) {
      heights.set(Number(group.dataset.chapterGroup), group.offsetHeight);
    }
  }, [visible, radius, heights]);
  useLayoutEffect(() => {
    if (!current || !groups) return;
    const el = scroller.current!;
    const group = Math.floor(target / groupSize);
    setCenter(group);
    const row = el.querySelector<HTMLElement>('[aria-current="location"]');
    // Keep the surrounding page and any reader behind a dialog stationary.
    if (row) {
      const top = row.getBoundingClientRect().top - el.getBoundingClientRect().top;
      if (top < 0 || top + row.offsetHeight > el.clientHeight)
        el.scrollTop += top - (el.clientHeight - row.offsetHeight) / 2;
    } else {
      el.scrollTop =
        (el.children[group] as HTMLElement).offsetTop +
        (target % groupSize) * estimatedHeight -
        el.clientHeight / 2;
    }
  }, [current]);

  return (
    <div
      ref={scroller}
      className="relative min-h-0 flex-1 overflow-y-auto overscroll-contain"
      onScroll={(event) => {
        const el = event.currentTarget;
        const middle = el.scrollTop + el.clientHeight / 2;
        let lo = 0,
          hi = groups;
        while (lo + 1 < hi) {
          const index = (lo + hi) >> 1;
          if ((el.children[index] as HTMLElement).offsetTop <= middle) lo = index;
          else hi = index;
        }
        if (lo !== visible) setCenter(lo);
      }}
    >
      {Array.from({ length: groups }, (_, index) => {
        const start = index * groupSize;
        const end = Math.min(items.length, start + groupSize);
        if (Math.abs(index - visible) > radius)
          return (
            <div
              key={index}
              aria-hidden
              style={{ height: heights.get(index) || (end - start) * estimatedHeight }}
            />
          );
        return <ChapterGroup key={index} items={items} render={render} index={index} />;
      })}
    </div>
  );
}
