import { cloudState } from '../api/cloudState';
import { notify } from './Notifications';
import { PreferenceConflicts } from '../components/PreferenceConflicts';
import { useState } from 'react';
import { useAiSettings } from './useAiSettings';
import { useQuery } from '@tanstack/react-query';
import { api, libraryStorageKey } from '../api/client';
import { sceneOff, useSceneEnabled } from '../api/scenePermissions';
import { useSharedPreferences } from '../theme/sharedPreferences';
import { builtinRoles, customRoleName } from './ReadingTools';
import { assistanceOptions, titleSelection } from './TurnAssistance';
import { FollowUpSettings } from './FollowUpSettings';

export function CompanionSettings({ item }: { item: 'roles' | 'titles' | 'followup' | 'instruction' }) {
  const shared = useSharedPreferences('ai');
  const services = useQuery({ queryKey: ['servicesConfig'], queryFn: () => api.getServicesConfig() });
  const roles = useQuery({
    enabled: item === 'roles',
    queryKey: ['readingData', 'roles'],
    queryFn: () => api.listReadingData<{ name: string }>('roles'),
  });
  const extrasKey = libraryStorageKey('turn-assistance-v1');
  const { values: extras, saved, merge } = useAiSettings(extrasKey, assistanceOptions);
  const [message, setMessage] = useState('');
  const [role, setRole] = useState<string>();
  const [instruction, setInstruction] = useState<string>();
  const { model: titleModel, enabled: titleEnabled } = titleSelection(extras, services.data);
  const pair = titleModel?.id ?? '';
  const titleTarget = titleModel?.target ?? '';
  const titleAllowed = useSceneEnabled('title');
  const selected =
    role ??
    String(shared.values['localReadingSkill.selectedRole'] ?? shared.values.aiReadingPersona ?? 'companion');
  const custom = roles.data?.items ?? [];
  const missing =
    !Object.hasOwn(builtinRoles, selected) && !custom.some((r) => r.id === selected && !r.hasConflict);
  const saveLocal = (options: typeof extras) => {
    setMessage('');
    try {
      cloudState.setItem(extrasKey, JSON.stringify(merge(options)));
      saved();
    } catch {
      setMessage('未能将对话设置保存到云库。');
    }
  };
  return (
    <section className="anx-panel p-4">
      <div className="grid min-w-0 gap-3 text-sm">
        {(item === 'roles' || item === 'instruction') && (
          <>
            {item === 'roles' ? (
              <label className="grid gap-1">
                默认伴读角色
                <select
                  className="min-w-0 rounded-lg border p-2"
                  value={selected}
                  disabled={!shared.ready || shared.saving}
                  onChange={(e) => {
                    setRole(e.target.value);
                    setMessage('');
                  }}
                >
                  {missing && (
                    <option value={selected} disabled>
                      原角色不可用，请重新选择
                    </option>
                  )}
                  {Object.entries(builtinRoles).map(([v, name]) => (
                    <option key={v} value={v}>
                      {name}
                    </option>
                  ))}
                  {custom.map((r) => (
                    <option key={r.id} value={r.id} disabled={r.hasConflict}>
                      {customRoleName(r.data.name) || r.id}
                    </option>
                  ))}
                </select>
              </label>
            ) : (
              <label className="grid gap-1">
                自定义全局系统指令
                <textarea
                  className="rounded-lg border p-2"
                  rows={3}
                  disabled={!shared.ready || shared.saving}
                  value={instruction ?? String(shared.values.aiCustomSystemPrompt ?? '')}
                  onChange={(e) => {
                    setInstruction(e.target.value);
                    setMessage('');
                  }}
                  placeholder="只用于讨论，例如先用一句话解释生词"
                />
              </label>
            )}
            <p style={{ color: 'var(--anx-on-surface-variant)' }}>
              角色与指令随云库共享。单次对话可另选角色。翻译、识别、标题与单独生成的追问使用各自的规则。
            </p>
            <PreferenceConflicts group="ai" fields={shared.conflicts} />
            {shared.failed && <div role="alert">无法读取或保存共享设置，请刷新后重试。</div>}
            <button
              type="button"
              className="justify-self-start rounded-full border px-4 py-2"
              disabled={
                !shared.ready ||
                shared.saving ||
                !!shared.conflicts.length ||
                (role === undefined && instruction === undefined)
              }
              onClick={async () => {
                const patch: Record<string, unknown> = {};
                if (role !== undefined) {
                  if (Object.hasOwn(builtinRoles, role)) {
                    patch.aiReadingPersona = role;
                    patch['localReadingSkill.selectedRole'] = null;
                  } else patch['localReadingSkill.selectedRole'] = role;
                }
                if (instruction !== undefined) patch.aiCustomSystemPrompt = instruction.trim();
                try {
                  await shared.save(patch);
                  setRole(undefined);
                  setInstruction(undefined);
                  setMessage('');
                  notify('已保存。');
                } catch {
                  setMessage('未保存，请确认角色和设置仍然有效。');
                }
              }}
            >
              保存
            </button>
          </>
        )}
        {(item === 'titles' || item === 'followup') && (
          <>
            <div className="font-semibold">当前云库</div>
            <p style={{ color: 'var(--anx-on-surface-variant)' }}>
              自动标题和单独生成追问会额外调用模型。关掉对话后仍会在后台完成，重开不会重复请求。
              新开启时会发送本轮问题和回答，超出模型窗口时取首尾并标明省略。过滤选文，不另附图片、工具过程或个人记忆。
            </p>
            {item === 'titles' && titleEnabled && !extras.titleFullTurn && (
              <p>沿用原授权，仅发首尾摘录（问题最多 200 字，回答最多 240 字）。关闭再开启后使用本轮问答。</p>
            )}
            {item === 'followup' && extras.followUp && extras.followUp !== 'inline' && !extras.followUpFullTurn && (
              <p>沿用原授权，仅发首尾摘录（问题最多 360 字，回答最多 960 字）。关闭再开启后使用本轮问答。</p>
            )}
            {item === 'followup' && (
              <p>建议随对应回答保存。点选只会填入输入框，由你决定是否发送。</p>
            )}
            {item === 'titles' ? (
              <>
                <label className="flex items-center gap-2">
                  <input
                    type="checkbox"
                    checked={titleEnabled}
                    disabled={!titleTarget || !titleAllowed}
                    onChange={(e) =>
                      saveLocal({
                        ...extras,
                        title: e.target.checked ? pair : '',
                        titleFullTurn: e.target.checked,
                        titleTarget: e.target.checked ? titleTarget : '',
                      })
                    }
                  />
                  首次成功回复后生成标题和标签 · {titleModel?.label ?? '请先配置会话标题模型'}
                </label>
                {!titleAllowed && <p role="status">{sceneOff('title')}</p>}
                {titleAllowed && !!extras.title && !titleEnabled && (
                  <p role="status">无法核对原有标题模型或服务，自动生成已暂停。请确认当前选择后重新勾选。</p>
                )}
              </>
            ) : (
              <FollowUpSettings extras={extras} saveLocal={saveLocal} config={services.data} />
            )}
          </>
        )}
        {message && <div role="status">{message}</div>}
      </div>
    </section>
  );
}
