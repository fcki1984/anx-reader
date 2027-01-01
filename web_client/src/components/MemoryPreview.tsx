import { useEffect } from 'react';
import { useQuery } from '@tanstack/react-query';
import { stateChange } from '../api/cloudState';
import { previewMemories, settingsKey } from '../api/personalMemory';

// The settings page shows the current library inventory. Conversations may
// order these items differently according to when each first took effect.
export function MemoryPreview() {
  const preview = useQuery({
    queryKey: ['readingData', 'memories', 'preview', settingsKey()],
    queryFn: ({ signal }) => previewMemories(signal),
    retry: false,
    staleTime: 0,
    gcTime: 0,
  });
  // Pausing a memory on another device changes its cloud flags only.
  const { refetch } = preview;
  useEffect(() => {
    const refresh = (event: Event) => {
      const keys = (event as CustomEvent<string[]>).detail;
      if (keys?.some((key) => key.startsWith('["personal-memory-v1.'))) void refetch();
    };
    window.addEventListener(stateChange, refresh);
    return () => window.removeEventListener(stateChange, refresh);
  }, [refetch]);
  const items = preview.data?.items;
  if (preview.isError || (!preview.isPending && !Array.isArray(items))) return (
    <button type="button" className="underline" onClick={() => void refetch()}>
      未能读取生效记忆，点击重试
    </button>
  );
  if (!items?.length) return null;
  return (
    <details className="mt-2 text-sm" onToggle={(event) => { if (event.currentTarget.open) void refetch(); }}>
      <summary className="cursor-pointer py-1">查看生效记忆（{items.length} 条）</summary>
      <ol aria-label="生效记忆" className="max-h-[32dvh] list-decimal space-y-1 overflow-y-auto py-1 pl-6 [overflow-wrap:anywhere]">
        {items.map(({ id, text }) => <li key={id} className="whitespace-pre-wrap">{text}</li>)}
      </ol>
    </details>
  );
}
