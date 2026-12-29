import { ResolvedSelect } from './ResolvedSelect';
import { ChatSettingsLink } from './ChatSettingsLink';
import { defaultLabel, optionalChoices } from '../api/optionalModels';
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
  const choices = optionalChoices(config, task);
  const missing = (route: string) => !choices.some((m) => m.route === route);
  const direct = !web && value === 'direct';
  const display = direct
    ? '直接查原文'
    : value
      ? (choices.find((model) => model.route === value)?.label ?? '原模型或地址已变化，请重新选择')
      : defaultLabel(config, task);
  return (
    <label>
      {label}
      <ResolvedSelect
        display={display}
        aria-label={label}
        className="mt-1 min-h-10 w-full"
        value={value ?? ''}
        onChange={(e) => {
          const route = e.target.value;
          if (!route || (!web && route === 'direct') || !missing(route)) change(route || undefined);
        }}
      >
        <option value="">
          跟随默认{!choices.some((m) => m.isDefault) && '（' + defaultLabel(config, task) + '）'}
        </option>
        {!web && <option value="direct">{additional ? '本轮' : '本对话'}直接查原文（不用子代理）</option>}
        {value && !direct && missing(value) && (
          <option value={value} disabled>
            原模型或地址已变化，请重新选择
          </option>
        )}
        {choices.map((m) => (
          <option key={m.route} value={m.route}>
            {m.label}
          </option>
        ))}
      </ResolvedSelect>
      {!value && !choices.some((m) => m.isDefault) && config && (
        <small>
          <ChatSettingsLink item={task}>设置默认模型</ChatSettingsLink>
        </small>
      )}
      {!web && !direct && (value || choices.some((m) => m.isDefault)) && (
        <small>
          {additional
            ? '每本书单独检索。子代理只接收检索词和该书的候选原文，不接收标注，本轮结束后清除授权。'
            : '主模型调用时，子代理仅接收检索词和本书候选段落。'}
        </small>
      )}
    </label>
  );
}
