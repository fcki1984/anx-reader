import { useLayoutEffect, useRef } from 'react';
import { ChevronRight, FolderOpen, LayoutGrid, LibraryBig, List, Plus } from 'lucide-react';
import type { Cabinet, CabinetSeries } from '../api/cabinets';
import type { CloudBook } from '../api/types';
import { shelfModes, type ShelfMode } from '../utils/cabinets';
import { ShelfCover } from './BookCard';
import './cabinets.css';

export function ViewSwitcher({
  mode,
  change,
  disabled,
}: {
  mode: ShelfMode;
  change: (next: ShelfMode) => void;
  disabled: boolean;
}) {
  const icons = { grid: LayoutGrid, list: List, cabinet: LibraryBig };
  return (
    <div
      role="group"
      aria-label="浏览方式"
      className="inline-flex max-w-full items-center gap-0.5 rounded-full bg-[var(--anx-surface-container)] p-0.5"
    >
      {(Object.keys(shelfModes) as ShelfMode[]).map((id) => {
        const Icon = icons[id];
        return (
          <button
            type="button"
            key={id}
            disabled={disabled}
            aria-pressed={mode === id}
            title={mode === id ? undefined : '切换' + shelfModes[id]}
            className={
              'inline-flex min-h-10 items-center justify-center gap-1 rounded-full px-3 text-[13px] max-[600px]:px-2 ' +
              (id === mode
                ? 'bg-[var(--anx-primary-container)] font-medium text-[var(--anx-on-primary-container)]'
                : '')
            }
            onClick={() => {
              if (id !== mode) change(id);
            }}
          >
            <Icon size={16} className="max-[405px]:hidden" /> {shelfModes[id]}
          </button>
        );
      })}
    </div>
  );
}

export function CabinetTabs({
  cabinets,
  current,
  change,
  create,
}: {
  cabinets: Cabinet[];
  current: string;
  change: (id: string) => void;
  create: () => void;
}) {
  const strip = useRef<HTMLDivElement>(null);
  useLayoutEffect(() => {
    const node = strip.current;
    const active = node?.querySelector('[aria-pressed=true]');
    if (!node || !active) return;
    const reveal = () => {
      const viewport = node.getBoundingClientRect();
      const tab = active.getBoundingClientRect();
      if (tab.left < viewport.left) node.scrollLeft += tab.left - viewport.left;
      if (tab.right > viewport.right) node.scrollLeft += tab.right - viewport.right;
    };
    reveal();
    if (typeof ResizeObserver === 'undefined') return;
    const resize = new ResizeObserver(reveal);
    resize.observe(node);
    resize.observe(active);
    return () => resize.disconnect();
  }, [current, cabinets]);
  return (
    <div className="anx-cabinet-tabs mb-3" role="group" aria-label="书柜">
      <div
        ref={strip}
        className="flex min-w-0 flex-1 items-center gap-1 overflow-x-auto overscroll-x-contain [scrollbar-width:thin]"
      >
        {[{ id: '', name: '全部' }, ...cabinets, { id: 'unfiled', name: '未分柜' }].map((c) => (
          <button type="button" key={c.id} aria-pressed={current === c.id} onClick={() => change(c.id)}>
            <span className="truncate" title={c.name}>
              {c.name}
            </span>
          </button>
        ))}
      </div>
      <button
        type="button"
        title="新书柜"
        aria-label="新书柜"
        className="gap-1 text-[var(--anx-primary)] max-[600px]:min-w-11"
        onClick={create}
      >
        <Plus size={18} />
        <span className="max-[600px]:hidden">新书柜</span>
      </button>
    </div>
  );
}

export function SeriesCard({
  folder,
  books,
  display,
  open,
  onMove,
  dragType,
}: {
  folder: CabinetSeries;
  books: CloudBook[];
  display: Record<string, unknown>;
  open: () => void;
  onMove: (bookKey: string) => void;
  dragType: string;
}) {
  return (
    <button
      className="anx-card anx-panel flex w-full min-w-0 flex-col overflow-hidden text-left"
      data-series={folder.id}
      aria-label={'打开丛书文件夹 ' + folder.name + '，' + books.length + ' 本'}
      onDragOver={(e) => {
        if (e.dataTransfer.types.includes(dragType)) {
          e.preventDefault();
          e.dataTransfer.dropEffect = 'move';
        }
      }}
      onDrop={(e) => {
        const key = e.dataTransfer.getData(dragType);
        if (!key) return;
        e.preventDefault();
        e.stopPropagation();
        onMove(key);
      }}
      onClick={open}
    >
      <span className="flex aspect-[5/7] w-full shrink-0 flex-col items-center justify-center gap-2 bg-[var(--anx-primary-container)] p-[6%] text-[var(--anx-on-primary-container)]">
        <span className="grid w-full grid-cols-2 gap-1">
          {[0, 1].map((i) => (
            <span
              key={i}
              className="aspect-[5/7] min-w-0 overflow-hidden rounded border border-[var(--anx-outline-variant)] bg-[var(--anx-surface)]"
            >
              {books[i] && <ShelfCover book={books[i]} small display={display} />}
            </span>
          ))}
        </span>
        <span className="inline-flex items-center gap-1 text-xs font-medium">
          <FolderOpen size={16} />
          丛书
        </span>
      </span>
      <span className="h-1 w-full bg-[var(--anx-outline-variant)]" />
      <span className="w-full px-2 pt-2">
        <span title={folder.name} className="line-clamp-2 h-10 font-semibold leading-5 [overflow-wrap:anywhere]">
          {folder.name}
        </span>
        <span className="block h-4 text-xs leading-4 opacity-70">共 {books.length} 本</span>
      </span>
      <span className="mt-auto flex min-h-11 w-full items-center justify-between px-2 text-xs opacity-75">
        文件夹 <ChevronRight size={17} />
      </span>
    </button>
  );
}
