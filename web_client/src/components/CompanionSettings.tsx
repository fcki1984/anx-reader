import { PreferenceConflicts } from '../components/PreferenceConflicts';
import { useState } from 'react';
import { useQuery } from '@tanstack/react-query';
import { api, libraryStorageKey } from '../api/client';
import { optionalChoices } from '../api/optionalModels';
import { sceneOff, useSceneEnabled } from '../api/scenePermissions';
import { useSharedPreferences } from '../theme/sharedPreferences';
import { builtinRoles } from './ReadingTools';
import { assistanceOptions } from './TurnAssistance';
import { ToolDefaults } from './ToolPermissions';

export function CompanionSettings() {
  const shared = useSharedPreferences('ai');
  const services = useQuery({ queryKey: ['servicesConfig'], queryFn: () => api.getServicesConfig() });
  const roles = useQuery({
    queryKey: ['readingData', 'roles'],
    queryFn: () => api.listReadingData<{ name: string }>('roles'),
  });
  const [extras, setExtras] = useState(assistanceOptions);
  const [message, setMessage] = useState('');
  const [role, setRole] = useState<string>();
  const [instruction, setInstruction] = useState<string>();
  const title = services.data?.ai.scenes?.title;
  const pair = title ? JSON.stringify([title.id, title.model]) : '';
  const targets = optionalChoices(services.data, 'followUp');
  const titleTarget = targets.find((t) => t.id === pair)?.target ?? '';
  const titleEnabled = !!titleTarget && extras.title === pair && extras.titleTarget === titleTarget;
  const titleAllowed = useSceneEnabled('title');
  const selected =
    role ??
    String(shared.values['localReadingSkill.selectedRole'] ?? shared.values.aiReadingPersona ?? 'companion');
  const custom = roles.data?.items ?? [];
  const missing =
    !Object.hasOwn(builtinRoles, selected) && !custom.some((r) => r.id === selected && !r.hasConflict);
  const sameTurn = extras.followUp === 'inline';
  const unavailable =
    !sameTurn &&
    !!extras.followUp &&
    !targets.some((t) => t.id === extras.followUp && t.target === extras.followUpTarget);
  const saveLocal = (options: typeof extras) => {
    setMessage('');
    try {
      localStorage.setItem(libraryStorageKey('turn-assistance-v1'), JSON.stringify(options));
      setExtras(options);
    } catch {
      setMessage('此浏览器未能保存对话设置。');
    }
  };
  return (
    <section className="anx-panel p-4">
      <ToolDefaults />
      <a
        href="/ai?manage=skills"
        target="_blank"
        rel="noopener noreferrer"
        className="my-2 inline-block text-sm underline"
      >
        管理与试用阅读技能（新标签页）
      </a>
      <details>
        <summary className="cursor-pointer font-semibold">伴读角色与对话偏好</summary>
        <div className="mt-4 grid min-w-0 gap-3 text-sm">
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
                  {r.data.name || r.id}
                </option>
              ))}
            </select>
          </label>
          <label className="grid gap-1">
            全局系统指令
            <textarea
              className="rounded-lg border p-2"
              maxLength={32768}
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
                setMessage('已保存伴读设置。');
              } catch {
                setMessage('未保存，请确认角色和设置仍然有效。');
              }
            }}
          >
            保存伴读设置
          </button>
          <hr style={{ borderColor: 'var(--anx-outline-variant)' }} />
          <div className="font-semibold">仅此浏览器 · 当前书库</div>
          <p style={{ color: 'var(--anx-on-surface-variant)' }}>
            自动标题和单独生成追问会额外调用模型，只发送本轮问题和回答的短摘录。选文、图片、工具过程及个人记忆不会单独附上。
          </p>
          <label className="flex items-center gap-2">
            <input
              type="checkbox"
              checked={titleEnabled}
              disabled={!titleTarget || !titleAllowed}
              onChange={(e) =>
                saveLocal({
                  ...extras,
                  title: e.target.checked ? pair : '',
                  titleTarget: e.target.checked ? titleTarget : '',
                })
              }
            />
            首次回复后生成标题和标签 · {title?.model ?? '请先配置会话标题模型'}
          </label>
          {!titleAllowed && <p role="status">{sceneOff('title')}</p>}
          {titleAllowed && !!extras.title && !titleEnabled && (
            <p role="status">标题模型或服务已变化，自动生成已暂停。重新勾选可使用当前模型。</p>
          )}
          <label className="grid gap-1">
            智能追问建议
            <select
              className="min-w-0 rounded-lg border p-2"
              value={unavailable ? 'unavailable' : extras.followUp}
              onChange={(e) => {
                const choice = targets.find((t) => t.id === e.target.value);
                saveLocal({
                  ...extras,
                  followUp: e.target.value,
                  followUpTarget: choice?.target ?? '',
                  followUpEffort: choice?.effort ?? extras.followUpEffort,
                });
              }}
            >
              <option value="">关闭</option>
              <option value="inline">随本次回答生成（不额外请求）</option>
              {unavailable && (
                <option disabled value="unavailable">
                  模型或服务已变化，请重新选择
                </option>
              )}
              {targets.map((t) => (
                <option key={t.id} value={t.id}>
                  单独生成 · {t.label}
                </option>
              ))}
            </select>
          </label>
          {sameTurn && <small>对话模型在回答末尾提出建议。未生成时保留回答，不再另行请求。</small>}
          {extras.followUp && !sameTurn && !unavailable && (
            <label className="grid gap-1">
              追问推理强度
              <select
                className="min-w-0 rounded-lg border p-2"
                value={extras.followUpEffort}
                onChange={(e) => saveLocal({ ...extras, followUpEffort: e.target.value })}
              >
                <option value="auto">自动</option>
                <option value="low">低</option>
                <option value="medium">中</option>
                <option value="high">高</option>
              </select>
              <small>只对支持推理强度的模型生效。</small>
            </label>
          )}
          {message && <div role="status">{message}</div>}
        </div>
      </details>
    </section>
  );
}
