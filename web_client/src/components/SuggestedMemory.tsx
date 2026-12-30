import { useEffect, useMemo, useState, type SetStateAction } from 'react';
import { useQuery } from '@tanstack/react-query';
import { X } from 'lucide-react';
import { api } from '../api/client';
import { localMemory, type MemoryData } from '../api/personalMemory';
import type { TurnOptions } from './ReadingTools';
import { useMemoryChanges } from './PersonalMemory';

const words = typeof Intl.Segmenter === 'function' ? new Intl.Segmenter('zh', { granularity: 'word' }) : null;
const common = new Set(
  '可以 如何 什么 为什么 这个 那个 这些 那些 怎么 希望 帮我 需要 喜欢 请问 这本 书中 阅读 解释 问题 回答 时候 先用 读书 the and for with this what when how'.split(
    ' ',
  ),
);
function terms(value: string) {
  const clean = value.normalize('NFKC').toLowerCase();
  const tokens = words
    ? Array.from(words.segment(clean), (w) => (w.isWordLike ? w.segment : ''))
    : (clean.match(/[\p{L}\p{N}]+/gu) ?? []);
  return new Set(tokens.filter((w) => w.length >= 2 && !common.has(w)));
}

// Tokenize each inventory only when it changes. Text matching does not
// authorize a memory or send the draft to a model.
function entry(data: MemoryData) {
  return {
    tags: (data.tags ?? [])
      .map((t) => t.trim().normalize('NFKC').toLowerCase())
      .filter((t) => t.length >= 2 && !common.has(t)),
    words: terms(data.text),
    preference: /(?:解释|理解|概念|定义)/.test(data.text) && /(?:先|偏好|喜欢|希望|习惯)/.test(data.text),
  };
}
function ranker(question: string) {
  const clean = question.normalize('NFKC').toLowerCase();
  const query = terms(clean);
  const asksConcept = /(?:怎么理解|如何理解|解释一下|是什么意思|什么是|举个例子)/.test(clean);
  return (memory: ReturnType<typeof entry>) => {
    let score = memory.tags.some((tag) => clean.includes(tag)) ? 4 : 0;
    for (const word of query) {
      if (memory.words.has(word)) score += word.length >= 3 ? 3 : 2;
    }
    return score + (asksConcept && memory.preference ? 3 : 0);
  };
}

export function SuggestedMemory({
  text,
  options,
  change,
  sessionId,
  disabled,
}: {
  text: string;
  options: TurnOptions;
  change: (next: SetStateAction<TurnOptions>) => void;
  sessionId: string;
  disabled?: boolean;
}) {
  useMemoryChanges();
  const [dismissed, dismiss] = useState('');
  const question = text.trim().slice(0, 1000);
  const selected = options.memory;
  const suggest = !disabled && !selected && question.length >= 2;
  const memories = useQuery({
    queryKey: ['readingData', 'memories'],
    queryFn: () => api.listReadingData<MemoryData>('memories'),
    enabled: suggest,
    staleTime: 60_000,
    retry: false,
  });
  useEffect(() => {
    if (!question) dismiss('');
  }, [question, sessionId]);
  const entries = useMemo(
    () =>
      (memories.data?.items ?? []).flatMap((item) =>
        item.hasConflict || !item.data?.text
          ? []
          : [{ id: item.id, text: item.data.text, terms: entry(item.data) }],
      ),
    [memories.data?.items],
  );
  const ranked = useMemo(() => {
    if (!suggest || !entries.length) return [];
    const score = ranker(question);
    return entries
      .map((item) => ({ ...item, score: score(item.terms) }))
      .filter((item) => item.score >= 3)
      .sort((a, b) => b.score - a.score);
  }, [entries, question, suggest]);
  const candidate = memories.isError ? undefined : ranked.find((m) => !localMemory(m.id).paused);
  const item = selected ?? candidate;
  if (!item || localMemory(item.id).paused) return null;
  const key = JSON.stringify([sessionId, item.id]);
  if (!selected && dismissed === key) return null;
  return (
    <div
      className="flex items-center gap-2 rounded-xl bg-[var(--anx-surface-container)] px-3 py-1.5 text-sm"
      role="group"
      aria-label="本轮记忆"
    >
      <span className="line-clamp-2 min-w-0 flex-1 break-words" title={item.text}>
        {selected ? '本轮已附带' : '相关记忆'} · {item.text}
        {!!options.additionalMemories?.length && `（共 ${options.additionalMemories.length + 1} 条）`}
      </span>
      {!selected && (
        <button
          className="shrink-0 py-1 text-[var(--anx-primary)]"
          type="button"
          onClick={() => {
            if (!localMemory(item.id).paused)
              change((prev) => ({ ...prev, memory: { id: item.id, text: item.text } }));
          }}
        >
          本轮附带
        </button>
      )}
      <button
        className="shrink-0 p-1"
        type="button"
        disabled={disabled}
        aria-label={selected ? '移除本轮记忆' : '忽略这条记忆建议'}
        onClick={() => {
          dismiss(key);
          if (selected) change((prev) => ({ ...prev, memory: undefined, additionalMemories: undefined }));
        }}
      >
        <X size={15} />
      </button>
    </div>
  );
}
