import { ResolvedSelect } from './ResolvedSelect';
import { useSharedPreferences } from '../theme/sharedPreferences';
import { useState } from 'react';
import { useQuery, useQueryClient } from '@tanstack/react-query';
import { api, ApiError, libraryStorageKey } from '../api/client';
import type { AiSession, ReadingDataItem } from '../api/types';
import { builtinRoles } from './ReadingTools';

type Role = ReadingDataItem<{ name?: string; body?: string }>;
const usable = (role: Role) => !role.hasConflict && !!role.data?.body?.trim();
const custom = (id: string) => !!id && !Object.hasOwn(builtinRoles, id);

// The session is authoritative as soon as it exists. In a new conversation
// a choice is just part of the unsubmitted question, never an empty session.
export function useSessionRole(
  session: AiSession | null | undefined,
  updated: (before: AiSession, seq: number, saved: AiSession) => void,
  conflict?: (before: AiSession) => void,
) {
  const client = useQueryClient();
  const preferences = useSharedPreferences('ai');
  const roles = useQuery({
    queryKey: ['readingData', 'roles'],
    queryFn: () => api.listReadingData<Role['data']>('roles'),
    // Fail explicitly while offline instead of parking a pending send.
    networkMode: 'always',
    retry: false,
  });
  const [library] = useState(() => libraryStorageKey('chat-role'));
  const [draft, setDraft] = useState('');
  const [saving, setSaving] = useState<{ id: string; value: string }>();
  const [failure, setFailure] = useState<{ id: string; text: string }>();
  const id = session ? (session.roleId ?? '') : draft;
  const items = (roles.data?.items ?? []).filter((r) => custom(r.id));
  const defaultId = preferences.values['localReadingSkill.selectedRole'];
  const persona = String(preferences.values.aiReadingPersona ?? 'companion');
  const builtinName = (key: string) =>
    Object.hasOwn(builtinRoles, key) ? builtinRoles[key as keyof typeof builtinRoles] : undefined;
  const defaultName = preferences.ready
    ? items.find((r) => r.id === defaultId && usable(r))?.data.name ||
      builtinName(persona) ||
      builtinRoles.companion
    : '跟随默认';
  const choice = saving && saving.id === session?.id ? saving.value : id;
  const display = choice
    ? (builtinName(choice) ?? items.find((r) => r.id === choice && usable(r))?.data.name ?? '原角色待核对')
    : defaultName;
  const missing = custom(id) && !items.some((r) => r.id === id && usable(r));
  const issue =
    custom(id) && roles.isError
      ? '无法核对原角色，请重试或重选'
      : missing
        ? roles.isPending
          ? '正在核对原角色…'
          : '原角色不可用，请重选'
        : '';
  const pending = !!saving;
  const sameLibrary = () => libraryStorageKey('chat-role') === library;
  // A role can have been deleted in another tab without an SSE connection.
  // Check before the question or an attached image is committed.
  async function verify() {
    if (pending || issue || !sameLibrary()) return false;
    if (!custom(id)) return true;
    const latest = await roles.refetch();
    return sameLibrary() && latest.isSuccess && latest.data.items.some((r) => r.id === id && usable(r));
  }

  async function choose(value: string) {
    if (!sameLibrary() || saving || value === id || session?.readOnly) return;
    if (custom(value) && !items.some((r) => r.id === value && usable(r))) return;
    setFailure(undefined);
    if (!session) {
      setDraft(value);
      return;
    }
    if (!session.revision) return;
    setSaving({ id: session.id, value });
    try {
      const result = await api.upsertAiSession(session.id, { ...session, roleId: value });
      if (!sameLibrary()) return;
      updated(session, result.seq, result.session);
      client.setQueriesData<{ sessions: AiSession[] }>(
        { queryKey: ['aiSessions'] },
        (data) =>
          data && {
            ...data,
            sessions: data.sessions.map((s) =>
              s.id === session.id && s.revision === session.revision ? result.session : s,
            ),
          },
      );
    } catch (error) {
      if (!sameLibrary()) return;
      const stale = error instanceof ApiError && error.status === 409;
      if (stale) conflict?.(session);
      setFailure({
        id: session.id,
        text: stale ? '会话已在别处更新，未更改角色。请核对后重选。' : '角色未能保存，请检查连接后重选。',
      });
    } finally {
      if (sameLibrary()) {
        void client.invalidateQueries({ queryKey: ['aiSessions'] });
        setSaving(undefined);
      }
    }
  }

  return {
    id,
    pending,
    blocked: pending || !!issue,
    issue,
    reset: () => {
      setDraft('');
      setFailure(undefined);
    },
    verify,
    refresh: () => void roles.refetch(),
    picker: (disabled: boolean) => (
      <>
        <ResolvedSelect
          display={issue || display}
          aria-label="伴读角色"
          disabled={disabled || pending || (!!session && (!session.revision || session.readOnly))}
          value={choice}
          onChange={(e) => void choose(e.target.value)}
          className="min-h-10 text-sm"
        >
          {missing && (
            <option value={id} disabled>
              {roles.isPending || roles.isError ? '原角色待核对' : '请选择伴读角色'}
            </option>
          )}
          <option value="">跟随默认</option>
          {Object.entries(builtinRoles).map(([key, label]) => (
            <option key={key} value={key}>
              {label}
            </option>
          ))}
          {items
            .filter((r) => !missing || r.id !== id)
            .map((r) => (
              <option key={r.id} disabled={!usable(r)} value={r.id}>
                {r.data?.name || r.id}
              </option>
            ))}
        </ResolvedSelect>
        {saving && saving.id === session?.id ? (
          <small role="status">正在保存角色…</small>
        ) : issue ? (
          <small role="alert" className="text-xs font-medium">
            {issue}
            {roles.isError && (
              <button type="button" className="ml-1 underline" onClick={() => void roles.refetch()}>
                重试
              </button>
            )}
          </small>
        ) : (
          failure &&
          failure.id === session?.id && (
            <small role="alert" className="text-xs">
              {failure.text}
            </small>
          )
        )}
      </>
    ),
  };
}
