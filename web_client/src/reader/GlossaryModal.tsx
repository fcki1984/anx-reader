import { PreferenceConflicts } from '../components/PreferenceConflicts';
import React, { useEffect, useState } from 'react';
import { useMutation, useQuery, useQueryClient } from '@tanstack/react-query';
import { BookMarked, Plus, Trash2, Pencil, Check, X } from 'lucide-react';
import { api } from '../api/client';
import { useSharedPreferences } from '../theme/sharedPreferences';
import { languageOverrides } from './translationPreferences';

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
  const services = useQuery({ queryKey: ['servicesConfig'], queryFn: api.getServicesConfig, staleTime: 0 });
  const shared = useSharedPreferences('translation');
  const language = languageOverrides(shared.values).targetLang || services.data?.translate?.targetLang || 'zh-CN';
  const id = language === 'zh-CN' ? bookKey : bookKey + '.' + (language === 'en-US' ? 'en' : language);
  const [srcTerm, setSrcTerm] = useState('');
  const [dstTerm, setDstTerm] = useState('');
  const [editing, setEditing] = useState<{ key: string; revision?: string }>();
  const cancel = () => {
    setEditing(undefined);
    setSrcTerm('');
    setDstTerm('');
  };

  const glossaryQuery = useQuery({
    queryKey: ['readingData', 'glossaries'],
    queryFn: () => api.listReadingData<{ terms?: Record<string, string> }>('glossaries'),
  });

  useEffect(cancel, [id]);
  const current = glossaryQuery.data?.items.find((i) => i.id === id);
  const terms = Object.entries(current?.data.terms ?? {});
  const saved = async () => {
    cancel();
    await queryClient.invalidateQueries({ queryKey: ['readingData', 'glossaries'] });
    onUpdated?.();
  };
  const resolve = useMutation({
    mutationFn: ({ revision, stamp }: { revision: string; stamp: string }) =>
      api.resolveReadingItem('glossaries', id, revision, stamp),
    onError: () => void glossaryQuery.refetch(),
    onSuccess: saved,
  });
  const saveMut = useMutation({
    mutationFn: async (nextEntries: Array<[string, string]>) => {
      const obj: Record<string, string> = Object.create(null);
      for (const [k, v] of nextEntries) {
        if (k.trim() && v.trim()) obj[k.trim()] = v.trim();
      }
      if (nextEntries.length === 0) await api.deleteReadingData('glossaries', id, current?.revision);
      else
        await api.upsertReadingData('glossaries', id, { terms: obj }, editing?.revision ?? current?.revision);
    },
    onError: () => void glossaryQuery.refetch(),
    onSuccess: saved,
  });

  const busy =
    !shared.checked || shared.conflicts.includes('fullTextTranslateTo') ||
    !services.isSuccess ||
    services.isFetching ||
    !glossaryQuery.isSuccess ||
    glossaryQuery.isFetching ||
    resolve.isPending ||
    saveMut.isPending;
  const disabled = busy || !!current?.hasConflict;
  const addTerm = (e: React.FormEvent) => {
    e.preventDefault();
    const k = srcTerm.trim();
    const v = dstTerm.trim();
    if (!k || !v || disabled) return;
    if (k !== editing?.key && terms.some(([name]) => name === k) && !confirm('原文已有译名，确定覆盖？'))
      return;
    const next = [...terms.filter(([tk]) => tk !== k && tk !== editing?.key), [k, v] as [string, string]];
    saveMut.mutate(next);
  };

  const removeTerm = (key: string) => {
    if (!confirm('删除「' + key + '」的译名？')) return;
    const next = terms.filter(([k]) => k !== key);
    saveMut.mutate(next);
  };

  return (
    <div className="fixed inset-0 z-50 flex items-center justify-center bg-black/45 p-4" onClick={onClose}>
      <div
        role="dialog"
        aria-label="本书译名表"
        className="anx-panel max-h-[92dvh] w-full max-w-md space-y-3.5 overflow-auto p-5 text-[var(--anx-on-surface)] shadow-2xl"
        onClick={(e) => e.stopPropagation()}
      >
        <div className="flex items-center justify-between">
          <div className="flex items-center gap-2 font-semibold text-[16px]">
            <BookMarked size={17} style={{ color: 'var(--anx-primary)' }} />
            本书译名表
          </div>
          <button type="button" aria-label="关闭译名表" onClick={onClose}>
            <X size={18} />
          </button>
        </div>

        <div className="text-[12.5px] opacity-70">
          《{bookTitle}》 · {language}。支持译名表的服务会在翻译时使用这些词条。
        </div>

        {shared.conflicts.includes('fullTextTranslateTo') && (
          <PreferenceConflicts group="translation" fields={shared.conflicts} />
        )}
        {(shared.failed || services.isError || glossaryQuery.isError) && (
          <p role="alert">
            无法确认目标语言或读取译名表。
            <button
              type="button"
              className="underline"
              onClick={() => {
                void shared.refresh();
                void services.refetch();
                void glossaryQuery.refetch();
              }}
            >
              重新加载
            </button>
          </p>
        )}
        {saveMut.isError && <p role="alert">译名未保存。{saveMut.error.message}</p>}
        {resolve.isError && <p role="alert">未能处理冲突，请重新核对。{resolve.error.message}</p>}
        {current?.hasConflict && (
          <section className="space-y-3 text-sm">
            <p role="alert">多个设备修改了这份译名表。请选择要保留的整份版本，其他版本将被替换。</p>
            {current.conflictVersions?.map(({ stamp, data }, i) => (
              <div key={stamp} className="space-y-2 rounded-xl border p-3">
                <strong>
                  版本 {i + 1}
                  {data ? '' : ' · 已删除译名表'}
                </strong>
                {data && (
                  <ul className="max-h-44 overflow-auto break-all">
                    {Object.entries(data.terms ?? {}).map(([key, value]) => (
                      <li key={key}>
                        {key} → {value}
                      </li>
                    ))}
                  </ul>
                )}
                <button
                  className="rounded-xl bg-[var(--anx-primary-container)] px-3 py-2 disabled:opacity-45"
                  disabled={busy || !current.revision}
                  onClick={() => {
                    if (
                      current.revision &&
                      confirm(
                        data
                          ? `仅保留版本 ${i + 1} 的全部译名，并替换其他版本？`
                          : '删除本书当前语言的译名表，放弃其他版本？',
                      )
                    )
                      resolve.mutate({ revision: current.revision, stamp });
                  }}
                >
                  {data ? `保留版本 ${i + 1}` : '确认删除译名表'}
                </button>
              </div>
            ))}
            {!current.conflictVersions?.length && <p>未取得待核对的版本，请刷新或检查云库版本。</p>}
          </section>
        )}
        <form onSubmit={addTerm} className="flex items-center gap-2">
          <input
            value={srcTerm}
            disabled={disabled}
            onChange={(e) => setSrcTerm(e.target.value)}
            placeholder="原文术语"
            className="h-10 min-w-0 flex-1 rounded-xl border px-3 text-[13px] outline-none"
            style={{
              backgroundColor: 'var(--anx-surface)',
              borderColor: 'var(--anx-outline-variant)',
            }}
          />
          <span className="opacity-50">→</span>
          <input
            value={dstTerm}
            disabled={disabled}
            onChange={(e) => setDstTerm(e.target.value)}
            placeholder="固定译名"
            className="h-10 min-w-0 flex-1 rounded-xl border px-3 text-[13px] outline-none"
            style={{
              backgroundColor: 'var(--anx-surface)',
              borderColor: 'var(--anx-outline-variant)',
            }}
          />
          <button
            type="submit"
            disabled={disabled || !srcTerm.trim() || !dstTerm.trim()}
            className="flex h-9 w-9 shrink-0 items-center justify-center rounded-xl disabled:opacity-45"
            style={{
              backgroundColor: 'var(--anx-primary)',
              color: 'var(--anx-on-primary)',
            }}
            title={editing ? '保存译名' : '添加译名'}
          >
            {editing ? <Check size={16} /> : <Plus size={16} />}
          </button>
        </form>
        {editing && (
          <button type="button" disabled={saveMut.isPending} onClick={cancel}>
            取消编辑
          </button>
        )}

        {!current?.hasConflict && (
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
                  <span className="min-w-0 flex-1 break-all">
                    <strong>{k}</strong> <span className="opacity-50">→</span> {v}
                  </span>
                  <button
                    aria-label={'编辑译名 ' + k}
                    className="grid size-10 shrink-0 place-items-center"
                    disabled={disabled || !!editing}
                    onClick={() => {
                      setEditing({ key: k, revision: current?.revision });
                      setSrcTerm(k);
                      setDstTerm(v);
                    }}
                  >
                    <Pencil size={14} />
                  </button>
                  <button
                    type="button"
                    aria-label={'删除译名 ' + k}
                    disabled={disabled || !!editing}
                    onClick={() => removeTerm(k)}
                    className="grid size-10 shrink-0 place-items-center text-red-500 opacity-75 hover:opacity-100"
                  >
                    <Trash2 size={14} />
                  </button>
                </div>
              ))
            )}
          </div>
        )}
      </div>
    </div>
  );
}
