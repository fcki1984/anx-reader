import { ChevronRight } from 'lucide-react';
import type { CloudNote } from '../api/types';

export function ThoughtPreview({ note, hits, total, query, open }: {
  note: CloudNote;
  hits: CloudNote[];
  total: number;
  query: string;
  open: (note: CloudNote) => void;
}) {
  const keyword = query.trim().toLowerCase();
  return (
    <div className="mt-1 min-w-0">
      {(hits.length ? hits : [note]).map(message => {
        const text = [message.readerNote, ...(message.conflictHeads ?? []).map(h => h.text)]
          .find(t => t?.toLowerCase().includes(keyword)) || message.readerNote || '查看消息';
        const index = text.toLowerCase().indexOf(keyword);
        const start = Math.max(0, index - 12);
        return (
          <button key={message.noteKey} type="button" data-message-hit={message.noteKey}
            className="flex min-h-10 w-full items-center gap-2 text-left hover:underline"
            onClick={() => open(message)}>
            <span className="shrink-0 text-xs text-[var(--anx-primary)]">{message.isAiThought ? 'AI' : '我'}</span>
            <span className="line-clamp-2 min-w-0 whitespace-pre-wrap [overflow-wrap:anywhere]">
              {start > 0 && '…'}
              {index < 0 || !keyword ? text : <>
                {text.slice(start, index)}
                <mark className="bg-[var(--anx-primary-container)] text-[var(--anx-on-primary-container)]">{text.slice(index, index + keyword.length)}</mark>
                {text.slice(index + keyword.length)}
              </>}
            </span>
          </button>
        );
      })}
      <button type="button" onClick={() => open(note)}
        className="flex min-h-9 w-full items-center justify-between gap-2 text-[13px] text-[var(--anx-primary)]">
        {total} 条消息{hits.length > 0 && ' · 匹配 ' + hits.length + ' 条'}<ChevronRight size={16}/>
      </button>
    </div>
  );
}
