import { cloudState } from '../api/cloudState';
import { useState } from 'react';
import { useQueryClient } from '@tanstack/react-query';
import { api, ApiError, libraryStorageKey } from '../api/client';
import { localMemory, saveLocalMemory } from '../api/personalMemory';
import { enabledSkills, enableSkill, savePrevious } from '../api/skillSelection';
import type { ReadingDataItem } from '../api/types';

const labels = { roles: '角色', skills: '技能', memories: '记忆' };
type TextVersion = { name?: string; body?: string; text?: string; tags?: string[] };

export function CompanionVersions({ kind, item, disabled }: {
  kind: keyof typeof labels;
  item: ReadingDataItem<TextVersion>;
  disabled: boolean;
}) {
  const client = useQueryClient();
  const [scope] = useState(() => libraryStorageKey('companion-review'));
  const [busy, setBusy] = useState(false);
  const [error, setError] = useState('');
  const current = () => scope === libraryStorageKey('companion-review');
  const { id, revision, conflictVersions } = item;

  async function choose(stamp: string, choice: string, deletion: boolean) {
    if (!current() || !revision || busy || disabled) return;
    if (!window.confirm(choice + '？其他版本将被移除，结果会同步到其他设备。')) return;
    setBusy(true);
    setError('');
    const enabled = kind === 'skills' && enabledSkills()[id];
    try {
      await api.resolveReadingItem(kind, id, revision, stamp);
      if (!current()) return;
      if (kind === 'memories') {
        // A previous merge receipt or chat source may belong to a discarded
        // branch. Preserve a pause, never restore its old undo payload.
        saveLocalMemory(id, !deletion && localMemory(id).paused ? { paused: true } : undefined);
      } else {
        savePrevious(kind, id);
        if (enabled && enabledSkills()[id] === enabled) enableSkill(id);
      }
      await cloudState.flush();
    } catch (e) {
      if (current()) setError(e instanceof ApiError && e.status === 409
        ? '内容已变更或名称已被占用，请核对后重试。'
        : '未能确认结果，请检查云库连接并刷新。');
    } finally {
      if (current()) {
        await client.invalidateQueries({ queryKey: ['readingData', kind] });
        setBusy(false);
      }
    }
  }

  return (
    <details className="mt-2 text-sm" key={revision}>
      <summary className="cursor-pointer font-medium" style={{ color: 'var(--anx-primary)' }}>
        核对{labels[kind]}版本
      </summary>
      {kind === 'skills' && <p className="mt-1 text-xs">保留后仍需在当前云库确认启用。</p>}
      {conflictVersions?.map(({ stamp, data }, i) => {
        const choice = data ? '使用版本 ' + (i + 1) : '保留删除';
        return (
          <div key={stamp} className="mt-2 space-y-2 rounded-xl border p-3 [overflow-wrap:anywhere]">
            <p className="font-medium">{data ? data.name ?? '版本 ' + (i + 1) : '已删除'}</p>
            {data && <p className="whitespace-pre-wrap">{data.text ?? data.body}</p>}
            {!!data?.tags?.length && <small>{data.tags.join(' · ')}</small>}
            <button type="button" disabled={disabled || busy || !revision}
              className="block rounded-lg px-3 py-2 disabled:opacity-50"
              style={{ backgroundColor: 'var(--anx-primary-container)', color: 'var(--anx-on-primary-container)' }}
              onClick={() => void choose(stamp, choice, !data)}>{choice}</button>
          </div>
        );
      })}
      {(!conflictVersions?.length || !revision) && <p>未取得待核对的版本，请刷新或检查云库版本。</p>}
      {error && <p role="alert">{error}</p>}
    </details>
  );
}
