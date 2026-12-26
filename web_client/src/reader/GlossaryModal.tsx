import React, { useEffect, useState } from 'react';
import { useMutation, useQuery, useQueryClient } from '@tanstack/react-query';
import { BookMarked, Plus, Trash2, X } from 'lucide-react';
import { api } from '../api/client';

interface GlossaryModalProps {
  bookKey: string;
  bookTitle: string;
  onClose: () => void;
  onUpdated?: () => void;
}

/**
 * Per-book translation glossary editor synced to `/api/reading-data/glossaries/:bookKey`.
 */
export function GlossaryModal({ bookKey, bookTitle, onClose, onUpdated }: GlossaryModalProps) {
  const queryClient = useQueryClient();
  const [terms, setTerms] = useState<Array<[string, string]>>([]);
  const [srcTerm, setSrcTerm] = useState('');
  const [dstTerm, setDstTerm] = useState('');

  const glossaryQuery = useQuery({
    queryKey: ['readingData', 'glossaries'],
    queryFn: () => api.listReadingData<{ terms?: Record<string, string> }>('glossaries'),
  });

  useEffect(() => {
    const found = (glossaryQuery.data?.items ?? []).find((i) => i.id === bookKey);
    const map = found?.data?.terms ?? {};
    setTerms(Object.entries(map));
  }, [glossaryQuery.data, bookKey]);

  const saveMut = useMutation({
    mutationFn: (nextEntries: Array<[string, string]>) => {
      const obj: Record<string, string> = {};
      for (const [k, v] of nextEntries) {
        if (k.trim() && v.trim()) obj[k.trim()] = v.trim();
      }
      return api.upsertReadingData('glossaries', bookKey, { terms: obj });
    },
    onSuccess: () => {
      void queryClient.invalidateQueries({ queryKey: ['readingData', 'glossaries'] });
      onUpdated?.();
    },
  });

  const addTerm = (e: React.FormEvent) => {
    e.preventDefault();
    const k = srcTerm.trim();
    const v = dstTerm.trim();
    if (!k || !v) return;
    const next = [...terms.filter(([tk]) => tk !== k), [k, v] as [string, string]];
    setTerms(next);
    setSrcTerm('');
    setDstTerm('');
    saveMut.mutate(next);
  };

  const removeTerm = (key: string) => {
    const next = terms.filter(([k]) => k !== key);
    setTerms(next);
    saveMut.mutate(next);
  };

  return (
    <div
      className="fixed inset-0 z-50 flex items-center justify-center bg-black/45 p-4"
      onClick={onClose}
    >
      <div
        className="anx-panel w-full max-w-md space-y-3.5 p-5 shadow-2xl"
        onClick={(e) => e.stopPropagation()}
      >
        <div className="flex items-center justify-between">
          <div className="flex items-center gap-2 font-semibold text-[16px]">
            <BookMarked size={17} style={{ color: 'var(--anx-primary)' }} />
            本书译名表
          </div>
          <button type="button" onClick={onClose}>
            <X size={18} />
          </button>
        </div>

        <div className="text-[12.5px] opacity-70">
          《{bookTitle}》专属人名、地名与术语对照，划词翻译与平行双语均会自动应用。
        </div>

        <form onSubmit={addTerm} className="flex items-center gap-2">
          <input
            value={srcTerm}
            onChange={(e) => setSrcTerm(e.target.value)}
            placeholder="原文术语"
            className="h-9 flex-1 rounded-xl border px-3 text-[13px] outline-none"
            style={{
              backgroundColor: 'var(--anx-surface)',
              borderColor: 'var(--anx-outline-variant)',
            }}
          />
          <span className="opacity-50">→</span>
          <input
            value={dstTerm}
            onChange={(e) => setDstTerm(e.target.value)}
            placeholder="固定译名"
            className="h-9 flex-1 rounded-xl border px-3 text-[13px] outline-none"
            style={{
              backgroundColor: 'var(--anx-surface)',
              borderColor: 'var(--anx-outline-variant)',
            }}
          />
          <button
            type="submit"
            disabled={!srcTerm.trim() || !dstTerm.trim()}
            className="flex h-9 w-9 shrink-0 items-center justify-center rounded-xl disabled:opacity-45"
            style={{
              backgroundColor: 'var(--anx-primary)',
              color: 'var(--anx-on-primary)',
            }}
            title="添加译名"
          >
            <Plus size={16} />
          </button>
        </form>

        <div className="max-h-64 space-y-1.5 overflow-y-auto">
          {terms.length === 0 ? (
            <div className="py-6 text-center text-[12.5px] opacity-60">暂无自定义译名</div>
          ) : (
            terms.map(([k, v]) => (
              <div
                key={k}
                className="flex items-center justify-between rounded-xl px-3 py-2 text-[13px]"
                style={{ backgroundColor: 'var(--anx-surface)' }}
              >
                <span>
                  <strong>{k}</strong> <span className="opacity-50">→</span> {v}
                </span>
                <button
                  type="button"
                  onClick={() => removeTerm(k)}
                  className="text-red-500 opacity-75 hover:opacity-100"
                >
                  <Trash2 size={14} />
                </button>
              </div>
            ))
          )}
        </div>
      </div>
    </div>
  );
}
