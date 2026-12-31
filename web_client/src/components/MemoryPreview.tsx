import { useEffect } from 'react';
import { useQuery } from '@tanstack/react-query';
import { stateChange } from '../api/cloudState';
import { memorySettings, previewMemories, settingsKey } from '../api/personalMemory';
import { ChatSettingsLink } from './ChatSettingsLink';
import type { ToolPermissions } from './ToolPermissions';

type Props = { sessionId?: string; tip?: number; revision?: number; retryMessageId?: string };

export function MemoryPreview({ sessionId = '', tip, revision, retryMessageId }: Props) {
  // The server accounts for branch selection, retained history and pauses.
  // Never infer the request order from the library's display order.
  const preview = useQuery({
    queryKey: ['readingData', 'memories', 'preview', settingsKey(), sessionId, tip, revision, retryMessageId],
    queryFn: () => previewMemories(sessionId, tip, retryMessageId),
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
    <button type="button" className="underline" onClick={() => void preview.refetch()}>
      将附带全部启用的记忆，点击重试预览
    </button>
  );
  if (!items) return <span>正在核对本轮记忆…</span>;
  return (
    <details className="min-w-0 flex-1">
      <summary className="cursor-pointer py-1" onClick={(e) => { if (!e.currentTarget.closest('details')?.open) void refetch(); }}>
        本轮将附带全部 {items.length} 条记忆
      </summary>
      <div className="max-h-[22dvh] overflow-y-auto overscroll-contain pb-2 [overflow-wrap:anywhere]">
        <p>全部生效的个人记忆都会发给本轮对话供应商，占用上下文。暂停和冲突中的条目除外。</p>
        <ol aria-label="本轮记忆发送顺序" className="list-decimal space-y-1 py-1 pl-6">
          {items.map(({ id, text }) => <li key={id} className="whitespace-pre-wrap">{text}</li>)}
        </ol>
        <ChatSettingsLink item="memory">管理记忆</ChatSettingsLink>
      </div>
    </details>
  );
}

export function ChatMemory({ permissions, disabled, ...props }: Props & {
  permissions: ToolPermissions;
  disabled: boolean;
}) {
  const { options, change } = permissions;
  const legacy = !options.memoryEnabled && options.memoryAgent !== 'off' &&
    (options.memoryAgent || memorySettings().enabled);
  return (
    <div className="flex items-start gap-3 px-1 text-[13px]">
      <label className="flex shrink-0 cursor-pointer items-center gap-1 py-1 font-medium">
        <input
          type="checkbox"
          aria-label="记忆"
          checked={!!options.memoryEnabled}
          disabled={disabled}
          onChange={(event) => change({
            ...options, memoryAgent: event.target.checked ? 'all' : 'off', memoryEffort: undefined,
          })}
        />
        记忆
      </label>
      {options.memoryEnabled
        ? <MemoryPreview {...props} />
        : legacy
          ? <span className="py-1">
              旧设置仅自动提取。开启记忆将向对话模型发送全部生效条目。
              <button type="button" disabled={disabled} className="underline"
                onClick={() => change({ ...options, memoryAgent: 'off', memoryEffort: undefined })}>
                停止提取
              </button>
            </span>
          : <span className="py-1 opacity-75">开启后每轮发送全部生效记忆，并按设置自动提取</span>}
    </div>
  );
}
