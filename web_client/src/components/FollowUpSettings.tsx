import { hasTaskDefault, optionalChoices, taskDefault } from '../api/optionalModels';
import type { CloudServicesConfig } from '../api/types';
import type { assistanceOptions } from './TurnAssistance';

type Options = ReturnType<typeof assistanceOptions>;

export function FollowUpSettings({
  extras,
  saveLocal,
  config,
}: {
  extras: Options;
  saveLocal: (value: Options) => void;
  config?: CloudServicesConfig;
}) {
  const isSeparate = !!extras.followUp && extras.followUp !== 'inline';
  const shared = hasTaskDefault(config, 'followUp') || extras.followUp === 'default';
  const legacy =
    !shared && isSeparate
      ? optionalChoices(config, 'followUp').find(
          (v) => v.id === extras.followUp && v.target === extras.followUpTarget,
        )
      : undefined;
  const current = taskDefault(config, 'followUp');
  return (
    <>
      <label className="grid gap-1">
        智能追问建议
        <select
          className="min-w-0 rounded-lg border p-2"
          value={isSeparate && shared ? 'default' : extras.followUp}
          onChange={(e) =>
            saveLocal({
              ...extras,
              followUp: e.target.value,
              followUpFullTurn: e.target.value === 'default',
              followUpTarget: '',
              followUpEffort: 'auto',
            })
          }
        >
          <option value="">关闭</option>
          <option value="inline">随本次回答生成（不额外请求）</option>
          <option value="default" disabled={!current}>
            单独生成 · 跟随默认 · {current?.label ?? '未配置或不可用'}
          </option>
          {isSeparate && !shared && (
            <option disabled value={extras.followUp}>
              原有选择 · {legacy?.label ?? '模型或服务已变化，已暂停'}
            </option>
          )}
        </select>
      </label>
      {extras.followUp === 'inline' && (
        <small>对话模型在回答末尾提出建议。未生成时保留回答，不再另行请求。</small>
      )}
      {isSeparate && !legacy && !current && <small role="status">单独生成追问已暂停。</small>}
    </>
  );
}
