import { ChevronLeft, ChevronRight } from 'lucide-react';
import { useMemo, useState, type ReactNode } from 'react';
import { ChapterList } from './ChapterList';
import { ReferenceDialog } from './ReferenceDialog';

export function HistoryButtons({
  back, forward, go,
}: {
  back: boolean;
  forward: boolean;
  go: (direction: 'back' | 'forward') => void;
}) {
  if (!back && !forward) return null;
  return (
    <div role="group" aria-label="书内跳转记录" className="flex shrink-0">
      <button type="button" className="grid size-9 place-items-center disabled:opacity-40"
        title="书内后退" disabled={!back} onClick={() => go('back')}>
        <ChevronLeft size={18} />
      </button>
      <button type="button" className="grid size-9 place-items-center disabled:opacity-40"
        title="书内前进" disabled={!forward} onClick={() => go('forward')}>
        <ChevronRight size={18} />
      </button>
    </div>
  );
}

export function SearchPreview({
  title, children, onClose, onRead,
}: {
  title: string;
  children: ReactNode;
  onClose: () => void;
  onRead?: () => void;
}) {
  return (
    <ReferenceDialog title="原文预览" onClose={onClose} guardReaderTouch>
      <div className="overflow-y-auto overscroll-contain py-3">
        <h4 className="mb-2 font-semibold">{title}</h4>
        <div className="whitespace-pre-wrap break-words leading-relaxed">{children}</div>
      </div>
      {onRead && <button type="button" className="rounded-xl bg-[var(--anx-primary)] p-3 text-[var(--anx-on-primary)]"
        onClick={() => { onClose(); onRead(); }}>
        从此处阅读
      </button>}
    </ReferenceDialog>
  );
}

// Search the whole outline, including children of collapsed volumes. Keep
// the browsed list mounted so clearing a filter restores fractional offsets.
export function FilteredChapters<T>({
  items, all = items, label, render, current,
}: {
  items: T[];
  all?: T[];
  label: (item: T) => string;
  render: (item: T, index: number, filtering?: boolean) => ReactNode;
  current?: T;
}) {
  const [query, setQuery] = useState('');
  const word = query.trim().toLowerCase();
  const matches = useMemo(() => word ? all.filter((row) => label(row).toLowerCase().includes(word)) : [],
    [all, label, word]);
  return <>
    <input type="search" aria-label="筛选章节标题" placeholder="筛选章节标题"
      className="mb-2 min-h-10 rounded-xl border border-[var(--anx-outline-variant)] px-3 text-sm"
      value={query} onChange={(e) => setQuery(e.target.value)} />
    <div className={word ? 'hidden' : 'flex min-h-0 flex-1 flex-col'}>
      <ChapterList items={items} current={current} render={render} />
    </div>
    {word && (matches.length
      ? <ChapterList key={word} items={matches} render={(item, index) => render(item, index, true)} />
      : <p className="p-3 text-center text-sm opacity-70">没有匹配的章节</p>)}
  </>;
}
