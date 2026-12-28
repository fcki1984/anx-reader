import { useMemo } from 'react';
import { libraryStorageKey } from '../api/client';
import { optionalChoices } from '../api/optionalModels';
import type { CloudServicesConfig } from '../api/types';

export function AgentModelSelect({
  task,
  config,
  value,
  change,
  additional,
}: {
  task: 'bookAgent' | 'webAgent';
  additional?: boolean;
  config?: CloudServicesConfig;
  value?: string;
  change: (route?: string) => void;
}) {
  const web = task === 'webAgent';
  const label = web ? '联网搜索子代理' : additional ? '本轮另选书籍的检索' : '书内检索';
  const key = libraryStorageKey('last-agent-model-v1.' + task);
  let recent: string | undefined;
  try {
    recent = localStorage.getItem(key) ?? undefined;
  } catch {
    // The active choice still works with browser storage disabled.
  }
  const choices = useMemo(() => optionalChoices(config, task, recent), [config, task, recent]);
  const missing = (route: string) => !choices.some((m) => m.route === route);
  return (
    <label>
      {label}
      <select
        aria-label={label}
        className="mt-1 w-full min-w-0 rounded-lg border p-2"
        value={value ?? ''}
        onChange={(e) => {
          const route = e.target.value;
          if (route && missing(route)) return;
          try {
            // Remember a shortcut only. Never restore the active agent, grant,
            // search endpoint, book scope or trail into another conversation.
            if (route) localStorage.setItem(key, route);
            else localStorage.removeItem(key);
          } catch {
            // A storage failure must not grant access or prevent opting out.
          }
          change(route || undefined);
        }}
      >
        <option value="">{web ? '请选择子代理模型' : '直接查原文'}</option>
        {value && missing(value) && (
          <option value={value} disabled>
            原模型或地址已变化，请重新选择
          </option>
        )}
        {!value && recent && config && missing(recent) && (
          <option disabled>上次选择的模型或地址已变化，请重新选择</option>
        )}
        {choices.map((m) => (
          <option key={m.route} value={m.route}>
            {m.label}
          </option>
        ))}
      </select>
      {web && !choices.length && config && <small>还没有可用模型，请先在设置中配置 AI 供应商。</small>}
      {!web && value && <small>{additional
        ? '每本书单独检索。子代理只接收检索词和该书的候选原文，不接收标注，本轮结束后清除授权。'
        : '主模型调用时，子代理仅接收检索词和本书候选段落。'}</small>}
    </label>
  );
}
