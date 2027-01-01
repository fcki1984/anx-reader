import { useState } from 'react';
import { cloudState } from '../api/cloudState';
import { useMutation, useQuery, useQueryClient } from '@tanstack/react-query';
import { Trash2 } from 'lucide-react';
import { api } from '../api/client';
import { enableSkill, previousDraft, savePrevious } from '../api/skillSelection';
import { SkillGuide, EnableSkill, SkillTrial } from './SkillChoices';
import { CompanionVersions } from './CompanionVersions';

type KnowledgeTab = 'roles' | 'skills';

interface KnowledgeRecord {
  text?: string;
  name?: string;
  body?: string;
}

function legacyNotice({ name = '', body = '' }: KnowledgeRecord) {
  if (name.trim().length <= 80 && body.trim().length <= 8000) return null;
  return (
    <p className="text-xs" role="status">
      旧版原生客户端无法同步这条长内容，可能仍显示此前的短版。网页端会完整保存。
    </p>
  );
}

export function CompanionCatalog({ knowledgeTab }: { knowledgeTab: KnowledgeTab }) {
  const queryClient = useQueryClient();
  const configQuery = useQuery({
    queryKey: ['servicesConfig'],
    queryFn: () => api.getServicesConfig(),
    enabled: knowledgeTab === 'skills',
  });
  const [editingItem, setEditingItem] = useState<{ id: string; revision: string; data: KnowledgeRecord }>();
  const [catalogNotice, setCatalogNotice] = useState('');
  const previous = editingItem && previousDraft(knowledgeTab, editingItem.id, editingItem.revision);
  const [kName, setKName] = useState('');
  const [kBody, setKBody] = useState('');

  const activeKnowledgeQuery = useQuery({
    queryKey: ['readingData', knowledgeTab],
    queryFn: () => api.listReadingData<KnowledgeRecord>(knowledgeTab),
  });

  const saveKnowledgeMut = useMutation({
    mutationFn: ({ kind, id, data }: { kind: KnowledgeTab; id: string; data: KnowledgeRecord }) =>
      api.upsertReadingData(kind, id, data, editingItem?.revision),
    onError: (_, vars) => void queryClient.invalidateQueries({ queryKey: ['readingData', vars.kind] }),
    onSuccess: async (saved, vars) => {
      try {
        if (editingItem) savePrevious(vars.kind, vars.id, saved.revision, editingItem.data);
        await cloudState.flush();
        setCatalogNotice(vars.kind === 'skills' ? '已保存。核对新指令后可在当前云库启用。' : '已保存。');
      } catch {
        setCatalogNotice('已保存，但未能在云库保留上一版。');
      }
      setEditingItem(undefined);
      setKName('');
      setKBody('');
      void queryClient.invalidateQueries({ queryKey: ['readingData', vars.kind] });
    },
  });

  const deleteKnowledgeMut = useMutation({
    mutationFn: ({ kind, id, revision }: { kind: KnowledgeTab; id: string; revision?: string }) =>
      api.deleteReadingData(kind, id, revision),
    onError: (_, vars) => void queryClient.invalidateQueries({ queryKey: ['readingData', vars.kind] }),
    onSuccess: async (_, vars) => {
      try {
        savePrevious(vars.kind, vars.id);
        if (vars.kind === 'skills') enableSkill(vars.id);
        await cloudState.flush();
        setCatalogNotice('已删除。');
      } catch {
        setCatalogNotice('已删除，但未能清理云库中的上一版。');
      }
      void queryClient.invalidateQueries({ queryKey: ['readingData', vars.kind] });
    },
  });

  return (
    <section
      className="anx-panel space-y-3 p-4 text-sm"
      aria-label={knowledgeTab === 'roles' ? '管理伴读角色' : '技能管理'}
    >
      {knowledgeTab === 'skills' ? (
        <>
          <p>在对话参数中允许按需调用技能。自定义技能需先在当前云库启用，内容变化后要重新确认。</p>
          <SkillGuide />
        </>
      ) : (
        <h3 className="font-semibold">自定义伴读角色</h3>
      )}
      {activeKnowledgeQuery.isPending && <p role="status">正在读取…</p>}
      {activeKnowledgeQuery.isError && (
        <button type="button" onClick={() => void activeKnowledgeQuery.refetch()}>
          读取失败，点击重试
        </button>
      )}
      <form
        onSubmit={(e) => {
          e.preventDefault();
          if (!kName.trim() || !kBody.trim() || saveKnowledgeMut.isPending) return;
          if (
            activeKnowledgeQuery.data?.items.some(
              (item) =>
                item.id !== editingItem?.id && item.data.name?.toLowerCase() === kName.trim().toLowerCase(),
            )
          ) {
            setCatalogNotice('名称已存在，请换一个名称。');
            return;
          }
          const id =
            editingItem?.id ??
            `${knowledgeTab}_${Array.from(crypto.getRandomValues(new Uint8Array(16)), (b) => b.toString(16).padStart(2, '0')).join('')}`;
          saveKnowledgeMut.mutate({
            kind: knowledgeTab,
            id,
            data: { name: kName.trim(), body: kBody.trim() },
          });
        }}
        className="space-y-2 rounded-xl border p-3"
        style={{
          backgroundColor: 'var(--anx-surface)',
          borderColor: 'var(--anx-outline-variant)',
        }}
      >
        {knowledgeTab === 'skills' && (
          <p className="text-xs">写明什么时候使用、何时跳过、依据什么材料、具体步骤和最后如何核对。</p>
        )}
        <input
          value={kName}
          disabled={saveKnowledgeMut.isPending}
          onChange={(e) => setKName(e.target.value)}
          placeholder="名称 / 标题"
          className="w-full rounded-lg border px-2.5 py-1.5 text-[12.5px] outline-none"
          style={{
            backgroundColor: 'var(--anx-surface-container)',
            borderColor: 'var(--anx-outline-variant)',
          }}
        />
        <textarea
          value={kBody}
          disabled={saveKnowledgeMut.isPending}
          onChange={(e) => setKBody(e.target.value)}
          rows={3}
          placeholder="详细指令…"
          className="w-full rounded-lg border px-2.5 py-1.5 text-[12.5px] outline-none"
          style={{
            backgroundColor: 'var(--anx-surface-container)',
            borderColor: 'var(--anx-outline-variant)',
          }}
        />
        {knowledgeTab === 'skills' && (
          <SkillTrial key={editingItem?.id ?? 'new'} method={kBody} config={configQuery.data} />
        )}
        {legacyNotice({ name: kName, body: kBody })}
        {previous && (
          <button
            type="button"
            className="text-xs underline"
            disabled={saveKnowledgeMut.isPending}
            onClick={() => {
              setKName(previous.name);
              setKBody(previous.body);
              setCatalogNotice('已将云库保存的上一版填入草稿。核对后再保存。');
            }}
          >
            恢复上一版到草稿
          </button>
        )}
        <button
          type="submit"
          disabled={saveKnowledgeMut.isPending || !kName.trim() || !kBody.trim()}
          className="w-full rounded-lg py-1.5 text-[12.5px] font-medium disabled:opacity-45"
          style={{
            backgroundColor: 'var(--anx-primary)',
            color: 'var(--anx-on-primary)',
          }}
        >
          {editingItem ? '保存修改' : '保存条目'}
        </button>
        {editingItem && (
          <button
            type="button"
            disabled={saveKnowledgeMut.isPending}
            onClick={() => {
              setEditingItem(undefined);
              setKName('');
              setKBody('');
              saveKnowledgeMut.reset();
            }}
          >
            取消编辑
          </button>
        )}
        {saveKnowledgeMut.isError && <p role="alert">未保存。{saveKnowledgeMut.error.message}</p>}
        {catalogNotice && <p role="status">{catalogNotice}</p>}
        {deleteKnowledgeMut.isError && <p role="alert">未删除。{deleteKnowledgeMut.error.message}</p>}
      </form>

      <div className="space-y-2">
        {(activeKnowledgeQuery.data?.items ?? []).map((item) => (
          <div
            key={item.id}
            className="rounded-xl border p-3 text-[12.5px]"
            style={{
              backgroundColor: 'var(--anx-surface)',
              borderColor: 'var(--anx-outline-variant)',
            }}
          >
            <div className="flex flex-wrap items-center justify-between gap-2">
              <span className="font-semibold break-all">{item.data.name || item.id}</span>
              {knowledgeTab === 'skills' && item.revision && !item.hasConflict && (
                <EnableSkill id={item.id} name={item.data.name ?? item.id} revision={item.revision} />
              )}
              {item.hasConflict ? (
                <span>待核对</span>
              ) : (
                <button
                  type="button"
                  className="ml-auto mr-3"
                  disabled={!item.revision || saveKnowledgeMut.isPending}
                  onClick={(e) => {
                    if (!item.revision) return;
                    setCatalogNotice('');
                    setEditingItem({ id: item.id, revision: item.revision, data: item.data });
                    setKName(item.data.name ?? '');
                    setKBody(item.data.body ?? '');
                    saveKnowledgeMut.reset();
                    e.currentTarget
                      .closest('section')
                      ?.querySelector('form')
                      ?.scrollIntoView({ block: 'nearest' });
                  }}
                >
                  编辑
                </button>
              )}
              {!item.hasConflict && (
                <button
                  type="button"
                  disabled={editingItem?.id === item.id || !item.revision}
                  title="删除"
                  onClick={() => {
                    if (
                      !window.confirm(
                        '确认删除「' + (item.data.name ?? item.id) + '」？此修改将同步到当前书库。',
                      )
                    )
                      return;
                    deleteKnowledgeMut.mutate({
                      kind: knowledgeTab,
                      id: item.id,
                      revision: item.revision,
                    });
                  }}
                  className="text-red-500 opacity-70 hover:opacity-100"
                >
                  <Trash2 size={13} />
                </button>
              )}
            </div>
            {legacyNotice(item.data)}
            {item.hasConflict ? (
              <CompanionVersions
                kind={knowledgeTab}
                item={item}
                disabled={!!editingItem || saveKnowledgeMut.isPending || deleteKnowledgeMut.isPending}
              />
            ) : (
              <div className="mt-1 whitespace-pre-wrap [overflow-wrap:anywhere] opacity-80">
                {item.data.text ?? item.data.body}
              </div>
            )}
          </div>
        ))}
      </div>
    </section>
  );
}
